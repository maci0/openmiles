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

Usage: scripts/check_test_collection.py [test-binary ...]
  With arguments, read the collection from those binaries instead of
  finding the built ones; for diffing a captured pair without rebuilding.
  --no-run    compare against names read from stdin, one per line;
              for diffing a captured listing without running anything.
              Length and spelling are the caller's; a truncated capture
              reads as missing tests, which is the failure this gate
              exists to report.

Exit status: 0 every declared test ran, 1 a declared test ran nowhere
or the collection could not be read, 2 bad invocation.
"""

import argparse
import os
import re
import shutil
import subprocess
import sys
from pathlib import Path

from gate_common import ROOT, deterministic_env, main_guard, version_scan, zig_unescape

PROG = "check_test_collection.py"
EXPECTED_TEST_BINARIES = 2  # test_root.zig + engine_test_root.zig
TEST_DECL = re.compile(r'^\s*test\s+"([^"]*)"', re.MULTILINE)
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


def declared_tests():
    names = {}
    for path in sorted((ROOT / "src").rglob("*.zig")):
        text = path.read_text(encoding="utf-8", errors="replace")
        for name in (zig_unescape(n) for n in TEST_DECL.findall(text)):
            names.setdefault(name, []).append(str(path.relative_to(ROOT)))
    return names


def anonymous_tests() -> list[str]:
    """Locations of anonymous/decl-ref tests the name gates cannot see."""
    places = []
    for path in sorted((ROOT / "src").rglob("*.zig")):
        text = path.read_text(encoding="utf-8", errors="replace")
        for match in ANON_TEST_DECL.finditer(text):
            line = text.count("\n", 0, match.start()) + 1
            places.append(f"{path.relative_to(ROOT)}:{line}")
    return places


def embedded_names(data):
    """Declared-name suffixes embedded as collected names in one binary."""
    # Captured fragments often fail to decode (binary bytes end mid-name);
    # keep only decodable suffixes.
    names = set()
    for raw in EMBEDDED_NAME.findall(data):
        try:
            names.add(raw.decode("utf-8"))
        except UnicodeDecodeError:  # noqa: PERF203
            continue
    return names


def checked_zig():
    """Path to zig, requiring the version build.zig.zon pins.

    A stray zig would build binaries with an unaudited runner, so assert
    the zon pin here instead of trusting a `make` preflight. The --no-run
    and explicit-binary modes invoke no zig and are exempt.
    """
    zig = shutil.which("zig")
    if zig is None:
        print("error: zig not found on PATH", file=sys.stderr)
        sys.exit(1)
    zon = (ROOT / "build.zig.zon").read_text(encoding="utf-8")
    want_m = re.search(r'\.minimum_zig_version\s*=\s*"([^"]+)"', zon)
    if want_m is None:
        print("error: no .minimum_zig_version in build.zig.zon", file=sys.stderr)
        sys.exit(1)
    # S603: a fixed argv list with no shell, running the zig resolved above.
    have_zig = subprocess.run(  # noqa: S603
        [zig, "version"],
        env=deterministic_env(),
        capture_output=True,
        encoding="utf-8",
        errors="replace",
        timeout=60,
        check=False,
    ).stdout.strip()
    if have_zig != want_m.group(1):
        print(
            f"error: zig {want_m.group(1)} required, found {have_zig or 'unreadable'} "
            "(see .minimum_zig_version in build.zig.zon)",
            file=sys.stderr,
        )
        sys.exit(1)
    return zig


def build_test_binaries():
    """Build the pair through the build-only `test-binaries` step.

    It installs each root's binary under zig-out/test-binaries/ without
    running it, on cache hit or miss, so both files are this build's
    output named by root. No trace parsing or cache scanning: a stale
    artifact cannot stand in, and a dropped import's missing marker
    cannot misroute the pick.
    """
    zig = checked_zig()
    # S603 - fixed argv list, no shell, running the zig resolved above.
    proc = subprocess.run(  # noqa: S603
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
    if proc.returncode != 0:
        print(proc.stdout[-4000:], file=sys.stderr)
        print(proc.stderr[-4000:], file=sys.stderr)
        print("error: zig build test-binaries failed; collection cannot be read", file=sys.stderr)
        sys.exit(1)


def pick_test_binaries():
    """The two binaries `test-binaries` just installed, by root name."""
    build_test_binaries()
    directory = ROOT / "zig-out" / "test-binaries"
    picked = []
    for name in ("test_main", "test_engine"):
        binary = directory / name
        if not binary.is_file():
            binary = directory / (name + ".exe")
        if not binary.is_file() or not os.access(binary, os.X_OK):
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


def collected_names(binaries):
    """Declared-name suffixes embedded in the given test binaries."""
    names = set()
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


def main(argv=None):
    _rc = version_scan(PROG, ROOT, sys.argv[1:] if argv is None else list(argv))
    if _rc is not None:
        return _rc
    parser = argparse.ArgumentParser(
        prog=PROG,
        allow_abbrev=False,
        # Keep the docstring's two-option usage block; the default formatter
        # reflows it into run-on text behind argparse's generated usage.
        formatter_class=argparse.RawDescriptionHelpFormatter,
        description=__doc__,
        epilog="Exit status: 0 every declared test ran, 1 a declared test ran nowhere "
        "or the collection could not be read, 2 bad invocation.",
    )
    parser.add_argument(
        "--version",
        action="store_true",
        help="show this script's version",
    )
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
        collected = {line.strip() for line in sys.stdin if line.strip()}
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
    for name in missing:
        where = ", ".join(declared[name])
        print(f"MISSING {name!r} declared in {where}; no test binary ran it")
    for name in extra:
        print(f"EXTRA {name!r} ran but no source under src/ declares it")
    print(
        f"{len(declared) - len(missing)}/{len(declared)} declared tests collected; "
        f"{len(missing)} missing, {len(extra)} undeclared"
    )
    # Anonymous/decl-ref tests run under their decl name, never a declared
    # string, so the name comparison above cannot see them pass or miss.
    # Fail by location: name the test `test "..."` so this gate and the
    # -Dtest-filter scan can account for it.
    anonymous = anonymous_tests()
    for place in anonymous:
        print(
            f"ANONYMOUS {place}: test has no string name and runs "
            'unaccounted; declare it as test "..."'
        )
    return 1 if missing or extra or anonymous else 0


if __name__ == "__main__":
    main_guard(PROG, main)
