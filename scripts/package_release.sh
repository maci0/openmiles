#!/usr/bin/env bash
# Package the built Windows DLL into the release archive.
#
#   Usage: scripts/package_release.sh <output.zip> [<sha256sums>]
#
# Reads zig-out/bin/mss32.dll (build it first with
# `zig build -Dtarget=x86-windows -Doptimize=ReleaseFast`).
#
# The second argument, when given, receives a SHA256SUMS listing every entry of
# the archive, in archive order, and nothing else: a checksum file naming files
# the archive does not contain fails `sha256sum -c` on the consumer side, so the
# two are written from the same list. Those digests are of the files inside the
# zip, so the archive's own digest is written beside it as <output.zip>.sha256
# on every run, and the release publishes it next to the zip.
#
# The archive is byte-identical for identical inputs: entries are staged in the
# explicit order below rather than the filesystem order of a glob, every entry
# takes one mtime (SOURCE_DATE_EPOCH, defaulting to the HEAD commit time) and
# one mode, and `zip -X` omits the uid/gid and extended-timestamp extra fields
# that would otherwise record the packaging host. The GNU and BSD spellings of
# the digests and of the timestamp are both handled, so a host that ships
# `shasum` and a `touch` without `-d` produces the same archive bytes.
#
# One entry is generated rather than copied: BUILDINFO.txt, recording the
# compiler, target and optimize mode the shipped DLL was built with, so the
# archive says how to rebuild itself. Its fields come from build.zig.zon and
# from the epoch above, never from the packaging host, so it does not disturb
# the reproducibility the rest of the script is built for.
#
# The DLL is checked to be the 32-bit PE image the x86-windows ReleaseFast
# cross-compile produces before anything is staged. `zig-out/bin/mss32.dll` is
# a path any build of this project can leave a file at, so the path alone does
# not say the bytes in it are the ones the archive is defined to carry.
#
# Exit status: 0 archive written, 1 packaging failed, 2 bad invocation.
# Bash, not sh: `set -o pipefail` and the arrays below are bashisms, and a
# dash/sh invocation (the shape print_test_skips.sh is called by) died on
# the `set` line with no hint which shell was wanted. Guard first, in
# syntax every sh parses, so the wrong shell gets the instruction instead.
[ -n "${BASH_VERSION:-}" ] || { echo "error: run as ./scripts/package_release.sh (bash), not via sh" >&2; exit 1; }
set -euo pipefail
cd "$(dirname "$0")/.." || exit 1

usage() {
  cat <<EOF
Usage: scripts/package_release.sh <output.zip> [<sha256sums>]

Packages zig-out/bin/mss32.dll and its licence and attribution files into
<release>.zip, stamped with SOURCE_DATE_EPOCH so the bytes are reproducible.

The DLL is refused unless it is the 32-bit PE image the x86-windows
ReleaseFast cross-compile produces, so a Debug build, a build for another
target, or a leftover from an earlier run is not published as a win32 release.

Writes <output.zip>.sha256 beside the archive on every run: the digests of
the entries inside the zip say nothing about the bytes of the zip, and the
archive is the artifact a consumer downloads.

Arguments:
  <output.zip>    archive to write, replaced if it exists
  [<sha256sums>]  optional SHA256SUMS listing every archive entry, in
                  archive order

Writes:
  <output.zip>.sha256  SHA-256 of the archive, naming it by base name so
                       sha256sum -c runs in the download directory

Archive contents:
  BUILDINFO.txt is generated, not copied: it records the Zig version, target
  and optimize mode the shipped DLL was built with, read from build.zig.zon,
  so the archive carries what a rebuild needs. Everything else is a file from
  the tree, staged in the order the script lists.

Options:
  -h, --help  show this help
  --version   show this script's version

Environment:
  SOURCE_DATE_EPOCH  mtime stamped on every archive entry, as a Unix epoch.
                     Defaults to the HEAD commit time; set it to reproduce an
                     archive from a tree that is not a git checkout. Must be an
                     integer in 315532800..4354819198 (1980-01-01..2107-12-31):
                     a zip entry cannot record anything outside that, and an
                     older value would be clamped to 1980-01-01.

Exit status: 0 archive written, 1 packaging failed, 2 bad invocation.
EOF
}

# This script takes positionals only. A leading dash is a mistyped flag, not a
# file name, and passing it through would create a file named after it (or
# fail deep inside dirname), so it is rejected as a usage error here where the
# message can name the mistake -- unless it follows "--", which ends option
# parsing. -h and --help are answered from any position,
# not just the first, so `package_release.sh out.zip --help` prints help
# instead of packaging with --help as the checksum path.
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
  # The project version, from build.zig.zon as on the scripts/*.py gates.
  v=$(sed -n 's/^[[:space:]]*\.version[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' build.zig.zon)
  printf '%s %s\n' "${0##*/}" "$v"
  exit 0
fi
# "--" ends option parsing: what follows is a file name even when it starts
# with '-', so `package_release.sh -- -weird.zip` archives to -weird.zip
# instead of rejecting it as a mistyped flag. Rebuild "$@" from the
# positionals so the count checks and OUT/SUMS below see only those.
positional=()
seen_dashdash=""
for arg in "$@"; do
  if [ -n "$seen_dashdash" ]; then
    positional+=("$arg")
    continue
  fi
  case "$arg" in
    --) seen_dashdash=1 ;;
    --version)
      printf '%s: --version takes no other arguments\n' "${0##*/}" >&2
      usage >&2
      exit 2
      ;;
    -?*)
      printf '%s: unknown option: %s\n' "${0##*/}" "$arg" >&2
      usage >&2
      exit 2
      ;;
    *) positional+=("$arg") ;;
  esac
done
if [ "${#positional[@]}" -gt 0 ]; then
  set -- "${positional[@]}"
else
  set --
fi

if [ "$#" -eq 0 ]; then
  printf '%s: missing <output.zip>\n' "${0##*/}" >&2
  usage >&2
  exit 2
fi

if [ "$#" -gt 2 ]; then
  printf '%s: expected at most 2 arguments, got %s\n' "${0##*/}" "$#" >&2
  usage >&2
  exit 2
fi

# Bounds are what a zip entry can actually record: the MS-DOS epoch it clamps
# anything older to, and the last instant its timestamp field can spell. The
# field is 7 bits of years past 1980, so the top of the range is 2107-12-31
# 23:59:58, at the format's 2-second resolution. A later epoch is not stored as
# itself and not clamped to the top either: zip wraps the 7-bit year, and an
# entry asked to carry 9999-12-31 comes back out of the archive reading 2064.
min_epoch=315532800   # 1980-01-01T00:00:00Z
max_epoch=4354819198  # 2107-12-31T23:59:58Z
epoch=${SOURCE_DATE_EPOCH:-$(git log -1 --format=%ct 2>/dev/null || true)}
if [ -z "$epoch" ]; then
  echo "error: no commit time available; set SOURCE_DATE_EPOCH" >&2
  exit 1
fi
# touch -d "@<n>" wants seconds since the epoch. An unvalidated value reaches
# it as-is and comes back as "invalid date", which says nothing about the
# variable that has to change. A pre-1980 integer stamps successfully and zip
# then clamps it, so the archive would not carry the time that was asked for.
case $epoch in
  *[!0-9]*)
    echo "error: SOURCE_DATE_EPOCH='$epoch' is not a non-negative integer" >&2
    echo "  expected seconds since the Unix epoch, e.g. SOURCE_DATE_EPOCH=1750000000" >&2
    exit 2
    ;;
  *) ;;
esac
if [ "${#epoch}" -gt 12 ] || [ "$((10#$epoch))" -lt "$min_epoch" ] || [ "$((10#$epoch))" -gt "$max_epoch" ]; then
  echo "error: SOURCE_DATE_EPOCH=$epoch is outside $min_epoch..$max_epoch (1980-01-01..2107-12-31)" >&2
  echo "  a zip entry cannot record it: older stamps are clamped to 1980-01-01" >&2
  echo "  and a later one wraps to a year between 1980 and 2064" >&2
  exit 2
fi

# zip renders each entry's mtime as an MS-DOS *local* date and time, so the
# host timezone lands in the archive bytes: the same epoch packaged under
# TZ=UTC and TZ=Asia/Tokyo produces two different zips. Pin the conversion,
# and the collation of anything the tool sorts, for this process and every
# child it spawns.
export TZ=UTC
export LC_ALL=C
# Info-ZIP reads $ZIPOPT on every invocation (and $ZIP for the archive path):
# a host exporting e.g. ZIPOPT=-0 changes compression, and a conflicting -9
# makes zip exit 16, so the same staged entries package to different bytes
# (or fail) on the packaging host's ambient env. Neutralize both, like TZ above.
unset ZIPOPT
unset ZIP

command -v zip >/dev/null 2>&1 || {
  echo "error: zip not found on PATH (needed to build the release archive)" >&2
  exit 1
}

# zip writes the archive bytes, so its version is part of the reproducibility
# claim: a different Info-ZIP build can compress the same staged entries to
# different bytes, and the repackaging check would then fail on the tool
# rather than the tree. ZIP_VERSION in the Makefile is the pin, read here
# rather than repeated, so a bump lands in one place; `make check-pins`
# holds it there. `zip -v` prints "This is Zip 3.0 (July 5th 2008)...", so
# the version is the field after "Zip" on that line.
zip_version=$(sed -n 's/^ZIP_VERSION := //p' Makefile)
[ -n "$zip_version" ] || { echo "error: no ZIP_VERSION in the Makefile" >&2; exit 1; }
have_zip=$(zip -v 2>/dev/null | sed -n 's/^This is Zip \([^ ]*\).*/\1/p' | head -1)
[ -n "$have_zip" ] || { echo "error: could not read zip version from 'zip -v'" >&2; exit 1; }
[ "$have_zip" = "$zip_version" ] || {
  echo "error: zip $zip_version required, found $have_zip (see ZIP_VERSION in the Makefile)" >&2
  exit 1
}

# BUILDINFO.txt below records the pinned zig as the compiler that produced
# the DLL, so the packager asserts that pin the way it asserts zip's: without
# the check a DLL built by any other zig (or packaged on a host with none)
# ships a buildinfo naming a toolchain that never touched it.
command -v zig >/dev/null 2>&1 || {
  echo "error: zig not found on PATH (needed to record the compiler in BUILDINFO.txt)" >&2
  exit 1
}
want_zig=$(sed -n 's/^[[:space:]]*\.minimum_zig_version[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' build.zig.zon)
[ -n "$want_zig" ] || { echo "error: no .minimum_zig_version in build.zig.zon" >&2; exit 1; }
have_zig=$(zig version)
[ "$have_zig" = "$want_zig" ] || {
  echo "error: zig $want_zig required, found $have_zig (see .minimum_zig_version in build.zig.zon)" >&2
  exit 1
}

# Digests. `sha256sum` is GNU coreutils; the BSD/macOS spelling is
# `shasum -a 256`, and both write the same "<digest>  <name>" line `sha256sum -c`
# reads. Probe the capability rather than the OS name, and name the tool that is
# missing so a host without either says which one to install.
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

# Timestamps. `touch -d @epoch` is GNU; BSD touch takes only `-t`, and reading
# an epoch is `date -r` there and `date -d @` here. Both spellings name the
# same instant, and TZ is pinned to UTC above, so the archive bytes do not
# depend on which one the host has.
#
# The stamp carries a four-digit year, which both touches accept as the [[CC]YY]
# form. A two-digit one does not survive the range: `date -u -r 4354819198
# +%y` gives 07, and `touch -t 0712312359.58` stamps 1999 instead, so an epoch
# past 2068 would be packaged differently by a host on the BSD path than by one
# that takes the GNU branch, and the reproducibility the archive is built for
# would hold only below 2069.
stamp_mtime() {
  local file=$1 stamp
  if touch -d "@$epoch" "$file" 2>/dev/null; then return 0; fi
  stamp=$(date -u -r "$epoch" +%Y%m%d%H%M.%S 2>/dev/null) ||
    stamp=$(date -u -d "@$epoch" +%Y%m%d%H%M.%S 2>/dev/null) || {
      echo "error: cannot read SOURCE_DATE_EPOCH=$epoch as a date (need 'date -r' or 'date -d @')" >&2
      return 1
    }
  touch -t "$stamp" "$file"
}

OUT=$1
SUMS=${2:-}

# The archive path is the caller's to place, so its directory has to exist
# already: `cd "$(dirname ...)" && pwd` under `set -e` dies with cd's own
# message, which names a directory and not the argument that pointed at it.
# Checking here, before anything is staged, also keeps a typo'd archive path
# from leaving a checksums file describing an archive that was never produced.
# The checksums path is not checked: the script creates that directory itself
# (below), so `release/SHA256SUMS` is usable in a tree that has no release/
# yet, which is what the release workflow does on a fresh checkout.
# 1, not 2: the invocation was well formed, the packaging could not run.
if [ ! -d "$(dirname -- "$OUT")" ]; then
  echo "error: output archive directory does not exist: $(dirname -- "$OUT")" >&2
  echo "  create it, or pass a path under an existing directory" >&2
  exit 1
fi

# archive entry name : path in the build tree, in the order they go into the zip
entries=(
  "mss32.dll:zig-out/bin/mss32.dll"
  # The header a consumer compiles against. Without it the archive is a DLL
  # nobody new code can call, and every user has to pull the source tree.
  "mss.h:zig-out/include/mss.h"
  "LICENSE:LICENSE"
  "README.md:README.md"
  "CHANGELOG.md:CHANGELOG.md"
  # The security contact travels with the binary: a consumer who finds a
  # problem in the DLL needs the address to report it to, and it is one of
  # the links the shipped README already carries.
  "SECURITY.md:SECURITY.md"
  # Contributor setup, for the same reason: the README links it twice, and a
  # link that 404s in an unpacked archive is a link that names a file the
  # archive does not hold.
  "CONTRIBUTING.md:CONTRIBUTING.md"
  # The vendored headers, the attribution, and the reviewed digests. The
  # project license covers redistributing the headers under their own terms,
  # and they keep the paths the README links them by: renamed to a flat
  # VENDORED.md, every one of those links is dead in an unpacked archive.
  #
  # The headers themselves ship because the two records that describe them
  # ship, and a record a consumer cannot check is not a record. deps/SHA256SUMS
  # names every header below and SBOM.cdx.json repeats those digests, so an
  # archive holding the manifests and not the files fails `sha256sum -c
  # deps/SHA256SUMS` on all of them the moment it is unpacked, and the bytes
  # README.md pins the consumer to are the only ones a consumer cannot obtain
  # from what they downloaded. `make check-release-archive` fails when a header
  # is vendored and the archive does not carry it.
  "deps/README.md:deps/README.md"
  "deps/SHA256SUMS:deps/SHA256SUMS"
  "deps/miniaudio.h:deps/miniaudio.h"
  "deps/tml.h:deps/tml.h"
  "deps/tsf.h:deps/tsf.h"
  "deps/tsf_tml.h:deps/tsf_tml.h"
  "deps/windows_stub.h:deps/windows_stub.h"
  # The docs the shipped README links: the API status matrix, the support and
  # version tables, the plugin coverage list, the threat model, and the logo
  # its first line renders. Every one of those links is in the README a
  # consumer reads, so an archive without them documents a tree that is not
  # there.
  "docs/logo.svg:docs/logo.svg"
  "docs/API_STATUS.md:docs/API_STATUS.md"
  "docs/MSS_API_MATRIX.md:docs/MSS_API_MATRIX.md"
  "docs/MSS_PLUGINS.md:docs/MSS_PLUGINS.md"
  "docs/MSS_VERSION_HISTORY.md:docs/MSS_VERSION_HISTORY.md"
  "docs/THREAT_MODEL.md:docs/THREAT_MODEL.md"
  # The CycloneDX inventory, so a consumer or a vulnerability scanner can read
  # what third-party code the DLL carries without unpacking this repository. It
  # is generated from the same records deps/README.md carries and checked by
  # `make check-sbom`, so it cannot describe a tree it was not built from.
  "SBOM.cdx.json:SBOM.cdx.json"
)
for e in "${entries[@]}"; do
  src=${e#*:}
  if [ ! -f "$src" ]; then
    here=$(pwd)
    echo "error: $src not found in $here" >&2
    if [ "$src" = "zig-out/bin/mss32.dll" ]; then
      echo "  run: zig build -Dtarget=x86-windows -Doptimize=ReleaseFast" >&2
    fi
    exit 1
  fi
done

# The archive is a win32 drop-in, so what it stages as mss32.dll has to be the
# 32-bit PE the cross-compile produces. Nothing about the path says which build
# left it there: a plain `zig build` on a Windows host, a Debug or
# ReleaseSafe build of the right target, and a build for some other target all
# put a file at zig-out/bin/mss32.dll, and the script would stage whichever
# one it found and publish it under a win32 name. The release workflow catches
# it with objdump before packaging; the README also documents this script as the
# local path, so the check belongs here and reads the file rather than trusting
# the name.
#
# od is used rather than `file`, whose output is a sentence that differs across
# host locales and versions, and the two multi-byte fields are assembled from
# hex by hand rather than read with a native-width od conversion, so a big-endian
# host reads the same values off disk.
require_i386_pe() {
  local f=$1 size sig_raw sig lfanew_raw lfanew_hex off pe_raw pe machine_raw machine opt_magic_raw opt_magic chars_raw chars_hex chars bit
  size=$(wc -c < "$f")
  # DOS stub, then the little-endian 4-byte offset of the PE header at 0x3c.
  # Each od read is captured on its own line so a failed read fails the check
  # here instead of being masked by the whitespace strip that follows it.
  sig_raw=$(od -An -tx1 -N2 "$f" 2>/dev/null) || return 1
  sig=${sig_raw//[[:space:]]/}
  if [ "$sig" != "4d5a" ]; then
    echo "error: $f is not a PE image (no MZ signature at offset 0)" >&2
    return 1
  fi
  lfanew_raw=$(od -An -tx1 -j60 -N4 "$f" 2>/dev/null) || return 1
  lfanew_hex=${lfanew_raw//[[:space:]]/}
  if [ "${#lfanew_hex}" -ne 8 ]; then
    echo "error: $f is $size bytes, too short to hold a PE header" >&2
    return 1
  fi
  off=$((16#${lfanew_hex:6:2} * 16777216 + 16#${lfanew_hex:4:2} * 65536 +
    16#${lfanew_hex:2:2} * 256 + 16#${lfanew_hex:0:2}))
  if [ "$off" -le 0 ] || [ $((off + 6)) -gt "$size" ]; then
    echo "error: $f has no PE header where its own header points (offset $off)" >&2
    return 1
  fi
  pe_raw=$(od -An -tx1 -j "$off" -N4 "$f" 2>/dev/null) || return 1
  pe=${pe_raw//[[:space:]]/}
  if [ "$pe" != "50450000" ]; then
    echo "error: $f has no PE signature at offset $off" >&2
    return 1
  fi
  # IMAGE_FILE_MACHINE_I386, 0x014c, little-endian on disk.
  machine_raw=$(od -An -tx1 -j $((off + 4)) -N2 "$f" 2>/dev/null) || return 1
  machine=${machine_raw//[[:space:]]/}
  if [ "$machine" != "4c01" ]; then
    echo "error: $f is a PE image but not 32-bit x86 (machine 0x$machine)" >&2
    return 1
  fi
  # The optional header is PE32 (magic 0x010b, little-endian 0b01) for a
  # 32-bit image; DllCharacteristics sits 70 bytes into it. LLD sets
  # DYNAMIC_BASE (0x0040, ASLR) and NX_COMPAT (0x0100, DEP) without being
  # asked, and the release workflow asserts both with objdump. Assert them
  # here too, from the bytes, so the documented local packaging path cannot
  # publish a DLL that loads at a fixed address with an executable stack
  # because a linker bump stopped setting them.
  opt_magic_raw=$(od -An -tx1 -j $((off + 24)) -N2 "$f" 2>/dev/null) || return 1
  opt_magic=${opt_magic_raw//[[:space:]]/}
  if [ "$opt_magic" != "0b01" ]; then
    echo "error: $f is not a PE32 image (optional-header magic 0x$opt_magic)" >&2
    return 1
  fi
  chars_raw=$(od -An -tx1 -j $((off + 24 + 70)) -N2 "$f" 2>/dev/null) || return 1
  chars_hex=${chars_raw//[[:space:]]/}
  if [ "${#chars_hex}" -ne 4 ]; then
    echo "error: $f is $size bytes, too short to hold DllCharacteristics" >&2
    return 1
  fi
  chars=$((16#${chars_hex:2:2} * 256 + 16#${chars_hex:0:2}))
  # The CodeView/PDB pointer .strip removes lives in the Debug Directory
  # (data-directory entry 6, at optional-header offset 96 + 6*8 = 144 for
  # PE32). Zig/LLD still emit entry 6 for a stripped image, pointing at a
  # .buildid section whose 28-byte record is all zeros apart from the
  # content-hash timestamp: there is no CodeView record (type 2) and no PDB
  # path in it, which is what .strip exists to guarantee. So assert the
  # property that matters -- no non-zero entry, and no CodeView type -- by
  # reading the directory record itself rather than demanding the entry be
  # zero, which the shipped DLL never satisfies.
  dbg_rva_raw=$(od -An -tx1 -j $((off + 24 + 144)) -N4 "$f" 2>/dev/null) || return 1
  dbg_rva_hex=${dbg_rva_raw//[[:space:]]/}
  dbg_sz_raw=$(od -An -tx1 -j $((off + 24 + 148)) -N4 "$f" 2>/dev/null) || return 1
  dbg_sz_hex=${dbg_sz_raw//[[:space:]]/}
  dbg_rva=$((16#${dbg_rva_hex:6:2} * 16777216 + 16#${dbg_rva_hex:4:2} * 65536 + 16#${dbg_rva_hex:2:2} * 256 + 16#${dbg_rva_hex:0:2}))
  dbg_sz=$((16#${dbg_sz_hex:6:2} * 16777216 + 16#${dbg_sz_hex:4:2} * 65536 + 16#${dbg_sz_hex:2:2} * 256 + 16#${dbg_sz_hex:0:2}))
  if [ "$dbg_sz" -ne 0 ]; then
    if [ "$dbg_sz" -lt 28 ] || [ $((dbg_rva + dbg_sz)) -le "$dbg_rva" ]; then
      echo "error: $f has a malformed Debug Directory (RVA $dbg_rva size $dbg_sz)" >&2
      return 1
    fi
    # Section table follows the optional header; map the directory RVA
    # through it to the record on disk (IMAGE_DEBUG_TYPE_CODEVIEW = 2,
    # the second u32 field of the 28-byte IMAGE_DEBUG_DIRECTORY).
    nsec_raw=$(od -An -tx1 -j $((off + 6)) -N2 "$f" 2>/dev/null) || return 1
    nsec_hex=${nsec_raw//[[:space:]]/}
    optsz_raw=$(od -An -tx1 -j $((off + 20)) -N2 "$f" 2>/dev/null) || return 1
    optsz_hex=${optsz_raw//[[:space:]]/}
    nsec=$((16#${nsec_hex:2:2} * 256 + 16#${nsec_hex:0:2}))
    optsz=$((16#${optsz_hex:2:2} * 256 + 16#${optsz_hex:0:2}))
    dbg_off=-1
    i=0
    while [ "$i" -lt "$nsec" ]; do
      sbase=$((off + 24 + optsz + i * 40))
      va_raw=$(od -An -tx1 -j $((sbase + 12)) -N4 "$f" 2>/dev/null) || return 1
      va_hex=${va_raw//[[:space:]]/}
      vs_raw=$(od -An -tx1 -j $((sbase + 8)) -N4 "$f" 2>/dev/null) || return 1
      vs_hex=${vs_raw//[[:space:]]/}
      rp_raw=$(od -An -tx1 -j $((sbase + 20)) -N4 "$f" 2>/dev/null) || return 1
      rp_hex=${rp_raw//[[:space:]]/}
      va=$((16#${va_hex:6:2} * 16777216 + 16#${va_hex:4:2} * 65536 + 16#${va_hex:2:2} * 256 + 16#${va_hex:0:2}))
      vs=$((16#${vs_hex:6:2} * 16777216 + 16#${vs_hex:4:2} * 65536 + 16#${vs_hex:2:2} * 256 + 16#${vs_hex:0:2}))
      rp=$((16#${rp_hex:6:2} * 16777216 + 16#${rp_hex:4:2} * 65536 + 16#${rp_hex:2:2} * 256 + 16#${rp_hex:0:2}))
      if [ "$dbg_rva" -ge "$va" ] && [ "$dbg_rva" -lt $((va + vs)) ]; then
        dbg_off=$((rp + dbg_rva - va))
        break
      fi
      i=$((i + 1))
    done
    if [ "$dbg_off" -lt 0 ]; then
      echo "error: $f Debug Directory RVA $dbg_rva maps to no section" >&2
      return 1
    fi
    typ_raw=$(od -An -tx1 -j $((dbg_off + 12)) -N4 "$f" 2>/dev/null) || return 1
    typ_hex=${typ_raw//[[:space:]]/}
    typ=$((16#${typ_hex:6:2} * 16777216 + 16#${typ_hex:4:2} * 65536 + 16#${typ_hex:2:2} * 256 + 16#${typ_hex:0:2}))
    if [ "$typ" -eq 2 ]; then
      echo "error: $f is not stripped (Debug Directory carries a CodeView record)" >&2
      return 1
    fi
  fi
  for bit in 64 256; do   # DYNAMIC_BASE, NX_COMPAT
    if [ $((chars & bit)) -eq 0 ]; then
      printf 'error: %s DllCharacteristics %#06x is missing bit %#x (DYNAMIC_BASE/NX_COMPAT)\n' "$f" "$chars" "$bit" >&2
      return 1
    fi
  done
  # GUARD_CF (0x4000): Zig 0.17.1 has no build option for Control Flow
  # Guard, so the shipped DLL deliberately has no GUARD_CF bit. Assert the
  # absence so a toolchain bump that starts setting it fails here to be
  # reviewed rather than changing the shipped hardening silently. Matches
  # the release workflow's smoke step; see build.zig.
  if [ $((chars & 16384)) -ne 0 ]; then
    printf 'error: %s DllCharacteristics %#06x has GUARD_CF set; Zig 0.17.1 cannot enable it, so this is unexpected\n' "$f" "$chars" >&2
    return 1
  fi
}
# Called with errexit restored rather than in a `!` condition, which would
# disable it inside the function and mask a failed read as a wrong value.
set +e
require_i386_pe zig-out/bin/mss32.dll
pe_rc=$?
set -e
if [ "$pe_rc" -ne 0 ]; then
  echo "  run: zig build -Dtarget=x86-windows -Doptimize=ReleaseFast" >&2
  exit 1
fi

# Stamped once, so every entry shares it. `epoch` was checked above, before
# any file is required, so a bad SOURCE_DATE_EPOCH fails as a usage error
# rather than as a missing DLL.

stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT

names=()
for e in "${entries[@]}"; do
  name=${e%%:*}
  # An entry name may carry a directory (deps/, docs/), so the parent has to
  # exist before the copy. mkdir -p on a flat name is a no-op on the parent,
  # which is the staging root itself.
  mkdir -p "$(dirname "$stage/$name")"
  cp "${e#*:}" "$stage/$name"
  # zip records the mode in the central directory, and a build output is
  # usually 0755 while a checked-in file is 0644, so the staging umask would
  # otherwise reach the archive bytes. One mode for every entry.
  chmod 0644 "$stage/$name"
  stamp_mtime "$stage/$name"
  names+=("$name")
done
# Directory entries are not archived (zip stores only the named files), but
# stamp the staging directories anyway: a future `zip -r` or a staging-dir
# listing would otherwise carry the packaging host's clock and umask. Same
# normalization as the files, one epoch, one mode.
stage_dirs=$(find "$stage" -type d)
while IFS= read -r d; do
  chmod 0755 "$d"
  stamp_mtime "$d"
done <<EOF_DIRS
$stage_dirs
EOF_DIRS

# The build environment that produced the archive. SBOM.cdx.json records which
# third-party code the DLL carries and deps/SHA256SUMS records the bytes of the
# vendored headers, but neither says which compiler built the image: a consumer
# holding only the zip cannot attempt a rebuild, because nothing in it names a
# toolchain to rebuild with. Every field below is read out of the tree or out of
# a variable the caller set, never out of the packaging host, so the file is
# identical for identical inputs and the archive stays reproducible.
#
# The zig version is the pin in build.zig.zon, which is the version the release
# workflow installs and `make check-toolchain` refuses to build without, so it
# is the toolchain the shipped bytes were produced with.
pkg_version=$(sed -n 's/^[[:space:]]*\.version[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' build.zig.zon)
pkg_zig=$(sed -n 's/^[[:space:]]*\.minimum_zig_version[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' build.zig.zon)
# A build.zig.zon with neither field is not this project's manifest, and a
# buildinfo naming no version is worse than none: it reads as a record of a
# build that cannot be identified. Fail before the archive is written.
if [ -z "$pkg_version" ] || [ -z "$pkg_zig" ]; then
  echo "error: no .version or .minimum_zig_version in build.zig.zon; cannot record the build environment" >&2
  exit 1
fi
# Heredoc, quoted: the expansion has to be the shell's, not the values' own,
# and the unquoted form would let a backtick or $ in a version string run.
# The target and the optimize mode are the ones require_i386_pe proved the DLL
# is, so they are stated rather than parsed back out of the PE header.
cat >"$stage/BUILDINFO.txt" <<EOF
openmiles $pkg_version release build information

package:     openmiles $pkg_version
compiler:    zig $pkg_zig (pinned in build.zig.zon)
target:      x86-windows
optimize:    ReleaseFast
archiver:    zip $zip_version (pinned in Makefile ZIP_VERSION)
source date: $epoch (UTC)

Rebuild the DLL with zig $pkg_zig:

    zig build -Dtarget=x86-windows -Doptimize=ReleaseFast

The release workflow proves that command reproduces these bytes: the tree is
built again under a different absolute path, timezone and locale, and the two
images are compared byte for byte. The archive is stamped with the source date
above, so unzipping and rezipping it in the entry order recorded by
SHA256SUMS reproduces this file too.
EOF
# The same normalization every copied entry gets: without it the file carries
# the packaging host's mode and clock, and the archive stops being reproducible.
chmod 0644 "$stage/BUILDINFO.txt"
stamp_mtime "$stage/BUILDINFO.txt"
names+=("BUILDINFO.txt")

if [ -n "$SUMS" ]; then
  mkdir -p "$(dirname -- "$SUMS")"
  # Absolute before the cd below, which is relative to the staging directory.
  sums_dir=$(dirname -- "$SUMS")
  sums_abs_dir=$(cd "$sums_dir" && pwd)
  sums_base=$(basename -- "$SUMS")
  sums_abs="$sums_abs_dir/$sums_base"
  # Digests of the staged copies, which are byte-for-byte the archive entries.
  (cd "$stage" && sha256 "${names[@]}" > "$sums_abs")
  sums_count=$(wc -l < "$sums_abs")
  echo "wrote $sums_abs ($sums_count entries)"
fi

rm -f -- "$OUT"
# -X: no extra file attributes. -9: max compression, deterministic for a given
# zlib. Entry order comes from ${names[@]}, not from a directory read.
out_dir=$(dirname -- "$OUT")
out_abs_dir=$(cd "$out_dir" && pwd)
out_base=$(basename -- "$OUT")
out_abs="$out_abs_dir/$out_base"
# Info-ZIP appends ".zip" to a target that lacks it (and the append is
# case-sensitive: out.ZIP gains a second suffix), so the archive would land
# at a path the caller never named and the digest below would hash a file
# that does not exist. Refuse a name without the suffix here, where the
# message can say what to change, rather than after zip has written it.
case "$out_base" in
  *.zip) ;;
  *)
    echo "error: output archive must end in .zip: $OUT" >&2
    echo "  zip appends .zip to a name without it; rename the output, e.g. ${OUT}.zip" >&2
    exit 2
    ;;
esac
(cd "$stage" && zip -X -9 -q "$out_abs" "${names[@]}")

# The digest of the archive, beside the archive, after it is written: the
# optional SHA256SUMS above names the entries *inside* the zip, so a consumer
# who has downloaded the zip and not unpacked it has nothing to check the
# bytes they fetched against. The name recorded is the base name, so
# `sha256sum -c` runs in the directory the download landed in. Written for
# every run, not only when SUMS is given: the archive is the artifact, and
# this file is the only record of its bytes.
(cd "$(dirname -- "$out_abs")" && sha256 -- "$(basename -- "$out_abs")" > "$(basename -- "$out_abs").sha256")
echo "wrote $out_abs.sha256"

out_bytes=$(wc -c < "$out_abs")
echo "wrote $out_abs ($out_bytes bytes, epoch $epoch)"
