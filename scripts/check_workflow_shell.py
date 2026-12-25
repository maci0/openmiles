#!/usr/bin/env python3
"""Shellcheck the `run:` blocks of the GitHub Actions workflows.

`make lint` shellchecks scripts/*.sh, but a workflow's shell is a second body of
the same code: it unpins the toolchain, cross-checks build.zig.zon against the
tag being released, and reads the PE headers of the shipped DLL. yamllint reads
it as YAML, so a quoting mistake or an unchecked substitution in one of those
blocks parses cleanly and fails on the runner instead, where the fix is a
re-run of a release rather than a commit.

Every `run:` step is extracted verbatim, inline scalar and block scalar alike,
and handed to shellcheck as one bash script per workflow, so the whole set is
checked on every `make lint` and a new step is checked by writing it.

  PARSE       a workflow has no readable `run:` block (a step whose shell is
              assembled from an expression shellcheck cannot read), which
              means a step escaped the gate and has to be named here
  PARSE       a non-blank line dedented to column 0 inside a block scalar:
              YAML ends the scalar there, so the line escapes this gate
              and the workflow may not parse at all
  DRIFT       an `if:` names a `matrix.os` runner the matrix does not
              declare, so the step it gates runs on no leg at all while
              the job still passes on the legs that remain
"""

from __future__ import annotations

import re
import shutil
import subprocess
import sys
from pathlib import Path
from typing import NamedTuple

from gate_common import ROOT, deterministic_env, gate_parser, main_guard, rel_display

WORKFLOWS = ROOT / ".github"

# `run:` as a mapping key, with or without a list item's `-`, holding an
# inline scalar or a block scalar indicator. The scalar is the rest of the
# line, so `run: make lint` reads as the command it runs.
RUN_RE = re.compile(r"^(?P<indent>[ \t]*)(?:-[ \t]+)?run:[ \t]*(?P<scalar>.*?)[ \t]*$")
# The step's `name:`, which findings point readers at; the last one before
# `run:` belongs to the same step.
NAME_RE = re.compile(r"^[ \t]*(?:-[ \t]+)?name:[ \t]*(?P<name>\S.*?)[ \t]*$")
# Block scalar indicators, with either chomping indicator. Content goes to
# shellcheck as written, so a folded `>` is read as its lines, not YAML's
# single string; the runner executes both line by line.
BLOCK_SCALARS = frozenset({"|", "|-", "|+", ">", ">-", ">+"})
# The shell every `run:` step is checked as. A step with no `shell:` runs
# under the runner default (bash on Linux, pwsh on Windows), so on a Windows
# leg it would be checked as bash but run as pwsh. `shell_problems` requires
# an explicit `shell: bash` (step, or job/workflow `defaults.run.shell`)
# wherever a workflow names a Windows runner, so checked and executed shells
# cannot drift. A directive, not a flag, so the script handed to shellcheck
# carries it.
BASH_DIRECTIVE = "# shellcheck shell=bash"
# Names the runner and the step's `env:` provide, declared so
# check-unassigned-uppercase (enabled as in the Makefile's scripts/*.sh gate)
# tells them from typos. `export` declares without a value; the script is
# parsed, never executed. A name the runner adds later belongs here too, or
# its first use fails the gate.
RUNNER_ENV = (
    "export GITHUB_ENV GITHUB_OUTPUT GITHUB_PATH GITHUB_WORKSPACE"
    " RUNNER_TEMP ZIG_VERSION MATRIX_OS TAG"
    " ZIG_CACHE_HIT UV_WHEEL_CACHE_HIT"
)
# A runner label that names Windows, where the default shell is pwsh.
WINDOWS_RUNNER_RE = re.compile(r"windows", re.IGNORECASE)
# `shell:` as a mapping key, on a step or under a `defaults.run:` block.
SHELL_RE = re.compile(r"^[ \t]*(?:-[ \t]+)?shell:[ \t]*(?P<shell>\S.*?)[ \t]*$")
# `runs-on:` as a mapping key, including the matrix list a job runs on.
RUNS_ON_RE = re.compile(r"^[ \t]*(?:-[ \t]+)?runs-on:[ \t]*(?P<runner>\S.*?)[ \t]*$")
# A shellcheck finding against the concatenated script, read from stdin and
# named `-`.
FINDING_RE = re.compile(
    r"^(?:<stdin>|-):(?P<line>\d+):(?P<column>\d+): (?P<level>\S+): (?P<text>.*)$"
)

PROG = "check_workflow_shell.py"


class Block(NamedTuple):
    """One `run:` step, and where in the concatenated script it starts."""

    # Workflow and step name the finding is reported under.
    label: str
    # 1-based line in the script handed to shellcheck where the body starts.
    start: int


def workflow_files() -> list[Path]:
    """Every YAML file under .github, workflows and dependabot alike.

    dependabot.yml is yamllinted like the workflows and may gain `run:`
    blocks as ecosystems are added; checking it only when someone remembers
    means never.

    Raises:
        ValueError: no workflow files under .github.

    """
    found = sorted(
        path
        for pattern in ("*.yml", "*.yaml")
        for path in WORKFLOWS.rglob(pattern)
        if path.is_file()
    )
    if not found:
        message = f"no workflow files under {rel_display(WORKFLOWS)}"
        raise ValueError(message)
    return found


def parse(path: Path) -> tuple[str, list[Block]]:
    """Split one workflow into the script shellcheck reads and where each step is.

    Only the two `run:` shapes are read; a YAML anchor or expression body is
    reported, not passed over, since an unreadable step is unchecked.

    Raises:
        ValueError: a `run:` step has no readable shell on the same line.

    """
    lines = path.read_text(encoding="utf-8").splitlines()
    parts: list[str] = [BASH_DIRECTIVE, RUNNER_ENV]
    blocks: list[Block] = []
    name = ""
    index = 0
    while index < len(lines):
        line = lines[index]
        matched = NAME_RE.match(line)
        if matched:
            name = matched.group("name")
        run = RUN_RE.match(line)
        if run is None:
            index += 1
            continue
        scalar = run.group("scalar")
        indent = len(run.group("indent"))
        if not scalar:
            # Bare `- run:`: an indicator on the next line or no value;
            # neither is readable here.
            message = f"{rel_display(path)}:{index + 1}: 'run:' with no shell on the same line"
            raise ValueError(message)
        if scalar in BLOCK_SCALARS:
            body, index = read_block(lines, index + 1, indent)
        else:
            body = [scalar]
            index += 1
        while body and not body[-1].strip():
            body.pop()
        if not body:
            message = (
                f"{rel_display(path)}:{index}: '{name or 'unnamed step'}' has an empty run block"
            )
            raise ValueError(message)
        where = f"{rel_display(path)}: {name or 'unnamed step'}"
        # Blank lines between blocks keep shellcheck's line numbers readable;
        # the directive stays line 1.
        if len(parts) > 1:
            parts.append("")
        parts.append(f"# {where}")
        blocks.append(Block(where, len(parts) + 1))
        parts.extend(body)
    return "\n".join(parts) + "\n", blocks


def _windows_runners(lines: list[str]) -> bool:
    """Check whether a `runs-on:` value or a matrix `os:` list names Windows.

    The word appears in comments and step text of non-Windows workflows, so
    only runner values are searched: a `runs-on:` line, or an `os:` matrix
    entry (`os: [ubuntu-24.04, windows-2025]` or a `- entry` under it), which
    `runs-on: ${{ matrix.os }}` runs on.
    """
    os_re = re.compile(r"^[ \t]*(?:-[ \t]+)?os:[ \t]*(?P<vals>.*)$")
    in_os_matrix = False
    for line in lines:
        stripped = line.strip()
        if stripped.startswith("#"):
            continue
        m = RUNS_ON_RE.match(line)
        if m and WINDOWS_RUNNER_RE.search(m.group("runner")):
            return True
        vals = os_re.match(line)
        if vals:
            if WINDOWS_RUNNER_RE.search(vals.group("vals")):
                return True
            in_os_matrix = True
            continue
        if in_os_matrix:
            if re.match(r"^[ \t]*-[ \t]+", line):
                if WINDOWS_RUNNER_RE.search(stripped):
                    return True
                continue
            if stripped:
                in_os_matrix = False
    return False


def _has_bash_default(lines: list[str]) -> bool:
    """Check whether a `defaults:` block names `shell: bash`.

    defaults.run.shell covers steps naming no shell. Only a key under
    `defaults:` counts, so one step's shell cannot pass as the default.
    """
    in_defaults = False
    for line in lines:
        if re.match(r"^[ \t]*defaults:[ \t]*$", line):
            in_defaults = True
            continue
        if in_defaults:
            m = SHELL_RE.match(line)
            if m and m.group("shell").strip().strip("\"'") == "bash":
                return True
            if line.strip() and not line[0].isspace():
                in_defaults = False
    return False


# `if: matrix.os == '<name>'`, either side. A non-Windows name keeps the step
# off the Windows leg; no other condition counts as proof.
_OS_EQ_RE = re.compile(
    r"(?:matrix\.os\s*==\s*['\"][^'\"]*['\"]"
    r"|['\"][^'\"]*['\"]\s*==\s*matrix\.os)"
)


def _step_exempt(cond: str) -> bool:
    return bool(_OS_EQ_RE.search(cond)) and not WINDOWS_RUNNER_RE.search(cond)


# A runner named in an `if:` against `matrix.os`, either side, quoted.
_OS_EQ_VALUE_RE = re.compile(
    r"(?:matrix\.os\s*==\s*['\"]([^'\"]+)['\"]"
    r"|['\"]([^'\"]+)['\"]\s*==\s*matrix\.os)"
)


def _matrix_os_entries(lines: list[str]) -> list[str]:
    """List the runners a matrix `os:` declares, in file order.

    Only runner values count, as in `_windows_runners`: an inline list
    (`os: [ubuntu-24.04, windows-2025]`) or one `- entry` per line. A
    comment naming a runner is not a declaration.
    """
    os_re = re.compile(r"^[ \t]*(?:-[ \t]+)?os:[ \t]*(?P<vals>.*)$")
    entries: list[str] = []
    in_os_matrix = False
    for line in lines:
        stripped = line.strip()
        if stripped.startswith("#"):
            continue
        vals = os_re.match(line)
        if vals:
            inline = vals.group("vals").strip()
            if inline.startswith("["):
                entries.extend(
                    value.strip().strip("\"'")
                    for value in inline.strip("[]").split(",")
                    if value.strip()
                )
                in_os_matrix = False
            else:
                in_os_matrix = True
            continue
        if in_os_matrix:
            if re.match(r"^[ \t]*-[ \t]+", line):
                entries.append(stripped[1:].strip().strip("\"'"))
                continue
            if stripped:
                in_os_matrix = False
    return entries


def matrix_problems(path: Path, lines: list[str]) -> list[str]:
    """Report `matrix.os` literals no matrix entry declares.

    A step gated `if: matrix.os == 'ubuntu-24.04'` runs nowhere once the
    matrix line alone is bumped to a newer image: every gated step skips
    on every leg and the job passes on the steps that remain, so lint (or
    the shipped-mode tests) can stop running anywhere with no red step.
    The literals inside `run:` blocks fail loud instead (the wrong branch
    runs a command that refuses), so only `if:` lines are held here.
    """
    declared = _matrix_os_entries(lines)
    if not declared:
        return []
    problems = []
    for number, line in enumerate(lines, 1):
        if line.strip().startswith("#"):
            continue
        cond = re.match(r"^[ \t]*(?:-[ \t]+)?if:[ \t]*(?P<cond>.*)$", line)
        if cond is None:
            continue
        for match in _OS_EQ_VALUE_RE.finditer(cond.group("cond")):
            runner = match.group(1) or match.group(2)
            if runner not in declared:
                problems.append(
                    f"{path}:{number}: 'if:' names runner {runner!r}, which the "
                    f"matrix does not declare ({', '.join(declared)}); the step "
                    "it gates runs on no leg, so bump the matrix and its "
                    "'if:' literals together"
                )
    return problems


def _run_problem(
    path: Path,
    number: int,
    step_name: str,
    step_shell: str | None,
    pending: int | None,
) -> tuple[str | None, int | None]:
    """Judge one `run:` line.

    Returns the problem raised now and the pending line a later `shell:`
    can answer. A non-bash shell named before the block is reported at once;
    no shell yet defers to close.
    """
    label = step_name or "unnamed step"
    if step_shell is not None and step_shell != "bash":
        msg = (
            f"{path}:{number}: '{label}' declares 'shell: {step_shell}' "
            "in a workflow with a Windows runner; this gate shellchecks "
            "every run block as bash, so declare bash or split the step out"
        )
        return msg, None
    if step_shell is None:
        return None, number
    return None, pending


class _Step:
    """One workflow step as the shell gate reads it.

    Its name, the shell it names (before or after its run block), whether
    an `if:` keeps it off every Windows leg, and the line of a run block
    no shell has answered.
    """

    def __init__(self) -> None:
        self.name = ""
        self.shell: str | None = None
        self.exempt = False
        self.pending: int | None = None

    def open(self, line: str) -> None:
        self.shell = None
        self.exempt = False
        self.pending = None
        m = NAME_RE.match(line)
        self.name = m.group("name") if m else ""

    def note(self, line: str) -> None:
        cond = re.match(r"^[ \t]*if:[ \t]*(?P<cond>.*)$", line)
        if cond and _step_exempt(cond.group("cond")):
            self.exempt = True
        shell = SHELL_RE.match(line)
        if shell:
            self.shell = shell.group("shell").strip().strip("\"'")

    def run_line(self, path: Path, number: int) -> tuple[str | None, int | None]:
        """Judge this step's `run:` line (see `_run_problem`)."""
        return _run_problem(path, number, self.name, self.shell, self.pending)

    def close_problem(self, path: Path, *, bash_default: bool) -> str | None:
        """Return the problem this step closes with, or None.

        None when it named a shell, inherits a bash default, or never
        runs on a Windows leg.
        """
        if self.pending is None or self.shell is not None or bash_default or self.exempt:
            return None
        label = self.name or "unnamed step"
        return (
            f"{path}:{self.pending}: '{label}' runs under the pwsh default "
            "on a Windows runner but is checked as bash; add 'shell: bash' "
            "(or defaults.run.shell: bash) so the checked shell is the "
            "executed shell"
        )


def shell_problems(path: Path, lines: list[str]) -> list[str]:
    """Report run blocks a Windows leg executes under pwsh, not bash.

    A step's own `shell:` or a job/workflow `defaults.run.shell` counts only
    when it names bash. Workflows without a Windows runner already default
    to bash. A step gated `if: matrix.os == '<non-windows>'` is exempt; any
    other step in a Windows-matrix workflow can hit the default.

    A `shell:` after `run:` still belongs to its step, so a step is reported
    only when the next step (or EOF) closes it without one.
    """
    if not _windows_runners(lines):
        return []
    bash_default = _has_bash_default(lines)
    problems: list[str] = []
    # A step is a list item (`- name:` or any `- `), closed by the next
    # item. Its shell may sit before or after the run block.
    step = _Step()

    def close() -> None:
        problem = step.close_problem(path, bash_default=bash_default)
        if problem:
            problems.append(problem)

    for number, line in enumerate(lines, 1):
        if re.match(r"^[ \t]*-[ \t]+", line):
            close()
            step.open(line)
            continue
        step.note(line)
        if RUN_RE.match(line):
            problem, step.pending = step.run_line(path, number)
            if problem:
                problems.append(problem)
    close()
    return problems


def read_block(lines: list[str], start: int, indent: int) -> tuple[list[str], int]:
    """Read a block scalar's lines, stripped of the indent that introduces it.

    The first non-blank line sets the block's indentation; lines indented at
    least as far belong to it. A line at or left of the key's indent (e.g. a
    sibling `name:`) ends it. A non-blank line dedented to column 0 cannot
    be a sibling key of a step nested under `jobs:` (whose keys sit at
    column 0 only at the top level, where a bare shell word is not a key):
    it is a dedented block line, which YAML would end the scalar at and
    then fail to parse, so report it instead of silently truncating.

    Raises:
        ValueError: a non-blank line is dedented to column 0 in the block.

    """
    body: list[str] = []
    base: int | None = None
    index = start
    while index < len(lines):
        line = lines[index]
        if not line.strip():
            body.append("")
            index += 1
            continue
        width = len(line) - len(line.lstrip())
        if width == 0 and base is not None and ":" not in line:
            message = (
                f"line {index + 1}: dedented to column 0 inside a 'run:' "
                f"block scalar: {line.strip()!r}; YAML ends the scalar "
                "there, so the line escapes this gate and the workflow "
                "may not parse"
            )
            raise ValueError(message)
        if width <= indent:
            break
        if base is None:
            base = width
        body.append(line[base:])
        index += 1
    return body, index


def shellcheck_enable() -> str:
    """Read the optional checks from the Makefile's SHELLCHECK_ENABLE.

    `make lint` and this gate must enable the same set, declared once in the
    Makefile.

    Raises:
        ValueError: no SHELLCHECK_ENABLE in the Makefile.

    """
    m = re.search(
        r"^SHELLCHECK_ENABLE := (\S+)$",
        (ROOT / "Makefile").read_text(encoding="utf-8"),
        re.MULTILINE,
    )
    if m is None:
        msg = "no SHELLCHECK_ENABLE in the Makefile"
        raise ValueError(msg)
    return m.group(1)


def check(shellcheck: Path, script: str, blocks: list[Block]) -> list[str]:
    """Run shellcheck over one workflow's concatenated script.

    Each finding is rewritten to name its step: the script is a temporary
    concatenation, so its line number alone points at nothing openable.
    """
    # S603: fixed argv, no shell, the shellcheck resolved below. stdin gets
    # only the script built from this repository's workflows; nothing
    # untrusted reaches argv.
    proc = subprocess.run(  # ruff: ignore[subprocess-without-shell-equals-true]
        [
            str(shellcheck),
            "--norc",
            f"--enable={shellcheck_enable()}",
            "--format=gcc",
            "-",
        ],
        input=script,
        capture_output=True,
        encoding="utf-8",
        errors="replace",
        check=False,
        timeout=60,
        env=deterministic_env(),
    )
    findings = []
    for line in proc.stdout.splitlines():
        found = FINDING_RE.match(line)
        if found is None:
            findings.append(line)
            continue
        line_no = int(found.group("line"))
        step = "the workflow"
        for block in reversed(blocks):
            if block.start <= line_no:
                step = block.label
                break
        findings.append(
            f"{step}: {found.group('text')} (script line {line_no}, column {found.group('column')})"
        )
    if proc.returncode not in {0, 1} and not findings:
        # Exit > 1 is shellcheck's own failure (bad option, missing file);
        # report it, since no finding would.
        findings.append(proc.stderr.strip() or f"shellcheck exited {proc.returncode}")
    return findings


def _shellcheck_pin() -> str | None:
    """Return the resolved shellcheck path, or None after reporting why not."""
    shellcheck = shutil.which("shellcheck")
    if shellcheck is None:
        print(
            "error: shellcheck not found on PATH; 'make lint' shellchecks "
            "scripts/*.sh and the workflow run blocks",
            file=sys.stderr,
        )
        return None
    # Findings depend on the analyzer version: assert the Makefile pin so a
    # standalone run cannot use a shellcheck `make check-host-tools` refuses.
    want_sc = re.search(
        r"^SHELLCHECK_VERSION := (\S+)$",
        (ROOT / "Makefile").read_text(encoding="utf-8"),
        re.MULTILINE,
    )
    if want_sc is None:
        print("error: no SHELLCHECK_VERSION in the Makefile", file=sys.stderr)
        return None
    # S603: a fixed argv list with no shell, running the shellcheck resolved above.
    try:
        have_sc = subprocess.run(  # ruff: ignore[subprocess-without-shell-equals-true]
            [shellcheck, "--version"],
            env=deterministic_env(),
            capture_output=True,
            encoding="utf-8",
            errors="replace",
            timeout=60,
            check=False,
        ).stdout
    except (OSError, subprocess.TimeoutExpired) as exc:
        # Name the probe here: the gate's outer handler would report the
        # exception with no operation, and the pin check below would
        # misreport a hang as a version mismatch.
        print(
            f"error: shellcheck --version could not run ({exc}); the pin cannot be verified",
            file=sys.stderr,
        )
        return None
    have_m = re.search(r"^version: (\S+)$", have_sc, re.MULTILINE)
    have_ver = have_m.group(1) if have_m else ""
    if have_ver != want_sc.group(1):
        print(
            f"error: shellcheck {want_sc.group(1)} required, found {have_ver or 'unreadable'} "
            "(see SHELLCHECK_VERSION in the Makefile)",
            file=sys.stderr,
        )
        return None
    return shellcheck


def main() -> int:
    """Run the gate: exit 0 when every run block is clean, 1 when one is not."""
    parser = gate_parser(
        PROG,
        "Exit status: 0 every run block is clean, 1 one is not, 2 bad invocation.",
        description=__doc__,
    )
    if isinstance(parser, int):
        return parser
    parser.parse_args()

    shellcheck = _shellcheck_pin()
    if shellcheck is None:
        return 1

    total = 0
    problems: list[str] = []
    clean: list[str] = []
    for path in workflow_files():
        script, blocks = parse(path)
        total += len(blocks)
        findings = shell_problems(path, path.read_text(encoding="utf-8").splitlines())
        findings += matrix_problems(path, path.read_text(encoding="utf-8").splitlines())
        findings += check(Path(shellcheck), script, blocks)
        if findings:
            problems.extend(findings)
            continue
        clean.append(f"{rel_display(path)}: {len(blocks)} run block(s) clean")

    if problems:
        # stdout stays the clean passing report; buffered per-file lines
        # join the findings on stderr.
        for line in clean:
            print(line, file=sys.stderr)
        print(f"{len(problems)} shellcheck finding(s) in the workflow run blocks:", file=sys.stderr)
        for problem in problems:
            print(f"  {problem}", file=sys.stderr)
        return 1

    for line in clean:
        print(line)

    print(f"workflow shell: {total} run block(s) shellcheck clean")
    return 0


if __name__ == "__main__":
    main_guard(PROG, main)
