# OpenMiles threat model

Last reviewed: 2026-12-07. Scope: `mss32.dll` as deployed next to a game
executable, the C exports in `src/api/`, the engine in `src/engine/`, the RIB
plugin loader in `src/rib/`, the vendored headers in `deps/`, and the tagged
release workflow in `.github/workflows/release.yml` that produces the shipped
zip.

Every reference below is written as `path:line anchor`, and
`scripts/check_threat_model_refs.py` asserts the anchor is on that line, so a
reference that drifts fails the `make lint` gate rather than misleading the next
pass. An edit that moves code re-anchors the references with
`scripts/check_threat_model_refs.py --update`, which prints every line number it
moves; read that list before committing it. A `make update-threat-model`
wrapper runs the same command under the pinned interpreter.

OpenMiles is a library loaded into an unprivileged, single-user desktop process.
It opens no listening socket, serves no HTTP or RPC, and has no database,
multi-tenant, or remote-admin surface. No code in `src/` references `ws2_32`,
`winhttp`, or `wininet`. The model below therefore covers two boundaries that
matter: **game process to DLL** and **file system (or the game's VFS) to DLL**,
plus the **environment** and **deployment artifact** boundaries (the plugin code
the DLL loads and executes: `.asi`/`.m3d`/`.flt` files found by a directory
scan, and any caller-named path handed straight to the loader).

Owner and review cadence are not defined by this repository; a security owner has
to set both.

## Risk-ranked summary

| # | Threat | Boundary | Impact | Status |
|---|--------|----------|--------|--------|
| 1 | Untrusted plugin image written to the temp directory and `LoadLibrary`'d | file/env to process | Code execution as the game user | Mitigated: unpredictable name, exclusive create (`src/api/rib.zig:447 randomNameBytes`, `src/api/rib.zig:471 exclusive`) |
| 2 | `.asi`/`.m3d`/`.flt` files in the game directory, or in a game-named redist directory, loaded and executed at startup | file to process | Code execution as the game user | Unmitigated by design: the host game's own directory is trusted. Listed in [Deployment](#4-deployment-artifact-boundary) |
| 3 | `RIB_load_provider_library` loads a game-named path as code | game to DLL | Code execution as the game user, from an anchored plugin path a data-controlled string can name | Partial: path gate and already-loaded dedup (`src/root.zig:886 isSafeProviderLibraryPath`, `src/api/rib.zig:635 isSafeProviderLibraryPath`, `src/root.zig:1180 findLoadedProviderByPath`); loaded plugin still unsigned; a fresh load is adopted into the application list and refcounted, so repeats dedup and one free does not unload a module another answer still names |
| 3a | `RIB_load_static_provider_library` invokes a caller-supplied `RIB_Main` function pointer as plugin code (`src/api/v7.zig:874 callStaticRibMain`) | game to DLL | Code execution as the game user, from a function pointer a data-controlled call can name; no path gate applies | Partial by ABI: caller is in-process and trusted for memory safety, but the entry bypasses the `RIB_load_provider_library` path gate entirely; adopted as a provider (`src/api/v7.zig:855 RIB_load_static_provider_library`) so it is then called back like a file-loaded plugin |
| 4 | A plugin image parsed by the ELF fixup on a Linux build with no libc, or with static musl (`src/utils/dynlib.zig:28 needs_elf_fixup`, `src/utils/dynlib.zig:125 applyElfFixups`) | file to process | Crash, in-process memory corruption | Partial: wrong-class/wrong-endian images refused before any walk (`src/utils/dynlib.zig:155 native_class`, `src/utils/dynlib.zig:160 native_data`); program header table, dynamic-section walk, and `DT_RELA` slots bounded in `u64`/image space (`src/utils/dynlib.zig:84 programHeaderTableFits`, `src/utils/dynlib.zig:185 dyn_entries`) |
| 5 | `AIL_WAV_file_write` / `AIL_file_write` create or truncate a game-named path | game to DLL, DLL to disk | Overwrite of any file the game user can write | Partial: oversized length and `..` refused (`src/api/digital.zig:1035 max_file_load_bytes`, `src/api/file.zig:41 max_file_load_bytes`); absolute caller path still truncates, no extension check (`src/api/digital.zig:1022 AIL_WAV_file_write`, `src/api/file.zig:31 AIL_file_write`) |
| 5a | Audio capture device opened and sampled (`AIL_open_input` -> capture `ma_device_init`, `AIL_input_info` hands captured PCM to caller) | device/OS to process | Microphone audio captured into process memory and handed to caller; privacy boundary | Partial: ~1s ring bounds retention (`src/engine/input.zig:21 max_buffer_bytes`, `src/engine/input.zig:111 captureCallback`); no consent or indicator control in module, OS prompt only. Internal spellings `AIL_input_open`/`AIL_input_close` are never exported (`src/main.zig:888 never_export`) |
| 6 | Malformed soundbank / event bytecode (`.BANK`) | file to process | Crash, in-process memory corruption, audio DoS | Partial: bounds chokepoint in `src/engine/soundbank.zig:293 rdU32`, step decode bounded in `src/engine/event.zig:492 copyString`) |
| 7 | Malformed XMIDI / MIDI sequence | file to process | Crash, memory exhaustion | Partial: saturating cursor arithmetic, fixed loop stack (`src/engine/xmidi.zig:405 xmidiToSmf`, `src/engine/midi.zig:941 xmidi_loop_stack`), and a per-buffer jump budget (`src/engine/midi.zig:851 max_xmidi_jumps_per_buffer`) |
| 8 | Malformed or oversized audio file (MP3/OGG/WAV/FLAC) | file to process | Crash, memory exhaustion | Partial: declared-size caps in `src/engine/audio_detect.zig:24 max_declared_image_size`, whole-file cap in `src/engine/digital.zig:1862 root.max_file_load_bytes`; the decode itself is delegated to miniaudio and TinySoundFont (`src/engine/digital.zig:1847 loadFromFile`) |
| 9 | App VFS callback reports an arbitrary file size | game to DLL | Heap exhaustion in the game process | Mitigated: same 256 MiB cap as the direct path (`src/utils/limits.zig:15 max_file_load_bytes`) |
| 10 | Caller-supplied pointer/length pairs trusted as extent within cap | game to DLL | Read/write of game memory on a bad call within 256 MiB | Partial: oversized lengths refused on most sample/file paths (section 1); extent still unprovable in ABI within cap |
| 11 | Debug logging enabled by environment variable | environment to process | Verbose internal logging to disk, paths and asset names disclosed | Mitigated: opt-in, 64 MiB cap (`src/utils/logger.zig:16 max_log_bytes`) |
| 12 | `TMPDIR` redirects the ASI image write | environment to process | PE image written into an attacker-chosen directory | Unmitigated (`src/api/rib.zig:247 TMPDIR`) |
| 13 | Release zip substituted/stale before reaching users | build to user | Unverifiable DLL installed as trusted component | Mitigated (tagged): provenance before draft publish (`.github/workflows/release.yml:651 provenance`, `.github/workflows/release.yml:677 draft`); non-tagged builds unattested |
## 1. Game process boundary

Everything crossing this boundary arrives through a C export in `src/api/`. The
host game is inside the process and therefore fully trusted for memory safety:
these are not remote attack vectors, they are the ABI contract.

- Raw pointer plus length pairs: length is trusted as extent (ABI carries
  no proof), but most paths now refuse past the 256 MiB file-load bound
  before slicing: `AIL_file_write` (`src/api/file.zig:41 max_file_load_bytes`),
  `AIL_load_sample_buffer` via `Sample.load`/`loadStreamBuffer`
  (`src/engine/digital.zig:1892 root.max_file_load_bytes`,
  `src/engine/digital.zig:1942 root.max_file_load_bytes`),
  `AIL_set_sample_address` via `setAddress`
  (`src/engine/digital.zig:1904 root.max_file_load_bytes`),
  `AIL_quick_load_mem` (`src/api/quick.zig:91 max_file_load_bytes`, and
  `AIL_quick_load_named_mem` at `src/api/quick.zig:114 AIL_quick_load_named_mem`
  forwards to it), `AIL_file_type` (`src/api/file.zig:28 max_file_load_bytes`)
  and `AIL_decompress_ASI` (`src/api/rib.zig:888 max_file_load_bytes`). Any
  `size==0`/negative form falls to header-derived detection.
- `AIL_file_read` (`src/api/file.zig:13 AIL_file_read`) returns a pointer to a
  whole file the caller must `AIL_mem_free_lock`, or writes it into a
  caller-supplied `dest` of unknown size. With `dest` null the VFS read lands
  in the returned `malloc` directly (`src/root.zig:534 fileCallbackReadAllMalloc`):
  one allocation, bounded by the same 256 MiB cap. A game that supplies a
  `dest` smaller than the file still has it overrun: the copy is a raw
  `@memcpy` with no length.
- Game-supplied VFS function pointers installed as globals and then called by
  the loader: `AIL_set_file_callbacks` (`src/api/file.zig:86 AIL_set_file_callbacks`),
  and its v9 spelling `AIL_file_callbacks` (`src/api/v9.zig:97 AIL_file_callbacks`),
  which installs the same shared VFS state, so a v9 game's later reads route
  through its callbacks rather than disk. `AIL_set_file_async_callbacks`
  (`src/api/file.zig:95 AIL_set_file_async_callbacks`)
  discards the supplied async callback and delegates to the synchronous form, so
  a game that installs async callbacks has them invoked synchronously.
- Game-supplied callbacks stored but never invoked: `AIL_set_mem_callbacks`
  (`src/api/memory.zig:50 AIL_set_mem_callbacks`), `AIL_mem_use_malloc`
  (`src/api/memory.zig:38 AIL_mem_use_malloc`). A game that installs a custom
  allocator is silently ignored and the module allocates from its own heap.
- Path inputs: `AIL_set_redist_directory` (`src/api/digital.zig:81 AIL_set_redist_directory`),
  `AIL_quick_load` (`src/api/quick.zig:66 AIL_quick_load`), `RIB_load_application_providers`
  (`src/api/rib.zig:50 RIB_load_application_providers`).
- `AIL_WAV_file_write` (`src/api/digital.zig:1022 AIL_WAV_file_write`) takes a
  game-supplied filename and creates or truncates the file at that path, then
  writes a WAV built from a game-supplied `(data, len)` pair
  (`src/api/digital.zig:1068 createFileTruncating`). It is the only export that writes
  audio output to disk, and the write is a truncating create rather than an
  append, so a caller-chosen name destroys whatever was there. Partial
  guard: oversized `len` and any `isSafeWritePath`-refused name (`..`, forbidden
  codepoints, a DOS-device/NTFS-stream/trailing-dot-or-space basename) are refused
  (`src/api/digital.zig:1035 max_file_load_bytes`,
  `src/api/digital.zig:1036 isSafeWritePath`), and a final component that
  is a symlink is refused without following it (`createFileTruncating` in
  `src/utils/fs_compat.zig`); no extension check, no prompt, and
  an absolute or otherwise caller-chosen path without `..` still
  truncates. The `AIL_file_write` export
  (`src/api/file.zig:31 AIL_file_write`) reaches the same create path for
  arbitrary bytes.

There is no `AIL_open_file`/`AIL_close_file`/`HSFILE` handle API. The file
service surface is `src/api/file.zig`, the v9 spellings
(`src/api/v9.zig:97 AIL_file_callbacks`, `src/api/v9.zig:111 AIL_file_read_info`,
`src/api/v9.zig:119 AIL_file_size_info`,
which forward to the same uncapped-`dest` write described above), and the
callback VFS in `src/root.zig:458 setFileCallbacks`. Both write exports create
or truncate a caller-named path: `AIL_WAV_file_write` above and
`AIL_file_write` (`src/api/file.zig:31 AIL_file_write`), which reaches the same
`createFile` path (`src/api/file.zig:49 createFileTruncating`) with no extension
allowlist, but with the same oversized-`len` and `isSafeWritePath` refusals
(`src/api/file.zig:41 max_file_load_bytes`, `src/api/file.zig:45 isSafeWritePath`).
The temp-image sweep that follows an `AIL_open_ASI_provider` call also writes
to this boundary: it deletes `om_asi_<16 hex>.dll` names in the target temp
(cwd fallback) directory, its deleted names decided by exact-length hex
pattern plus a regular-file kind check (`src/api/rib.zig:368 isTempImageName`, `src/api/rib.zig:331 file`), so a symlink with that shape is never unlinked through.

Callbacks are a second game-to-DLL-to-game boundary and the set is larger than
the four named above. Stored and later invoked, several of them on the audio
thread: `AIL_register_EOS_callback` (`src/api/digital.zig:206 AIL_register_EOS_callback`),
`AIL_register_EOB_callback` (`src/api/digital.zig:559 AIL_register_EOB_callback`),
`AIL_register_SOB_callback` (`src/api/digital.zig:563 AIL_register_SOB_callback`),
`AIL_register_mix_callback` (`src/api/v9.zig:300 AIL_register_mix_callback`),
`AIL_set_sample_processor` (`src/api/digital.zig:567 AIL_set_sample_processor`),
`AIL_register_stream_callback` (`src/api/stream.zig:202 AIL_register_stream_callback`),
`AIL_register_beat_callback` (`src/api/midi.zig:432 AIL_register_beat_callback`),
`AIL_register_sequence_callback` (`src/api/midi.zig:161 AIL_register_sequence_callback`),
`AIL_register_event_callback` (`src/api/midi.zig:439 AIL_register_event_callback`),
`AIL_register_prefix_callback` (`src/api/midi.zig:445 AIL_register_prefix_callback`),
`AIL_register_trigger_callback` (`src/api/midi.zig:451 AIL_register_trigger_callback`),
`AIL_register_timbre_callback` (`src/api/midi.zig:458 AIL_register_timbre_callback`),
and `AIL_register_3D_EOS_callback` (`src/api/3d.zig:211 AIL_register_3D_EOS_callback`),
plus `AIL_register_EOF_callback` (`src/api/stream.zig:373 AIL_register_EOF_callback`), the stream spelling
that swaps the same `eos_callback` slot. Three processor setters store a pointer
the engine never calls back into: `AIL_set_stream_processor`
(`src/api/stream.zig:377 AIL_set_stream_processor`), `AIL_set_digital_driver_processor`
(`src/api/digital.zig:656 AIL_set_digital_driver_processor`), and
`AIL_set_DLS_processor` (`src/api/dls.zig:295 AIL_set_DLS_processor`); no
invocation site reads `sample_processors`, `driver_processors`, or
`dls_processor` outside the setters and their v7 getters. `AIL_set_async_callbacks`
(`src/api/v9.zig:392 AIL_set_async_callbacks`) discards all seven arguments.
Three register calls store a pointer the engine never calls back into:
`AIL_configure_logging` (`src/api/v9.zig:87 AIL_configure_logging`) stores its
trace callback in `g_trace_cb` with no later invocation site,
`AIL_register_falloff_function_callback`
(`src/api/v8.zig:745 AIL_register_falloff_function_callback`) only installs
`falloff_cb`, and `AIL_register_trace_callback`
(`src/api/v8.zig:753 AIL_register_trace_callback`) discards its argument.
A game that registers any of the three is not handed the callback the SDK
contract implies. Like the invoked file/sample callbacks, these are the ABI
contract rather than an attack vector: the module calls back into the game it
was loaded by, and a plugin that has already run holds the game's authority
already. They are named here so the boundary count is right, not because each
is a threat. The Miles event registries are the same shape in miniature: a
restart (`MilesStartupEventSystem`, clearing cache/persist/limits at
`src/api/miles.zig:89 cacheClear`) must not inherit a previous session's
saved event names, which it now clears on fresh start.

`AIL_sprintf` (`src/bindings/c_impl.c:44 AIL_sprintf`) is a C varargs export with
no buffer-length argument: it `vsnprintf`s into a fixed 4096-byte ceiling
(`src/bindings/c_impl.c:38 AIL_SPRINTF_MAX`), so a caller with a smaller buffer
is overrun past it; the ceiling bounds output length, not destination capacity.
`AIL_debug_printf` (`src/bindings/c_impl.c:40 AIL_debug_printf`) is a no-op in
every build. Both are exported only from MSS 5.0 on (`src/main.zig:973 AIL_sprintf`).
`AIL_mem_printf` (`src/bindings/c_impl.c:64 AIL_mem_printf`), the third C
varargs export, formats into a 4096-byte stack buffer and appends to the memory
stream; longer output is refused whole, not truncated.

Audio capture is a device boundary, not a file one: `AIL_open_input`
(`src/api/input.zig:6 AIL_open_input`) opens a capture device, `AIL_set_input_state`
(`src/api/input.zig:38 AIL_set_input_state`) starts or stops it, and
`AIL_input_info` (`src/api/input.zig:54 AIL_input_info`) returns the captured PCM
count. The 5.0g..5.0r spellings `AIL_input_open`/`AIL_input_close` are internal only
(`never_export` at `src/main.zig:888 never_export`), like `AIL_open_ASI_provider`.

`AIL_register_timer` (`src/api/timer.zig:6 AIL_register_timer`) is the one
concurrency boundary in the module: it spawns a module-owned thread
(`src/engine/timer.zig:138 std.Thread.spawn`) that invokes a game function
pointer on a stack the game does not own. It is not an IPC endpoint, and the
thread is the module's own rather than an external one, so the "no IPC
endpoint" claim in [Environment boundary](#3-environment-boundary) still holds.

## 2. File system to process

Data files opened by the game and handed to the DLL. These are the inputs a
hostile file, download, or mod pack reaches.

| Input | Entry point | Notes |
|-------|-------------|-------|
| Audio file | `AIL_open_stream` / `AIL_quick_load` / `AIL_quick_load_and_play` -> `Sample.loadFromFile` (`src/engine/digital.zig:1847 loadFromFile`) | Rejects a zero length and anything above the shared 256 MiB cap (`src/engine/digital.zig:1862 root.max_file_load_bytes`), then allocates the whole file. That check is the direct-filesystem branch only: with a VFS installed the same three entry points read through `fileCallbackReadAll` (`src/root.zig:518 fileCallbackReadAll`) and are capped by the shared cap there (`src/root.zig:507 max_file_load_bytes`) instead. |
| Audio in memory | `Sample.load` (`src/engine/digital.zig:1804 load`) | A positive caller length past the 256 MiB cap is refused before slicing (`src/engine/digital.zig:1892 root.max_file_load_bytes`); within cap the length is still trusted as extent. A zero or negative length falls to `loadFromUnownedMemoryUnknownSize`, which derives a bounded image from the header. `AIL_set_sample_file` passes -1 there; `AIL_set_named_sample_file` (`src/api/digital.zig:128 AIL_set_named_sample_file`) reaches `load`/`setAddress` with caller size. |
| Audio in memory, via the ABI | `AIL_set_sample_file` (`src/api/digital.zig:278 AIL_set_sample_file`), `AIL_allocate_file_sample` (`src/api/digital.zig:413 AIL_allocate_file_sample`) | Both are the in-process `Sample.load` row above reached from a bare pointer. `AIL_allocate_file_sample` derives its length from `detectAudioSize` rather than from the call, so a lying header sets the slice end; `AIL_set_sample_file` passes a negative length and lands on the unknown-size path. Neither takes a file name, so neither is reachable from a data file. |
| XMIDI / MIDI | `AIL_init_sequence` -> `xmidiToSmf` (`src/engine/xmidi.zig:405 xmidiToSmf`) | Declared extents clamped to the buffer with saturating arithmetic; VLQ value saturates past 4 bytes and later continuation bytes are consumed without shifting in, keeping the cursor aligned (`src/engine/xmidi.zig:123 bytes_read`); FOR/NEXT loop stack fixed at 8 with a depth check (`src/engine/midi.zig:940 xmidi_loop_depth`); converted-SMF byte and event counts capped at the shared 256 MiB bound (`src/engine/xmidi.zig:108 max_converted_image_bytes`, `src/engine/xmidi.zig:251 max_events_in_conversion`). `Sequence.load` refuses a non-positive or past-256-MiB caller length before slicing (`src/engine/midi.zig:1812 root.max_file_load_bytes`). |
| BANK soundbank | `AIL_open_soundbank` (`src/api/v8.zig:690 AIL_open_soundbank`), `AIL_open_soundbank_v8` (`src/api/v8.zig:1155 AIL_open_soundbank_v8`), `MilesAddSoundBank` (`src/api/miles.zig:490 MilesAddSoundBank`) -> `loadFromMemory` (`src/engine/soundbank.zig:642 loadFromMemory`) | Tag and version are validated before any allocation; every offset read passes through the bounds-checked `rdU32` (`src/engine/soundbank.zig:293 rdU32`); metadata is NUL-terminated by an allocated sentinel. `meta_size` is checked after a path dupe and a registry reserve (`src/engine/soundbank.zig:652 dupeResolvedPathZ`, `src/engine/soundbank.zig:55 registryReserve`), so it is not validated before the first allocation; both of those are sized by the caller's path, not by file content. |
| Bank asset path | `AIL_sound_asset_info` (`src/api/v9.zig:219 AIL_sound_asset_info`) -> `soundAssetInfo` (`src/engine/soundbank.zig:582 soundAssetInfo`) | Writes `*<bank file name><sound file name>` into a caller buffer that the ABI passes no size for, from two names that come out of the bank file. Bounded by the module instead: a pair over `max_asset_path_bytes` is reported unresolved and nothing is written (`src/engine/soundbank.zig:227 max_asset_path_bytes`). `AIL_sound_asset_filename` (`src/api/v8.zig:1073 AIL_sound_asset_filename`) is a no-op stub. |
| Event bytecode | `AIL_next_event_step` (`src/api/v8.zig:670 AIL_next_event_step`) -> `nextStep` (`src/engine/event.zig:686 nextStep`) | Step type is range-checked before the enum conversion, the header chain is depth-limited, and string copies refuse to pass `wlimit` (`src/engine/event.zig:492 copyString`). |
| DLS container | `AIL_extract_DLS` / `AIL_find_DLS` / `AIL_list_DLS` / `AIL_merge_DLS_with_XMI` / `AIL_filter_DLS_with_XMI` (`src/api/dls.zig:106 AIL_filter_DLS_with_XMI`) | Pointer images capped at 256 MiB (`src/engine/dls_container.zig:85 max_ptr_image_size`); merged image size checked with `std.math.add`. `AIL_list_DLS` takes a pointer with no length and derives one from the header, so a lying RIFF size would otherwise drive a scan past the caller's buffer; only a 64 KiB prefix of the declared image is dereferenced (`src/api/dls.zig:418 list_dls_scan_limit`, `src/api/dls.zig:423 AIL_list_DLS`). The `cmemdup` paths read up to the declared 256 MiB from a bare pointer. |
| DLS / SF2 soundfont load | `AIL_DLS_load_file` (`src/api/dls.zig:23 AIL_DLS_load_file`), `AIL_DLS_load_memory` (`src/api/dls.zig:139 AIL_DLS_load_memory`) | The VFS read is capped by the shared 256 MiB cap; the memory form takes a declared size and rejects only what exceeds `maxInt(c_int)`. Before either form reaches TinySoundFont, `validateSf2Hydra` (`src/engine/midi.zig:426 validateSf2Hydra`) requires every hydra index tsf dereferences to name a record inside its table in ascending order, including the GenSampleID sample index tsf itself does not bound-check, and every sample header's start/end and loop points to lie inside the first `smpl` chunk (with the signed Start/End/StartLoop/EndLoop address offsets bounded to the same length), since tsf trusts those extents at render time; the parse itself remains delegated to TinySoundFont. |
| WAV cue markers | `AIL_WAV_marker_count` (`src/api/v8.zig:219 AIL_WAV_marker_count`), `AIL_WAV_marker_by_index` (`src/api/v8.zig:228 AIL_WAV_marker_by_index`), `AIL_WAV_marker_by_name` (`src/api/v8.zig:240 AIL_WAV_marker_by_name`) | A full RIFF chunk walk over a length-less image, bounded by the same 256 MiB declared-size cap rather than by the caller's buffer. |
| WAV header | `AIL_WAV_info` (`src/api/digital.zig:1008 AIL_WAV_info`) -> `wavInfoBounded` (`src/engine/audio_detect.zig:252 wavInfoBounded`) | Also a length-less pointer. This one passes the declared-image ceiling explicitly rather than inheriting it, so a lying RIFF size stops at 256 MiB (`src/api/digital.zig:1017 max_declared_image_size`). |
| Event string enqueue | `MilesEnqueueEvent` (`src/api/miles.zig:193 MilesEnqueueEvent`), `MilesEnqueueEventByName` (`src/api/miles.zig:202 MilesEnqueueEventByName`), `MilesStartSoundInstance` (`src/api/miles.zig:260 MilesStartSoundInstance`) | The Miles event path is separate from `AIL_next_event_step` and reaches the same event decoder. The Miles fuzz harness covers it (`src/fuzz_native_test.zig:1723 test`). |
| SMF conversion and listing | `AIL_MIDI_to_XMI` (`src/api/midi.zig:202 AIL_MIDI_to_XMI`), `AIL_list_MIDI` (`src/api/midi.zig:232 AIL_list_MIDI`) | `AIL_list_MIDI` has a 14-byte header floor and refuses a `midi_size` past the shared bound before slicing (`src/api/midi.zig:244 max_file_load_bytes`); `AIL_MIDI_to_XMI` sizes its output from the caller-supplied input length, capped at the shared bound (`src/api/midi.zig:215 max_file_load_bytes`). |
| File type sniffing | `AIL_file_type` (`src/api/file.zig:19 AIL_file_type`), `AIL_file_type_named` (`src/api/v8.zig:415 AIL_file_type_named`) -> `detectFileType` (`src/engine/audio_detect.zig:170 detectFileType`) | Walks WAV/AIFF/MIDI/MP3/OGG/FLAC headers of a caller buffer. The SMF sniffer `AIL_init_sequence` reaches is bounded by the 16 MiB streaming sentinel (`src/engine/audio_detect.zig:17 streaming_sentinel_size`), not by the 256 MiB declared-image cap the DLS pointer path uses. |
| Handle-named stream | `AIL_open_stream` (`src/api/stream.zig:30 AIL_open_stream`) -> `handleFromStreamName` (`src/api/stream.zig:139 handleFromStreamName`), `readRiffFromHandle` (`src/api/stream.zig:164 readRiffFromHandle`) | A filename of form two-or-four backslashes plus decimal is parsed as a raw Win32 handle integer and `ReadFile`d from its current position; handle stays caller's. Refused unless `GetFileType` reports a disk file, so a pipe/console/device handle value is not consumed as RIFF bytes. Bounded only by RIFF body check (`src/api/stream.zig:169 BadRiffSize`, 256 MiB). A handle-shaped name never reaches filesystem branch. |
| In-memory decompress | `AIL_decompress_ASI` (`src/api/rib.zig:874 AIL_decompress_ASI`) -> `ma_decoder_init_memory` (`src/api/rib.zig:898 ma_decoder_init_memory`) | Length-carrying image decoded by vendored miniaudio to PCM WAV. Decoded output in `all_pcm` (`src/api/rib.zig:913 all_pcm`) is capped at the shared 256 MiB file-load bound, so a small compressed image cannot expand without limit; decoder length hint reservation capped at same bound (`src/api/rib.zig:928 hint`). Same hint cap on `decodeWavToPcm` path at half bound (`src/engine/audio_encoding.zig:303 hint`). |
| ADPCM / ASI compress and decompress | `AIL_compress_ADPCM` (`src/api/digital.zig:1110 AIL_compress_ADPCM`), `AIL_decompress_ADPCM` (`src/api/digital.zig:1159 AIL_decompress_ADPCM`), `AIL_compress_ASI` (`src/api/rib.zig:843 AIL_compress_ASI`) | All three cap the declared source at 256 MiB before reading it (`src/api/digital.zig:1115 max_file_load_bytes`, `src/api/digital.zig:1169 max_file_load_bytes`, `src/api/rib.zig:850 max_file_load_bytes`); `AIL_decompress_ADPCM` also caps the samples-derived output. `AIL_compress_DLS` (`src/api/dls.zig:305 AIL_compress_DLS`) always fails and reads nothing. |
| Legacy stream open | `AIL_open_stream_ex` (`src/api/stream.zig:13 AIL_open_stream_ex`) | v3-only spelling (in `never_export` at `src/main.zig:910 AIL_open_stream_ex`); forwards to `AIL_open_stream`, so same caps as Audio file row. `AIL_open_stream_by_sample` is likewise never exported and is a null stub. |
| Redbook (CD) device | `AIL_redbook_open` (`src/api/redbook.zig:6 AIL_redbook_open`), `AIL_redbook_eject` (`src/api/redbook.zig:58 AIL_redbook_eject`) | Software emulation only: no drive is opened, `trackCount` is always 0 (`src/engine/redbook.zig:102 trackCount`), eject/retract are no-ops. No file, device, or network surface; `drive` index is logged and otherwise ignored. |
| MP3 frame walk | `AIL_inspect_MP3` (`src/api/v7.zig:831 AIL_inspect_MP3`), `AIL_enumerate_MP3_frames` (`src/api/v7.zig:851 AIL_enumerate_MP3_frames`) | Frame walk bounded by image, not by a frame count (`src/engine/mp3.zig:196 enumerateFrames`). |

Amplification and quota notes: there is no rate limit, process quota, or
frame-count cap anywhere in the module; the per-allocation caps named here
and in section 7 are the only bounds. The whole-file reads scale with the input. The 256 MiB
cap is per allocation, not a process ceiling: `AIL_merge_DLS_with_XMI` sums two
capped images but refuses a merged size past the bound, so its single `malloc`
(`src/api/dls.zig:511 std.math.add`, `src/api/dls.zig:526 std.c.malloc`) stays
within it, and
`AIL_file_read` holds one copy of the file at once
(`src/root.zig:534 fileCallbackReadAllMalloc`). The one
amplifying reservation, the XMIDI event list, is capped rather than sized from
the chunk: `ensureTotalCapacity` takes `@min(evnt.len / 2, max_preallocated_events)`
(`src/engine/xmidi.zig:242 ensureTotalCapacity`) against a 64K-event ceiling
(`src/engine/xmidi.zig:99 max_preallocated_events`), and the list grows on
demand past the cap. Mixer buses are the one caller-loop registry now
count-capped per driver: 64 buses
(`src/engine/digital.zig:735 max_mixer_buses`), enforced in `allocateBus`
(`src/engine/digital.zig:1004 max_mixer_buses`); no per-bus release exists,
only `freeAllBusses` (`src/engine/digital.zig:1036 freeAllBusses`), so the
cap is what bounds the node graph against an allocate loop. The 256 MiB
bounds are single-sourced from `root.max_file_load_bytes`
(`src/utils/limits.zig:15 max_file_load_bytes`): declared-image
(`src/engine/audio_detect.zig:24 max_declared_image_size`), pointer-image
(`src/engine/dls_container.zig:85 max_ptr_image_size`), and converted-SMF
(`src/engine/xmidi.zig:108 max_converted_image_bytes`) caps are taken from
it, not restated, and a comptime assert holds declared-image equal to it
(`src/root.zig:158 max_declared_image_size`), so the copies cannot drift
apart silently.

## 3. Environment boundary

Four environment names are read, each through the process environment rather
than any validated config file: `OPENMILES_DEBUG` and `OPENMILES_LOG_PATH`
everywhere, `TMPDIR` on POSIX only, and `TMP`/`TEMP` on Windows only through
`GetTempPathW` (which falls back to the system profile directory). `TMPDIR`
and `TMP`/`TEMP` are never read on the same platform. Each configured value is
checked before use, and a rejected one is reported on stderr with the reason;
the Windows temp path is the platform call's own result, checked for length
and UTF-8 convertibility at `src/api/rib.zig:207 GetTempPathW`.

- `OPENMILES_DEBUG` (`src/utils/logger.zig:267 GetEnvironmentVariableW`):
  enables verbose logging, capped at 64 MiB (`src/utils/logger.zig:16 max_log_bytes`).
  Debug builds enable it by default (`src/utils/logger.zig:124 builtin.mode`), so
  a debug build in a shared directory discloses asset names, file paths, and
  internal state to any local user who can read the file. A value outside the
  documented set is refused rather than read as off, so a typo cannot silently
  suppress the only trace a failure leaves (`src/utils/logger.zig:86 parseDebugFlag`).
- `OPENMILES_LOG_PATH` (`src/utils/logger.zig:287 GetEnvironmentVariableW`):
  chooses the debug log file. Unset, empty, or 1024 bytes or longer keeps
  `openmiles.log` in the current directory. A path the process can write is
  otherwise followed, so the log can be placed outside a shared game directory.
- `TMPDIR` (`src/api/rib.zig:247 TMPDIR`): the non-Windows directory the
  in-memory ASI image is written to. Any process that can set the game
  process's environment chooses where a PE image is written and loaded from.
  A `TMPDIR` that is empty, too long, or relative is refused
  (`src/api/rib.zig:286 reportTempDir`), and a set one that does not exist falls
  through to the cwd-relative `./om_asi_*.dll` form
  (`src/api/rib.zig:461 om_asi_`), which lands in the game directory instead.
  Unmitigated.
- `GetTempPathW` (`src/api/rib.zig:207 GetTempPathW`): on Windows, `TEMP` is
  per-user, so the write is confined to the user's own profile. A directory that
  leaves no room for the file name under `MAX_PATH`, which the long-path opt-in
  and not the process decides, falls back to the game directory rather than
  failing to load the image (`src/api/rib.zig:184 pathFitsUnitLimit`). Every
  fall back to the game directory, the resolved directory being absent,
  too full for the name, or unwritable alike, is reported on stderr
  (`src/api/rib.zig:286 reportTempDir`) and not only through the debug log, so
  the choice an environment made is visible to whoever is running the game.
- No registry, no network configuration, no service installation, no scheduled
  job, no IPC endpoint.

A run that exports `OPENMILES_DEBUG` also gets the effective configuration on
stderr, once, whether the value asked for the log on or off
(`src/utils/logger.zig:433 echoConfigOnce`). The `off` case is the one with no
log to read the answer out of. What the line carries is the build mode, the
`mss_version` the image was built for, and the log path: no secret, since the
only values the library takes are paths and a boolean, and the path is scrubbed
of control characters first (`src/utils/logger.zig:379 writeConfigLine`).

## 4. Deployment artifact boundary

Four entry points load plugin code. Three end at the same
`Provider.load` choke point, which hands the path to the OS loader; the
fourth takes a function pointer directly and never touches a path. A v3 or
v4 build (`-Dmss-version` below `first_plugin_version`,
`src/root.zig:57 first_plugin_version`) runs neither directory scan below.

1. `AIL_startup` (`src/api/digital.zig:19 AIL_startup`) reaches `startup()`,
   which scans the current working directory: `loadApplicationProviders(".")`
   (`src/root.zig:1057 loadApplicationProviders`).
2. `AIL_set_redist_directory` (`src/api/digital.zig:81 AIL_set_redist_directory`)
   records a game-supplied directory, and `loadAllAsi` scans it
   (`src/engine/digital.zig:1087 loadAllAsi`), called on a directory change
   (`src/root.zig:1709 loadAllAsi`) and again when a digital driver opens
   (`src/root.zig:2273 loadAllAsi`). The directory is not restricted to the game
   directory: the game names any path, so a redist directory pointing at a
   download or per-user shared folder extends plugin execution to every plugin
   extension found there.
3. `RIB_load_provider_library` (`src/api/rib.zig:626 RIB_load_provider_library`,
   and its stdcall alias `src/api/rib.zig:1008 RIB_load_provider_library_std`)
   gates a game-supplied path, answers a repeat load of an already-held module
   with that module, and otherwise calls `Provider.load` directly
   (`src/api/rib.zig:635 isSafeProviderLibraryPath`,
   `src/api/rib.zig:640 findLoadedProviderByPath`,
   `src/api/rib.zig:644 Provider.load`). This path is exported from v5 through
   v9 and is reachable from a stock game with no scan, no `AIL_startup`, and no
   redist directory configured. See [Plugin load without a scan](#4a-plugin-load-without-a-scan).
4. `RIB_load_static_provider_library` (`src/api/v7.zig:855 RIB_load_static_provider_library`)
   casts a caller-supplied pointer to `RIB_Main` and calls it
   (`src/api/v7.zig:874 callStaticRibMain`), then adopts the result as a
   provider. No path exists to gate: the pointer is the entry point. Exported
   from v6.5 (`src/main.zig:617 RIB_load_static_provider_library`).

Controls present, on both scans:

- Extension allowlist `.asi`, `.m3d`, `.flt` (`src/root.zig:805 isPluginExtension`).
- Filename rejection of `..`, `/`, `\`, a trailing dot or space, `:` (an NTFS
  named stream), and the DOS device names `CON`, `PRN`, `AUX`, `NUL`, `CLOCK$`,
  `COM1`-`COM9`, `LPT1`-`LPT9`, so a directory entry cannot escape the scan
  directory and cannot name a device the loader resolves instead of a file.
  The device name is matched after the path parser's own trailing-space strip,
  so `con .asi` is rejected as `CON` and not read as a file called `con `
  (`src/root.zig:957 isSafePluginFilename`).
- A rescan that finds an already-loaded module skips it, so one module is
  loaded once per process: `src/root.zig:1152 isPluginAlreadyLoaded` for the
  application list, and `src/root.zig:1166 isPluginLoadedAnywhere` for both
  scans, which searches the application list and the open driver's own list, so
  neither scan loads a module the other already holds.
- The loaded module runs in-process with the game's full authority. This is the
  original MSS design, and plugins are unsigned.

Gaps:

- No signature check, no allowlist of known plugins, no prompt. Any file with a
  plugin extension in the game directory, or in a directory the game points the
  redist search at, executes with game privileges.
- `Provider.load` refuses a final component that is a symlink (no-follow
  stat in `src/rib/provider.zig` `load`) before the loader sees the path, so
  a link in a scanned directory cannot redirect execution outside it.
- `Provider.load` resolves the path case-insensitively before loading
  (`src/rib/provider.zig:175 maybeResolveCaseInsensitivePath`), so an
  alternate-case name reaches whatever the resolver finds.
- Windows DLL search order applies to a relative path handed to the loader, so
  a plugin name that also exists in the system directory can resolve elsewhere
  than the directory named. Nothing in `Provider.load` pins the resolved path
  after resolution. The scans join a vetted basename onto their directory, and
  `RIB_load_provider_library` refuses bare, root-relative, and drive-relative
  forms (`src/root.zig:886 isSafeProviderLibraryPath`), which bounds but does
  not remove this for the remaining relative-with-directory forms.
- A loaded plugin registers RIB interfaces the module then calls back with data
  files. That is a privilege transition the model must name: a plugin's codec
  entry points run with the game process's full authority, and the module
  hands them pointers derived from untrusted files.
- Release emergence (build to user): tagged workflow attests zip before draft
  publish (`.github/workflows/release.yml:651 provenance`,
  `.github/workflows/release.yml:677 draft`), no inherited write token
  (`.github/workflows/release.yml:25 permissions`), tag validated pre-checkout
  (`.github/workflows/release.yml:69 TAG`). Local/CI builds unattested; zip
  has no Authenticode signature — attestation binds digest to workflow only.

## 4a. Plugin load without a scan

`RIB_load_provider_library` is a code-execution entry point. It performs no
directory scan, but it now takes the gate a scan gets for free, spelled out for
a whole game-supplied path:

| Control | Applies to a scan | Applies to `RIB_load_provider_library` |
|---------|-------------------|-------------------------------------------|
| Extension allowlist `.asi`/`.m3d`/`.flt` | `src/root.zig:805 isPluginExtension`, applied in `sortedPluginNames` (`src/root.zig:1037 isPluginExtension`) | Yes: `isPluginExtension` on the basename under either separator (`src/root.zig:956 isPluginExtension`); other extensions are refused before `Provider.load` |
| Filename safety: `..`, NTFS streams, DOS device names, trailing dot/space | `src/root.zig:957 isSafePluginFilename`, applied in `sortedPluginNames` (`src/root.zig:1038 isSafePluginFilename`) | Yes, on the basename (`src/root.zig:957 isSafePluginFilename`), plus a whole-path `..` refusal (`src/root.zig:949 indexOf`), a whole-path forbidden-codepoint refusal covering directory components (`src/root.zig:898 hasForbiddenCodepoint`), a colon refusal in any component but the drive prefix (`src/root.zig:907 rest`), and a per-component refusal of `.`, empty, and trailing-dot-or-space components (`src/root.zig:922 component`) that a scan does not need because it joins a vetted basename onto its directory |
| Anchored path (no OS search-order resolution) | Yes by construction: the scan joins the basename onto its directory | Yes: bare names, `.`/`..`-first, root-relative, drive-relative, and UNC forms are refused (`src/root.zig:935 first_sep`, `src/root.zig:861 path`); a relative path with a real first directory component is accepted |
| Already-loaded dedup, one module per process | `src/root.zig:1152 isPluginAlreadyLoaded`, `src/root.zig:1166 isPluginLoadedAnywhere` | Yes for a repeat: `findLoadedProviderByPath` returns the held module (`src/root.zig:1180 findLoadedProviderByPath`, called at `src/api/rib.zig:640 findLoadedProviderByPath`) instead of loading a second copy |
| Random exclusive temp file | `src/api/rib.zig:471 exclusive` | No: it never takes the in-memory image path at all |
| Adoption into a provider list | Scans adopt via `adoptPlugin` (`src/root.zig:1121 adoptPlugin`) | Yes: a fresh load is adopted into the application list (`src/api/rib.zig:656 adoptPlugin`) with one file reference, so a second call for the same path is answered with that module; each answer takes a `file_refs` reference (`src/root.zig:1180 findLoadedProviderByPath`) and only the free dropping the last one unpublishes and unloads it (`src/api/rib.zig:674 unpublishProvider`) |

| Function-pointer entry (no path) | N/A | `RIB_load_static_provider_library` bypasses every row above: it hands the caller's pointer straight to `RIB_Main` (`src/api/v7.zig:874 callStaticRibMain`). In-process caller trust is the only control; a data-built pointer is code execution with no gate to bypass. |

`Provider.load` itself still performs no path validation. It takes the basename
as the display name, resolves the path case-insensitively, and opens it
(`src/rib/provider.zig:162 load`). So the path checks live at the two scans and
at this gate, not in the shared choke point: a future caller of `Provider.load`
inherits none of them.

Assessment: the caller is inside the process and is trusted for memory safety
under the same rule as the rest of [Game process boundary](#1-game-process-boundary),
so this is the ABI contract rather than a remote vector. It stays listed as
threat #3, now Partial, because a game that builds an *anchored* plugin path
from a data file (a mod directory, a downloaded content folder, a save file)
still turns a data-controlled string into code execution with no signature
check in between; the gate removes the any-extension, any-path, and
repeat-load forms that made it strictly weaker than a scan. Residual gaps for
sec-review: freeing a driver-list provider through `RIB_free_provider_library` now unlinks it from
every live digital driver's list as well as the application list and startup
slot (`src/root.zig:1266 removeFirst`, via `unpublishProvider` at
`src/root.zig:1236 unpublishProvider`); the walk snapshots the driver table
and unlinks under `provider_mutex`, falling back to only the last driver
(`src/root.zig:1266 removeFirst`, via `lastDigitalDriver` at
`src/root.zig:1347 lastDigitalDriver`) only when that snapshot allocation
fails. A fresh direct load is now list-adopted and
refcounted (see table), so the repeat-load and enumeration forms of the gap
are closed.

## 5. In-memory ASI image boundary

`AIL_open_ASI_provider` (`src/api/rib.zig:398 AIL_open_ASI_provider`) takes a PE
image in memory, writes it to a temporary file, and loads it. It is in
`never_export` (`src/main.zig:888 never_export`): no shipped build exports it
(no reference DLL or SDK header names it), so a game loading `mss32.dll` by
name cannot reach it; only in-process callers/tests linking the symbol can.
Modelled here because the temp-write surface matters if that filter is lifted.
Do not treat this as a shipped entry point without re-checking that filter.

Controls present:

- The file name is `om_asi_<random>.dll` with 64 bits of entropy from
  `openmiles.randomNameBytes`, which draws from the run's seeded PRNG under a
  simulation and otherwise from `io.randomSecure`; failure to obtain entropy
  fails closed rather than falling back to a guessable name
  (`src/root.zig:2049 randomNameBytes`, called from
  `src/api/rib.zig:447 randomNameBytes`).
- The file is created with `.exclusive = true` (`src/api/rib.zig:471 exclusive`),
  so a planted name cannot be opened for overwrite and a race replacement loses.
- The file is deleted after the module is unloaded (`src/rib/provider.zig:255 deinit`).
  The removal goes through the same fault seam as the rest of the file I/O
  (`src/utils/fs_compat.zig:396 deleteFile`), so the locked-image case, where
  the file stays on disk for the life of the process, is a step a replay can
  reproduce rather than one that needs a real load to provoke.
- Orphaned images from a dead process are swept on each open, before the new
  image is created: `sweepOrphanTempImages` (`src/api/rib.zig:316 sweepOrphanTempImages`)
  deletes every regular file matching the exact
  `om_asi_<16 hex>.dll` name shape (`src/api/rib.zig:368 isTempImageName`) in
  the directory this open will use (temp dir, or cwd fallback). A live
  provider's loaded image cannot be deleted on Windows and survives the
  attempt, reported rather than forced; a game-owned file matching the exact
  shape would be deleted, which is why the shape is exact-length hex and
  nothing wider.

Gaps:

- A local process running as the same user can still list the temp directory and
  race between create and load. Windows would need a section-backed or
  `LOCKFILE_EXCLUSIVE` handle kept open across the load to close this.
- The `TMPDIR` environment input above chooses the directory.
- The non-Windows fallback writes `./om_asi_*.dll` into the current directory
  (`src/api/rib.zig:461 om_asi_`), which is the game directory and therefore a
  more visible location than a temp directory.
- The image is only checked for an `MZ` signature before being written and loaded
  (`src/api/rib.zig:396 raw`); no further validation is possible, since
  the caller wants arbitrary code to run.
- A repeated open of the same image is answered from the open-image registry
  (`src/rib/provider.zig:442 publishImage`) with the module already loaded, and
  the copy built for the repeat is unloaded before the open returns, so a retry
  leaves one module and one temp image rather than one of each per attempt. The
  key is the image's content, so it holds whatever the caller supplies; the
  registry is process state, not a trust decision, and the image behind an
  entry has been through the same checks as the first one.

## 6. Assets and impact

- **Host process integrity.** The DLL runs inside the game. A successful memory
  corruption in a parser is code execution as the game user, with whatever that
  user can reach: save files, the user's documents, the game directory, network
  sessions the game holds. This is the single highest-impact outcome.
- **Availability.** A crash in a decoder takes down the game. A crafted bank or
  XMIDI that allocates unboundedly takes down the machine's available memory.
- **Audio output.** Corrupted 3D or reverb state is a functional defect, not a
  security one.
- **Local confidentiality.** The debug log and the temp plugin file are the only
  places the module writes data it chose. Two exports also write to a
  caller-named path: `AIL_WAV_file_write` and `AIL_file_write`, both
  truncating creates. None of these holds credentials: OpenMiles stores no
  secrets or keys. The exposure is overwrite
  of a file the game user can write, not disclosure of one.
- **Captured microphone audio.** `AIL_open_input` (`src/api/input.zig:6 AIL_open_input`)
  opens a capture device (`src/engine/input.zig:28 init`); `AIL_set_input_state`
  (`src/api/input.zig:38 AIL_set_input_state`) starts or stops it; `AIL_input_info`
  (`src/api/input.zig:54 AIL_input_info`) hands a snapshot of the ~1 second capture
  ring to the caller. The module holds live mic PCM in process memory. Earlier
  revisions claimed it holds no user data of any kind; that was wrong for this
  asset. Consent is the OS device prompt only; the module has no indicator.
- **Caller buffers formatted present length (`AIL_sprintf`).** Up to 4096 bytes
  written with no destination length argument (`src/bindings/c_impl.c:38 AIL_SPRINTF_MAX`).
- **No remote assets, no network egress.** The module never opens a socket.

## 7. Mitigation map

| Control | Where | Covers |
|---------|-------|--------|
| Whole-file read cap, 256 MiB | `src/utils/limits.zig:15 max_file_load_bytes` | Oversized file allocation on every whole-file read path: the VFS branch checks it at `src/root.zig:507 max_file_load_bytes`, the direct branch at `src/root.zig:605 max_file_load_bytes`, and `AIL_file_read` before its `malloc` at `src/root.zig:672 max_file_load_bytes` |
| Whole-file read cap on the sample loader | `src/engine/digital.zig:1862 root.max_file_load_bytes` | Oversized audio file through `AIL_open_stream` / `AIL_quick_load` on the direct-filesystem branch; the VFS branch is covered by the shared cap above |
| Caller-length cap before slicing, 256 MiB | `src/engine/digital.zig:1892 root.max_file_load_bytes`, `src/engine/digital.zig:1904 root.max_file_load_bytes`, `src/engine/digital.zig:1942 root.max_file_load_bytes`, `src/engine/midi.zig:1812 root.max_file_load_bytes` | Lying `Sample.load`/`setAddress`/`loadStreamBuffer`/`Sequence.load` length past cap driving slice/decoder/audio-thread reads past caller buffer |
| Write-export length + `isSafeWritePath` refusal | `src/api/digital.zig:1035 max_file_load_bytes`, `src/api/file.zig:41 max_file_load_bytes`, `src/root.zig:851 isSafeWritePath` | Oversized write length reading past caller buffer; `..`, forbidden codepoints, DOS-device/NTFS-stream/trailing-dot-or-space basenames refused. Absolute path passing the gate still truncates |
| Quick-load-mem length cap, 256 MiB | `src/api/quick.zig:91 max_file_load_bytes` | `AIL_quick_load_mem`/`AIL_quick_load_named_mem` copying up to 4 GiB from bare pointer |
| Declared container size cap, 256 MiB | `src/engine/audio_detect.zig:24 max_declared_image_size` | Lying RIFF/FORM headers |
| Pointer image cap, 256 MiB | `src/engine/dls_container.zig:85 max_ptr_image_size` | Lying DLS container sizes over bare pointers |
| Bounds-checked offset read | `src/engine/soundbank.zig:293 rdU32` | Every BANK offset and count |
| Bank asset-path cap, MAX_PATH | `src/engine/soundbank.zig:227 max_asset_path_bytes` | A bank naming a sound with an arbitrarily long file name writing past a game buffer sized from the requirement `AIL_sound_asset_info` returned |
| ELF wrong-class/wrong-endian refusal + dynamic-section walk bounded by the image | `src/utils/dynlib.zig:155 native_class`, `src/utils/dynlib.zig:160 native_data`, `src/utils/dynlib.zig:185 dyn_entries` | A plugin image of the other ELF class/byte order read through native casts into garbage bounds; a plugin image with no `DT_NULL` inside its mapping driving the relocation scan past the end of the map |
| Bounded `AIL_list_DLS` scan, 64 KiB | `src/api/dls.zig:418 list_dls_scan_limit` | A lying DLS header size driving a scan past a length-less caller pointer |
| Saturating cursor arithmetic and clamped chunk ends | `src/engine/xmidi.zig:405 xmidiToSmf` | Lying XMIDI chunk sizes |
| XMIDI event pre-allocation ceiling, 64K events | `src/engine/xmidi.zig:99 max_preallocated_events` | A file-controlled EVNT chunk sizing a multi-gigabyte reservation |
| Fixed loop stack with depth check | `src/engine/midi.zig:941 xmidi_loop_stack` | XMIDI FOR/NEXT recursion |
| Per-buffer XMIDI jump budget, 256 | `src/engine/midi.zig:851 max_xmidi_jumps_per_buffer` | A zero-frame FOR/NEXT body spinning the audio thread; a full loop stack degrades to a log line rather than an out-of-bounds write |
| Unpredictable exclusive temp file | `src/api/rib.zig:471 exclusive` | Temp-file pre-planting and name race |
| Orphan temp-image sweep on open, exact shape only | `src/api/rib.zig:316 sweepOrphanTempImages`, `src/api/rib.zig:368 isTempImageName` | Dead-process temp images accumulating; a wider glob would delete game-owned files, and a symlink with the orphan shape would delete its target. Sweep skips non-regular files (`src/api/rib.zig:331 file`), so a symlink with that shape is never unlinked through |
| Driver-list unlink on provider free, every live driver | `src/root.zig:1266 removeFirst` | Freed scan module handed out again or freed twice from any live driver's list; snapshot failure falls back to the last driver (`src/root.zig:1266 removeFirst`) |
| Release attested pre-publish, draft, fail-on-unmatched | `.github/workflows/release.yml:651 provenance`, `.github/workflows/release.yml:677 draft` | Substituted/stale zip unverifiable; SHA256SUMS proves consistency, not origin |
| Token minimization, tag validation | `.github/workflows/release.yml:25 permissions`, `.github/workflows/release.yml:69 TAG` | Build job gaining write scopes; dispatch tag steering publish |
| Redist rescan only on an actual path change | `src/root.zig:1694 unchanged` | Repeated directory walks and double plugin loads from a game that re-sets the same redist path |
| Redist path length refusal, MAX_PATH (260 UTF-16 units, 780 bytes UTF-8) | `src/root.zig:1663 redistPathFits` | An overlong redist path stored as its byte prefix, moving the plugin search to a parent directory the game never named; refusal keeps the previous directory and loads nothing |
| Bank registry returns the loaded bank for a repeated path | `src/engine/soundbank.zig:112 registryAcquireBySource` | Duplicate copies of one bank accumulating on reload |
| Stream ring depth clamped to the SDK range | `src/engine/stream_buffer.zig:129 clamped` | Caller-supplied buffer count turning into an oversized ring |
| Mixer bus count capped per driver, 64 | `src/engine/digital.zig:735 max_mixer_buses`, `src/engine/digital.zig:1004 max_mixer_buses` | `AIL_allocate_bus` loop holding one node-graph sound group per call for the driver's life (no per-bus release, only `freeAllBusses` at `src/engine/digital.zig:1036 freeAllBusses`) |
| 256 MiB bounds single-sourced, comptime equality assert | `src/utils/limits.zig:15 max_file_load_bytes`, `src/root.zig:158 max_declared_image_size` | Declared/pointer/converted caps drifting apart as independent literals |
| Plugin extension allowlist and separator rejection | `src/root.zig:805 isPluginExtension` | Directory traversal in the CWD plugin scan |
| Direct provider-load path gate: anchored `.asi`/`.m3d`/`.flt`, no `..`/forbidden codepoint/NTFS stream in any component/DOS device/UNC/`.`-or-empty-or-trailing-dot-or-space component, already-loaded dedup | `src/root.zig:886 isSafeProviderLibraryPath`, `src/api/rib.zig:635 isSafeProviderLibraryPath`, `src/root.zig:1180 findLoadedProviderByPath` | A data-built path reaching `RIB_load_provider_library` as an arbitrary extension, a search-order-relative or UNC name, a traversal/codepoint/stream/device name, or a second copy of a held module |
| Log-record forge neutralization: CR/LF/ESC/C1/bidi controls in names scrubbed, only the call-site terminator survives | `src/utils/logger.zig:459 sanitizeText`, `src/utils/logger.zig:496 neutralizeCodepoint`, `src/utils/logger.zig:658 formatRecord` | A crafted asset/VFS name forging a second log line or driving a terminal escape when the debug log is read |
| Step-type range check, header depth limit, `wlimit`-bounded string copies | `src/engine/event.zig:492 copyString` | Crafted event bytecode |
| Vendored-header provenance gate (40-hex commit, approved host and repository, digest, SBOM in lint) | `scripts/check_vendored.py:65 COMMIT_RE`, `scripts/check_vendored.py:105 SOURCE_HOSTS`, `scripts/check_vendored.py:106 SOURCE_REPOS` | Swapped header shipping silently. Digest proves bytes, not origin; commit+host+repo bind reviewed upstream. Rewriting digests to match is a reviewed-diff gate, not prevented by code alone. |
| Capture ring bounded, pre-allocated, no allocation on audio thread | `src/engine/input.zig:21 max_buffer_bytes`, `src/engine/input.zig:111 captureCallback` | Unbounded mic retention, callback allocator stall. Does not mitigate consent/privacy. |
| Handle-stream RIFF size rejection, 256 MiB | `src/api/stream.zig:169 BadRiffSize` | Handle-named stream allocating past cap from lying RIFF body. Handle itself is caller-trusted. |
| `AIL_sprintf` output ceiling, 4096 | `src/bindings/c_impl.c:38 AIL_SPRINTF_MAX` | Unbounded formatted output length. Does not bound destination buffer; ABI passes no length. |
| Log cap, 64 MiB | `src/utils/logger.zig:16 max_log_bytes` | Unbounded debug log growth (capped on disk) |
| `AIL_mem_write` owned-growth cap, 256 MiB | `src/api/v8.zig:649 max_file_load_bytes` | Owned in-memory stream doubling realloc past the file-load bound; close copy in `AIL_mem_close` then bounded by capped length |
| ADPCM/ASI compress+decompress declared-size caps, 256 MiB | `src/api/digital.zig:1115 max_file_load_bytes`, `src/api/digital.zig:1169 max_file_load_bytes`, `src/api/rib.zig:850 max_file_load_bytes` | Header-derived `data_len`/`samples` driving slice reads or output allocation past the bound |
| Decoder length-hint reservation capped at decoded bound | `src/api/rib.zig:928 hint`, `src/engine/audio_encoding.zig:303 hint` | Header claiming hours of PCM in a kilobyte image driving `ensureTotalCapacity` to commit the claimed extent up front; append loop alone never bounded the reservation |
| Miles event-variable name caps | `src/engine/miles_events.zig:43 max_vars_per_system`, `src/engine/miles_events.zig:231 max_event_variables` | Distinct game/bank-supplied variable names growing one owned key per name for process life; new names refused past cap, updates to stored names still work |
| Whole-file write sync before success report | `src/utils/fs_compat.zig:234 writeAll` | `close` is void, so failed flush at close reading as stored bytes for `AIL_file_write`/WAV/temp-image writers reporting through this return |
| Fuzz harness over every export that takes input | `src/fuzz_all_test.zig:35 test` | Regression coverage on the export surface |
| Native-path fuzz harness | `src/fuzz_native_test.zig:245 test` | Regression coverage on non-Windows paths |
| Miles event-enqueue fuzz harness | `src/fuzz_native_test.zig:1723 test` | Crafted event strings driving the instance list, the cache and persist sets, and the per-label caps |
| Export-parity and unit suites | `src/main_test.zig:25 test`, `src/api_coverage_test.zig:45 test` | ABI regressions |

Single points of failure:

- `fileCallbackReadAll` (`src/root.zig:518 fileCallbackReadAll`) is the only
  place a VFS-reported file length becomes an allocation. It re-checks
  `max_file_load_bytes` itself (`src/root.zig:507 max_file_load_bytes`)
  rather than inheriting a cap from `readWholeFile`
  (`src/root.zig:588 readWholeFile`), which returns the VFS result at
  `src/root.zig:594 fileCallbackReadAll` before reaching its own direct-path
  check at `src/root.zig:605 max_file_load_bytes`. That duplication is
  deliberate but is the thing to re-verify: a cap added to `readWholeFile`
  alone would leave the VFS boundary open, and a new whole-file read path that
  skips this function inherits no cap.
- `Provider.load` (`src/rib/provider.zig:162 load`) is the single choke point for
  every code-execution path, whether the module came from disk or from the temp
  file.
- The C ABI shape itself: several exports take `(pointer, length)` with no way to
  validate the length, so those calls are only as safe as the game.

## 8. Abuse cases

Business-logic abuse, not memory corruption: a caller inside the process that
behaves correctly but against the module's interest. The module has no
process quota, rate limit, or per-session budget; the count caps named
below (banks, mixer buses) bound individual registries, not the process.

- **Aggregate bank memory is count-capped, not byte-capped, across distinct
  files.** The 256 MiB cap is per whole-file read, not per process. The bank
  registry now refuses a new distinct bank past 256 loaded
  (`src/engine/soundbank.zig:40 max_loaded_banks`, enforced in
  `src/engine/soundbank.zig:76 max_loaded_banks`), so the slot count is
  bounded; the bytes behind those 256 slots are not — 256 held banks retain
  256 parsed metadata blocks (`src/engine/soundbank.zig:247 meta`), each up
  to the per-read cap. Repeating the *same* file does not accumulate: a
  second load of one path returns the already-loaded bank
  (`src/engine/soundbank.zig:112 registryAcquireBySource`), so the residual
  abuse needs 256 distinct paths and keeping every handle open.
- **A redist directory pointed at a shared or download folder widens plugin
  execution.** `AIL_set_redist_directory` (`src/api/digital.zig:81 AIL_set_redist_directory`) records whatever the game passes and
  `loadAllAsi` (`src/engine/digital.zig:1087 loadAllAsi`) loads every plugin
  extension it finds there. The game is not restricted to its own directory, so
  a game that honours a per-user or downloaded content path is a plugin
  execution path the user did not install. The rescan-on-change check
  (`src/root.zig:1694 unchanged`) bounds the work to a directory that actually
  changed, so a game that re-sets the same path each time does not re-walk it,
  but a game that alternates between two paths re-walks both.
- **Write-path abuse through `AIL_WAV_file_write`.** The export creates or
  truncates a caller-named file (`src/api/digital.zig:1068 createFileTruncating`). A game
  that builds the name from a level or save name turns a data-file-controlled
  string into a path: `isSafeWritePath` refuses `..`, forbidden codepoints, and
  DOS-device/NTFS-stream/trailing-dot-or-space basenames
  (`src/api/digital.zig:1036 isSafeWritePath`, `src/root.zig:851 isSafeWritePath`), but an absolute or plain caller-chosen
  name without `..` still truncates. The caller is in-process, so this is a confused-deputy case
  rather than a remote one: the module becomes the write primitive for a string
  it did not validate.
- **Write-path abuse through `AIL_file_write`** (same shape, arbitrary bytes):
  the export truncates a caller-named file (`src/api/file.zig:49 createFileTruncating`)
  with no extension allowlist, so a data-built name reaches arbitrary bytes
  where `AIL_WAV_file_write` reaches only a WAV. Ranked below the WAV form
  only because both need the same confused-deputy game.
- **No client-side-only enforcement exists to trust.** Nothing in this module
  is a browser or a wire protocol: there is no client, so the "trust the client
  to enforce" class does not apply. The nearest equivalent is the game trusting
  the module's own validation, which is why the parser bounds listed in
  [Mitigation map](#7-mitigation-map) are the whole of the file-input
  defence.
- **Microphone capture without module consent.** Any in-process caller reaching
  `AIL_open_input` (`src/api/input.zig:6 AIL_open_input`) and `AIL_set_input_state`
  (`src/api/input.zig:38 AIL_set_input_state`) can start capture and read PCM via
  `AIL_input_info` (`src/api/input.zig:54 AIL_input_info`); only gate is OS capture
  prompt for host process. A game or plugin never meant to record inherits the mic.
- **Unbounded work per call, bounded work per process.** Stream ring depth is
  clamped to the SDK range (`src/engine/stream_buffer.zig:129 clamped`), and
  mix operations are capped (`src/api/digital.zig:765 max_mix_operations`), but
  a caller can still make a decode take arbitrarily long by naming an
  arbitrarily long file within the 256 MiB cap, with no timeout anywhere in
  the module.
- **Mixer-bus exhaustion is now bounded.** Before the cap, an
  `AIL_allocate_bus` loop (`src/api/v9.zig:263 AIL_allocate_bus`) grew the
  per-driver bus list without bound, one sound group per call, releasable
  only by `AIL_free_all_busses`. Allocation now stops at 64 per driver
  (`src/engine/digital.zig:735 max_mixer_buses`); past it, `allocateBus`
  returns null (`src/engine/digital.zig:1004 max_mixer_buses`). Residual:
  the cap is per driver, not per process, so multiple drivers multiply it,
  and 64 held groups are still retained until freed.
- **Three blocking calls can hang the calling thread with no timeout.** Each
  hands control to code outside this module and can block for as long as that
  code does:
  - `LoadLibraryW` (`src/utils/dynlib.zig:293 open`). A plugin whose `DllMain`
    blocks, or one importing a DLL that blocks on load, never returns.
  - `ma_device_init` (`src/engine/input.zig:44 init`). A capture device another
    process holds exclusively can leave the open outstanding.
  - `FindFirstFileW` (`src/utils/fs_compat.zig:51 maybeResolveCaseInsensitivePath`).
    A network-mounted or otherwise unresponsive directory blocks the rescan
    that calls it.

  Each reports its own failure through `AIL_last_error` and a log line once it
  does return, and `LoadLibraryW`'s cause is now carried as a Win32 code
  rather than a bare "File not found"; none of them is bounded in time. There
  is no timeout knob anywhere in the module, so there is no configured value to
  read and none is invented here: a bound needs the call moved to a worker
  thread and joined, which changes what a game observes (a call that returns
  late rather than a call that returns an error) and is a design decision, not
  a patch. The proposed default, if one is added, is 5 s for the plugin load
  and 2 s for the device open and the directory walk, each logging the timeout
  and the operation it abandoned.

## 9. Response readiness

- Security-relevant events leave one trace: the `openmiles.log` debug log, which
  is off by default in release builds. There is no audit record of which bank,
  soundbank, or plugin image was loaded, and no record of a failed load beyond a
  log line.
- The intake half of a disclosure path is documented, the response half is not.
  [SECURITY.md](../SECURITY.md) names the channel (a private GitHub security
  advisory), the report contents it wants, the supported-version policy, and an
  explicit in-scope and out-of-scope list; `CONTRIBUTING.md` requires a landed
  change to carry a changelog entry, tests, and a `docs/API_STATUS.md` update.
  What is undefined is the timeline: SECURITY.md states there is no disclosure
  deadline or embargo policy yet, and no owner or triage SLA is set anywhere in
  the repository. A previous revision of this model claimed no path existed at
  all, which SECURITY.md contradicted; the accurate statement is that triage
  priority is documented and timing is not.

## Unmitigated threats, ranked

1. Unsigned plugin execution from the game directory (`src/root.zig:1057 loadApplicationProviders`),
   and from any directory the game hands to `AIL_set_redist_directory`
   (`src/engine/digital.zig:1087 loadAllAsi`). Inherent to the compatibility
   target; a documented deployment note is the available mitigation.
2. `RIB_load_provider_library` loads a game-named anchored plugin path as code
   (`src/api/rib.zig:626 RIB_load_provider_library`). The path gate and
   already-loaded dedup now match a scan
   (`src/root.zig:886 isSafeProviderLibraryPath`,
   `src/root.zig:1180 findLoadedProviderByPath`); what remains is unsigned code
   execution from a data-built anchored path and, only on the snapshot-failure
   fallback, a driver-list entry in a non-last driver's list that
   `RIB_free_provider_library` does not remove. See
   [Plugin load without a scan](#4a-plugin-load-without-a-scan).
3. `AIL_WAV_file_write` truncates and overwrites a caller-named path
   (`src/api/digital.zig:1068 createFileTruncating`) with no extension check and no
   append; oversized length and `isSafeWritePath`-refused names are refused
   (`src/api/digital.zig:1035 max_file_load_bytes`, `src/root.zig:851 isSafeWritePath`), but an absolute
   caller-chosen path still truncates. A hostile in-process caller already has the
   game's authority, so the exposure is to a buggy or confused game writing
   over a file it did not mean to name.
4. `AIL_file_read` writes the whole file into a caller-supplied `dest` with a raw
   `@memcpy` and no length argument (`src/root.zig:693 std.c.malloc` path and the
   `dest` branch above it), so a game that hands in a short buffer has it
   overrun by the file length. The ABI passes no destination capacity, so this
   cannot be closed inside the module. `AIL_file_read_info`
   (`src/api/v9.zig:111 AIL_file_read_info`) forwards to the same write.
5. The number of loaded banks is capped (`src/engine/soundbank.zig:40 max_loaded_banks`):
   a new distinct bank past 256 loaded is refused, so a caller handed an
   unbounded stream of distinct `.BANK` files cannot grow the registry without
   bound. Each bank's metadata block is still retained for as long as it is
   held, and per-read 256 MiB is not a process budget for the bytes behind them.
6. No frame-count or duration limit on MP3 enumeration
   (`src/engine/mp3.zig:196 enumerateFrames`): bounded by the caller's loop, not
   by the module.
7. `TMPDIR` chooses the directory the ASI image is written to
   (`src/api/rib.zig:247 TMPDIR`).
8. Debug logging of paths and asset names. A log created fresh is owner-only
   (`0600` on POSIX; `src/utils/logger.zig:158 log_file_permissions`), so a
   second local user cannot read it; a log file that already existed keeps the
   permissions it was created with.
9. The `AIL_mem_*` in-memory stream family (`src/api/v8.zig:503 AIL_mem_close`)
   copies the whole stream into a second `malloc` on close. Owned growth is
   now capped at 256 MiB in `AIL_mem_write` (`src/api/v8.zig:649 max_file_load_bytes`),
   so the close copy is bounded by that cap for owned streams; a view over
   caller memory (`AIL_mem_open` / `AIL_mem_create_from_existing`) is sized by
   the caller's pointer+length and is not capped. The residual is the
   caller-length shape of threat 10, not an unbounded grow.
10. Residual (snapshot-failure form only): freeing a driver-list provider
    through `RIB_free_provider_library` now unlinks it from every live
    driver's list (`src/root.zig:1266 removeFirst`, via `unpublishProvider` at
    `src/root.zig:1236 unpublishProvider`); only when the driver-table
    snapshot allocation fails does it fall back to unlinking only the last
    driver (`src/root.zig:1266 removeFirst`, via `lastDigitalDriver` at
    `src/root.zig:1347 lastDigitalDriver`), so a provider adopted into a
    non-last driver's list (`DigitalDriver.init` direct form) would still
    keep a freed entry on that path.

## Threats per boundary (STRIDE)

Concrete classes, tied to the boundaries above. A class absent for a
boundary means no entry point in the code makes it applicable.

- Game to DLL (section 1): spoofing, tampering, elevation not applicable
  in-process; caller holds game authority (threat 10). Repudiation absent,
  no audit record (section 9). Disclosure: `AIL_file_read` unbounded dest
  copy. DoS: audio-thread callbacks, timer thread.
- File or VFS to DLL (section 2): tampering is whole surface; file-controlled
  lengths reach bounds chokepoints (`rdU32`, `copyString`, declared caps) or,
  for vendored decoders, none in this tree. DoS: per-read 256 MiB caps bound
  one allocation, not process (section 8). Disclosure: length-less pointer
  APIs reading to header-declared bound past caller buffer.
- Environment to process (section 3): tampering via TMPDIR/TMP/TEMP (threat
  12); disclosure via OPENMILES_DEBUG + OPENMILES_LOG_PATH (threat 11).
- Deployment artifact (sections 4, 4a, 5): elevation is defining threat,
  unsigned plugin code runs as game user (threats 2, 3). Tampering: temp-image
  write, sweep deletes by name shape. Spoofing: case-insensitive or symlink
  resolution in Provider.load reaches other file. DoS: blocking DllMain.
- Build to user (threat 13): tampering/spoofing via substituted zip;
  attestation before draft publish is control, non-tagged builds none.

## History the code already demonstrates

Fixed classes likely to recur where same shape survives:

- Unbounded registries refilled by distinct inputs. Bank registry capped at
  `src/engine/soundbank.zig:40 max_loaded_banks`; provider lists deduped after
  repeat loads accumulated `src/root.zig:1180 findLoadedProviderByPath`;
  mixer buses capped per driver at `src/engine/digital.zig:735 max_mixer_buses`
  after an allocate loop could grow the node graph without per-bus release.
  Miles event variables capped per system (`src/engine/miles_events.zig:43 max_vars_per_system`).
- Header-declared sizes trusted past bare pointer. Bounded by type across
  DLS/WAV pointer paths (section 2); new length-less export reopens it.
  Same shape in reservations: decoder-reported PCM length now capped before
  `ensureTotalCapacity` on both decode paths (`src/api/rib.zig:928 hint`,
  `src/engine/audio_encoding.zig:303 hint`); uncapped append-loop caps did not
  bound upfront reservation.
- Temp/plugin path validation arriving after loader. Exclusive owner-only
  temp creation, sweep, `isSafeProviderLibraryPath` post-date `Provider.load`
  `src/rib/provider.zig:162 load`, which validates nothing itself (section 4a);
  the gate later widened to whole-path codepoint/colon/UNC/component checks
  (`src/root.zig:898 hasForbiddenCodepoint`, `src/root.zig:907 rest`, `src/root.zig:861 path`, `src/root.zig:922 component`).
- Silent failure modes. Swallowed startup/temp/load errors recur; controls
  now report on stderr `src/api/rib.zig:286 reportTempDir` or AIL_last_error.
