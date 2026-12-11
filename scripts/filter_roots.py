#!/usr/bin/env python3
"""State which test binary a -Dtest-filter matches in, from the sources.

`make test FILTER=...` runs two test binaries (src/test_root.zig and
src/engine_test_root.zig). Zig's `--summary all` names a per-binary
count on a fresh run and none on a cached one, and its wording can change
with a Zig upgrade, so the summary cannot say which binary a filter
matched in.

This helper answers from the declared test names in each root's own
files, read the way build.zig's filter scan and
scripts/check_test_collection.py read them: the `_ = @import(...)`
list in each root file, plus `@import(...)` entries in any file that
list names (api_modules.zig). It prints one line per root the filter
does NOT match in, naming the binary, before the run (so also on a
cached run). No line means the filter matches in both binaries. It
never reads build output.

Usage: filter_roots.py FILTER

Exit status: 0 answered, 1 a root file could not be read, 2 bad invocation.
"""

import argparse
import re
import sys
from pathlib import Path

from gate_common import ROOT, main_guard, version_scan
from gate_common import zig_unescape as unescape

PROG = "filter_roots.py"

# build.zig's two test roots in run order, with each one's binary name from
# the test-binaries step.
ROOTS = (
    ("test_main", ROOT / "src" / "test_root.zig"),
    ("test_engine", ROOT / "src" / "engine_test_root.zig"),
)
IMPORT_RE = re.compile(r'@import\("([^"]+)"\)')
# The tree's only test-declaration shape, escapes folded as in
# check_test_skips.py: a filter is a plain substring of the printed name.
TEST_RE = re.compile(r'^\s*test\s+"((?:[^"\\]|\\.)*)"', re.MULTILINE)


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
    api_modules.zig (only a tuple of `@import`s) for the C-ABI surface;
    engine_test_root.zig imports engine/utils files with inline tests,
    which name the hub src/root.zig by path (`@import("../root.zig")`),
    so hub tests run in the engine binary. Deduplicated by resolved path.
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
        # Follow only a list file (api_modules.zig): a test file's path
        # imports name siblings whose tests it does not collect; the hub
        # is handled below.
        if _is_list_file(path):
            for relative in _imports_of(path):
                add(path.parent / relative)
    # The hub src/root.zig, named by path from engine root files (test_root
    # files reach it through the openmiles module by name).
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
        usage="%(prog)s [-h] [--version] filter",
        epilog="Exit status: 0 answered, 1 a root file could not be read, 2 bad invocation.",
    )
    parser.add_argument("--version", action="store_true", help="show this script's version")
    # Optional here so an unrecognized flag is named as the error; a required
    # positional makes argparse report the missing FILTER first and never
    # name the mistyped flag (`filter_roots.py --bogus`). The check below
    # keeps exit 2 and the same message.
    parser.add_argument(
        "filter", nargs="?", help="substring of a test name, as passed to -Dtest-filter"
    )
    args = parser.parse_args(argv)
    if args.filter is None:
        parser.error("the following arguments are required: filter")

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
    main_guard(PROG, main)
