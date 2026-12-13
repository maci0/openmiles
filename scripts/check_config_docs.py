#!/usr/bin/env python3
"""Check that the documented runtime configuration is the configuration read.

The library reads its runtime configuration from the environment and its build
configuration from build.zig. The README states every value in prose; the code
reads constants in the sources. A limit widened in a Zig source while the
README quotes the old number misleads an operator, and no other gate notices,
because the drifted number is a sentence nothing computes.

This reads the constants out of the sources and asserts the documents name
them. It is the only place in the tree where the two are compared.

  src/utils/logger.zig   max_log_bytes, max_log_path_bytes, default_log_name,
                         the OPENMILES_DEBUG spellings, build_default_debug
  src/api/rib.zig        max_temp_path_units, and the TMPDIR cap derived from it

  README.md              the Configuration table, and the default log name the
                         build instructions above it name
  docs/THREAT_MODEL.md   the log cap and the default log name, which it cites
                         as mitigations

Reported per value:

  STALE     a document quotes a value the source no longer has
  MISSING   a documented value the source stopped naming, or the reverse
"""

import re
import sys
from pathlib import Path

from gate_common import ROOT, gate_parser, main_guard, rel_display

PROG = "check_config_docs.py"


LOGGER = ROOT / "src" / "utils" / "logger.zig"
RIB = ROOT / "src" / "api" / "rib.zig"
README = ROOT / "README.md"
THREAT_MODEL = ROOT / "docs" / "THREAT_MODEL.md"

# Bytes per MiB, the unit the documents spell the log cap in.
MIB = 1024 * 1024

# Room a configured TMPDIR needs: rib.zig's buffer is max_temp_path_units
# UTF-16 units, at most three bytes each, and configuredTempDir reserves two
# bytes for the separator and terminator. The README quotes the resulting
# byte count, not the units.
TMPDIR_PATH_SLACK = 2

# A Zig const's initializer: a literal or product of literals
# (`64 * 1024 * 1024`) only. A name, call, or computed expression would need
# reimplementing here to compare against the documents.
SIZE_RE = re.compile(r"^const\s+(?P<name>\w+)\s*(?::[^=]*)?=\s*(?P<value>[^;]+);", re.MULTILINE)
STRING_RE = re.compile(r'^const\s+(?P<name>\w+)\s*=\s*"(?P<value>[^"]*)"\s*;', re.MULTILINE)
STRING_ARRAY_RE = re.compile(
    r"^const\s+(?P<name>\w+)\s*=\s*\[_\]\[\]const u8\{\s*(?P<body>[^}]*)\}\s*;",
    re.MULTILINE,
)
FACTOR_RE = re.compile(r"^\d+(?:\s*\*\s*\d+)*$")


def read(path: Path) -> str:
    """Read one tree file as UTF-8 text, naming it when absent.

    Raises:
        ValueError: `path` is absent.

    """
    if not path.is_file():
        msg = f"{rel_display(path)} is absent"
        raise ValueError(msg)
    return path.read_text(encoding="utf-8")


def parse_int_constant(text: str, name: str, path: Path) -> int:
    """Return the value of a Zig integer const, e.g. 1024 or 64 * 1024 * 1024.

    Raises:
        ValueError: no such constant, or it is not a product of literals.

    """
    for match in SIZE_RE.finditer(text):
        if match.group("name") != name:
            continue
        value = match.group("value").strip()
        if not FACTOR_RE.match(value):
            msg = f"{rel_display(path)} {name} is not a product of literals: {value!r}"
            raise ValueError(msg)
        result = 1
        for factor in value.split("*"):
            result *= int(factor.strip())
        return result
    msg = f"no {name} constant in {rel_display(path)}"
    raise ValueError(msg)


def parse_string_constant(text: str, name: str, path: Path) -> str:
    """Return the value of a Zig string const, e.g. "openmiles.log".

    Raises:
        ValueError: no such constant.

    """
    for match in STRING_RE.finditer(text):
        if match.group("name") == name:
            return match.group("value")
    msg = f"no {name} constant in {rel_display(path)}"
    raise ValueError(msg)


def parse_string_array(text: str, name: str, path: Path) -> list[str]:
    """Return the values of a Zig `[_][]const u8{ "a", "b" }` const.

    Raises:
        ValueError: no such array.

    """
    for match in STRING_ARRAY_RE.finditer(text):
        if match.group("name") == name:
            return re.findall(r'"([^"]*)"', match.group("body"))
    msg = f"no {name} array in {rel_display(path)}"
    raise ValueError(msg)


def document_problems(path: Path, text: str, required: list[tuple[str, str]]) -> list[str]:
    """Report every required string a document does not contain.

    Required strings are computed from source constants, never typed here,
    so documents are compared against the code, not an earlier copy.
    """
    bad = []
    for what, needle in required:
        if needle in text:
            continue
        print(
            f"{rel_display(path)} STALE     {what}: the document does not say {needle!r}",
            file=sys.stderr,
        )
        bad.append(f"{path.name} {what}")
    return bad


def env_document_problems(logger: str, rib: str, readme: str) -> list[str]:
    """Report documented env names the sources no longer read, or vice versa."""
    problems: list[str] = []
    for name in ("OPENMILES_DEBUG", "OPENMILES_LOG_PATH"):
        if f'"{name}"' not in logger:
            rel = rel_display(LOGGER)
            print(
                f"{rel} STALE     the {name} read: no such env name in the logger",
                file=sys.stderr,
            )
            problems.append(f"{LOGGER.name} {name}")
        problems += document_problems(README, readme, [(f"the {name} variable", name)])
    if '"TMPDIR"' not in rib:
        rel = rel_display(RIB)
        print(
            f"{rel} STALE     the TMPDIR read: no such env name in rib",
            file=sys.stderr,
        )
        problems.append(f"{RIB.name} TMPDIR")
    problems += document_problems(README, readme, [("the TMPDIR variable", "TMPDIR")])
    if "GetTempPathW" not in rib:
        rel = rel_display(RIB)
        print(
            f"{rel} STALE     the Windows temp read: no GetTempPathW in rib",
            file=sys.stderr,
        )
        problems.append(f"{RIB.name} GetTempPathW")
    for name in ("TMP", "TEMP"):
        problems += document_problems(README, readme, [(f"the Windows {name} variable", name)])
    return problems


def main() -> int:
    """Run the gate: exit 0 when every documented value matches, 1 when not.

    Raises:
        ValueError: a documented constant or file is missing.

    """
    parser = gate_parser(
        PROG,
        "Exit status: 0 every documented value is the one the code reads, "
        "1 one has drifted, 2 bad invocation.",
        description=__doc__,
    )
    if isinstance(parser, int):
        return parser
    parser.parse_args()

    logger = read(LOGGER)
    rib = read(RIB)
    readme = read(README)
    threat_model = read(THREAT_MODEL)

    cap = parse_int_constant(logger, "max_log_bytes", LOGGER)
    path_limit = parse_int_constant(logger, "max_log_path_bytes", LOGGER)
    log_name = parse_string_constant(logger, "default_log_name", LOGGER)
    on_values = parse_string_array(logger, "debug_on_values", LOGGER)
    off_values = parse_string_array(logger, "debug_off_values", LOGGER)
    temp_units = parse_int_constant(rib, "max_temp_path_units", RIB)

    # A path must be strictly shorter than the buffer (longest: constant - 1);
    # a TMPDIR must leave separator room (cap: buffer - slack).
    longest_log_path = path_limit - 1
    longest_tmpdir = temp_units * 3 - TMPDIR_PATH_SLACK

    problems = []

    # Both documents spell the cap in MiB; a non-whole-MiB cap is reported,
    # not rounded.
    cap_mib = cap // MIB
    if cap % MIB:
        msg = f"max_log_bytes ({cap}) is not a whole number of MiB"
        raise ValueError(msg)
    problems += document_problems(
        README,
        readme,
        [
            ("the cap in the OPENMILES_DEBUG row", f"capped at {cap_mib} MiB"),
        ],
    )
    problems += document_problems(
        THREAT_MODEL,
        threat_model,
        [("the cap the model claims mitigates log growth", f"{cap_mib} MiB")],
    )
    problems += document_problems(
        README,
        readme,
        [("the longest OPENMILES_LOG_PATH", f"at most {longest_log_path} bytes")],
    )
    problems += document_problems(
        README,
        readme,
        [("the longest TMPDIR", f"at most {longest_tmpdir} bytes")],
    )
    # The Windows row quotes the buffer itself, in UTF-16 units: a widened
    # MAX_PATH buffer with a stale row misleads whoever stages %TEMP%.
    problems += document_problems(
        README,
        readme,
        [("the Windows temp-path limit", f"at most {temp_units - 1} UTF-16 units")],
    )
    # The stated DEBUG default: "logging on in a Debug build, off otherwise"
    # is true only while the conjunction keeps both halves. The mode half is
    # pinned here; the flag half by the unit test beside build_default_debug.
    if "builtin.mode == .debug" not in logger:
        rel = rel_display(LOGGER)
        print(f"{rel} STALE     the OPENMILES_DEBUG default: no Debug-mode gate", file=sys.stderr)
        problems.append(f"{LOGGER.name} build default")
    problems += document_problems(
        README,
        readme,
        [
            (
                "the OPENMILES_DEBUG default",
                "logging on in a Debug build, off otherwise",
            )
        ],
    )
    # A refused value is reported, never silently dropped: the docs promise it.
    problems += document_problems(
        README,
        readme,
        [("the refused-value report", "leaves the default in place")],
    )
    problems += document_problems(
        README,
        readme,
        [("the OPENMILES_LOG_PATH default", f"`{log_name}`")],
    )
    problems += document_problems(
        THREAT_MODEL,
        threat_model,
        [("the log the model names as the one security event leaves", f"`{log_name}`")],
    )
    # The refusals beside the length cap: a device name refused lexically,
    # and a pre-planted symlink or non-regular file refused at open, are
    # configuration behaviour an operator setting /dev/null to discard the
    # log (or pointing at a linked file) meets first. Pin the code halves
    # so dropping one refusal without its README words fails here.
    if "isDeviceLogPath" not in logger:
        rel = rel_display(LOGGER)
        print(f"{rel} STALE     the device log-path refusal: no such check", file=sys.stderr)
        problems.append(f"{LOGGER.name} device refusal")
    if "isRegularKind" not in logger:
        rel = rel_display(LOGGER)
        print(f"{rel} STALE     the non-regular log refusal: no such check", file=sys.stderr)
        problems.append(f"{LOGGER.name} non-regular refusal")
    problems += document_problems(
        README,
        readme,
        [
            ("the device log-path refusal", "a device name (`NUL`, `CON`, `/dev/null`) is refused"),
            (
                "the non-regular log refusal",
                "an existing symlink or non-regular file at the path is refused",
            ),
        ],
    )

    # OPENMILES_DEBUG spellings: two lists in the source, one README cell. An
    # undocumented accepted value is unknown to operators; a documented value
    # the parser rejects silently leaves the default in place.
    # Env names the code reads, pinned both ways: a documented name gone
    # from the code is a silent no-op for whoever sets it; a read name
    # missing from the README is an undocumented knob with a silent
    # default. Logger names OPENMILES_DEBUG/LOG_PATH on both platforms;
    # rib names TMPDIR on POSIX and resolves TMP/TEMP only through
    # GetTempPathW, so those never appear as a literal read.
    problems += env_document_problems(logger, rib, readme)

    for value in (*on_values, *off_values):
        spelled = f"`{value}`"
        problems += document_problems(
            README,
            readme,
            [(f"the {spelled} the parser accepts", spelled)],
        )

    if problems:
        print(file=sys.stderr)
        print(
            f"{len(problems)} documented configuration value(s) drifted from the code",
            file=sys.stderr,
        )
        print(
            "update the document, or the constant, so the two name the same value",
            file=sys.stderr,
        )
        return 1

    print(
        f"configuration documentation agrees: log cap {cap_mib} MiB, log path "
        f"{longest_log_path} bytes, TMPDIR {longest_tmpdir} bytes, "
        f"Windows temp {temp_units - 1} units, log {log_name}"
    )
    return 0


if __name__ == "__main__":
    main_guard(PROG, main)
