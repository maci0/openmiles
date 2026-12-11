#!/usr/bin/env python3
"""Assert the release archive carries every file the files it carries refer to.

scripts/package_release.sh ships deps/SHA256SUMS and SBOM.cdx.json beside the
DLL, and both name digests of the vendored headers. An archive holding those
records without the files they describe cannot be checked: `sha256sum -c
deps/SHA256SUMS` fails on every entry. Likewise a relative link from a shipped
file to one the archive lacks is dead.

The packaging script stages what its list names and never looks at what those
files point at, so a header vendored or a doc written after the list was last
edited ships silently incomplete. `make lint` runs this gate, so CI rejects
either.

The entry list is read out of package_release.sh rather than restated here, so
the gate and the packager cannot disagree about what ships.
"""

import argparse
import posixpath
import re
import sys

from gate_common import ROOT, main_guard, version_scan

PROG = "check_release_archive.py"


PACKAGER = ROOT / "scripts" / "package_release.sh"
SUMS = ROOT / "deps" / "SHA256SUMS"

# One indented, double-quoted "archive name:tree path" entry of
# package_release.sh's `entries` array. Comments and the array delimiters
# cannot match, so the list is read without running the packager or a shell.
ENTRY_RE = re.compile(r'^\s+"(?P<name>[^":]+):(?P<src>[^"]+)"\s*$', re.MULTILINE)

# A Markdown inline link or image; the target is the first field inside the
# parentheses. The caller strips title text and "#anchor".
LINK_RE = re.compile(r"\]\(([^)]*)\)")

# An inline HTML image reference, which Markdown files also carry (the
# README picture element). LINK_RE never sees these, so a shipped file
# naming one the archive lacks passed the gate while its reference 404ed
# on unpack. srcset carries one candidate per comma-separated entry, each
# "<url> <descriptor>".
SRC_RE = re.compile(r'\bsrc\s*=\s*"([^"]+)"')
SRCSET_RE = re.compile(r'\bsrcset\s*=\s*"([^"]+)"')

# A SHA256SUMS line is "<hex digest>  <path>"; the path is the second field.
SUMS_LINE_RE = re.compile(r"^(?P<digest>[0-9a-f]{64})\s+(?P<path>\S.*)$")

# Link targets that resolve without the archive: a URL (has a scheme), or a
# bare anchor (a heading in the same file).
EXTERNAL_SCHEMES = ("http://", "https://", "mailto:", "ftp://")


def parse_entries(text: str) -> list[tuple[str, str]]:
    """Return the (archive name, tree path) pairs package_release.sh stages."""
    return [(m["name"], m["src"]) for m in ENTRY_RE.finditer(text)]


def read_sums(text: str) -> list[str]:
    """Return the paths deps/SHA256SUMS records, in file order."""
    return [m["path"] for m in map(SUMS_LINE_RE.match, text.splitlines()) if m]


def link_target(raw: str) -> str | None:
    r"""Return the relative path a Markdown link points at, or None.

    None for an empty target, a URL, or a bare anchor. A target is "<path>",
    "<path>#anchor", "<path>?query", or "<path> \"title\""; only the first
    field names a file.
    """
    target = raw.split(maxsplit=1)[0].strip() if raw.strip() else ""
    target = target.split("#", 1)[0].split("?", 1)[0]
    if not target or target.startswith(EXTERNAL_SCHEMES):
        return None
    return target


def main() -> int:  # noqa: C901
    _rc = version_scan(PROG, ROOT, sys.argv[1:])
    if _rc is not None:
        return _rc
    ap = argparse.ArgumentParser(
        prog=PROG,
        allow_abbrev=False,
        # Keep the docstring's paragraphs; the default formatter reflows them
        # into one (every sibling gate passes this).
        formatter_class=argparse.RawDescriptionHelpFormatter,
        description=__doc__,
        epilog="Exit status: 0 the archive carries what it names, 1 it does not, 2 bad invocation.",
    )
    ap.add_argument(
        "--version",
        action="store_true",
        help="show this script's version",
    )
    ap.parse_args()

    entries = parse_entries(PACKAGER.read_text(encoding="utf-8"))
    if not entries:
        print(
            f"{PROG}: no entries parsed from {PACKAGER.relative_to(ROOT)}; "
            "the entry list is what this gate reads",
            file=sys.stderr,
        )
        return 1
    shipped = {name for name, _ in entries}

    problems: list[str] = []

    # deps/SHA256SUMS ships, so every path it records must ship beside it or
    # whoever unpacks the archive cannot check it.
    for path in read_sums(SUMS.read_text(encoding="utf-8")):
        name = posixpath.join("deps", path)
        if name not in shipped:
            problems.append(
                f"{name} is recorded in {SUMS.relative_to(ROOT)} "
                "but the release archive does not carry it"
            )

    # A relative link from a shipped file is dead unless the archive carries
    # its target. Resolve against the entry's own directory: the archive
    # unpacks flat and the link was written from the file's tree position.
    # HTML src/srcset references are checked the same way: Markdown files
    # carry them beside Markdown links, and the archive owes both.
    for name, src in entries:
        src_path = ROOT / src
        if src_path.suffix != ".md" or not src_path.is_file():
            continue
        here = posixpath.dirname(name)
        text = src_path.read_text(encoding="utf-8")
        refs = [(m.start(), m.group(1)) for m in LINK_RE.finditer(text)]
        refs += [(m.start(), m.group(1)) for m in SRC_RE.finditer(text)]
        for m in SRCSET_RE.finditer(text):
            refs += [(m.start(), cand.split(maxsplit=1)[0]) for cand in m.group(1).split(",")]
        for pos, raw in refs:
            target = link_target(raw)
            if target is None:
                continue
            resolved = posixpath.normpath(posixpath.join(here, target))
            if resolved not in shipped:
                line = text.count("\n", 0, pos) + 1
                problems.append(
                    f"{name}:{line} links {target}, which the release archive does not carry"
                )

    for p in problems:
        print(p)

    if problems:
        print(
            f"{len(problems)} finding(s) the release archive cannot satisfy; "
            "add the entry to package_release.sh"
        )
        return 1

    print(
        f"{len(entries)} copied archive entry/entries carry every file "
        f"{SUMS.relative_to(ROOT)} records and every file the shipped docs link"
    )
    return 0


if __name__ == "__main__":
    main_guard(PROG, main)
