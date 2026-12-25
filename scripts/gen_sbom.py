#!/usr/bin/env python3
"""Generate SBOM.cdx.json: the third-party components this project ships.

deps/ is vendored source, not a package-manager download, and the one Python
package the project declares lives in a requirements.txt no build reads. Neither
leaves a machine-readable inventory behind, so a consumer of the DLL cannot tell
what third-party code is inside it and a vulnerability scanner has nothing to
match against a CVE database. This writes that inventory as CycloneDX 1.6.

Every field is derived from the tree rather than typed in: the vendored
components, their upstream commits and their licenses come from deps/README.md
through check_vendored.readme_entries(), their digests from deps/SHA256SUMS,
the pip components from scripts/requirements.txt and
scripts/requirements-tools.txt, the bare-tarball tools (uv, shellcheck, Zig)
from the Makefile pins, the GitHub Actions from
.github/workflows/, and the project version from build.zig.zon. A vendored file
that stops recording its provenance fails here the same way it fails
check_vendored.py.

A vendored license is also checked against the project license, not just
recorded. Those headers are compiled into the shipped DLL, so a grant the
project cannot redistribute under GPL-2.0-or-later is a compliance failure, and
without this check it would reach the inventory looking like any other entry.

The output is byte-identical for identical inputs: no timestamp, no serial
number, components in a fixed order. The release archive is compared byte for
byte across two timezones, and a generated timestamp would make that comparison
fail for no reason.

--check compares the committed SBOM.cdx.json against what this run would write
and exits 1 when they differ, so a header swap or a pip bump that forgets the
inventory fails `make lint` instead of publishing a stale one.
"""

import json
import re
import sys
from collections.abc import Iterator
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

from check_vendored import DEPS, nested_licenses, read_sums, readme_entries
from gate_common import ROOT, gate_parser, main_guard, rel_display

PROG = "gen_sbom.py"
SBOM = ROOT / "SBOM.cdx.json"
ZON = ROOT / "build.zig.zon"
REQUIREMENTS = ROOT / "scripts" / "requirements.txt"
TOOLS_REQUIREMENTS = ROOT / "scripts" / "requirements-tools.txt"
LICENSE = ROOT / "LICENSE"
MAKEFILE = ROOT / "Makefile"
WORKFLOWS = ROOT / ".github" / "workflows"

# CycloneDX spec version and the project's license id, asserted against
# LICENSE below so a relicensing fails the gate instead of going stale.
SPEC_VERSION = "1.6"
PROJECT_LICENSE = "GPL-2.0-or-later"
PROJECT_LICENSE_BANNER = "GNU GENERAL PUBLIC LICENSE"

# deps/README.md writes licenses as upstream does, not always as an SPDX id:
# miniaudio is "MIT-0 / Public Domain (Dual-licensed)". The SPDX half carries
# the grant; the alternative is dropped. A grant name outside KNOWN_NON_SPDX or
# an id outside SPDX_IDS stops the build instead of entering the inventory
# unresolvable.
#
# Ids a vendored header realistically arrives under, redistributable or not.
# Incompatible ones are listed deliberately so GPL_COMPATIBLE rejects them with
# "not one GPL-2.0-or-later can redistribute", not the misleading "neither an
# SPDX id nor a known grant name" that sends a maintainer hunting a typo.
KNOWN_NON_SPDX = {
    "Public Domain",
}

SPDX_IDS = {
    "0BSD",
    "Apache-2.0",
    "Artistic-2.0",
    "BSD-2-Clause",
    "BSD-3-Clause",
    "BSL-1.0",
    "BUSL-1.1",
    "CC-BY-NC-4.0",
    "CC0-1.0",
    "Elastic-2.0",
    "GPL-2.0-only",
    "ISC",
    "LGPL-2.1-only",
    "MIT",
    "MIT-0",
    "MPL-2.0",
    "SSPL-1.0",
    "Unlicense",
    "Zlib",
}

# The ids above that GPL-2.0-or-later can carry under both GPLv2 and GPLv3 (a
# recipient may pick either). Vendored headers are compiled into the DLL and
# redistributed under the project license: non-commercial or source-available
# terms are not redistributable, and a permissive id with a patent grant hands
# on a license the project never chose to give.
#
# An id outside this set stops the build. Adding one is deliberate: check it
# against the project license first, as PIP_LICENSES is. The test is
# one-directional on purpose.
# Apache-2.0 is absent because GPLv2 cannot carry its patent and
# indemnification terms. GPL-2.0-only is absent because the combined work
# would lose the "or later" grant.
GPL_COMPATIBLE = {
    "0BSD",
    "Artistic-2.0",
    "BSD-2-Clause",
    "BSD-3-Clause",
    "BSL-1.0",
    "CC0-1.0",
    "ISC",
    "LGPL-2.1-only",
    "MIT",
    "MIT-0",
    "MPL-2.0",
    "Unlicense",
    "Zlib",
}

# The license of each scripts/requirements.txt package, from that release's
# metadata; check a new package before adding it. Not gated on GPL_COMPATIBLE:
# these are used by a developer-side parity gate, not compiled into the DLL.
PIP_LICENSES = {"pefile": "MIT"}

# The same for scripts/requirements-tools.txt: ruff, yamllint, and yamllint's
# transitives pyyaml and pathspec, from each release's metadata. Not compiled
# into the DLL, so not gated on GPL_COMPATIBLE; recorded so a scanner matches
# the whole declared surface. yamllint (a tool the gate runs, not a grant the
# project redistributes) is recorded as GPL-3.0-or-later, not -only.
TOOL_LICENSES = {
    "ruff": "MIT",
    "yamllint": "GPL-3.0-or-later",
    "pyyaml": "MIT",
    "pathspec": "MPL-2.0",
}

# A requirements.txt record is a pin line plus backslash-continued
# "--hash=sha256:<64 hex>" lines, joined before matching so the parse sees the
# logical record the installer does.
PIP_PIN_RE = re.compile(r"^([A-Za-z0-9_.-]+)==(\S+)((?:\s*--hash=sha256:[0-9a-f]{64})+)$")
PIP_HASH_RE = re.compile(r"--hash=sha256:([0-9a-f]{64})")
ZON_VERSION_RE = re.compile(r'^\s*\.version\s*=\s*"([^"]*)"', re.MULTILINE)

# The license of each SHA-pinned GitHub Action, from its upstream repository
# (all MIT), so scanners match them like the pip pins. An action with no
# entry fails the generator instead of entering the inventory unlicensed.
ACTION_LICENSES = {
    "actions/attest-build-provenance": "MIT",
    "actions/cache": "MIT",
    "actions/checkout": "MIT",
    "actions/deploy-pages": "MIT",
    "actions/upload-artifact": "MIT",
    "actions/upload-pages-artifact": "MIT",
    "oven-sh/setup-bun": "MIT",
    "softprops/action-gh-release": "MIT",
}

# System tools the gates invoke by name and refuse at any other version
# (Makefile OBJDUMP_VERSION/ZIP_VERSION/PYTHON_VERSION/GIT_MIN_VERSION/
# TAR_MIN_VERSION/COREUTILS_MIN_VERSION).
# Not downloaded like uv/shellcheck/zig, so no digest, but
# the pin is part of the verification surface (objdump parses the shipped PE,
# readelf asserts the ELF hardening, zip writes the shipped archive, python
# runs every gate, git reads the history the release-version gate fails
# closed on, tar extracts every hash-verified tarball, coreutils supplies
# dd/od and sha256sum), so scanners must see which
# versions gated the release. Licenses: binutils GPL-3.0-or-later, Info-ZIP
# its own BSD-style terms, Python PSF-2.0, git GPL-2.0-only, GNU tar and
# coreutils GPL-3.0-or-later.
#
# git, tar and coreutils are floors (>=) and python a
# minor (PYTHON_VERSION, any 3.12.x); recorded as exact versions, a scanner
# would match advisories for releases that never ran, so they carry an
# openmiles:version-constraint property. objdump, readelf and zip are exact pins.
# tar and coreutils floors bind GNU builds only: `make check-host-tools`
# accepts BSD tar/dd/od beside them, and the constraint says so, so a
# scanner does not read the GNU floor as a requirement on every host.
# gh has no entry here: TARBALL_TOOLS already inventories the exact gh
# release.yml installs (GH_VERSION, digest-verified). A second component
# for the GH_MIN_VERSION floor would name a version that never ran (2.40.0
# beside the installed 2.45.0) and a scanner would match advisories
# against both.
SYSTEM_TOOLS = (
    # name, version var, license id or name, external reference, constraint
    (
        "objdump",
        "OBJDUMP_VERSION",
        "GPL-3.0-or-later",
        "https://www.gnu.org/software/binutils/",
        None,
    ),
    (
        "readelf",
        "OBJDUMP_VERSION",
        "GPL-3.0-or-later",
        "https://www.gnu.org/software/binutils/",
        None,
    ),
    ("zip", "ZIP_VERSION", "Info-ZIP", "https://infozip.sourceforge.net/", None),
    ("python", "PYTHON_VERSION", "PSF-2.0", "https://www.python.org/", "3.12.x"),
    ("git", "GIT_MIN_VERSION", "GPL-2.0-only", "https://git-scm.com/", ">=2.43.0"),
    (
        "tar",
        "TAR_MIN_VERSION",
        "GPL-3.0-or-later",
        "https://www.gnu.org/software/tar/",
        ">=1.35 (GNU) or BSD tar",
    ),
    (
        "coreutils",
        "COREUTILS_MIN_VERSION",
        "GPL-3.0-or-later",
        "https://www.gnu.org/software/coreutils/",
        ">=9.4 (GNU) or BSD dd/od",
    ),
)

# A `uses:` line naming owner/repo@<40-hex> with a trailing "# vX.Y.Z" tag
# comment. Anything else (floating tag, branch, missing comment) is rejected:
# a mutable ref has no integrity to inventory.
ACTION_RE = re.compile(
    r"^\s*-?\s*uses:\s*(?P<path>[A-Za-z0-9_.-]+/[A-Za-z0-9_./-]+)@(?P<sha>[0-9a-f]{40})"
    r"\s+#\s*(?P<version>v\d+\.\d+\.\d+)\s*$",
    re.MULTILINE,
)
USES_RE = re.compile(r"^\s*-?\s*uses:\s*(\S+)", re.MULTILINE)


def pip_records(text: str) -> Iterator[tuple[int, str]]:
    """Yield (lineno, logical record) for every non-comment line in the file.

    A trailing backslash continues a record (pip's hash list under one pin).
    An unterminated continuation at EOF is yielded as is, so the pin check
    names the line instead of silently losing the last requirement.

    Yields:
        (lineno, logical record) tuples.

    """
    pending = ""
    start = 0
    for lineno, raw in enumerate(text.splitlines(), 1):
        line = raw.split("#", 1)[0].rstrip()
        if not line.strip():
            continue
        if not pending:
            start = lineno
        stripped = line.strip()
        if stripped.endswith("\\"):
            pending += stripped[:-1] + " "
            continue
        if pending:
            yield start, pending + stripped
            pending = ""
        else:
            yield start, stripped
    if pending:
        yield start, pending


def spdx_ids(declared: str, where: str) -> list[str]:
    """Return the SPDX ids in a license field, or fail naming the field.

    A dual grant keeps every SPDX id it lists, so a consumer can pick. A
    trailing parenthetical ("(Dual-licensed)") describes rather than adds a
    grant, so it is cut before lookup.
    """
    ids = []
    for part in declared.split("/"):
        token = part.split("(", 1)[0].strip()
        if not token or token in KNOWN_NON_SPDX:
            continue
        if token not in SPDX_IDS:
            sys.exit(
                f"error: {where}: license {token!r} is neither an SPDX id nor a known grant name"
            )
        ids.append(token)
    if not ids:
        sys.exit(f"error: {where}: no SPDX license id in {declared!r}")
    return ids


def check_redistributable(ids: list[str], where: str) -> None:
    """Fail unless every grant is one the project can redistribute under PROJECT_LICENSE.

    spdx_ids only checks the id resolves; this checks it can be passed on. A
    header under an incompatible term compiles, hashes and lands in the
    inventory; this exit is the only thing that stops it shipping.
    """
    for token in ids:
        if token not in GPL_COMPATIBLE:
            sys.exit(
                f"error: {where}: license {token!r} is not one {PROJECT_LICENSE} can "
                f"redistribute; check it against the project license before adding it to "
                f"GPL_COMPATIBLE"
            )


def vendored_components(sums: dict[str, str]) -> list[dict[str, object]]:
    """One CycloneDX component per third-party header in deps/, README order.

    First-party files (tsf_tml.h, windows_stub.h) are not components; their
    digests travel in deps/SHA256SUMS inside the release archive.
    """
    components = []
    for name, entry in readme_entries().items():
        if entry.first_party:
            continue
        missing = [
            field
            for field in ("package", "version", "commit", "source", "license", "purpose")
            if getattr(entry, field) is None
        ]
        if missing:
            sys.exit(f"error: {DEPS.name}/{name}: deps/README.md records no {', '.join(missing)}")
        if name not in sums:
            sys.exit(f"error: {name}: no digest in deps/SHA256SUMS")
        version = entry.version.removeprefix("v")
        licenses = spdx_ids(entry.license, f"{name} license")
        check_redistributable(licenses, f"{DEPS.name}/{name}")
        # A github purl keys the component to its upstream repository, which
        # is what GHSA/OSV match on; pkg:generic names no repository a
        # scanner can look up. The owner/repo come from the recorded Source
        # (check_vendored.py already restricts it to an approved host/repo),
        # so a non-GitHub source fails here rather than losing its namespace.
        source_match = re.fullmatch(r"https://github\.com/([^/]+)/([^/]+)/?", entry.source)
        if source_match is None:
            sys.exit(
                f"error: {DEPS.name}/{name}: source {entry.source!r} names no "
                "github.com owner/repo for the component purl"
            )
        purl = f"pkg:github/{source_match.group(1)}/{source_match.group(2)}@{version}"
        components.append(
            {
                "type": "library",
                "bom-ref": purl,
                # Upstream name: CVE databases know "TinyMidiLoader", not "tml.h".
                "name": entry.package,
                "version": version,
                "scope": "required",
                "description": entry.purpose,
                "purl": purl,
                "licenses": [{"license": {"id": i}} for i in licenses],
                "hashes": [{"alg": "SHA-256", "content": sums[name]}],
                "externalReferences": [
                    {"type": "website", "url": entry.source},
                    {"type": "vcs", "url": f"{entry.source}/commit/{entry.commit}"},
                ],
                "properties": [
                    {"name": "openmiles:file", "value": f"{DEPS.name}/{name}"},
                    {"name": "openmiles:shipped-in-release", "value": "true"},
                ],
            }
        )
    if not components:
        sys.exit("error: deps/README.md records no vendored component")
    return components


def pip_components_from(
    path: Path, licenses: dict[str, str], label: str
) -> list[dict[str, object]]:
    """One component per exactly pinned, hash-pinned package in one file."""
    components = []
    for lineno, line in pip_records(path.read_text(encoding="utf-8")):
        match = PIP_PIN_RE.match(line)
        if not match:
            sys.exit(
                f"{rel_display(path)}:{lineno}: {line!r} is not an exact == pin "
                f"carrying at least one --hash=sha256"
            )
        name, version, hashes = match.groups()
        license_id = licenses.get(name)
        if license_id is None:
            sys.exit(f"error: {name} has no license for {label}; check it before recording it")
        digests = PIP_HASH_RE.findall(hashes)
        if len(set(digests)) != len(digests):
            sys.exit(f"{rel_display(path)}:{lineno}: {name} repeats a digest")
        components.append(
            {
                "type": "library",
                "bom-ref": f"pkg:pypi/{name}@{version}",
                "name": name,
                "version": version,
                "scope": "excluded",
                "purl": f"pkg:pypi/{name}@{version}",
                "licenses": [{"license": {"id": license_id}}],
                # The installer's artifact digests: integrity, not only
                # version, as for a vendored header.
                "hashes": [{"alg": "SHA-256", "content": d} for d in dict.fromkeys(digests)],
                "externalReferences": [
                    {"type": "distribution", "url": f"https://pypi.org/project/{name}/"}
                ],
                # Not in the DLL: recorded for the declared surface, flagged
                # so nobody reads it as shipped.
                "properties": [{"name": "openmiles:shipped-in-release", "value": "false"}],
            }
        )
    if not components:
        sys.exit(f"error: {rel_display(path)} declares no package")
    return components


def pip_components() -> list[dict[str, object]]:
    """One component per exactly pinned, hash-pinned package in both files."""
    return pip_components_from(REQUIREMENTS, PIP_LICENSES, "PIP_LICENSES") + pip_components_from(
        TOOLS_REQUIREMENTS, TOOL_LICENSES, "TOOL_LICENSES"
    )


def action_components() -> list[dict[str, object]]:
    """One component per distinct SHA-pinned GitHub Action in the workflows.

    Actions run at release time (one publishes it), so they are supply-chain
    surface though none is in the DLL. A floating ref (``@v4``, ``@main``)
    fails: the inventory would name unpinned bytes and let drift through.
    The comment tag is the version scanners match advisories against; the
    SHA is the integrity record, carried as the component hash like a
    vendored header's digest.
    """
    found = {}
    for path in sorted(WORKFLOWS.glob("*.yml")):
        text = path.read_text(encoding="utf-8")
        pinned = {
            (m.group("path"), m.group("sha"), m.group("version")) for m in ACTION_RE.finditer(text)
        }
        for raw in USES_RE.findall(text):
            if not any(raw == f"{p}@{s}" for p, s, _ in pinned):
                sys.exit(
                    f"error: {rel_display(path)}: action {raw!r} is not pinned to a "
                    f"40-hex SHA with a '# vX.Y.Z' tag comment"
                )
        for name, sha, version in pinned:
            prior = found.setdefault(name, (sha, version))
            if prior != (sha, version):
                sys.exit(
                    f"error: action {name} pinned inconsistently: "
                    f"{prior[0]} ({prior[1]}) vs {sha} ({version})"
                )
    if not found:
        sys.exit(f"error: no pinned GitHub Action in {rel_display(WORKFLOWS)}")
    components = []
    for name in sorted(found):
        sha, version = found[name]
        owner, _, repo = name.partition("/")
        license_id = ACTION_LICENSES.get(name)
        if license_id is None:
            sys.exit(
                f"error: action {name} has no license in ACTION_LICENSES; "
                "check it before recording it"
            )
        components.append(
            {
                "type": "library",
                "bom-ref": f"pkg:github/{name}@{version.removeprefix('v')}",
                "name": repo,
                "version": version.removeprefix("v"),
                "scope": "excluded",
                "purl": f"pkg:github/{name}@{version.removeprefix('v')}",
                "licenses": [{"license": {"id": license_id}}],
                "hashes": [{"alg": "SHA-1", "content": sha}],
                "externalReferences": [
                    {"type": "vcs", "url": f"https://github.com/{name}/commit/{sha}"}
                ],
                "properties": [
                    {"name": "openmiles:shipped-in-release", "value": "false"},
                    {"name": "openmiles:action-owner", "value": owner},
                ],
            }
        )
    return components


# The bare-tarball tools: uv (bootstraps the pip installs), shellcheck
# (lint-gate analyzer) and gh (the release job's publisher), each a single
# release tarball checked against a Makefile SHA-256 before extraction
# (check_toolchain_pins.py holds the order). Dependencies like the pip pins
# (not vendored, not in the DLL), inventoried with the digests the workflows
# verify so scanners see them too. Licenses: uv MIT OR Apache-2.0 (its PyPI
# license_expression), shellcheck GPL-3.0-or-later, gh MIT. Not redistributed
# in the DLL, so not gated on GPL_COMPATIBLE.
TARBALL_TOOLS = (
    # name, version var, digest var, license id, download base
    (
        "uv",
        "UV_VERSION",
        "UV_SHA256",
        "MIT OR Apache-2.0",
        "https://github.com/astral-sh/uv/releases",
    ),
    (
        "shellcheck",
        "SHELLCHECK_VERSION",
        "SHELLCHECK_SHA256",
        "GPL-3.0-or-later",
        "https://github.com/koalaman/shellcheck/releases",
    ),
    (
        "gh",
        "GH_VERSION",
        "GH_SHA256",
        "MIT",
        "https://github.com/cli/cli/releases",
    ),
)


def makefile_pins() -> dict[str, str]:
    """Read every Makefile version and digest pin by name."""
    text = MAKEFILE.read_text(encoding="utf-8")
    pins = {}
    for name in (
        "UV_VERSION",
        "UV_SHA256",
        "SHELLCHECK_VERSION",
        "SHELLCHECK_SHA256",
        "ZIG_LINUX_SHA256",
        "ZIG_WINDOWS_SHA256",
        "GH_VERSION",
        "GH_SHA256",
        "OBJDUMP_VERSION",
        "ZIP_VERSION",
        "PYTHON_VERSION",
        "GIT_MIN_VERSION",
        "GH_MIN_VERSION",
        "TAR_MIN_VERSION",
        "COREUTILS_MIN_VERSION",
    ):
        m = re.search(rf"^{name} := (\S+)\s*$", text, re.MULTILINE)
        if not m:
            sys.exit(f"error: Makefile pins no {name}; cannot inventory the tarball tools")
        pins[name] = m.group(1)
    return pins


def tarball_components() -> list[dict[str, object]]:
    """One component per bare-tarball tool, with the digest CI verifies."""
    pins = makefile_pins()
    components = []
    for name, version_var, digest_var, license_id, base in TARBALL_TOOLS:
        version = pins[version_var]
        digest = pins[digest_var]
        if not re.fullmatch(r"[0-9a-f]{64}", digest):
            sys.exit(f"error: Makefile {digest_var} is not a SHA-256 digest")
        components.append(
            {
                "type": "library",
                "bom-ref": f"pkg:generic/{name}@{version}",
                "name": name,
                "version": version,
                "scope": "excluded",
                "purl": f"pkg:generic/{name}@{version}",
                "licenses": [{"expression": license_id}],
                "hashes": [{"alg": "SHA-256", "content": digest}],
                "externalReferences": [{"type": "distribution", "url": f"{base}/"}],
                "properties": [{"name": "openmiles:shipped-in-release", "value": "false"}],
            }
        )
    return components


def system_tool_components() -> list[dict[str, object]]:
    """One component per version-pinned system tool, with no digest.

    objdump, zip and the Python interpreter (pinned to a minor) come from
    the host image, not a verified download, so there is no hash; the
    Makefile version pin is the integrity gate (release.yml and
    package_release.sh refuse any other version). tar and coreutils carry
    GNU floors beside accepted BSD builds, so their constraint names both.
    Recorded so scanners see
    the gated versions, flagged not shipped like the tarball tools.
    """
    pins = makefile_pins()
    components = []
    for name, version_var, license_id, url, constraint in SYSTEM_TOOLS:
        version = pins[version_var]
        if constraint is not None and version not in constraint:
            sys.exit(
                f"error: {name}: version-constraint {constraint!r} does not name "
                f"{version_var} {version!r}; update SYSTEM_TOOLS with the pin"
            )
        if license_id == "Info-ZIP":
            licenses = [{"license": {"name": license_id}}]
        else:
            licenses = [{"license": {"id": license_id}}]
        properties = [{"name": "openmiles:shipped-in-release", "value": "false"}]
        if constraint is not None:
            properties.append({"name": "openmiles:version-constraint", "value": constraint})
        components.append(
            {
                "type": "library",
                "bom-ref": f"pkg:generic/{name}@{version}",
                "name": name,
                "version": version,
                "scope": "excluded",
                "purl": f"pkg:generic/{name}@{version}",
                "licenses": licenses,
                "externalReferences": [{"type": "website", "url": url}],
                "properties": properties,
            }
        )
    return components


def project_version() -> str:
    """Read the project version from build.zig.zon."""
    match = ZON_VERSION_RE.search(ZON.read_text(encoding="utf-8"))
    if not match:
        sys.exit(f"error: no .version in {rel_display(ZON)}")
    return match.group(1)


ZON_ZIG_VERSION_RE = re.compile(r'^\s*\.minimum_zig_version\s*=\s*"([^"]*)"', re.MULTILINE)


def zig_component() -> dict[str, object]:
    """One component for the pinned Zig toolchain, with the CI digests.

    The version is the build.zig.zon pin every workflow reads; the digests
    are the Makefile pins both workflows check the download against before
    extraction (Linux tarball, Windows zip).
    """
    match = ZON_ZIG_VERSION_RE.search(ZON.read_text(encoding="utf-8"))
    if not match:
        sys.exit(f"error: no .minimum_zig_version in {rel_display(ZON)}")
    version = match.group(1)
    pins = makefile_pins()
    hashes = []
    for name in ("ZIG_LINUX_SHA256", "ZIG_WINDOWS_SHA256"):
        digest = pins[name]
        if not re.fullmatch(r"[0-9a-f]{64}", digest):
            sys.exit(f"error: Makefile {name} is not a SHA-256 digest")
        hashes.append({"alg": "SHA-256", "content": digest})
    return {
        "type": "application",
        "bom-ref": f"pkg:generic/zig@{version}",
        "name": "zig",
        "version": version,
        "scope": "excluded",
        "purl": f"pkg:generic/zig@{version}",
        "licenses": [{"license": {"id": "MIT"}}],
        "hashes": hashes,
        "externalReferences": [{"type": "distribution", "url": "https://ziglang.org/download/"}],
        "properties": [{"name": "openmiles:shipped-in-release", "value": "false"}],
    }


# The build-time graph CycloneDX consumers match advisories against. The DLL
# carries only the vendored headers, so the root depends on those alone; every
# other component is build/test surface (scope "excluded"), so no lint tool
# reads as a DLL runtime dependency. yamllint depends on its two pinned
# transitives. Without edges a vulnerable transitive reads as a direct pin to
# bump (the requirements files forbid that) instead of the edge a fix must cut.
# Only edges the manifests declare are recorded; the rest are leaves.
DEPENDS_ON = {
    "yamllint": ("pyyaml", "pathspec"),
    "miniaudio": ("dr_wav", "dr_flac", "dr_mp3", "c89atomic"),
}


# Third-party code nested in deps/miniaudio.h: dr_wav / dr_flac / dr_mp3 as
# renamed ma_dr_* sections, each stating its version triple in macros, and
# c89atomic as the ma_atomic_* section between its begin/end markers, which
# states no version macros at all; the
# sections carry no license banner, so their grant is the file-tail grant
# (Public Domain / MIT-0) nested_licenses() reads from the bytes, checked
# against GPL_COMPATIBLE like a top-level header's. The header digest in
# deps/SHA256SUMS pins their bytes. miniaudio's
# decoder backends reach them, so they are in the DLL. The stb_vorbis wrapper
# is compiled out (no STB_VORBIS_INCLUDE_STB_VORBIS_H in build.zig or
# c_impl.c), so no vorbis component. Versions come from the header's macros
# (fail if absent), so a header swap cannot leave a superseded release named.
# The parent digest carries integrity; there is no per-part digest.
# Nested components record that same parent digest: a scanner matching a
# dr_* CVE needs a hash to pin, and copying the parent SHA-256 (labeled
# via openmiles:hash-of) is honest where inventing a per-part digest is not.
#
# (name, version macro prefix, upstream url, purpose). The license is read
# from the header bytes (nested_licenses), not typed here: a tuple entry
# naming a grant the bytes no longer state would inventory a license the
# shipped code does not carry.
NESTED_IN_MINIAUDIO = (
    (
        "dr_wav",
        "MA_DR_WAV",
        "https://github.com/mackron/dr_libs",
        "Bundled WAV decoder inside miniaudio.h",
    ),
    (
        "dr_flac",
        "MA_DR_FLAC",
        "https://github.com/mackron/dr_libs",
        "Bundled FLAC decoder inside miniaudio.h",
    ),
    (
        "dr_mp3",
        "MA_DR_MP3",
        "https://github.com/mackron/dr_libs",
        "Bundled MP3 decoder inside miniaudio.h",
    ),
    (
        "c89atomic",
        "",
        "https://github.com/mackron/c89atomic",
        "Bundled atomics header inside miniaudio.h",
    ),
)


def nested_version(text: str, prefix: str, name: str) -> str | None:
    """Return the version triple `prefix`'s macros state, or None if unversioned."""
    if not prefix:
        # c89atomic states no version macros: its begin/end markers are the
        # sections's only stated extent, so inventory it unversioned under
        # the parent digest rather than fail on a triple it never carries.
        if "/* c89atomic.h begin */" not in text:
            sys.exit(
                "error: deps/miniaudio.h states no c89atomic begin marker; "
                "cannot inventory bundled c89atomic"
            )
        return None
    parts = []
    for suffix in ("MAJOR", "MINOR", "REVISION"):
        m = re.search(rf"^#define\s+{prefix}_VERSION_{suffix}\s+(\d+)\s*$", text, re.MULTILINE)
        if m is None:
            sys.exit(
                f"error: deps/miniaudio.h states no {prefix}_VERSION_{suffix}; "
                f"cannot inventory bundled {name}"
            )
        parts.append(m.group(1))
    return ".".join(parts)


def nested_component(
    text: str,
    entry: tuple[str, str, str, str],
    hashes: list[dict[str, str]],
    licenses: list[str],
) -> dict[str, object]:
    """Build the one component for a bundled section of miniaudio.h."""
    name, prefix, url, purpose = entry
    version = nested_version(text, prefix, name)
    # Same github keying as vendored_components: the nested url names
    # the upstream repository. c89atomic states no version, so it gets
    # a versionless purl and no version field instead of a fabricated
    # "@unknown" a scanner would read as a release.
    nested_match = re.fullmatch(r"https://github\.com/([^/]+)/([^/]+)/?", url)
    if nested_match is None:
        sys.exit(f"error: {name}: nested url {url!r} names no github.com owner/repo")
    purl = f"pkg:github/{nested_match.group(1)}/{nested_match.group(2)}"
    if version is not None:
        purl += f"@{version}"
    component: dict[str, object] = {
        "type": "library",
        "bom-ref": purl,
        "name": name,
        "scope": "required",
        "description": purpose,
        "purl": purl,
        "licenses": [{"license": {"id": i}} for i in licenses],
        "hashes": hashes,
        "externalReferences": [{"type": "website", "url": url}],
        "properties": [
            {"name": "openmiles:file", "value": f"{DEPS.name}/miniaudio.h"},
            {"name": "openmiles:hash-of", "value": f"{DEPS.name}/miniaudio.h"},
            {"name": "openmiles:shipped-in-release", "value": "true"},
        ],
    }
    if version is not None:
        # Rebuilt below the literal so the versioned components keep
        # the field order they shipped with (version after name).
        ordered: dict[str, object] = {}
        for key, value in component.items():
            ordered[key] = value
            if key == "name":
                ordered["version"] = version
        component = ordered
    return component


def nested_components() -> list[dict[str, object]]:
    """One component per bundled section inside deps/miniaudio.h."""
    text = (DEPS / "miniaudio.h").read_text(encoding="utf-8", errors="replace")
    recorded, _malformed = read_sums()
    parent_digest = recorded.get("miniaudio.h")
    if not parent_digest or not re.fullmatch(r"[0-9a-f]{64}", parent_digest):
        sys.exit(
            "error: deps/SHA256SUMS states no digest for miniaudio.h; "
            "cannot inventory bundled dr_* decoders"
        )
    hashes = [{"alg": "SHA-256", "content": parent_digest}]
    licenses = nested_licenses(DEPS / "miniaudio.h")
    if not licenses:
        sys.exit(
            "error: deps/miniaudio.h states no file-tail grant (Public Domain / MIT-0); "
            "cannot inventory bundled dr_* decoders"
        )
    check_redistributable(licenses, "deps/miniaudio.h bundled dr_*")
    return [nested_component(text, entry, hashes, licenses) for entry in NESTED_IN_MINIAUDIO]


def dependency_graph(root_ref: str, components: list[dict[str, object]]) -> list[dict[str, object]]:
    """Build the CycloneDX `dependencies` array: the root, then every component.

    Depth-first order is the fixed component registration order, so bytes are
    stable. An edge to a component not in the inventory fails here.
    """
    by_name = {}
    for component in components:
        by_name.setdefault(component["name"].casefold(), []).append(component["bom-ref"])
    shipped = [
        c["bom-ref"]
        for c in components
        if any(
            p["name"] == "openmiles:shipped-in-release" and p["value"] == "true"
            for p in c.get("properties", [])
        )
    ]
    graph = [{"ref": root_ref, "dependsOn": shipped}]
    for component in components:
        depends = []
        for target in DEPENDS_ON.get(component["name"].casefold(), ()):
            refs = by_name.get(target)
            if not refs:
                sys.exit(f"error: {component['name']} depends on {target}, which no manifest pins")
            depends.extend(refs)
        graph.append({"ref": component["bom-ref"], "dependsOn": depends})
    return graph


def document() -> dict[str, object]:
    """Build the CycloneDX document, in a fixed key order so bytes are stable."""
    version = project_version()
    if PROJECT_LICENSE_BANNER not in LICENSE.read_text(encoding="utf-8"):
        sys.exit(f"error: {rel_display(LICENSE)} is not the license {PROJECT_LICENSE} names")
    # read_sums returns (recorded, malformed); check_vendored.py reports the
    # malformed lines.
    recorded, _ = read_sums()
    components = (
        vendored_components(recorded)
        + nested_components()
        + pip_components()
        + tarball_components()
        + system_tool_components()
        + [zig_component()]
        + action_components()
    )
    root_ref = f"pkg:generic/openmiles@{version}"
    return {
        "bomFormat": "CycloneDX",
        "specVersion": SPEC_VERSION,
        "version": 1,
        "metadata": {
            "component": {
                "type": "library",
                "bom-ref": root_ref,
                "name": "openmiles",
                "version": version,
                "description": "OpenMiles: a reimplementation of the Miles Sound System audio API",
                "licenses": [{"license": {"id": PROJECT_LICENSE}}],
            }
        },
        "components": components,
        "dependencies": dependency_graph(root_ref, components),
    }


def main() -> int:
    """Write the SBOM, or with --check fail unless the committed copy matches."""
    parser = gate_parser(
        PROG,
        "Exit status: 0 SBOM written or current, 1 out of date, 2 bad invocation.",
        description=__doc__,
    )
    if isinstance(parser, int):
        return parser
    parser.add_argument(
        "--check",
        action="store_true",
        help="exit 1 unless the committed SBOM.cdx.json matches what this run would write",
    )
    args = parser.parse_args()

    doc = document()
    text = json.dumps(doc, indent=2, ensure_ascii=False) + "\n"
    if args.check:
        if not SBOM.exists():
            print(f"{rel_display(SBOM)} MISSING  run scripts/gen_sbom.py", file=sys.stderr)
            return 1
        if SBOM.read_bytes().decode("utf-8") != text:
            print(
                f"{rel_display(SBOM)} STALE  does not match the tree; run scripts/gen_sbom.py",
                file=sys.stderr,
            )
            return 1
        print(f"{rel_display(SBOM)} matches the tree")
        return 0

    # Bytes, not write_text: on Windows CRLF would read as a diff to the next
    # run's comparison and to git.
    SBOM.write_bytes(text.encode("utf-8"))
    print(f"wrote {rel_display(SBOM)} ({len(doc['components'])} components)")
    return 0


if __name__ == "__main__":
    main_guard(PROG, main)
