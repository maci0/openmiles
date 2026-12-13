#!/usr/bin/env python3
"""Check the file:line anchor references in docs/THREAT_MODEL.md.

A threat model is only useful if a reader can open each reference and find the
code it claims. Editing moves lines, so a model written once goes stale within a
few commits and its "partial" and "mitigated" verdicts become claims nobody
re-verified, which is worse than naming the gap.

Each reference is written as `path:line anchor`. The anchor is an identifier
that must appear on exactly that line, so a moved or deleted definition fails
here rather than silently misdirecting the next pass.

  MISSINGFILE  the referenced path does not exist
  BADLINE      the line number is outside the file
  NOMATCH      the anchor is not on that line
  UNPARSED     a backticked `path:line` reference carries no anchor

Editing the sources moves every reference into the edited file by the same
amount, so `--update` re-anchors them: the line shift that accounts for most of
a file's references is applied to that file's references, and each rewrite is
printed for review before the file is written. A reference the shift does not
account for is left alone and reported with the lines its anchor now sits on,
because pointing it at a neighbouring occurrence would be a false pass.
"""

from __future__ import annotations

import re
import sys
from collections import Counter
from typing import TYPE_CHECKING, NamedTuple

if TYPE_CHECKING:
    import argparse

from gate_common import ROOT, gate_parser, main_guard, rel_display

# A source path (a shipped extension, or an extensionless root file such as
# `Makefile`), a line number, and a bare anchor identifier. Ranges are
# rejected: "138-176" cannot be checked against one anchor, and that form is
# what went stale originally.
REF_RE = re.compile(
    r"`(?P<path>[\w./-]+\.(?:zig|py|sh|h|c|yml|yaml|zon|md)|Makefile):(?P<line>\d+)\s+"
    r"(?P<anchor>[A-Za-z_][\w.-]*)`"
)
# Any backticked `path:digits...` token, anchor missing or malformed included.
# Each must match REF_RE, so a half-written reference is reported, not skipped.
CANDIDATE_RE = re.compile(
    r"`(?P<path>[\w./-]+\.(?:zig|py|sh|h|c|yml|yaml|zon|md)|Makefile):\d[^`]*`"
)

PROG = "check_threat_model_refs.py"


class Stale(NamedTuple):
    """A reference whose anchor is no longer on the line the document names."""

    path: str
    line: int
    anchor: str
    # Every line the anchor is on now. With several (identifier not unique),
    # the shift decides, not a search.
    hits: list[int]
    # Byte span of the line number in the document.
    span: tuple[int, int]


DOC = ROOT / "docs" / "THREAT_MODEL.md"


def anchor_re(anchor: str) -> re.Pattern[str]:
    """Match `anchor` as a whole identifier, not as a piece of a longer one.

    A substring test false-passes: `exclusive` matches a comment saying
    "created exclusively", so the reference resolves after its code moved,
    the drift this check exists to catch. Boundaries are word characters
    only, so a qualified call resolves: `loadAllAsi` is found in
    `driver.loadAllAsi(scan_path)`.

    The anchor is document text, so it is quoted, not interpolated as a
    pattern.
    """
    return re.compile(rf"(?<!\w){re.escape(anchor)}(?!\w)")


def anchor_lines(lines: list[str], anchor: str) -> list[int]:
    """Every 1-based line the anchor is on, in file order."""
    rx = anchor_re(anchor)
    return [i + 1 for i, line in enumerate(lines) if rx.search(line)]


def file_shift(stale: list[Stale]) -> int:
    """Return the one line shift that explains the most stale references in a file.

    Drift comes from edits above the reference, so references into one file
    move together; the majority shift is the one to apply. A reference it
    does not explain points at code that moved differently, and --update
    leaves it alone instead of re-aiming it at the nearest line: resolving
    to the wrong occurrence is the false pass this gate prevents.
    """
    counts: Counter[int] = Counter()
    for ref in stale:
        for hit in ref.hits:
            counts[hit - ref.line] += 1
    if not counts:
        # Every stale anchor left its file (a rename): the caller reports each
        # as NOMATCH instead of crashing on an empty majority vote.
        return 0
    return min(counts, key=lambda d: (-counts[d], abs(d), d))


def scan(
    match: re.Match[str],
    args: argparse.Namespace,
    problems: list[str],
    stale: dict[str, list[Stale]],
    ok: list[str] | None = None,
) -> None:
    """Judge one reference: append a finding, or collect it for --update.

    Mutates both accumulators. A reference the file cannot resolve at all is
    always a finding; only --update collects the rest. A resolving reference
    appends to `ok` when given (the caller prints them only on success, so
    a failing run writes nothing to stdout); otherwise --verbose prints it
    at once.
    """
    path = match.group("path")
    line_no = int(match.group("line"))
    anchor = match.group("anchor")

    target = ROOT / path
    if not target.exists():
        problems.append(f"MISSINGFILE {path}:{line_no} {anchor}: {path} does not exist")
        return

    lines = target.read_text(encoding="utf-8", errors="replace").splitlines()
    if not 1 <= line_no <= len(lines):
        problems.append(f"BADLINE {path}:{line_no} {anchor}: file has {len(lines)} lines")
        return

    if anchor_re(anchor).search(lines[line_no - 1]):
        if args.verbose:
            line = f"ok {path}:{line_no} {anchor}"
            if ok is None:
                print(line)
            else:
                ok.append(line)
        return

    if args.update:
        stale.setdefault(path, []).append(
            Stale(path, line_no, anchor, anchor_lines(lines, anchor), match.span("line"))
        )
    else:
        problems.append(f"NOMATCH {path}:{line_no} {anchor}: anchor is not on that line")


def main() -> int:  # ruff: ignore[complex-structure, too-many-branches]
    """Run the threat-model reference check, or rewrite stale anchors with --update."""
    parser = gate_parser(
        PROG,
        "Exit status: 0 every reference resolves, 1 one does not, 2 bad invocation.",
        description=__doc__,
    )
    if isinstance(parser, int):
        return parser
    parser.add_argument(
        "--verbose",
        action="store_true",
        help="print each reference that resolves, not just the summary",
    )
    parser.add_argument(
        "--update",
        action="store_true",
        help=(
            "re-anchor stale references by the line shift that accounts for most "
            "of each file's, then check again; a reference that shift does not "
            "account for is left alone and reported"
        ),
    )
    args = parser.parse_args()

    if not DOC.exists():
        # 1, not 2: the invocation is fine, the check cannot run. 2 is
        # reserved for a bad argument.
        print(f"error: {DOC} not found", file=sys.stderr)
        return 1

    # Bytes, not read_text: --update writes the file back, and CRLF
    # normalisation would change its line endings.
    text = DOC.read_bytes().decode("utf-8")
    problems: list[str] = []
    checked = 0
    # Stale references per file; (start, end, replacement) spans --update
    # rewrites.
    stale: dict[str, list[Stale]] = {}
    rewrites: list[tuple[int, int, str]] = []

    for candidate in CANDIDATE_RE.finditer(text):
        if REF_RE.fullmatch(candidate.group(0)):
            continue
        problems.append(
            f"UNPARSED {candidate.group(0)[1:]}: a reference is `path:line anchor`, "
            f"with the anchor present"
        )

    ok: list[str] = []
    for match in REF_RE.finditer(text):
        checked += 1
        scan(match, args, problems, stale, ok)

    moves: list[str] = []
    for path, refs in stale.items():
        shift = file_shift(refs)
        for ref in refs:
            moved = ref.line + shift
            if moved not in ref.hits:
                where = ", ".join(str(h) for h in ref.hits) or "nowhere in the file"
                problems.append(
                    f"NOMATCH {path}:{ref.line} {ref.anchor}: anchor is not on that line "
                    f"(it is on {where})"
                )
                continue
            moves.append(f"{path}:{ref.line} -> {moved}  {ref.anchor}")
            rewrites.append((*ref.span, str(moved)))

    rewrote = ""
    if rewrites:
        # Last first, so earlier offsets stay valid as the text changes.
        for start, end, replacement in sorted(rewrites, reverse=True):
            text = text[:start] + replacement + text[end:]
        DOC.write_bytes(text.encode("utf-8"))
        rewrote = f"rewrote {len(rewrites)} reference(s) in {rel_display(DOC)}"

    # Findings are errors, not data: stderr, so stdout stays the clean
    # passing report. Hard errors (the check never ran) already use it.
    if problems:
        # stdout stays the clean passing report; buffered moves, the
        # rewrite count and verbose ok lines join the findings on stderr,
        # so a failed --update writes nothing to stdout.
        for move in moves:
            print(move, file=sys.stderr)
        if rewrote:
            print(rewrote, file=sys.stderr)
        for line in ok:
            print(line, file=sys.stderr)
        print(f"{len(problems)} threat model reference problem(s):", file=sys.stderr)
        for problem in problems:
            print(f"  {problem}", file=sys.stderr)
        return 1

    for line in ok:
        print(line)
    if rewrote:
        print(rewrote)
    for move in moves:
        print(move)

    print(f"threat model: {checked} file:line reference(s) resolve")
    return 0


if __name__ == "__main__":
    main_guard(PROG, main)
