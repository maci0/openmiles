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

The zig 0.17.1 test runner has no `--list`, and its server mode (what
`zig build test` drives) prints nothing per test, hit or miss. The
terminal listing this gate used to read by executing each binary is also
what `zig build test` itself just ran, so re-executing the pair doubled
the suite's run time in the gate sequence (`make check` ran the suite
three times). The runner instead embeds every collected test's
fully-qualified name as a NUL-terminated string
(`utils.wide.test.ascii round trip`), and a name is in that set only
when the test was collected into the binary: an unimported file's tests
never reach it. Reading the strings collects no test again; executing
them stays `zig build test`'s job. Measured against a terminal listing,
every name the runner prints is in the embedded set, with no exception,
so a declared test absent from both binaries ran nowhere. The embedded
set also carries type-name fragments that merely contain a collected
name (`...test.<name>.H.readWav` style), so an extra fragment is never
a finding: only a declared test missing from every binary fails.

Which binary is current is the other half. Zig names cached
artifacts by content hash and a cache hit rewrites nothing, so the
cache holds superseded builds' binaries beside the current pair, and
the verbose trace names a run's artifact only on a miss, only for the
root that recompiled, in nondeterministic order. Picking by size, as
this gate did, misread two declared tests as missing in a long-lived
cache: the largest binary was an older build predating them; picking
by embedded marker fails the dropped-import case itself, because
dropping the import removes the marker with it. So the gate builds
the pair through the build-only `test-binaries` step, which installs
each root's binary under zig-out/test-binaries/ on hit and miss
alike: those two files are this build's own output, named by root,
and no other cached binary is ever consulted. A binary embedding no
test names at all fails here, never as an empty collection.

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

from gate_common import ROOT, version_scan

PROG = "check_test_collection.py"
EXPECTED_TEST_BINARIES = 2  # test_root.zig + engine_test_root.zig
TEST_DECL = re.compile(r'^\s*test\s+"([^"]*)"', re.MULTILINE)
# Fully-qualified test names embedded in a test binary: the runner prints
# `<decl path>.test.<name>`, and the binary carries that string
# NUL-terminated. The capture stops at the terminator, so a type fragment
# appended to a name reads as part of that fragment, itself never a test.
EMBEDDED_NAME = re.compile(rb"[A-Za-z0-9_]+\.test\.([^\x00-\x1f\x7f]{1,200}?)\x00")


def zig_unescape(name):
    # A test name is a Zig string literal; the runner prints the value, so
    # a doubled backslash in the source is one backslash in the listing.
    # Only the simple escapes the tree uses are read; \n, \t etc. in a test
    # name would read as the letter here and report as missing, not pass.
    out = []
    i = 0
    while i < len(name):
        if name[i] == "\\" and i + 1 < len(name):
            out.append(name[i + 1])
            i += 2
        else:
            out.append(name[i])
            i += 1
    return "".join(out)


def declared_tests():
    names = {}
    for path in sorted((ROOT / "src").rglob("*.zig")):
        text = path.read_text(encoding="utf-8", errors="replace")
        for name in (zig_unescape(n) for n in TEST_DECL.findall(text)):
            names.setdefault(name, []).append(str(path.relative_to(ROOT)))
    return names


def embedded_names(data):
    """Declared-name suffixes embedded as collected names in one binary."""
    # Decode failures are the rule, not the exception, in a captured
    # fragment (binary bytes end mid-name); the set keeps only the
    # decodable suffixes either way.
    names = set()
    for raw in EMBEDDED_NAME.findall(data):
        try:
            names.add(raw.decode("utf-8"))
        except UnicodeDecodeError:  # noqa: PERF203
            continue
    return names


def checked_zig():
    """Path to zig, requiring the version build.zig.zon pins.

    The collection is read from binaries this zig builds, so a stray zig
    would collect with a runner nobody audited; assert the zon pin here
    rather than trusting a `make` preflight ran first. The --no-run and
    explicit-binary modes invoke no zig and stay exempt.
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
        [zig, "version"], capture_output=True, text=True, timeout=60, check=False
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

    That step installs each root's binary under zig-out/test-binaries/
    without running either, on a cache hit as surely as on a miss, so
    the two files are this build's own output named by root. No trace
    parsing and no cache scanning: a stale artifact cannot stand in,
    and a dropped import's missing marker cannot misroute the pick.
    """
    zig = checked_zig()
    # S603 - fixed argv list, no shell, running the zig resolved above.
    proc = subprocess.run(  # noqa: S603
        [zig, "build", "test-binaries", "--summary", "all"],
        cwd=ROOT,
        capture_output=True,
        text=True,
        timeout=1800,
        check=False,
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
        # The docstring is laid out as prose and a two-option usage block; the
        # default formatter reflows both into run-on text, and would drop the
        # module's own Usage lines behind argparse's generated ones.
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

    declared = declared_tests()
    if args.no_run:
        collected = {line.strip() for line in sys.stdin if line.strip()}
    else:
        binaries = [Path(a) for a in args.binaries] or pick_test_binaries()
        collected = collected_names(binaries)

    # Collected names are fully qualified; a declared name matches as the
    # `.test.<name>` suffix (or the whole name, for anonymous tests the
    # runner names by their enclosing decl). Embedded names are already
    # suffixes; only a stdin capture (full listing lines) needs the split.
    def suffixes(full: str) -> set[str]:
        # `...test.<declared>` -> the declared string; anything else is
        # itself (an anonymous test the runner names by its decl).
        return {full.split(".test.", 1)[-1]} if ".test." in full else {full}

    collected_declared = set()
    for full in collected:
        collected_declared.update(suffixes(full))
    missing = sorted(set(declared) - collected_declared)
    # Undeclared extras are reported only for captures: the embedded set
    # carries type-name fragments containing a collected name, which are
    # not tests nobody declared, so they never fail the gate.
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
    return 1 if missing or extra else 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except BrokenPipeError:
        # The reader closed the pipe (`| head`): not a finding and not a
        # traceback. 141 is 128 + SIGPIPE, the code a shell reports for a
        # process killed that way; stdout is dropped so the interpreter's
        # exit flush does not raise it again.
        sys.stdout = None  # type: ignore[assignment]
        sys.exit(141)
    except (OSError, ValueError, subprocess.SubprocessError) as exc:
        # A source or binary this gate reads is missing or unparsable, or a
        # bounded subprocess timed out: the invocation was fine, the check
        # could not run. 1, not a traceback. TimeoutExpired is a
        # SubprocessError, not an OSError.
        print(f"{PROG}: {exc}", file=sys.stderr)
        sys.exit(1)
