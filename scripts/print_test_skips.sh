#!/usr/bin/env sh
# Print one line per test skipped by unfiltered `zig build test` in this
# configuration. Called by `make test`, `make sanitize`, and CI before tests
# so a green gate names skipped tests (the summary only prints "N skipped").
#
# Conditional `error.SkipZigTest` tests under src/:
#   * DLS unload C-ABI variants free a loaded soundfont (src/main_test.zig):
#       no gitignored test_media/test.sf2 (every CI checkout).
#   * Miles 6 sample volume is linear ... / Miles 6 master volume ... /
#     Miles 6 pan ... (src/main_test.zig): skip when openmiles.mss_version >= 65
#     (default mss-version 9 / packed 90; run only with -Dmss-version=6.0/6.1).
#   * AIL_open_stream reads a RIFF file at an open handle's position
#     (Windows) (src/main_test.zig): non-Windows target.
#   * openLog refuses a pre-planted symlink, openLogFile exclusive refuses a
#     link where the log name was absent (src/utils/logger.zig), load refuses
#     a path whose final component is a symlink (src/rib/provider.zig), and
#     writeWholeFile refuses a pre-planted symlink and leaves its target intact
#     (src/utils/fs_compat.zig): skip on Windows (symlink privilege).
#   * preference defaults cover the 3.x..8.x Pref values (src/main_test.zig):
#     skip when mss_version >= 90 (default 9).
#   * AIL_set_sample_info channel_mask round-trips via channel_count
#     (src/main_test.zig): skip when mss_version < 80 (listed for
#     scripts/check_test_skips.py).
#   * src/utils/dynlib.zig (engine test binary):
#       - "a program header table whose end overflows u64 is rejected":
#         phoff narrower than 64 bits (32-bit target).
#       - "a relative relocation rebases the slot against the load base",
#         "a relocation of another type leaves the slot alone", and
#         "a slot at a misaligned or out-of-image offset is rejected":
#         relative_reloc_type is null (only 64-bit x86_64/aarch64/riscv64/
#         powerpc64/loongarch64/sparc64 and 32-bit x86/arm/riscv32/powerpc/
#         sparc have one).
#       - "fuzz: a crafted ELF image is refused or repaired inside its own
#         bytes", "fuzz: a second pass over a crafted image settles where the
#         first one did", and "an ELF image of the other class or byte order is
#         refused before any walk": non-Linux target.
#     Host uname stands for the test target (glibc hosts retarget to musl on
#     the host CPU). Both probes err conservative. RELATIVE matches
#     relative_reloc_type in src/utils/dynlib.zig (checked by
#     scripts/check_test_skips.py); phoff covers only the six 64-bit CPUs.
#
# Assumes default mss-version "9"; keep in sync with SkipZigTest sites.
# No pipefail: invoked via `sh` (dash rejects pipefail).

set -eu
# Run from the tree root (like package_release.sh and check_all_versions.sh):
# the build.zig.zon and test_media/ paths below are root-relative; from
# scripts/, --version failed with a sed error and the soundfont probe looked
# in the wrong directory.
cd "$(dirname "$0")/.." || exit 1
# Pin collation and timezone for this process and its children (as
# package_release.sh and the Makefile do): callers grep the notes (Makefile
# FILTER=..., CI), so the host locale must not change which print.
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

# Parsed before any probe, so answers do not depend on fixtures and a
# mistyped argument is a usage error, not a run that prints the notes.
# -h/--help wins from any position, even after a stray token (as in the C
# harnesses' test_utils.h), so it is scanned first. --version works only as
# the sole argument; anything beside it is a bad invocation.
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
printf '%s\n' "note: 'openLogFile exclusive refuses a link where the log name was absent' skipped: test target OS is Windows (symlink creation needs privileges there; its refusal runs on POSIX legs)"
printf '%s\n' "note: 'load refuses a path whose final component is a symlink' skipped: test target OS is Windows (symlink creation needs privileges there; its refusal runs on POSIX legs)"
printf '%s\n' "note: 'writeWholeFile refuses a pre-planted symlink and leaves its target intact' skipped: test target OS is Windows (symlink creation needs privileges there; its refusal runs on POSIX legs)"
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
# powerpc) and sparc. Deliberately wider than the phoff list below: a
# 32-bit arch with a named relocation runs the RELATIVE tests but skips
# the phoff overflow test. check_test_skips.py fails if the two lists
# drift apart.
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
