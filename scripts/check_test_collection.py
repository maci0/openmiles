#!/usr/bin/env python3
"""Assert every declared test runs in a test binary.

Zig collects a file's `test` blocks only when the file is reached by an
`@import` from a test root (`_ = @import(...)` in src/test_root.zig or
src/engine_test_root.zig). A test added to a file nothing imports, or an
import dropped from a root, leaves the test running nowhere while the
suite stays green. This gate names that case directly: it reads every
`test "name"` declared under src/, runs `zig build test`
once, then each test binary, and compares the declared names with
the names the binaries print.

The zig 0.17.1 test runner has no `--list`: run on a terminal it prints
one `<i>/<n> <fully-qualified name>...OK` line per test on stderr, and
`zig build test`'s server mode prints nothing per test (a cached run
prints nothing at all). So this gate builds the two test binaries with
`zig build test`, finds them in the local cache, and runs each one
directly: the lines it prints are the collected names, read from the
binaries themselves rather than from a cached run's summary. A binary
that prints no per-test line (a server-mode cache hit has none on
stdout) fails here rather than passing as an empty collection. Fully
qualified names end with the declared string (`utils.wide.test.ascii
round trip`); the declared name is matched as that suffix, so a rename
that changes either side is reported.

Usage: scripts/check_test_collection.py [test-binary ...]
  With arguments, run those binaries instead of finding the built
  ones; for diffing a captured pair without rebuilding.
  --no-run    compare against names read from stdin, one per line;
              for diffing a captured listing without running anything.
              Length and spelling are the caller's; a truncated capture
              reads as missing tests, which is the failure this gate
              exists to report.

Exit status: 0 every declared test ran, 1 a declared test ran nowhere
or the run failed, 2 bad invocation.
"""

import argparse
import os
import re
import shutil
import subprocess
import sys
from pathlib import Path

PROG = "check_test_collection.py"
ROOT = Path(__file__).resolve().parent.parent
EXPECTED_TEST_BINARIES = 2  # test_root.zig + engine_test_root.zig
TEST_DECL = re.compile(r'^\s*test\s+"([^"]*)"', re.MULTILINE)
# Terminal-mode test runner, one line per test on stderr:
#   12/559 utils.wide.test.ascii round trip...OK
RAN_LINE = re.compile(r"^\d+/\d+ (.+?)\.\.\.", re.MULTILINE)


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


def collected_names(binaries):
    """Fully-qualified names the given test binaries print when run."""
    names = set()
    for binary in binaries:
        # S603: a fixed argv list with no shell. The binary is this tree's
        # own test executable from .zig-cache (or a path the caller named
        # on the command line); nothing from file content reaches argv.
        proc = subprocess.run(  # noqa: S603
            [str(binary)],
            cwd=ROOT,
            capture_output=True,
            text=True,
            timeout=1800,
            check=False,
        )
        found = RAN_LINE.findall(proc.stdout + proc.stderr)
        if proc.returncode != 0 or not found:
            print(
                f"error: {binary} did not list tests (rc={proc.returncode}); "
                "collection cannot be read from it",
                file=sys.stderr,
            )
            print((proc.stdout + proc.stderr)[-4000:], file=sys.stderr)
            sys.exit(1)
        names.update(found)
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


def built_test_binaries(declared=None):
    """Build via `zig build test`, then find the two test executables.

    The build directory's cache names its artifacts by content hash, so
    the binaries are the newest two `test` executables under
    .zig-cache/o after a build that just ran (the other entry is the
    previous build's pair). A cache-hit build rewrites nothing, so the
    pair found is the pair this tree's current build graph produced,
    which is the pair `zig build test` just ran.
    """
    zig = checked_zig()
    # S603 - fixed argv list, no shell, running the zig resolved above.
    # --verbose names both compile commands; each carries its root
    # file (-Mroot=src/test_root.zig / src/engine_test_root.zig), which
    # is the pair this build graph produced.
    proc = subprocess.run(  # noqa: S603
        [zig, "build", "test", "--summary", "all", "--verbose"],
        cwd=ROOT,
        capture_output=True,
        text=True,
        timeout=1800,
        check=False,
    )
    if proc.returncode != 0:
        print(proc.stdout[-4000:], file=sys.stderr)
        print(proc.stderr[-4000:], file=sys.stderr)
        print("error: zig build test failed; collection cannot be read", file=sys.stderr)
        sys.exit(1)
    # Zig names cached artifacts by content hash, and a cached build
    # rewrites nothing: the pair this build ran sits at its old mtime
    # beside filtered-run subsets and superseded builds. Neither
    # newest-mtime nor largest-size identifies it (after filtered
    # runs the newest pair is a 1-test subset plus a duplicate of
    # the main binary, so the engine binary went unread and its 82
    # tests reported MISSING).
    # Classify by listing prefix instead: engine binaries list
    # `engine.*` tests, main ones list `main_test.*`. The verbose
    # trace above confirms both roots were in this build graph.
    roots = re.findall(r"-Mroot=(src/(?:engine_)?test_root\.zig)", proc.stdout + proc.stderr)
    if len(roots) < EXPECTED_TEST_BINARIES:
        print("error: verbose trace named fewer than two test roots", file=sys.stderr)
        sys.exit(1)
    candidates = pick_test_binaries(declared if declared is not None else declared_tests())
    if len(candidates) < EXPECTED_TEST_BINARIES:
        print("error: fewer than two test binaries in .zig-cache/o", file=sys.stderr)
        sys.exit(1)
    return candidates[:EXPECTED_TEST_BINARIES]


def pick_test_binaries(declared=None):
    """One binary per root, classified by listing prefix, most tests embedded.

    Zig names the test binary "test" on POSIX and "test.exe" on Windows;
    the extension check plus os.X_OK (a no-op verdict on Windows) keeps
    both in the pool instead of reporting every test missing there.
    Within a root the candidate carrying the most declared test names
    wins (see the stale-build note below); embedded ".test." count,
    then size, break ties.
    """
    candidates = [
        p
        for p in (ROOT / ".zig-cache" / "o").glob("*/test*")
        if p.is_file()
        and p.suffix in ("", ".exe")
        and p.name in ("test", "test.exe")
        and os.access(p, os.X_OK)
    ]
    # Newest first. The build that just ran in built_test_binaries rewrites
    # nothing on a cache hit, but a fresh compile lands in a new cache dir
    # with the newest mtime; a superseded pair is older. Largest-first was
    # tried here and picked an 85MB stale binary (ReleaseFast build) over
    # the current 54MB Debug pair, reporting its newest tests MISSING.
    candidates.sort(key=lambda p: p.stat().st_mtime, reverse=True)
    # Classify without running: a test binary carries the fully-qualified
    # names of its tests as strings (the runner prints them), so one byte
    # search per candidate picks the pair. Running every cached candidate
    # instead re-ran the suite once per superseded build in the cache --
    # 85 distinct sizes here, each run seconds to ~11s -- which made this
    # gate slower the longer the cache lived. Size must not decide alone:
    # a stale sanitize build (85 MiB, 512 tests) outranked the current
    # debug build (54 MiB, 513 tests) and reported the newest test
    # MISSING on a warm cache, while a filtered subset embeds few names;
    # within a root the candidate carrying the most declared names wins.
    # Rank in one pass per candidate by exact declared-name membership,
    # then embedded ".test." count, then size (newest first above wins
    # any remaining tie). The picked pair is still executed by
    # collected_names, so a binary whose embedded names print nothing
    # fails there, not here.
    needles = [n.encode() for n in sorted(declared or {})]
    markers = (b"main_test.test.", b"engine.digital.test.")
    best: dict[bytes, tuple[int, int, int, Path]] = {}
    for p in candidates:
        data = p.read_bytes()
        hits = data.count(b".test.")
        if not hits:
            continue
        score = sum(1 for n in needles if n in data) if needles else 0
        rank = (score, hits, p.stat().st_size)
        for marker in markers:
            if marker in data and (marker not in best or rank > best[marker][:3]):
                best[marker] = (*rank, p)
    return [best[m][3] for m in markers if m in best]


def _version_scan(_argv: list[str]) -> int | None:
    """Answer a sole --version (exit 0), reject a stray one (exit 2), else None.

    -h/--help wins over a stray --version, mirroring the C harnesses in
    tests/test_utils.h; tokens after -- are positionals, not flags.
    """
    if "--" in _argv:
        _argv = _argv[: _argv.index("--")]
    if _argv == ["--version"]:
        print(f"{PROG} {(ROOT / 'build.zig.zon').read_text(encoding='utf-8').split(chr(34))[1]}")
        return 0
    if "--version" in _argv and "-h" not in _argv and "--help" not in _argv:
        print(f"{PROG}: --version takes no other arguments", file=sys.stderr)
        return 2
    return None


def main(argv=None):
    _rc = _version_scan(sys.argv[1:] if argv is None else list(argv))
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
        "or the run failed, 2 bad invocation.",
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
        help="test binaries to run instead of finding the built ones; "
        "for diffing a captured pair without rebuilding",
    )
    args = parser.parse_args(argv)

    declared = declared_tests()
    if args.no_run:
        collected = {line.strip() for line in sys.stdin if line.strip()}
    else:
        binaries = [Path(a) for a in args.binaries] or built_test_binaries(declared)
        collected = collected_names(binaries)

    # Collected names are fully qualified; a declared name matches as the
    # `.test.<name>` suffix (or the whole name, for anonymous tests the
    # runner names by their enclosing decl).
    def suffixes(full: str) -> set[str]:
        # `...test.<declared>` -> the declared string; anything else is
        # itself (an anonymous test the runner names by its decl).
        return {full.split(".test.", 1)[-1]} if ".test." in full else {full}

    collected_declared = set()
    for full in collected:
        collected_declared.update(suffixes(full))
    missing = sorted(set(declared) - collected_declared)
    extra = sorted(collected_declared - set(declared))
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
