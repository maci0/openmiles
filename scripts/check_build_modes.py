#!/usr/bin/env python3
r"""Assert no timing, benchmark, profile or run command uses a non-shipped mode.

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
and is a finding). A `timing:` word inside quotes still times the
line: quoted text is stripped only to find commands, never to judge
flags or timing, so `echo "timing: ..."` beside a bare build cannot
hide it. An indirect step loop (`zig build "$$s" ...`, the filtered
`make test` recipes) names no step literally, so the gate judges its
flags on the raw line instead: an explicit non-shipped
`-Doptimize=` there is a finding, while a bare loop stays audited at
its members' literal lines (the shipped and unoptimized recipes name
ReleaseFast, sanitize, or mss-version 4 themselves). In a workflow
`run:` block an EXIT trap whose `timing:` label names a `zig build`
command times every later command in the block, so a non-shipped
mode after it is a timed figure even though the trap line itself
runs no build. A trap label naming only the step it times
(`timing: test`, `timing: test-v4`) is that named use's own step log,
as in `make check`'s subtarget timing lines; the step's command
line is judged on its mode alone. A label naming any other step, or
no step (`timing: build`), times a later command it does not name,
so a non-shipped mode there is a timed figure under a wrong label.

The gate scans the command lines that produce figures or run shipped
code: Makefile recipes (lines under a target, plus the timed `zig build`
lines in `check`), workflow `run:` blocks, scripts/*.sh, and Python
subprocess argv lists in scripts/*.py (an argv list whose zig element
precedes its build element names a step the shell scan would miss).
Comments are not commands; docstrings and prose naming `zig build`
are not commands either, so a Python
file is scanned only at lines that build an argv list. `zig
build` with no `-Doptimize=` and no named unoptimized step is a
finding; so is a `timing:` line naming a bare `zig build`.

Usage: scripts/check_build_modes.py [file ...]
  With arguments, audit those files instead of the tree.
"""

import re
import sys
from pathlib import Path

from gate_common import ROOT, gate_parser, main_guard, rel_display

PROG = "check_build_modes.py"
SHIPPED = "ReleaseFast"
# `zig build` invocations, quoted or not. The step name follows the
# subcommand; options are the `-Dkey=value` tokens after it. The
# executable may be spelled through a shell or make variable
# (`$ZIG_EXE build`, `$(ZIG) build`, `${ZIG:-zig} build`): the variable
# form names the same command, so the gate judges it the same way
# rather than reading a variable as no command at all.
_ZIG_EXE = r"(?:\bzig\b|\$[({]?[\w]*[Zz][Ii][Gg][\w}:./)-]*)"
ZIG_BUILD_RE = re.compile(_ZIG_EXE + r"\s+build\b(?:\s+[^\s|;&]+)*")
OPTIMIZE_RE = re.compile(r"-Doptimize=([A-Za-z]+)")
STEP_RE = re.compile(_ZIG_EXE + r"\s+build\s+(?:-D\S+\s+)*([A-Za-z][\w-]*)")
# An indirect step (`zig build "$$s"`, from filter_roots.py) names no step
# literally; its members are audited at their own literal lines. Read on
# the raw line: _strip_quoted removes the quoted variable itself. The loop
# itself is still judged on its flags: an explicit non-shipped
# `-Doptimize=` there would silently re-mode every member it runs.
_VARIABLE_STEP_RE = re.compile(_ZIG_EXE + r'\s+build\s+"\$')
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
# The exempt spellings, token-bounded: `-Dmss-version=4` only as the whole
# option value (`4x`/`44` name other surfaces build.zig rejects, so they
# exempt nothing), and `-Dsanitize` only bare or `=true` (`=false` builds
# unsanitized Debug, so exempting it would pass a shipped run in Debug).
# The underscore spelling `-Dmss_version=4` build.zig also accepts counts.
_UNOPTIMIZED_VERSION_RE = re.compile(r"-Dmss[-_]version=4(?:\s|$|[;&|])")
_SANITIZE_RE = re.compile(r"-Dsanitize(?:=true)?(?:\s|$|[;&|])")
# `test-binaries` builds both test roots only to read their embedded
# names (check_test_collection.py); it runs nothing and takes no figure.
# ReleaseFast dead-strips names the optimizer elides, so the collection
# gate builds it in Debug: the names, not a shipped run, are the point.
UNOPTIMIZED_COLLECTION_STEP = "test-binaries"
# build.zig `b.step("...")` names, read by missing_unoptimized_steps below:
# a name here that build.zig never declares exempts nothing, so it is a
# finding itself rather than a standing hole for a future bare run.
BUILD_STEP_RE = re.compile(r'b\.step\("([^"]+)"')
# Read once per process; a mutable holder so the cache needs no global.
_missing_steps: list[tuple[str, ...] | None] = [None]
# Steps that run shipped code only, never the edit loop: `harnesses`
# (compile-check) and `install-harness` (the dlopen run `make harnesses`
# executes). Bare `install-harness` once ran that path in Debug beside
# the ReleaseFast recipe, unfired: the gate never named the step.
SHIPPED_RUN_STEPS = frozenset({"harnesses", "install-harness"})
# A `zig build` on a line that also times it (a `timing:` echo in
# `make check`, or a `time` prefix) produces a figure: shipped mode only.
TIMED_RE = re.compile(r"\btime\b|timing:")


def _join_continuations(commands: list[tuple[int, str]]) -> list[tuple[int, str]]:
    r"""One logical line per trailing-backslash run, named by its first line.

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


def _workflow_commands(text: str) -> list[tuple[int, str]]:
    """Return the command lines of a workflow's `run:` blocks."""
    # Workflow comments are prose, not commands: a `# locale for zig
    # build` line inside a run block must not read as a bare build.
    numbered = list(enumerate(text.splitlines(), 1))
    comment_lines = {n for n, ln in numbered if ln.lstrip().startswith("#")}
    out: list[tuple[int, str]] = []
    in_run = False
    run_indent = 0
    for n, ln in numbered:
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


def line_commands(text: str, path: Path) -> list[tuple[int, str]]:
    """Command lines of `path`: recipes, workflow runs, shell scripts.

    A Python file contributes only the physical lines of an argv list
    that builds `zig build`: the current Python gates pass a fixed
    list to subprocess, so a build element following a zig
    element is the command; docstrings and prose naming the words are
    not. Lists split across lines join like shell continuations, so
    a step or flag on the next physical line is still judged.
    """
    numbered = list(enumerate(text.splitlines(), 1))
    if path.suffix == ".sh":
        keep = [(n, ln) for n, ln in numbered if not ln.lstrip().startswith("#")]
        return _join_continuations(keep)
    if path.name == "Makefile":
        keep = [(n, ln) for n, ln in numbered if ln.startswith("\t")]
        return _join_continuations(keep)
    if path.suffix in {".yml", ".yaml"}:
        return _workflow_commands(text)
    if path.suffix == ".py":
        return _join_continuations(_python_argv_lines(text))
    return _join_continuations(numbered)


def _python_argv_lines(text: str) -> list[tuple[int, str]]:
    """Physical lines of Python argv lists that run `zig build`.

    A bracketed list whose zig element precedes its build element is
    a subprocess command; its lines join into one logical line (first
    line numbers it) so a split step or flag is judged together, and
    the step/flag tokens are rewritten to the shell forms the shared
    checks read. A list naming neither is prose or data, not a command.
    The zig element may be a variable or call holding the executable
    (`zig`, `zig_path`, `checked_zig()`): any element whose name
    carries `zig` before the build element names the same command.
    Either quote style names an element, so a single-quoted argv list
    reads the same as a double-quoted one instead of dodging the gate.
    """
    lines = text.splitlines()
    groups: list[tuple[int, str]] = []
    start = 0
    depth = 0
    buffer: list[str] = []
    for n, ln in enumerate(lines, 1):
        if depth == 0:
            start = n
            buffer = []
        buffer.append(ln)
        depth += ln.count("[") - ln.count("]")
        if depth <= 0 and buffer:
            joined = " ".join(part.strip() for part in buffer)
            if re.search(
                r"""(?:\b\w*zig\w*\b\s*(?:\([^)]*\))?|["']zig["'])[^\[]*["']build["']""", joined
            ):
                step = ""
                opt = ""
                mode = re.search(r"""["']-Doptimize=([A-Za-z]+)["']""", joined)
                if mode:
                    opt = f" -Doptimize={mode.group(1)}"
                tail = re.split(r"""["']build["']""", joined, maxsplit=1)[1]
                step_m = re.search(r"""["']([A-Za-z][\w-]*)["']""", tail)
                if step_m:
                    step = step_m.group(1)
                groups.append((start, f"zig build {step}{opt}"))
            buffer = []
            depth = 0
    return groups


_QUOTED_EXE_RE = re.compile(r"""(['"])([^\s'"]*?[Zz][Ii][Gg][^\s'"]*)\1(\s+build\b)""")


def _strip_quoted(line: str) -> str:
    r"""Line without quoted runs, so help text naming `zig build` is not a command.

    Repeated passes: the Makefile help line splices quoted runs with
    escaped quotes (`'\''zig build harnesses'\'''`), so one pass leaves a
    `zig build` fragment behind. A `printf` line prints its argument,
    so the text inside it is not a command either.
    """
    if line.lstrip().startswith(("@printf", "printf")):
        return ""
    # A quoted executable (`"zig" build`, `"$ZIG_EXE" build`) still runs
    # the quoted word: unquote it before the text-hiding strip below, or
    # the strip reads a real command as help text naming one.
    line = _QUOTED_EXE_RE.sub(r"\2\3", line)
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
    if _missing_steps[0] is None:
        build_zig = ROOT / "build.zig"
        try:
            declared = set(
                BUILD_STEP_RE.findall(build_zig.read_text(encoding="utf-8", errors="replace"))
            )
        except OSError as exc:
            # Unreadable build.zig is not "no steps declared": every
            # exemption would read as dead and the real finding (the
            # unreadable file) would be buried under four false MODE
            # lines. Name the read itself, once. Not cached: a retry
            # after the file is restored must re-read it.
            print(f"cannot read {build_zig}: {exc}", file=sys.stderr)
            return list(UNOPTIMIZED_OK)
        _missing_steps[0] = tuple(sorted(UNOPTIMIZED_OK - declared))
    return list(_missing_steps[0] or ())


class _JudgeContext:
    """What one `zig build` invocation is judged against."""

    def __init__(
        self, shown: str, raw: str, *, timed: bool, variable: bool, segment: str | None = None
    ) -> None:
        """Bind the file, raw line and timing/variable facts.

        `segment` is this invocation's own `;`/`|`/`&`-separated part of
        the raw line: flags are read there, never from a sibling command
        on the same line, or `zig build -Doptimize=ReleaseFast; zig
        build harnesses` would pass the bare second command on the
        first command's mode. `timed` stays line-level: a `timing:`
        echo beside any command on the line times the line.
        """
        self.shown = shown
        self.raw = raw
        self.segment = raw if segment is None else segment
        self.timed = timed
        self.variable = variable


def _mode_problem(ctx: _JudgeContext, lineno: int, step: str) -> str:
    """Report a bare or wrongly-moded invocation of `step`."""
    raw = ctx.raw.strip()
    if step in SHIPPED_RUN_STEPS and not ctx.variable:
        return (
            f"MODE     {ctx.shown}:{lineno}: zig build {step} names no "
            "mode; the shipped steps select ReleaseFast; "
            f"Debug stays in compile-all: {raw}"
        )
    return (
        f"MODE     {ctx.shown}:{lineno}: zig build {step} "
        "names no mode; a figure or run taken from it reads as shipped "
        f"evidence: add -Doptimize={SHIPPED}: {raw}"
    )


def _judge(ctx: _JudgeContext, lineno: int, cmd: str) -> list[str]:
    """Judge one `zig build` invocation against the shipped mode.

    `cmd` is the stripped command text; flags are read from this
    invocation's raw segment as well, because quoting hides neither a
    `-Doptimize=` nor the `timing:` word that times it, but a sibling
    command's flag on the same line must not mode this one. A
    variable-step loop is judged on an explicit mode only: its members
    are audited at their own literal lines, so a bare loop (`test`,
    sanitize, mss-version 4) adds no finding here, but
    `-Doptimize=Debug` on the loop would silently re-mode every
    member it runs.
    """
    raw = ctx.raw
    opt = OPTIMIZE_RE.search(cmd) or OPTIMIZE_RE.search(ctx.segment)
    step_m = STEP_RE.search(cmd)
    step = step_m.group(1) if step_m else ""
    problems: list[str] = []
    if opt is not None:
        exempt = not ctx.timed and (
            _SANITIZE_RE.search(ctx.segment) is not None
            or (opt.group(1) == "Debug" and step in UNOPTIMIZED_OK)
        )
        if opt.group(1) != SHIPPED and not exempt:
            problems.append(
                f"MODE     {ctx.shown}:{lineno}: zig build {step} selects "
                f"-Doptimize={opt.group(1)}, not the shipped {SHIPPED}: "
                f"{raw.strip()}"
            )
    elif ctx.variable:
        pass
    elif ctx.timed or step not in UNOPTIMIZED_OK:
        # Bare: a timed line, or a step that is not a named unoptimized
        # use (and not the sanitize/version-4/collection exemptions
        # below), still needs the shipped mode; an untimed named use
        # with its own mode marker adds nothing.
        named_use = (
            _SANITIZE_RE.search(ctx.segment) is not None
            or _UNOPTIMIZED_VERSION_RE.search(ctx.segment) is not None
        )
        if step == UNOPTIMIZED_COLLECTION_STEP and not ctx.timed:
            named_use = True
        if not named_use:
            problems.append(_mode_problem(ctx, lineno, step))
    return problems


def _line_segment(scan_raw: str, raw: str, raw_matches: list, matches: list, i: int) -> str:
    """Return one invocation's raw segment, or the whole line when the raw scan disagrees."""
    if len(raw_matches) != len(matches):
        return raw
    start = raw_matches[i].start()
    sep = re.search(r"[;|&]", scan_raw[raw_matches[i].end() :])
    end = raw_matches[i].end() + sep.start() if sep else len(scan_raw)
    return scan_raw[start:end]


def _trap_label(raw: str) -> tuple[bool, str | None]:
    """Trap-timing state a line sets: (times all later commands, label step)."""
    if "trap" not in raw or not TIMING_RE.search(raw):
        return False, None
    label_m = TIMING_RE.search(raw)
    label = label_m.group(1) if label_m else ""
    tokens = re.findall(r"[A-Za-z][\w-]*", label.split("$", 1)[0])
    times_all = False
    label_step: str | None = None
    if tokens[:2] == ["zig", "build"]:
        times_all = True
        label_step = tokens[2] if len(tokens) > 2 else ""  # ruff: ignore[magic-value-comparison]
    elif tokens:
        label_step = tokens[0]
    if "zig build" in raw:
        times_all = True
    return times_all, label_step


def _judge_line(shown: str, raw: str, line: str, *, timed: bool, lineno: int) -> list[str]:
    """Judge every `zig build` match on one command line."""
    problems = []
    scan_raw = _QUOTED_EXE_RE.sub(r"\2\3", raw)
    raw_matches = list(ZIG_BUILD_RE.finditer(scan_raw))
    matches = list(ZIG_BUILD_RE.finditer(line))
    for i, m in enumerate(matches):
        segment = _line_segment(scan_raw, raw, raw_matches, matches, i)
        ctx = _JudgeContext(
            shown,
            raw,
            timed=timed,
            variable=bool(_VARIABLE_STEP_RE.search(segment)),
            segment=segment,
        )
        problems += _judge(ctx, lineno, m.group(0))
    if not matches and _VARIABLE_STEP_RE.search(raw):
        ctx = _JudgeContext(shown, raw, timed=timed, variable=True)
        problems += _judge(ctx, lineno, "zig build")
    return problems


def problems_for(path: Path, text: str) -> list[str]:
    """Return every shipped-mode violation in one file's command lines."""
    problems = []
    shown = rel_display(path)
    # An EXIT trap in a workflow run block whose `timing:` label names
    # a `zig build` command times every later command in that block:
    # the trap prints the figure for the step, so a non-shipped mode
    # after it is timed even though quoting hides its `timing:` word.
    # A label naming only a step (`timing: test`) is that named use's
    # own log; the step's line is judged on its mode alone. A label
    # naming any other step, or no step (`timing: build`), times any
    # later `zig build` whose step it does not name: the figure it
    # claims is not that command's own log.
    is_workflow = path.suffix in {".yml", ".yaml"}
    trap_timed = False
    trap_label_step: str | None = None
    for lineno, raw in line_commands(text, path):
        line = _strip_quoted(raw)
        step_m = STEP_RE.search(line)
        step = step_m.group(1) if step_m else ""
        # Timing is judged on the raw line: a quoted `timing:` echo
        # beside the command still produces the figure for it.
        timed = (
            bool(TIMING_RE.search(raw))
            or bool(re.search(r"\btime\s+zig\s+build\b", raw))
            or trap_timed
            or (
                is_workflow
                and trap_label_step is not None
                and bool(ZIG_BUILD_RE.search(line))
                and (not step or step != trap_label_step)
            )
        )
        if "trap" in raw and TIMING_RE.search(raw):
            trap_timed, step_from_label = _trap_label(raw)
            if step_from_label is not None:
                trap_label_step = step_from_label
        # Each match judges the raw segment from its own command to
        # the next shell separator, found by scanning the raw line for
        # the same invocations in order (stripped offsets shift with
        # quotes, so they cannot index the raw line). A raw scan that
        # finds a different count (a separator inside quotes) falls
        # back to the whole line: over-judging flags from a sibling
        # fails closed, under-judging would pass bare.
        # Scan the exe-unquoted raw line (quoted flags stay, for the
        # segment search) so a quoted executable counts as a match
        # here as it does in the stripped line.
        problems += _judge_line(shown, raw, line, timed=timed, lineno=lineno)
    return problems


def default_files() -> list[Path]:
    """Return the files audited when no argument names others."""
    files = [ROOT / "Makefile"]
    files += sorted((ROOT / ".github" / "workflows").glob("*.yml"))
    files += sorted((ROOT / "scripts").glob("*.sh"))
    files += sorted((ROOT / "scripts").glob("*.py"))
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
    parser.add_argument(
        "files", nargs="*", metavar="file", help="files to audit instead of the tree"
    )
    args = parser.parse_args(argv)

    paths = list(map(Path, args.files)) or default_files()
    problems: list[str] = [
        f"MODE     scripts/check_build_modes.py: UNOPTIMIZED_OK names {step!r} "
        "but build.zig declares no such step; the exemption is dead"
        for step in missing_unoptimized_steps()
    ]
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
