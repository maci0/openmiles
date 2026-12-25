#!/usr/bin/env python3
"""Check that every toolchain pin in the tree names the same version.

`make check-toolchain` and `make check-python` refuse to run against a Zig or
ruff or yamllint other than the one the tree declares, so a developer's green
run and CI's green run only mean the same thing if the pins agree.
build.zig.zon names the zig version once, and the Makefile and both workflows
read it from there; the uv, ruff, and yamllint versions are Makefile literals
that ci.yml and release.yml each read out of the Makefile rather than repeat.
A stale pin is otherwise invisible: CI installs the old tool, which passes the
old tree. A release cut from a tag, with no merge gate in front, hides it
longest, so both workflows must read the Makefile rather than type a version.

The same drift applies to the C warning set, which build.zig declares once and
the two gates that compile C on their own repeat: check_header.py for mss.h,
check_examples.py for the snippets in the documentation.

The README names the Zig version in prose, in its badge, and the lint-tool
versions in its text; CONTRIBUTING.md's setup table restates every pin. No
other gate reads prose, so a bump missing there leaves contributors installing
a compiler every gate refuses. All three are compared here too.

The gates run on whatever `python3` the host resolves, so the interpreter is
the fourth pin: ruff.toml names the floor, and this asserts the running one
meets it. Below it, a gate dies with a TypeError from its own annotations.

This reads the pins back out of each file and compares them, reporting:

  DRIFT     a file that must derive its pin, or names a different version
  UNPINNED  a file that must name a version does not
  TOO OLD   the interpreter is below the floor ruff.toml declares
  UNVERIFIED  a workflow installs a downloaded tarball without hashing it
              against the Makefile's SHELLCHECK_SHA256 first, fetches
              Zig without hashing it against the Makefile's ZIG_*_SHA256,
              or a download (workflow or CONTRIBUTING.md setup block)
              leaves transport verification open
  UNPINNED  a workflow step references a GitHub Action at a mutable ref
              (@v4, @main) rather than a 40-hex commit SHA with its
              '# vX.Y.Z' tag comment, or pins one action inconsistently
              across the workflows
  UNPINNED  build.zig.zon declares a Zig package dependency: the build
              fetches nothing (vendored headers in deps/ are the shipped
              third-party code), so a non-empty .dependencies is a fetch
              no gate inventories
  UNPINNED  build.zig.zon's .paths carries scripts/ as a directory, or
              names a scripts/ file the tree does not have, or omits one
              it does: a directory entry sweeps scripts/__pycache__/*.pyc
              (written by direct gate runs) into a locally fetched
              package, changing its hash for identical sources
"""

import hashlib
import re
import sys

from gate_common import ROOT, gate_parser, main_guard, rel_display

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
# .python-version restates PYTHON_VERSION for pyenv/uv/mise, which read it
# before any Makefile, giving their users the pinned minor.
PYTHON_VERSION_FILE = ROOT / ".python-version"

# Makefile variables naming a tool version: literals only in the Makefile;
# this script holds both installing workflows to reading them from it.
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
    "GH_MIN_VERSION",
    "GH_VERSION",
    "GH_SHA256",
    "TAR_MIN_VERSION",
    "COREUTILS_MIN_VERSION",
)

# scripts/requirements-tools.txt pins ruff, yamllint and yamllint's
# transitives with every artifact hash; TOOLS_REQUIREMENTS_SHA256 is its
# digest, so editing one without the other is drift this gate names.
TOOLS_REQUIREMENTS = ROOT / "scripts" / "requirements-tools.txt"

# scripts/requirements.txt pins pefile the same way, digest REQUIREMENTS_SHA256.
# No workflow reads it (the parity sweep installs pefile by hand), but this
# gate holds the file to it and check-parity-tools hashes the file against it
# before importing pefile.
PEFILE_REQUIREMENTS = ROOT / "scripts" / "requirements.txt"

# shellcheck is the one analyzer from a bare tarball, not a package manager, so
# its version pin does not fix the bytes: a substituted asset at that version
# would gate as the real one. Each fetching workflow must read the Makefile
# digest and `sha256sum -c` the download before extraction; hashing after
# unpack proves nothing. (Markers are matched in shellcheck_verify_problems.)

# The workflows installing the pinned linters; each must read every pin from
# the Makefile. A literal is compared by nothing, so the merge gate's analyzers,
# or a tag release's (no merge gate in front), could silently differ from the
# tree's (CI installs the old tool, which passes the old tree).
DERIVED_PINS = (
    (
        CI_YML,
        tuple(
            name
            for name in PINS
            if name
            not in {
                "OBJDUMP_VERSION",
                "ZIP_VERSION",
                "REQUIREMENTS_SHA256",
                "GIT_MIN_VERSION",
                "GH_MIN_VERSION",
                "GH_VERSION",
                "GH_SHA256",
                "TAR_MIN_VERSION",
                "COREUTILS_MIN_VERSION",
            }
        ),
    ),
    (
        RELEASE_YML,
        tuple(
            name
            for name in PINS
            if name
            not in {
                "REQUIREMENTS_SHA256",
                "ZIG_WINDOWS_SHA256",
                "GIT_MIN_VERSION",
                "TAR_MIN_VERSION",
                "COREUTILS_MIN_VERSION",
            }
        ),
    ),
)  # ci.yml reads neither OBJDUMP_VERSION nor ZIP_VERSION (it never packages
# or smoke-tests the shipped PE); neither workflow reads REQUIREMENTS_SHA256
# (the parity sweep installs pefile by hand) nor GIT_MIN_VERSION (runner git
# only reads history; the Makefile gate enforces the floor locally) nor the
# TAR/COREUTILS floors (host userland the extraction steps inherit; the
# Makefile gate enforces locally); ci.yml
# reads no GH pin (it never calls gh); both read
# PYTHON_VERSION; release.yml reads no ZIG_WINDOWS_SHA256 (Linux-only build).

# Workflows that build the tree; each must take zig from build.zig.zon.
ZIG_WORKFLOWS = (CI_YML, RELEASE_YML)

# The C warning sets are declared in build.zig and repeated by the two gates
# that compile C themselves: check_header.py (mss.h) and check_examples.py
# (documentation snippets). Both compile mss.h without vendored implementation
# headers, so they carry c_flags_harness (c_flags plus build.zig's wider
# groups). All three copies are compared, so a warning added in one place
# only is reported; without the examples gate, a snippet consumers copy
# could pass under a laxer set than the library. c_impl.c, which defines the
# vendored headers, stays on c_flags alone.
C_FLAGS_BUILD_ZIG_RE = re.compile(r"const c_flags = \[_\]\[\]const u8\{(?P<body>.*?)\};", re.DOTALL)
C_FLAGS_HARNESS_RE = re.compile(
    r"const c_flags_harness = c_flags \+\+ \[_\]\[\]const u8\{(?P<body>.*?)\};", re.DOTALL
)
C_FLAGS_HEADER_RE = re.compile(r'"cc",(?P<body>.*?)str\(tu\)', re.DOTALL)
C_FLAGS_EXAMPLES_RE = re.compile(r"^CFLAGS = \[(?P<body>.*?)^\]", re.DOTALL | re.MULTILINE)
QUOTED_RE = re.compile(r'"(-W[A-Za-z0-9=-]+|-std=[A-Za-z0-9]+|-D_FORTIFY_SOURCE=[0-9]+)"')

# The ambient C-steering variables build.zig refuses outright, gate_common
# drops for gate subprocesses, the Makefile unexports, and both shell
# rebuild paths unset, plus the ambient tar-steering set (TAR_OPTIONS and
# the GZIP/XZ_DEFAULTS/XZ_OPT its gzip/xz children read; GNU tar parses
# TAR_OPTIONS before the command line) and the zip-steering set (ZIPOPT
# changes Info-ZIP's compression, ZIP its archive path). All named literals
# in five files; held to the same set here so an addition in one place
# cannot silently widen the others' surface (a make-driven, direct and
# gate build must compile and extract identically; the tar and zip names
# ride the same lists so one added to one copy only fails here too).
AMBIENT_STEERING = (
    "CFLAGS",
    "CPPFLAGS",
    "LDFLAGS",
    "CC",
    "CXX",
    "CPATH",
    "C_INCLUDE_PATH",
    "CPLUS_INCLUDE_PATH",
    "OBJC_INCLUDE_PATH",
    "LIBRARY_PATH",
    "NIX_CFLAGS_COMPILE",
    "NIX_CFLAGS_LINK",
    "NIX_LDFLAGS",
    "SOURCE_DATE_EPOCH_LOCAL",
    "PKG_CONFIG",
    "PKG_CONFIG_PATH",
    "PKG_CONFIG_LIBDIR",
    "PKG_CONFIG_SYSTEM_LIBRARY_PATH",
    "PKG_CONFIG_SYSTEM_INCLUDE_PATH",
    "PKG_CONFIG_ALLOW_SYSTEM_CFLAGS",
    "PKG_CONFIG_ALLOW_SYSTEM_LIBS",
    "PYTHONPATH",
    "PYTHONHOME",
    "PYTHONSTARTUP",
    "PYTHONEXECUTABLE",
    "BUILD_PATH_PREFIX_MAP",
    "ZERO_AR_DATE",
    "TAR_OPTIONS",
    "GZIP",
    "XZ_DEFAULTS",
    "XZ_OPT",
    "SHELLCHECK_OPTS",
    "ZIPOPT",
    "ZIP",
)
AMBIENT_BUILD_ZIG_RE = re.compile(
    r"Refusing names the variable instead of building(?P<body>.*?)\) \|name\| \{", re.DOTALL
)
AMBIENT_GATE_COMMON_RE = re.compile(r"for var in \((?P<body>.*?)\)\:\s+env\.pop", re.DOTALL)
AMBIENT_MAKEFILE_RE = re.compile(r"^unexport (?P<body>.*)$", re.MULTILINE)
AMBIENT_SHELL_RE = re.compile(r"^unset (?P<body>.*)$", re.MULTILINE)
DOUBLE_QUOTED_RE = re.compile(r'"([A-Z_]+)"')
UPPER_WORD_RE = re.compile(r"\b([A-Z][A-Z0-9_]{1,})\b")


def read(path):
    if not path.is_file():
        print(f"{rel_display(path)} MISSING   expected file is absent", file=sys.stderr)
        return None
    return path.read_text(encoding="utf-8")


def makefile_var(text, name):
    m = re.search(rf"^{name}\s*:=\s*(\S+)\s*$", text, re.MULTILINE)
    if not m:
        print(f"Makefile UNPINNED  {name} is not defined", file=sys.stderr)
        return None
    return m.group(1)


def first(text, pattern, label, path):
    m = re.search(pattern, text, re.MULTILINE)
    if not m:
        print(f"{rel_display(path)} UNPINNED  no {label}", file=sys.stderr)
        return None
    return m.group(1)


def makefile_zig(makefile, floor):
    """The zig version the Makefile gate runs, and True if it is derived.

    The Makefile reads the version from build.zig.zon via `$(shell sed
    ...)`; a literal is a second declaration and reads as drift. The value
    is the zon floor the Makefile extracts.
    """
    m = re.search(r"^ZIG_VERSION\s*:=\s*(.+)$", makefile, re.MULTILINE)
    if not m:
        print("Makefile UNPINNED  ZIG_VERSION is not defined", file=sys.stderr)
        return None, False
    if ".minimum_zig_version" not in m.group(1):
        print(
            "Makefile DRIFT     ZIG_VERSION is a literal, not read from build.zig.zon",
            file=sys.stderr,
        )
        return None, False
    if not floor:
        return None, False
    return floor, True


def zon_dependencies_problems(zon):
    """Report a non-empty .dependencies in build.zig.zon.

    The build fetches nothing: `.dependencies = .{}` is the declaration
    that vendored deps/ headers are the only third-party code shipped,
    and gen_sbom.py/check_vendored.py inventory exactly those. A package
    dependency added here would be fetched by `zig build`/`zig fetch`
    with no digest, commit, or SBOM entry naming it, and no gate reads
    the field. Adding one means inventorying it first (a deliberate
    header-swap-style act); until then emptiness is the pin.
    """
    bad = []
    m = re.search(r"\.dependencies\s*=\s*\.\{(.*?)\}", zon, re.DOTALL)
    if not m:
        print("build.zig.zon UNPINNED  no .dependencies field", file=sys.stderr)
        bad.append("zon dependencies")
    elif m.group(1).strip():
        print(
            "build.zig.zon UNPINNED  .dependencies is not empty; the build "
            "fetches nothing by design (vendored deps/ only)",
            file=sys.stderr,
        )
        bad.append("zon dependencies")
    return bad


def zon_paths_problems(zon):
    """Report build.zig.zon's .paths drifting from the scripts/ directory.

    `.paths` lists scripts/ file by file, never as the directory: `zig
    fetch` of a local tree copies the working tree (build.zig.zon says
    so), and a direct `python3 scripts/<gate>.py` run writes
    scripts/__pycache__/*.pyc (only make's runs pin
    PYTHONDONTWRITEBYTECODE; verified: a junk .pyc rides into the
    fetched tarball under a directory entry and changes the package
    hash). The list is therefore held to the directory both ways: every
    file in scripts/ (the __pycache__ directory itself excluded, its
    bytecode the reason for the list) named, and no named file absent.
    """
    bad = []
    m = re.search(r"\.paths\s*=\s*\.\{(.*?)\n    \}", zon, re.DOTALL)
    if not m:
        print("build.zig.zon UNPINNED  no .paths field", file=sys.stderr)
        return ["zon paths"]
    listed = re.findall(r'"([^"]+)"', m.group(1))
    scripts_dir = ROOT / "scripts"
    on_disk = {f"scripts/{entry.name}" for entry in scripts_dir.iterdir() if entry.is_file()}
    named = [entry for entry in listed if entry.startswith("scripts/")]
    for entry in [e for e in ("scripts", *named) if e in listed]:
        if entry == "scripts" or "__pycache__" in entry or entry.endswith(".pyc"):
            print(
                f"build.zig.zon UNPINNED  .paths carries {entry!r}; list "
                "scripts/ file by file so __pycache__ cannot ride into a "
                "fetched package",
                file=sys.stderr,
            )
            bad.append("zon paths")
    for entry in sorted(set(named) - on_disk):
        print(
            f"build.zig.zon DRIFT     .paths names {entry}, which is not in the tree",
            file=sys.stderr,
        )
        bad.append("zon paths")
    for entry in sorted(on_disk - set(named)):
        print(
            f"build.zig.zon DRIFT     .paths omits {entry}; a scripts/ file "
            "the fetched package lacks breaks the docs that reference it",
            file=sys.stderr,
        )
        bad.append("zon paths")
    return bad


def zig_archive_problems(label, text, bad):
    """Append a finding for each Zig digest not read or not verified in order."""
    for name in ("ZIG_LINUX_SHA256", "ZIG_WINDOWS_SHA256"):
        if name in text and f"s/^{name} := " not in text:
            print(f"{label} DRIFT     {name} is not read from the Makefile", file=sys.stderr)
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
                "without a sha256sum -c check before it",
                file=sys.stderr,
            )
            bad.append(f"{name} verify order")


def zig_workflow_problems(path, text):
    """Report every way a workflow that builds the tree drifts off build.zig.zon.

    A literal version silently builds with an unaudited compiler. A cache
    key not from the same step output restores another compiler's cache.
    The download is held to uv's and shellcheck's standard: sha256sum -c
    against the Makefile's ZIG_*_SHA256 before extraction, and no setup-zig
    resolver (it would download unverified bytes the pin never named).
    """
    label = rel_display(path)
    bad = []
    if ".minimum_zig_version" not in text:
        print(f"{label} UNPINNED  never reads the zig version from build.zig.zon", file=sys.stderr)
        bad.append("ZIG_VERSION source")
    for m in re.finditer(r"^\s*version:\s*(.+)$", text, re.MULTILINE):
        if "steps.zig.outputs.version" not in m.group(1):
            print(f"{label} DRIFT     a literal version is not the pinned one", file=sys.stderr)
            bad.append("ZIG_VERSION setup step")
    if "setup-zig" in text:
        print(
            f"{label} UNVERIFIED  installs Zig through setup-zig without a hash check",
            file=sys.stderr,
        )
        bad.append("ZIG_VERSION setup-zig")
    bad.extend(zig_download_problems(path, text))
    zig_archive_problems(label, text, bad)
    # Only the Zig global-cache step's key is held to the pin; the uv wheel
    # cache is keyed on its requirements file, and a zig version there would
    # force a miss on every zig bump. Search only the Zig cache step's block.
    keys = []
    for block in re.split(r"(?m)^      - name: ", text):
        if block.startswith("Cache Zig global cache"):
            keys = re.findall(r"^\s*key:.*$", block, re.MULTILINE)
            break
    if not keys:
        print(f"{label} UNPINNED  no Zig cache key", file=sys.stderr)
        bad.append("ZIG_VERSION cache key")
    elif any("steps.zig.outputs.version" not in k for k in keys):
        print(f"{label} DRIFT     Zig cache key does not use the pinned version", file=sys.stderr)
        bad.append("ZIG_VERSION cache key")
    elif re.search(r"zig-\d+\.\d+", text):
        print(
            f"{label} DRIFT     a literal zig version sits outside build.zig.zon", file=sys.stderr
        )
        bad.append("ZIG_VERSION literal")
    return bad


def zig_download_problems(path, text):
    """Report a workflow that unpacks the Zig archive unverified.

    Both workflows download the archive for the build.zig.zon version and
    hash it against the Makefile ZIG digests before extraction, like uv and
    shellcheck. A setup-zig resolver would download unverified bytes the pin
    never named, so its presence is itself reported.
    """
    label = rel_display(path)
    bad = []
    if "goto-bus-stop/setup-zig" in text:
        print(
            f"{label} UNVERIFIED  installs Zig through setup-zig, which downloads "
            "the compiler without a sha256sum -c check against ZIG_*_SHA256",
            file=sys.stderr,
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
                "without a sha256sum -c check before it",
                file=sys.stderr,
            )
            bad.append(f"{var} verify order")
    return bad


def derived_pin_problems(path, text, names):
    """Report a workflow that repeats a pin the Makefile already owns.

    A literal drifts silently: on the merge gate CI installs the old tool,
    which passes the tree; a release tag has no merge gate in front, so it
    can ship under an analyzer set no other run used. Reading the Makefile
    leaves a single copy.
    """
    bad = []
    for name in names:
        if f"s/^{name} := " not in text:
            print(
                f"{rel_display(path)} UNPINNED  does not read {name} from the Makefile",
                file=sys.stderr,
            )
            bad.append(name)
    if re.search(r"(?:uv tool install|pipx install) [\"']?[a-z-]+==\d", text):
        print(
            f"{rel_display(path)} DRIFT     a tool version is a literal, not the pinned one",
            file=sys.stderr,
        )
        bad.append("tool literals")
    return bad


def shellcheck_verify_problems(path, text):
    """Report a workflow that unpacks the shellcheck tarball unverified.

    The digest is a Makefile pin, so a literal copy drifts like a version;
    and a check after tar runs too late, the download is already unpacked.
    """
    if "SHELLCHECK_VERSION" not in text:
        return []
    bad = []
    if "SHELLCHECK_SHA256" not in text:
        print(
            f"{rel_display(path)} UNVERIFIED  installs shellcheck without reading "
            "SHELLCHECK_SHA256 from the Makefile",
            file=sys.stderr,
        )
        bad.append("SHELLCHECK_SHA256 source")
    # Scope the shellcheck check to its own tarball, like uv and gh below:
    # the first sha256sum/tar -xJ in the file is the Zig download, so an
    # unscoped pair passes even when shellcheck's own check is deleted.
    verify_at = text.find("sha256sum -c", text.find("shellcheck.tar.xz"))
    extract_at = text.find("tar -xJ", text.find("shellcheck.tar.xz"))
    # uv is also a bare tarball the version pin does not fix; both workflows
    # hash it against UV_SHA256 before extracting.
    if "UV_VERSION" in text:
        if "UV_SHA256" not in text:
            print(
                f"{rel_display(path)} UNVERIFIED  installs uv without reading "
                "UV_SHA256 from the Makefile",
                file=sys.stderr,
            )
            bad.append("UV_SHA256 source")
        # A sha256sum -c between uv download and extraction; the earlier
        # shellcheck verify does not cover uv.tar.gz.
        dl_at = text.find("uv.tar.gz")
        ex_at = text.find("tar -xzf", dl_at) if dl_at >= 0 else -1
        vfy_at = text.find("sha256sum -c", dl_at) if dl_at >= 0 else -1
        if dl_at < 0 or ex_at < 0 or vfy_at < 0 or not (dl_at < vfy_at < ex_at):
            print(
                f"{rel_display(path)} UNVERIFIED  unpacks the uv tarball "
                "without a sha256sum -c check before it",
                file=sys.stderr,
            )
            bad.append("UV_SHA256 verify order")
    # gh is also a bare tarball, in release.yml only (the publisher): the
    # image version drifts with the runner image, so the workflow must read
    # GH_SHA256 and hash between download and extraction, like uv. The
    # extraction search starts at the gh download, not the first tar.
    if "GH_VERSION" in text:
        if "GH_SHA256" not in text:
            print(
                f"{rel_display(path)} UNVERIFIED  installs gh without reading "
                "GH_SHA256 from the Makefile",
                file=sys.stderr,
            )
            bad.append("GH_SHA256 source")
        dl_at = text.find("gh.tar.gz")
        ex_at = text.find("tar -xzf", dl_at) if dl_at >= 0 else -1
        vfy_at = text.find("sha256sum -c", dl_at) if dl_at >= 0 else -1
        if dl_at < 0 or ex_at < 0 or vfy_at < 0 or not (dl_at < vfy_at < ex_at):
            print(
                f"{rel_display(path)} UNVERIFIED  unpacks the gh tarball "
                "without a sha256sum -c check before it",
                file=sys.stderr,
            )
            bad.append("GH_SHA256 verify order")
    if verify_at < 0 or extract_at < 0 or verify_at > extract_at:
        print(
            f"{rel_display(path)} UNVERIFIED  unpacks the shellcheck tarball "
            "without a sha256sum -c check before it",
            file=sys.stderr,
        )
        bad.append("SHELLCHECK_SHA256 verify order")
    return bad


def ambient_steering_problems(  # ruff: ignore[complex-structure, too-many-branches, too-many-statements]
):
    """Report any copy of the ambient C-steering set that has drifted.

    build.zig refuses the set on the raw path, gate_common drops it for
    gate subprocesses, the Makefile unexports it, and package_release.sh
    and check_all_versions.sh unset it before their rebuilds. Each copy is
    a literal list; a variable added to one and missed in another lets
    that path compile against a steered toolchain the others reject.
    """
    bad = []
    want = set(AMBIENT_STEERING)

    def report(rel: str, got: set[str]) -> None:
        only_here = ", ".join(sorted(got - want)) or "none"
        only_want = ", ".join(sorted(want - got)) or "none"
        print(
            f"{rel} DRIFT     the ambient set differs "
            f"(only here: {only_here}; only in the canonical set: {only_want})",
            file=sys.stderr,
        )

    build_text = read(BUILD_ZIG)
    if build_text is None:
        return ["build.zig missing"]
    m = AMBIENT_BUILD_ZIG_RE.search(build_text)
    if m is None:
        print(
            f"{rel_display(BUILD_ZIG)} UNPINNED  no ambient-steering refusal list",
            file=sys.stderr,
        )
        bad.append("build.zig ambient steering")
    else:
        quoted = DOUBLE_QUOTED_RE.findall(m.group("body"))
        got = {name for name in quoted if not name.startswith("ZIG_")}
        if got != want:
            report(rel_display(BUILD_ZIG), got)
            bad.append("build.zig ambient steering")
    gate_text = read(ROOT / "scripts" / "gate_common.py")
    if gate_text is not None:
        m = AMBIENT_GATE_COMMON_RE.search(gate_text)
        if m is None:
            print(
                "scripts/gate_common.py UNPINNED  no deterministic_env drop list", file=sys.stderr
            )
            bad.append("gate_common.py ambient steering")
        else:
            quoted = DOUBLE_QUOTED_RE.findall(m.group("body"))
            got = {
                name
                for name in quoted
                if not name.startswith("ZIG_") and not name.startswith("GIT_")
            }
            if got != want:
                report("scripts/gate_common.py", got)
                bad.append("gate_common.py ambient steering")
    make_text = read(MAKEFILE)
    if make_text is not None:
        steering = [g for g in AMBIENT_MAKEFILE_RE.findall(make_text) if "CFLAGS" in g]
        if len(steering) != 1:
            print(
                f"{rel_display(MAKEFILE)} UNPINNED  expected one C-steering unexport line",
                file=sys.stderr,
            )
            bad.append("Makefile ambient steering")
        else:
            got = set(UPPER_WORD_RE.findall(steering[0]))
            if got != want:
                report(rel_display(MAKEFILE), got)
                bad.append("Makefile ambient steering")
    for rel in ("scripts/package_release.sh", "scripts/check_all_versions.sh"):
        text = read(ROOT / rel)
        if text is None:
            continue
        groups = [g for g in AMBIENT_SHELL_RE.findall(text) if "CFLAGS" in g]
        if len(groups) != 1:
            print(f"{rel} UNPINNED  expected one C-steering unset line", file=sys.stderr)
            bad.append(f"{rel} ambient steering")
            continue
        got = set(UPPER_WORD_RE.findall(groups[0]))
        if got != want:
            report(rel, got)
            bad.append(f"{rel} ambient steering")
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
        print(f"{rel_display(BUILD_ZIG)} UNPINNED  no c_flags/c_flags_harness", file=sys.stderr)
        return ["build.zig C flags"]
    build_flags = QUOTED_RE.findall(base_m.group("body")) + QUOTED_RE.findall(extra_m.group("body"))
    if "-Werror" not in QUOTED_RE.findall(base_m.group("body")):
        print("build.zig DRIFT     c_flags does not promote warnings to errors", file=sys.stderr)
        bad.append("build.zig C flags")
    found = {}
    for path, pattern, label in sources:
        text = read(path)
        if text is None:
            bad.append(f"{path.name} missing")
            continue
        m = pattern.search(text)
        if not m:
            print(f"{rel_display(path)} UNPINNED  no {label}", file=sys.stderr)
            bad.append(f"{path.name} C flags")
            continue
        found[path] = QUOTED_RE.findall(m.group("body"))
    if len(found) != len(sources):
        return bad
    # build.zig's c_flags_for adds -D_FORTIFY_SOURCE=2 only outside Debug; the
    # standalone gates compile optimized and carry it so what the shipped build
    # rejects fails there too. Strip it from both sides: it is a mode choice,
    # not part of the warning set that must agree.
    build_flags = [f for f in build_flags if not f.startswith("-D_FORTIFY_SOURCE=")]
    for path, raw_flags in found.items():
        flags = [f for f in raw_flags if not f.startswith("-D_FORTIFY_SOURCE=")]
        if flags == build_flags:
            continue
        only_build = sorted(set(build_flags) - set(flags))
        only_other = sorted(set(flags) - set(build_flags))
        print(
            f"{rel_display(path)} DRIFT     the C warning set differs from "
            f"c_flags + c_flags_harness in build.zig "
            f"(build only: {', '.join(only_build) or 'none'}; "
            f"gate only: {', '.join(only_other) or 'none'})",
            file=sys.stderr,
        )
        bad.append(f"{path.name} C flags")
    return bad


def readme_zig_problems(floor):
    """Report a README whose build requirements name another Zig.

    New contributors install the README's version first; a pin bump that
    misses it makes `make build` refuse that compiler, with the only
    evidence a version line deep in the build failure.
    """
    if not floor:
        return ["ZIG_VERSION source"]
    text = read(README)
    if text is None:
        return ["README.md missing"]
    bad = []
    # Only the build-requirements line is read, so another `Zig x.y.z` mention
    # (a flag example, a changelog quote) cannot decide the result.
    stated = re.search(r"^Requires \[Zig ([\d.]+)\]", text, re.MULTILINE)
    if not stated:
        print("README.md UNPINNED  the build requirements name no Zig version", file=sys.stderr)
        bad.append("README ZIG_VERSION")
    elif stated.group(1) != floor:
        print(
            f"README.md DRIFT     build requirements name Zig {stated.group(1)}, "
            f"build.zig.zon pins {floor}",
            file=sys.stderr,
        )
        bad.append("README ZIG_VERSION")
    # The badge restates the version; being decoration, it is easy to miss on
    # a bump, leaving the front page claiming a compiler the gates refuse.
    badge = re.search(r"built%20with-Zig%20([\d.]+)-", text)
    if not badge:
        print("README.md UNPINNED  the Zig badge names no version", file=sys.stderr)
        bad.append("README ZIG_VERSION badge")
    elif badge.group(1) != floor:
        print(
            f"README.md DRIFT     Zig badge names {badge.group(1)}, build.zig.zon pins {floor}",
            file=sys.stderr,
        )
        bad.append("README ZIG_VERSION badge")
    return bad


def readme_lint_problems(pins):
    """Report a README whose lint-tool versions disagree with the Makefile.

    `make lint` refuses any ruff, yamllint or shellcheck but the Makefile
    pins, and the README lint paragraph (line 84-86, beside the checked Zig
    requirement) is where contributors learn to install them. A bump that
    stops at the Makefile leaves it asking for analyzers `make lint`
    refuses.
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
            print(
                f"README.md UNPINNED  the lint paragraph names no {tool} version", file=sys.stderr
            )
            bad.append(f"README {var}")
        elif pins.get(var) and m.group(1) != pins[var]:
            print(
                f"README.md DRIFT     {tool} is named {m.group(1)}, Makefile pins {pins[var]}",
                file=sys.stderr,
            )
            bad.append(f"README {var}")
    return bad


def contributing_problems(floor, pins):
    """Report a CONTRIBUTING.md setup table naming a different pin.

    The setup table lists every gated toolchain with the file declaring its
    version, and contributors install from it before their first `make`; a
    stale row names a version `make check-toolchain` or `check-host-tools`
    refuses. No other gate reads the table.
    """
    bad = []
    text = read(CONTRIBUTING)
    if text is None:
        return ["CONTRIBUTING.md missing"]
    # The uv row must name the UV_SHA256-pinned tarball both workflows
    # verify, not the docs install page, whose /install.sh is an
    # unverified fetch-and-execute.
    uv_row = next((ln for ln in text.splitlines() if ln.startswith("| uv |")), "")
    if "UV_SHA256" not in uv_row:
        print(
            "CONTRIBUTING.md UNVERIFIED  the uv row does not name the UV_SHA256-verified "
            "tarball; the docs install script it offers is never itself verified",
            file=sys.stderr,
        )
        bad.append("CONTRIBUTING uv install")
    zig_row = next((ln for ln in text.splitlines() if ln.startswith("| Zig |")), "")
    if "ZIG_LINUX_SHA256" not in zig_row or "ZIG_WINDOWS_SHA256" not in zig_row:
        print(
            "CONTRIBUTING.md UNVERIFIED  the Zig row does not name the "
            "ZIG_LINUX_SHA256/ZIG_WINDOWS_SHA256-verified tarballs both workflows "
            "check before extraction; a bare download-page link names an "
            "unverified fetch",
            file=sys.stderr,
        )
        bad.append("CONTRIBUTING Zig install")
    # The setup block runs verbatim, so its hash checks must sit between
    # each download and its tar, scoped per tarball like the workflows:
    # an unscoped pair would let the uv check cover shellcheck's tar.
    for marker, extractor, label in (
        ("uv.tar.gz", "tar -xzf", "UV_SHA256"),
        ("shellcheck.tar.xz", "tar -xJf", "SHELLCHECK_SHA256"),
    ):
        dl_at = text.find(marker)
        ex_at = text.find(extractor, dl_at) if dl_at >= 0 else -1
        vfy_at = text.find("sha256sum -c", dl_at) if dl_at >= 0 else -1
        if dl_at < 0 or ex_at < 0 or vfy_at < 0 or not (dl_at < vfy_at < ex_at):
            print(
                "CONTRIBUTING.md UNVERIFIED  unpacks a tarball "
                "without a sha256sum -c check before it",
                file=sys.stderr,
            )
            bad.append(f"CONTRIBUTING {label} verify order")
    expected = {
        "Zig": floor,
        "uv": pins.get("UV_VERSION"),
        "ruff": pins.get("RUFF_VERSION"),
        "yamllint": pins.get("YAMLLINT_VERSION"),
        "shellcheck": pins.get("SHELLCHECK_VERSION"),
        "readelf": pins.get("OBJDUMP_VERSION"),
        "Python": pins.get("PYTHON_VERSION"),
        "zip": pins.get("ZIP_VERSION"),
        "git": pins.get("GIT_MIN_VERSION"),
        "gh": pins.get("GH_MIN_VERSION"),
    }
    for tool, want in expected.items():
        m = re.search(rf"^\| {re.escape(tool)} \| ([\d.]+) \|", text, re.MULTILINE)
        if not m:
            print(
                f"CONTRIBUTING.md UNPINNED  the setup table names no {tool} version",
                file=sys.stderr,
            )
            bad.append(f"CONTRIBUTING {tool}")
        elif want and m.group(1) != want:
            print(
                f"CONTRIBUTING.md DRIFT     {tool} is named {m.group(1)}, declared {want}",
                file=sys.stderr,
            )
            bad.append(f"CONTRIBUTING {tool}")
    return bad


def python_version_file_problems(pins):
    """Report a .python-version that disagrees with PYTHON_VERSION.

    pyenv, uv and mise read .python-version before any Makefile runs, so a
    fresh clone's tooling resolves it. The Makefile literal stays canonical
    (workflows and gates read it); both must name the same minor.
    """
    want = pins.get("PYTHON_VERSION")
    text = read(PYTHON_VERSION_FILE)
    if text is None:
        print(
            ".python-version UNPINNED  no machine-readable Python pin for pyenv/uv/mise",
            file=sys.stderr,
        )
        return ["PYTHON_VERSION .python-version"]
    got = text.strip()
    if want and got != want:
        print(
            f".python-version DRIFT     names {got!r}, Makefile pins PYTHON_VERSION {want}",
            file=sys.stderr,
        )
        return ["PYTHON_VERSION .python-version"]
    return []


def interpreter_problems():
    """Report an interpreter below the floor ruff.toml declares.

    The scripts target ruff.toml's target-version, but the gate runs on the
    host's python3. Below that floor a module dies on its own annotations
    part-way through, reporting nothing, so the tree reads as half-checked
    rather than rejected.
    """
    text = read(RUFF_TOML)
    if text is None:
        return ["ruff.toml missing"]
    m = re.search(r'^target-version\s*=\s*"(?P<major>py)(?P<minor>\d)(\d+)"', text, re.MULTILINE)
    if not m:
        print(
            "ruff.toml UNPINNED  no target-version for the scripts to be written against",
            file=sys.stderr,
        )
        return ["ruff.toml target-version"]
    floor = (int(m.group("minor")), int(m.group(3)))
    if sys.version_info[:2] < floor:
        running = ".".join(str(n) for n in sys.version_info[:2])
        print(
            f"TOO OLD            python {running} cannot import the gates; "
            f"ruff.toml declares py{floor[0]}{floor[1]}",
            file=sys.stderr,
        )
        return ["interpreter floor"]
    return []


def tools_requirements_problems(pins):
    """Report a hash-pinned tools file that disagrees with the Makefile.

    TOOLS_REQUIREMENTS_SHA256 is the file's digest; editing a pin or hash
    without it (or the reverse) is invisible to every other gate and leaves
    CI verifying an unrecorded file. The ruff and yamllint pins inside must
    also match the Makefile: the installer resolves the file, not the
    workflow.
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
                f"{rel_display(TOOLS_REQUIREMENTS)} DRIFT     file digest {got} is not "
                f"TOOLS_REQUIREMENTS_SHA256 {want} in the Makefile",
                file=sys.stderr,
            )
            bad.append("TOOLS_REQUIREMENTS_SHA256")
    for tool, var in (("ruff", "RUFF_VERSION"), ("yamllint", "YAMLLINT_VERSION")):
        m = re.search(rf"^{tool}==(\S+)", text, re.MULTILINE)
        if not m:
            print(
                f"{rel_display(TOOLS_REQUIREMENTS)} UNPINNED  {tool} is not pinned there",
                file=sys.stderr,
            )
            bad.append(f"{var} tools file")
        elif pins.get(var) and m.group(1).rstrip("\\") != pins[var]:
            print(
                f"{rel_display(TOOLS_REQUIREMENTS)} DRIFT     {tool} is {m.group(1)} "
                f"there, Makefile pins {pins[var]}",
                file=sys.stderr,
            )
            bad.append(f"{var} tools file")
    return bad


def pefile_requirements_problems(pins):
    """Report a hash-pinned pefile file that disagrees with the Makefile.

    REQUIREMENTS_SHA256 is the file's digest; editing a pin or hash without
    it (or the reverse) passes every other gate (the SBOM regenerates from
    the edited file and passes --check). check-parity-tools catches it only
    when the parity sweep runs; this gate runs in `make lint`.
    """
    bad = []
    if read(PEFILE_REQUIREMENTS) is None:
        return ["PEFILE_REQUIREMENTS missing"]
    want = pins.get("REQUIREMENTS_SHA256")
    if want:
        got = hashlib.sha256(PEFILE_REQUIREMENTS.read_bytes()).hexdigest()
        if got != want:
            print(
                f"{rel_display(PEFILE_REQUIREMENTS)} DRIFT     file digest {got} is not "
                f"REQUIREMENTS_SHA256 {want} in the Makefile",
                file=sys.stderr,
            )
            bad.append("REQUIREMENTS_SHA256")
    return bad


def tool_install_problems(pins):
    """Report an install path that resolves a tool without its pinned file.

    `uv tool install ruff==<pin>` resolves yamllint's (or ruff's future)
    transitives afresh and verifies no --with-requirements hashes. The
    hash-checked path is a venv plus `uv pip install --require-hashes`
    against scripts/requirements-tools.txt, so any `uv tool install` command
    line in a workflow is drift; a comment explaining why it is not used
    does not match.

    The tools venv must take the Makefile pin: `uv venv --python 3.12` is an
    uncompared copy of PYTHON_VERSION, so a Makefile minor bump would leave
    CI on the old interpreter while check-interpreter refuses it.

    `--require-hashes` proves bytes, not which index served them: uv also
    reads UV_INDEX / UV_EXTRA_INDEX_URL / UV_FIND_LINKS / UV_DEFAULT_INDEX from
    the environment
    and `uv.toml` / `pyproject.toml` from the working tree, and
    `--default-index` alone does not close those (an extra index is
    consulted besides the default), so a poisoned environment or stray
    config widens resolution past the one index this tree names. Every
    prescribed install carries `--no-config` (ignore discovered config
    files), and UV_INDEX, UV_EXTRA_INDEX_URL, UV_FIND_LINKS, UV_INDEX_URL,
    UV_DEFAULT_INDEX must be unset, so resolution cannot fall through past PyPI. A recipe
    clears them with an empty `VAR=` prefix (or `env -u`): that closes
    the hole, so it is not the widening this gate reports.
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
                f"{rel_display(path)} UNPINNED  {line.strip()!r} bypasses the "
                "hash-pinned scripts/requirements-tools.txt",
                file=sys.stderr,
            )
            bad.append(f"{path.name} tool install")
        for m in re.finditer(r"uv venv[^\n]*--python\s+(\S+)", text):
            if not m.group(1).startswith('"$'):
                print(
                    f"{rel_display(path)} DRIFT     uv venv --python {m.group(1)} is a "
                    "literal, not PYTHON_VERSION read from the Makefile",
                    file=sys.stderr,
                )
                bad.append(f"{path.name} venv python")
    bad.extend(uv_index_problems(pins))
    return bad


def uv_env_problems(path, text):
    """Non-empty index env assignments in one prescribed file."""
    bad = []
    for needle in (
        "UV_INDEX",
        "UV_EXTRA_INDEX_URL",
        "UV_FIND_LINKS",
        "UV_INDEX_URL",
        "UV_DEFAULT_INDEX",
    ):
        # An empty assignment (`VAR=`) clears the ambient value; only a
        # non-empty value widens resolution.
        pat = r"(?m)^.*\b" + needle + r"=(?!\s|$).*$"
        found = re.search(pat, text)
        if found:
            print(
                f"{rel_display(path)} UNPINNED  {found.group(0).strip()!r} widens "
                "uv index resolution past the named --default-index",
                file=sys.stderr,
            )
            bad.append(f"{path.name} index env")
    return bad


def _logical_line_span(text, pos) -> tuple[int, int]:
    """Span of the backslash-joined logical line containing `pos`.

    `check_build_modes` joins trailing-backslash runs the same way: a
    command wrapped for the line-length limit is one logical line, so
    a clearing prefix on an earlier physical line still belongs to it.
    """
    start = text.rfind("\n", 0, pos) + 1
    while start > 0:
        prev_end = start - 1
        prev_start = text.rfind("\n", 0, prev_end) + 1
        if not text[prev_start:prev_end].endswith("\\"):
            break
        start = prev_start
    end = text.find("\n", pos)
    if end < 0:
        end = len(text)
    while end < len(text) and text[text.rfind("\n", 0, end) + 1 : end].endswith("\\"):
        nxt = text.find("\n", end + 1)
        end = len(text) if nxt < 0 else nxt
    return start, end


def uv_workflow_ambient_problems(path, text, cmd_re):
    """Workflow uv commands leaving an index env ambient."""
    bad = []
    for m in cmd_re.finditer(text):
        cmd = m.group(1)
        # A workflow command must clear the index environment itself
        # (`env -u VAR`, or an empty `VAR=` prefix as the Makefile
        # uses): forbidding a non-empty assignment in the file does
        # not stop a job-level env widening resolution past PyPI.
        span_start, span_end = _logical_line_span(text, m.start(1))
        line = text[span_start:span_end]
        for needle in (
            "UV_INDEX",
            "UV_INDEX_URL",
            "UV_EXTRA_INDEX_URL",
            "UV_FIND_LINKS",
            "UV_DEFAULT_INDEX",
        ):
            cleared = (
                f"-u {needle}" in line
                or re.search(rf"(?:^|\s){needle}=(?:\s|$)", line)
                or f"{needle}=''" in line
            )
            if not cleared:
                print(
                    f"{rel_display(path)} UNPINNED  {cmd.strip()!r} leaves "
                    f"{needle} ambient, so a job-level index env widens "
                    "resolution past the named --default-index",
                    file=sys.stderr,
                )
                bad.append(f"{path.name} index env ambient")
    return bad


def uv_index_problems(pins):
    """Report prescribed uv installs that leave index resolution open.

    `--require-hashes` proves bytes against the pinned file, but uv also
    reads UV_INDEX / UV_EXTRA_INDEX_URL / UV_FIND_LINKS / UV_DEFAULT_INDEX from
    the environment
    and uv.toml / pyproject.toml from the working tree, which a bare
    --default-index does not close. So every prescribed install carries
    --no-config, clears the ambient index environment (`UV_INDEX=` and
    friends as an empty assignment on the command's own logical line), and no file
    prescribes a non-empty index environment variable. Clearing only the
    workflows leaves a reader following `CONTRIBUTING.md` (or a Makefile
    or `check_exports.py` error string) resolving against whatever index
    their shell exports. A backticked mention in prose, or a match
    terminated by a backtick, is not an invocation. An empty `VAR=`
    assignment clears the ambient value and is the prescribed closing,
    not a widening.

    A prescribed `uv venv` must name its interpreter: bare, it resolves the
    host default (or downloads a managed CPython no pin names), so a venv
    built from the docs could run a different minor than every gate. Each
    carries `--python` at the pinned minor (the Makefile variable in a
    recipe; a docs literal is held to PYTHON_VERSION here, as no other gate
    reads it) and `--no-python-downloads`, so a host without the pinned
    interpreter fails instead of downloading an unpinned one.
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
        r"(?:^|[\s\"']|(?:UV_\w+=\s*|VIRTUAL_ENV=\S+[\s\"]+)+)"
        r"(uv (?:pip install|venv)[^\n`]*)",
        re.MULTILINE,
    )
    for path in install_paths:
        text = read(path)
        if text is None:
            bad.append(f"{path.name} missing")
            continue
        bad.extend(uv_env_problems(path, text))
        bad.extend(index_flag_problems(path, text))
        if path in {CI_YML, RELEASE_YML}:
            bad.extend(uv_workflow_ambient_problems(path, text, cmd_re))
        for m in cmd_re.finditer(text):
            cmd = m.group(1)
            # Every prescribed install must clear the ambient index env on
            # its own logical line (`env -u VAR`, or an empty `VAR=` prefix): a
            # workflow inherits a job-level env, a contributor shell theirs,
            # and forbidding a non-empty assignment does not stop either
            # widening resolution past PyPI. The one exemption is a hint
            # interpolated from check_exports.py's _UV_INSTALL constant,
            # checked once against that constant below; a workflow command
            # is never exempt.
            bad.extend(ambient_index_problems(path, text, m, cmd))
            window = " ".join(text[m.start(1) :].split("\n", 2)[:2])
            if "--no-config" not in window:
                print(
                    f"{rel_display(path)} UNPINNED  {cmd.strip()!r} omits "
                    "--no-config, so a stray uv.toml/pyproject.toml widens resolution",
                    file=sys.stderr,
                )
                bad.append(f"{path.name} uv config")
            if cmd.startswith("uv pip install") and "--require-hashes" not in window:
                print(
                    f"{rel_display(path)} UNVERIFIED  {cmd.strip()!r} omits --require-hashes",
                    file=sys.stderr,
                )
                bad.append(f"{path.name} uv hashes")
            if cmd.startswith("uv venv"):
                bad.extend(venv_pin_problems(path, cmd, window, pins.get("PYTHON_VERSION")))
    bad.extend(uv_constant_problems())
    return bad


def uv_constant_problems():
    """Report a _UV_INSTALL constant that leaves an index variable ambient.

    The constant in check_exports.py is the one spelling the error hints
    interpolate. Held to the same clearing once, here, so the per-match
    ambient check can exempt every interpolation site: each index
    variable must appear as an empty assignment in it.
    """
    bad = []
    exports_text = read(ROOT / "scripts" / "check_exports.py")
    if exports_text is None:
        return ["check_exports.py missing"]
    const = re.search(r"_UV_INSTALL\s*=\s*\((.*?)\)\n", exports_text, re.DOTALL)
    if const is None:
        print(
            "scripts/check_exports.py UNPINNED  no _UV_INSTALL constant spells "
            "the prescribed pefile install",
            file=sys.stderr,
        )
        return ["check_exports.py uv constant"]
    for needle in (
        "UV_INDEX",
        "UV_INDEX_URL",
        "UV_EXTRA_INDEX_URL",
        "UV_FIND_LINKS",
        "UV_DEFAULT_INDEX",
    ):
        if not re.search(rf"{needle}=(?:\s|$)", const.group(1)):
            print(
                f"scripts/check_exports.py UNPINNED  _UV_INSTALL leaves "
                f"{needle} ambient, so an ambient index env widens "
                "resolution past the named --default-index",
                file=sys.stderr,
            )
            bad.append("check_exports.py uv constant")
    return bad


def ambient_index_problems(path, text, match, cmd):
    """Report a prescribed install that leaves an index variable ambient.

    The command must clear each of UV_INDEX, UV_INDEX_URL,
    UV_EXTRA_INDEX_URL and UV_FIND_LINKS on its own logical line
    before it (`env -u VAR`, or an empty `VAR=` prefix). The one exemption is a
    hint interpolated from check_exports.py's _UV_INSTALL constant,
    which uv_index_problems checks once against the constant; a
    workflow command is never exempt. The command may be the second
    half of an `&&` chain on the line (the CONTRIBUTING ruff row): the
    clearing prefix sits before the first half, so the whole logical
    line up to the command is searched, not only the match's own prefix.
    """
    bad = []
    if path == ROOT / "scripts" / "check_exports.py" and "_UV_INSTALL" in text[: match.start(1)]:
        return bad
    line_start, _span_end = _logical_line_span(text, match.start(1))
    before = text[line_start : match.start(1)]
    for needle in (
        "UV_INDEX",
        "UV_INDEX_URL",
        "UV_EXTRA_INDEX_URL",
        "UV_FIND_LINKS",
        "UV_DEFAULT_INDEX",
    ):
        cleared = (
            f"-u {needle}" in before
            # Not `(?:^|\s)`: a clearing prefix at the start of the
            # searched span (after a quote, the regex match start) is
            # neither. A word boundary still refuses UV_INDEX_URL when
            # checking UV_INDEX (the char after UV_INDEX is `_`, a word
            # char, so no boundary).
            or re.search(rf"(?<![A-Za-z0-9_]){needle}=(?:\s|$)", before)
            or f"{needle}=''" in before
            or f'{needle}=""' in before
        )
        if not cleared:
            print(
                f"{rel_display(path)} UNPINNED  {cmd.strip()!r} leaves "
                f"{needle} ambient, so an ambient index env widens "
                "resolution past the named --default-index",
                file=sys.stderr,
            )
            bad.append(f"{path.name} index env ambient")
    return bad


def gate_index_env_problems():
    """Report a gate_common drop list missing an index-steering name.

    `uv_index_problems` holds every prescribed install to clearing the
    ambient index environment on its own logical line, but a gate run
    directly spawns its subprocesses through `deterministic_env`, which
    scrubs the C/tar/git steering sets and must scrub the index set too:
    a name cleared at every install but inherited by a gate subprocess
    (`UV_INDEX_URL=https://... python3 scripts/check_*.py`) still widens
    any uv/pip the gate spawns past the named index, so the direct and
    make paths diverge. The set is stated here once, beside the install
    clears it mirrors.
    """
    names = (
        "UV_INDEX",
        "UV_INDEX_URL",
        "UV_EXTRA_INDEX_URL",
        "UV_FIND_LINKS",
        "UV_DEFAULT_INDEX",
        "UV_NO_CONFIG",
        "UV_CACHE_DIR",
        "UV_TOOL_DIR",
        "PIP_CACHE_DIR",
        "PIP_TARGET",
        "PIP_USER",
        "PIP_INDEX_URL",
        "PIP_EXTRA_INDEX_URL",
        "PIP_FIND_LINKS",
        "PIP_NO_INDEX",
    )
    text = read(ROOT / "scripts" / "gate_common.py")
    if text is None:
        return ["gate_common.py missing"]
    # The index names ride their own loop after the five-copy steering
    # loop; search past the first `for var in (` (which is that list).
    start = text.find("for var in (", text.find("for var in (") + 1)
    m = AMBIENT_GATE_COMMON_RE.search(text, start) if start >= 0 else None
    if m is None:
        print(
            "scripts/gate_common.py UNPINNED  no deterministic_env drop list",
            file=sys.stderr,
        )
        return ["gate_common.py index env"]
    got = set(DOUBLE_QUOTED_RE.findall(m.group("body")))
    bad = []
    for needle in names:
        if needle not in got:
            print(
                f"scripts/gate_common.py UNPINNED  deterministic_env leaves "
                f"{needle} ambient, so a gate subprocess resolves past "
                "the named --default-index",
                file=sys.stderr,
            )
            bad.append("gate_common.py index env")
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
                f"{rel_display(path)}:{lineno} UNPINNED  {line.strip()!r} names "
                f"{flag.group(0)}, widening resolution past the named --default-index",
                file=sys.stderr,
            )
            bad.append(f"{path.name} index flag")
    return bad


def venv_pin_problems(path, cmd, window, python_version):
    """Report a prescribed `uv venv` that does not pin its interpreter.

    Requires `--python` at the pinned minor (else the host default) and
    `--no-python-downloads` (else uv may download an unpinned CPython). A
    variable reference (`$(PYTHON_VERSION)`, `"$python_version"`) is the pin
    by construction; a literal must equal PYTHON_VERSION, or a minor bump
    leaves the docs prescribing the old interpreter.
    """
    bad = []
    if "--python" not in window:
        print(
            f"{rel_display(path)} UNPINNED  {cmd.strip()!r} omits "
            "--python, so the venv resolves the host default interpreter",
            file=sys.stderr,
        )
        bad.append(f"{path.name} venv python pin")
    else:
        m = re.search(r"--python\s+(\S+)", window)
        if m and "$" not in m.group(1) and python_version and m.group(1) != python_version:
            print(
                f"{rel_display(path)} DRIFT     {cmd.strip()!r} names "
                f"--python {m.group(1)}, Makefile pins PYTHON_VERSION {python_version}",
                file=sys.stderr,
            )
            bad.append(f"{path.name} venv python drift")
    if "--no-python-downloads" not in window:
        print(
            f"{rel_display(path)} UNPINNED  {cmd.strip()!r} omits "
            "--no-python-downloads, so uv may download an unpinned interpreter",
            file=sys.stderr,
        )
        bad.append(f"{path.name} venv downloads")
    return bad


def _curl_transport_bad(path, joined) -> list[str]:
    """Report curl lines in one joined file text that leave transport open."""
    bad = []
    for m in re.finditer(r"(?m)^.*\bcurl\b.*$", joined):
        line = m.group(0)
        if line.lstrip().startswith("#"):
            continue
        if re.search(r"(?:^|\s)(?:-k|--insecure)(?:\s|$)", line):
            print(
                f"{rel_display(path)} UNVERIFIED  {line.strip()!r} skips TLS "
                "verification (-k/--insecure)",
                file=sys.stderr,
            )
            bad.append(f"{path.name} insecure curl")
        if "http://" in line:
            print(
                f"{rel_display(path)} UNVERIFIED  {line.strip()!r} fetches over plaintext http://",
                file=sys.stderr,
            )
            bad.append(f"{path.name} http download")
        if "--proto" not in line:
            print(
                f"{rel_display(path)} UNVERIFIED  {line.strip()!r} omits "
                "--proto '=https', so a redirect can downgrade the fetch",
                file=sys.stderr,
            )
            bad.append(f"{path.name} curl proto")
        if "--max-time" not in line:
            print(
                f"{rel_display(path)} UNVERIFIED  {line.strip()!r} omits "
                "--max-time, so a stall after connect holds the job to its timeout",
                file=sys.stderr,
            )
            bad.append(f"{path.name} curl max-time")
        if not re.search(r"(?:^|\s)-q(?:\s|$)", line):
            print(
                f"{rel_display(path)} UNVERIFIED  {line.strip()!r} omits "
                "-q, so ~/.curlrc can steer the download before the command line",
                file=sys.stderr,
            )
            bad.append(f"{path.name} curl rc")
    return bad


def download_transport_problems():
    """Report a download that leaves transport verification open.

    Hash gates judge only order (download, verify, unpack). A curl retyped
    without --proto, or with -k/--insecure, or to an http:// URL passes
    them while a redirect or plaintext fetch serves different bytes.
    Hold every curl to https-only proto beside the order rule, and to a
    total `--max-time` beside the connect timeout: `--connect-timeout`
    alone bounds only each TCP connect, so a peer that accepts and then
    trickles (or stalls) bytes holds the job until its 30-minute timeout
    with no failed step. CONTRIBUTING.md's setup block is held to the same
    bar: a reader runs it verbatim, so a bare `curl -fsSL` there is a
    prescribed fetch, not prose. Every curl also carries -q: without it
    curl reads `~/.curlrc` before the command line (verified: an `output =`
    line there redirects the download), so a developer-local rc file could
    steer a hash-verified fetch's destination or options; -q disables the
    rc file without unsetting HOME.
    """
    bad = []
    for path in (CI_YML, RELEASE_YML, CONTRIBUTING):
        text = read(path)
        if text is None:
            bad.append(f"{path.name} missing")
            continue
        joined = text.replace("\\\n", " ")
        bad += _curl_transport_bad(path, joined)
        # A resolver that fetches the newest release bypasses every pin
        # above: `uvx pkg@latest` / `pip install pkg` / `wget <tarball>`
        # names no version and no digest, so retyping one into a setup
        # block or workflow prescribes unreviewed bytes while the curl
        # and `uv pip` forms stay pinned. Reject the command forms
        # themselves in the files a contributor or CI copies verbatim;
        # prose naming a command is not a prescription.
        for pattern, label in (
            (r"(?m)^[ \t]*(?:uvx|pipx run|pip[23]? install|pip3 install)\b[^\n]*", "resolver"),
            (r"(?m)^[ \t]*wget\b[^\n]*", "wget"),
        ):
            for m in re.finditer(pattern, joined):
                line = m.group(0)
                if line.lstrip().startswith("#"):
                    continue
                print(
                    f"{rel_display(path)} UNPINNED  {line.strip()!r} resolves "
                    f"without a pinned version and digest; use the hash-checked "
                    f"tarball or `uv pip --require-hashes` form",
                    file=sys.stderr,
                )
                bad.append(f"{path.name} {label}")
    return bad


ACTION_REF_RE = re.compile(
    r"^\s*-?\s*uses:\s*(?P<path>[A-Za-z0-9_.-]+/[A-Za-z0-9_./-]+)@(?P<ref>\S+)"
    r"(?:\s+#\s*(?P<version>v\d+\.\d+\.\d+)\s*)?$",
    re.MULTILINE,
)


def action_pin_problems():
    """Report a workflow action referenced at a mutable ref.

    Every `uses:` must be a 40-hex SHA with a '# vX.Y.Z' tag comment, the
    form Dependabot bumps and gen_sbom.py records. The SBOM generator
    rejects floating refs only when it regenerates, and `check-sbom` is not
    in `make lint`, so this holds the form in the gate that runs on every
    merge and release. An action pinned differently in the two workflows is
    drift too: one SHA is not the bytes the other ran.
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
                    f"{rel_display(path)} UNPINNED  action {name!r} is referenced "
                    f"at {ref!r}; pin it to a 40-hex commit SHA with a '# vX.Y.Z' "
                    "tag comment, the form Dependabot bumps and gen_sbom.py records",
                    file=sys.stderr,
                )
                bad.append(f"{path.name} action {name}")
                continue
            prior = seen.setdefault(name, (ref, version))
            if prior != (ref, version):
                print(
                    f"{rel_display(path)} DRIFT     action {name!r} is pinned "
                    f"inconsistently: {prior[0]} ({prior[1]}) vs {ref} ({version})",
                    file=sys.stderr,
                )
                bad.append(f"action {name}")
    return bad


def _cache_key_bad(text, path, image) -> list[str]:
    """Report cache keys in one workflow text that do not name `image`."""
    bad = []
    for block in re.split(r"(?m)^      - name: ", text):
        if not block.startswith("Cache "):
            continue
        for key in re.findall(r"(?m)^[ \t]*key:[ \t]*(.*)$", block):
            if image not in key:
                print(
                    f"{rel_display(path)} DRIFT     cache key {key.strip()!r} "
                    f"does not name the runs-on image {image!r}; two images "
                    "under one key restore each other's objects unverified",
                    file=sys.stderr,
                )
                bad.append(f"{path.name} cache runner")
    return bad


def cache_runner_problems():
    """Report a cache key that does not name the runner image it restores on.

    release.yml runs on one literal image, so its `release-<image>-` cache
    prefixes repeat that literal by hand; bumping `runs-on:` alone leaves
    the old image in the key, and the next image restores the previous
    image's objects under a key that says otherwise (Zig trusts a cache
    object by its content-hash name without re-verifying). ci.yml keys on
    `${{ matrix.os }}` instead, derived from the matrix it runs on, so
    only the derived form is held there. A comment naming an image is not
    a key: only `key:` lines under a cache step count.
    """
    bad = []
    release = read(RELEASE_YML)
    if release is None:
        return [f"{RELEASE_YML.name} missing"]
    runs_on = re.search(r"(?m)^[ \t]*runs-on:[ \t]*(\S.*?)[ \t]*$", release)
    image = runs_on.group(1).strip().strip("\"'") if runs_on else ""
    if not image or "${{" in image:
        print(
            f"{rel_display(RELEASE_YML)} DRIFT     no literal runs-on image to "
            "hold the cache keys to; the release cache prefixes repeat the "
            "image by hand, so keep runs-on a literal",
            file=sys.stderr,
        )
        return [f"{RELEASE_YML.name} cache runner"]
    bad += _cache_key_bad(release, RELEASE_YML, image)
    ci = read(CI_YML)
    if ci is None:
        return [*bad, f"{CI_YML.name} missing"]
    for block in re.split(r"(?m)^      - name: ", ci):
        if not block.startswith("Cache "):
            continue
        for key in re.findall(r"(?m)^[ \t]*key:[ \t]*(.*)$", block):
            if "${{ matrix.os }}" not in key:
                print(
                    f"{rel_display(CI_YML)} DRIFT     cache key {key.strip()!r} "
                    "does not key on ${{ matrix.os }}; a literal image in the "
                    "key restores across images once the matrix moves",
                    file=sys.stderr,
                )
                bad.append(f"{CI_YML.name} cache runner")
    return bad


def zig_digest_shape_problems(pins):
    """Report a Zig digest pin that is not a SHA-256 hex digest."""
    bad = []
    for name in ("ZIG_LINUX_SHA256", "ZIG_WINDOWS_SHA256"):
        value = pins.get(name)
        if value and not re.fullmatch(r"[0-9a-f]{64}", value):
            print(f"Makefile DRIFT     {name} is not a SHA-256 digest", file=sys.stderr)
            bad.append(name)
    return bad


def main():
    parser = gate_parser(
        PROG,
        "Exit status: 0 every pin agrees, 1 they disagree, 2 bad invocation.",
        description=__doc__,
    )
    if isinstance(parser, int):
        return parser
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
    problems.extend(zon_dependencies_problems(zon))
    problems.extend(zon_paths_problems(zon))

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
    problems.extend(ambient_steering_problems())
    problems.extend(gate_index_env_problems())
    problems.extend(readme_zig_problems(floor))
    problems.extend(download_transport_problems())
    problems.extend(action_pin_problems())
    problems.extend(cache_runner_problems())
    problems.extend(zig_digest_shape_problems(pins))
    problems.extend(readme_lint_problems(pins))
    problems.extend(contributing_problems(floor, pins))
    problems.extend(interpreter_problems())
    problems.extend(python_version_file_problems(pins))

    if problems:
        print(f"{len(problems)} toolchain pin(s) disagree: {', '.join(problems)}", file=sys.stderr)
        print(
            "build.zig.zon pins zig; the Makefile literals pin uv, ruff, yamllint, "
            "shellcheck with its tarball digest, objdump, zip, the git and gh floors, "
            "and the GNU tar and coreutils floors.",
            file=sys.stderr,
        )
        print(
            "ruff.toml pins the Python floor; the Makefile pins the exact minor the gates run on.",
            file=sys.stderr,
        )
        return 1

    print(
        f"toolchain pins agree: zig {zig}, uv {pins['UV_VERSION']}, "
        f"ruff {pins['RUFF_VERSION']}, yamllint {pins['YAMLLINT_VERSION']}, "
        f"shellcheck {pins['SHELLCHECK_VERSION']}, objdump {pins['OBJDUMP_VERSION']}, "
        f"python {pins['PYTHON_VERSION']}, zip {pins['ZIP_VERSION']}, "
        f"tar >= {pins['TAR_MIN_VERSION']} (GNU; BSD accepted), "
        f"coreutils >= {pins['COREUTILS_MIN_VERSION']} (GNU; BSD accepted), "
        f"git >= {pins['GIT_MIN_VERSION']}, gh >= {pins['GH_MIN_VERSION']} "
        f"(release installs gh {pins['GH_VERSION']})"
    )
    return 0


if __name__ == "__main__":
    main_guard(PROG, main)
