# Security policy

## Scope overview

OpenMiles replaces Miles Sound System's `mss32.dll` in the game process. It
opens no network ports and has no server or user accounts. Capture via
`AIL_open_input` keeps microphone PCM in process memory; no shipped export
returns it (`AIL_input_info` returns only the captured frame count). Inputs:
game-opened audio (built-in MP3/WAV/FLAC; Ogg Vorbis uses an external `.asi`
plugin), MIDI/XMIDI, DLS/MSS soundbanks, `.asi`/`.m3d`/`.flt` plugin DLLs, and
named audio files opened by path via the startup provider's RIB ASI stream
decoder (path-stat size cap modelled with the other file decoders).

[docs/THREAT_MODEL.md](docs/THREAT_MODEL.md) ranks risks and cites controls as
`file:line anchor`. `make check-threat-model` (in `make lint`) fails on moved
anchors.

## Supported versions

Current default branch build only. No LTS branches.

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

## Out of scope

- Unsigned `.asi`/`.m3d`/`.flt` plugins in the game or redist directory (same
  as original MSS; keep those directories writable only by the user).
- Bugs inside miniaudio, TinySoundFont, or `tml.h` (report upstream). Claims
  that a crafted game-opened file drives vendored code into the bug are in
  scope here.
- Crafted export arguments from a buggy host game (C ABI cannot validate
  caller pointers; in-process caller already has higher authority).
- Stored-but-uninvoked callbacks (`AIL_configure_logging`,
  `AIL_register_falloff_function_callback`, `AIL_register_trace_callback`,
  `AIL_set_stream_processor` / `AIL_set_digital_driver_processor` /
  `AIL_set_DLS_processor`), argument-discarding setters
  (`AIL_set_async_callbacks`, `MilesRegisterRand`,
  `MilesSetEventErrorCallback`, `MilesEventSetAuditionFunctions`,
  `MilesUseTelemetry`, `MilesUseTmLite`), and `MilesSetBankFunctions` /
  `MilesGetBankFunctions` (round-trips, never invoked).
