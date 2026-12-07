# Security policy

## What this project is

OpenMiles is a drop-in `mss32.dll` replacement for the Miles Sound System. It is
a library loaded into a game process. It opens no network port and has no server
component or user accounts. It can capture microphone audio when the game opens
the input device (`AIL_open_input`); that PCM stays in process memory and is
handed to the caller. Its input surface is
the data files a game opens through it (audio, MIDI/XMIDI, DLS, MSS soundbanks)
and the `.asi`/`.m3d`/`.flt` plugin DLLs it loads from the game's directory.

The full model, including the current risk ranking, is in
[docs/THREAT_MODEL.md](docs/THREAT_MODEL.md). Every control it claims exists is
cited as a `file:line anchor`, and `make check-threat-model` (also run by
`make lint`) fails when an anchor no longer sits on that line, so a moved
control cannot keep a "mitigated" verdict.

## Supported versions

Only the current default branch build is supported. There are no LTS or
long-term-support branches in this repository.

## Reporting a vulnerability

Open a private security advisory on the repository's GitHub page. Please
include the game and data files involved, the build flags used
(`-Dmss-version`, `-Doptimize`, target), and the steps to reproduce.

No disclosure deadline or embargo policy is defined by this project yet.

## What is in scope

- Memory safety problems reached from a data file the game opens (soundbank,
  event bytecode, XMIDI/MIDI, MP3, OGG, WAV, FLAC, DLS), including the
  handle-named stream form of `AIL_open_stream` and the in-memory decode in
  `AIL_decompress_ASI`.
- The temporary-file handling in `AIL_open_ASI_provider`, which writes a
  caller-supplied PE image to a temporary file before loading it. Note this
  symbol is currently in `never_export`: no shipped build exports it, so it is
  reachable only to in-process callers/tests linking it directly. Reports
  against that temp-write/sweep logic are still in scope, but a claim that a
  shipped game can reach it by name alone is not. On Windows
  that directory comes from `GetTempPathW`; elsewhere it comes from `TMPDIR`,
  falling back to the game's own working directory, so a process that controls
  that variable chooses where the image lands. Each open also sweeps that
  directory for orphaned `om_asi_<random>.dll` images from dead processes and
  deletes matches before writing its own; a sweep deletion, a planted file
  with that exact name shape, or a sweep gone wrong is also in scope.
- Capture-device misuse or missing consent around `AIL_open_input` /
  `AIL_set_input_state` / `AIL_input_info` beyond the OS capture prompt, and
  buffer overruns through `AIL_sprintf` (fixed 4096-byte ceiling, no
  destination length in the ABI).
- Anything reachable from `AIL_startup`'s scan of the game directory for
  plugin files.
- `RIB_load_static_provider_library`, which invokes a caller-supplied `RIB_Main`
  function pointer as plugin code with no path gate (see threat 3a in the model).
- `RIB_load_provider_library`, which loads a caller-named path as plugin code.
  It is gated like a scan (`isSafeProviderLibraryPath`): an anchored path with
  a `.asi`/`.m3d`/`.flt` basename, no `..`, forbidden codepoint, NTFS stream
  in any component, DOS device name, UNC, search-order-relative, or
  `.`/empty/trailing-dot-or-space component form, and a repeat load of an
  already-loaded module is
  answered with that module. A report that bypasses that gate, or a plugin
  loaded through an allowed path from data the game does not control, is in
  scope. Unsigned plugin code reached through the gate remains by design (see
  Out of scope).
- Anything reachable from the scan of the redist directory the game sets with
  `AIL_set_redist_directory`. That directory is not restricted to the game
  directory, so it is in scope wherever the game is pointed.
- A path traversal or an unexpected overwrite reached through `AIL_WAV_file_write`
  or `AIL_file_write`, which take a caller-named path and create or truncate it.
  Oversized lengths and `isSafeWritePath`-refused names (`..`, forbidden
  codepoints, DOS-device/NTFS-stream/trailing-dot-or-space basenames) are
  refused, but an absolute or
  otherwise caller-chosen path without `..` still truncates, with no extension
  check. The report is still worth sending, since the module is the
  write primitive, but the caller chooses the path.
- A substituted, stale, or unattested release archive, or a tagged-release
  build that publishes before attesting. Tagged releases are attested before
  their draft publish; verify a downloaded zip with
  `gh attestation verify <zip> --owner <repo-owner>` before trusting the DLL
  inside it. A zip that does not verify, or a build that never entered that
  workflow, is in scope as a supply-chain problem. Attestation is not an
  Authenticode signature on the DLL itself.
- A vendored-header swap bypassing this repo's provenance gates (`deps/SHA256SUMS`,
  40-hex upstream commit and approved-host checks, SBOM regeneration in lint);
  decoder bugs in the vendored headers themselves go upstream (see Out of scope).

## What is out of scope

- Loading an unsigned `.asi`/`.m3d`/`.flt` plugin from the game directory or from
  the redist directory. The original MSS behaves the same way, and the plugin is
  native code the user deliberately installed. Keep the game directory, and any
  directory the game points the redist search at, writable only by the user.
- A bug in miniaudio, TinySoundFont, or `tml.h`; report those upstream.
- Crafted arguments passed to the exports by a buggy host game. The C ABI
  cannot validate a caller's pointers, and a caller inside the process already
  has more authority than the library.
- A callback the module stores but never invokes (`AIL_configure_logging`,
  `AIL_register_falloff_function_callback`, `AIL_register_trace_callback`, the
  processor setters `AIL_set_stream_processor` /
  `AIL_set_digital_driver_processor` / `AIL_set_DLS_processor`, and
  `AIL_set_async_callbacks`, which discards its arguments):
  expecting the SDK callback where none is invoked is misbehaviour, not a
  vulnerability.
