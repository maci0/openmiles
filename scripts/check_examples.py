#!/usr/bin/env python3
"""Compile the C snippets in the documentation against src/mss.h.

A consumer copies a snippet out of the README before reading anything else, so
a snippet that names a function the header does not declare, or that trips the
warning set build.zig compiles C with, is a broken first step. Prose is not
checked; only fenced ```c blocks, which is where every compilable example in
this repository lives.

Each block is compiled once, with the OPENMILES_MSS_VERSION it sets (90, the
default build, when it sets none), so a snippet that uses a declaration its own
version build does not provide fails here rather than at the consumer's link
step.

This reports:

  COMPILE  the block does not compile as C99 with the project's warning set

and reports the count it checked, so a document that stops carrying examples is
visible rather than silent.
"""

import argparse
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

PROG = "check_examples.py"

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

MSS_H = ROOT / "src" / "mss.h"
DOCS = [ROOT / "README.md", *sorted((ROOT / "docs").glob("*.md"))]

# Fenced C blocks: an opening ```c line, everything up to the closing fence.
BLOCK_RE = re.compile(r"^```c[ \t]*\n(.*?)^```[ \t]*$", re.MULTILINE | re.DOTALL)

# The version a block selects, if it names one itself. A block that omits it
# gets the default build, so it is checked against the declarations that build
# exports.
VERSION_RE = re.compile(r"^\s*#\s*define\s+OPENMILES_MSS_VERSION\s+(\d+)", re.MULTILINE)

# The warning set build.zig compiles C with, and the one check_header.py
# compiles the header under, so a snippet that passes here is the same
# translation unit a consumer's build would accept. -O2 travels with
# _FORTIFY_SOURCE=2 at the foot of the list: build.zig passes that define
# only outside Debug because glibc's features.h #warnings (promoted by
# -Werror) when it is defined at -O0, so an unoptimized compile here fails
# a snippet including a libc header on a gnu target while passing on musl.
# These gates compile only; they do not run the object.
CFLAGS = [
    "-O2",
    "-c",
    "-std=c99",
    "-Wall",
    "-Wextra",
    "-Werror",
    "-Wpedantic",
    "-Wno-c11-extensions",
    "-Wshadow",
    "-Wstrict-prototypes",
    "-Wold-style-definition",
    "-Wvla",
    "-Wformat=2",
    "-Wno-format-nonliteral",
    "-Wwrite-strings",
    "-Wenum-conversion",
    "-Winit-self",
    "-Wredundant-decls",
    "-Wnested-externs",
    "-Wpointer-arith",
    "-Wstrict-overflow=2",
    "-Wno-gcc-install-dir-libstdcxx",
    "-Wjump-misses-init",
    "-Wtautological-compare",
    "-Wnull-dereference",
    "-Wmisleading-indentation",
    "-Wstrict-aliasing=2",
    "-Wshadow-all",
    "-Wunused",
    "-Wunused-but-set-variable",
    "-Wunused-but-set-parameter",
    "-Wmissing-declarations",
    "-Wdate-time",
    "-Wtautological-bitwise-compare",
    "-Wself-assign",
    "-Wassign-enum",
    "-Wconstant-conversion",
    "-Widiomatic-parentheses",
    "-Wbool-conversion",
    "-Wdocumentation",
    "-Wparentheses",
    "-Wsign-compare",
    "-Wunreachable-code",
    "-Wthread-safety",
    "-Wnarrowing",
    "-Wint-conversion",
    "-Wfloat-overflow-conversion",
    "-Wconditional-uninitialized",
    "-Wenum-compare-switch",
    "-Winfinite-recursion",
    "-Wover-aligned",
    "-D_FORTIFY_SOURCE=2",
]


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


def main():
    _rc = _version_scan(sys.argv[1:])
    if _rc is not None:
        return _rc
    parser = argparse.ArgumentParser(
        prog=PROG,
        allow_abbrev=False,
        formatter_class=argparse.RawDescriptionHelpFormatter,
        description=__doc__,
        epilog="Exit status: 0 every snippet compiles, 1 one does not, 2 bad invocation.",
    )
    parser.add_argument(
        "--version",
        action="store_true",
        help="show this script's version",
    )
    parser.parse_args()

    zig = shutil.which("zig")
    if zig is None:
        print(
            "error: zig not found on PATH; `make check-toolchain` names the version",
            file=sys.stderr,
        )
        # 1, not 2: the invocation was fine, the check could not run. Every
        # gate reserves 2 for a bad argument.
        sys.exit(1)

    # Same standalone pin as check_header.py: the snippet verdict depends on
    # the bundled clang, so a stray zig gates it with a warning set nobody
    # audited when this runs outside `make lint`.
    zon_text = (ROOT / "build.zig.zon").read_text(encoding="utf-8")
    want_zig = re.search(r'\.minimum_zig_version\s*=\s*"([^"]+)"', zon_text)
    if want_zig is None:
        print("error: no .minimum_zig_version in build.zig.zon", file=sys.stderr)
        sys.exit(1)
    # S603: a fixed argv list with no shell, running the zig resolved above.
    have_zig = subprocess.run(  # noqa: S603
        [zig, "version"], capture_output=True, text=True, timeout=60, check=False
    ).stdout.strip()
    if have_zig != want_zig.group(1):
        print(
            f"error: zig {want_zig.group(1)} required, found {have_zig or 'unreadable'} "
            "(see .minimum_zig_version in build.zig.zon)",
            file=sys.stderr,
        )
        sys.exit(1)

    problems = []
    checked = 0
    for doc in DOCS:
        text = doc.read_text(encoding="utf-8")
        for index, block in enumerate(BLOCK_RE.findall(text), start=1):
            checked += 1
            line = text[: text.index(block)].count("\n") + 1
            version_match = VERSION_RE.search(block)
            version = version_match.group(1) if version_match else "90"
            with tempfile.TemporaryDirectory() as tmp:
                unit = Path(tmp) / "example.c"
                # S603: a fixed argv list with no shell, built here rather than
                # from input, running the zig resolved by the caller. The only
                # path handed to it is the temp file this block was just
                # written to; nothing from a document reaches argv.
                unit.write_text(block, encoding="utf-8")
                proc = subprocess.run(  # noqa: S603
                    [
                        zig,
                        "cc",
                        *CFLAGS,
                        str(unit),
                        f"-I{MSS_H.parent}",
                        "-o",
                        str(Path(tmp) / "example.o"),
                    ],
                    capture_output=True,
                    # The compiler's output is UTF-8 whatever the console code
                    # page is; a Windows run on a legacy code page would
                    # otherwise fail to decode it.
                    encoding="utf-8",
                    errors="replace",
                    check=False,
                    timeout=60,
                )
            if proc.returncode != 0:
                problems.append(
                    f"{doc.relative_to(ROOT)}:{line} COMPILE    "
                    f"block {index} (OPENMILES_MSS_VERSION={version}) does not compile: "
                    + " ".join(proc.stderr.split())[:400]
                )

    for problem in problems:
        print(problem)
    print(f"checked {checked} C snippet(s) against {MSS_H.relative_to(ROOT)}")

    return 1 if problems else 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except BrokenPipeError:
        # The reader closed the pipe (`| head`): not a finding and not a
        # traceback. 141 is 128 + SIGPIPE, the code a shell reports for
        # a process killed that way; stderr is left alone so nothing is
        # written into a second closed pipe on the way out.
        sys.stdout = None  # type: ignore[assignment]
        sys.exit(141)
    except (OSError, ValueError) as exc:
        # A file this gate reads is missing or unparsable: the invocation was
        # fine, the check could not run. 1, the code the sibling gates use for
        # the same condition, not a traceback.
        print(f"{PROG}: {exc}", file=sys.stderr)
        sys.exit(1)
