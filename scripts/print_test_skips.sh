#!/usr/bin/env sh
# Print one line per test the unfiltered `zig build test` run will skip in
# this configuration, and nothing else. `make test`, `make sanitize` and the
# CI Run Tests step call this before the run so a green gate states which
# tests it did not run instead of leaving the reader to infer them from the
# summary's "N skipped" count, which names none of them.
#
# A test skips itself with error.SkipZigTest when a precondition its body
# needs does not hold. Every such test under src/ is listed here with the
# condition that holds in this configuration:
#
#   * DLS unload C-ABI variants free a loaded soundfont
#       (src/main_test.zig) - skips when the gitignored fixture
#       test_media/test.sf2 is absent, which is every CI checkout.
#   * Miles 6 sample volume is linear ... / Miles 6 master volume ... /
#     Miles 6 pan ... (src/main_test.zig) - each skips when
#     openmiles.mss_version >= 65. The default build pins mss-version 9
#     (packed 90, see build.zig), so all three skip unless the caller
#     passes -Dmss-version=6.0 or 6.1. Their bodies measure the 6.0/6.1
#     curves, which 6.5 and later do not have; they run nowhere in the
#     default gate by design, and this line is the only place the gate
#     says so.
#   * AIL_open_stream reads a RIFF file at an open handle's position
#     (Windows) (src/main_test.zig) - skips unless the test target OS is
#     Windows. On the Windows CI leg it runs; elsewhere it is named here.
#   * openLog refuses a pre-planted symlink (src/utils/logger.zig) -
#     skips on Windows, where creating a symlink needs a privilege the
#     test does not take; it runs on every POSIX leg.
#   * load refuses a path whose final component is a symlink
#     (src/rib/provider.zig) and createFileTruncating refuses a
#     pre-planted symlink and leaves its target intact
#     (src/utils/fs_compat.zig) - both skip on Windows, where creating
#     a symlink needs a privilege the tests do not take; they run on
#     every POSIX leg.
#   * createFileTruncating truncates an existing regular file
#     (src/utils/fs_compat.zig) - skips on Windows; it runs on every
#     POSIX leg.
#   * a swap whose bank is still rendering returns instead of waiting
#       forever (src/engine/midi.zig) - its wall-clock bound asserts only
#     in ReleaseFast, the shipped mode; Debug and ReleaseSafe skip it, so
#     the skip note is unconditional here (the unfiltered run is Debug or
#     sanitizer, both of which skip; test-shipped asserts the bound).
#   * preference defaults cover the 3.x..8.x Pref values
#     (src/main_test.zig) - skips when mss_version >= 90. The default
#     build pins mss-version 9 (packed 90), so it skips in every
#     default-config gate run; the version-aware sweep above it covers
#     the 9.x table.
#   * AIL_set_sample_info channel_mask round-trips via channel_count
#     (src/main_test.zig) - skips when AILSOUNDINFO has no channel_mask
#     field (mss_version < 80). The default build (9) has the field, so
#     this note is not printed for it; named here so the gate in
#     scripts/check_test_skips.py accounts for the site.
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
#         the test target OS is Linux.
#     The test target is the user target, except that a glibc Linux host
#     resolves the test binaries to musl on the host CPU (build.zig's
#     test_target), so the host uname below is the test target except
#     that a *-linux-gnu machine still reports x86_64/aarch64/riscv64/
#     powerpc64/loongarch64/sparc64 CPUs to the same RELATIVE outcome.
#     A CPU outside the named set above, or a runner whose uname -m
#     spells it otherwise, reads as "no named RELATIVE relocation"
#     here, which is the conservative direction: it names a skip that
#     may not fire rather than hiding one that does. The phoff note
#     below is conservative the same way but on a narrower list: a
#     machine uname -m does not name as one of the six known 64-bit
#     CPUs may be a 32-bit target whose phoff is narrower than 64
#     bits, so there the note prints too, named-RELATIVE 32-bit
#     arches (i686, riscv32, ppc, sparc, armv7l) included. The two
#     probes are independent lists for that reason: the RELATIVE
#     list covers every arch relative_reloc_type names, the phoff
#     list only the 64-bit six, so a 32-bit arch with a named
#     relocation correctly gets the phoff note and no RELATIVE note.
#     scripts/check_test_skips.py holds this list to the
#     relative_reloc_type switch in src/utils/dynlib.zig, so adding an
#     arch there without naming it here fails the gate.
#
# The mss-version this script assumes is the build.zig default ("9").
# `make test` and `make sanitize` never pass -Dmss-version, so the
# assumption holds for every caller of this script today; a caller that
# adds the flag must update the Miles 6 lines. Keep this list in step
# with the SkipZigTest sites under src/: a new conditional skip that is
# not named here goes back to showing only as a count.
# No pipefail: invoked as `sh scripts/print_test_skips.sh` by make/CI on
# hosts whose sh is dash, which rejects it; the script has no pipelines
# whose left-hand failure a pipefail would be needed to catch.

set -eu
# Run from the tree root, as package_release.sh and check_all_versions.sh
# do: the --version probe below reads build.zig.zon and the test_media/
# probe names that path, both root-relative, so a direct invocation from
# scripts/ answered --version with a sed error (exit 2, no usage) and
# reported the soundfont skip against the wrong directory.
cd "$(dirname "$0")/.." || exit 1
# Pin collation and timezone for this process and every child, as
# package_release.sh and the Makefile do: the notes are grepped by callers
# (Makefile FILTER=..., CI), so a host locale changing `uname`/`grep`
# behaviour must not change which notes print.
export LC_ALL=C
export TZ=UTC

usage() {
  cat <<EOF
Usage: scripts/print_test_skips.sh

Prints one line per test the unfiltered run will skip in this
configuration, and nothing else. It takes no arguments; the skip notes
depend on the host and on test_media/, not on the command line.

Options:
  -h, --help  show this help
  --version   show this script's version

Exit status: 0 the notes printed, 1 a probe failed, 2 bad invocation.
EOF
}

# Parsed before any probe, so --help and a bad flag answer the same way
# regardless of the fixtures present, and a mistyped argument is a usage
# error rather than a silent run that prints the notes anyway.
# -h/--help wins from any position (as on the C harnesses in
# test_utils.h), even after a stray token, so scan for help before
# rejecting anything. --version answers only as the sole argument; a
# stray beside it is a bad invocation, not a version line.
for arg in "$@"; do
  case "$arg" in
    --) break ;;
    -h | --help)
      usage
      exit 0
      ;;
    *) ;;
  esac
done
if [ "$#" -eq 1 ] && [ "$1" = "--version" ]; then
  # The project version, from build.zig.zon as on scripts/*.py gates.
  v=$(sed -n 's/^[[:space:]]*\.version[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' build.zig.zon)
  printf '%s %s\n' "${0##*/}" "$v"
  exit 0
fi
seen_dashdash=""
for arg in "$@"; do
  if [ "$arg" = "--" ] && [ -z "$seen_dashdash" ]; then
    seen_dashdash=1
    continue
  fi
  if [ "$arg" = "--version" ] && [ -z "$seen_dashdash" ]; then
    printf '%s: --version takes no other arguments\n' "${0##*/}" >&2
    usage >&2
    exit 2
  fi
  printf '%s: unknown argument: %s\n' "${0##*/}" "$arg" >&2
  usage >&2
  exit 2
done

if [ ! -f test_media/test.sf2 ]; then
  echo "note: 'DLS unload C-ABI variants free a loaded soundfont' skipped: no test_media/test.sf2 (gitignored fixture, provide your own)"
fi

# Default mss-version is 9 (packed 90 >= 65): the three Miles 6.0/6.1
# measurements skip in every default-config gate run.
echo "note: 'Miles 6 sample volume is linear: 64 is -6 dB, 32 is -12 dB (6.0i, measured)' skipped: mss_version >= 65 in the default build (runs only with -Dmss-version=6.0 or 6.1)"
printf '%s\n' "note: 'Miles 6 master volume combines with a sample's in integers (6.0i, measured)' skipped: mss_version >= 65 in the default build (runs only with -Dmss-version=6.0 or 6.1)"
echo "note: 'Miles 6 pan: the far side is its distance from the edge over 64.5 (6.0i, measured)' skipped: mss_version >= 65 in the default build (runs only with -Dmss-version=6.0 or 6.1)"
echo "note: 'a swap whose bank is still rendering returns instead of waiting forever' skipped: wall-clock bound asserts only in ReleaseFast (shipped mode); run make test-shipped FILTER='a swap whose bank' for the optimized figure"
printf '%s\n' "note: 'preference defaults cover the 3.x..8.x Pref values' skipped: mss_version >= 90 in the default build (runs only with -Dmss-version below 9)"

host_os=$(uname -s 2>/dev/null || echo unknown)
# Git Bash / MSYS2 / Cygwin on Windows report MINGW*, MSYS* or CYGWIN*.
case "$host_os" in
  MINGW*|MSYS*|CYGWIN*|Windows*)
    is_windows=1
    ;;
  *)
    is_windows=0
    ;;
esac

if [ "$is_windows" -eq 0 ]; then
printf '%s\n' "note: 'AIL_open_stream reads a RIFF file at an open handle's position (Windows)' skipped: test target OS is not Windows (runs on the Windows CI leg)"
fi

if [ "$is_windows" -eq 1 ]; then
printf '%s\n' "note: 'openLog refuses a pre-planted symlink' skipped: test target OS is Windows (symlink creation needs privileges there; its refusal runs on POSIX legs)"
printf '%s\n' "note: 'load refuses a path whose final component is a symlink' skipped: test target OS is Windows (symlink creation needs privileges there; its refusal runs on POSIX legs)"
printf '%s\n' "note: 'createFileTruncating refuses a pre-planted symlink and leaves its target intact' skipped: test target OS is Windows (symlink creation needs privileges there; its refusal runs on POSIX legs)"
printf '%s\n' "note: 'createFileTruncating truncates an existing regular file' skipped: test target OS is Windows (runs on POSIX legs)"
fi

# Engine-binary skips (src/utils/dynlib.zig).
case "$host_os" in
  Linux*)
    ;;
  *)
    echo "note: 'fuzz: a crafted ELF image is refused or repaired inside its own bytes' skipped: test target OS is not Linux"
    echo "note: 'fuzz: a second pass over a crafted image settles where the first one did' skipped: test target OS is not Linux"
    echo "note: 'an ELF image of the other class or byte order is refused before any walk' skipped: test target OS is not Linux"
    ;;
esac

machine=$(uname -m 2>/dev/null || echo unknown)
# Every uname -m spelling with a named RELATIVE relocation, matching
# relative_reloc_type in src/utils/dynlib.zig: the six 64-bit arches
# (x86_64, aarch64, riscv64, powerpc64, loongarch64, sparc64; amd64/
# arm64 and ppc64/powerpc64le are other spellings of the first four)
# plus the 32-bit x86 (i386..i686, x86), arm (arm, armv5*/armv6*/
# armv7*/armv8*, armeb, thumb/thumbeb), riscv32, powerpc (ppc,
# powerpc) and sparc. This list is wider than the phoff list below
# on purpose: a 32-bit arch with a named relocation runs the
# RELATIVE tests but still skips the phoff overflow test.
# check_test_skips.py fails if the two lists drift apart.
case "$machine" in
  x86_64|amd64|i386|i486|i586|i686|x86|aarch64|arm64|armv5*|armv6*|armv7*|armv8*|arm|armhf|armeb|thumb|thumbv7l|thumbeb|riscv64|riscv32|ppc64|powerpc64|ppc64le|powerpc64le|ppc|powerpc|loongarch64|sparc64|sparc)
    ;;
  *)
    echo "note: 'a relative relocation rebases the slot against the load base' skipped: no named RELATIVE relocation for this CPU (x86_64/aarch64/riscv64/powerpc64/loongarch64/sparc64 and 32-bit x86/arm/riscv32/powerpc/sparc only)"
    echo "note: 'a relocation of another type leaves the slot alone' skipped: no named RELATIVE relocation for this CPU (x86_64/aarch64/riscv64/powerpc64/loongarch64/sparc64 and 32-bit x86/arm/riscv32/powerpc/sparc only)"
    echo "note: 'a slot at a misaligned or out-of-image offset is rejected' skipped: no named RELATIVE relocation for this CPU (x86_64/aarch64/riscv64/powerpc64/loongarch64/sparc64 and 32-bit x86/arm/riscv32/powerpc/sparc only)"
    ;;
esac

case "$machine" in
  x86_64|amd64|aarch64|arm64|riscv64|ppc64|powerpc64|ppc64le|powerpc64le|loongarch64|sparc64)
    # Known 64-bit CPU: phoff is 64 bits, the overflow test runs.
    ;;
  *)
    echo "note: 'a program header table whose end overflows u64 is rejected' skipped: phoff is narrower than 64 bits on a 32-bit test target (or this CPU is not a known 64-bit one)"
    ;;
esac
