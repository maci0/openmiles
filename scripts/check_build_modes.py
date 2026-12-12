#!/usr/bin/env python3
"""Assert no timing, benchmark, profile or run command uses a non-shipped mode.

A figure taken in a mode other than the shipped one is a faster wrong
answer: `zig build` defaults to Debug, so a bare `zig build harnesses`
in a timed `make check` step or a `zig build test -Dsanitize` replayed
as a timing reads as shipped evidence while running unoptimized code.
The shipped mode is ReleaseFast, selected by sibling commands in the
same files (`cross`, `test-shipped`, package_release.sh); the unoptimized
uses that stay are the named list below: the Debug edit loop (`make test`,
`zig build test`), the Debug compile of every artifact (`compile-all`),
and the sanitizer and baseline-ISA runs, each of which tests a mode
Debug cannot. A future bare run named here fails this gate instead of
passing green in the wrong mode.

The gate scans the command lines that produce figures or run shipped
code: Makefile recipes (lines under a target, plus the timed `zig build`
lines in `check`), workflow `run:` blocks, and scripts/*.sh. Comments
are not commands. `zig build` with no `-Doptimize=` and no named
unoptimized step is a finding; so is a `timing:` line naming a bare
`zig build`.

Usage: scripts/check_build_modes.py [file ...]
  With arguments, audit those files instead of the tree.

Exit status: 0 every named command selects the shipped mode or a named
unoptimized use, 1 a command mixes modes without a sign, 2 bad invocation.
"""

import re
import sys
from pathlib import Path

from gate_common import ROOT, gate_parser, main_guard

PROG = "check_build_modes.py"
SHIPPED = "ReleaseFast"
# `zig build` invocations, quoted or not. The step name follows the
# subcommand; options are the `-Dkey=value` tokens after it.
ZIG_BUILD_RE = re.compile(r"\bzig\s+build\b(?:\s+[^\s|;&]+)*")
OPTIMIZE_RE = re.compile(r"-Doptimize=([A-Za-z]+)")
STEP_RE = re.compile(r"\bzig\s+build\s+(?:-D\S+\s+)*([A-Za-z][\w-]*)")
TIMING_RE = re.compile(r"timing:\s*(.*)")
# Steps whose Debug (or sanitized, or baseline-ISA) run is the point:
# the edit loop, the compile-every-artifact gate, the sanitizer gate,
# and the baseline-ISA conversion run. `test` alone is the edit loop;
# `test-shipped` and `test-baseline*` select ReleaseFast themselves and
# are held to it below, not to this list.
UNOPTIMIZED_OK = frozenset({"test", "test-main", "test-engine", "compile-all", "harnesses-compile"})
# `make harnesses` runs native_rib_test, the dlopen path no other run
# reaches: it selects ReleaseFast in its recipe (held below), so the
# make-level name is never read as an unoptimized use.
RUN_TARGETS = frozenset({"harnesses", "test-shipped"})
# Steps that run shipped code only, never the edit loop: `harnesses`
# (compile-check) and `install-harness` (the dlopen run `make harnesses`
# executes). Bare `install-harness` once ran that path in Debug beside
# the ReleaseFast recipe, unfired: the gate never named the step.
SHIPPED_RUN_STEPS = frozenset({"harnesses", "install-harness"})
# A `zig build` on a line that also times it (a `timing:` echo in
# `make check`, or a `time` prefix) produces a figure: shipped mode only.
TIMED_RE = re.compile(r"\btime\b|timing:")


def line_commands(text: str, path: Path) -> list[tuple[int, str]]:
    """Command lines of `path`: recipes, workflow runs, shell scripts."""
    if path.suffix == ".sh":
        return [(n, ln) for n, ln in enumerate(text.splitlines(), 1) if not ln.lstrip().startswith("#")]
    if path.name == "Makefile":
        return [(n, ln) for n, ln in enumerate(text.splitlines(), 1) if ln.startswith("\t")]
    if path.suffix in {".yml", ".yaml"}:
        out: list[tuple[int, str]] = []
        in_run = False
        run_indent = 0
        for n, ln in enumerate(text.splitlines(), 1):
            m = re.match(r"^(\s*)(?:-\s+)?run:\s*(.*)$", ln)
            if m:
                indent = len(m.group(1))
                rest = m.group(2)
                if rest in {"|", "|-", "|+", ">", ">-", ">+"}:
                    in_run, run_indent = True, indent
                else:
                    in_run = False
                    out.append((n, rest))
                continue
            if in_run:
                if ln.strip() and len(ln) - len(ln.lstrip()) <= run_indent:
                    in_run = False
                else:
                    out.append((n, ln))
        return out
    return [(n, ln) for n, ln in enumerate(text.splitlines(), 1)]


def _strip_quoted(line: str) -> str:
    """Line without quoted runs, so help text naming `zig build` is not a command.

    Repeated passes: the Makefile help line splices quoted runs with
    escaped quotes (`'\\''zig build harnesses'\\'''`), so one pass leaves a
    `zig build` fragment behind. A `printf` line prints its argument,
    so the text inside it is not a command either.
    """
    if line.lstrip().startswith(("@printf", "printf")):
        return ""
    prev = None
    while prev != line:
        prev = line
        line = re.sub(r"'[^']*'", "", line)
        line = re.sub(r'"[^"]*"', "", line)
    return line


def display_path(path: Path) -> str:
    """Return `path` relative to the tree root, or the path itself."""
    try:
        return str(path.relative_to(ROOT))
    except ValueError:
        return str(path)


def problems_for(path: Path, text: str) -> list[str]:
    """Return every shipped-mode violation in one file's command lines."""
    problems = []
    shown = display_path(path)
    for lineno, raw in line_commands(text, path):
        line = _strip_quoted(raw)
        # A `timing:` echo names the command it just ran; that command is
        # on the same recipe line, so the bare-command check below covers
        # it. A timed bare build is a figure: shipped mode only.
        timed = bool(TIMING_RE.search(line)) or bool(re.search(r"(^|[;&|]\s*)time\s+zig\s+build\b", line))
        for m in ZIG_BUILD_RE.finditer(line):
            cmd = m.group(0)
            opt = OPTIMIZE_RE.search(cmd)
            step_m = STEP_RE.search(cmd)
            step = step_m.group(1) if step_m else ""
            if opt is not None:
                if opt.group(1) != SHIPPED and not (
                    step in {"test", "test-main", "test-engine"} or "-Dsanitize" in cmd
                ):
                    problems.append(
                        f"MODE     {shown}:{lineno}: zig build {step} selects "
                        f"-Doptimize={opt.group(1)}, not the shipped {SHIPPED}: {raw.strip()}"
                    )
                continue
            if "-Dsanitize" in cmd:
                continue
            if step in UNOPTIMIZED_OK and not timed:
                continue
            if step in SHIPPED_RUN_STEPS:
                problems.append(
                    f"MODE     {shown}:{lineno}: zig build {step} names no "
                    f"mode; the shipped steps select {SHIPPED}; "
                    f"Debug stays in compile-all: {raw.strip()}"
                )
                continue
            if timed or step.startswith("test-baseline"):
                problems.append(
                    f"MODE     {shown}:{lineno}: zig build {step} "
                    f"names no mode; a figure or run taken from it reads as shipped "
                    f"evidence: add -Doptimize={SHIPPED}: {raw.strip()}"
                )
    return problems


def default_files() -> list[Path]:
    """Return the files audited when no argument names others."""
    files = [ROOT / "Makefile"]
    files += sorted((ROOT / ".github" / "workflows").glob("*.yml"))
    files += sorted((ROOT / "scripts").glob("*.sh"))
    return files


def main(argv: list[str] | None = None) -> int:
    """Run the gate over the named files, or the tree's commands by default."""
    parser = gate_parser(
        PROG,
        "Exit status: 0 every timed or run command selects the shipped mode "
        "or a named unoptimized use, 1 a command mixes modes, 2 bad invocation.",
        description=__doc__,
        argv=argv,
    )
    if isinstance(parser, int):
        return parser
    parser.add_argument("files", nargs="*", metavar="file", help="files to audit instead of the tree")
    args = parser.parse_args(argv)

    paths = [Path(a) for a in args.files] or default_files()
    problems: list[str] = []
    for path in paths:
        try:
            text = path.read_text(encoding="utf-8", errors="replace")
        except OSError as exc:
            problems.append(f"MODE     cannot read {path}: {exc}")
            continue
        problems += problems_for(path, text)
    for problem in problems:
        print(problem, file=sys.stderr)
    if problems:
        print(f"{len(problems)} command(s) take a figure or run in a mode other than {SHIPPED}")
        return 1
    print(
        f"every timed or run command selects {SHIPPED} or is a named unoptimized use "
        "(edit loop, compile-all, sanitize, baseline)"
    )
    return 0


if __name__ == "__main__":
    main_guard(PROG, main)
