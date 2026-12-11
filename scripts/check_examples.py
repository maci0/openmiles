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

from gate_common import ROOT, deterministic_env, main_guard, prefix_map_flags, version_scan

PROG = "check_examples.py"


MSS_H = ROOT / "src" / "mss.h"
DOCS = [ROOT / "README.md", *sorted((ROOT / "docs").glob("*.md"))]

# Fenced C blocks: from a ```c line to the closing fence.
BLOCK_RE = re.compile(r"^```c[ \t]*\n(.*?)^```[ \t]*$", re.MULTILINE | re.DOTALL)

# Compile against the block's selected version or the default declarations.
VERSION_RE = re.compile(r"^\s*#\s*define\s+OPENMILES_MSS_VERSION\s+(\d+)", re.MULTILINE)

# build.zig's C warning set, also check_header.py's, so a passing snippet is
# one a consumer's build accepts. -O2 pairs with _FORTIFY_SOURCE=2 (last):
# build.zig passes that define only outside Debug because glibc's features.h
# #warnings at -O0 (an error under -Werror), failing snippets that include a
# libc header on gnu targets but not musl. Compile only; nothing runs.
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
    "-Wextra-semi",
    "-Wshift-sign-overflow",
    "-Wnonnull",
    "-Wstack-protector",
    "-Wformat-security",
    "-Wint-to-pointer-cast",
    "-Wpointer-to-int-cast",
    "-Wcast-align",
    "-Wcast-qual",
    "-Wdouble-promotion",
    "-Wfloat-equal",
    "-Wimplicit-fallthrough",
    "-Wimplicit-int-conversion",
    "-Wint-in-bool-context",
    "-Wmissing-format-attribute",
    "-Wshorten-64-to-32",
    "-Wtautological-unsigned-zero-compare",
    "-Wuninitialized",
    "-D_FORTIFY_SOURCE=2",
]


def main():
    _rc = version_scan(PROG, ROOT, sys.argv[1:])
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
        # 1, not 2: the invocation is fine, the check cannot run. 2 is
        # reserved for a bad argument.
        sys.exit(1)

    # Standalone pin as in check_header.py: the verdict depends on the bundled
    # clang, and outside `make lint` a stray zig would apply an unaudited
    # warning set.
    zon_text = (ROOT / "build.zig.zon").read_text(encoding="utf-8")
    want_zig = re.search(r'\.minimum_zig_version\s*=\s*"([^"]+)"', zon_text)
    if want_zig is None:
        print("error: no .minimum_zig_version in build.zig.zon", file=sys.stderr)
        sys.exit(1)
    # S603: a fixed argv list with no shell, running the zig resolved above.
    have_zig = subprocess.run(  # noqa: S603
        [zig, "version"],
        env=deterministic_env(),
        capture_output=True,
        encoding="utf-8",
        errors="replace",
        timeout=60,
        check=False,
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
                # S603: fixed argv, no shell, the zig resolved above. Its only
                # path is the temp file holding this block; no document text
                # reaches argv.
                # newline="\n": text mode translates "\n" to CRLF on Windows,
                # and a CRLF temp TU reads differently from the LF doc block
                # it was cut from. Siblings writing tree files use write_bytes
                # for the same reason (gen_sbom.py, check_vendored.py).
                unit.write_text(block, encoding="utf-8", newline="\n")
                proc = subprocess.run(  # noqa: S603
                    [
                        zig,
                        "cc",
                        *CFLAGS,
                        # Path-independent object, as in check_header.py:
                        # keeps the checkout and temp dir out of DWARF.
                        *prefix_map_flags(ROOT, Path(tmp)),
                        str(unit),
                        f"-I{MSS_H.parent}",
                        "-o",
                        str(Path(tmp) / "example.o"),
                    ],
                    capture_output=True,
                    # Compiler output is UTF-8 whatever the console code page;
                    # a legacy Windows code page would fail to decode it.
                    encoding="utf-8",
                    errors="replace",
                    check=False,
                    env=deterministic_env(),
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
    main_guard(PROG, main)
