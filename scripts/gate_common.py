#!/usr/bin/env python3
"""Shared plumbing for the scripts/*.py gates: project root and --version."""

import os
import signal
import subprocess
import sys
from collections.abc import Callable
from pathlib import Path

# Python ignores SIGPIPE, so a reader closing the pipe (`| head`) surfaces as
# BrokenPipeError. The gates' handlers catch that only for output large enough
# to flush during the run; a smaller report stays buffered until interpreter
# shutdown, where the flush raises outside the handler and the process exits
# 120 with an "Exception ignored" traceback fragment on stderr. Restoring the
# default disposition makes the kernel kill the gate with SIGPIPE on flush --
# exit 141 in a shell, no stderr -- for every output size and for --help too.
# SIGPIPE does not exist on Windows, where the BrokenPipeError handlers still
# apply. Only gate processes import this module, so the disposition it sets is
# each gate's own.
if hasattr(signal, "SIGPIPE"):
    signal.signal(signal.SIGPIPE, signal.SIG_DFL)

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


def deterministic_env(extra: dict[str, str] | None = None) -> dict[str, str]:
    """Environment for gate compiler subprocesses, pinned like the Makefile.

    A gate run directly (`python3 scripts/check_header.py`) inherits the
    host's LC_ALL/TZ/SOURCE_DATE_EPOCH and any CFLAGS-family variable clang
    honours, so its verdict can differ from the same gate under `make lint`
    for no source reason. Pin collation and timezone, pin the epoch to 0
    when the caller has not set one (the gate objects are throwaway and
    -Wdate-time rejects __DATE__ anyway), and drop the variables a host
    commonly exports to steer a compiler, so the direct and make paths
    compile identically.
    """
    env = dict(os.environ)
    env.update({"LC_ALL": "C", "TZ": "UTC", "PYTHONHASHSEED": "0"})
    if not env.get("SOURCE_DATE_EPOCH"):
        env["SOURCE_DATE_EPOCH"] = "0"
    for var in (
        "CFLAGS",
        "CPPFLAGS",
        "LDFLAGS",
        "CC",
        "CXX",
        "CPATH",
        "C_INCLUDE_PATH",
        "OBJC_INCLUDE_PATH",
        "LIBRARY_PATH",
        "SOURCE_DATE_EPOCH_LOCAL",
    ):
        if var != "SOURCE_DATE_EPOCH":
            env.pop(var, None)
    if extra:
        env.update(extra)
    return env


def prefix_map_flags(*paths: Path) -> list[str]:
    """Clang flags mapping each given absolute path to `.` in debug info.

    A `zig cc -c` compile records the source and include paths it was handed
    in the object's DWARF (comp_dir and the file table), so the same TU
    compiled from two checkout paths -- or with its temporary unit under a
    different `$TMPDIR` -- produces different objects. Mapping the tree root
    and the scratch directory out makes those objects path-independent, the
    `-ffile-prefix-map` half of reproducible-builds.org practice; the shipped
    binaries get the same guarantee from `.strip`, this keeps the gate
    objects comparable too.
    """
    return [f"-ffile-prefix-map={path.resolve()}=." for path in paths]


def zig_unescape(name: str) -> str:
    r"""Fold Zig string escapes the way the test runner prints the name.

    Only simple escapes are read: `\\n` in a test name reads as `n` and
    reports as missing, not as a pass.
    """
    out: list[str] = []
    i = 0
    while i < len(name):
        if name[i] == "\\" and i + 1 < len(name):
            out.append(name[i + 1])
            i += 2
        else:
            out.append(name[i])
            i += 1
    return "".join(out)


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


def main_guard(prog: str, main: Callable[[], int], fail_code: int = 1) -> None:
    """Run `main`, mapping a closed pipe to 141 and an unreadable input to `fail_code`.

    141 is 128 + SIGPIPE; stderr is left alone so nothing is written into a
    second closed pipe on the way out. SubprocessError covers a bounded
    subprocess (zig version/compile) timing out or failing to exec --
    TimeoutExpired is a SubprocessError, not an OSError.
    """
    try:
        sys.exit(main())
    except BrokenPipeError:
        sys.stdout = None  # type: ignore[assignment]
        sys.exit(141)
    except (OSError, ValueError, subprocess.SubprocessError) as exc:
        print(f"{prog}: {exc}", file=sys.stderr)
        sys.exit(fail_code)
