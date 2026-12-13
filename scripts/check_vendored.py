#!/usr/bin/env python3
"""Verify every file in deps/ against the SHA-256 digests in deps/SHA256SUMS.

The vendored headers are downloaded from upstream, not resolved through a
package manager, so nothing else in the tree records which bytes were reviewed.
A header swapped in without a matching line in SHA256SUMS, or a line edited to
match a header from somewhere unexpected, both compile and ship. `make lint`
runs this check, so CI rejects either.

deps/README.md documents where each file comes from and under which license,
including the upstream commit each vendored header was taken from; this script
is the machine-readable half of the same record. It rejects a vendored header
whose entry names no commit, whose version disagrees with the version in its own
bytes, or whose Source is not one of the approved upstream hosts.

The shipped README.md restates the same three facts in a table; this asserts
it against deps/README.md (the record gen_sbom.py derives SBOM.cdx.json from),
so a header swap cannot leave the front page naming the old version.

--update rewrites deps/SHA256SUMS from the files on disk, for a deliberate
header swap. Review the diff before committing it: the point of the check is
that changing a digest is a conscious act.
"""

import hashlib
import re
import sys
import unicodedata
from typing import NamedTuple

from gate_common import ROOT, gate_parser, main_guard, rel_display

PROG = "check_vendored.py"


DEPS = ROOT / "deps"
SUMS = DEPS / "SHA256SUMS"
CHUNK = 1 << 20


def digest(path):
    h = hashlib.sha256()
    with path.open("rb") as f:
        for block in iter(lambda: f.read(CHUNK), b""):
            h.update(block)
    return h.hexdigest()


# README.md documents the deps; it is not vendored.
NOT_VENDORED = {SUMS.name, "README.md"}

# A SHA256SUMS line is "<hex digest>  <path>": two fields, the digest a full
# 64-hex-character SHA-256.
SUMS_FIELDS = 2
DIGEST_HEX_CHARS = 64

README = DEPS / "README.md"

# deps/README.md records each vendored header's provenance as bulleted fields
# in its section: "**Commit:** `<40 hex>`" (upstream revision), version,
# source URL, and license. First-party files (tsf_tml.h, windows_stub.h) have
# no upstream and no commit.
COMMIT_RE = re.compile(r"^[-*]\s+\*\*Commit:\*\*\s*`([0-9a-f]{40})`", re.MULTILINE)
VERSION_RE = re.compile(r"^[-*]\s+\*\*Version:\*\*\s*(.+?)\s*$", re.MULTILINE)
PACKAGE_RE = re.compile(r"^[-*]\s+\*\*Package:\*\*\s*`?([A-Za-z0-9_.-]+)`?", re.MULTILINE)
SOURCE_RE = re.compile(r"^[-*]\s+\*\*Source:\*\*\s*(\S+)", re.MULTILINE)
LICENSE_RE = re.compile(r"^[-*]\s+\*\*License:\*\*\s*(.+?)\s*$", re.MULTILINE)
PURPOSE_RE = re.compile(r"^[-*]\s+\*\*Purpose:\*\*\s*(.+?)\s*$", re.MULTILINE)
SECTION_RE = re.compile(r"^##\s+(.+)$", re.MULTILINE)
NAME_RE = re.compile(r"[A-Za-z0-9_.-]+\.h")
FIRST_PARTY_RE = re.compile(r"first-party")

# The version a vendored file states in its own bytes, read two ways:
# miniaudio has the triple in macros; the two TinySoundFont headers have no
# version macro, only the line-1 banner. The bytes matter because
# deps/README.md's version is what gen_sbom.py writes into SBOM.cdx.json for
# scanners to match advisories against; a header swapped without updating the
# README makes every advisory for the shipped release a miss.
#
# Where a vendored header may come from. A Source line naming any other URL
# fails at lint time, the machine-readable half of deps/README.md's update
# checklist (download from the listed URL). Otherwise a lookalike host with a
# matching name and a commit-shaped string would pass every other check: the
# digest records which bytes shipped, nothing records the host. Both
# upstreams are on github.com; moving off it is a deliberate edit here.
#
# Host alone is not enough: an unrelated repository on GitHub is still a
# swapped provenance, so the set names repositories too, and e.g.
# github.com/attacker/miniaudio fails. Adding an upstream is a deliberate
# edit, argued like adding a host.
SOURCE_SCHEME = "https"
SOURCE_HOSTS = {"github.com"}
SOURCE_REPOS = {
    "github.com/mackron/miniaudio",
    "github.com/schellingb/TinySoundFont",
}

# README.md, the front page of the repository and the release archive, holds
# a second hand-written copy of each vendored header's version, upstream, and
# license. Like deps/README.md it must not drift from the bytes (scanners
# match advisories against it; consumers read the attribution). Only its own
# section is parsed, so other tables are not read as dependency rows.
SHIPPED_README = ROOT / "README.md"
DEPENDENCIES_HEADING = "Dependencies"
SHIPPED_ROW_RE = re.compile(
    r"^\|\s*\[(?P<package>[^\]]+)\]\((?P<source>[^)]+)\)\s*"
    r"\|\s*(?P<version>[^|]+?)\s*\|\s*(?P<license>[^|]+?)\s*\|[^|]*\|\s*$",
    re.MULTILINE,
)


# Upstream's license text carries an annotating parenthetical ("MIT-0 /
# Public Domain (Dual-licensed)") that the shipped table drops, so compare
# grants: split on "/", drop from the first "(", giving the tokens gen_sbom.py
# writes into SBOM.cdx.json.
def license_tokens(declared):
    # casefold, not lower: the tokens are compared case-insensitively
    # (gen_sbom.py writes them the same way), and lower misses the
    # expansions casefold folds (sharp s, Kelvin sign) that textkey folds.
    return {t.split("(", 1)[0].strip().casefold() for t in declared.split("/") if t.strip()}


# A repository URL is "https://host/owner/repo"; anything shorter is a page,
# not a repository a commit can be fetched from.
SOURCE_PATH_PARTS = 2
SOURCE_URL_RE = re.compile(r"^(?P<scheme>[a-z][a-z0-9+.-]*)://(?P<host>[^/?#]+)/?(?P<path>[^?#]*)")

VERSION_MACROS = ("MA_VERSION_MAJOR", "MA_VERSION_MINOR", "MA_VERSION_REVISION")
VERSION_MACRO_RES = tuple(
    re.compile(rf"^#define\s+{macro}\s+(\d+)\s*$", re.MULTILINE) for macro in VERSION_MACROS
)
BANNER_RE = re.compile(r"^/\*\s*\S+\s+-\s+v(\d+(?:\.\d+)*)\s+-")


def header_version(path):
    """The version path states in its own bytes, or None if it states none."""
    # Headers are kept byte for byte (upstream tsf.h and tml.h are CRLF):
    # decode leniently, let the regexes absorb \r. An undecodable byte in
    # upstream's header is not this check's finding.
    text = path.read_text(encoding="utf-8", errors="replace")
    parts = []
    for pattern in VERSION_MACRO_RES:
        match = pattern.search(text)
        if match is None:
            parts = []
            break
        parts.append(match.group(1))
    if parts:
        return ".".join(parts)
    match = BANNER_RE.search(text)
    return match.group(1) if match else None


# The license token a header states in its own banner comment, for the
# headers carrying one: tsf.h "LICENSE (MIT)", tml.h "LICENSE (ZLIB)".
# entry_problems compares it (case-insensitively) against the License
# field deps/README.md records, the same bytes-vs-record check
# header_version() runs for versions: a swap relicensing a header (or a
# README edit correcting a wrong claim) must move both, or the SBOM
# inventories a grant the shipped bytes do not state. miniaudio.h
# states its grant at the file tail instead, covered by
# nested_licenses() below.
BANNER_LICENSE_RE = re.compile(r"LICENSE\s*\(([A-Za-z0-9.-]+)\)")


def banner_license(path):
    """The license token path's banner names, or None if it names none."""
    text = path.read_text(encoding="utf-8", errors="replace")
    match = BANNER_LICENSE_RE.search(text)
    return match.group(1) if match else None


# Decoder versions bundled in miniaudio.h as ma_dr_* sections (dr_wav /
# dr_flac / dr_mp3). gen_sbom.py inventories each from these macros, so a
# swap moving one without the inventory is entry_problems' drift, one level
# down. The sections carry no license banner of their own: the file-tail
# grant (Public Domain / MIT-0, the miniaudio grant) is the only license
# statement covering them, so nested_licenses() requires that tail grant
# to be present. A swap dropping it leaves the bundled decoders with no
# stated grant at all, which neither gate may invent as MIT-0.
NESTED_VERSION_MACROS = {
    "MA_DR_WAV": (
        "MA_DR_WAV_VERSION_MAJOR",
        "MA_DR_WAV_VERSION_MINOR",
        "MA_DR_WAV_VERSION_REVISION",
    ),
    "MA_DR_FLAC": (
        "MA_DR_FLAC_VERSION_MAJOR",
        "MA_DR_FLAC_VERSION_MINOR",
        "MA_DR_FLAC_VERSION_REVISION",
    ),
    "MA_DR_MP3": (
        "MA_DR_MP3_VERSION_MAJOR",
        "MA_DR_MP3_VERSION_MINOR",
        "MA_DR_MP3_VERSION_REVISION",
    ),
}


def nested_versions(path):
    """The bundled dr_* versions a header states in its own bytes, by prefix."""
    text = path.read_text(encoding="utf-8", errors="replace")
    stated = {}
    for prefix, macros in NESTED_VERSION_MACROS.items():
        parts = []
        for macro in macros:
            m = re.search(rf"^#define\s+{macro}\s+(\d+)\s*$", text, re.MULTILINE)
            if m is None:
                parts = []
                break
            parts.append(m.group(1))
        if parts:
            stated[prefix] = ".".join(parts)
    return stated


# File-tail license grant in miniaudio.h: "ALTERNATIVE 1 - Public Domain"
# and "ALTERNATIVE 2 - MIT No Attribution". Both halves must be present;
# either alone is a different grant than the one gen_sbom.py inventories.
NESTED_LICENSE_ALTERNATIVES = (
    "ALTERNATIVE 1 - Public Domain",
    "ALTERNATIVE 2 - MIT No Attribution",
)


def nested_licenses(path):
    """The SPDX ids the file-tail grant in a header states, or [].

    miniaudio.h ends with a dual grant (Public Domain or MIT-0); the SPDX
    half is MIT-0. Returns [] when either alternative is missing, so a
    caller fails loud instead of inventorying a grant the bytes no longer
    state. The tail is searched, not versioned: the grant has no version
    triple, and the header digest in deps/SHA256SUMS pins its bytes.
    """
    text = path.read_text(encoding="utf-8", errors="replace")
    if not all(alt in text for alt in NESTED_LICENSE_ALTERNATIVES):
        return []
    return ["MIT-0"]


class Entry(NamedTuple):
    """What deps/README.md claims about one file in deps/."""

    package: str | None
    version: str | None
    commit: str | None
    source: str | None
    license: str | None
    purpose: str | None
    first_party: bool


def readme_entries():
    """Map each deps/ file named in a README section to how it is claimed.

    A section either records the upstream commit or says the file is
    first-party; one claiming neither leaves the bytes' origin unrecorded.

    gen_sbom.py reads the same records, so SBOM provenance and the provenance
    enforced here come from one parse of one file.
    """
    text = README.read_text(encoding="utf-8")
    entries = {}
    for m in SECTION_RE.finditer(text):
        rest = text[m.end() :]
        nxt = rest.find("\n## ")
        body = rest if nxt < 0 else rest[:nxt]
        commit = COMMIT_RE.search(body)
        first_party = not commit and bool(FIRST_PARTY_RE.search(body))
        version = VERSION_RE.search(body)
        source = SOURCE_RE.search(body)
        license_ = LICENSE_RE.search(body)
        purpose = PURPOSE_RE.search(body)
        package = PACKAGE_RE.search(body)
        entry = Entry(
            package=package.group(1) if package else None,
            version=version.group(1) if version else None,
            commit=commit.group(1) if commit else None,
            source=source.group(1) if source else None,
            license=license_.group(1) if license_ else None,
            purpose=purpose.group(1) if purpose else None,
            first_party=first_party,
        )
        for name in NAME_RE.findall(m.group(1)):
            entries[name] = entry
    return entries


def source_problems(name, source):
    """Why a vendored entry's recorded Source is not one of the approved upstreams."""
    problem = ""
    if source is None:
        problem = f"{name} NOSOURCE  its section records no source URL"
    else:
        match = SOURCE_URL_RE.match(source)
        parts = [p for p in match.group("path").split("/") if p] if match else []
        # casefold, matching textkey's identity fold: a Kelvin sign or
        # sharp s in a host/repo spelling folds the same way a bank name
        # does, where lower would leave it distinct.
        host = match.group("host").casefold() if match else ""
        repo = f"{host}/{'/'.join(parts[:2]).removesuffix('.git')}" if parts else ""
        if match is None:
            problem = f"{name} BADSOURCE  source {source!r} is not an absolute URL"
        elif match.group("scheme") != SOURCE_SCHEME:
            problem = f"{name} BADSOURCE  source {source!r} is not {SOURCE_SCHEME}://"
        elif host not in SOURCE_HOSTS:
            allowed = ", ".join(sorted(SOURCE_HOSTS))
            problem = f"{name} BADSOURCE  source host {host!r} is not one of {allowed}"
        elif len(parts) < SOURCE_PATH_PARTS:
            problem = f"{name} BADSOURCE  source {source!r} names no repository"
        elif repo.casefold() not in {r.casefold() for r in SOURCE_REPOS}:
            allowed = ", ".join(sorted(SOURCE_REPOS))
            problem = f"{name} BADSOURCE  source repository {repo!r} is not one of {allowed}"
    return [problem] if problem else []


def entry_problems(name, entry):
    """What deps/README.md claims about one file in deps/ fails to hold.

    First-party files have no upstream, so the commit, version and source
    checks skip them.
    """
    readme = rel_display(README)
    findings = []
    if entry is None:
        findings.append(f"{name} UNDOCUMENTED  no section in {readme}")
    elif entry.first_party:
        return findings
    elif entry.commit is None:
        findings.append(
            f"{name} NOPROVENANCE  its {readme} section names no upstream commit and does not "
            f"claim the file first-party"
        )
    elif entry.version is None:
        findings.append(f"{name} NOVERSION  its {readme} section records no version")
        findings += source_problems(name, entry.source)
    else:
        findings += source_problems(name, entry.source)
        stated = header_version(DEPS / name)
        if stated is None:
            findings.append(
                f"{name} UNREADABLE-VERSION  states no version in its own bytes, so the "
                f"{entry.version!r} its {readme} section claims is unchecked"
            )
        elif stated != entry.version.removeprefix("v"):
            findings.append(
                f"{name} VERSION  {readme} claims {entry.version!r}, the file states {stated}"
            )
        if entry.license is not None:
            stated_license = banner_license(DEPS / name)
            if stated_license is not None and stated_license.casefold() not in license_tokens(
                entry.license
            ):
                findings.append(
                    f"{name} LICENSE  {readme} claims {entry.license!r}, "
                    f"the file states {stated_license!r}"
                )
    if name == "miniaudio.h":
        findings += nested_problems(name)
    return findings


def nested_problems(name):
    """What the bundled dr_* sections in miniaudio.h fail to state.

    The bundled dr_* decoders have no deps/README.md section, so their
    version macros and the file-tail grant are their only record.
    gen_sbom.py reads them into the shipped inventory; a swap bumping one
    must regenerate the SBOM. Absence fails loud: an unstated bundled
    version or grant cannot be inventoried.
    """
    stated_nested = nested_versions(DEPS / name)
    findings = [
        f"{name} NESTED-UNREADABLE  states no {prefix} version triple, so the "
        f"bundled decoder gen_sbom.py inventories from that prefix is unchecked"
        for prefix in NESTED_VERSION_MACROS
        if prefix not in stated_nested
    ]
    if not nested_licenses(DEPS / name):
        findings.append(
            f"{name} NESTED-UNLICENSED  its file-tail grant (Public Domain / MIT-0) is "
            f"absent, so the bundled dr_* decoders gen_sbom.py inventories as MIT-0 "
            f"carry no stated grant"
        )
    # c89atomic states no version macros, so its begin marker is the only
    # stated extent gen_sbom.py inventories it from; absence leaves it unrecorded.
    if "/* c89atomic.h begin */" not in (DEPS / name).read_text(encoding="utf-8", errors="ignore"):
        findings.append(
            f"{name} NESTED-MISSING  states no c89atomic begin marker, so the "
            f"bundled atomics header gen_sbom.py inventories is unchecked"
        )
    return findings


def shipped_readme_rows():
    """The dependency table README.md ships, as a list of row dicts.

    Only the Dependencies section is read. A row is a table line whose cells
    are an upstream link, the version, and the license (no other table in the
    document has this shape). No such row yields [], which the caller reports
    instead of treating a rewritten table as agreeing.
    """
    text = SHIPPED_README.read_text(encoding="utf-8")
    for m in SECTION_RE.finditer(text):
        if m.group(1).strip() != DEPENDENCIES_HEADING:
            continue
        rest = text[m.end() :]
        nxt = rest.find("\n## ")
        body = rest if nxt < 0 else rest[:nxt]
        return [row.groupdict() for row in SHIPPED_ROW_RE.finditer(body)]
    return []


def shipped_readme_problems(entries):
    """Where README.md's dependency table disagrees with deps/README.md.

    Two hand-written records of the same three facts; a header swap may
    update the SBOM's source but not the one readers see first. Version
    matters most: scanners match advisories against it, so a stale front page
    claims code no advisory was checked against.
    """
    readme = rel_display(SHIPPED_README)
    vendored = {entry.package: entry for entry in entries.values() if not entry.first_party}
    rows = shipped_readme_rows()
    if not rows:
        return [
            f"{readme} NOTABLE  no dependency table under its ## {DEPENDENCIES_HEADING} heading"
        ]

    findings = []
    listed = set()
    for row in rows:
        package = row["package"]
        listed.add(package)
        entry = vendored.get(package)
        if entry is None:
            findings.append(
                f"{readme} UNKNOWN  its table lists {package}, which "
                f"{rel_display(README)} records no vendored package for"
            )
            continue
        if None in {entry.version, entry.source, entry.license}:
            # entry_problems already reported the missing deps/README.md
            # field; comparing against None would repeat it as a disagreement.
            continue
        if row["source"] != entry.source:
            findings.append(
                f"{readme} SOURCE  {package} links {row['source']}, "
                f"{rel_display(README)} records {entry.source}"
            )
        if row["version"] != entry.version:
            findings.append(
                f"{readme} VERSION  {package} states {row['version']}, "
                f"{rel_display(README)} records {entry.version}"
            )
        if license_tokens(row["license"]) != license_tokens(entry.license):
            findings.append(
                f"{readme} LICENSE  {package} states {row['license']!r}, "
                f"{rel_display(README)} records {entry.license!r}"
            )
    findings += [
        f"{readme} UNLISTED  {package} is vendored but its table does not list it"
        for package in sorted(vendored)
        if package not in listed
    ]
    return findings


def vendored_files():
    return sorted(p for p in DEPS.iterdir() if p.is_file() and p.name not in NOT_VENDORED)


def unrecorded_dirs():
    """Subdirectories under deps/, which the digest list cannot describe.

    SHA256SUMS and vendored_files() cover only files directly in deps/, but
    build.zig puts deps/ on the translate-C include path, so a subdirectory
    header compiles into the DLL with no digest, upstream commit, or SBOM
    entry. Flattening is the fix; until then the directory is a finding,
    under --update too (it rewrites digests from the same flat view).
    """
    return sorted(p.name for p in DEPS.iterdir() if p.is_dir())


def read_sums():
    """Recorded digests by name, plus the SHA256SUMS lines that parse as none.

    Malformed lines are returned, not printed, so they reach the problems
    list the exit status comes from; printing them here left the gate green.
    Names are NFC: macOS spells on-disk filenames in NFD while SHA256SUMS
    (authored in an editor) carries NFC, and the two spellings name one
    vendored file (the write side applies the same NFC, below).
    """
    recorded = {}
    malformed = []
    for lineno, raw in enumerate(SUMS.read_text(encoding="utf-8").splitlines(), 1):
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        parts = line.split(maxsplit=1)
        if len(parts) != SUMS_FIELDS or len(parts[0]) != DIGEST_HEX_CHARS:
            malformed.append(f"SHA256SUMS:{lineno} MALFORMED  {raw!r}")
            continue
        recorded[unicodedata.normalize("NFC", parts[1].strip().lstrip("*"))] = parts[0]
    return recorded, malformed


def main():  # ruff: ignore[complex-structure]
    parser = gate_parser(
        PROG,
        "Exit status: 0 deps/ matches SHA256SUMS, 1 they disagree, 2 bad invocation.",
        description=__doc__,
    )
    if isinstance(parser, int):
        return parser
    parser.add_argument(
        "--update",
        action="store_true",
        help="rewrite deps/SHA256SUMS from the files on disk, for a deliberate header swap",
    )
    args = parser.parse_args()

    files = vendored_files()
    on_disk = {unicodedata.normalize("NFC", p.name): digest(p) for p in files}

    nested = [
        f"{name}/ UNINVENTORIED  a subdirectory of deps/ carries no digest, "
        "upstream commit or SBOM entry"
        for name in unrecorded_dirs()
    ]
    if nested:
        for finding in nested:
            print(finding, file=sys.stderr)
        print(f"{len(nested)} finding(s) disagree with {rel_display(SUMS)}", file=sys.stderr)
        return 1

    if args.update:
        # Bytes, not write_text: deps/ is `-text` in .gitattributes (digests
        # match on-disk bytes), and Windows would write CRLF.
        SUMS.write_bytes("".join(f"{on_disk[n]}  {n}\n" for n in sorted(on_disk)).encode("utf-8"))
        print(f"updated {rel_display(SUMS)} with {len(on_disk)} entries")
        return 0

    recorded, malformed = read_sums()
    problems = list(malformed)

    for name in sorted(on_disk):
        if name not in recorded:
            problems.append(f"{name} UNRECORDED  no digest in SHA256SUMS")
        elif recorded[name] != on_disk[name]:
            problems.append(f"{name} MISMATCH   recorded {recorded[name]}")

    problems += [
        f"{name} MISSING    recorded in SHA256SUMS but absent from deps/"
        for name in sorted(recorded)
        if name not in on_disk
    ]

    entries = readme_entries()
    for name in sorted(on_disk):
        problems += entry_problems(name, entries.get(name))

    problems += shipped_readme_problems(entries)

    for p in problems:
        print(p, file=sys.stderr)

    if problems:
        print(
            f"{len(problems)} finding(s) disagree with the recorded dependency state",
            file=sys.stderr,
        )
        return 1

    print(
        f"{len(on_disk)} vendored file(s) match {rel_display(SUMS)}, and the "
        f"dependency table in {rel_display(SHIPPED_README)} matches {rel_display(README)}"
    )
    return 0


if __name__ == "__main__":
    main_guard(PROG, main)
