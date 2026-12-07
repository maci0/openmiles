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
"""

from __future__ import annotations

import argparse
import re
import shutil
import subprocess
import sys
from pathlib import Path
from typing import NamedTuple

# Walk up for the project marker rather than assuming a fixed depth, so the
# gate runs the same from the repo root, from scripts/, and from a build dir.
for ROOT in Path(__file__).resolve().parents:
    if (ROOT / "build.zig.zon").is_file():
        break
else:  # pragma: no cover - the script always lives inside the repository
    # 1, not 2: nothing about the invocation is wrong, the check cannot run.
    # Every gate reserves 2 for a bad argument.
    print("error: build.zig.zon not found above scripts/", file=sys.stderr)
    sys.exit(1)

WORKFLOWS = ROOT / ".github"

# `run:` as a mapping key, with or without the `-` of a list item, holding
# either an inline scalar or the indicator of a block scalar. The scalar is the
# rest of the line, so a one-line step like `run: make lint` is read as the
# command it runs rather than as the block indicator alone.
RUN_RE = re.compile(r"^(?P<indent>[ \t]*)(?:-[ \t]+)?run:[ \t]*(?P<scalar>.*?)[ \t]*$")
# The step's own `name:`, which is what a finding has to point a reader at. The
# last one seen before the `run:` key belongs to the same step.
NAME_RE = re.compile(r"^[ \t]*(?:-[ \t]+)?name:[ \t]*(?P<name>\S.*?)[ \t]*$")
# The block scalar indicators, with either chomping indicator attached. The
# content is passed to shellcheck as written, so a folded `>` is read as the
# lines it is rather than as the single string YAML would produce; both are
# shell the runner executes line by line.
BLOCK_SCALARS = frozenset({"|", "|-", "|+", ">", ">-", ">+"})
# The shell every `run:` step is checked as. A step that declares no
# `shell:` executes under the runner default, which is bash on Linux and
# pwsh on Windows, so a block on a Windows leg with no shell named is
# checked here as bash and run there as pwsh: the gate's verdict then
# describes a shell that never executes it. `shell_problems` below holds
# every `run:` block to an explicit `shell: bash` (on the step, or as the
# job/workflow `defaults.run.shell`) wherever the workflow names a Windows
# runner, so the checked shell and the executed shell cannot drift apart.
# Set as a directive rather than as a flag so the file handed to shellcheck
# carries it too.
BASH_DIRECTIVE = "# shellcheck shell=bash"
# A runner label that names Windows, where the default shell is pwsh.
WINDOWS_RUNNER_RE = re.compile(r"windows", re.IGNORECASE)
# `shell:` as a mapping key, on a step or under a `defaults.run:` block.
SHELL_RE = re.compile(r"^[ \t]*(?:-[ \t]+)?shell:[ \t]*(?P<shell>\S.*?)[ \t]*$")
# `runs-on:` as a mapping key, including the matrix list a job runs on.
RUNS_ON_RE = re.compile(r"^[ \t]*(?:-[ \t]+)?runs-on:[ \t]*(?P<runner>\S.*?)[ \t]*$")
# A finding as shellcheck reports it against the concatenated script, which
# carries no file name of its own: it is stdin, which it names as `-`.
FINDING_RE = re.compile(
    r"^(?:<stdin>|-):(?P<line>\d+):(?P<column>\d+): (?P<level>\S+): (?P<text>.*)$"
)

PROG = "check_workflow_shell.py"


class Block(NamedTuple):
    """One `run:` step, and where in the concatenated script it starts."""

    # The workflow and the step name, which the finding is reported under.
    label: str
    # 1-based line in the script handed to shellcheck where the body starts.
    start: int


def workflow_files() -> list[Path]:
    """Every YAML file under .github, workflows and dependabot alike.

    dependabot.yml is linted by yamllint for the same reason the workflows are,
    and it grows `run:` blocks of its own as an ecosystem is added; a file that
    is only checked when a step is added by hand is a file that will not be.
    """
    found = sorted(
        path
        for pattern in ("*.yml", "*.yaml")
        for path in WORKFLOWS.rglob(pattern)
        if path.is_file()
    )
    if not found:
        message = f"no workflow files under {WORKFLOWS.relative_to(ROOT)}"
        raise ValueError(message)
    return found


def parse(path: Path) -> tuple[str, list[Block]]:
    """Split one workflow into the script shellcheck reads and where each step is.

    The parser reads the two shapes a `run:` key takes and nothing else, so a
    workflow that used a YAML anchor to build its shell, or an expression for
    the body, is reported rather than passed over: a step the gate cannot read
    is a step nothing checks.
    """
    lines = path.read_text(encoding="utf-8").splitlines()
    parts: list[str] = [BASH_DIRECTIVE]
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
            # `- run:` with nothing after it: either a block scalar whose
            # indicator sits on the next line, or a key with no value at all.
            # Neither is a shell this gate can read.
            message = f"{path.relative_to(ROOT)}:{index + 1}: 'run:' with no shell on the same line"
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
                f"{path.relative_to(ROOT)}:{index}: '{name or 'unnamed step'}' has an "
                "empty run block"
            )
            raise ValueError(message)
        where = f"{path.relative_to(ROOT)}: {name or 'unnamed step'}"
        # A blank line between the blocks keeps a finding's line count readable
        # in shellcheck's own output, and the directive is line 1 of the script
        # whether there is one block or twenty.
        if len(parts) > 1:
            parts.append("")
        parts.append(f"# {where}")
        blocks.append(Block(where, len(parts) + 1))
        parts.extend(body)
    return "\n".join(parts) + "\n", blocks


def _windows_runners(lines: list[str]) -> bool:
    """True when a `runs-on:` value or a matrix `os:` list names Windows.

    The word appears in comments and step text of workflows that never run
    there, so the search is over runner values only: a `runs-on:` line, or
    an `os:` matrix entry (`os: [ubuntu-24.04, windows-2025]` or a `- entry`
    under it), which is what `runs-on: ${{ matrix.os }}` runs on.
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
    """True when a `defaults:` block names `shell: bash`.

    A defaults.run.shell covers steps naming no shell. Match the key under
    a `defaults:` block rather than any shell: line, so a single step's
    shell cannot masquerade as the job-wide default.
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


# `if: matrix.os == '<name>'` on either side of the comparison. A name that
# is not a Windows runner cannot run on the Windows leg; any other condition
# is not read as proof the default cannot reach the step.
_OS_EQ_RE = re.compile(
    r"(?:matrix\.os\s*==\s*['\"][^'\"]*['\"]"
    r"|['\"][^'\"]*['\"]\s*==\s*matrix\.os)"
)


def _step_exempt(cond: str) -> bool:
    return bool(_OS_EQ_RE.search(cond)) and not WINDOWS_RUNNER_RE.search(cond)


def _run_problem(
    path: Path,
    number: int,
    step_name: str,
    step_shell: str | None,
    pending: int | None,
) -> tuple[str | None, int | None]:
    """Judge one `run:` line: the problem it raises now, and the pending
    line a following `shell:` can still answer. A non-bash shell named
    before the block is reported at once; no shell yet defers to close.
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
    """One workflow step as the shell gate reads it: its name, the shell
    it names (before or after its run block), whether an `if:` keeps it off
    every Windows leg, and the line of a run block no shell has answered.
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
        """The problem this step closes with, or None when it named a
        shell, inherits a bash default, or never runs on a Windows leg.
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

    A step opts out of the runner default with its own `shell:`; a job or the
    workflow can set `defaults.run.shell` for every step. Either counts only
    when it names bash. A workflow with no Windows runner has no problem:
    its default is bash already, the shell checked. A step gated with
    `if: matrix.os == '<non-windows>'` never runs on the Windows leg and is
    exempt; any other step in a Windows-matrix workflow is one the default
    can reach, whatever its condition.

    A `shell:` after its step's `run:` still belongs to that step, so a step
    is reported only when the next step (or the file) closes without one.
    """
    if not _windows_runners(lines):
        return []
    bash_default = _has_bash_default(lines)
    problems: list[str] = []
    # A step is a list item: `- name:` (or any `- ` item) opens it and the
    # next item closes it. Its shell may sit before or after the run block.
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

    The first non-blank line sets the block's own indentation, and every line
    indented at least as far belongs to it. A line indented no further ends the
    block, which is the case the sibling `name:` key is in.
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
        if width <= indent:
            break
        if base is None:
            base = width
        body.append(line[base:])
        index += 1
    return body, index


def check(shellcheck: Path, script: str, blocks: list[Block]) -> list[str]:
    """Run shellcheck over one workflow's concatenated script.

    Returns the findings, each rewritten to name the step it came from: the
    script handed to shellcheck is a temporary concatenation, so the line
    number alone points at nothing a reader can open.
    """
    # S603: a fixed argv list with no shell, running the shellcheck resolved
    # below. The only thing reaching stdin is the script built from the
    # workflows in this repository; nothing untrusted reaches argv.
    proc = subprocess.run(  # noqa: S603
        [
            str(shellcheck),
            "--enable=avoid-nullary-conditions,deprecate-which,quote-safe-variables,add-default-case,check-set-e-suppressed,check-extra-masked-returns",
            "--format=gcc",
            "-",
        ],
        input=script,
        capture_output=True,
        encoding="utf-8",
        errors="replace",
        check=False,
        timeout=60,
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
    if proc.returncode not in (0, 1) and not findings:
        # shellcheck exits above 1 on a failure of its own: a bad option, a
        # missing file. The report says so, and no finding list would.
        findings.append(proc.stderr.strip() or f"shellcheck exited {proc.returncode}")
    return findings


def _version_scan(_argv: list[str]) -> int | None:
    """Answer a sole --version (exit 0), reject a stray one (exit 2), else None.

    -h/--help wins over a stray --version, mirroring the C harnesses in
    tests/test_utils.h; tokens after -- are positionals, not flags.
    """
    if "--" in _argv:
        _argv = _argv[: _argv.index("--")]
    if _argv == ["--version"]:
        print(f"{PROG} {(ROOT / 'build.zig.zon').read_text(encoding='utf-8').split(chr(34))[1]}")
        return 0
    if "--version" in _argv and "-h" not in _argv and "--help" not in _argv:
        print(f"{PROG}: --version takes no other arguments", file=sys.stderr)
        return 2
    return None


def main() -> int:
    _rc = _version_scan(sys.argv[1:])
    if _rc is not None:
        return _rc
    parser = argparse.ArgumentParser(
        prog=PROG,
        allow_abbrev=False,
        # The docstring is laid out as prose and a short list of what cannot be
        # read; the default formatter reflows the list into the prose.
        formatter_class=argparse.RawDescriptionHelpFormatter,
        description=__doc__,
        epilog="Exit status: 0 every run block is clean, 1 one is not, 2 bad invocation.",
    )
    parser.add_argument(
        "--version",
        action="store_true",
        help="show this script's version",
    )
    parser.parse_args()

    shellcheck = shutil.which("shellcheck")
    if shellcheck is None:
        print(
            "error: shellcheck not found on PATH; 'make lint' shellchecks "
            "scripts/*.sh and the workflow run blocks",
            file=sys.stderr,
        )
        return 1
    # The findings depend on the analyzer version, so assert the Makefile
    # pin here too: run standalone, any shellcheck on PATH would otherwise
    # be the gate `make check-host-tools` refuses.
    want_sc = re.search(
        r"^SHELLCHECK_VERSION := (\S+)$",
        (ROOT / "Makefile").read_text(encoding="utf-8"),
        re.MULTILINE,
    )
    if want_sc is None:
        print("error: no SHELLCHECK_VERSION in the Makefile", file=sys.stderr)
        return 1
    # S603: a fixed argv list with no shell, running the shellcheck resolved above.
    have_sc = subprocess.run(  # noqa: S603
        [shellcheck, "--version"], capture_output=True, text=True, timeout=60, check=False
    ).stdout
    have_m = re.search(r"^version: (\S+)$", have_sc, re.MULTILINE)
    have_ver = have_m.group(1) if have_m else ""
    if have_ver != want_sc.group(1):
        print(
            f"error: shellcheck {want_sc.group(1)} required, found {have_ver or 'unreadable'} "
            "(see SHELLCHECK_VERSION in the Makefile)",
            file=sys.stderr,
        )
        return 1

    total = 0
    problems: list[str] = []
    for path in workflow_files():
        script, blocks = parse(path)
        total += len(blocks)
        findings = shell_problems(path, path.read_text(encoding="utf-8").splitlines())
        findings += check(Path(shellcheck), script, blocks)
        if findings:
            problems.extend(findings)
            continue
        print(f"{path.relative_to(ROOT)}: {len(blocks)} run block(s) clean")

    if problems:
        print(f"{len(problems)} shellcheck finding(s) in the workflow run blocks:")
        for problem in problems:
            print(f"  {problem}")
        return 1

    print(f"workflow shell: {total} run block(s) shellcheck clean")
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except BrokenPipeError:
        # The reader closed the pipe (`| head`): not a finding and not a
        # traceback. 141 is 128 + SIGPIPE, the code a shell reports for
        # a process killed that way; stderr is left alone so nothing is
        # written into a second closed pipe on the way out.
        sys.stdout = None  # type: ignore[assignment]
        sys.exit(141)
    except (OSError, ValueError) as exc:
        # A file this gate reads is missing or unparsable: the invocation was
        # fine, the check could not run. 1, the code the sibling gates use for
        # the same condition, not a traceback.
        print(f"{PROG}: {exc}", file=sys.stderr)
        sys.exit(1)
