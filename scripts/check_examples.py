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

import re
import subprocess
import sys
import tempfile
from pathlib import Path

from gate_common import (
    ROOT,
    checked_zig,
    deterministic_env,
    gate_parser,
    main_guard,
    prefix_map_flags,
    rel_display,
)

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
    "-Wstrict-overflow=5",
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
    "-Wshadow-field",
    "-Wsizeof-pointer-memaccess",
    "-Wzero-as-null-pointer-constant",
    "-Warray-bounds",
    "-Walloca",
    "-Wcast-align",
    "-Wcast-qual",
    "-Wdouble-promotion",
    "-Wfloat-equal",
    "-Wfloat-conversion",
    "-Wimplicit-fallthrough",
    "-Wimplicit-int-conversion",
    "-Wint-in-bool-context",
    "-Wmissing-format-attribute",
    "-Wshorten-64-to-32",
    "-Wtautological-unsigned-zero-compare",
    "-Wuninitialized",
    "-Wcomma",
    "-Wundef",
    "-Wbad-function-cast",
    "-Wcast-function-type",
    "-Wswitch-enum",
    "-Wsign-conversion",
    "-D_FORTIFY_SOURCE=2",
]


def main() -> int:
    """Run the gate: exit 0 when every snippet compiles, 1 when one does not."""
    parser = gate_parser(
        PROG,
        "Exit status: 0 every snippet compiles, 1 one does not, 2 bad invocation.",
        description=__doc__,
    )
    if isinstance(parser, int):
        return parser
    parser.parse_args()

    zig = checked_zig()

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
                try:
                    proc = subprocess.run(  # ruff: ignore[subprocess-without-shell-equals-true]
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
                except (OSError, subprocess.TimeoutExpired) as exc:
                    # A zig that cannot run or times out names this block
                    # here, as check_header.py's compile_version does per
                    # version: the gate's outer handler would report the
                    # exception with no document, line, or block index.
                    problems.append(
                        f"{rel_display(doc)}:{line} COMPILE    "
                        f"block {index} (OPENMILES_MSS_VERSION={version}) "
                        f"could not compile: {exc}"
                    )
                    continue
            if proc.returncode != 0:
                problems.append(
                    f"{rel_display(doc)}:{line} COMPILE    "
                    f"block {index} (OPENMILES_MSS_VERSION={version}) does not compile: "
                    + " ".join(proc.stderr.split())[:400]
                )

    for problem in problems:
        print(problem, file=sys.stderr)
    if problems:
        return 1
    print(f"checked {checked} C snippet(s) against {rel_display(MSS_H)}")

    return 0


if __name__ == "__main__":
    main_guard(PROG, main)
