# Security policy

## Scope overview

OpenMiles replaces the Miles Sound System's `mss32.dll` in the game process.
It opens no network ports and has no server or user accounts. If the game
opens the capture device with `AIL_open_input`, microphone PCM stays in
process memory and no shipped export hands it back to a caller;
`AIL_input_info` returns only the captured frame count. Inputs include
game-opened audio (built-in MP3/WAV/FLAC decode; Ogg Vorbis has no decoder
compiled in and stays with an external `.asi` plugin), MIDI/XMIDI, DLS and
MSS soundbanks, plus `.asi`/`.m3d`/`.flt` plugin DLLs loaded from the game
directory. The built-in ASI stream decoder also opens a named audio file by
path through the startup provider's RIB interface; its bounded
whole-file read (256 MiB cap, grown-file refusal) is modelled with
the other file decoders.

[docs/THREAT_MODEL.md](docs/THREAT_MODEL.md) ranks risks and cites controls as
`file:line anchor`. `make check-threat-model` (in `make lint`) fails on moved
anchors.

## Supported versions

Support covers only the current default branch build. Published
`CHANGELOG.md` sections are immutable: a fix after a release is recorded
under `## [Unreleased]` of the next version, never folded into the cut
section. There are no LTS branches.

## Reporting a vulnerability

Open a private GitHub security advisory with the game/data files, build flags
(`-Dmss-version`, `-Doptimize`, target), and reproduction steps. No disclosure
deadline or embargo policy is defined yet.

## In scope

- Memory safety bugs reached from game-opened data files (soundbank, event
  bytecode, XMIDI/MIDI, MP3, WAV, FLAC, DLS), handle-named `AIL_open_stream`,
  in-memory `AIL_decompress_ASI`, and the built-in ASI stream decoder's
  by-path open (MP3/WAV/FLAC only; 256 MiB path-stat cap).
- Temp-file handling in `AIL_open_ASI_provider` (writes a caller-supplied PE
  image to temp dir before loading). `never_export`: no shipped build exports
  it, so reports against temp-write/sweep logic are in scope; claims that a
  shipped game reaches it by name alone are not. Temp dir is `GetTempPathW` on
  Windows, `TMPDIR` elsewhere, falling back to the game's cwd. Each open also
  sweeps and deletes orphaned `om_asi_<random>.dll` files; sweep deletions,
  planted exact-shape files, or sweep bugs are in scope.
- Capture misuse/missing consent around `AIL_open_input`/`AIL_set_input_state`
  beyond the OS prompt (`AIL_input_info`/`AIL_get_input_info` expose count
  only, no PCM). Also: overruns via `AIL_sprintf` (4096-byte ceiling, no
  destination length in ABI), length-less `AIL_send_sysex_message` (512-byte
  stop), and length-less `AIL_register_ICA_array` (fixed 2048-byte read;
  shorter caller buffer is out of contract).
- Debug-log disclosure via `OutputDebugStringW` on Windows (reaches any local
  debug listener; not capped by the 64 MiB disk limit).
- Anything reachable from `AIL_startup`'s game-directory plugin scan or
  `AIL_set_redist_directory`'s redist-directory scan (not restricted to the
  game directory).
- `RIB_load_static_provider_library`: calls a caller-supplied `RIB_Main`
  pointer as plugin code with no path gate (threat 3a).
- `RIB_load_provider_library`: gated by `isSafeProviderLibraryPath` (anchored
  `.asi`/`.m3d`/`.flt` path; no `..`, forbidden codepoint, NTFS stream in any
  component, DOS device name, UNC, search-order-relative, or `.`/empty/trailing-dot-or-space
  component; repeat loads reuse the loaded module). Gate bypasses or loads
  from untrusted data are in scope; unsigned plugin code through the gate is
  by design.
- Path traversal or unexpected overwrite via `AIL_WAV_file_write` /
  `AIL_file_write` (create/truncate caller-named path). Oversized lengths and
  `isSafeWritePath`-refused names (`..`, forbidden codepoints,
  DOS-device/NTFS-stream/trailing-dot-or-space basenames, leading `~`, UNC)
  are rejected, but caller-chosen paths without `..` still truncate with no
  extension check. Report anyway, noting caller chooses the path.
- Substituted, stale, or unattested release archives, or tagged releases
  published before attestation. Verify zips with
  `gh attestation verify <zip> --owner <repo-owner>` (not Authenticode on the
  DLL itself).
- Vendored-header swaps bypassing provenance gates (`deps/SHA256SUMS`, 40-hex
  upstream commit, approved-host checks, SBOM regeneration in lint).

- Memory safety problems reached from a data file the game opens (soundbank,
  event bytecode, XMIDI/MIDI, MP3, WAV, FLAC, DLS), including the
  handle-named stream form of `AIL_open_stream`, the in-memory decode in
  `AIL_decompress_ASI`, and the built-in ASI stream decoder's by-path open
  (MP3/WAV/FLAC only; its bounded whole-file read, 256 MiB cap with
grown/short-read refusal, is the mitigation to test).
- The temporary-file handling in `AIL_open_ASI_provider`, which writes a
  caller-supplied PE image to a temporary file before loading it. This symbol
  is in `never_export`: no shipped build exports it, so only in-process
  callers/tests linking it directly reach it. Reports against that
  temp-write/sweep logic are in scope; a claim that a shipped game can reach it
  by name alone is not. On Windows that directory comes from `GetTempPathW`;
  elsewhere from `TMPDIR` (`/tmp` when unset; a set-but-unusable value is
  reported on stderr and refused, then the open falls back to the game's
  working directory), so a process that controls that variable chooses where
  the image lands. Each open
  also sweeps that directory for orphaned `om_asi_<random>.dll` images from
  dead processes and deletes matches before writing its own; a sweep deletion,
  a planted file with that exact name shape, or a sweep gone wrong is also in
  scope.
- Capture-device misuse or missing consent around `AIL_open_input` /
  `AIL_set_input_state` beyond the OS capture prompt, including a failed
  stop that leaves capture recording (reported recording, so a repeated
  stop retries it).
  `AIL_input_info` /
  `AIL_get_input_info` returns only the captured frame count and exposes no
  PCM accessor. Also in scope: buffer overruns through `AIL_sprintf`
  (fixed 4096-byte ceiling, no destination length in the ABI), the
  length-less `AIL_send_sysex_message` scan (512-byte hard stop in the code),
  and the length-less `AIL_register_ICA_array` fixed-grid read (exactly
  2048 bytes; a shorter caller buffer is out of contract). Also in scope:
  overruns through `AIL_mem_read` / `AIL_mem_prints` / `AIL_mem_write`,
  whose past-256 MiB-bound refusal is whole (no transfer) but whose
  within-bound copy is still sized by the caller's count, so a destination
  shorter than the count remains out of contract.
- Debug-log disclosure through the Windows debug stream: every enabled record
  also goes through `OutputDebugStringW` to any local process with a debug
  listener, capped at the same 64 MiB of wide units as the on-disk log and
  silent past that cap (file and console sinks continue). A bypass of the
  `OPENMILES_LOG_PATH` refusals (device names and `/dev` nodes refused
  lexically before any open; a pre-planted symlink or non-regular file at
  the chosen path refused and the opened handle re-checked by inode) is
  also in scope.
- Anything reachable from `AIL_startup`'s scan of the game directory for
  plugin files. On Windows the plugin load uses restricted DLL search
  (`LoadLibraryExW` with system32/application/user/plugin directories) and
  fails closed; a fallback to plain `LoadLibraryW` search order, or a
  non-regular final component (symlink, FIFO, device, directory) reaching
  the loader in `Provider.load`, is in scope.
- `RIB_load_static_provider_library`, which invokes a caller-supplied `RIB_Main`
  function pointer as plugin code with no path gate (see threat 3a in the model).
- `RIB_load_provider_library`, which loads a caller-named path as plugin code.
  It is gated like a scan (`isSafeProviderLibraryPath`): an anchored path with
  a `.asi`/`.m3d`/`.flt` basename, and no `..`, forbidden codepoint, NTFS
  stream in any component, DOS device name, UNC, search-order-relative, or
  `.`/empty/trailing-dot-or-space component form; a repeat load of an
  already-loaded module is answered with that module. A gate bypass, or a
  plugin loaded through an allowed path from data the game does not control,
  is in scope. Unsigned plugin code reached through the gate remains by design
  (see Out of scope).
- Anything reachable from the scan of the redist directory the game sets with
  `AIL_set_redist_directory`, or of a directory named to
  `RIB_load_application_providers`. Neither directory is restricted to the
  game directory, so each is in scope wherever the game points it.
- A path traversal or unexpected overwrite reached through `AIL_WAV_file_write`
  or `AIL_file_write`, which create or truncate a caller-named path. Oversized
  lengths and `isSafeWritePath`-refused names (`..`, forbidden codepoints,
  DOS-device/NTFS-stream/trailing-dot-or-space basenames, a leading `~`,
  and a UNC path) are refused, but an
  absolute or otherwise caller-chosen path without `..` still truncates, with
  no extension check. Report it anyway, since the module is the write
  primitive, but the caller chooses the path.
- `AIL_file_size` / `AIL_file_size_info` answering past the 256 MiB read
  bound, or a VFS size callback driving an allocation past it: both the
  VFS and direct branches refuse past-cap files (0 with an oversized-file
  error), and the direct branch refuses a non-regular file (directory,
  device, FIFO) whose POSIX stat length a caller would size a buffer
  from, so a size/read desync is in scope. A bypass of the shared
  file-open seam's non-regular refusal (a directory, FIFO, or device at
  a whole-file read path blocking the caller thread or loading a stat
  length as a file image; the seam refuses by pre-open stat and
  post-open kind check) is also in scope, as is an unclassified
  `.unknown` kind, such as a Windows junction, passing the staged-write
  rename or log-append regular-file gates. A caller-allocation claim
  (`AIL_mem_alloc_lock` / `AIL_mem_alloc_lock_info` / `MSS_alloc_info`)
  past the same 256 MiB bound is refused whole rather than reaching
  `malloc`; an unterminated caller string at any entry point that reads
  one (including `AIL_set_error`, bounded at the error buffer) is
  refused with that entry point's failure value instead of scanning
  past its allocation.
- Growth of the v9 pending-enqueue token map past its 256-live-token cap
  (`AIL_enqueue_event_start` entries removed only by end or cancel; past
  the ceiling a start returns its token untracked, with an error and no
  entry retained): a cap bypass, or a start-without-end loop holding the
  capped entries for the process life, is in scope as a denial-of-service
  shape, ranked in the threat model.
- A substituted, stale, or unattested release archive, or a tagged-release
  build that publishes before attesting. An unpublished draft stranded by
  a cancelled run, and ambient build-environment steering (C compiler
  variables, the `PKG_CONFIG` family, Zig cache redirection, git-location
  variables, uv index variables, and tar steering `TAR_OPTIONS` /
  `GZIP` / `XZ_DEFAULTS` / `XZ_OPT` redirecting a toolchain or repro
  extraction) changing what a pinned-toolchain build compiles, are also
  in scope. Tagged releases are attested before
  their draft publish; verify a downloaded zip with
  `gh attestation verify <zip> --owner <repo-owner>` before trusting the DLL
  inside it. A zip that does not verify, or a build that never entered that
  workflow, is in scope as a supply-chain problem. Attestation is not an
  Authenticode signature on the DLL itself.
- A vendored-header swap bypassing this repo's provenance gates (`deps/SHA256SUMS`,
  40-hex upstream commit and approved-host checks, SBOM regeneration in lint);
  decoder bugs in the vendored headers themselves go upstream (see Out of scope).

## What is out of scope

- Loading an unsigned `.asi`/`.m3d`/`.flt` plugin from the game directory or
  the redist directory. The original MSS does the same, and the plugin is
  native code the user deliberately installed. Keep the game directory, and any
  directory the game points the redist search at, writable only by the user.
- A bug in miniaudio, TinySoundFont, or `tml.h`; report those upstream. A
  reachability claim that a crafted file the game opens drives vendored code
  into the bug is in scope here; the parser fix itself goes upstream.
- Crafted arguments passed to the exports by a buggy host game. The C ABI
  cannot validate a caller's pointers, and a caller inside the process already
  has more authority than the library. That includes a caller that ignores
  an `AIL_file_size` 0/oversized refusal and copies past the read bound
  anyway, and enqueue tokens a caller starts but never ends or cancels
  (the map holds at most 256 live tokens by design; a start past the
  ceiling is returned untracked, documented as mitigated threat 9a in
  the model, not as a caller contract).
- A callback the module stores but never invokes (`AIL_configure_logging`,
  `AIL_register_falloff_function_callback`, `AIL_register_trace_callback`, the
  processor setters `AIL_set_stream_processor` /
  `AIL_set_digital_driver_processor` / `AIL_set_DLS_processor`,
  `AIL_set_async_callbacks`, which discards its arguments, and the Miles
  no-op setters `MilesRegisterRand` / `MilesSetEventErrorCallback` /
  `MilesEventSetAuditionFunctions` / `MilesUseTelemetry` / `MilesUseTmLite`,
  which discard theirs; `MilesGetBankFunctions` returns what
  `MilesSetBankFunctions` stored, but the module never invokes it):
  expecting the SDK callback where none is invoked is misbehaviour, not a
  vulnerability.
