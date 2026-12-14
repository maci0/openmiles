#!/usr/bin/env python3
"""Assert no conditional test skip goes unnamed by the gate.

`zig build test --summary all` reports only a skipped count, so
`make test` prints scripts/print_test_skips.sh before the run: one note
per `error.SkipZigTest` site whose condition holds in this configuration.
That list is hand-maintained: a new conditional skip nobody adds to it
shows only as a count, and a green gate stops stating which tests it did
not run.
A plain `return;` guard at a test's top is the same skip with no
count: this gate reports each one before any check runs, so the rewrite
is `error.SkipZigTest` (then named above), never a bare return.

This gate reads every `error.SkipZigTest` site under src/, takes the
test name each guarded block declares, and asserts that name appears in
scripts/print_test_skips.sh. A site whose test is named nowhere there
fails here, so the fix is the note, never a weaker gate. A name the
script prints that no site declares is reported too: a stale note claims
a test that ran was skipped. Comments are not code, so a mention of
SkipZigTest in a comment does not count as a site. The arch list in
the probe is held to the relative_reloc_type switch in
src/utils/dynlib.zig the same way, so an arch added there without a
probe spelling fails here instead of printing a skip note for a test
that ran.

A non-default -Dmss-version step (ci.yml's v4 run and `make check`'s
`test-v4` step) skips a different set: the v8+ channel_mask test skips
there while the Miles 6 and pre-9 preference tests run. Its block must
print the channel_mask note and filter the two default-only notes, or a
green v4 run states skips that did not happen and hides the one that
did. Both copies are held here, so one dropping its note or filter
fails `make lint` instead of only the copy that still states it.

"""

import re
import sys
from pathlib import Path

from gate_common import ROOT, gate_parser, main_guard, rel_display
from gate_common import zig_unescape as unescape

PROG = "check_test_skips.py"


NOTES = ROOT / "scripts" / "print_test_skips.sh"
DYNLIB = ROOT / "src" / "utils" / "dynlib.zig"
TEST_DECL_RE = re.compile(r'^\s*test\s+"((?:[^"\\]|\\.)*)"', re.MULTILINE)
# Anonymous/decl-ref tests carry no string name, so skip_sites() cannot
# attribute a SkipZigTest inside one to a note. Held here as in
# check_test_collection.py: name the test `test "..."` instead.
ANON_TEST_DECL_RE = re.compile(r"^\s*test\s+(?:\{|[A-Za-z_][\w.]*\s*\{)", re.MULTILINE)
SKIP_PREFIX = "return error.SkipZigTest"

# zig arch -> the uname -m spellings that may name it. print_test_skips.sh
# keys on uname -m, so an arch missing there reads as "no named RELATIVE
# relocation" and prints a skip note for a test that ran, teaching readers
# to discount real notes. Every arch the relative_reloc_type switch names
# must be named in the probe. 32-bit arches (x86, arm/thumb, riscv32,
# powerpc, sparc) are included: dynlib.zig gives them numeric RELATIVE
# values so their tests run, while the probe's separate known-64-bit list
# still decides the phoff note (a 32-bit phoff is narrower than 64 bits).
# Each spelling is held by substring containment in the probe's case
# pattern line, so a glob spelling is held by its prefix.
ARCH_UNAME = {
    "x86_64": ("x86_64", "amd64"),
    "x86": ("i386", "i486", "i586", "i686", "x86"),
    "aarch64": ("aarch64", "arm64"),
    "arm": ("arm", "armhf", "armv7", "armeb"),  # armv6l/armv7l held by probe's armv6*/armv7* globs
    "armeb": ("armeb",),
    "thumb": ("thumb", "thumbv7l"),
    "thumbeb": ("thumbeb",),
    "riscv64": ("riscv64",),
    "riscv32": ("riscv32",),
    "powerpc64": ("ppc64", "powerpc64", "ppc64le", "powerpc64le"),
    "powerpc": ("ppc", "powerpc"),
    "loongarch64": ("loongarch64",),
    "sparc64": ("sparc64",),
    "sparc": ("sparc", "sparc64"),  # sparc64 already names the 64-bit arch
}
RELOC_SWITCH_RE = re.compile(r"const\s+relative_reloc_type.*?=\s*switch.*?\{(.+?)\};", re.DOTALL)
RELOC_ARM_RE = re.compile(r"^\s*((?:\.[A-Za-z0-9_]+\s*,\s*)*\.[A-Za-z0-9_]+)\s*=>", re.MULTILINE)
RELOC_ARCH_RE = re.compile(r"\.([A-Za-z0-9_]+)")


def reloc_arch_problems(notes: str) -> list[str]:
    """DRIFT problems when the probe omits an arch dynlib.zig names."""
    try:
        dynlib = DYNLIB.read_text(encoding="utf-8", errors="replace")
    except OSError as exc:
        return [f"DRIFT    cannot read src/utils/dynlib.zig: {exc}"]
    match = RELOC_SWITCH_RE.search(dynlib)
    if match is None:
        return [
            (
                "DRIFT    relative_reloc_type switch not found in src/utils/dynlib.zig; "
                "scripts/print_test_skips.sh cannot be held to it"
            )
        ]
    # An arm may name several arches (".arm, .armeb, .thumb =>"); collect
    # them all.
    arches = [
        arch
        for head in RELOC_ARM_RE.findall(match.group(1))
        for arch in RELOC_ARCH_RE.findall(head)
    ]
    # Check the probe's first `case "${machine}"` pattern line, not the whole
    # script: a spelling only in a comment or note string is not accepted
    # by the probe, and a whole-text check passed exactly that drift.
    pattern = ""
    lines = notes.splitlines()
    for i, line in enumerate(lines):
        if 'case "${machine}" in' in line:
            pattern = next((ln for ln in lines[i + 1 :] if ln.rstrip().endswith(")")), "")
            break
    if not pattern:
        return [
            (
                "DRIFT    no named-RELATIVE case pattern found in scripts/print_test_skips.sh; "
                "scripts/check_test_skips.py cannot be held to it"
            )
        ]
    problems: list[str] = []
    problems.extend(
        f"DRIFT    src/utils/dynlib.zig names .{arch} for a RELATIVE "
        f"relocation but scripts/print_test_skips.sh never names "
        f"uname '{spelling}'; add it to the probe's RELATIVE list"
        for arch in arches
        for spelling in ARCH_UNAME.get(arch, (arch,))
        if spelling not in pattern
    )
    return problems


# No test skips by optimize mode, so no shipped-mode note filtering is
# held here. A one-line `print_test_skips.sh | grep -v ... || true` in a
# shipped step still fails below on the mask alone: `|| true` hides a
# failing probe, so a green run would state no skips at all.
SHIPPED_WORKFLOWS = (ROOT / ".github/workflows/release.yml",)
# The v4 steps: the default notes name the Miles 6 and pre-9 preference
# tests as skipped, but at v4 both run; the channel_mask test (v8+ field)
# skips there instead and no default note names it. Held by substring, as
# the shipped-mode filter above, so dropping either line fails here. Two
# copies run the v4 suite: ci.yml's step and `make check`'s `test-v4`
# target (the local gate claiming to mirror CI). Each is held separately:
# a target ci.yml never calls could drop a line and `make check` would
# still pass, stating skips that did not happen.
V4_WORKFLOW = ROOT / ".github/workflows/ci.yml"
MAKEFILE = ROOT / "Makefile"
V4_RUN = "zig build test -Dmss-version=4"
V4_CHANNEL_MASK_TEST = "AIL_set_sample_info channel_mask"
V4_DEFAULT_ONLY = ("Miles 6", "preference defaults")
# A step that runs the v4 suite, where its file is named in problems.
V4_SOURCES = (V4_WORKFLOW, MAKEFILE)
# The baseline-main steps: the unfiltered `make test-baseline` branch and
# ci.yml's Windows shipped-baseline step run only test-baseline-main with
# the vendored PCM conversion filter, so the engine baseline binary runs
# zero tests there. Neither printed the zero-run note filter_roots.py
# prints for a FILTER= run, so the summary count read as the whole
# baseline suite. Held as the v4 note above: dropping the echo in either
# copy fails here. Makefile filtered runs need no holder: filter_roots.py
# already prints that note when FILTER=vendored PCM conversion.
BASELINE_MAIN_RUN = "zig build test-baseline-main"
BASELINE_FILTER = "vendored PCM conversion"
BASELINE_ZERO_NOTE = "matched no test in test_engine"
BASELINE_SOURCES = (V4_WORKFLOW, MAKEFILE)
# Filtered recipes (test, test-shipped, test-baseline, sanitize, test-v4):
# each must print the zero-match skip line and the zero-run binary notes,
# or a filtered run that skips its only matching test, or runs one binary
# only, reads as a full pass. Held here so dropping a line in a recipe
# copy fails `make lint` instead of only that recipe.
FILTERED_ZERO_MATCH_LINE = "matched no conditional-skip note"
FILTERED_NOTES_FLAG = "--targets --notes"
FILTERED_TARGETS = ("test:", "test-shipped:", "test-baseline:", "sanitize:", "test-v4:")
FILTERED_SOURCES = (ROOT / "Makefile",)
# The Windows CI leg runs only the always steps; every Ubuntu-only step
# it skips must be named by its Report skipped steps block, or a green
# Windows leg reads as the full gate. Needles are substrings the step
# prints; dropping the block or a needle fails here instead of only on
# the runner log nobody reads.
WINDOWS_SKIP_SOURCES = (V4_WORKFLOW,)
WINDOWS_SKIP_NEEDLES = (
    # The install steps, by step name.
    "Install uv",
    "Install pinned linters",
    "Install shellcheck",
    "Verify pinned Python",
    # The gate steps, by the timing label each prints (unique per step):
    # a new Ubuntu-only step added without widening this list and the
    # Report skipped steps block still fails here, naming the label.
    # Build, Run Tests, Rebuild native library (shipped mode), Verify
    # expected artifacts exist and the shipped-baseline step run on
    # Windows too (no `if:` gate serializes them off this leg), so they
    # are not held here; the block names them as running instead.
    "timing: lint",
    "timing: test-shipped",
    "timing: test-v4",
    "timing: check-tests-collected",
    "timing: check-install-set",
    "timing: sanitize",
    "timing: harnesses",
    "timing: cross \\$((",
    "timing: cross-targets",
    "timing: check-repro",
    "timing: zig build harnesses",
    "timing: compile-all",
    # The steps that do run on Windows, named as running so the report
    # cannot claim their timing lines skipped here.
    "Verify expected artifacts exist",
)
# The one Windows-only step: the Ubuntu leg skips it, so an Ubuntu skip
# report must name it, or a green Ubuntu leg reads as having run the
# shipped-baseline tests here.
UBUNTU_SKIP_SOURCES = (V4_WORKFLOW,)
UBUNTU_SKIP_STEP = "Report skipped baseline step"
UBUNTU_SKIP_NEEDLE = "shipped-baseline"
# The dynlib double-close test skips on POSIX only when the installed
# mock plugin is absent; print_test_skips.sh probes that path. Held in
# both files: dropping the probe makes an absent-install run count the
# skip unnamed, and dropping the dynlib access re-opens the naming.
DOUBLE_CLOSE_TEST = "closing a loaded library twice closes it once"
DOUBLE_CLOSE_PROBE = "zig-out/bin/plugins/mock.asi"
# Substantive gate steps in the workflows keep the timing line the other
# gate steps print (EXIT trap, so a failed step still times), or a log
# excerpt keeps no step time for them. Keyed by step name so a new step
# is checked by adding its name here, not by remembering the trap.
TIMED_STEP_SOURCES = (
    ROOT / ".github/workflows/ci.yml",
    ROOT / ".github/workflows/release.yml",
)
TIMED_STEP_NAMES = (
    "Install Zig",
    "Install uv",
    "Install pinned linters",
    "Install the pinned linters",
    "Install shellcheck",
    "Install gh",
    "Verify expected artifacts exist",
    "Verify vendored dependencies",
    "Verify the SBOM matches the tree",
    "Verify C header matches the export table",
    "Smoke-test the built DLL",
    "Verify the DLL rebuilds identically",
    "Package release",
    "Verify the archive is reproducible",
    "Refuse to overwrite a published release",
    "Publish GitHub Release",
    "Remove unpublished draft on failure",
)


def double_close_problems() -> list[str]:
    """MODE problems when the absent-install skip goes unnamed."""
    problems: list[str] = []
    try:
        sh = NOTES.read_text(encoding="utf-8", errors="replace")
    except OSError as exc:
        return [f"MODE     cannot read scripts/print_test_skips.sh: {exc}"]
    if DOUBLE_CLOSE_PROBE not in sh or DOUBLE_CLOSE_TEST not in sh:
        problems.append(
            "MODE     scripts/print_test_skips.sh never probes "
            f"{DOUBLE_CLOSE_PROBE} for '{DOUBLE_CLOSE_TEST}'; a POSIX run "
            "without the test-step install would count that skip unnamed"
        )
    try:
        dynlib = (ROOT / "src/utils/dynlib.zig").read_text(encoding="utf-8", errors="replace")
    except OSError as exc:
        return [*problems, f"MODE     cannot read src/utils/dynlib.zig: {exc}"]
    if "mock.asi" not in dynlib:
        problems.append(
            "MODE     src/utils/dynlib.zig no longer names the mock plugin "
            "install; the print_test_skips.sh probe would name a skip the "
            "test no longer takes"
        )
    return problems


def windows_skip_problems() -> list[str]:
    """MODE problems when the Windows skip report omits an Ubuntu-only step."""
    problems = []
    for source in WINDOWS_SKIP_SOURCES:
        try:
            text = source.read_text(encoding="utf-8", errors="replace")
        except OSError as exc:
            problems.append(f"MODE     cannot read {rel_display(source)}: {exc}")
            continue
        where = rel_display(source)
        # Scope each needle to the Report skipped steps block itself: every
        # needle also occurs as its own step's name and timing line elsewhere
        # in the file, so a whole-file search passes when the skip report
        # stopped naming the step, and the skip reads as named.
        chunks = re.split(r"(?m)^\s*- name: ", text)[1:]
        chunk = next(
            (c for c in chunks if c.splitlines()[0].strip() == "Report skipped steps"),
            None,
        )
        if chunk is None:
            problems.append(
                f"MODE     {where} lost the Report skipped steps block; a green "
                "Windows leg would read as the full gate"
            )
            continue
        problems.extend(
            f"MODE     the Report skipped steps block in {where} never names "
            f"'{needle}'; those steps skip on windows-2025 unnamed and a "
            "green Windows leg reads as the full gate"
            for needle in WINDOWS_SKIP_NEEDLES
            if needle not in chunk
        )
    return problems


def ubuntu_skip_problems() -> list[str]:
    """MODE problems when the Ubuntu skip report omits the baseline step."""
    problems = []
    for source in UBUNTU_SKIP_SOURCES:
        try:
            text = source.read_text(encoding="utf-8", errors="replace")
        except OSError as exc:
            problems.append(f"MODE     cannot read {rel_display(source)}: {exc}")
            continue
        where = rel_display(source)
        chunks = re.split(r"(?m)^\s*- name: ", text)[1:]
        chunk = next((c for c in chunks if c.splitlines()[0].strip() == UBUNTU_SKIP_STEP), None)
        if chunk is None:
            problems.append(
                f"MODE     {where} lost the {UBUNTU_SKIP_STEP} block; a green "
                "Ubuntu leg would read as having run the shipped-baseline "
                "tests it skips (windows-2025 only)"
            )
        elif UBUNTU_SKIP_NEEDLE not in chunk:
            problems.append(
                f"MODE     the {UBUNTU_SKIP_STEP} block in {where} never names "
                f"'{UBUNTU_SKIP_NEEDLE}'; the shipped-baseline tests skip on "
                "ubuntu-24.04 unnamed and a green Ubuntu leg reads as the "
                "full gate"
            )
    return problems


def timed_step_problems() -> list[str]:
    """MODE problems when a named gate step drops its timing line."""
    problems = []
    for source in TIMED_STEP_SOURCES:
        try:
            text = source.read_text(encoding="utf-8", errors="replace")
        except OSError as exc:
            problems.append(f"MODE     cannot read {rel_display(source)}: {exc}")
            continue
        where = rel_display(source)
        chunks = re.split(r"(?m)^\s*- name: ", text)[1:]
        for name in TIMED_STEP_NAMES:
            chunk = next((c for c in chunks if c.splitlines()[0].strip() == name), None)
            if chunk is None:
                continue
            if "timing:" not in chunk:
                problems.append(
                    f"MODE     step '{name}' in {where} prints no timing line; "
                    "a failed or slow run of it keeps no step time in the log"
                )
    return problems


def filtered_problems() -> list[str]:
    """MODE problems when a filtered recipe drops its skip lines."""
    problems = []
    for source in FILTERED_SOURCES:
        try:
            text = source.read_text(encoding="utf-8", errors="replace")
        except OSError as exc:
            problems.append(f"MODE     cannot read {rel_display(source)}: {exc}")
            continue
        where = rel_display(source)
        # The zero-match line must be printed by a recipe, not only named
        # in a comment, and the zero-run notes must be requested.
        if FILTERED_ZERO_MATCH_LINE not in text:
            problems.append(
                f"MODE     the filtered tests in {where} never print the "
                f"'{FILTERED_ZERO_MATCH_LINE}' line; a filter matching no "
                "skipped test would state no skip count at all"
            )
        if FILTERED_NOTES_FLAG not in text:
            problems.append(
                f"MODE     the filtered tests in {where} never pass "
                f"{FILTERED_NOTES_FLAG} to filter_roots.py; the zero-run "
                "binary note would not print and one summary count would "
                "read as both binaries"
            )
        problems.extend(
            f"MODE     {where} lost the {target} recipe"
            for target in FILTERED_TARGETS
            if target not in text
        )
    return problems


def shipped_filter_problems() -> list[str]:
    """MODE problems when a mode-keyed filter refusal returns."""
    problems: list[str] = []
    try:
        build = (ROOT / "build.zig").read_text(encoding="utf-8", errors="replace")
    except OSError as exc:
        return [f"MODE     cannot read build.zig: {exc}"]
    # testNameMatch now answers only the no-match question. A refusal
    # keyed on its count for one test would reintroduce a mode-only skip
    # whose verdict a filter could read as a pass with nothing run.
    if "testNameMatch" not in build:
        problems.append(
            "MODE     build.zig lost testNameMatch; a filter naming no "
            "test would pass with nothing run instead of being refused"
        )
    return problems


def shipped_mode_problems() -> list[str]:
    """MODE problems when a shipped-mode run prints the Debug-only note."""
    problems: list[str] = []
    for path in SHIPPED_WORKFLOWS:
        try:
            text = path.read_text(encoding="utf-8", errors="replace")
        except OSError as exc:
            problems.append(f"MODE     cannot read {rel_display(path)}: {exc}")
            continue
        if "zig build test -Doptimize=ReleaseFast" not in text:
            continue
        lines = text.splitlines()
        # Capture first, then grep: a one-liner piping the probe through
        # `|| true` masks a failing probe, so a green run states no skips.
        masked = any("print_test_skips" in ln and "|" in ln and "|| true" in ln for ln in lines)
        if masked:
            problems.append(
                f"MODE     shipped-mode tests in {rel_display(path)} pipe "
                "print_test_skips.sh through grep with '|| true'; a failing "
                "probe would be masked and the green run would state no skips. "
                "Capture the notes first, then grep them"
            )
    return problems


def v4_mode_problems() -> list[str]:
    """MODE problems when a v4 run states the wrong skip set."""
    problems = []
    for source in V4_SOURCES:
        try:
            text = source.read_text(encoding="utf-8", errors="replace")
        except OSError as exc:
            problems.append(f"MODE     cannot read {rel_display(source)}: {exc}")
            continue
        if V4_RUN not in text:
            continue
        lines = text.splitlines()
        where = rel_display(source)
        # The note must be echoed, not merely mentioned: a comment naming
        # the test while no branch prints it reads as a pass for a test
        # that skipped (the FILTER branch once did exactly that).
        if "print_test_skips" not in text or not any(
            V4_CHANNEL_MASK_TEST in ln and ("echo" in ln or "printf" in ln) for ln in lines
        ):
            problems.append(
                f"MODE     the mss-version 4 tests in {where} never "
                f"print the '{V4_CHANNEL_MASK_TEST}...' skip note; at v4 that test "
                "skips (v8+ field only) while the default notes omit it"
            )
        # Makefile test-v4 also runs filtered. Its FILTER branch must
        # gate the channel_mask note on the filter naming that test:
        # unconditional would claim a skip for every filtered run, absent
        # would hide the one skip a channel_mask filter selects.
        if where == "Makefile" and not any(
            ln.strip().startswith("case") and V4_CHANNEL_MASK_TEST in ln for ln in lines
        ):
            problems.append(
                "MODE     the mss-version 4 tests in Makefile never gate the "
                f"'{V4_CHANNEL_MASK_TEST}...' skip note on FILTER in the "
                "filtered branch; a channel_mask filter would run and skip "
                "that test unnamed"
            )
        problems.extend(
            f"MODE     the mss-version 4 tests in {where} never "
            f"filter '{needle}' from the default skip notes; at v4 those "
            "tests run, so the note would claim a skip that did not happen"
            for needle in V4_DEFAULT_ONLY
            if not any("grep -v" in ln and needle in ln for ln in lines)
        )
    return problems


def baseline_main_problems() -> list[str]:
    """MODE problems when a baseline-main step omits its zero-run note."""
    problems = []
    for source in BASELINE_SOURCES:
        try:
            text = source.read_text(encoding="utf-8", errors="replace")
        except OSError as exc:
            problems.append(f"MODE     cannot read {rel_display(source)}: {exc}")
            continue
        if BASELINE_MAIN_RUN not in text or BASELINE_FILTER not in text:
            continue
        # The note must be echoed, not merely mentioned in a comment, as
        # for the v4 channel_mask note above.
        if not any(
            BASELINE_ZERO_NOTE in ln and ("echo" in ln or "printf" in ln)
            for ln in text.splitlines()
        ):
            problems.append(
                f"MODE     the baseline-main tests in {rel_display(source)} never "
                "print the 'matched no test in test_engine' zero-run note; that "
                "step runs test-baseline-main only, so the summary count alone "
                "reads as the whole baseline suite"
            )
    return problems


def problems_for(sites: list[tuple[str, int, str]], notes: str) -> tuple[list[str], set[str]]:
    """UNNAMED problems for sites the notes never name, and the named set."""
    problems = []
    named = set()
    for name, number, where in sites:
        if name and name in notes:
            named.add(name)
        elif name:
            problems.append(
                f"UNNAMED  {where}:{number}: '{name}' skips conditionally but "
                "scripts/print_test_skips.sh never names it; add its note there"
            )
        else:
            problems.append(
                f"UNNAMED  {where}:{number}: SkipZigTest site outside any "
                "test declaration; the notes name tests, so move the guard "
                "inside its test"
            )
    return problems, named


def stale_problems(notes: str, declared: set[str]) -> list[str]:
    """STALE problems for notes naming a test no site declares."""
    problems = []
    for line in notes.splitlines():
        if "echo" not in line and "printf" not in line:
            continue
        # Every `note: '...' skipped:` name on the line must be
        # declared: one declared name suppressing a second, stale
        # name on the same echo line passed a note for a test that
        # ran. The `note: '` prefix keeps apostrophes in the prose
        # (`a sample's in integers ...`) from pairing as a false name.
        problems.extend(
            f"STALE    scripts/print_test_skips.sh names '{name}' "
            "but no SkipZigTest site declares that test; drop the note"
            for name in re.findall(r"note: '(.*?)' skipped:", line)
            if name not in declared
        )
    return problems


def _code_only(raw: str) -> str:
    """Line with strings/comments blanked, for brace/return scanning."""
    out = []
    in_string = False
    escaped = False
    for idx, ch in enumerate(raw):
        if in_string:
            out.append(" ")
            if escaped:
                escaped = False
            elif ch == "\\":
                escaped = True
            elif ch == '"':
                in_string = False
        elif ch == '"':
            in_string = True
            out.append(" ")
        elif raw[idx : idx + 2] == "//":
            break
        else:
            out.append(ch)
    return "".join(out)


PLAIN_RETURN_RE = re.compile(r"\breturn\s*;\s*$")


def plain_return_problems(path: Path) -> list[str]:
    """UNNAMED problems for a plain `return;` guard at a test's top.

    A `return;` before any check runs passes as passed: no skipped
    count, no note. Only the guard position is held: a return after
    work, or inside a helper or thread closure, is ordinary control
    flow. Both spellings count: line-local (`if (c) return;`,
    `x orelse return;`, `try y catch return;`) and braced
    (`if (c) { return; }`, nested in a block opened before any check).
    """
    problems: list[str] = []
    lines = path.read_text(encoding="utf-8", errors="replace").splitlines()
    codes = [_code_only(raw) for raw in lines]
    where = rel_display(path.resolve())
    i = 0
    while i < len(lines):
        decl = TEST_DECL_RE.match(lines[i])
        if not decl:
            i += 1
            continue
        name = unescape(decl.group(1))
        guards, j = _unchecked_returns(codes, i)
        problems.extend(
            f"UNNAMED  {where}:{g + 1}: '{name}' returns plainly "
            "before any check runs; use error.SkipZigTest and "
            "name it in scripts/print_test_skips.sh"
            for g in guards
        )
        i = j + 1 if j > i else i + 1
    return problems


def _unchecked_returns(codes: list[str], i: int) -> tuple[list[int], int]:
    """Plain-return guard lines in the test declared at `codes[i]`, and its last line."""
    guards: list[int] = []
    depth = 0
    started = False
    # True while no statement with work (a call, assignment, or a
    # branch header) has run and no assertion has executed. A plain
    # return reached in this state skips the whole test silently.
    # Opening a branch (`if {`) does not clear it: the braced guard
    # is the same skip one level in. Setting up a fixture (const/var
    # binding, try on a setup call) also does not clear it: a guard
    # conditional on that fixture still returns before any check.
    # Only a `testing.expect*` (or assert) clears it.
    unchecked = True
    j = i
    # Depth of the test body (1) vs deeper blocks. A return inside a
    # nested closure/struct fn is that fn's own guard, not the
    # test's: its depth stays above the body's, where a braced test
    # guard (`if { return; }`) is one level in only until its own
    # `}`. So depth alone cannot separate them; a `fn ... {` opener
    # does: returns under any fn opener are exempt.
    fn_depths: list[int] = []
    while j < len(codes) and j < i + 400:
        code = codes[j]
        if "{" in code:
            started = True
        if started and j > i:
            stripped = code.strip()
            # Record a fn opener before checking its own line, so a
            # return on that line is the closure's, not the test's.
            if re.search(r"\bfn\b[^\n]*\{", code):
                # The fn body's depth after this line: current depth
                # plus this line's net opens (its `{` opens the body).
                fn_depths.append(depth + code.count("{") - code.count("}"))
            if unchecked and stripped and not fn_depths and PLAIN_RETURN_RE.search(code):
                guards.append(j)
            if "testing.expect" in code or "testing.assert" in code:
                unchecked = False
        depth += code.count("{") - code.count("}")
        # Pop fn openers whose block just closed.
        while fn_depths and depth < fn_depths[-1]:
            fn_depths.pop()
        if started and depth <= 0 and j > i:
            break
        j += 1
    return guards, j


def skip_sites(path: Path) -> list[tuple[str, int, str]]:
    """(test name, line number, file) for each SkipZigTest site in one file.

    The name is the nearest preceding `test "..."` declaration (the block
    the site guards). A site above every declaration gets an empty name,
    which no note can match, so it fails until it sits inside a test.
    """
    text = path.read_text(encoding="utf-8", errors="replace")
    where = rel_display(path.resolve())
    sites = []
    current = ""
    for number, raw in enumerate(text.splitlines(), start=1):
        # Strip a trailing comment only where // sits outside a string:
        # a test name containing // was cut mid-name, left its skip
        # unattributed (empty name), and failed with a misleading
        # "outside any test declaration" instead of naming the test.
        line = raw
        in_string = False
        escaped = False
        for idx, ch in enumerate(raw):
            if escaped:
                escaped = False
            elif ch == "\\" and in_string:
                escaped = True
            elif ch == '"':
                in_string = not in_string
            elif not in_string and raw[idx : idx + 2] == "//":
                line = raw[:idx]
                break
        decl = TEST_DECL_RE.match(line)
        if decl:
            current = unescape(decl.group(1))
        if SKIP_PREFIX in line:
            sites.append((current, number, where))
    return sites


def main(argv: list[str] | None = None) -> int:
    """Audit every SkipZigTest site against the printed skip notes."""
    parser = gate_parser(
        PROG,
        "Exit status: 0 every skip site is named, 1 a site is unnamed "
        "or a note is stale, 2 bad invocation.",
        description=__doc__,
        argv=argv,
    )
    if isinstance(parser, int):
        return parser
    parser.add_argument(
        "files", nargs="*", help="source files to audit (default: every .zig under src/)"
    )
    args = parser.parse_args(argv)

    try:
        notes = NOTES.read_text(encoding="utf-8")
    except OSError as exc:
        print(f"{PROG}: cannot read scripts/print_test_skips.sh: {exc}", file=sys.stderr)
        return 1

    files = [Path(f) for f in args.files] or sorted((ROOT / "src").rglob("*.zig"))
    try:
        all_sites = [site for path in files for site in skip_sites(path)]
        anonymous = [
            f"UNNAMED  {path}:{text.count(chr(10), 0, m.start()) + 1}: "
            "anonymous/decl-ref test has no string name for a skip note; "
            'declare it as test "..."'
            for path in files
            for text in [path.read_text(encoding="utf-8", errors="replace")]
            for m in ANON_TEST_DECL_RE.finditer(text)
        ]
    except OSError as exc:
        print(f"{PROG}: cannot read a source file: {exc}", file=sys.stderr)
        return 1
    plain = [p for path in files for p in plain_return_problems(path)]
    problems, named = problems_for(all_sites, notes)
    problems += anonymous
    problems += plain
    declared = {name for name, _, _ in all_sites if name}
    # Staleness needs the full tree: auditing one file would call every
    # other test's note stale.
    if not args.files:
        problems += stale_problems(notes, declared)
        problems += reloc_arch_problems(notes)
        problems += shipped_mode_problems()
        problems += shipped_filter_problems()
        problems += v4_mode_problems()
        problems += baseline_main_problems()
        problems += filtered_problems()
        problems += windows_skip_problems()
        problems += double_close_problems()
        problems += ubuntu_skip_problems()
        problems += timed_step_problems()

    for problem in problems:
        print(problem, file=sys.stderr)
    if not problems:
        print(f"{len(named)} conditional skip(s) named in scripts/print_test_skips.sh")
    return 1 if problems else 0


if __name__ == "__main__":
    main_guard(PROG, main)
