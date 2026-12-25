#!/usr/bin/env python3
r"""Print every declared test name under src/, one per line, sorted.

Names print unescaped, as the runner prints them and FILTER matches
them, decoded by gate_common.zig_unescape so `\n`, `\xHH`, and `\u{...}`
agree with the collection gate and build.zig's -Dtest-filter scan.
"""

import re
import sys
from pathlib import Path

from gate_common import ROOT, gate_parser, main_guard, zig_unescape

PROG = "list_test_names.py"

TEST_DECL = re.compile(r'^\s*test\s+"((?:[^"\\]|\\.)*)"', re.MULTILINE)


def declared_names(root: Path) -> list[str]:
    """Return every declared test name under `root`/`src`, sorted."""
    names: set[str] = set()
    for path in sorted((root / "src").rglob("*.zig")):
        text = path.read_text(encoding="utf-8", errors="replace")
        names.update(zig_unescape(name) for name in TEST_DECL.findall(text))
    return sorted(names)


def main(argv: list[str] | None = None) -> int:
    """Print every declared test name, one per line."""
    parser = gate_parser(
        PROG,
        "Exit status: 0 the names printed, 1 a source file could not be read, 2 bad invocation.",
        description=__doc__,
        argv=argv,
    )
    if isinstance(parser, int):
        return parser
    parser.parse_args(argv)
    sys.stdout.write("".join(f"{name}\n" for name in declared_names(ROOT)))
    return 0


if __name__ == "__main__":
    main_guard(PROG, main)
