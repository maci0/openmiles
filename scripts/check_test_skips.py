#!/usr/bin/env python3
"""Assert no conditional test skip goes unnamed by the gate.

`zig build test --summary all` reports only a skipped count, so
`make test` prints scripts/print_test_skips.sh before the run: one note
per `error.SkipZigTest` site whose condition holds in this configuration.
That list is hand-maintained: a new conditional skip nobody adds to it
shows only as a count, and a green gate stops stating which tests it did
not run.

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

Usage: scripts/check_test_skips.py [src-file ...]
  With arguments, audit those files instead of every .zig under src/.

Exit status: 0 every skip site is named, 1 a site is unnamed or a note
is stale, 2 bad invocation.
"""

import re
import sys
from pathlib import Path

from gate_common import ROOT, gate_parser, main_guard
from gate_common import zig_unescape as unescape

PROG = "check_test_skips.py"


NOTES = ROOT / "scripts" / "print_test_skips.sh"
DYNLIB = ROOT / "src" / "utils" / "dynlib.zig"
TEST_DECL_RE = re.compile(r'^\s*test\s+"([^"]*)"', re.MULTILINE)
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
    # Check the probe's first `case "$machine"` pattern line, not the whole
    # script: a spelling only in a comment or note string is not accepted
    # by the probe, and a whole-text check passed exactly that drift.
    pattern = ""
    lines = notes.splitlines()
    for i, line in enumerate(lines):
        if 'case "$machine" in' in line:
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


# The ReleaseFast-only wall-clock test: its note is unconditional in the
# script (unfiltered runs are Debug), so a shipped-mode run must filter it
# out instead of stating a skip that did not happen. Held by substring so a
# workflow dropping the shipped-mode grep -v fails here, not on the shipped
# release. release.yml runs zig directly, so its run block must filter (the
# grep line, or capture-then-grep in the same block); ci.yml delegates to
# `make test-shipped`, whose recipe filters. A one-line
# `print_test_skips.sh | grep -v ... || true` also fails: `|| true` masks a
# failing probe, so a green shipped run would state no skips at all.
SHIPPED_ONLY_TEST = "a swap whose bank"
SHIPPED_ONLY_FULL = "a swap whose bank is still rendering returns instead of waiting forever"
# Shorter filters ("swap whose bank", "waiting forever") still name only
# this test; the single-test refusal must match them too.
SHIPPED_ONLY_SUBSTRINGS = ("swap whose bank", "waiting forever")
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


def shipped_filter_problems() -> list[str]:
    """MODE problems when the Debug refusal only covers the long needle."""
    problems: list[str] = []
    try:
        build = (ROOT / "build.zig").read_text(encoding="utf-8", errors="replace")
    except OSError as exc:
        return [f"MODE     cannot read build.zig: {exc}"]
    # The refusal keys on the match count, so any filter naming only this
    # test is refused, however short.
    if "testNameMatch" not in build or "match.count == 1" not in build:
        problems.append(
            "MODE     build.zig refuses the ReleaseFast-only test by needle "
            "substring, so a shorter filter naming only it ('swap whose "
            "bank', 'waiting forever') passes in Debug with only a skip; "
            "key the refusal on the filter's match count instead"
        )
    # The Makefile early refusal only improves the message for the full
    # needle; build.zig handles every other spelling.
    try:
        makefile = (ROOT / "Makefile").read_text(encoding="utf-8", errors="replace")
    except OSError as exc:
        problems.append(f"MODE     cannot read Makefile: {exc}")
        return problems
    if f'*"{SHIPPED_ONLY_TEST}"*' not in makefile:
        problems.append(
            f"MODE     Makefile lost its '{SHIPPED_ONLY_TEST}...' early "
            "refusal; build.zig still refuses, but `make test` would name "
            "a raw zig line instead of the shipped route"
        )
    return problems


def shipped_mode_problems() -> list[str]:
    """MODE problems when a shipped-mode run prints the Debug-only note."""
    problems: list[str] = []
    for path in SHIPPED_WORKFLOWS:
        try:
            text = path.read_text(encoding="utf-8", errors="replace")
        except OSError as exc:
            problems.append(f"MODE     cannot read {path.relative_to(ROOT)}: {exc}")
            continue
        if "zig build test -Doptimize=ReleaseFast" not in text:
            continue
        lines = text.splitlines()
        # Capture-then-filter (notes=$(...); grep -v ... $notes) and the
        # one-liner both name the filter; the one-liner is refused below
        # when its `|| true` masks a failing probe.
        filtered = (
            any("grep -v" in ln and SHIPPED_ONLY_TEST in ln for ln in lines)
            and "print_test_skips" in text
        )
        masked = any("print_test_skips" in ln and "|" in ln and "|| true" in ln for ln in lines)
        if masked:
            problems.append(
                f"MODE     shipped-mode tests in {path.relative_to(ROOT)} pipe "
                "print_test_skips.sh through grep with '|| true'; a failing "
                "probe would be masked and the green run would state no skips. "
                "Capture the notes first, then grep them"
            )
        elif not filtered:
            problems.append(
                f"MODE     shipped-mode tests in {path.relative_to(ROOT)} never "
                f"filter '{SHIPPED_ONLY_TEST}...' from the skip notes; a "
                "ReleaseFast run would state a skip that did not happen"
            )
    return problems


def v4_mode_problems() -> list[str]:
    """MODE problems when a v4 run states the wrong skip set."""
    problems = []
    for source in V4_SOURCES:
        try:
            text = source.read_text(encoding="utf-8", errors="replace")
        except OSError as exc:
            problems.append(f"MODE     cannot read {source.relative_to(ROOT)}: {exc}")
            continue
        if V4_RUN not in text:
            continue
        lines = text.splitlines()
        where = str(source.relative_to(ROOT))
        if "print_test_skips" not in text or not any(V4_CHANNEL_MASK_TEST in ln for ln in lines):
            problems.append(
                f"MODE     the mss-version 4 tests in {where} never "
                f"print the '{V4_CHANNEL_MASK_TEST}...' skip note; at v4 that test "
                "skips (v8+ field only) while the default notes omit it"
            )
        problems.extend(
            f"MODE     the mss-version 4 tests in {where} never "
            f"filter '{needle}' from the default skip notes; at v4 those "
            "tests run, so the note would claim a skip that did not happen"
            for needle in V4_DEFAULT_ONLY
            if not any("grep -v" in ln and needle in ln for ln in lines)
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
        if any(name in line for name in declared):
            continue
        match = re.search(r"'(.*)' skipped:", line)
        if match and match.group(1) not in declared:
            problems.append(
                f"STALE    scripts/print_test_skips.sh names '{match.group(1)}' "
                "but no SkipZigTest site declares that test; drop the note"
            )
    return problems


def skip_sites(path: Path) -> list[tuple[str, int, str]]:
    """(test name, line number, file) for each SkipZigTest site in one file.

    The name is the nearest preceding `test "..."` declaration (the block
    the site guards). A site above every declaration gets an empty name,
    which no note can match, so it fails until it sits inside a test.
    """
    text = path.read_text(encoding="utf-8", errors="replace")
    try:
        where = str(path.resolve().relative_to(ROOT))
    except ValueError:
        where = str(path)
    sites = []
    current = ""
    for number, raw in enumerate(text.splitlines(), start=1):
        line = raw.split("//", 1)[0]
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
    problems, named = problems_for(all_sites, notes)
    problems += anonymous
    declared = {name for name, _, _ in all_sites if name}
    # Staleness needs the full tree: auditing one file would call every
    # other test's note stale.
    if not args.files:
        problems += stale_problems(notes, declared)
        problems += reloc_arch_problems(notes)
        problems += shipped_mode_problems()
        problems += shipped_filter_problems()
        problems += v4_mode_problems()

    for problem in problems:
        print(problem)
    if not problems:
        print(f"{len(named)} conditional skip(s) named in scripts/print_test_skips.sh")
    return 1 if problems else 0


if __name__ == "__main__":
    main_guard(PROG, main)
