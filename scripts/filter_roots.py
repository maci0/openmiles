#!/usr/bin/env python3
"""State which test binary a -Dtest-filter matches in, from the sources.

`make test FILTER=...` runs two test binaries (src/test_root.zig and
src/engine_test_root.zig). Zig's `--summary all` names a per-binary
count on a fresh run and prints no count at all on a cached one, so the
recipes used to grep the summary's wording to print a "matched in one
binary only" note. That grep is wrong twice over: a cached run carries
neither "N pass" line, so the note fired even when the filter matched
in both binaries, and it keys on printed wording a Zig upgrade can
rename, after which it passes checking nothing.

This helper answers the same question from the declared test names in
each root's own files, read the way build.zig's filter scan and
scripts/check_test_collection.py read them: the `_ = @import(...)`
list in each root file, plus `@import(...)` entries in any file that
list names (api_modules.zig). It prints one line per root the filter
does NOT match in, naming the binary, so a filtered run states which
binary ran zero tests before the run (and therefore also on a cached
run, where the summary states nothing). No line means the filter
matches in both binaries. It never reads build output, so no summary
wording can silently retire it.

Usage: filter_roots.py FILTER

Exit status: 0 answered, 1 a root file could not be read, 2 bad invocation.
"""

import argparse
import re
import sys
from pathlib import Path

from gate_common import ROOT, version_scan

PROG = "filter_roots.py"

# The two test roots build.zig drives, in run order, with the binary
# name each is installed under by the test-binaries step.
ROOTS = (
    ("test_main", ROOT / "src" / "test_root.zig"),
    ("test_engine", ROOT / "src" / "engine_test_root.zig"),
)
IMPORT_RE = re.compile(r'@import\("([^"]+)"\)')
# The only test-declaration shape the tree uses, read with its escapes
# folded the way check_test_skips.py folds them: a filter is a plain
# substring of the name the runner prints, backslashes and all.
TEST_RE = re.compile(r'^\s*test\s+"((?:[^"\\]|\\.)*)"', re.MULTILINE)


def unescape(name: str) -> str:
    """Fold Zig string escapes the way the test runner prints the name."""
    out = []
    i = 0
    while i + 1 < len(name):
        if name[i] == "\\":
            out.append(name[i + 1])
            i += 2
        else:
            out.append(name[i])
            i += 1
    if i < len(name):
        out.append(name[i])
    return "".join(out)


def _imports_of(path: Path) -> list[str]:
    """Path imports a file names, or [] when it cannot be read."""
    try:
        text = path.read_text(encoding="utf-8", errors="replace")
    except OSError:
        return []
    return IMPORT_RE.findall(text)


def root_files(root_file: Path) -> list[Path]:
    """Files whose `test` blocks a root collects, read from the roots.

    test_root.zig imports its test files directly and walks
    api_modules.zig (a file that is only a tuple of `@import`s) for the
    C-ABI surface; engine_test_root.zig imports the engine/utils files
    that carry inline tests, and those files name the shared hub
    src/root.zig by path (`@import("../root.zig")`), so a test landing
    in the hub runs in the engine binary. The result is deduplicated
    by resolved path, so both roots naming the hub is harmless.
    """
    files: list[Path] = []
    seen: set[Path] = set()

    def add(path: Path) -> None:
        resolved = path.resolve()
        if resolved not in seen:
            seen.add(resolved)
            files.append(resolved)

    base = root_file.parent
    listed = []
    for relative in _imports_of(root_file):
        path = base / relative
        if path.resolve() == root_file.resolve():
            continue
        add(path)
        listed.append(path.resolve())
    for path in listed:
        # Only a list file (api_modules.zig: nothing beside its tuple
        # of imports) is followed: a test file's own path imports name
        # module siblings whose tests are not collected through it,
        # and the shared hub is the one named sibling every engine
        # file reaches by path, handled below.
        if _is_list_file(path):
            for relative in _imports_of(path):
                add(path.parent / relative)
    # The shared hub src/root.zig, named by path from engine/utils
    # files in the engine root's list (never from the test_root files,
    # which reach it through the openmiles module by name).
    hub = (ROOT / "src" / "root.zig").resolve()
    for path in files[:]:
        if hub in {(path.parent / rel).resolve() for rel in _imports_of(path)}:
            add(hub)
    return files


def _is_list_file(path: Path) -> bool:
    """True for a file that is only a tuple of `@import`s (api_modules.zig)."""
    try:
        text = path.read_text(encoding="utf-8", errors="replace")
    except OSError:
        return False
    imports = IMPORT_RE.findall(text)
    return bool(imports) and text.count("@import(") == len(imports)


def root_matches(root_file: Path, needle: str) -> bool:
    """True when a declared test name in this root's files contains needle."""
    for path in root_files(root_file):
        try:
            text = path.read_text(encoding="utf-8", errors="replace")
        except OSError:
            continue
        for match in TEST_RE.finditer(text):
            if needle in unescape(match.group(1)):
                return True
    return False


def main(argv: list[str] | None = None) -> int:
    """Print one line per binary the filter does not match in."""
    _rc = version_scan(PROG, ROOT, sys.argv[1:] if argv is None else list(argv))
    if _rc is not None:
        return _rc
    parser = argparse.ArgumentParser(
        prog=PROG,
        allow_abbrev=False,
        formatter_class=argparse.RawDescriptionHelpFormatter,
        description=__doc__,
        epilog="Exit status: 0 answered, 1 a root file could not be read, 2 bad invocation.",
    )
    parser.add_argument("--version", action="store_true", help="show this script's version")
    parser.add_argument("filter", help="substring of a test name, as passed to -Dtest-filter")
    args = parser.parse_args(argv)

    try:
        for root_file in (path for _, path in ROOTS):
            root_file.read_text(encoding="utf-8")
    except OSError as exc:
        print(f"{PROG}: cannot read a test root: {exc}", file=sys.stderr)
        return 1

    for binary, root_file in ROOTS:
        if not root_matches(root_file, args.filter):
            print(
                f"note: filter '{args.filter}' matched no test in {binary} "
                "(0 run there); the summary count is the other binary only"
            )
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except BrokenPipeError:
        sys.stdout = None  # type: ignore[assignment]
        sys.exit(141)
