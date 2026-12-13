#!/usr/bin/env bash
# Per-version export-parity sweep: build each -Dmss-version and diff its export
# table against the canonical reference mss32.dll for that release.
#
# Regression guard for the version cutoffs: every shipped MSS version is
# reproduced symbol-for-symbol (correct stdcall @N decoration), so a game
# linking any of these import libraries resolves every symbol and the export
# table is not bloated beyond the reference.
#
# Pass per version: MISSING = 0 and DECORATION = 0. EXTRA is reported and
# should stay 0, except the linker-emitted DllMainCRTStartup entry symbol and
# the v9 functions newer than the 9.1d snapshot.
#
# References: one mainline binary per selectable major version plus the 6.1
# and 6.5 sub-lines. scripts/check_versions.py fails unless every accepted
# -Dmss-version value is in VERSIONS or in UNSWEPT with a reason.
#
# Usage: scripts/check_all_versions.sh [--strict]
#   --strict folds EXTRA into the per-version pass/fail too.
#
# The per-version builds install under zig-out/parity, never zig-out itself.
#
# Exit status: 0 every version matched, 1 a build/diff failed or a version had
# no reference DLL to check against, 2 bad invocation.
#
# stdout is the report: one row per version, the unswept values, then the
# RESULT line on success. Diagnostics (missing reference, failed build,
# checker stderr) and the RESULT line on failure go to stderr, so stdout
# stays a well-formed table and a failing sweep's verdict never reads as
# report data (the scripts/ contract in README.md).
# Bash (any version) for the sweep itself: the indexed arrays and herestring
# are bashisms, and under dash/sh the first one died without naming the shell.
# The guard uses syntax every sh parses, and sits after the POSIX-only
# --help/--version answers below so those work under sh too
# (`sh scripts/check_all_versions.sh --help`). No bash-4 syntax (associative
# arrays, mapfile): macOS, a documented host, ships bash 3.2, so the
# version->reference tables are KEY|VALUE entries looked up by scan instead
# of `declare -A`.
set -eu
cd "$(dirname "$0")/.." || exit 1

usage() {
  # Callers run this under `set +e` and exit 1 on failure: `usage || exit 1`
  # would disable errexit inside (SC2310) and mask a failed write, which
  # must never read as the declared 0 or 2.
  printf '%s\n' 'Usage: scripts/check_all_versions.sh [--strict]' \
    '' \
    'Builds every supported -Dmss-version and diffs its export table against the' \
    'canonical reference mss32.dll for that release.' \
    '' \
    'Options:' \
    '  --strict    fail on EXTRA (symbols we export that the reference lacks)' \
    '  -h, --help  show this help' \
    "  --version   show this script's version" \
    '' \
    'Exit status: 0 every version matched, 1 a build/diff failed or a version had' \
    'no reference DLL, 2 bad invocation.'
}

# Parsed before the toolchain preflight and the bash guard, so --help and
# --version answer the same with or without zig and in any sh. Both work
# only as the sole argument; anything beside them is a bad invocation
# (the parse loop below names it), as in the Python gates.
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
  echo "error: run as ./scripts/check_all_versions.sh (bash), not via sh" >&2 || exit 1
  set +e
  usage >&2
  rc=$?
  set -e
  [ "${rc}" -eq 0 ] || exit 1
  exit 2
fi
set -euo pipefail
# Pin collation and timezone for this process and its children (as
# package_release.sh and the Makefile do): `make parity` exports them, but a
# direct run would inherit the host's, and its sort and diagnostics could
# differ from the make/CI verdict.
export LC_ALL=C
export TZ=UTC
export PYTHONHASHSEED=0
export PYTHONDONTWRITEBYTECODE=1
export PYTHONUTF8=1
# A set-but-invalid SOURCE_DATE_EPOCH is refused here as the Makefile and
# package_release.sh refuse it: a direct run must not silently build the
# sweep under a stamp neither would accept (zig honours the variable for
# C __DATE__/__TIME__ today only by leaving this PE hash alone, which is
# a toolchain fact, not a licence to accept garbage). Unset stays unset:
# the sweep stamps nothing, so no HEAD-commit default is derived.
if [ "${SOURCE_DATE_EPOCH+x}" = x ]; then
  case "${SOURCE_DATE_EPOCH}" in
    ''|*[!0-9]*)
      printf '%s: SOURCE_DATE_EPOCH=%s is not a non-negative integer epoch\n' "${0##*/}" "'${SOURCE_DATE_EPOCH}'" >&2 || exit 1
      exit 2
      ;;
    *)
      ;;
  esac
  # Past the zip year field (2107-12-31) the Makefile and packager refuse
  # this value; refuse here too. Length-then-lexicographic compare on the
  # zero-stripped digits (LC_ALL=C above), so a huge digit string cannot
  # overflow an arithmetic comparison into acceptance.
  _epoch_digits="${SOURCE_DATE_EPOCH}"
  while [ ${#_epoch_digits} -gt 1 ] && [ "${_epoch_digits#0}" != "${_epoch_digits}" ]; do _epoch_digits="${_epoch_digits#0}"; done
  # shellcheck disable=SC2071 # lexicographic compare is the point (equal length, LC_ALL=C)
  if [ ${#_epoch_digits} -gt 10 ] || { [ ${#_epoch_digits} -eq 10 ] && [ "${_epoch_digits}" \> "4354819198" ]; }; then
    printf '%s: SOURCE_DATE_EPOCH=%s is outside 0..4354819198 (1970-01-01..2107-12-31)\n' "${0##*/}" "'${SOURCE_DATE_EPOCH}'" >&2 || exit 1
    exit 2
  fi
  unset _epoch_digits
fi
# Drop the ambient zig cache/stdlib overrides the Makefile unexports and
# build.zig now refuses outright: a direct run must not build the sweep
# against a redirected cache or a substituted stdlib either.
unset ZIG_GLOBAL_CACHE_DIR ZIG_LOCAL_CACHE_DIR ZIG_LOCAL_PKG_DIR ZIG_LIB_DIR ZIG_LIBC
# Ambient C-steering variables reach `zig cc` in the sweep builds
# (CPATH/C_INCLUDE_PATH add include dirs, LIBRARY_PATH lib dirs,
# CFLAGS-family flags); drop the same set the Makefile unexports and
# gate_common drops for gate subprocesses. ZIPOPT/ZIP ride the same
# line: Info-ZIP reads them on every run, held to the canonical set.
unset CFLAGS CPPFLAGS LDFLAGS CC CXX CPATH C_INCLUDE_PATH CPLUS_INCLUDE_PATH OBJC_INCLUDE_PATH LIBRARY_PATH NIX_CFLAGS_COMPILE NIX_CFLAGS_LINK NIX_LDFLAGS SOURCE_DATE_EPOCH_LOCAL PKG_CONFIG PKG_CONFIG_PATH PKG_CONFIG_LIBDIR PKG_CONFIG_SYSTEM_LIBRARY_PATH PKG_CONFIG_SYSTEM_INCLUDE_PATH PKG_CONFIG_ALLOW_SYSTEM_CFLAGS PKG_CONFIG_ALLOW_SYSTEM_LIBS PYTHONPATH PYTHONHOME PYTHONSTARTUP PYTHONEXECUTABLE BUILD_PATH_PREFIX_MAP ZERO_AR_DATE TAR_OPTIONS GZIP XZ_DEFAULTS XZ_OPT SHELLCHECK_OPTS ZIPOPT ZIP
# Ambient git config/trace steering, as in package_release.sh.
for _omv in $(compgen -e GIT_CONFIG_ 2>/dev/null; compgen -e GIT_TRACE 2>/dev/null); do unset "${_omv}" || exit 1; done; unset _omv
STRICT=""
seen_dashdash=""
for arg in "$@"; do
  case "${arg}" in
    --)
      seen_dashdash=1
      ;;
    --strict)
      if [ -n "${seen_dashdash}" ]; then
        printf '%s: unknown argument: %s\n' "${0##*/}" "${arg}" >&2 || exit 1
        set +e
        usage >&2
        rc=$?
        set -e
        [ "${rc}" -eq 0 ] || exit 1
        exit 2
      fi
      STRICT="--strict"
      ;;
    -h | --help)
      if [ -n "${seen_dashdash}" ]; then
        printf '%s: unknown argument: %s\n' "${0##*/}" "${arg}" >&2 || exit 1
      else
        printf '%s: --help takes no other arguments\n' "${0##*/}" >&2 || exit 1
      fi
      set +e
      usage >&2
      rc=$?
      set -e
      [ "${rc}" -eq 0 ] || exit 1
      exit 2
      ;;
    --version)
      if [ -n "${seen_dashdash}" ]; then
        printf '%s: unknown argument: %s\n' "${0##*/}" "${arg}" >&2 || exit 1
      else
        printf '%s: --version takes no other arguments\n' "${0##*/}" >&2 || exit 1
      fi
      set +e
      usage >&2
      rc=$?
      set -e
      [ "${rc}" -eq 0 ] || exit 1
      exit 2
      ;;
    *)
      printf '%s: unknown argument: %s\n' "${0##*/}" "${arg}" >&2 || exit 1
      set +e
      usage >&2
      rc=$?
      set -e
      [ "${rc}" -eq 0 ] || exit 1
      exit 2
      ;;
  esac
done

command -v zig >/dev/null || { echo "error: zig not found on PATH" >&2; exit 1; }

# Resolved like the Makefile's PYTHON: `python3` on Linux and macOS, `python`
# on Windows, and CI may run this from Git Bash.
PYTHON=$(command -v python3 2>/dev/null || command -v python 2>/dev/null)
[ -n "${PYTHON}" ] || { echo "error: neither python3 nor python found on PATH" >&2; exit 1; }

# A stray zig on PATH would give an unaudited verdict. The sweep calls zig
# directly, so it repeats the Makefile check-toolchain pin check.
zig_version=$(sed -n 's/^[[:space:]]*\.minimum_zig_version[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' build.zig.zon)
[ -n "${zig_version}" ] || { echo "error: no .minimum_zig_version in build.zig.zon" >&2; exit 1; }
have=$(zig version)
[ "${have}" = "${zig_version}" ] || { echo "error: zig ${zig_version} required, found ${have}" >&2; exit 1; }

# version -> canonical reference DLL, one KEY|VALUE entry per line.
# scripts/check_versions.py parses these arrays as KEY|VALUE; no entry may
# contain a second '|'.
REF_ENTRIES=(
  '3|references/MSS-3.x/3.6a-mss32.dll'
  '4|references/MSS-4.x/4.0g-Mss32.dll'
  '5|references/MSS-5.x/5.0b-mss32.DLL'
  '6.1|references/MSS-6.1/6.1d-mss32.dll'
  '6.5|references/MSS-6.5/6.5h-mss32.dll'
  '7|references/MSS-7.x/7.0k-mss32.dll'
  '8|references/MSS-8.x/8.0e-Mss32.dll'
  '9|references/MSS-9.x/9.1d-mss32.dll'
)

VERSIONS=(3 4 5 6.1 6.5 7 8 9)

# Accepted -Dmss-version values with no reference DLL. Each reason says what
# the gates prove for that build; their only gate is scripts/check_header.py
# (header against export table, never against a real Miles DLL).
UNSWEPT_ENTRIES=(
  '6|same build as 6.6: neither is the 6.0 or 6.5 surface, so neither reference covers them'
  '6.6|same build as 6; the 6.5/6.6 sub-line result in docs/EXPORT_PARITY.md came from a local sweep whose references are not committed'
  '6.0|no 6.0 reference DLL; the 6.1d and 6.5h references bracket a different surface'
)

# entry_for KEY ENTRY...: print the VALUE of the first matching KEY|VALUE
# entry, or nothing. The tables have eight and three entries, so a scan.
entry_for() {
  local want="${1}" entry key
  shift
  for entry in "$@"; do
    key="${entry%%|*}"
    if [ "${key}" = "${want}" ]; then
      printf '%s\n' "${entry#*|}"
      return 0
    fi
  done
  return 0
}
fail=0
skipped=()
# Builds install under their own prefix, not zig-out/bin/mss32.dll, where a
# DLL for another release would be picked up as the shipped one. A fresh
# directory per sweep, so the install-set check sees only this sweep's
# outputs, not leftovers. Under zig-out/parity (gitignored, disk-backed), not
# TMPDIR: /tmp is often tmpfs, and the relative template (we are at the
# project root) avoids a TMPDIR with backslashes (a Windows `C:\...` in Git
# Bash). Same for errfile.
trap 'rm -f "${errfile:-}"; rm -rf "${out_prefix:-}"' EXIT
mkdir -p zig-out/parity || exit 1
out_prefix=$(mktemp -d zig-out/parity/sweep.XXXXXX) || exit 1
dll="${out_prefix}/bin/mss32.dll"
# The checker's stderr, cleared per version so no message lands on the next.
errfile=$(mktemp zig-out/parity/err.XXXXXX) || exit 1
for ver in "${VERSIONS[@]}"; do
  ref=$(entry_for "${ver}" "${REF_ENTRIES[@]}")
  # Reference DLLs were named on Windows; their on-disk case varies
  # (`3.6a-mss32.dll` vs `5.0b-mss32.DLL`). Fall back to a case-insensitive
  # basename match in the same directory so a case-sensitive checkout
  # (Linux/macOS) sweeps the file it already has instead of skipping it.
  if [ ! -f "${ref}" ]; then
    ref_dir=$(dirname -- "${ref}")
    ref_base=$(basename -- "${ref}")
    if [ -d "${ref_dir}" ]; then
      ref_found=$(find "${ref_dir}" -maxdepth 1 -type f -iname "${ref_base}" | LC_ALL=C sort | head -n 1)
      if [ -n "${ref_found}" ]; then ref=${ref_found}; fi
    fi
  fi
  if [ ! -f "${ref}" ]; then
    # stderr: a sentence in stdout breaks the table.
    echo "v${ver}: reference missing (${ref}) -- skipped" >&2
    skipped+=("${ver}")
    continue
  fi
  # Build output goes to stderr: a "Build Summary:" block in stdout breaks the
  # table. ReleaseFast is the shipped mode (Makefile cross, README,
  # release.yml); safety checks and comptime folding differ by mode, so a
  # Debug export set may not match the shipped DLL.
  if ! zig build --prefix "${out_prefix}" -Dmss-version="${ver}" -Dtarget=x86-windows -Doptimize=ReleaseFast >&2; then
    echo "v${ver}: BUILD FAILED" >&2
    fail=1
    continue
  fi
  # The default install is exactly mss32.dll (build.zig's installArtifact),
  # mss.h (its installFile), and the import library the linker emits beside
  # the DLL (README: "link against the import library `zig build` emits next
  # to the DLL"). Assert the whole set, not a name pattern, so a new
  # installArtifact or installFile on the default step cannot slip into
  # consumer prefixes unnoticed.
  # Strip by listing from inside the prefix: a `sed "s|^${out_prefix}/||"`
  # pattern reads the prefix as a regex, where its `.` matches any byte.
  installed=$(cd "${out_prefix}" && find . -type f | sed 's|^\./||' | LC_ALL=C sort)
  want_installed=$(printf 'bin/mss32.dll\ninclude/mss.h\nlib/mss32.lib\n')
  if [ "${installed}" != "${want_installed}" ]; then
    echo "v${ver}: INSTALL SET MISMATCH (expected: bin/mss32.dll, include/mss.h, lib/mss32.lib)" >&2
    installed_flat=$(printf '%s' "${installed}" | tr '\n' ' ')
    printf '  installed: %s\n' "${installed_flat}" >&2
    fail=1
    status="FAIL"
    printf "v%-4s MISSING=--- DECORATION=--- EXTRA=---  %s\n" "${ver}" "${status}"
    continue
  fi
  # check_exports.py exits 0/1 for a verdict, 2 for a bad invocation, so
  # nonzero rc is a parity failure. Its stderr, written only when it could
  # not run (unreadable or non-PE DLL), is kept and shown so a crashed
  # checker's "?" row is distinguishable from a parity failure.
  rc=0
  : >"${errfile}"
  out=$("${PYTHON}" scripts/check_exports.py "${dll}" "${ref}" --names-only ${STRICT:+"${STRICT}"} 2>"${errfile}") || rc=$?
  m=$(printf '%s\n' "${out}" | grep '^MISSING'    | grep -oE '[0-9]+$' || true)
  d=$(printf '%s\n' "${out}" | grep '^DECORATION' | grep -oE '[0-9]+$' || true)
  e=$(printf '%s\n' "${out}" | grep '^EXTRA'      | grep -oE '[0-9]+$' || true)
  status="ok"
  # An unparsable report is a broken checker run, not a pass.
  if [ "${rc}" -ne 0 ] || [ -z "${m}" ] || [ -z "${d}" ] || [ -z "${e}" ]; then
    status="FAIL"
    fail=1
  fi
  if [ -s "${errfile}" ]; then
    sed 's/^/    /' "${errfile}" >&2
  fi
  printf "v%-4s MISSING=%-3s DECORATION=%-3s EXTRA=%-3s  %s\n" "${ver}" "${m:-?}" "${d:-?}" "${e:-?}" "${status}"
done

# Name the values skipped by declaration: a green sweep says nothing about
# them. scripts/check_versions.py keeps this list in step with the values
# -Dmss-version accepts. Sorted by version for a diffable report.
#
# POSIX tools, not GNU `sort -V`, which BSD sort (macOS, the BSDs) rejects. A
# key is MAJOR or MAJOR.MINOR; a zero-padded prefix field orders 6, 6.0 and
# 6.6 as versions, not strings, and is cut off afterwards.
unswept_keys=$(printf '%s\n' "${UNSWEPT_ENTRIES[@]}" | cut -d'|' -f1)
unswept_sorted=$(printf '%s\n' "${unswept_keys}" |
  awk -F. '{ printf "%04d.%04d %s\n", $1, ($2 == "" ? 0 : $2), $0 }' |
  LC_ALL=C sort |
  cut -d' ' -f2-)
while IFS= read -r ver; do
  [ -n "${ver}" ] || continue
  reason=$(entry_for "${ver}" "${UNSWEPT_ENTRIES[@]}")
  printf 'v%-4s not swept: %s\n' "${ver}" "${reason}"
done <<<"${unswept_sorted}"

if [ "${#skipped[@]}" -ne 0 ]; then
  echo "RESULT: FAIL (no reference DLL for: ${skipped[*]})" >&2
  exit 1
fi

if [ "${fail}" -ne 0 ]; then
  echo "RESULT: FAIL" >&2
  exit 1
fi
echo "RESULT: all versions match their reference export tables"
