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

import argparse
import json
import re
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

from check_vendored import DEPS, read_sums, readme_entries
from gate_common import ROOT, main_guard, version_scan

PROG = "gen_sbom.py"
SBOM = ROOT / "SBOM.cdx.json"
ZON = ROOT / "build.zig.zon"
REQUIREMENTS = ROOT / "scripts" / "requirements.txt"
TOOLS_REQUIREMENTS = ROOT / "scripts" / "requirements-tools.txt"
LICENSE = ROOT / "LICENSE"
MAKEFILE = ROOT / "Makefile"
WORKFLOWS = ROOT / ".github" / "workflows"

# CycloneDX spec version and the project's own license id. The license is
# asserted against LICENSE below rather than trusted here, so a relicensing
# shows up as a failing gate instead of a stale id in the SBOM.
SPEC_VERSION = "1.6"
PROJECT_LICENSE = "GPL-2.0-or-later"
PROJECT_LICENSE_BANNER = "GNU GENERAL PUBLIC LICENSE"

# deps/README.md writes licenses the way the upstream projects do, which is not
# always an SPDX id: miniaudio is "MIT-0 / Public Domain (Dual-licensed)". The
# SPDX half carries the grant, so the alternative is dropped. A grant name
# outside KNOWN_NON_SPDX, or an id outside SPDX_IDS, stops the build rather than
# going into the inventory as something no scanner resolves.
#
# The ids a vendored header realistically arrives under, both the ones the
# project can redistribute and the ones it cannot. The incompatible ones are
# listed deliberately: they are real licenses that turn up in the wild, and
# naming them here is what lets GPL_COMPATIBLE below reject one with "not one
# GPL-2.0-or-later can redistribute" rather than the misleading "neither an SPDX id
# nor a known grant name", which sends a maintainer hunting a typo in a file
# that has none.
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

# The ids out of the ones above that GPL-2.0-or-later can carry, under both
# GPLv2 and GPLv3 (a recipient may pick either). The vendored
# headers are compiled into the shipped DLL and redistributed under the project
# license, so the grant has to be one the project can pass on: a non-commercial
# or source-available term is not redistributable at all, and a permissive id
# carrying a patent grant hands the recipient a license the project never chose
# to give.
#
# An id outside this set stops the build rather than reaching the inventory.
# Adding one is a deliberate act: check it against the project license first,
# the way PIP_LICENSES below is checked. The test is one-directional on purpose.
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

# The license of each package scripts/requirements.txt declares, from that
# release's own metadata. A new package has no entry here, and adding one
# without checking it defeats the purpose of the SBOM. These are not gated on
# GPL_COMPATIBLE: nothing in scripts/requirements.txt is compiled into the DLL,
# it is read by a developer-side parity gate, so its grant is not the one the
# project redistributes.
PIP_LICENSES = {"pefile": "MIT"}

# The same record for scripts/requirements-tools.txt: ruff and yamllint as
# installed tools, plus yamllint's transitives pyyaml and pathspec, each from
# that release's own metadata. None is compiled into the DLL, so none is gated
# on GPL_COMPATIBLE; the ids are recorded so a scanner matches the whole
# declared surface. yamllint is GPL-3.0-or-later as a tool the gate runs, not
# a grant the project redistributes, and recording the -or-later half keeps a
# scanner from reading it as GPL-3.0-only.
TOOL_LICENSES = {
    "ruff": "MIT",
    "yamllint": "GPL-3.0-or-later",
    "pyyaml": "MIT",
    "pathspec": "MPL-2.0",
}

# A requirements.txt record is a pin line plus any number of backslash-continued
# "--hash=sha256:<64 hex>" lines. The pin is the only line carrying a name; a
# continuation is joined onto it before either is matched, so the parse sees the
# one logical record the installer does.
PIP_PIN_RE = re.compile(r"^([A-Za-z0-9_.-]+)==(\S+)((?:\s*--hash=sha256:[0-9a-f]{64})+)$")
PIP_HASH_RE = re.compile(r"--hash=sha256:([0-9a-f]{64})")
ZON_VERSION_RE = re.compile(r'^\s*\.version\s*=\s*"([^"]*)"', re.MULTILINE)

# The license of each SHA-pinned GitHub Action, from its upstream repository.
# All five are MIT; recording it lets a license scanner match the actions the
# same way it matches the pip pins, instead of seeing five entries with no
# grant at all. A new action with no entry here fails the generator rather
# than entering the inventory unlicensed.
ACTION_LICENSES = {
    "actions/attest-build-provenance": "MIT",
    "actions/cache": "MIT",
    "actions/checkout": "MIT",
    "actions/upload-artifact": "MIT",
    "softprops/action-gh-release": "MIT",
}

# System tools the gates invoke by name and refuse at any other version
# (OBJDUMP_VERSION/ZIP_VERSION/PYTHON_VERSION/GIT_MIN_VERSION in the
# Makefile): unlike uv/shellcheck/zig they are not downloaded, so no digest
# can be verified, but the version pin is part of the verification surface
# -- objdump parses the shipped PE, zip writes the shipped archive, python
# runs every gate script, and git reads the history the release-version
# gate fails closed on -- so a scanner must be able to see which versions
# gated the release. Licenses are each tool's own: binutils is
# GPL-3.0-or-later, Info-ZIP carries its own BSD-style terms, Python is
# PSF-2.0, git is GPL-2.0-only.
#
# Two pins are not exact versions, and recording them as if they were would
# make a scanner match advisories for a release that never ran: git is a
# floor (GIT_MIN_VERSION, >=) and python is a minor (PYTHON_VERSION, any
# 3.12.x). Those two carry an openmiles:version-constraint property naming
# the actual constraint; objdump and zip are exact pins and need none.
SYSTEM_TOOLS = (
    # name, version var, license id or name, external reference, constraint
    (
        "objdump",
        "OBJDUMP_VERSION",
        "GPL-3.0-or-later",
        "https://www.gnu.org/software/binutils/",
        None,
    ),
    ("zip", "ZIP_VERSION", "Info-ZIP", "https://infozip.sourceforge.net/", None),
    ("python", "PYTHON_VERSION", "PSF-2.0", "https://www.python.org/", "3.12.x"),
    ("git", "GIT_MIN_VERSION", "GPL-2.0-only", "https://git-scm.com/", ">=2.43.0"),
)

# A `uses:` line naming owner/repo@<40-hex> with a trailing "# vX.Y.Z" tag
# comment. Anything else -- a floating tag, a branch, a missing comment -- is
# rejected rather than recorded, because a component pinned only by a mutable
# ref has no integrity to inventory.
ACTION_RE = re.compile(
    r"^\s*-?\s*uses:\s*(?P<path>[A-Za-z0-9_.-]+/[A-Za-z0-9_./-]+)@(?P<sha>[0-9a-f]{40})"
    r"\s+#\s*(?P<version>v\d+\.\d+\.\d+)\s*$",
    re.MULTILINE,
)
USES_RE = re.compile(r"^\s*-?\s*uses:\s*(\S+)", re.MULTILINE)


def pip_records(text):
    """Yield (lineno, logical record) for every non-comment line in the file.

    A trailing backslash continues a record onto the next line, which is how
    pip writes a hash list under one pin. An unterminated continuation at end of
    file is yielded as it stands, so the pin check below names the line rather
    than the file silently losing its last requirement.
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


def spdx_ids(declared, where):
    """Return the SPDX ids in a license field, or fail naming the field.

    A license written as a dual grant keeps every SPDX id it lists, so a
    consumer can pick the terms they need. A parenthetical after the grant
    ("(Dual-licensed)") describes the grant rather than adding one, so it is
    cut before the token is looked up.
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


def check_redistributable(ids, where):
    """Fail unless every grant is one the project can redistribute under PROJECT_LICENSE.

    The vocabulary check in spdx_ids only says the id resolves; this says the
    grant is passable on. A header vendored under a term the project license
    cannot carry compiles, hashes, and lands in the inventory, and the only
    record that it may not ship is this exit.
    """
    for token in ids:
        if token not in GPL_COMPATIBLE:
            sys.exit(
                f"error: {where}: license {token!r} is not one {PROJECT_LICENSE} can "
                f"redistribute; check it against the project license before adding it to "
                f"GPL_COMPATIBLE"
            )


def vendored_components(sums):
    """One CycloneDX component per third-party header in deps/, README order.

    The first-party files (tsf_tml.h, windows_stub.h) are not dependencies, so
    they are not components; their digests travel in deps/SHA256SUMS inside the
    release archive.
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
        components.append(
            {
                "type": "library",
                "bom-ref": f"pkg:generic/{entry.package}@{version}",
                # The upstream package name, not the header filename: a CVE
                # database knows "TinyMidiLoader", not "tml.h".
                "name": entry.package,
                "version": version,
                "scope": "required",
                "description": entry.purpose,
                "purl": f"pkg:generic/{entry.package}@{version}",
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


def pip_components_from(path, licenses, label):
    """One component per exactly pinned, hash-pinned package in one file."""
    components = []
    for lineno, line in pip_records(path.read_text(encoding="utf-8")):
        match = PIP_PIN_RE.match(line)
        if not match:
            sys.exit(
                f"{path.relative_to(ROOT)}:{lineno}: {line!r} is not an exact == pin "
                f"carrying at least one --hash=sha256"
            )
        name, version, hashes = match.groups()
        license_id = licenses.get(name)
        if license_id is None:
            sys.exit(f"error: {name} has no license for {label}; check it before recording it")
        digests = PIP_HASH_RE.findall(hashes)
        if len(set(digests)) != len(digests):
            sys.exit(f"{path.relative_to(ROOT)}:{lineno}: {name} repeats a digest")
        components.append(
            {
                "type": "library",
                "bom-ref": f"pkg:pypi/{name}@{version}",
                "name": name,
                "version": version,
                "scope": "excluded",
                "purl": f"pkg:pypi/{name}@{version}",
                "licenses": [{"license": {"id": license_id}}],
                # The digests the installer checks the downloaded artifacts
                # against, so the inventory carries the integrity of this package
                # and not only its version, the way a vendored header's does.
                "hashes": [{"alg": "SHA-256", "content": d} for d in dict.fromkeys(digests)],
                "externalReferences": [
                    {"type": "distribution", "url": f"https://pypi.org/project/{name}/"}
                ],
                # Not compiled into the DLL: recorded so a scanner sees the whole
                # declared surface, and flagged so nobody reads it as shipped.
                "properties": [{"name": "openmiles:shipped-in-release", "value": "false"}],
            }
        )
    if not components:
        sys.exit(f"error: {path.relative_to(ROOT)} declares no package")
    return components


def pip_components():
    """One component per exactly pinned, hash-pinned package in both files."""
    return pip_components_from(REQUIREMENTS, PIP_LICENSES, "PIP_LICENSES") + pip_components_from(
        TOOLS_REQUIREMENTS, TOOL_LICENSES, "TOOL_LICENSES"
    )


def action_components():
    """One component per distinct SHA-pinned GitHub Action in the workflows.

    The actions run at release time -- one of them publishes the release --
    so they are supply-chain surface even though none compiles into the DLL.
    A floating ref (``@v4``, ``@main``) fails here: the inventory would
    otherwise name bytes nobody pinned, and the drift this gate exists to
    catch would pass unchecked. The comment tag is the version a scanner
    matches advisories against; the SHA is the integrity record, carried as
    the component hash the way a vendored header's digest is.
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
                    f"error: {path.relative_to(ROOT)}: action {raw!r} is not pinned to a "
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
        sys.exit(f"error: no pinned GitHub Action in {WORKFLOWS.relative_to(ROOT)}")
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


# The bare-tarball tools: uv bootstraps the pip installs and shellcheck is
# a lint-gate analyzer, both fetched as a single release tarball and checked
# against a Makefile SHA-256 before extraction (check_toolchain_pins.py
# holds the order). They are dependencies like the pip pins -- not vendored,
# not compiled into the DLL -- so they belong in the inventory with the same
# digests the workflows verify, or a scanner sees every tool except the two
# that arrive outside a package manager. Licenses are each release's own:
# uv is MIT OR Apache-2.0 (its PyPI metadata license_expression), shellcheck
# is GPL-3.0-or-later. Neither is gated on GPL_COMPATIBLE: neither is
# redistributed in the DLL.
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
)


def makefile_pins():
    text = MAKEFILE.read_text(encoding="utf-8")
    pins = {}
    for name in (
        "UV_VERSION",
        "UV_SHA256",
        "SHELLCHECK_VERSION",
        "SHELLCHECK_SHA256",
        "ZIG_LINUX_SHA256",
        "ZIG_WINDOWS_SHA256",
        "OBJDUMP_VERSION",
        "ZIP_VERSION",
        "PYTHON_VERSION",
        "GIT_MIN_VERSION",
    ):
        m = re.search(rf"^{name} := (\S+)\s*$", text, re.MULTILINE)
        if not m:
            sys.exit(f"error: Makefile pins no {name}; cannot inventory the tarball tools")
        pins[name] = m.group(1)
    return pins


def tarball_components():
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


def system_tool_components():
    """One component per version-pinned system tool, with no digest.

    objdump and zip come from the host image, not a verified download, so
    there is no artifact hash to record; the Makefile version pin is the
    integrity gate (release.yml and package_release.sh refuse any other
    version). Recording the pin puts the gated versions in the inventory
    a scanner reads, flagged not shipped like the tarball tools. Python
    is the same shape: a host interpreter pinned to a minor, never a
    downloaded artifact, so it inventories with the system tools.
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


def project_version():
    match = ZON_VERSION_RE.search(ZON.read_text(encoding="utf-8"))
    if not match:
        sys.exit(f"error: no .version in {ZON.relative_to(ROOT)}")
    return match.group(1)


ZON_ZIG_VERSION_RE = re.compile(r'^\s*\.minimum_zig_version\s*=\s*"([^"]*)"', re.MULTILINE)


def zig_component():
    """One component for the pinned Zig toolchain, with the CI digests.

    The version is the build.zig.zon pin every workflow reads; the digests
    are the Makefile pins both workflows hash the download against before
    extraction (Linux tarball and Windows zip), recorded so a scanner sees
    the compiler surface and the bytes CI verified.
    """
    match = ZON_ZIG_VERSION_RE.search(ZON.read_text(encoding="utf-8"))
    if not match:
        sys.exit(f"error: no .minimum_zig_version in {ZON.relative_to(ROOT)}")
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


# The build-time graph CycloneDX consumers match advisories against.
# The shipped DLL carries only the vendored headers, so the root component
# depends on those alone; every other component is build/test surface
# (scope "excluded"), inventoried so a scanner sees the whole declared
# surface without reading a lint tool as a runtime dependency of the DLL.
# yamllint depends on its two pinned transitives. Without a `dependencies`
# array a scanner has a flat list and no edges, so a vulnerable transitive
# reads as a direct pin it can suggest bumping (which the requirements
# files forbid) instead of the edge a fix has to cut. Only edges the
# manifests actually declare are recorded: every other component is a
# leaf until a manifest names a parent for it.
DEPENDS_ON = {
    "yamllint": ("pyyaml", "pathspec"),
    "miniaudio": ("dr_wav", "dr_flac", "dr_mp3"),
}


# Nested third-party code inside the vendored miniaudio single header:
# dr_wav / dr_flac / dr_mp3 ship inside deps/miniaudio.h as renamed
# ma_dr_* sections, each stating its own version triple and MIT-0 grant
# in its banner, and the header digest in deps/SHA256SUMS already pins
# their bytes. The decoder backends miniaudio registers reach them, so
# the bytes in the DLL are theirs; the stb_vorbis wrapper is compiled
# out (no STB_VORBIS_INCLUDE_STB_VORBIS_H anywhere in build.zig or
# c_impl.c), so no vorbis component is recorded. Versions are read from
# the macros in the header itself (fail if absent) rather than typed
# here, so a header swap cannot leave the inventory naming the
# superseded release. The parent digest carries the integrity, there
# is no per-part digest to record.
#
# (name, version macro prefix, license, upstream url, purpose)
NESTED_IN_MINIAUDIO = (
    (
        "dr_wav",
        "MA_DR_WAV",
        "MIT-0",
        "https://github.com/mackron/dr_libs",
        "Bundled WAV decoder inside miniaudio.h",
    ),
    (
        "dr_flac",
        "MA_DR_FLAC",
        "MIT-0",
        "https://github.com/mackron/dr_libs",
        "Bundled FLAC decoder inside miniaudio.h",
    ),
    (
        "dr_mp3",
        "MA_DR_MP3",
        "MIT-0",
        "https://github.com/mackron/dr_libs",
        "Bundled MP3 decoder inside miniaudio.h",
    ),
)


def nested_components():
    """One component per dr_* decoder bundled inside deps/miniaudio.h."""
    text = (DEPS / "miniaudio.h").read_text(encoding="utf-8", errors="replace")
    components = []
    for name, prefix, license_id, url, purpose in NESTED_IN_MINIAUDIO:
        parts = []
        for suffix in ("MAJOR", "MINOR", "REVISION"):
            m = re.search(rf"^#define\s+{prefix}_VERSION_{suffix}\s+(\d+)\s*$", text, re.MULTILINE)
            if m is None:
                sys.exit(
                    f"error: deps/miniaudio.h states no {prefix}_VERSION_{suffix}; "
                    f"cannot inventory bundled {name}"
                )
            parts.append(m.group(1))
        version = ".".join(parts)
        components.append(
            {
                "type": "library",
                "bom-ref": f"pkg:generic/{name}@{version}",
                "name": name,
                "version": version,
                "scope": "required",
                "description": purpose,
                "purl": f"pkg:generic/{name}@{version}",
                "licenses": [{"license": {"id": license_id}}],
                "externalReferences": [{"type": "website", "url": url}],
                "properties": [
                    {"name": "openmiles:file", "value": f"{DEPS.name}/miniaudio.h"},
                    {"name": "openmiles:shipped-in-release", "value": "true"},
                ],
            }
        )
    return components


def dependency_graph(root_ref, components):
    """The CycloneDX `dependencies` array: the root, then every component.

    Depth-first order is registration order, which for this document is the
    fixed component order below, so the bytes stay stable. An edge naming a
    component the inventory does not carry fails here rather than shipping a
    graph that points nowhere.
    """
    by_name = {}
    for component in components:
        by_name.setdefault(component["name"].lower(), []).append(component["bom-ref"])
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
        for target in DEPENDS_ON.get(component["name"].lower(), ()):
            refs = by_name.get(target)
            if not refs:
                sys.exit(f"error: {component['name']} depends on {target}, which no manifest pins")
            depends.extend(refs)
        graph.append({"ref": component["bom-ref"], "dependsOn": depends})
    return graph


def document():
    """The CycloneDX document, in a fixed key order so the bytes are stable."""
    version = project_version()
    if PROJECT_LICENSE_BANNER not in LICENSE.read_text(encoding="utf-8"):
        sys.exit(f"error: {LICENSE.relative_to(ROOT)} is not the license {PROJECT_LICENSE} names")
    # read_sums returns (recorded, malformed); the malformed lines are
    # check_vendored.py's to report, so only the recorded digests are looked up
    # here.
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


def main():
    _rc = version_scan(PROG, ROOT, sys.argv[1:])
    if _rc is not None:
        return _rc
    parser = argparse.ArgumentParser(
        prog=PROG,
        allow_abbrev=False,
        # The docstring is laid out as prose and a list of the records the
        # inventory is derived from; the default formatter reflows both into
        # one paragraph.
        formatter_class=argparse.RawDescriptionHelpFormatter,
        description=__doc__,
        epilog="Exit status: 0 SBOM written or current, 1 out of date, 2 bad invocation.",
    )
    parser.add_argument(
        "--version",
        action="store_true",
        help="show this script's version",
    )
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
            print(f"{SBOM.relative_to(ROOT)} MISSING  run scripts/gen_sbom.py")
            return 1
        if SBOM.read_bytes().decode("utf-8") != text:
            print(
                f"{SBOM.relative_to(ROOT)} STALE  does not match the tree; run scripts/gen_sbom.py"
            )
            return 1
        print(f"{SBOM.relative_to(ROOT)} matches the tree")
        return 0

    # Bytes, not write_text: a Windows run would otherwise write CRLF and leave
    # a file the next run's comparison (and git) reads as a diff.
    SBOM.write_bytes(text.encode("utf-8"))
    print(f"wrote {SBOM.relative_to(ROOT)} ({len(doc['components'])} components)")
    return 0


if __name__ == "__main__":
    main_guard(PROG, main)
