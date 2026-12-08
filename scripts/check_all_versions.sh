#!/usr/bin/env bash
# Per-version export-parity sweep: build each -Dmss-version and diff its export
# table against the canonical reference mss32.dll for that release.
#
# This is the regression guard for the version-cutoff work: every shipped MSS
# version is reproduced symbol-for-symbol (correct stdcall @N decoration), so a
# game linking any of these import libraries resolves every symbol it needs and
# the export table is not bloated beyond the reference.
#
# Pass criteria per version: MISSING = 0 and DECORATION = 0. EXTRA is reported
# but, except for the single linker-emitted DllMainCRTStartup entry symbol (and
# the v9 functions newer than the 9.1d binary snapshot), should stay 0.
#
# The reference set covers one mainline binary per selectable major version
# plus the 6.1 and 6.5 sub-lines. Every accepted -Dmss-version value is either
# in VERSIONS or in UNSWEPT with a reason, and scripts/check_versions.py fails
# if one is neither, so a new select cannot ship without either a reference or
# a written statement that it has none.
#
# Usage: scripts/check_all_versions.sh [--strict]
#   --strict folds EXTRA into the per-version pass/fail too.
#
# The per-version builds install under zig-out/parity, never zig-out itself.
#
# Exit status: 0 every version matched, 1 a build/diff failed or a version had
# no reference DLL to check against, 2 bad invocation.
#
# stdout is the report: one table row per version, then the values that were
# not swept, then the RESULT line. Diagnostics about the run (a missing
# reference, a failed build, whatever the checker wrote to stderr) go to
# stderr, so piping stdout into a reader still yields a well-formed table.
# Bash (any version), not sh: the indexed arrays and herestring below are
# bashisms, and a dash/sh invocation died on the first one with no hint
# which shell was wanted. Guard first, in syntax every sh parses, so the
# wrong shell gets the instruction instead. No bash-4 syntax anywhere
# (associative arrays, mapfile): macOS ships bash 3.2 as /bin/bash and is a
# documented host, so the version->reference tables are indexed
# KEY|VALUE entries looked up by scan instead of `declare -A`.
[ -n "${BASH_VERSION:-}" ] || { echo "error: run as ./scripts/check_all_versions.sh (bash), not via sh" >&2; exit 1; }
set -euo pipefail
cd "$(dirname "$0")/.." || exit 1
# Pin collation and timezone for this process and every child, as
# package_release.sh and the Makefile do: `make parity` already exports
# them, but a direct run inherits the host's, so the report's sort and any
# formatted diagnostics could differ from the make/CI verdict for no source
# reason.
export LC_ALL=C
export TZ=UTC

usage() {
  cat <<EOF
Usage: scripts/check_all_versions.sh [--strict]

Builds every supported -Dmss-version and diffs its export table against the
canonical reference mss32.dll for that release.

Options:
  --strict    fail on EXTRA (symbols we export that the reference lacks)
  -h, --help  show this help
  --version   show this script's version

Exit status: 0 every version matched, 1 a build/diff failed or a version had
no reference DLL, 2 bad invocation.
EOF
}

# Parsed before the toolchain preflight below, so --help and a bad flag answer
# the same way on a host with no zig or no interpreter as on one that has both:
# the argument is what was asked about, and a host missing a build tool is not
# an argument error.
STRICT=""
# -h/--help wins from any position (as on the C harnesses in
# test_utils.h), even after a stray --strict or an unknown token, so scan
# for help before rejecting anything. --version answers only as the sole
# argument; a stray beside it is a bad invocation, not a version line.
for arg in "$@"; do
  case "$arg" in
    --) break ;;
    -h | --help) usage; exit 0 ;;
    *) ;;
  esac
done
if [ "$#" -eq 1 ] && [ "$1" = "--version" ]; then
  # The project version, from build.zig.zon as on the scripts/*.py gates.
  v=$(sed -n 's/^[[:space:]]*\.version[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' build.zig.zon)
  printf '%s %s\n' "${0##*/}" "$v"
  exit 0
fi
seen_dashdash=""
for arg in "$@"; do
  case "$arg" in
    --)
      seen_dashdash=1
      ;;
    --strict)
      if [ -n "$seen_dashdash" ]; then
        printf '%s: unknown argument: %s\n' "${0##*/}" "$arg" >&2
        usage >&2
        exit 2
      fi
      STRICT="--strict"
      ;;
    --version)
      if [ -n "$seen_dashdash" ]; then
        printf '%s: unknown argument: %s\n' "${0##*/}" "$arg" >&2
      else
        printf '%s: --version takes no other arguments\n' "${0##*/}" >&2
      fi
      usage >&2
      exit 2
      ;;
    *)
      printf '%s: unknown argument: %s\n' "${0##*/}" "$arg" >&2
      usage >&2
      exit 2
      ;;
  esac
done

command -v zig >/dev/null || { echo "error: zig not found on PATH" >&2; exit 1; }

# The parity gate's interpreter is resolved, not assumed, for the reason the
# Makefile gives for PYTHON: `python3` is the name on Linux and macOS,
# `python` the one a Windows install puts on PATH, and this script is a gate
# CI may run from a Git Bash checkout.
PYTHON=$(command -v python3 2>/dev/null || command -v python 2>/dev/null)
[ -n "$PYTHON" ] || { echo "error: neither python3 nor python found on PATH" >&2; exit 1; }

# Every build below is compared against a reference DLL, so a stray zig on PATH
# would produce a verdict nobody audited. Makefile's check-toolchain refuses
# exactly that; the sweep calls zig directly, so it repeats the check.
zig_version=$(sed -n 's/^[[:space:]]*\.minimum_zig_version[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' build.zig.zon)
[ -n "$zig_version" ] || { echo "error: no .minimum_zig_version in build.zig.zon" >&2; exit 1; }
have=$(zig version)
[ "$have" = "$zig_version" ] || { echo "error: zig $zig_version required, found $have" >&2; exit 1; }

# version -> canonical reference DLL, one KEY|VALUE entry per line.
# scripts/check_versions.py parses these arrays, so the KEY|VALUE spelling is
# the format it reads; no entry may contain a '|'.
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

# Accepted -Dmss-version values with no reference DLL in this sweep. Each
# reason says what the shipped gate does and does not prove for that build; the
# only gate these values have is scripts/check_header.py, which checks the
# header against the export table but never against a real Miles DLL.
UNSWEPT_ENTRIES=(
  '6|same build as 6.6: neither is the 6.0 or 6.5 surface, so neither reference covers them'
  '6.6|same build as 6; the 6.5/6.6 sub-line result in docs/EXPORT_PARITY.md came from a local sweep whose references are not committed'
  '6.0|no 6.0 reference DLL; the 6.1d and 6.5h references bracket a different surface'
)

# entry_for KEY: print the VALUE of the first KEY|VALUE entry in the array
# named by the remaining arguments, or nothing when the key is absent. The
# tables have eight and three entries, so a scan beats any indexing trick.
entry_for() {
  local want="$1" entry key
  shift
  for entry in "$@"; do
    key="${entry%%|*}"
    if [ "$key" = "$want" ]; then
      printf '%s\n' "${entry#*|}"
      return 0
    fi
  done
  return 0
}
fail=0
skipped=()
# Each version is installed under its own prefix: the sweep's builds are
# DLLs for other releases, and overwriting zig-out/bin/mss32.dll with
# one leaves a stale artifact exactly where the shipped DLL is picked up from.
# A fresh directory per sweep, so the installed set below is exactly what
# this sweep's build graph installed and nothing a previous sweep left
# behind: comparing a reused prefix would pass on leftovers.
# Under zig-out/parity (gitignored, disk-backed), not TMPDIR: /tmp is often
# tmpfs, and a relative template also avoids a TMPDIR carrying backslashes
# (a Windows-exported `C:\...` reaching Git Bash). The script runs from the
# project root (the cd above). Same for the errfile below.
trap 'rm -f "${errfile:-}"; rm -rf "${out_prefix:-}"' EXIT
mkdir -p zig-out/parity || exit 1
out_prefix=$(mktemp -d zig-out/parity/sweep.XXXXXX) || exit 1
dll="$out_prefix/bin/mss32.dll"
# One scratch file for the checker's stderr, cleared per version so a message
# is never attributed to the version after it.
errfile=$(mktemp zig-out/parity/err.XXXXXX) || exit 1
for ver in "${VERSIONS[@]}"; do
  ref=$(entry_for "$ver" "${REF_ENTRIES[@]}")
  if [ ! -f "$ref" ]; then
    # stderr, not stdout: stdout carries one table row per version, and a
    # sentence in the middle of it breaks anything reading the table.
    echo "v$ver: reference missing ($ref) -- skipped" >&2
    skipped+=("$ver")
    continue
  fi
  # The build's own chatter goes to stderr whatever stream its runner chooses:
  # stdout carries one table row per version and a "Build Summary:" block in the
  # middle of it breaks anything reading that table.
  # ReleaseFast is the shipped mode (Makefile cross, README, release.yml): a
  # Debug build can emit a different export set than the shipped image —
  # safety checks and comptime folding differ by mode — so a parity verdict
  # taken from Debug does not describe the DLL that ships.
  if ! zig build --prefix "$out_prefix" -Dmss-version="$ver" -Dtarget=x86-windows -Doptimize=ReleaseFast >&2; then
    echo "v$ver: BUILD FAILED" >&2
    fail=1
    continue
  fi
  # The default install is exactly mss32.dll (build.zig's installArtifact),
  # mss.h (its installFile), and the import library Zig's linker emits
  # beside the DLL for a consumer to link against (README: "link against
  # the import library `zig build` emits next to the DLL"). Assert the
  # whole installed file set, not a name pattern: a new installArtifact
  # or installFile on the default step would otherwise ride along into
  # every consumer prefix unnoticed, in every mode.
  installed=$(find "$out_prefix" -type f | sed "s|^$out_prefix/||" | LC_ALL=C sort)
  want_installed=$(printf 'bin/mss32.dll\ninclude/mss.h\nlib/mss32.lib\n')
  if [ "$installed" != "$want_installed" ]; then
    echo "v$ver: INSTALL SET MISMATCH (expected: bin/mss32.dll, include/mss.h, lib/mss32.lib)" >&2
    installed_flat=$(printf '%s' "$installed" | tr '\n' ' ')
    printf '  installed: %s\n' "$installed_flat" >&2
    fail=1
    status="FAIL"
    printf "v%-4s MISSING=--- DECORATION=--- EXTRA=---  %s\n" "$ver" "$status"
    continue
  fi
  # check_exports.py exits 0 or 1 for a verdict and 2 for a bad invocation, so
  # a nonzero rc is a parity failure, not a crash. Its stderr is kept in a
  # file rather than folded into the table: it is written only when the checker
  # could not run at all (an unreadable DLL, one that is not a PE image), and
  # dropping it left a crashed checker printing the same "?" row as a genuine
  # parity failure, with nothing to tell the two apart.
  rc=0
  : >"$errfile"
  out=$("$PYTHON" scripts/check_exports.py "$dll" "$ref" --names-only ${STRICT:+"$STRICT"} 2>"$errfile") || rc=$?
  m=$(printf '%s\n' "$out" | grep '^MISSING'    | grep -oE '[0-9]+$' || true)
  d=$(printf '%s\n' "$out" | grep '^DECORATION' | grep -oE '[0-9]+$' || true)
  e=$(printf '%s\n' "$out" | grep '^EXTRA'      | grep -oE '[0-9]+$' || true)
  status="ok"
  # An unparsable report is a broken checker run, not a pass.
  if [ "$rc" -ne 0 ] || [ -z "$m" ] || [ -z "$d" ] || [ -z "$e" ]; then
    status="FAIL"
    fail=1
  fi
  if [ -s "$errfile" ]; then
    sed 's/^/    /' "$errfile" >&2
  fi
  printf "v%-4s MISSING=%-3s DECORATION=%-3s EXTRA=%-3s  %s\n" "$ver" "${m:-?}" "${d:-?}" "${e:-?}" "$status"
done

# A green sweep says nothing about a value it never built, so name the ones it
# skipped by declaration. scripts/check_versions.py keeps this list in step with
# the values -Dmss-version accepts.
# The entries are listed in sweep order above, not version order, so the
# report sorts them: a stable table a reader can diff across runs.
#
# The sort is version order built out of POSIX tools rather than `sort -V`,
# which is a GNU extension: BSD sort (macOS, the BSDs) rejects the flag and the
# sweep died before printing a row. A key is MAJOR or MAJOR.MINOR, so a
# zero-padded sort field orders 6, 6.0 and 6.6 as versions rather than as the
# strings "6", "6.0", "6.6", and the field is stripped back off afterwards.
unswept_keys=$(printf '%s\n' "${UNSWEPT_ENTRIES[@]}" | cut -d'|' -f1)
unswept_sorted=$(printf '%s\n' "$unswept_keys" |
  awk -F. '{ printf "%04d.%04d %s\n", $1, ($2 == "" ? 0 : $2), $0 }' |
  LC_ALL=C sort |
  cut -d' ' -f2-)
while IFS= read -r ver; do
  [ -n "$ver" ] || continue
  reason=$(entry_for "$ver" "${UNSWEPT_ENTRIES[@]}")
  printf 'v%-4s not swept: %s\n' "$ver" "$reason"
done <<<"$unswept_sorted"

if [ "${#skipped[@]}" -ne 0 ]; then
  echo "RESULT: FAIL (no reference DLL for: ${skipped[*]})"
  exit 1
fi

if [ "$fail" -ne 0 ]; then
  echo "RESULT: FAIL"
  exit 1
fi
echo "RESULT: all versions match their reference export tables"
