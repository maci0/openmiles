#!/usr/bin/env bash
# Package the built Windows DLL into the release archive.
#
#   Usage: scripts/package_release.sh <output.zip> [<sha256sums>]
#
# Reads zig-out/bin/mss32.dll (build it first with
# `zig build -Dtarget=x86-windows -Doptimize=ReleaseFast`).
#
# The optional second argument receives a SHA256SUMS of every archive entry, in
# archive order, and nothing else (written from the same list, since a name the
# archive lacks fails `sha256sum -c`). Those digests cover the files inside the
# zip, so the archive's own digest is always written beside it as
# <output.zip>.sha256, and the release publishes it next to the zip.
#
# Identical inputs give a byte-identical archive: entries are staged in the
# explicit order below, not glob order; every entry gets one mtime
# (SOURCE_DATE_EPOCH, default the HEAD commit time) and one mode; `zip -X` omits
# the uid/gid and extended-timestamp fields that record the host. GNU and BSD
# digest and timestamp tools (`shasum`, `touch` without `-d`) give the same
# bytes.
#
# Generate BUILDINFO.txt with the shipped DLL's compiler, target and optimize
# mode for rebuilds. Use build.zig.zon and the epoch instead of host data
# to keep it reproducible.
#
# Before staging, the DLL must be the 32-bit PE the x86-windows ReleaseFast
# cross-compile produces: any build can leave a file at zig-out/bin/mss32.dll.
#
# Exit status: 0 archive written, 1 packaging failed, 2 bad invocation.
# Bash for packaging: `set -o pipefail` and arrays are bashisms, and under
# dash/sh (how print_test_skips.sh is called) the `set` line died without
# naming the shell. This guard uses syntax every sh parses, and sits after
# the POSIX-only --help/--version answers below so those work under sh too
# (`sh scripts/package_release.sh --help`).
set -eu
cd "$(dirname "$0")/.." || exit 1

usage() {
  # Callers run this under `set +e` and exit 1 on failure: `usage || exit 1`
  # would disable errexit inside (SC2310) and mask a failed write, which
  # must never read as the declared 0 or 2.
  printf '%s\n' 'Usage: scripts/package_release.sh <output.zip> [<sha256sums>]' \
    '' \
    'Packages zig-out/bin/mss32.dll and its licence and attribution files into' \
    '<release>.zip, stamped with SOURCE_DATE_EPOCH so the bytes are reproducible.' \
    '' \
    'The DLL is refused unless it is the 32-bit PE image the x86-windows' \
    'ReleaseFast cross-compile produces, so a Debug build, a build for another' \
    'target, or a leftover from an earlier run is not published as a win32 release.' \
    '' \
    'Writes <output.zip>.sha256 beside the archive on every run: the digests of' \
    'the entries inside the zip say nothing about the bytes of the zip, and the' \
    'archive is the artifact a consumer downloads.' \
    '' \
    'Arguments:' \
    '  <output.zip>    archive to write, replaced if it exists' \
    '  [<sha256sums>]  optional SHA256SUMS listing every archive entry, in' \
    '                  archive order' \
    '' \
    'Writes:' \
    '  <output.zip>.sha256  SHA-256 of the archive, naming it by base name so' \
    '                       sha256sum -c runs in the download directory' \
    '' \
    'Archive contents:' \
    '  BUILDINFO.txt is generated, not copied: it records the Zig version, target' \
    '  and optimize mode the shipped DLL was built with, read from build.zig.zon,' \
    '  so the archive carries what a rebuild needs. Everything else is a file from' \
    '  the tree, staged in the order the script lists.' \
    '' \
    'Options:' \
    '  -h, --help  show this help' \
    "  --version   show this script's version" \
    '' \
    'Environment:' \
    '  SOURCE_DATE_EPOCH  mtime stamped on every archive entry, as a Unix epoch.' \
    '                     Defaults to the HEAD commit time when unset; set it to' \
    '                     reproduce an archive from a tree that is not a git' \
    '                     checkout. Set but empty is refused (as in the Makefile):' \
    '                     unset it to use the HEAD commit time. Must be an' \
    '                     integer in 315532800..4354819198 (1980-01-01..2107-12-31):' \
    '                     a zip entry cannot record anything outside that, and an' \
    '                     older value would be clamped to 1980-01-01.' \
    '' \
    'Exit status: 0 archive written, 1 packaging failed, 2 bad invocation.'
}

# Positionals only. A leading-dash argument before "--" is a mistyped flag, not
# a file name (passed through it would create a file named after it or fail
# inside dirname), so it is a usage error naming the mistake. -h/--help and
# --version work only as the sole argument; beside a file name they are a
# bad invocation, as in the Python gates.
if [ "$#" -eq 1 ] && { [ "${1}" = "-h" ] || [ "${1}" = "--help" ]; }; then
  set +e
  usage
  rc=$?
  set -e
  [ "${rc}" -eq 0 ] || exit 1
  exit 0
fi
if [ "$#" -eq 1 ] && [ "${1}" = "--version" ]; then
  # The project version, from build.zig.zon as on the scripts/*.py gates.
  v=$(sed -n 's/^[[:space:]]*\.version[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' build.zig.zon) || exit 1
  printf '%s %s\n' "${0##*/}" "${v}" || exit 1
  exit 0
fi
if [ -z "${BASH_VERSION:-}" ]; then
  echo "error: run as ./scripts/package_release.sh (bash), not via sh" >&2 || exit 1
  set +e
  usage >&2
  rc=$?
  set -e
  [ "${rc}" -eq 0 ] || exit 1
  exit 2
fi
set -euo pipefail
# After "--" every argument is a file name, even with a leading '-'
# (`package_release.sh -- -weird.zip` archives to -weird.zip). "$@" is rebuilt
# from the positionals for the count checks and OUT/SUMS.
positional=()
seen_dashdash=""
for arg in "$@"; do
  if [ -n "${seen_dashdash}" ]; then
    positional+=("${arg}")
    continue
  fi
  case "${arg}" in
    --) seen_dashdash=1 ;;
    --version)
      printf '%s: --version takes no other arguments\n' "${0##*/}" >&2 || exit 1
      set +e
      usage >&2
      rc=$?
      set -e
      [ "${rc}" -eq 0 ] || exit 1
      exit 2
      ;;
    -h | --help)
      printf '%s: --help takes no other arguments\n' "${0##*/}" >&2 || exit 1
      set +e
      usage >&2
      rc=$?
      set -e
      [ "${rc}" -eq 0 ] || exit 1
      exit 2
      ;;
    -?*)
      printf '%s: unknown option: %s\n' "${0##*/}" "${arg}" >&2 || exit 1
      set +e
      usage >&2
      rc=$?
      set -e
      [ "${rc}" -eq 0 ] || exit 1
      exit 2
      ;;
    *) positional+=("${arg}") ;;
  esac
done
if [ "${#positional[@]}" -gt 0 ]; then
  set -- "${positional[@]}"
else
  set --
fi

if [ "$#" -eq 0 ]; then
  printf '%s: missing <output.zip>\n' "${0##*/}" >&2 || exit 1
  set +e
  usage >&2
  rc=$?
  set -e
  [ "${rc}" -eq 0 ] || exit 1
  exit 2
fi

if [ "$#" -gt 2 ]; then
  printf '%s: expected at most 2 arguments, got %s\n' "${0##*/}" "$#" >&2 || exit 1
  set +e
  usage >&2
  rc=$?
  set -e
  [ "${rc}" -eq 0 ] || exit 1
  exit 2
fi

# Bounds are what a zip entry can record: the MS-DOS epoch (older values clamp
# to it) and the top of the 7-bit years-past-1980 field, 2107-12-31 23:59:58 at
# 2-second resolution. A later epoch is neither stored nor clamped: zip wraps
# the year, so 9999-12-31 reads back as 2064.
min_epoch=315532800   # 1980-01-01T00:00:00Z
max_epoch=4354819198  # 2107-12-31T23:59:58Z
# Set-but-empty is a misconfiguration, not "use the HEAD commit time", as
# the Makefile refuses it at parse time: SOURCE_DATE_EPOCH= would otherwise
# silently stamp a different time than the caller named. Only unset falls
# back, so the empty case is refused before the default below applies.
if [ "${SOURCE_DATE_EPOCH+x}" = x ] && [ -z "${SOURCE_DATE_EPOCH}" ]; then
  echo "error: SOURCE_DATE_EPOCH is set but empty; run without SOURCE_DATE_EPOCH= to use the HEAD commit time, or set it to a non-negative integer epoch" >&2
  exit 2
fi
epoch=${SOURCE_DATE_EPOCH:-$(env -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE -u GIT_OBJECT_DIRECTORY -u GIT_ALTERNATE_OBJECT_DIRECTORIES -u GIT_COMMON_DIR -u GIT_NAMESPACE -u GIT_CEILING_DIRECTORIES -u GIT_DISCOVERY_ACROSS_FILESYSTEM -u GIT_CONFIG -u GIT_CONFIG_COUNT -u GIT_CONFIG_PARAMETERS -u GIT_CONFIG_GLOBAL -u GIT_CONFIG_SYSTEM -u GIT_CONFIG_LOCAL -u GIT_CONFIG_NOSYSTEM -u GIT_TRACE -u GIT_TRACE2 -u GIT_TRACE2_EVENT -u GIT_TRACE2_PERF -u GIT_TRACE_PERFORMANCE -u GIT_TRACE_SETUP -u GIT_TRACE_PACK_ACCESS git log -1 --format=%ct 2>/dev/null || true)}
if [ -z "${epoch}" ]; then
  echo "error: no commit time available; set SOURCE_DATE_EPOCH" >&2
  exit 1
fi
# Validated here: touch -d "@<n>" reports a bad value only as "invalid date",
# without naming the variable, and a pre-1980 integer stamps fine but zip
# clamps it.
case ${epoch} in
  *[!0-9]*)
    echo "error: SOURCE_DATE_EPOCH='${epoch}' is not a non-negative integer" >&2
    echo "  expected seconds since the Unix epoch, e.g. SOURCE_DATE_EPOCH=1750000000" >&2
    exit 2
    ;;
  *) ;;
esac
if [ "${#epoch}" -gt 12 ] || [ "$((10#${epoch}))" -lt "${min_epoch}" ] || [ "$((10#${epoch}))" -gt "${max_epoch}" ]; then
  echo "error: SOURCE_DATE_EPOCH=${epoch} is outside ${min_epoch}..${max_epoch} (1980-01-01..2107-12-31)" >&2
  echo "  a zip entry cannot record it: older stamps are clamped to 1980-01-01" >&2
  echo "  and a later one wraps to a year between 1980 and 2064" >&2
  exit 2
fi

# zip stores mtimes as MS-DOS *local* time, so the host timezone reaches the
# bytes (TZ=UTC and TZ=Asia/Tokyo give different zips). Pin it, and collation,
# for this process and its children.
export TZ=UTC
export LC_ALL=C
# Info-ZIP reads $ZIPOPT (and $ZIP for the archive path) on every run: e.g.
# ZIPOPT=-0 changes compression, and one conflicting with -9 makes zip exit 16.
# Unset these so the host env cannot change the bytes or fail the run.
unset ZIPOPT ZIP
# TAR_OPTIONS steers tar before the command line (e.g. --absolute-names)
# and GZIP/XZ_DEFAULTS/XZ_OPT steer its gzip/xz children, as in the
# Makefile/CI extraction sets. ZIG_GLOBAL_CACHE_DIR /
# ZIG_LOCAL_CACHE_DIR would silently reuse objects built under another
# zig or path, and ZIG_LIB_DIR / ZIG_LIBC would substitute the stdlib or
# libc the pinned `zig version` cannot see. The packager asserts the zig
# pin itself, so drop the ambient overrides a host could use to bypass it.
unset TAR_OPTIONS GZIP XZ_DEFAULTS XZ_OPT ZIG_GLOBAL_CACHE_DIR ZIG_LOCAL_CACHE_DIR ZIG_LOCAL_PKG_DIR ZIG_LIB_DIR ZIG_LIBC
# Ambient C-steering variables reach `zig cc` (CPATH/C_INCLUDE_PATH add
# include dirs, LIBRARY_PATH lib dirs, CFLAGS-family flags) and can change
# what the shipped DLL compiles against; the Makefile unexports them and
# gate_common drops them for gate subprocesses, so drop them here too.
# ZIPOPT/ZIP are named again on this line because the drift check holds
# this C-steering line to the canonical set; the early unset above stays
# so the version probes under it read a clean zip environment too.
unset CFLAGS CPPFLAGS LDFLAGS CC CXX CPATH C_INCLUDE_PATH CPLUS_INCLUDE_PATH OBJC_INCLUDE_PATH LIBRARY_PATH NIX_CFLAGS_COMPILE NIX_CFLAGS_LINK NIX_LDFLAGS SOURCE_DATE_EPOCH_LOCAL PKG_CONFIG PKG_CONFIG_PATH PKG_CONFIG_LIBDIR PKG_CONFIG_SYSTEM_LIBRARY_PATH PKG_CONFIG_SYSTEM_INCLUDE_PATH PKG_CONFIG_ALLOW_SYSTEM_CFLAGS PKG_CONFIG_ALLOW_SYSTEM_LIBS PYTHONPATH PYTHONHOME PYTHONSTARTUP PYTHONEXECUTABLE BUILD_PATH_PREFIX_MAP ZERO_AR_DATE TAR_OPTIONS GZIP XZ_DEFAULTS XZ_OPT SHELLCHECK_OPTS ZIPOPT ZIP
# Ambient git config/trace steering: GIT_CONFIG_* injects arbitrary config
# (`core.fsmonitor` runs on `git status`) and GIT_TRACE* writes trace to an
# attacker path; drop both families before any git the packager runs.
for _omv in $(compgen -e GIT_CONFIG_ 2>/dev/null; compgen -e GIT_TRACE 2>/dev/null); do unset "${_omv}" || exit 1; done; unset _omv

command -v zip >/dev/null 2>&1 || {
  echo "error: zip not found on PATH (needed to build the release archive)" >&2
  exit 1
}

# The zip version is part of reproducibility: another Info-ZIP build can
# compress the same entries differently, failing the repackaging check on the
# tool, not the tree. The pin is Makefile ZIP_VERSION (read, not repeated;
# `make check-pins` holds it). `zip -v` prints "This is Zip 3.0 (July 5th
# 2008)...": the version is the field after "Zip".
zip_version=$(sed -n 's/^ZIP_VERSION := //p' Makefile)
[ -n "${zip_version}" ] || { echo "error: no ZIP_VERSION in the Makefile" >&2; exit 1; }
zip_v=$(zip -v 2>/dev/null)
have_zip=$(printf '%s\n' "${zip_v}" | sed -n 's/^This is Zip \([^ ]*\).*/\1/p' | head -n 1)
[ -n "${have_zip}" ] || { echo "error: could not read zip version from 'zip -v'" >&2; exit 1; }
[ "${have_zip}" = "${zip_version}" ] || {
  echo "error: zip ${zip_version} required, found ${have_zip} (see ZIP_VERSION in the Makefile)" >&2
  exit 1
}

# BUILDINFO.txt names the pinned zig as the DLL's compiler, so assert the pin
# like zip's; otherwise a DLL from another zig (or a host with none) ships a
# buildinfo naming a toolchain that never touched it.
command -v zig >/dev/null 2>&1 || {
  echo "error: zig not found on PATH (needed to record the compiler in BUILDINFO.txt)" >&2
  exit 1
}
want_zig=$(sed -n 's/^[[:space:]]*\.minimum_zig_version[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' build.zig.zon)
[ -n "${want_zig}" ] || { echo "error: no .minimum_zig_version in build.zig.zon" >&2; exit 1; }
have_zig=$(zig version)
[ "${have_zig}" = "${want_zig}" ] || {
  echo "error: zig ${want_zig} required, found ${have_zig} (see .minimum_zig_version in build.zig.zon)" >&2
  exit 1
}

# Digests: GNU `sha256sum` or BSD/macOS `shasum -a 256`, both writing the
# "<digest>  <name>" line `sha256sum -c` reads. Probe the tool, not the OS.
if command -v sha256sum >/dev/null 2>&1; then
  sha256() { sha256sum "$@"; }
elif command -v shasum >/dev/null 2>&1; then
  sha256() { shasum -a 256 "$@"; }
else
  echo "error: neither sha256sum nor shasum found on PATH (needed for the checksums file)" >&2
  exit 1
fi

command -v od >/dev/null 2>&1 || {
  echo "error: od not found on PATH (needed to check that the DLL is a 32-bit PE)" >&2
  exit 1
}
command -v dd >/dev/null 2>&1 || {
  echo "error: dd not found on PATH (needed to check that the DLL is a 32-bit PE)" >&2
  exit 1
}

# PE field reads: hex bytes at a byte offset, for require_i386_pe below.
# `od -j`/`-N` are GNU-only (BSD/macOS od has neither flag; its -j names a
# label skip in blocks), so skip and count with `dd` instead, which every
# BSD and GNU userland has, and dump the few bytes with plain `od -An -tx1`.
# The caller's `|| return 1` would disable errexit for the whole function
# body (SC2310), so failures are named here instead: a failed dd/od prints
# nothing of the right width and the caller rejects it on length/value.
pe_read() {
  # Command substitution disables errexit inside the function (SC2311), so
  # the dd|od pipeline needs pipefail here to surface a failed dd at all;
  # without it only od's status reaches the `|| return 1`.
  set -o pipefail
  local off=${1} count=${2} f=${3} raw
  raw=$(dd if="${f}" bs=1 skip="${off}" count="${count}" 2>/dev/null |
    od -An -tx1 2>/dev/null)
  printf '%s' "${raw//[[:space:]]/}"
}

# Timestamps: GNU `touch -d @epoch`; BSD touch takes only `-t`, with the epoch
# read by `date -d @` (GNU) or `date -r` (BSD). GNU first: GNU `date -r` names
# a file, so a cwd file spelled like the epoch would stamp that file's mtime
# instead. Same instant either way, TZ is UTC.
#
# The stamp uses a four-digit [[CC]YY] year: with two digits, `date -u -r
# 4354819198 +%y` gives 07 and `touch -t 0712312359.58` stamps 1999, so epochs
# past 2068 would differ between the BSD and GNU paths.
stamp_mtime() {
  local file=${1} stamp
  if touch -d "@${epoch}" "${file}" 2>/dev/null; then return 0; fi
  stamp=$(date -u -d "@${epoch}" +%Y%m%d%H%M.%S 2>/dev/null) ||
    stamp=$(date -u -r "${epoch}" +%Y%m%d%H%M.%S 2>/dev/null) || {
      echo "error: cannot read SOURCE_DATE_EPOCH=${epoch} as a date (need 'date -r' or 'date -d @')" >&2
      return 1
    }
  touch -t "${stamp}" "${file}"
}

OUT=${1}
SUMS=${2:-}

# The archive directory must already exist; checked before staging so the error
# names the argument (cd under `set -e` would not) and a typo'd path leaves no
# checksums file for an archive never produced. The checksums directory is
# created below, so `release/SHA256SUMS` works on a fresh checkout (the release
# workflow relies on it). Exit 1, not 2: the invocation was well formed.
if [ ! -d "$(dirname -- "${OUT}")" ]; then
  echo "error: output archive directory does not exist: $(dirname -- "${OUT}")" >&2
  echo "  create it, or pass a path under an existing directory" >&2
  exit 1
fi

# Info-ZIP appends ".zip" to a target lacking it (case-sensitively: out.ZIP
# gets a second suffix), so the archive would land at an unnamed path and the
# digest below would hash a missing file. Refuse such names here, before
# staging, the checksums file, or the `rm -f` below can destroy an existing
# file at that path for an archive that will never be produced.
case "$(basename -- "${OUT}")" in
  *.zip) ;;
  *)
    echo "error: output archive must end in .zip: ${OUT}" >&2
    echo "  zip appends .zip to a name without it; rename the output, e.g. ${OUT}.zip" >&2
    exit 2
    ;;
esac

# archive entry name : path in the build tree, in the order they go into the zip
entries=(
  "mss32.dll:zig-out/bin/mss32.dll"
  # The header consumers compile against; without it new code needs the source
  # tree to call the DLL.
  "mss.h:zig-out/include/mss.h"
  "LICENSE:LICENSE"
  "README.md:README.md"
  "CHANGELOG.md:CHANGELOG.md"
  # The security contact for reporting DLL problems; the shipped README links
  # it.
  "SECURITY.md:SECURITY.md"
  # Contributor setup: the README links it twice, and links must not 404 in an
  # unpacked archive.
  "CONTRIBUTING.md:CONTRIBUTING.md"
  # The vendored headers, attribution and reviewed digests, redistributed
  # under their own terms at the paths the README links (a flat VENDORED.md
  # would break those links).
  #
  # The headers ship because deps/SHA256SUMS and SBOM.cdx.json record their
  # digests: without them `sha256sum -c deps/SHA256SUMS` fails on unpack and
  # the consumer cannot obtain the bytes README.md pins.
  # `make check-release-archive` fails when a vendored header is missing.
  "deps/README.md:deps/README.md"
  "deps/SHA256SUMS:deps/SHA256SUMS"
  "deps/miniaudio.h:deps/miniaudio.h"
  "deps/tml.h:deps/tml.h"
  "deps/tsf.h:deps/tsf.h"
  "deps/tsf_tml.h:deps/tsf_tml.h"
  "deps/windows_stub.h:deps/windows_stub.h"
  # The docs the shipped README links: API status matrix, support and version
  # tables, plugin coverage list, threat model, and the logos on its first
  # line (the light/dark picture pair, plus the plain logo for readers
  # without prefers-color-scheme support).
  "docs/logo.svg:docs/logo.svg"
  "docs/logo-light.svg:docs/logo-light.svg"
  "docs/logo-dark.svg:docs/logo-dark.svg"
  "docs/API_STATUS.md:docs/API_STATUS.md"
  "docs/MSS_API_MATRIX.md:docs/MSS_API_MATRIX.md"
  "docs/MSS_PLUGINS.md:docs/MSS_PLUGINS.md"
  "docs/MSS_VERSION_HISTORY.md:docs/MSS_VERSION_HISTORY.md"
  "docs/THREAT_MODEL.md:docs/THREAT_MODEL.md"
  # The CycloneDX inventory of third-party code in the DLL, for consumers and
  # vulnerability scanners. Generated from the deps/README.md records and
  # checked by `make check-sbom`.
  "SBOM.cdx.json:SBOM.cdx.json"
)
for e in "${entries[@]}"; do
  src=${e#*:}
  if [ ! -f "${src}" ]; then
    here=$(pwd)
    echo "error: ${src} not found in ${here}" >&2
    if [ "${src}" = "zig-out/bin/mss32.dll" ]; then
      echo "  run: zig build -Dtarget=x86-windows -Doptimize=ReleaseFast" >&2
    fi
    exit 1
  fi
done

# The 32-bit PE check from the header: a plain `zig build` on Windows, a Debug
# or ReleaseSafe build, or another target also leave zig-out/bin/mss32.dll.
# release.yml checks with objdump; the README documents this script as the
# local path, so it checks too.
#
# Checked byte fields (pe_read above), not `file` (output varies by locale
# and version); multi-byte fields are assembled from hex by hand so
# big-endian hosts read the same values.
require_i386_pe() {
  local f=${1} size sig lfanew_hex off pe machine opt_magic chars_hex chars bit dbg_rva_hex dbg_sz_hex dbg_rva dbg_sz nsec_hex optsz_hex nsec optsz dbg_off i sbase va_hex vs_hex rp_hex va vs rp typ_hex typ
  size=$(wc -c < "${f}")
  # DOS stub, then the little-endian 4-byte offset of the PE header at 0x3c.
  # Each od read is its own assignment so a failed read is not masked by the
  # whitespace strip after it.
  sig=$(pe_read 0 2 "${f}")
  if [ "${sig}" != "4d5a" ]; then
    echo "error: ${f} is not a PE image (no MZ signature at offset 0)" >&2
    return 1
  fi
  lfanew_hex=$(pe_read 60 4 "${f}")
  if [ "${#lfanew_hex}" -ne 8 ]; then
    echo "error: ${f} is ${size} bytes, too short to hold a PE header" >&2
    return 1
  fi
  off=$((16#${lfanew_hex:6:2} * 16777216 + 16#${lfanew_hex:4:2} * 65536 +
    16#${lfanew_hex:2:2} * 256 + 16#${lfanew_hex:0:2}))
  if [ "${off}" -le 0 ] || [ $((off + 6)) -gt "${size}" ]; then
    echo "error: ${f} has no PE header where its own header points (offset ${off})" >&2
    return 1
  fi
  pe=$(pe_read "${off}" 4 "${f}")
  if [ "${pe}" != "50450000" ]; then
    echo "error: ${f} has no PE signature at offset ${off}" >&2
    return 1
  fi
  # IMAGE_FILE_MACHINE_I386, 0x014c, little-endian on disk.
  machine=$(pe_read $((off + 4)) 2 "${f}")
  if [ "${machine}" != "4c01" ]; then
    echo "error: ${f} is a PE image but not 32-bit x86 (machine 0x${machine})" >&2
    return 1
  fi
  # A 32-bit optional header is PE32 (magic 0x010b, on disk 0b01);
  # DllCharacteristics is 70 bytes into it. LLD sets DYNAMIC_BASE (0x0040,
  # ASLR) and NX_COMPAT (0x0100, DEP) by default and the release workflow
  # asserts both with objdump; assert them here too so a linker bump that drops
  # them cannot ship through the local path.
  opt_magic=$(pe_read $((off + 24)) 2 "${f}")
  if [ "${opt_magic}" != "0b01" ]; then
    echo "error: ${f} is not a PE32 image (optional-header magic 0x${opt_magic})" >&2
    return 1
  fi
  chars_hex=$(pe_read $((off + 24 + 70)) 2 "${f}")
  if [ "${#chars_hex}" -ne 4 ]; then
    echo "error: ${f} is ${size} bytes, too short to hold DllCharacteristics" >&2
    return 1
  fi
  chars=$((16#${chars_hex:2:2} * 256 + 16#${chars_hex:0:2}))
  # The CodeView/PDB pointer .strip removes lives in the Debug Directory
  # (data-directory entry 6, optional-header offset 96 + 6*8 = 144 for PE32).
  # Zig/LLD still emit entry 6 when stripped, pointing at a .buildid record
  # (28 bytes, zero except the content-hash timestamp) with no CodeView record
  # (type 2) and no PDB path. So read the record and reject a CodeView type
  # instead of requiring a zero entry, which the shipped DLL never has.
  dbg_rva_hex=$(pe_read $((off + 24 + 144)) 4 "${f}")
  dbg_sz_hex=$(pe_read $((off + 24 + 148)) 4 "${f}")
  if [ "${#dbg_rva_hex}" -ne 8 ] || [ "${#dbg_sz_hex}" -ne 8 ]; then
    echo "error: ${f} is ${size} bytes, too short to hold the Debug Directory" >&2
    return 1
  fi
  dbg_rva=$((16#${dbg_rva_hex:6:2} * 16777216 + 16#${dbg_rva_hex:4:2} * 65536 + 16#${dbg_rva_hex:2:2} * 256 + 16#${dbg_rva_hex:0:2}))
  dbg_sz=$((16#${dbg_sz_hex:6:2} * 16777216 + 16#${dbg_sz_hex:4:2} * 65536 + 16#${dbg_sz_hex:2:2} * 256 + 16#${dbg_sz_hex:0:2}))
  # A Debug build emits no Debug Directory at all (size 0, verified:
  # ReleaseFast/ReleaseSafe carry the 28-byte .buildid record, Debug none),
  # so size 0 here means the DLL was not built in a shipped mode, however
  # stripped. Refuse it instead of stamping BUILDINFO.txt "ReleaseFast"
  # over Debug bytes.
  if [ "${dbg_sz}" -eq 0 ]; then
    echo "error: ${f} has no Debug Directory; not a shipped-mode (ReleaseFast) build" >&2
    return 1
  fi
  if [ "${dbg_sz}" -ne 0 ]; then
    if [ "${dbg_sz}" -lt 28 ] || [ $((dbg_rva + dbg_sz)) -le "${dbg_rva}" ]; then
      echo "error: ${f} has a malformed Debug Directory (RVA ${dbg_rva} size ${dbg_sz})" >&2
      return 1
    fi
    # Map the RVA through the section table (after the optional header) to
    # the record on disk; IMAGE_DEBUG_TYPE_CODEVIEW = 2 is at byte 12 of the
    # 28-byte IMAGE_DEBUG_DIRECTORY.
    nsec_hex=$(pe_read $((off + 6)) 2 "${f}")
    optsz_hex=$(pe_read $((off + 20)) 2 "${f}")
    if [ "${#nsec_hex}" -ne 4 ] || [ "${#optsz_hex}" -ne 4 ]; then
      echo "error: ${f} has a malformed PE header (section count)" >&2
      return 1
    fi
    nsec=$((16#${nsec_hex:2:2} * 256 + 16#${nsec_hex:0:2}))
    optsz=$((16#${optsz_hex:2:2} * 256 + 16#${optsz_hex:0:2}))
    dbg_off=-1
    i=0
    while [ "${i}" -lt "${nsec}" ]; do
      sbase=$((off + 24 + optsz + i * 40))
      va_hex=$(pe_read $((sbase + 12)) 4 "${f}")
      vs_hex=$(pe_read $((sbase + 8)) 4 "${f}")
      rp_hex=$(pe_read $((sbase + 20)) 4 "${f}")
      if [ "${#va_hex}" -ne 8 ] || [ "${#vs_hex}" -ne 8 ] || [ "${#rp_hex}" -ne 8 ]; then
        echo "error: ${f} has a malformed section table" >&2
        return 1
      fi
      va=$((16#${va_hex:6:2} * 16777216 + 16#${va_hex:4:2} * 65536 + 16#${va_hex:2:2} * 256 + 16#${va_hex:0:2}))
      vs=$((16#${vs_hex:6:2} * 16777216 + 16#${vs_hex:4:2} * 65536 + 16#${vs_hex:2:2} * 256 + 16#${vs_hex:0:2}))
      rp=$((16#${rp_hex:6:2} * 16777216 + 16#${rp_hex:4:2} * 65536 + 16#${rp_hex:2:2} * 256 + 16#${rp_hex:0:2}))
      if [ "${dbg_rva}" -ge "${va}" ] && [ "${dbg_rva}" -lt $((va + vs)) ]; then
        dbg_off=$((rp + dbg_rva - va))
        break
      fi
      i=$((i + 1))
    done
    if [ "${dbg_off}" -lt 0 ]; then
      echo "error: ${f} Debug Directory RVA ${dbg_rva} maps to no section" >&2
      return 1
    fi
    typ_hex=$(pe_read $((dbg_off + 12)) 4 "${f}")
    if [ "${#typ_hex}" -ne 8 ]; then
      echo "error: ${f} has a malformed Debug Directory record" >&2
      return 1
    fi
    typ=$((16#${typ_hex:6:2} * 16777216 + 16#${typ_hex:4:2} * 65536 + 16#${typ_hex:2:2} * 256 + 16#${typ_hex:0:2}))
    if [ "${typ}" -eq 2 ]; then
      echo "error: ${f} is not stripped (Debug Directory carries a CodeView record)" >&2
      return 1
    fi
  fi
  # ReleaseSafe carries the same 28-byte .buildid record as ReleaseFast, so
  # the Debug Directory cannot tell them apart (verified on zig 0.17.1).
  # Its safety checks do: the std panic strings for bounds and integer
  # checks are present in the ReleaseSafe image and absent in ReleaseFast.
  # Refuse a safety-checked image instead of stamping BUILDINFO.txt
  # "ReleaseFast" over ReleaseSafe bytes, whose import library is identical
  # and so cannot catch the substitution either.
  if LC_ALL=C grep -a -q 'index out of bounds' "${f}"; then
    echo "error: ${f} carries safety-check panic strings; not a ReleaseFast build" >&2
    return 1
  fi
  for bit in 64 256; do   # DYNAMIC_BASE, NX_COMPAT
    if [ $((chars & bit)) -eq 0 ]; then
      printf 'error: %s DllCharacteristics %#06x is missing bit %#x (DYNAMIC_BASE/NX_COMPAT)\n' "${f}" "${chars}" "${bit}" >&2
      return 1
    fi
  done
  # GUARD_CF (0x4000): Zig 0.17.1 cannot enable Control Flow Guard, so the
  # bit must be clear; a toolchain bump that sets it fails here for review.
  # Matches the release workflow's smoke step; see build.zig.
  if [ $((chars & 16384)) -ne 0 ]; then
    printf 'error: %s DllCharacteristics %#06x has GUARD_CF set; Zig 0.17.1 cannot enable it, so this is unexpected\n' "${f}" "${chars}" >&2
    return 1
  fi
}
# Not in a `!` condition, which would disable errexit inside the function and
# mask a failed read as a wrong value.
set +e
require_i386_pe zig-out/bin/mss32.dll
pe_rc=$?
set -e
if [ "${pe_rc}" -ne 0 ]; then
  echo "  run: zig build -Dtarget=x86-windows -Doptimize=ReleaseFast" >&2
  exit 1
fi

# Every entry shares `epoch`, validated before any file check so a bad
# SOURCE_DATE_EPOCH fails as a usage error, not a missing DLL.

mkdir -p zig-out
stage=$(mktemp -d zig-out/package-stage.XXXXXX) || exit 1
trap 'rm -rf "$stage"' EXIT

names=()
for e in "${entries[@]}"; do
  name=${e%%:*}
  # Names may carry a directory (deps/, docs/); for flat names this is the
  # staging root, a no-op.
  mkdir -p "$(dirname "${stage}/${name}")"
  cp "${e#*:}" "${stage}/${name}"
  # zip records the mode (build outputs are usually 0755, checked-in files
  # 0644), so every entry gets one mode.
  chmod 0644 "${stage}/${name}"
  stamp_mtime "${stage}/${name}"
  names+=("${name}")
done
# zip stores only the named files, but staging directories get the same epoch
# and one mode anyway, so a future `zip -r` or a listing carries no host clock
# or umask.
stage_dirs=$(find "${stage}" -type d)
while IFS= read -r d; do
  chmod 0755 "${d}"
  stamp_mtime "${d}"
done <<EOF_DIRS
${stage_dirs}
EOF_DIRS

# The build environment: SBOM.cdx.json and deps/SHA256SUMS do not name the
# compiler, so without this a zip-only consumer cannot rebuild. Fields come
# from the tree or caller-set variables, never the host, so the file is
# reproducible.
#
# The zig version is the build.zig.zon pin, which the release workflow installs
# and `make check-toolchain` requires.
pkg_version=$(sed -n 's/^[[:space:]]*\.version[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' build.zig.zon)
pkg_zig=$(sed -n 's/^[[:space:]]*\.minimum_zig_version[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' build.zig.zon)
# A buildinfo naming no version records an unidentifiable build; fail before
# writing the archive.
if [ -z "${pkg_version}" ] || [ -z "${pkg_zig}" ]; then
  echo "error: no .version or .minimum_zig_version in build.zig.zon; cannot record the build environment" >&2
  exit 1
fi
# Heredoc, quoted: the expansion has to be the shell's, not the values' own,
# and the unquoted form would let a backtick or $ in a version string run.
# Target and optimize mode are what require_i386_pe proved, so stated, not
# parsed from the PE header. The import library is not shipped, so record
# its digest from the built zig-out copy: a rebuild must match both images.
# The staged DLL digest is of the exact bytes in the archive.
dll_digest=$(sha256 zig-out/bin/mss32.dll)
dll_digest=${dll_digest%% *}
if [ -f zig-out/lib/mss32.lib ]; then
  importlib_digest=$(sha256 zig-out/lib/mss32.lib)
  importlib_digest=${importlib_digest%% *}
else
  echo "error: zig-out/lib/mss32.lib not found; run: zig build -Dtarget=x86-windows -Doptimize=ReleaseFast" >&2
  exit 1
fi
cat >"${stage}/BUILDINFO.txt" <<EOF
openmiles ${pkg_version} release build information

package:     openmiles ${pkg_version}
compiler:    zig ${pkg_zig} (pinned in build.zig.zon)
target:      x86-windows
optimize:    ReleaseFast
archiver:    zip ${zip_version} (pinned in Makefile ZIP_VERSION)
source date: ${epoch} (UTC)
mss32.dll sha256:
  ${dll_digest}
mss32.lib sha256 (import library, not shipped):
  ${importlib_digest}

Rebuild the DLL with zig ${pkg_zig}:

    zig build -Dtarget=x86-windows -Doptimize=ReleaseFast

The release workflow proves that command reproduces these bytes: the tree is
built again under a different absolute path, timezone and locale, and the two
images are compared byte for byte. The archive is stamped with the source date
above, so unzipping and rezipping it in the entry order recorded by
SHA256SUMS reproduces this file too.
EOF
# Same mode and mtime normalization as the copied entries.
chmod 0644 "${stage}/BUILDINFO.txt"
stamp_mtime "${stage}/BUILDINFO.txt"
names+=("BUILDINFO.txt")

if [ -n "${SUMS}" ]; then
  mkdir -p "$(dirname -- "${SUMS}")"
  # Absolute before the cd below, which is relative to the staging directory.
  sums_dir=$(dirname -- "${SUMS}")
  sums_abs_dir=$(cd "${sums_dir}" && pwd)
  sums_base=$(basename -- "${SUMS}")
  sums_abs="${sums_abs_dir}/${sums_base}"
  # Digests of the staged copies, which are byte-for-byte the archive entries.
  (cd "${stage}" && sha256 "${names[@]}" > "${sums_abs}")
  sums_count=$(wc -l < "${sums_abs}")
  echo "wrote ${sums_abs} (${sums_count} entries)"
fi

rm -f -- "${OUT}"
# -X: no extra file attributes. -9: max compression, deterministic for a given
# zlib. Entry order comes from ${names[@]}, not from a directory read.
out_dir=$(dirname -- "${OUT}")
out_abs_dir=$(cd "${out_dir}" && pwd)
out_base=$(basename -- "${OUT}")
out_abs="${out_abs_dir}/${out_base}"
(cd "${stage}" && zip -X -9 -q "${out_abs}" "${names[@]}")

# The archive's own digest, written on every run: SHA256SUMS covers only the
# entries *inside* the zip, and this is the only record of the downloaded
# bytes. It names the base name so `sha256sum -c` runs in the download
# directory.
(cd "$(dirname -- "${out_abs}")" && sha256 -- "$(basename -- "${out_abs}")" > "$(basename -- "${out_abs}").sha256")
echo "wrote ${out_abs}.sha256"

out_bytes=$(wc -c < "${out_abs}")
echo "wrote ${out_abs} (${out_bytes} bytes, epoch ${epoch})"
