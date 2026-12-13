#!/usr/bin/env python3
"""Assert every declared test runs in a test binary.

Zig collects a file's `test` blocks only when the file is reached by an
`@import` from a test root (`_ = @import(...)` in src/test_root.zig or
src/engine_test_root.zig). A test added to a file nothing imports, or an
import dropped from a root, leaves the test running nowhere while the
suite stays green. This gate names that case directly: it reads every
`test "name"` declared under src/, finds the two test binaries the
current build graph produced, and compares the declared names with the
fully-qualified names embedded in those binaries.

The zig 0.17.1 test runner has no `--list`, its server mode (what
`zig build test` drives) prints nothing per test, and executing the
binaries for a terminal listing would rerun the suite `zig build test`
just ran. Instead the gate reads the strings the runner embeds: every
collected test's fully-qualified name, NUL-terminated
(`utils.wide.test.ascii round trip`), present only when the test was
collected, so an unimported file's tests never appear. Measured against
a terminal listing, every name the runner prints is in the embedded
set, so a declared test absent from both binaries ran nowhere. The set
also carries type-name fragments containing a collected name
(`...test.<name>.H.readWav` style), so an extra fragment is never a
finding: only a declared test missing from every binary fails.

The binaries must be the current build's. Zig names cached artifacts by
content hash and a cache hit rewrites nothing, so the cache holds
superseded binaries beside the current pair, and the verbose trace names
an artifact only on a miss, only for the recompiled root, in
nondeterministic order. Picking by size misreads tests as missing when
an older build is larger; picking by embedded marker fails the
dropped-import case, since dropping the import drops the marker. So the
gate builds the pair through the build-only `test-binaries` step, which
installs each root's binary under zig-out/test-binaries/ on hit and miss
alike; no other cached binary is consulted. A binary embedding no test
names fails here, never as an empty collection.

Fully qualified names end with the declared string (`utils.wide.test.ascii
round trip`); the declared name is matched as that suffix, so a rename
that changes either side is reported.

"""

import os
import re
import subprocess
import sys
import unicodedata
from pathlib import Path

from gate_common import (
    ROOT,
    checked_zig,
    deterministic_env,
    gate_parser,
    main_guard,
    rel_display,
    zig_unescape,
)

PROG = "check_test_collection.py"
EXPECTED_TEST_BINARIES = 2  # test_root.zig + engine_test_root.zig
TEST_DECL = re.compile(r'^\s*test\s+"((?:[^"\\]|\\.)*)"', re.MULTILINE)
# Fully-qualified test names in a test binary: the runner prints
# `<decl path>.test.<name>`, stored NUL-terminated. The capture stops at the
# NUL, so a type fragment appended to a name reads as that fragment, never a
# test.
EMBEDDED_NAME = re.compile(rb"[A-Za-z0-9_]+\.test\.([^\x00-\x1f\x7f]{1,200}?)\x00")
# Anonymous (`test { ... }`) and decl-ref (`test name { ... }`) blocks have
# no string name for the gates below to match: the runner names them by
# their enclosing decl. A file nothing imports can hide one while every
# name-based check stays green, so anonymous_tests() fails them by
# location; name the test with `test "..."` instead.
ANON_TEST_DECL = re.compile(r"^\s*test\s+(?:\{|[A-Za-z_][\w.]*\s*\{)", re.MULTILINE)


def _read_src(path: Path) -> str:
    try:
        return path.read_text(encoding="utf-8", errors="replace")
    except OSError as exc:
        # An unreadable source is not "declares no tests": silently
        # skipping it would pass a dropped-import case whose file
        # merely failed to read. Fail closed, naming the path.
        print(f"{PROG}: cannot read {path}: {exc}", file=sys.stderr)
        sys.exit(1)


def declared_tests() -> dict[str, list[str]]:
    """Map every declared test name to the files declaring it."""
    names: dict[str, list[str]] = {}
    for path in sorted((ROOT / "src").rglob("*.zig")):
        text = _read_src(path)
        for name in (zig_unescape(n) for n in TEST_DECL.findall(text)):
            names.setdefault(name, []).append(rel_display(path))
    return names


def duplicate_tests(declared):
    """Names with more than one declaration site.

    The collection check matches by name suffix, so two declarations of
    one name mask each other: the collected copy satisfies the set
    comparison while the other site runs nowhere (a dropped import or a
    second test_root that never reaches it), and `zig build test` stays
    green. A duplicate is also a filter ambiguity: `-Dtest-filter`
    runs whichever copies the selected roots collect. Fail per extra
    site so each declaration is accounted on its own.
    """
    return [
        (name, where)
        for name, places in sorted(declared.items())
        for where in places[1:]
    ]


def anonymous_tests() -> list[str]:
    """Locations of anonymous/decl-ref tests the name gates cannot see."""
    places = []
    for path in sorted((ROOT / "src").rglob("*.zig")):
        text = _read_src(path)
        for match in ANON_TEST_DECL.finditer(text):
            line = text.count("\n", 0, match.start()) + 1
            places.append(f"{rel_display(path)}:{line}")
    return places


def embedded_names(data: bytes) -> set[str]:
    """Declared-name suffixes embedded as collected names in one binary."""
    # Captured fragments often fail to decode (binary bytes end mid-name);
    # keep only decodable suffixes.
    names: set[str] = set()
    for raw in EMBEDDED_NAME.findall(data):
        try:
            names.add(unicodedata.normalize("NFC", raw.decode("utf-8")))
        except UnicodeDecodeError:  # ruff: ignore[try-except-in-loop]
            continue
    return names


def build_test_binaries() -> None:
    """Build the pair through the build-only `test-binaries` step.

    It installs each root's binary under zig-out/test-binaries/ without
    running it, on cache hit or miss, so both files are this build's
    output named by root. No trace parsing or cache scanning: a stale
    artifact cannot stand in, and a dropped import's missing marker
    cannot misroute the pick.
    """
    zig = checked_zig()
    # S603 - fixed argv list, no shell, running the zig resolved above.
    try:
        proc = subprocess.run(  # ruff: ignore[subprocess-without-shell-equals-true]
            [zig, "build", "test-binaries", "--summary", "all"],
            cwd=ROOT,
            capture_output=True,
            # UTF-8 whatever the console code page, as in check_header.py: this
            # output is printed on failure, and a legacy Windows code page would
            # fail to decode it.
            encoding="utf-8",
            errors="replace",
            timeout=1800,
            check=False,
            env=deterministic_env(),
        )
    except (OSError, subprocess.TimeoutExpired) as exc:
        print(
            f"error: zig build test-binaries could not run ({exc}); collection cannot be read",
            file=sys.stderr,
        )
        sys.exit(1)
    if proc.returncode != 0:
        print(proc.stdout[-4000:], file=sys.stderr)
        print(proc.stderr[-4000:], file=sys.stderr)
        print("error: zig build test-binaries failed; collection cannot be read", file=sys.stderr)
        sys.exit(1)


def pick_test_binaries() -> list[Path]:
    """Return the two binaries `test-binaries` just installed, by root name."""
    build_test_binaries()
    directory = ROOT / "zig-out" / "test-binaries"
    picked: list[Path] = []
    for name in ("test_main", "test_engine"):
        binary = directory / name
        if not binary.is_file():
            binary = directory / (name + ".exe")
        # X_OK is the POSIX exec bit; on Windows os.access ignores it for
        # .exe files a runner ACL can deny, so only require it off Windows.
        if not binary.is_file() or (os.name != "nt" and not os.access(binary, os.X_OK)):
            print(
                f"error: {binary} was not installed by test-binaries; collection cannot be read",
                file=sys.stderr,
            )
            sys.exit(1)
        picked.append(binary)
    if len(picked) != EXPECTED_TEST_BINARIES:
        print("error: fewer than two test binaries installed", file=sys.stderr)
        sys.exit(1)
    return picked


def collected_names(binaries: list[Path]) -> set[str]:
    """Declared-name suffixes embedded in the given test binaries."""
    names: set[str] = set()
    for binary in binaries:
        try:
            data = Path(binary).read_bytes()
        except OSError as exc:
            print(f"{PROG}: cannot read test binary {binary}: {exc}", file=sys.stderr)
            sys.exit(1)
        found = embedded_names(data)
        if not found:
            print(
                f"error: {binary} embeds no test names; collection cannot be read from it",
                file=sys.stderr,
            )
            sys.exit(1)
        names.update(found)
    return names


def main(argv: list[str] | None = None) -> int:
    """Assert every declared test ran in a test binary."""
    parser = gate_parser(
        PROG,
        "Exit status: 0 every declared test ran, 1 a declared test ran nowhere "
        "or the collection could not be read, 2 bad invocation.",
        description=__doc__,
        argv=argv,
    )
    if isinstance(parser, int):
        return parser
    parser.add_argument(
        "--no-run",
        action="store_true",
        help="compare against names read from stdin, one per line; "
        "for diffing a captured listing without running anything",
    )
    parser.add_argument(
        "binaries",
        nargs="*",
        metavar="test-binary",
        help="test binaries to read instead of finding the built ones; "
        "for diffing a captured pair without rebuilding",
    )
    args = parser.parse_args(argv)
    if args.no_run and args.binaries:
        parser.error("--no-run reads names from stdin; test-binary arguments are not used with it")
    if args.no_run and sys.stdin.isatty():
        # A terminal stdin waits for EOF with no way to see that (Ctrl-D):
        # name the pipe to use instead of hanging.
        parser.error(
            "--no-run reads names from stdin, one per line; "
            "pipe a listing in, e.g. `< listing` or `cmd | check_test_collection.py --no-run`"
        )

    declared = declared_tests()
    if args.no_run:
        # Bytes, decoded as UTF-8 explicitly: the listing is UTF-8 (the
        # runner embeds UTF-8 names), but sys.stdin's locale encoding
        # (cp1252 on a Windows console) would mojibake a non-ASCII name
        # before the NFC fold, and the fold cannot repair that.
        collected = {
            unicodedata.normalize("NFC", line.strip())
            for line in sys.stdin.buffer.read().decode("utf-8").splitlines()
            if line.strip()
        }
    else:
        binaries = [Path(a) for a in args.binaries] or pick_test_binaries()
        collected = collected_names(binaries)

    # A declared name matches a collected one as its `.test.<name>` suffix,
    # or whole for anonymous tests (named by their enclosing decl). Embedded
    # names are already suffixes; only stdin captures need the split.
    def suffixes(full: str) -> set[str]:
        return {full.split(".test.", 1)[-1]} if ".test." in full else {full}

    collected_declared = set()
    for full in collected:
        collected_declared.update(suffixes(full))
    missing = sorted(set(declared) - collected_declared)
    # Undeclared extras are reported only for captures: the embedded set
    # holds type-name fragments containing collected names, not undeclared
    # tests.
    extra = sorted(collected_declared - set(declared)) if args.no_run else []
    # Anonymous/decl-ref tests run under their decl name, never a declared
    # string, so the name comparison above cannot see them pass or miss.
    # Fail by location: name the test `test "..."` so this gate and the
    # -Dtest-filter scan can account for it.
    anonymous = anonymous_tests()
    duplicates = duplicate_tests(declared)
    failed = bool(missing or extra or anonymous or duplicates)
    # Findings are errors, not data: stderr, so stdout stays pipable (as in
    # the hard errors above). The summary joins them when failing.
    stream = sys.stderr if failed else sys.stdout
    for name in missing:
        where = ", ".join(declared[name])
        print(f"MISSING {name!r} declared in {where}; no test binary ran it", file=stream)
    for name in extra:
        print(f"EXTRA {name!r} ran but no source under src/ declares it", file=stream)
    for name, where in duplicates:
        print(
            f"DUPLICATE {name!r} also declared in {where}; "
            "rename one so each declaration is collected on its own",
            file=stream,
        )
    for place in anonymous:
        print(
            f"ANONYMOUS {place}: test has no string name and runs "
            'unaccounted; declare it as test "..."',
            file=stream,
        )
    print(
        f"{len(declared) - len(missing)}/{len(declared)} declared tests collected; "
        f"{len(missing)} missing, {len(extra)} undeclared, {len(duplicates)} duplicate",
        file=stream,
    )
    return 1 if failed else 0


if __name__ == "__main__":
    main_guard(PROG, main)
