#!/usr/bin/env python3
"""Shared plumbing for the scripts/*.py gates: project root and --version."""

import sys
from pathlib import Path

# Walk up for the project marker rather than assuming a fixed depth, so a gate
# runs the same from the repo root, from scripts/, and from a build dir.
for ROOT in Path(__file__).resolve().parents:
    if (ROOT / "build.zig.zon").is_file():
        break
else:  # pragma: no cover - the scripts always live inside the repository
    # 1, not 2: nothing about the invocation is wrong, the check cannot run.
    # Every gate reserves 2 for a bad argument.
    print("error: build.zig.zon not found above scripts/", file=sys.stderr)
    sys.exit(1)


def version_scan(prog: str, root: Path, argv: list[str]) -> int | None:
    """Answer a sole --version (exit 0), reject a stray one (exit 2), else None.

    -h/--help wins over a stray --version, mirroring the C harnesses in
    tests/test_utils.h; tokens after -- are positionals, not flags.
    """
    if "--" in argv:
        argv = argv[: argv.index("--")]
    if argv == ["--version"]:
        print(f"{prog} {(root / 'build.zig.zon').read_text(encoding='utf-8').split(chr(34))[1]}")
        return 0
    if "--version" in argv and "-h" not in argv and "--help" not in argv:
        print(f"{prog}: --version takes no other arguments", file=sys.stderr)
        return 2
    return None
