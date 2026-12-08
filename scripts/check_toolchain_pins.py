#!/usr/bin/env python3
"""Check that every toolchain pin in the tree names the same version.

`make check-toolchain` and `make check-python` refuse to run against a Zig or
ruff or yamllint other than the one the tree declares, so a developer's green
run and CI's green run only mean the same thing if the pins agree.
build.zig.zon names the zig version once, and the Makefile and both workflows
read it from there; the uv, ruff, and yamllint versions are Makefile literals
that ci.yml and release.yml each read out of the Makefile rather than repeat.
Nothing otherwise keeps them in step, and a stale pin is invisible: CI installs
the old tool, the old tool is happy with the old tree, and the merge goes
green. A release cut from a tag with no merge gate in front of it is the case
that hides longest, which is why both workflows are held to reading the
Makefile rather than typing a version of their own.

The same drift applies to the C warning set, which build.zig declares once and
the two gates that compile C on their own repeat: check_header.py for mss.h,
check_examples.py for the snippets in the documentation.

The README names the Zig version in prose, and nothing else reads a version
out of prose. It is also the page that decides whether a contributor's first
command works, so a pin bump that stops there leaves the front page asking for
a compiler every gate in the tree refuses, and the drift is invisible to all
of them. The badge at the top of the README and the lint-tool versions in its
text restate pins the same way, and CONTRIBUTING.md's setup table restates
every pin in one place, so all three are read back and compared here too: a
bump that lands in build.zig.zon or the Makefile but not in the documents a
contributor installs from is exactly the drift this gate exists to catch.

The gates themselves run on whatever `python3` the host resolves, so the
interpreter is the fourth pin: ruff.toml names the floor the scripts need, and
this asserts the one running is at or above it. Below it, a gate dies halfway
through with a TypeError from its own annotations, and the other gates report
nothing at all.

So this reads the pins back out of each file and compares them, reporting:

  DRIFT     a file that must derive its pin, or names a different version
  UNPINNED  a file that must name a version does not
  TOO OLD   the interpreter is below the floor ruff.toml declares
  UNVERIFIED  a workflow installs a downloaded tarball without hashing it
              against the Makefile's SHELLCHECK_SHA256 first, or fetches
              Zig without hashing it against the Makefile's ZIG_*_SHA256
  UNPINNED  a workflow step references a GitHub Action at a mutable ref
              (@v4, @main) rather than a 40-hex commit SHA with its
              '# vX.Y.Z' tag comment, or pins one action inconsistently
              across the workflows
"""

import argparse
import hashlib
import re
import sys

from gate_common import ROOT, main_guard, version_scan

PROG = "check_toolchain_pins.py"


MAKEFILE = ROOT / "Makefile"
README = ROOT / "README.md"
CONTRIBUTING = ROOT / "CONTRIBUTING.md"
CI_YML = ROOT / ".github" / "workflows" / "ci.yml"
RELEASE_YML = ROOT / ".github" / "workflows" / "release.yml"
ZON = ROOT / "build.zig.zon"
BUILD_ZIG = ROOT / "build.zig"
CHECK_HEADER = ROOT / "scripts" / "check_header.py"
CHECK_EXAMPLES = ROOT / "scripts" / "check_examples.py"
RUFF_TOML = ROOT / "ruff.toml"
# .python-version is the machine-readable restatement of PYTHON_VERSION for
# pyenv/uv/mise: those tools read it before the Makefile exists to them, so a
# contributor on one of them gets the pinned minor without reading CONTRIBUTING.
PYTHON_VERSION_FILE = ROOT / ".python-version"

# Makefile variables that name a tool version. Each is a literal here and
# nowhere else: both workflows that install these tools read them out of the
# Makefile, and this script is what holds them to that.
PINS = (
    "UV_VERSION",
    "RUFF_VERSION",
    "YAMLLINT_VERSION",
    "SHELLCHECK_VERSION",
    "SHELLCHECK_SHA256",
    "UV_SHA256",
    "ZIG_LINUX_SHA256",
    "ZIG_WINDOWS_SHA256",
    "TOOLS_REQUIREMENTS_SHA256",
    "REQUIREMENTS_SHA256",
    "OBJDUMP_VERSION",
    "PYTHON_VERSION",
    "ZIP_VERSION",
    "GIT_MIN_VERSION",
)

# scripts/requirements-tools.txt pins ruff and yamllint (and yamllint's
# transitives) with every artifact hash; TOOLS_REQUIREMENTS_SHA256 above is
# the digest of that file, so a pin edited without its Makefile digest -- or
# the reverse -- is drift this gate names rather than an unverified install.
TOOLS_REQUIREMENTS = ROOT / "scripts" / "requirements-tools.txt"

# scripts/requirements.txt pins pefile the same way, and REQUIREMENTS_SHA256
# is its digest: the parity sweep installs pefile by hand (no workflow does),
# so no workflow reads this pin, but the pins gate holds the file to it and
# check-parity-tools hashes the file against it before importing pefile.
PEFILE_REQUIREMENTS = ROOT / "scripts" / "requirements.txt"

# shellcheck is the one analyzer installed from a bare tarball rather than
# through a package manager, so its version pin alone does not say which bytes
# ran: a substituted asset at the same version installs and gates as the real
# one. Each workflow that fetches it therefore has to read the digest out of
# the Makefile and check the download against it (sha256sum -c) before
# extraction, in that order -- hashing after unpack proves nothing.
# (The markers themselves are matched inline in shellcheck_verify_problems.)

# The workflows that install the pinned linters, each of which has to take every
# pin out of the Makefile rather than repeating it. A literal in either is a
# version nothing compares: the analyzer set that gates a merge, and the one
# that cuts a release from a tag with no merge gate in front of it, can then
# differ from the tree's, and the drift is invisible in the way that matters
# (CI installs the old tool, the old tool is happy with the old tree).
DERIVED_PINS = (
    (
        CI_YML,
        tuple(
            name
            for name in PINS
            if name
            not in (
                "OBJDUMP_VERSION",
                "ZIP_VERSION",
                "REQUIREMENTS_SHA256",
                "GIT_MIN_VERSION",
            )
        ),
    ),
    (
        RELEASE_YML,
        tuple(
            name
            for name in PINS
            if name not in ("REQUIREMENTS_SHA256", "ZIG_WINDOWS_SHA256", "GIT_MIN_VERSION")
        ),
    ),
)  # ci.yml reads neither OBJDUMP_VERSION nor ZIP_VERSION (it never packages
# or smoke-tests the shipped PE) nor REQUIREMENTS_SHA256 (no workflow installs
# pefile; the parity sweep does, by hand) nor GIT_MIN_VERSION (no workflow
# asserts a git floor; the runner git only has to read history, and the
# Makefile gate refuses below the floor locally); both read PYTHON_VERSION,
# and release.yml reads no ZIG_WINDOWS_SHA256 (it builds on Linux only).

# Workflows that build the tree, so each has to take its zig from build.zig.zon
# rather than repeating it.
ZIG_WORKFLOWS = (CI_YML, RELEASE_YML)

# The C warning sets are declared in build.zig and repeated by the two
# gates that compile C on their own: check_header.py for mss.h, and
# check_examples.py for the snippets in the documentation. Both gates
# compile mss.h alone — no vendored implementation header — so they carry
# c_flags_harness (c_flags plus the wider groups in build.zig), and all
# three copies are compared here: a warning added to one place and not
# the others compiles in one place and not the others, which is the
# drift this reports. Leaving the examples gate out of the comparison is
# the same defect one step further down: a documentation snippet would
# then pass under a laxer set than the build compiles the library with,
# and the copy a consumer starts from is the one least worth trusting.
# c_impl.c, which defines the vendored headers, stays on c_flags alone.
C_FLAGS_BUILD_ZIG_RE = re.compile(r"const c_flags = \[_\]\[\]const u8\{(?P<body>.*?)\};", re.DOTALL)
C_FLAGS_HARNESS_RE = re.compile(
    r"const c_flags_harness = c_flags \+\+ \[_\]\[\]const u8\{(?P<body>.*?)\};", re.DOTALL
)
C_FLAGS_HEADER_RE = re.compile(r'"cc",(?P<body>.*?)str\(tu\)', re.DOTALL)
C_FLAGS_EXAMPLES_RE = re.compile(r"^CFLAGS = \[(?P<body>.*?)^\]", re.DOTALL | re.MULTILINE)
QUOTED_RE = re.compile(r'"(-W[A-Za-z0-9=-]+|-std=[A-Za-z0-9]+|-D_FORTIFY_SOURCE=[0-9]+)"')


def read(path):
    if not path.is_file():
        print(f"{path.relative_to(ROOT)} MISSING   expected file is absent")
        return None
    return path.read_text(encoding="utf-8")


def makefile_var(text, name):
    m = re.search(rf"^{name}\s*:=\s*(\S+)\s*$", text, re.MULTILINE)
    if not m:
        print(f"Makefile UNPINNED  {name} is not defined")
        return None
    return m.group(1)


def first(text, pattern, label, path):
    m = re.search(pattern, text, re.MULTILINE)
    if not m:
        print(f"{path.relative_to(ROOT)} UNPINNED  no {label}")
        return None
    return m.group(1)


def makefile_zig(makefile, floor):
    """The zig version the Makefile gate runs, and True if it is derived.

    The Makefile reads the version out of build.zig.zon so it is declared
    once, so the assignment is a `$(shell sed ...)` reference, not a literal.
    A literal is the second declaration this script exists to prevent, so it
    reads as drift. The value itself is the zon floor the Makefile extracts.
    """
    m = re.search(r"^ZIG_VERSION\s*:=\s*(.+)$", makefile, re.MULTILINE)
    if not m:
        print("Makefile UNPINNED  ZIG_VERSION is not defined")
        return None, False
    if ".minimum_zig_version" not in m.group(1):
        print("Makefile DRIFT     ZIG_VERSION is a literal, not read from build.zig.zon")
        return None, False
    if not floor:
        return None, False
    return floor, True


def zig_archive_problems(label, text, bad):
    """Append a finding for each Zig digest not read or not verified in order."""
    for name in ("ZIG_LINUX_SHA256", "ZIG_WINDOWS_SHA256"):
        if name in text and f"s/^{name} := " not in text:
            print(f"{label} DRIFT     {name} is not read from the Makefile")
            bad.append(f"{name} source")
    streams = (
        ("ZIG_LINUX_SHA256", "zig.tar.xz", "tar -xJf"),
        ("ZIG_WINDOWS_SHA256", "zig.zip", "zipfile"),
    )
    for name, marker, unpack in streams:
        if name not in text:
            continue
        dl_at = text.find(marker)
        ex_at = text.find(unpack, dl_at) if dl_at >= 0 else -1
        vfy_at = text.find("sha256sum -c", dl_at) if dl_at >= 0 else -1
        if dl_at < 0 or ex_at < 0 or vfy_at < 0 or not (dl_at < vfy_at < ex_at):
            print(
                f"{label} UNVERIFIED  unpacks the Zig archive "
                "without a sha256sum -c check before it"
            )
            bad.append(f"{name} verify order")


def zig_workflow_problems(path, text):
    """Report every way a workflow that builds the tree drifts off build.zig.zon.

    A literal version builds with a compiler nobody audited, and it is
    invisible: that workflow is happy with the tree it built. A cache key not
    built from the same step output restores a cache produced by a different
    compiler. The compiler download itself is held to the same standard as
    uv's and shellcheck's: a sha256sum -c against the Makefile's ZIG_*_SHA256
    before extraction, with no setup-zig resolver in between (a resolver
    would download unverified bytes the pin never named).
    """
    label = path.relative_to(ROOT)
    bad = []
    if ".minimum_zig_version" not in text:
        print(f"{label} UNPINNED  never reads the zig version from build.zig.zon")
        bad.append("ZIG_VERSION source")
    for m in re.finditer(r"^\s*version:\s*(.+)$", text, re.MULTILINE):
        if "steps.zig.outputs.version" not in m.group(1):
            print(f"{label} DRIFT     a literal version is not the pinned one")
            bad.append("ZIG_VERSION setup step")
    if "setup-zig" in text:
        print(f"{label} UNVERIFIED  installs Zig through setup-zig without a hash check")
        bad.append("ZIG_VERSION setup-zig")
    bad.extend(zig_download_problems(path, text))
    zig_archive_problems(label, text, bad)
    # Only the Zig global-cache step's key is held to the pin: a second
    # cache (uv wheels, keyed on its requirements file) is a different
    # cache with a different key, and demanding the zig version in it
    # would force a spurious miss on every zig bump. Bound the key search
    # to the Zig cache step's block so the uv key is never judged here.
    keys = []
    for block in re.split(r"(?m)^      - name: ", text):
        if block.startswith("Cache Zig global cache"):
            keys = re.findall(r"^\s*key:.*$", block, re.MULTILINE)
            break
    if not keys:
        print(f"{label} UNPINNED  no Zig cache key")
        bad.append("ZIG_VERSION cache key")
    elif any("steps.zig.outputs.version" not in k for k in keys):
        print(f"{label} DRIFT     Zig cache key does not use the pinned version")
        bad.append("ZIG_VERSION cache key")
    elif re.search(r"zig-\d+\.\d+", text):
        print(f"{label} DRIFT     a literal zig version sits outside build.zig.zon")
        bad.append("ZIG_VERSION literal")
    return bad


def zig_download_problems(path, text):
    """Report a workflow that unpacks the Zig archive unverified.

    Both workflows download the release archive for the build.zig.zon
    version and hash it against the Makefile ZIG digests before
    extraction, the same way uv and shellcheck are checked. A
    setup-zig resolver in between would download unverified bytes the
    pin never named, so its presence is reported rather than the hash
    checks being judged around it.
    """
    label = path.relative_to(ROOT)
    bad = []
    if "goto-bus-stop/setup-zig" in text:
        print(
            f"{label} UNVERIFIED  installs Zig through setup-zig, which downloads "
            "the compiler without a sha256sum -c check against ZIG_*_SHA256"
        )
        return ["ZIG_SHA256 source"]
    for var, marker, extractor in (
        ("ZIG_LINUX_SHA256", "zig.tar.xz", "tar -xJf"),
        ("ZIG_WINDOWS_SHA256", "zig.zip", "zipfile"),
    ):
        if f"s/^{var} := " not in text:
            continue
        dl_at = text.find(marker)
        vfy_at = text.find("sha256sum -c", dl_at) if dl_at >= 0 else -1
        ex_at = text.find(extractor, dl_at) if dl_at >= 0 else -1
        if dl_at < 0 or ex_at < 0 or vfy_at < 0 or not (dl_at < vfy_at < ex_at):
            names = "windows" if var == "ZIG_WINDOWS_SHA256" else "linux"
            print(
                f"{label} UNVERIFIED  unpacks the Zig {names} archive "
                "without a sha256sum -c check before it"
            )
            bad.append(f"{var} verify order")
    return bad


def derived_pin_problems(path, text, names):
    """Report a workflow that repeats a pin the Makefile already owns.

    A literal in either workflow is invisible in the way that matters. On the
    merge gate CI installs whatever the literal says and the old tool is happy
    with the tree it gates; on a release the tag is cut with no merge gate in
    front of it, so the analyzer set that ships can be one no other run has
    ever used. Reading the Makefile leaves a single copy, and a pin the gate
    does not compare is a pin that drifts.
    """
    bad = []
    for name in names:
        if f"s/^{name} := " not in text:
            print(f"{path.relative_to(ROOT)} UNPINNED  does not read {name} from the Makefile")
            bad.append(name)
    if re.search(r"(?:uv tool install|pipx install) [\"']?[a-z-]+==\d", text):
        print(f"{path.relative_to(ROOT)} DRIFT     a tool version is a literal, not the pinned one")
        bad.append("tool literals")
    return bad


def shellcheck_verify_problems(path, text):
    """Report a workflow that unpacks the shellcheck tarball unverified.

    The digest is a Makefile pin like the versions, so a workflow repeating
    it as a literal drifts the same way; and a check that runs after tar has
    already executed whatever the download carried.
    """
    if "SHELLCHECK_VERSION" not in text:
        return []
    bad = []
    if "SHELLCHECK_SHA256" not in text:
        print(
            f"{path.relative_to(ROOT)} UNVERIFIED  installs shellcheck without reading "
            "SHELLCHECK_SHA256 from the Makefile"
        )
        bad.append("SHELLCHECK_SHA256 source")
    verify_at = text.find("sha256sum -c")
    extract_at = text.find("tar -xJ")
    # uv arrives the same way shellcheck does: a bare tarball whose bytes the
    # version pin alone does not name. Both workflows hash it against
    # UV_SHA256 before extracting, in that order.
    if "UV_VERSION" in text:
        if "UV_SHA256" not in text:
            print(
                f"{path.relative_to(ROOT)} UNVERIFIED  installs uv without reading "
                "UV_SHA256 from the Makefile"
            )
            bad.append("UV_SHA256 source")
        # Require a sha256sum -c between the uv download and its extraction:
        # the shellcheck verify earlier in the file does not cover uv.tar.gz.
        dl_at = text.find("uv.tar.gz")
        ex_at = text.find("tar -xzf")
        vfy_at = text.find("sha256sum -c", dl_at) if dl_at >= 0 else -1
        if dl_at < 0 or ex_at < 0 or vfy_at < 0 or not (dl_at < vfy_at < ex_at):
            print(
                f"{path.relative_to(ROOT)} UNVERIFIED  unpacks the uv tarball "
                "without a sha256sum -c check before it"
            )
            bad.append("UV_SHA256 verify order")
    if verify_at < 0 or extract_at < 0 or verify_at > extract_at:
        print(
            f"{path.relative_to(ROOT)} UNVERIFIED  unpacks the shellcheck tarball "
            "without a sha256sum -c check before it"
        )
        bad.append("SHELLCHECK_SHA256 verify order")
    return bad


def c_flag_problems():
    """Report any disagreement between the copies of the C warning set."""
    bad = []
    sources = (
        (CHECK_HEADER, C_FLAGS_HEADER_RE, "the zig cc argv list"),
        (CHECK_EXAMPLES, C_FLAGS_EXAMPLES_RE, "the zig cc CFLAGS list"),
    )
    build_text = read(BUILD_ZIG)
    if build_text is None:
        return ["build.zig missing"]
    base_m = C_FLAGS_BUILD_ZIG_RE.search(build_text)
    extra_m = C_FLAGS_HARNESS_RE.search(build_text)
    if base_m is None or extra_m is None:
        print(f"{BUILD_ZIG.relative_to(ROOT)} UNPINNED  no c_flags/c_flags_harness")
        return ["build.zig C flags"]
    build_flags = QUOTED_RE.findall(base_m.group("body")) + QUOTED_RE.findall(extra_m.group("body"))
    if "-Werror" not in QUOTED_RE.findall(base_m.group("body")):
        print("build.zig DRIFT     c_flags does not promote warnings to errors")
        bad.append("build.zig C flags")
    found = {}
    for path, pattern, label in sources:
        text = read(path)
        if text is None:
            bad.append(f"{path.name} missing")
            continue
        m = pattern.search(text)
        if not m:
            print(f"{path.relative_to(ROOT)} UNPINNED  no {label}")
            bad.append(f"{path.name} C flags")
            continue
        found[path] = QUOTED_RE.findall(m.group("body"))
    if len(found) != len(sources):
        return bad
    # -D_FORTIFY_SOURCE=2 is compile-mode dependent in build.zig: c_flags_for
    # adds it only outside Debug (see build.zig), while the standalone gates
    # compile at the default (optimized) mode and carry it so a snippet the
    # shipped build would reject fails here too. Strip it from both sides
    # before comparing: the warning set is what must agree, and fortify is
    # the one flag whose presence is a mode choice, not a warning choice.
    build_flags = [f for f in build_flags if not f.startswith("-D_FORTIFY_SOURCE=")]
    for path, raw_flags in found.items():
        flags = [f for f in raw_flags if not f.startswith("-D_FORTIFY_SOURCE=")]
        if flags == build_flags:
            continue
        only_build = sorted(set(build_flags) - set(flags))
        only_other = sorted(set(flags) - set(build_flags))
        print(
            f"{path.relative_to(ROOT)} DRIFT     the C warning set differs from "
            f"c_flags + c_flags_harness in build.zig "
            f"(build only: {', '.join(only_build) or 'none'}; "
            f"gate only: {', '.join(only_other) or 'none'})"
        )
        bad.append(f"{path.name} C flags")
    return bad


def readme_zig_problems(floor):
    """Report a README whose build requirements name another Zig.

    The README is the page a new contributor reads before anything else, and
    the version in it is the one instruction they act on. A pin bump that
    misses it is worse than a stale comment elsewhere: `make build` then
    refuses on the compiler the front page told them to install, and the only
    evidence is a version line three screens into a build failure.
    """
    if not floor:
        return ["ZIG_VERSION source"]
    text = read(README)
    if text is None:
        return ["README.md missing"]
    bad = []
    # One version is named, in the build requirements. Reading every `Zig x.y.z`
    # rather than that one line keeps a second mention (a flag example, a
    # changelog quote) from making the gate pass or fail on the wrong one.
    stated = re.search(r"^Requires \[Zig ([\d.]+)\]", text, re.MULTILINE)
    if not stated:
        print("README.md UNPINNED  the build requirements name no Zig version")
        bad.append("README ZIG_VERSION")
    elif stated.group(1) != floor:
        print(
            f"README.md DRIFT     build requirements name Zig {stated.group(1)}, "
            f"build.zig.zon pins {floor}"
        )
        bad.append("README ZIG_VERSION")
    # The badge restates the same version at the top of the page. It is
    # decoration a reader never acts on, which is exactly why nothing bumps
    # it: a Zig bump that updates the requirements line and misses the badge
    # leaves the front page claiming a compiler the gates refuse.
    badge = re.search(r"built%20with-Zig%20([\d.]+)-", text)
    if not badge:
        print("README.md UNPINNED  the Zig badge names no version")
        bad.append("README ZIG_VERSION badge")
    elif badge.group(1) != floor:
        print(f"README.md DRIFT     Zig badge names {badge.group(1)}, build.zig.zon pins {floor}")
        bad.append("README ZIG_VERSION badge")
    return bad


def readme_lint_problems(pins):
    """Report a README whose lint-tool versions disagree with the Makefile.

    `make lint` refuses any ruff, yamllint, or shellcheck other than the
    Makefile pins, and the README's lint paragraph is where a contributor
    learns to install them (line 84-86, beside the Zig requirement the gate
    already checks). A bump that stops at the Makefile leaves that paragraph
    asking for analyzers `make lint` then refuses, the same invisible drift
    as the Zig version one paragraph above it.
    """
    bad = []
    text = read(README)
    if text is None:
        return ["README.md missing"]
    for tool, var in (
        ("ruff", "RUFF_VERSION"),
        ("yamllint", "YAMLLINT_VERSION"),
        ("shellcheck", "SHELLCHECK_VERSION"),
    ):
        m = re.search(rf"\[{tool}\]\([^)]*\)\s*([\d.]+)\b", text)
        if not m:
            print(f"README.md UNPINNED  the lint paragraph names no {tool} version")
            bad.append(f"README {var}")
        elif pins.get(var) and m.group(1) != pins[var]:
            print(f"README.md DRIFT     {tool} is named {m.group(1)}, Makefile pins {pins[var]}")
            bad.append(f"README {var}")
    return bad


def contributing_problems(floor, pins):
    """Report a CONTRIBUTING.md setup table naming a different pin.

    The setup table restates every toolchain the tree gates on, in one place,
    with the file each version is declared in: it is the page a contributor
    installs from before their first `make`, so a stale row sends them to a
    version `make check-toolchain` or `check-host-tools` then refuses. No
    other gate reads the table, so a bump in build.zig.zon or the Makefile
    that misses it passes every check and misleads the next contributor.
    """
    bad = []
    text = read(CONTRIBUTING)
    if text is None:
        return ["CONTRIBUTING.md missing"]
    # The uv row must name the hash-verified tarball it prescribes, not
    # the docs install page: the Makefile pins UV_SHA256 for that
    # tarball and both workflows verify it, while the /install.sh that
    # page offers is an unverified fetch-and-execute. A row that stops
    # naming UV_SHA256 sends the contributor down the unverified path.
    uv_row = next((ln for ln in text.splitlines() if ln.startswith("| uv |")), "")
    if "UV_SHA256" not in uv_row:
        print(
            "CONTRIBUTING.md UNVERIFIED  the uv row does not name the UV_SHA256-verified "
            "tarball; the docs install script it offers is never itself verified"
        )
        bad.append("CONTRIBUTING uv install")
    expected = {
        "Zig": floor,
        "uv": pins.get("UV_VERSION"),
        "ruff": pins.get("RUFF_VERSION"),
        "yamllint": pins.get("YAMLLINT_VERSION"),
        "shellcheck": pins.get("SHELLCHECK_VERSION"),
        "Python": pins.get("PYTHON_VERSION"),
        "zip": pins.get("ZIP_VERSION"),
        "git": pins.get("GIT_MIN_VERSION"),
    }
    for tool, want in expected.items():
        m = re.search(rf"^\| {re.escape(tool)} \| ([\d.]+) \|", text, re.MULTILINE)
        if not m:
            print(f"CONTRIBUTING.md UNPINNED  the setup table names no {tool} version")
            bad.append(f"CONTRIBUTING {tool}")
        elif want and m.group(1) != want:
            print(f"CONTRIBUTING.md DRIFT     {tool} is named {m.group(1)}, declared {want}")
            bad.append(f"CONTRIBUTING {tool}")
    return bad


def python_version_file_problems(pins):
    """Report a .python-version that disagrees with PYTHON_VERSION.

    .python-version is read by pyenv, uv, and mise before any Makefile runs,
    so it is the pin a fresh clone's tooling actually resolves; the Makefile
    literal remains canonical (workflows and gates read it) and this file
    must name the same minor or the two entry points pin different pythons.
    """
    want = pins.get("PYTHON_VERSION")
    text = read(PYTHON_VERSION_FILE)
    if text is None:
        print(".python-version UNPINNED  no machine-readable Python pin for pyenv/uv/mise")
        return ["PYTHON_VERSION .python-version"]
    got = text.strip()
    if want and got != want:
        print(f".python-version DRIFT     names {got!r}, Makefile pins PYTHON_VERSION {want}")
        return ["PYTHON_VERSION .python-version"]
    return []


def interpreter_problems():
    """Report an interpreter below the floor ruff.toml declares.

    ruff.toml's target-version is what the scripts are written against; the
    gate runs on whatever python3 the host resolved. A host under that floor
    does not fail the way a version check fails: the module importing it dies
    on its own annotations, part-way through the sweep, having reported
    nothing, so the tree reads as half-checked rather than rejected.
    """
    text = read(RUFF_TOML)
    if text is None:
        return ["ruff.toml missing"]
    m = re.search(r'^target-version\s*=\s*"(?P<major>py)(?P<minor>\d)(\d+)"', text, re.MULTILINE)
    if not m:
        print("ruff.toml UNPINNED  no target-version for the scripts to be written against")
        return ["ruff.toml target-version"]
    floor = (int(m.group("minor")), int(m.group(3)))
    if sys.version_info[:2] < floor:
        running = ".".join(str(n) for n in sys.version_info[:2])
        print(
            f"TOO OLD            python {running} cannot import the gates; "
            f"ruff.toml declares py{floor[0]}{floor[1]}"
        )
        return ["interpreter floor"]
    return []


def tools_requirements_problems(pins):
    """Report a hash-pinned tools file that disagrees with the Makefile.

    TOOLS_REQUIREMENTS_SHA256 names the file's digest, so editing a pin or a
    hash without the digest (or the digest without the file) is invisible to
    every other gate and leaves CI verifying a file nobody recorded. The
    ruff and yamllint pins inside must also name the Makefile versions: the
    file, not the workflow, is now what the installer resolves.
    """
    bad = []
    text = read(TOOLS_REQUIREMENTS)
    if text is None:
        return ["TOOLS_REQUIREMENTS missing"]
    want = pins.get("TOOLS_REQUIREMENTS_SHA256")
    if want:
        got = hashlib.sha256(TOOLS_REQUIREMENTS.read_bytes()).hexdigest()
        if got != want:
            print(
                f"{TOOLS_REQUIREMENTS.relative_to(ROOT)} DRIFT     file digest {got} is not "
                f"TOOLS_REQUIREMENTS_SHA256 {want} in the Makefile"
            )
            bad.append("TOOLS_REQUIREMENTS_SHA256")
    for tool, var in (("ruff", "RUFF_VERSION"), ("yamllint", "YAMLLINT_VERSION")):
        m = re.search(rf"^{tool}==(\S+)", text, re.MULTILINE)
        if not m:
            print(f"{TOOLS_REQUIREMENTS.relative_to(ROOT)} UNPINNED  {tool} is not pinned there")
            bad.append(f"{var} tools file")
        elif pins.get(var) and m.group(1).rstrip("\\") != pins[var]:
            print(
                f"{TOOLS_REQUIREMENTS.relative_to(ROOT)} DRIFT     {tool} is {m.group(1)} "
                f"there, Makefile pins {pins[var]}"
            )
            bad.append(f"{var} tools file")
    return bad


def pefile_requirements_problems(pins):
    """Report a hash-pinned pefile file that disagrees with the Makefile.

    REQUIREMENTS_SHA256 names the file's digest, so editing a pin or a hash
    without the digest (or the digest without the file) is invisible to
    every other gate: the SBOM gate regenerates from the edited file, so the
    tampered inventory passes --check. The check-parity-tools hash check
    catches the drift too, but only when someone runs the parity sweep; this
    gate runs in `make lint`, so the drift fails where the tree is gated.
    """
    bad = []
    if read(PEFILE_REQUIREMENTS) is None:
        return ["PEFILE_REQUIREMENTS missing"]
    want = pins.get("REQUIREMENTS_SHA256")
    if want:
        got = hashlib.sha256(PEFILE_REQUIREMENTS.read_bytes()).hexdigest()
        if got != want:
            print(
                f"{PEFILE_REQUIREMENTS.relative_to(ROOT)} DRIFT     file digest {got} is not "
                f"REQUIREMENTS_SHA256 {want} in the Makefile"
            )
            bad.append("REQUIREMENTS_SHA256")
    return bad


def tool_install_problems(pins):
    """Report an install path that resolves a tool without its pinned file.

    `uv tool install ruff==<pin>` names one version and resolves yamllint's
    transitives (or ruff's future ones) afresh, and the tool command verifies
    none of the hashes in a --with-requirements file besides. The hash-checked
    path is a venv plus `uv pip install --require-hashes` against
    scripts/requirements-tools.txt. Any `uv tool install` command line in a
    workflow reopens the float this file exists to close, so it reads as
    drift here; a comment explaining why it is not used does not match.

    The venv those tools install into is created at a literal interpreter
    minor the same way: `uv venv --python 3.12` names a second copy of
    PYTHON_VERSION that no pin compares, so a minor bump in the Makefile
    leaves CI building its tools venv on the old interpreter while
    check-interpreter refuses it. The venv must take the Makefile pin.

    `--require-hashes` proves the bytes against the pinned file, but it does
    not prove which index served them: uv also reads UV_INDEX /
    UV_EXTRA_INDEX_URL / UV_FIND_LINKS from the environment and `uv.toml` /
    `pyproject.toml` from the working tree, and `--default-index` alone does
    not close those -- an extra index is consulted in addition to the
    default, so a poisoned environment or a stray config file widens the
    resolution surface past the one index this tree names. Every install
    the tree prescribes therefore carries `--no-config` (ignore discovered
    config files) and the environment variables are refused instead:
    UV_INDEX, UV_EXTRA_INDEX_URL, UV_FIND_LINKS, UV_INDEX_URL must be unset,
    so package resolution cannot silently fall through past PyPI.
    """
    bad = []
    for path in (CI_YML, RELEASE_YML):
        text = read(path)
        if text is None:
            bad.append(f"{path.name} missing")
            continue
        for m in re.finditer(r"^\s*uv tool install[^\n]*", text, re.MULTILINE):
            line = m.group(0)
            print(
                f"{path.relative_to(ROOT)} UNPINNED  {line.strip()!r} bypasses the "
                "hash-pinned scripts/requirements-tools.txt"
            )
            bad.append(f"{path.name} tool install")
        for m in re.finditer(r"uv venv[^\n]*--python\s+(\S+)", text):
            if not m.group(1).startswith('"$'):
                print(
                    f"{path.relative_to(ROOT)} DRIFT     uv venv --python {m.group(1)} is a "
                    "literal, not PYTHON_VERSION read from the Makefile"
                )
                bad.append(f"{path.name} venv python")
    bad.extend(uv_index_problems(pins))
    return bad


def uv_index_problems(pins):
    """Report prescribed uv installs that leave index resolution open.

    `--require-hashes` proves bytes against the pinned file, but uv also
    reads UV_INDEX / UV_EXTRA_INDEX_URL / UV_FIND_LINKS from the environment
    and uv.toml / pyproject.toml from the working tree, and a bare
    --default-index does not close any of them. Every install the tree
    prescribes therefore carries --no-config, and no file prescribes an
    index environment variable. A backticked mention in prose is not an
    invocation; a match terminated by a backtick is prose too.

    A prescribed `uv venv` also names its interpreter: bare `uv venv`
    resolves the host default (or downloads a managed CPython no pin
    names) rather than PYTHON_VERSION, so a parity or tools venv built
    from the docs can silently run a different minor than every gate
    that reads it. Each one therefore carries `--python` at the pinned
    minor (the Makefile variable in a recipe; a literal in docs is held
    to PYTHON_VERSION here, since no other gate reads it) and
    `--no-python-downloads`, so a host without the pinned interpreter
    fails here instead of downloading an unpinned one.
    """
    bad = []
    install_paths = [
        MAKEFILE,
        ROOT / "CONTRIBUTING.md",
        ROOT / "scripts" / "check_exports.py",
        ROOT / "scripts" / "requirements.txt",
        ROOT / "scripts" / "requirements-tools.txt",
        CI_YML,
        RELEASE_YML,
    ]
    cmd_re = re.compile(
        r"(?:^|[\s\"']|VIRTUAL_ENV=\S+[\s\"]+)"
        r"(uv (?:pip install|venv)[^\n`]*)",
        re.MULTILINE,
    )
    for path in install_paths:
        text = read(path)
        if text is None:
            bad.append(f"{path.name} missing")
            continue
        for needle in ("UV_INDEX", "UV_EXTRA_INDEX_URL", "UV_FIND_LINKS", "UV_INDEX_URL"):
            found = re.search(rf"(?m)^.*\b{needle}=.*$", text)
            if found:
                print(
                    f"{path.relative_to(ROOT)} UNPINNED  {found.group(0).strip()!r} widens "
                    "uv index resolution past the named --default-index"
                )
                bad.append(f"{path.name} index env")
        bad.extend(index_flag_problems(path, text))
        for m in cmd_re.finditer(text):
            cmd = m.group(1)
            window = " ".join(text[m.start(1) :].split("\n", 2)[:2])
            if "--no-config" not in window:
                print(
                    f"{path.relative_to(ROOT)} UNPINNED  {cmd.strip()!r} omits "
                    "--no-config, so a stray uv.toml/pyproject.toml widens resolution"
                )
                bad.append(f"{path.name} uv config")
            if cmd.startswith("uv pip install") and "--require-hashes" not in window:
                print(
                    f"{path.relative_to(ROOT)} UNVERIFIED  {cmd.strip()!r} omits --require-hashes"
                )
                bad.append(f"{path.name} uv hashes")
            if cmd.startswith("uv venv"):
                bad.extend(venv_pin_problems(path, cmd, window, pins.get("PYTHON_VERSION")))
    return bad


def index_flag_problems(path, text):
    """CLI spellings of index widening: --index-url, --extra-index-url, --find-links.

    Env-var check cannot see a flag. Comment lines are prose.
    """
    bad = []
    for lineno, line in enumerate(text.splitlines(), 1):
        if line.lstrip().startswith("#"):
            continue
        flag = re.search(r"--(?:index-url|extra-index-url|find-links)\b", line)
        if flag:
            print(
                f"{path.relative_to(ROOT)}:{lineno} UNPINNED  {line.strip()!r} names "
                f"{flag.group(0)}, widening resolution past the named --default-index"
            )
            bad.append(f"{path.name} index flag")
    return bad


def venv_pin_problems(path, cmd, window, python_version):
    """Report a prescribed `uv venv` that does not pin its interpreter.

    `--python` at the pinned minor plus `--no-python-downloads`: without
    the first the venv resolves the host default interpreter, without the
    second uv may download a managed CPython no pin names. A variable
    reference (`$(PYTHON_VERSION)`, `"$python_version"`) is the pin by
    construction; a literal must name PYTHON_VERSION, or a minor bump
    leaves the docs prescribing the old interpreter.
    """
    bad = []
    if "--python" not in window:
        print(
            f"{path.relative_to(ROOT)} UNPINNED  {cmd.strip()!r} omits "
            "--python, so the venv resolves the host default interpreter"
        )
        bad.append(f"{path.name} venv python pin")
    else:
        m = re.search(r"--python\s+(\S+)", window)
        if m and "$" not in m.group(1) and python_version and m.group(1) != python_version:
            print(
                f"{path.relative_to(ROOT)} DRIFT     {cmd.strip()!r} names "
                f"--python {m.group(1)}, Makefile pins PYTHON_VERSION {python_version}"
            )
            bad.append(f"{path.name} venv python drift")
    if "--no-python-downloads" not in window:
        print(
            f"{path.relative_to(ROOT)} UNPINNED  {cmd.strip()!r} omits "
            "--no-python-downloads, so uv may download an unpinned interpreter"
        )
        bad.append(f"{path.name} venv downloads")
    return bad


def download_transport_problems():
    """Report a workflow download that leaves transport verification open.

    Hash gates judge only order (download, verify, unpack). A curl retyped
    without --proto, or with -k/--insecure, or to an http:// URL passes
    them while a redirect or plaintext fetch serves different bytes.
    Hold every curl to https-only proto beside the order rule.
    """
    bad = []
    for path in (CI_YML, RELEASE_YML):
        text = read(path)
        if text is None:
            bad.append(f"{path.name} missing")
            continue
        joined = text.replace("\\\n", " ")
        for m in re.finditer(r"(?m)^.*\bcurl\b.*$", joined):
            line = m.group(0)
            if line.lstrip().startswith("#"):
                continue
            if re.search(r"(?:^|\s)(?:-k|--insecure)(?:\s|$)", line):
                print(
                    f"{path.relative_to(ROOT)} UNVERIFIED  {line.strip()!r} skips TLS "
                    "verification (-k/--insecure)"
                )
                bad.append(f"{path.name} insecure curl")
            if "http://" in line:
                print(
                    f"{path.relative_to(ROOT)} UNVERIFIED  {line.strip()!r} fetches "
                    "over plaintext http://"
                )
                bad.append(f"{path.name} http download")
            if "--proto" not in line:
                print(
                    f"{path.relative_to(ROOT)} UNVERIFIED  {line.strip()!r} omits "
                    "--proto '=https', so a redirect can downgrade the fetch"
                )
                bad.append(f"{path.name} curl proto")
    return bad


ACTION_REF_RE = re.compile(
    r"^\s*-?\s*uses:\s*(?P<path>[A-Za-z0-9_.-]+/[A-Za-z0-9_./-]+)@(?P<ref>\S+)"
    r"(?:\s+#\s*(?P<version>v\d+\.\d+\.\d+)\s*)?$",
    re.MULTILINE,
)


def action_pin_problems():
    """Report a workflow action referenced at a mutable ref.

    Every `uses:` in both workflows is currently a 40-hex SHA with a
    '# vX.Y.Z' tag comment -- the form Dependabot bumps and gen_sbom.py
    records -- but nothing in `make lint` held that form until now: the
    SBOM generator rejects a floating ref only when it regenerates, and
    `check-sbom` is not part of `make lint`, so a retyped `@v4` merged
    green and the first failure was a stale SBOM weeks later. Holding
    the form here, beside the download-transport rule, keeps the supply
    chain pin in the gate pair that runs on every merge and release.
    An action pinned differently in the two workflows is the same
    drift: one SHA is not the bytes the other ran.
    """
    bad = []
    seen = {}
    for path in (CI_YML, RELEASE_YML):
        text = read(path)
        if text is None:
            bad.append(f"{path.name} missing")
            continue
        for m in ACTION_REF_RE.finditer(text):
            name, ref, version = m.group("path"), m.group("ref"), m.group("version")
            if not re.fullmatch(r"[0-9a-f]{40}", ref) or version is None:
                print(
                    f"{path.relative_to(ROOT)} UNPINNED  action {name!r} is referenced "
                    f"at {ref!r}; pin it to a 40-hex commit SHA with a '# vX.Y.Z' "
                    "tag comment, the form Dependabot bumps and gen_sbom.py records"
                )
                bad.append(f"{path.name} action {name}")
                continue
            prior = seen.setdefault(name, (ref, version))
            if prior != (ref, version):
                print(
                    f"{path.relative_to(ROOT)} DRIFT     action {name!r} is pinned "
                    f"inconsistently: {prior[0]} ({prior[1]}) vs {ref} ({version})"
                )
                bad.append(f"action {name}")
    return bad


def zig_digest_shape_problems(pins):
    """Report a Zig digest pin that is not a SHA-256 hex digest."""
    bad = []
    for name in ("ZIG_LINUX_SHA256", "ZIG_WINDOWS_SHA256"):
        value = pins.get(name)
        if value and not re.fullmatch(r"[0-9a-f]{64}", value):
            print(f"Makefile DRIFT     {name} is not a SHA-256 digest")
            bad.append(name)
    return bad


def main():
    _rc = version_scan(PROG, ROOT, sys.argv[1:])
    if _rc is not None:
        return _rc
    parser = argparse.ArgumentParser(
        prog=PROG,
        allow_abbrev=False,
        # The docstring is laid out as prose and a finding list; the default
        # formatter reflows both into one paragraph.
        formatter_class=argparse.RawDescriptionHelpFormatter,
        description=__doc__,
        epilog="Exit status: 0 every pin agrees, 1 they disagree, 2 bad invocation.",
    )
    parser.add_argument(
        "--version",
        action="store_true",
        help="show this script's version",
    )
    parser.parse_args()

    makefile = read(MAKEFILE)
    if makefile is None:
        return 1
    problems = []

    zon = read(ZON)
    if zon is None:
        return 1

    floor = first(zon, r"\.minimum_zig_version\s*=\s*\"([^\"]+)\"", "minimum_zig_version", ZON)
    zig, zig_ok = makefile_zig(makefile, floor)
    if not zig_ok:
        problems.append("ZIG_VERSION")

    pins = {name: makefile_var(makefile, name) for name in PINS}
    problems.extend(name for name, value in pins.items() if value is None)

    for path in ZIG_WORKFLOWS:
        text = read(path)
        if text is None:
            problems.append(f"{path.name} missing")
            continue
        problems.extend(zig_workflow_problems(path, text))

    for path, names in DERIVED_PINS:
        text = read(path)
        if text is None:
            problems.append(f"{path.name} missing")
            continue
        problems.extend(derived_pin_problems(path, text, names))
        problems.extend(shellcheck_verify_problems(path, text))

    problems.extend(tools_requirements_problems(pins))
    problems.extend(pefile_requirements_problems(pins))
    problems.extend(tool_install_problems(pins))
    problems.extend(c_flag_problems())
    problems.extend(readme_zig_problems(floor))
    problems.extend(download_transport_problems())
    problems.extend(action_pin_problems())
    problems.extend(zig_digest_shape_problems(pins))
    problems.extend(readme_lint_problems(pins))
    problems.extend(contributing_problems(floor, pins))
    problems.extend(interpreter_problems())
    problems.extend(python_version_file_problems(pins))

    if problems:
        print(f"{len(problems)} toolchain pin(s) disagree: {', '.join(problems)}")
        print(
            "build.zig.zon pins zig; the Makefile literals pin uv, ruff, yamllint, "
            "shellcheck with its tarball digest, objdump, zip, and the git floor."
        )
        print(
            "ruff.toml pins the Python floor; the Makefile pins the exact minor the gates run on."
        )
        return 1

    print(
        f"toolchain pins agree: zig {zig}, uv {pins['UV_VERSION']}, "
        f"ruff {pins['RUFF_VERSION']}, yamllint {pins['YAMLLINT_VERSION']}, "
        f"shellcheck {pins['SHELLCHECK_VERSION']}, objdump {pins['OBJDUMP_VERSION']}, "
        f"python {pins['PYTHON_VERSION']}, zip {pins['ZIP_VERSION']}, "
        f"git >= {pins['GIT_MIN_VERSION']}"
    )
    return 0


if __name__ == "__main__":
    main_guard(PROG, main)
