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
the `-Dmss-version=4` surface (`test-v4`, debug messages on), the
sanitizer and baseline-ISA runs, and the test-name collection build
(`test-binaries`, which runs nothing), each of which tests a mode
Debug cannot. Every other bare `zig build` is a finding: it names no mode,
so it builds Debug beside a shipped sibling. A future bare run named
here fails this gate instead of passing green in the wrong mode.
Physical lines joined by a trailing
`\\` are audited as one logical line (the first physical line's number
names it), or a split `-Doptimize=` would dodge the gate; the
unoptimized exemptions bind only on an untimed command and only for
the exemptions' own mode (`-Doptimize=Debug` on the edit loop;
`-Doptimize=ReleaseSafe` there is a timed-figure mode, not the loop's,
and is a finding).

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
# An indirect step (`zig build "$$s"`, from filter_roots.py) names no step
# literally; audited at its members' own lines, not at the loop. Read on
# the raw line: _strip_quoted removes the quoted variable itself.
_VARIABLE_STEP_RE = re.compile(r'zig\s+build\s+"\$')
TIMING_RE = re.compile(r"timing:\s*(.*)")
# Steps whose Debug (or sanitized, or baseline-ISA) run is the point:
# the edit loop, the compile-every-artifact gate, the sanitizer gate,
# and the baseline-ISA conversion run. `test` alone is the edit loop;
# `test-shipped` and `test-baseline*` select ReleaseFast themselves and
# are held to it below, not to this list. Bare only untimed; a timed
# `-Doptimize=Debug` on these steps is a finding (see problems_for).
UNOPTIMIZED_OK = frozenset({"test", "test-main", "test-engine", "compile-all"})
# A bare `zig build test` whose line also carries -Dmss-version=4 builds
# the pre-5.0 surface, never shipped at any optimize mode, so no
# -Doptimize=ReleaseFast can make it a shipped figure; the suite-not-
# shipped problem it would otherwise trip is named by its make target.
UNOPTIMIZED_VERSION = "4"
# `test-binaries` builds both test roots only to read their embedded
# names (check_test_collection.py); it runs nothing and takes no figure.
# ReleaseFast dead-strips names the optimizer elides, so the collection
# gate builds it in Debug: the names, not a shipped run, are the point.
UNOPTIMIZED_COLLECTION_STEP = "test-binaries"
# build.zig `b.step("...")` names, read by missing_unoptimized_steps below:
# a name here that build.zig never declares exempts nothing, so it is a
# finding itself rather than a standing hole for a future bare run.
BUILD_STEP_RE = re.compile(r'b\.step\("([^"]+)"')
_missing_steps: list[str] | None = None
# Steps that run shipped code only, never the edit loop: `harnesses`
# (compile-check) and `install-harness` (the dlopen run `make harnesses`
# executes). Bare `install-harness` once ran that path in Debug beside
# the ReleaseFast recipe, unfired: the gate never named the step.
SHIPPED_RUN_STEPS = frozenset({"harnesses", "install-harness"})
# A `zig build` on a line that also times it (a `timing:` echo in
# `make check`, or a `time` prefix) produces a figure: shipped mode only.
TIMED_RE = re.compile(r"\btime\b|timing:")


def _join_continuations(commands: list[tuple[int, str]]) -> list[tuple[int, str]]:
    """One logical line per trailing-backslash run, named by its first line.

    A recipe or `run:` block split across physical lines (`zig build \\`
    then `-Doptimize=...`) is one command; auditing the pieces separately
    reads the first as bare and misses the flag on the second, or the
    reverse for a timed bare build.
    """
    joined: list[tuple[int, str]] = []
    for lineno, line in commands:
        if joined and joined[-1][1].endswith("\\"):
            first, prev = joined[-1]
            joined[-1] = (first, prev[:-1] + line)
        else:
            joined.append((lineno, line))
    return joined


def line_commands(text: str, path: Path) -> list[tuple[int, str]]:
    """Command lines of `path`: recipes, workflow runs, shell scripts."""
    if path.suffix == ".sh":
        return _join_continuations(
            [(n, ln) for n, ln in enumerate(text.splitlines(), 1) if not ln.lstrip().startswith("#")]
        )
    if path.name == "Makefile":
        return _join_continuations(
            [(n, ln) for n, ln in enumerate(text.splitlines(), 1) if ln.startswith("\t")]
        )
    if path.suffix in {".yml", ".yaml"}:
        # Workflow comments are prose, not commands: a `# locale for zig
        # build` line inside a run block must not read as a bare build.
        comment_lines = {
            n for n, ln in enumerate(text.splitlines(), 1) if ln.lstrip().startswith("#")
        }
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
                elif n not in comment_lines:
                    out.append((n, ln))
        return _join_continuations(out)
    return _join_continuations([(n, ln) for n, ln in enumerate(text.splitlines(), 1)])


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


def missing_unoptimized_steps() -> list[str]:
    """UNOPTIMIZED_OK names build.zig never declares; the exemption is dead.

    Read once per process: a name with no b.step declaration exempts
    nothing, so the gate fails naming it instead of listing a step that
    build.zig does not have.
    """
    global _missing_steps
    if _missing_steps is None:
        try:
            declared = set(BUILD_STEP_RE.findall((ROOT / "build.zig").read_text(encoding="utf-8", errors="replace")))
        except OSError:
            declared = set()
        _missing_steps = sorted(UNOPTIMIZED_OK - declared)
    return list(_missing_steps)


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
        timed = bool(TIMING_RE.search(line)) or bool(re.search(r"\btime\s+zig\s+build\b", line))
        for m in ZIG_BUILD_RE.finditer(line):
            if _VARIABLE_STEP_RE.search(raw):
                continue
            cmd = m.group(0)
            opt = OPTIMIZE_RE.search(cmd)
            step_m = STEP_RE.search(cmd)
            step = step_m.group(1) if step_m else ""
            if opt is not None:
                # An exemption names a mode, not any non-shipped mode: the
                # edit loop's explicit form is Debug, untimed. A timed
                # `-Doptimize=Debug`/`ReleaseSafe` test run produces a
                # figure in a non-shipped mode, so it cannot hide there;
                # `-Dsanitize` likewise exempts only untimed (its own
                # gate, never a figure).
                exempt = not timed and (
                    "-Dsanitize" in cmd
                    or (opt.group(1) == "Debug" and step in {"test", "test-main", "test-engine", "compile-all"})
                )
                if opt.group(1) != SHIPPED and not exempt:
                    problems.append(
                        f"MODE     {shown}:{lineno}: zig build {step} selects "
                        f"-Doptimize={opt.group(1)}, not the shipped {SHIPPED}: {raw.strip()}"
                    )
                continue
            if "-Dsanitize" in cmd and not timed:
                continue
            if f"-Dmss-version={UNOPTIMIZED_VERSION}" in cmd and not timed:
                continue
            if step == UNOPTIMIZED_COLLECTION_STEP and not timed:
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
    for step in missing_unoptimized_steps():
        problems.append(
            f"MODE     scripts/check_build_modes.py: UNOPTIMIZED_OK names {step!r} "
            "but build.zig declares no such step; the exemption is dead"
        )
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
        print(
            f"{len(problems)} command(s) take a figure or run in a mode other than {SHIPPED}",
            file=sys.stderr,
        )
        return 1
    print(
        f"every timed or run command selects {SHIPPED} or is a named unoptimized use "
        "(edit loop, compile-all, sanitize, baseline)"
    )
    return 0


if __name__ == "__main__":
    main_guard(PROG, main)
