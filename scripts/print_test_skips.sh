#!/usr/bin/env sh
# Print one line per test the unfiltered `zig build test` run will skip in
# this configuration, and nothing else. `make test`, `make sanitize` and the
# CI Run Tests step call this first, so a green gate names the tests it did
# not run; the summary's "N skipped" names none.
#
# Every test under src/ that returns error.SkipZigTest on an unmet
# precondition, with its condition here:
#
#   * DLS unload C-ABI variants free a loaded soundfont
#       (src/main_test.zig) - loads a built-in minimal SF2 image, so it runs
#       in every configuration. Named here so scripts/check_test_skips.py
#       accounts for it; it has no SkipZigTest site and no note prints.
#   * closing a DLS device twice closes it once and restores the
#     displaced driver once (src/main_test.zig) - opens with no libname,
#     so it runs in every configuration; a null open is an error, not a
#     skip. Named here so scripts/check_test_skips.py accounts for it; it
#     has no SkipZigTest site and no note prints.
#   * Miles 6 sample volume is linear ... / Miles 6 master volume ... /
#     Miles 6 pan ... (src/main_test.zig) - skip when
#     openmiles.mss_version >= 65. The default build pins mss-version 9
#     (packed 90, see build.zig), so they run only with
#     -Dmss-version=6.0 or 6.1. They measure 6.0/6.1 curves that 6.5+
#     lacks; by design they run nowhere in the default gate, and only
#     this line says so.
#   * AIL_open_stream reads a RIFF file at an open handle's position
#     (Windows) (src/main_test.zig) - skips unless the test target OS is
#     Windows (runs on the Windows CI leg).
#   * MidiDriver repeat soundfont load matches the path a
#     case-insensitive filesystem folds (src/main_test.zig) - skips
#     unless the test target OS is Windows (runs on the Windows CI leg).
#   * openLog refuses a pre-planted symlink and openLogFile exclusive
#     refuses a link where the log name was absent (src/utils/logger.zig)
#     and load refuses a path whose final component is a symlink
#     (src/rib/provider.zig) - skip on Windows, where creating a symlink
#     needs a privilege the tests do not take; run on every POSIX leg.
#     writeWholeFile refuses a pre-planted symlink and leaves its target
#     intact (src/utils/fs_compat.zig) runs on Windows too (std.Io creates
#     the link there and the pre-rename stat classifies it `.sym_link`),
#     so it has no SkipZigTest site and no note prints.
#   * openFile refuses a directory and accepts a regular file through a
#     symlink (src/utils/fs_compat.zig) - skips on Windows (symlink
#     creation needs a privilege the test does not take; runs on POSIX).
#   * preference defaults cover the 3.x..8.x Pref values /
#     fresh 3D sample starts at DIG_DEFAULT_VOLUME
#     (src/main_test.zig) - skip when mss_version >= 90, so in every
#     default-config run (mss-version 9, packed 90); the version-aware
#     sweep above it covers the 9.x table. DIG_DEFAULT_VOLUME has no 9.x
#     slot (digDefaultVolume hard-codes 127 there).
#   * AIL_set_sample_info channel_mask round-trips via channel_count
#     (src/main_test.zig) - skips when AILSOUNDINFO has no channel_mask
#     field (mss_version < 80). The default build (9) has it, so no note
#     prints; named here so scripts/check_test_skips.py accounts for it.
#   * closing a loaded library twice closes it once
#     (src/utils/dynlib.zig) - opens the mock plugin the test step
#     installs for the test target (kernel32.dll on Windows), so it
#     runs on every leg whose test step installed the plugin; on POSIX
#     it skips when zig-out/bin/plugins/mock.asi is absent (a test
#     binary run without the install), and the probe below names that.
#     No note prints when the install is present.
#   * In src/utils/dynlib.zig the engine test binary skips:
#       - "a program header table whose end overflows u64 is rejected"
#         when phoff is narrower than 64 bits (a 32-bit test target);
#       - "a relative relocation rebases the slot against the load base",
#         "a relocation of another type leaves the slot alone" and
#         "a slot at a misaligned or out-of-image offset is rejected"
#         when the test target CPU has no named RELATIVE relocation
#         (relative_reloc_type is null: anything but the six 64-bit
#         arches x86_64, aarch64, riscv64, powerpc64, loongarch64,
#         sparc64 and the 32-bit x86, arm, riscv32, powerpc and sparc);
#       - "fuzz: a crafted ELF image is refused or repaired inside its
#         own bytes", "fuzz: a second pass over a crafted image
#         settles where the first one did" and "an ELF image of the
#         other class or byte order is refused before any walk" unless
#         the test target OS is Linux;
#       - "a segment read past the file end or at an unrepresentable
#         offset is refused" unless the test target OS is POSIX (not
#         Windows/UEFI; build.zig refuses macOS before tests compile);
#       - "closing a loaded library twice closes it once" skips when
#         the library it opens (kernel32.dll on Windows, the installed
#         mock plugin on POSIX) cannot be opened at all, which no
#         supported CI leg does;
#       - "a segment read past the file end or at an unrepresentable
#         offset is refused" unless the test target OS is POSIX.
#     The test target is the user target, except that a glibc Linux host
#     resolves test binaries to musl on the host CPU (build.zig's
#     test_target), which gives the same RELATIVE outcome for
#     x86_64/aarch64/riscv64/powerpc64/loongarch64/sparc64; so the host
#     uname stands for the test target. Both probes err conservative
#     (naming a skip that may not fire rather than hiding one): an
#     unlisted CPU or uname -m spelling reads as "no named RELATIVE
#     relocation", and anything not one of the six known 64-bit CPUs
#     gets the phoff note. Hence two independent lists: RELATIVE covers
#     every arch relative_reloc_type names, phoff only the 64-bit six,
#     so a named-RELATIVE 32-bit arch (i686, riscv32, ppc, sparc,
#     armv7l) gets the phoff note and no RELATIVE note.
#     scripts/check_test_skips.py holds the RELATIVE list to the
#     relative_reloc_type switch in src/utils/dynlib.zig: an arch added
#     there and not here fails the gate.
#
# Assumes the build.zig default mss-version ("9"): `make test` and
# `make sanitize` never pass -Dmss-version; a caller that adds it must
# update the Miles 6 lines. Keep this list in step with the SkipZigTest
# sites under src/, or a new conditional skip shows only as a count.
# No pipefail: make/CI run `sh scripts/print_test_skips.sh` on hosts whose
# sh is dash, which rejects it, and no pipeline here needs it.

set -eu
# Run from the tree root (like package_release.sh and check_all_versions.sh):
# the build.zig.zon and test_media/ paths below are root-relative; from
# scripts/, --version failed with a sed error and the soundfont probe looked
# in the wrong directory.
cd "$(dirname "$0")/.." || exit 1
# Pin collation and timezone for this process and its children (as
# package_release.sh and the Makefile do): callers grep the notes (Makefile
# FILTER=..., CI), so the host locale must not change which print.
# PYTHONHASHSEED too, as check_all_versions.sh pins it: a caller greps the
# notes through a Python gate, and the seed must not reach that gate's
# set/dict order via this process's children.
export LC_ALL=C
export TZ=UTC
export PYTHONHASHSEED=0

usage() {
  # Callers run this under `set +e` and exit 1 on failure: `usage || exit 1`
  # would disable errexit inside (SC2310) and mask a failed write, which
  # must never read as the declared 0 or 2.
  printf '%s\n' 'Usage: scripts/print_test_skips.sh' \
    '' \
    'Prints one line per test the unfiltered run will skip in this' \
    'configuration, and nothing else. It takes no arguments; the skip notes' \
    'depend on the host and on test_media/, not on the command line.' \
    '' \
    'Options:' \
    '  -h, --help  show this help' \
    "  --version   show this script's version" \
    '' \
    'Exit status: 0 the notes printed, 1 a probe failed, 2 bad invocation.'
}

# Parsed before any probe, so answers do not depend on fixtures and a
# mistyped argument is a usage error, not a run that prints the notes.
# -h/--help and --version work only as the sole argument; anything beside
# them is a bad invocation, as in the Python gates.
if [ "$#" -eq 1 ] && { [ "${1}" = "-h" ] || [ "${1}" = "--help" ]; }; then
  set +e
  usage
  rc=$?
  set -e
  [ "${rc}" -eq 0 ] || exit 1
  exit 0
fi
if [ "$#" -eq 1 ] && [ "${1}" = "--version" ]; then
  # The project version, from build.zig.zon as on scripts/*.py gates.
  v=$(sed -n 's/^[[:space:]]*\.version[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' build.zig.zon) || exit 1
  printf '%s %s\n' "${0##*/}" "${v}" || exit 1
  exit 0
fi
seen_dashdash=""
for arg in "$@"; do
  if [ "${arg}" = "--" ] && [ -z "${seen_dashdash}" ]; then
    seen_dashdash=1
    continue
  fi
  if { [ "${arg}" = "-h" ] || [ "${arg}" = "--help" ]; } && [ -z "${seen_dashdash}" ]; then
    printf '%s: --help takes no other arguments\n' "${0##*/}" >&2 || exit 1
    set +e
    usage >&2
    rc=$?
    set -e
    [ "${rc}" -eq 0 ] || exit 1
    exit 2
  fi
  if [ "${arg}" = "--version" ] && [ -z "${seen_dashdash}" ]; then
    printf '%s: --version takes no other arguments\n' "${0##*/}" >&2 || exit 1
    set +e
    usage >&2
    rc=$?
    set -e
    [ "${rc}" -eq 0 ] || exit 1
    exit 2
  fi
  printf '%s: unknown argument: %s\n' "${0##*/}" "${arg}" >&2 || exit 1
  set +e
  usage >&2
  rc=$?
  set -e
  [ "${rc}" -eq 0 ] || exit 1
  exit 2
done

# Default mss-version is 9 (packed 90 >= 65): the three Miles 6.0/6.1
# measurements skip in every default-config gate run.
echo "note: 'Miles 6 sample volume is linear: 64 is -6 dB, 32 is -12 dB (6.0i, measured)' skipped: mss_version >= 65 in the default build (runs only with -Dmss-version=6.0 or 6.1)"
printf '%s\n' "note: 'Miles 6 master volume combines with a sample's in integers (6.0i, measured)' skipped: mss_version >= 65 in the default build (runs only with -Dmss-version=6.0 or 6.1)"
echo "note: 'Miles 6 pan: the far side is its distance from the edge over 64.5 (6.0i, measured)' skipped: mss_version >= 65 in the default build (runs only with -Dmss-version=6.0 or 6.1)"
printf '%s\n' "note: 'preference defaults cover the 3.x..8.x Pref values' skipped: mss_version >= 90 in the default build (runs only with -Dmss-version below 9)"
printf '%s\n' "note: 'fresh 3D sample starts at DIG_DEFAULT_VOLUME' skipped: mss_version >= 90 in the default build (runs only with -Dmss-version below 9; DIG_DEFAULT_VOLUME has no 9.x slot)"

host_os=$(uname -s 2>/dev/null || echo unknown)
# Git Bash / MSYS2 / Cygwin on Windows report MINGW*, MSYS* or CYGWIN*.
case "${host_os}" in
  MINGW*|MSYS*|CYGWIN*|Windows*)
    is_windows=1
    ;;
  *)
    is_windows=0
    ;;
esac

if [ "${is_windows}" -eq 0 ]; then
printf '%s\n' "note: 'AIL_open_stream reads a RIFF file at an open handle's position (Windows)' skipped: test target OS is not Windows (runs on the Windows CI leg)"
printf '%s\n' "note: 'MidiDriver repeat soundfont load matches the path a case-insensitive filesystem folds' skipped: test target OS is not Windows (runs on the Windows CI leg)"
fi

if [ "${is_windows}" -eq 1 ]; then
printf '%s\n' "note: 'openLog tightens a pre-existing world-readable log to owner-only' skipped: test target OS is Windows (the tightening is POSIX-only; the Windows ACL default is already owner-scoped)"
printf '%s\n' "note: 'openLog refuses a pre-planted symlink' skipped: test target OS is Windows (symlink creation needs privileges there; its refusal runs on POSIX legs)"
printf '%s\n' "note: 'openLogFile exclusive refuses a link where the log name was absent' skipped: test target OS is Windows (symlink creation needs privileges there; its refusal runs on POSIX legs)"
printf '%s\n' "note: 'load refuses a path whose final component is a symlink' skipped: test target OS is Windows (symlink creation needs privileges there; its refusal runs on POSIX legs)"
printf '%s\n' "note: 'openFile refuses a directory and accepts a regular file through a symlink' skipped: test target OS is Windows (symlink creation needs privileges there; its refusal runs on POSIX legs)"
fi

# Engine-binary skips (src/utils/dynlib.zig). The double-close test
# opens the installed mock plugin on POSIX (see dynlib.zig), so an
# absent install is probed below and named here; on Windows it opens
# kernel32.dll and never skips for a missing plugin.
case "${host_os}" in
  Linux*)
    ;;
  *)
    echo "note: 'fuzz: a crafted ELF image is refused or repaired inside its own bytes' skipped: test target OS is not Linux"
    echo "note: 'fuzz: a second pass over a crafted image settles where the first one did' skipped: test target OS is not Linux"
    echo "note: 'an ELF image of the other class or byte order is refused before any walk' skipped: test target OS is not Linux"
    ;;
esac
# dynlib.zig segment-read test runs on every POSIX host (its skip is
# Windows/UEFI only); the Windows-family spellings are the probe above.
if [ "${is_windows}" -eq 1 ]; then
  echo "note: 'a segment read past the file end or at an unrepresentable offset is refused' skipped: test target OS is Windows (readPositionalAll is POSIX-only)"
fi

# dynlib.zig double-close test (POSIX): it skips only when the mock
# plugin the test step installs is absent (zig-out/bin/plugins/mock.asi,
# the path dynlib.zig opens from the tree root). Probe the same path the
# test opens, so a filtered/binary run without that install names the
# skip instead of counting it. Root-relative: the script cd'd to the
# tree root above, as dynlib.zig resolves from cwd.
if [ "${is_windows}" -eq 0 ] && [ ! -e "zig-out/bin/plugins/mock.asi" ]; then
  echo "note: 'closing a loaded library twice closes it once' skipped: mock plugin zig-out/bin/plugins/mock.asi absent (test step installs it; a run without that install skips this test)"
fi

machine=$(uname -m 2>/dev/null || echo unknown)
# Every uname -m spelling with a named RELATIVE relocation, matching
# relative_reloc_type in src/utils/dynlib.zig: the six 64-bit arches
# (x86_64, aarch64, riscv64, powerpc64, loongarch64, sparc64; amd64/
# arm64 and ppc64/powerpc64le are other spellings of the first four)
# plus the 32-bit x86 (i386..i686, x86), arm (arm, armv5*/armv6*/
# armv7*/armv8*, armeb, thumb/thumbeb), riscv32, powerpc (ppc,
# powerpc) and sparc. Deliberately wider than the phoff list below: a
# 32-bit arch with a named relocation runs the RELATIVE tests but skips
# the phoff overflow test. check_test_skips.py fails if the two lists
# drift apart.
case "${machine}" in
  x86_64|amd64|i386|i486|i586|i686|x86|aarch64|arm64|armv5*|armv6*|armv7*|armv8*|arm|armhf|armeb|thumb|thumbv7l|thumbeb|riscv64|riscv32|ppc64|powerpc64|ppc64le|powerpc64le|ppc|powerpc|loongarch64|sparc64|sparc)
    ;;
  *)
    echo "note: 'a relative relocation rebases the slot against the load base' skipped: no named RELATIVE relocation for this CPU (x86_64/aarch64/riscv64/powerpc64/loongarch64/sparc64 and 32-bit x86/arm/riscv32/powerpc/sparc only)"
    echo "note: 'a relocation of another type leaves the slot alone' skipped: no named RELATIVE relocation for this CPU (x86_64/aarch64/riscv64/powerpc64/loongarch64/sparc64 and 32-bit x86/arm/riscv32/powerpc/sparc only)"
    echo "note: 'a slot at a misaligned or out-of-image offset is rejected' skipped: no named RELATIVE relocation for this CPU (x86_64/aarch64/riscv64/powerpc64/loongarch64/sparc64 and 32-bit x86/arm/riscv32/powerpc/sparc only)"
    ;;
esac

case "${machine}" in
  x86_64|amd64|aarch64|arm64|riscv64|ppc64|powerpc64|ppc64le|powerpc64le|loongarch64|sparc64)
    # Known 64-bit CPU: phoff is 64 bits, the overflow test runs.
    ;;
  *)
    echo "note: 'a program header table whose end overflows u64 is rejected' skipped: phoff is narrower than 64 bits on a 32-bit test target (or this CPU is not a known 64-bit one)"
    ;;
esac
