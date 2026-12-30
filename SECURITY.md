# Security Policy

## Scope & Support

OpenMiles replaces `mss32.dll` in-process: no network ports, servers, or accounts. Microphone PCM from `AIL_open_input` stays in memory (`AIL_input_info`/`AIL_get_input_info` return frame count only). Inputs: audio files (MP3/WAV/FLAC built-in; Ogg Vorbis via external `.asi`), MIDI/XMIDI, DLS, `BANK` soundbanks, and `.asi`/`.m3d`/`.flt` plugins. See [docs/THREAT_MODEL.md](docs/THREAT_MODEL.md) (`make check-threat-model` verifies `file:line anchor` refs).

Only the current `main` branch is supported (no LTS). Published `CHANGELOG.md` sections are immutable; post-release fixes go under `## [Unreleased]` of the next version.

## Reporting

Open a private GitHub security advisory with game/data files, build flags (`-Dmss-version`, `-Doptimize`, target), and repro steps. No disclosure deadline or embargo policy is defined.

## In Scope

- **Parser memory safety** from game-opened data files (soundbank, event bytecode, XMIDI/MIDI, MP3/WAV/FLAC, DLS), handle-named `AIL_open_stream`, `AIL_decompress_ASI`, and built-in ASI stream open (256 MiB cap, short/grown-read refusal).
- **In-memory ASI temp files (`AIL_open_ASI_provider`, `never_export`):** temp-write (`GetTempPathW` on Windows, `TMPDIR`/`/tmp` -> cwd fallback elsewhere) and orphan `om_asi_<16 hex>.dll` sweep logic (not claims that shipped games reach it by export name).
- **Capture & length-less ABI limits:** `AIL_open_input`/`AIL_set_input_state` misuse beyond OS prompt (including failed stop staying recording); overruns via `AIL_sprintf` (4096 B cap), `AIL_send_sysex_message` (512 B stop), `AIL_register_ICA_array` (fixed 2048 B), or `AIL_mem_read`/`prints`/`write` (>256 MiB refused whole; within-bound short caller dest is out of contract).
- **Debug log & sinks:** `OutputDebugStringW` disclosure/cap (64 MiB wide units) or bypass of `OPENMILES_LOG_PATH` device/symlink/non-regular/inode refusals.
- **Plugin loading:** `AIL_startup` cwd scan, `AIL_set_redist_directory`, `RIB_load_application_providers` (unrestricted caller dirs), Windows `LoadLibraryExW` fallback to `LoadLibraryW`, non-regular final components reaching `Provider.load`, `RIB_load_static_provider_library` (no path gate), bypass of `RIB_load_provider_library` (`isSafeProviderLibraryPath` + dedup), or a plugin loaded through an allowed path from data the game does not control.
- **File I/O & bounds:** `AIL_WAV_file_write`/`AIL_file_write` traversal/overwrite (note: absolute paths passing `isSafeWritePath` still truncate with no extension check); `AIL_file_size`/`_info` >256 MiB or non-regular desync; bypass of shared open seam non-regular/junction (`.unknown`) refusal; `AIL_mem_alloc_lock`/`_info`/`MSS_alloc_info` >256 MiB refusal; unterminated caller strings (`boundedCString`, `AIL_set_error`); `AIL_enqueue_event_start` 256-token cap bypass or DoS.
- **Supply chain & build:** Substituted/unattested release zip, publish before attestation, stranded draft, ambient build-env steering (C/`PKG_CONFIG`/Zig/git/uv/tar), or vendored-header swap bypassing `deps/SHA256SUMS`/commit/host/SBOM gates. Verify releases via `gh attestation verify <zip> --owner <repo-owner>` (not Authenticode).

## Out of Scope

- Unsigned `.asi`/`.m3d`/`.flt` plugins in game/redist dirs (original MSS behavior; keep dirs user-writable only).
- Upstream bugs in miniaudio, TinySoundFont, or `tml.h` (reachability via crafted files is in scope; parser fixes go upstream).
- Buggy host game arguments (unprovable C pointers, ignoring `AIL_file_size` 0/oversized, unended enqueue tokens within the 256 cap).
- Stored/discarded uninvoked callbacks (`AIL_configure_logging`, `AIL_register_falloff_function_callback`, `AIL_register_trace_callback`, `AIL_set_*_processor`, `AIL_set_async_callbacks`, `MilesRegisterRand`, `MilesSetEventErrorCallback`, `MilesEventSetAuditionFunctions`, `MilesUseTelemetry`, `MilesUseTmLite`, `MilesSetBankFunctions`/`MilesGetBankFunctions`).
