#!/usr/bin/env python3
"""Assert no conditional test skip goes unnamed by the gate.

`zig build test --summary all` reports only a skipped count, so
`make test` prints scripts/print_test_skips.sh before the run: one note
per `error.SkipZigTest` site whose condition holds in this configuration.
That list is hand-maintained, and the header comment in the script names
the failure it guards against without enforcing it: a new conditional
skip added to src/ that nobody adds to the list goes back to showing
only as a count, and a green gate stops stating which tests it did not
run.

This gate reads every `error.SkipZigTest` site under src/, takes the
test name each guarded block declares, and asserts that name appears in
scripts/print_test_skips.sh. A site whose test is named nowhere there
fails here, so the fix is the note, never a weaker gate. A name the
script prints that no site declares anymore is reported too: a stale
note claims a test was skipped that ran, which is the same silent-gap
problem in the other direction. Comments are not code, so a mention of
SkipZigTest in a comment does not count as a site. The arch list in
the probe is held to the relative_reloc_type switch in
src/utils/dynlib.zig the same way, so an arch added there without a
probe spelling fails here instead of printing a skip note for a test
that ran.

Usage: scripts/check_test_skips.py [src-file ...]
  With arguments, audit those files instead of every .zig under src/.

Exit status: 0 every skip site is named, 1 a site is unnamed or a note
is stale, 2 bad invocation.
"""

import argparse
import re
import sys
from pathlib import Path

PROG = "check_test_skips.py"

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

NOTES = ROOT / "scripts" / "print_test_skips.sh"
DYNLIB = ROOT / "src" / "utils" / "dynlib.zig"
TEST_DECL_RE = re.compile(r'^\s*test\s+"([^"]*)"', re.MULTILINE)
SKIP_PREFIX = "return error.SkipZigTest"

# zig arch -> the uname -m spellings that may name it. The probe in
# print_test_skips.sh keys on uname -m, so an arch whose spelling is
# absent there reads as "no named RELATIVE relocation" and the gate
# prints a skip note for a test that ran: a green run stating a gap
# that is not there, which trains the reader to discount the notes
# that are real. Hold the two lists to each other: every arch the
# relative_reloc_type switch names must be named in the probe.
ARCH_UNAME = {
    "x86_64": ("x86_64", "amd64"),
    "aarch64": ("aarch64", "arm64"),
    "riscv64": ("riscv64",),
    "powerpc64": ("ppc64", "powerpc64", "ppc64le", "powerpc64le"),
    "loongarch64": ("loongarch64",),
    "sparc64": ("sparc64",),
}
RELOC_SWITCH_RE = re.compile(r"const\s+relative_reloc_type.*?=\s*switch.*?\{(.+?)\};", re.DOTALL)
RELOC_ARM_RE = re.compile(r"^\s*\.([A-Za-z0-9_]+)\s*=>", re.MULTILINE)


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
    arches = RELOC_ARM_RE.findall(match.group(1))
    problems: list[str] = []
    problems.extend(
        f"DRIFT    src/utils/dynlib.zig names .{arch} for a RELATIVE "
        f"relocation but scripts/print_test_skips.sh never names "
        f"uname '{spelling}'; add it to the probe's known-64-bit list"
        for arch in arches
        for spelling in ARCH_UNAME.get(arch, (arch,))
        if spelling not in notes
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


def unescape(name: str) -> str:
    """Zig string escapes the tree uses, read the way the runner prints them."""
    out = []
    i = 0
    while i < len(name):
        if name[i] == "\\" and i + 1 < len(name):
            out.append(name[i + 1])
            i += 2
        else:
            out.append(name[i])
            i += 1
    return "".join(out)


def skip_sites(path: Path) -> list[tuple[str, int, str]]:
    """(test name, line number, file) for each SkipZigTest site in one file.

    The name is the nearest preceding `test "..."` declaration, which is
    the block the site guards. A site above every declaration names no
    test and is reported with an empty name; it cannot be named in the
    notes by test name, so it fails here until it sits inside a test.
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


def main(argv: list[str] | None = None) -> int:
    """Audit every SkipZigTest site against the printed skip notes."""
    _rc = _version_scan(sys.argv[1:] if argv is None else list(argv))
    if _rc is not None:
        return _rc
    parser = argparse.ArgumentParser(
        prog=PROG,
        allow_abbrev=False,
        formatter_class=argparse.RawDescriptionHelpFormatter,
        description=__doc__,
        epilog="Exit status: 0 every skip site is named, 1 a site is unnamed "
        "or a note is stale, 2 bad invocation.",
    )
    parser.add_argument(
        "--version",
        action="store_true",
        help="show this script's version",
    )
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
    except OSError as exc:
        print(f"{PROG}: cannot read a source file: {exc}", file=sys.stderr)
        return 1
    problems, named = problems_for(all_sites, notes)
    declared = {name for name, _, _ in all_sites if name}
    # Stale notes are only readable against the full tree: auditing one
    # file would call every other test's note stale.
    if not args.files:
        problems += stale_problems(notes, declared)
        problems += reloc_arch_problems(notes)

    for problem in problems:
        print(problem)
    if not problems:
        print(f"{len(named)} conditional skip(s) named in scripts/print_test_skips.sh")
    return 1 if problems else 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except BrokenPipeError:
        sys.stdout = None  # type: ignore[assignment]
        sys.exit(141)
