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

import re
import sys
from collections.abc import Callable
from pathlib import Path

from gate_common import ROOT, gate_parser, main_guard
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
    """Path imports a file names.

    An unreadable listed file raises instead of returning []: a root
    import nobody can read must fail the helper closed, never read as
    "this root matches no test" (which would print a false 0-run note
    and hide a real match). Root files are checked before this runs;
    every file reached here is one a root import named.
    """
    text = path.read_text(encoding="utf-8", errors="replace")
    return IMPORT_RE.findall(text)


def _is_path_import(relative: str) -> bool:
    """True when an `@import` names a file beside its importer.

    Builtin imports ("std", "builtin") name no file; treating one as a
    missing listed file would fail every root closed. A path import
    that names a missing file still raises when read, failing closed.
    """
    return "/" in relative or relative.endswith(".zig")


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
        if not _is_path_import(relative):
            continue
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
            _add_list_file_imports(path, add)
    # The hub src/root.zig, named by path from engine root files (test_root
    # files reach it through the openmiles module by name).
    hub = (ROOT / "src" / "root.zig").resolve()
    for path in files.copy():
        if hub in {(path.parent / rel).resolve() for rel in _imports_of(path)}:
            add(hub)
    return files


def _add_list_file_imports(path: Path, add: Callable[[Path], None]) -> None:
    """Add the path imports a list file (api_modules.zig) names."""
    for relative in _imports_of(path):
        if not _is_path_import(relative):
            continue
        add(path.parent / relative)


def _is_list_file(path: Path) -> bool:
    """True for a file that is only a tuple of `@import`s (api_modules.zig).

    Only called on files `_imports_of` already read, so an OSError here
    is the same unreadable file failing closed, not a "not a list file".
    """
    text = path.read_text(encoding="utf-8", errors="replace")
    imports = IMPORT_RE.findall(text)
    return bool(imports) and text.count("@import(") == len(imports)


def root_matches(root_file: Path, needle: str) -> bool:
    """True when a declared test name in this root's files contains needle.

    An unreadable file raises: reading it as "no match" would print a
    false 0-run note for this root and could mask the only binary the
    filter matches in. The caller names the file and fails closed.
    """
    for path in root_files(root_file):
        text = path.read_text(encoding="utf-8", errors="replace")
        for match in TEST_RE.finditer(text):
            if needle in unescape(match.group(1)):
                return True
    return False


def main(argv: list[str] | None = None) -> int:
    """Print one line per binary the filter does not match in."""
    parser = gate_parser(
        PROG,
        "Exit status: 0 answered, 1 a root file could not be read, 2 bad invocation.",
        description=__doc__,
        argv=argv,
    )
    if isinstance(parser, int):
        return parser
    parser.usage = "%(prog)s [-h] [--version] filter"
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

    try:
        matches = [(binary, root_matches(root_file, args.filter)) for binary, root_file in ROOTS]
    except OSError as exc:
        print(f"{PROG}: cannot read a file a test root imports: {exc}", file=sys.stderr)
        return 1
    for binary, matched in matches:
        if not matched:
            print(
                f"note: filter '{args.filter}' matched no test in {binary} "
                "(0 run there); the summary count is the other binary only"
            )
    return 0


if __name__ == "__main__":
    main_guard(PROG, main)
