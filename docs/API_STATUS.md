# OpenMiles API Implementation Status

Behavioural implementation status of the Miles Sound System (MSS) API, v3-v9.

**Export-ABI parity is complete for the swept versions:** the swept
`-Dmss-version` builds (v3, v4, v5, v6.1, v6.5, v7, v8, v9) reproduce their
reference `mss32.dll`'s decorated export table with zero missing exports
(`scripts/check_all_versions.sh`); `6`, `6.0` and `6.6` are unswept (no
committed reference DLL) and `scripts/check_header.py` checks them against the
export table. The Zig unit and fuzz suites reach every exported function. The
four Windows C harnesses in `tests/` load the built DLL through
`GetProcAddress` as the outer layer, but CI runs none of them; only
`native_rib_test` runs there, via `make harnesses` (see `CONTRIBUTING.md`).
Status tracks *behaviour*, including known limits and compatibility stubs.

**A listed function is not necessarily callable.** 36 names are never
exported: 32 appear in no Miles export table and 4 are later-5.0 exports that
5.0b, the v5 reference, lacks (see `docs/EXPORT_PARITY.md`). `never_export` in
`src/main.zig`, the complete and authoritative list, suppresses them from every
emitted export table (`AIL_open_midi_driver`, `AIL_close_midi_driver`,
`AIL_pause_sample`, `AIL_pause_sequence`, `AIL_set_timer_user_data`,
`AIL_set_sample_filter`, `AIL_set_filter_attribute`,
`AIL_3D_sample_ms_position`, `AIL_set_3D_sample_ms_position`,
`AIL_set_mem_callbacks`, `AIL_open_ASI_provider`, `AIL_close_ASI_provider`,
`AIL_ASI_provider_attribute`, `AIL_quick_stop`, `AIL_DLS_unload_file`, and 21
more). They are implemented and reachable from the Zig tests, which link the
module directly, but the DLL does not export them: a call from your own code
will not link, and a C harness resolving one by name through `GetProcAddress`
does not find it. `tests/rib_test.c` (`AIL_ASI_provider_attribute`) and
`tests/full_suite.c` (`AIL_set_timer_user_data`) load theirs with
`LOAD_FUNC_OPT` from `tests/test_utils.h` and skip what needs them when the
symbol is missing, so they still run against a current DLL. The MIDI harnesses
resolve the exported XMIDI-spelled pair (`AIL_open_XMIDI_driver` /
`AIL_close_XMIDI_driver`) instead. `src/mss.h` does not declare the
never_export names; `make check-header` enforces that. The tables here cover
behaviour, not linkability.

The authoritative export list in `src/main.zig` uses each entry's
`ver` / `ver_max` to select its `-Dmss-version` range.

## Core System
*(v3 base, with the redist, latency and file-callback entries from v6+)*
| Function | Status | Notes |
|----------|--------|-------|
| `AIL_HWND` | ⚪ Stub | Returns null; not applicable under miniaudio |
| `AIL_MMX_available` | 🟢 Implemented | Returns 1; the 32-bit Windows target always runs on an x86 with MMX |
| `AIL_background` | ⚪ Stub | Returns null; not applicable |
| `AIL_delay` | 🟢 Implemented | |
| `AIL_lock` | ⚪ Stub | No-op; miniaudio manages its own synchronization |
| `AIL_lock_mutex` | ⚪ Stub | No-op; miniaudio manages its own synchronization |
| `AIL_ms_count` | 🟢 Implemented | |
| `AIL_set_error` | 🟢 Implemented | |
| `AIL_unlock` | ⚪ Stub | No-op; miniaudio manages its own synchronization |
| `AIL_unlock_mutex` | ⚪ Stub | No-op; miniaudio manages its own synchronization |
| `AIL_us_count` | 🟢 Implemented | |
| `AIL_debug_printf` | ⚪ Stub | Discards its arguments in every build; debug logging goes through the Zig logger |
| `AIL_sprintf` | 🟢 Implemented | |
| `AIL_get_DirectSound_info` | ⚪ Stub | No-op; zeroes both out-params. DirectSound not used |
| `AIL_set_DirectSound_HWND` | ⚪ Stub | No-op; DirectSound not used |
| `AIL_digital_CPU_percent` | 🟡 Partial | Estimated from active sound count vs nominal 32-voice budget |
| `AIL_background_CPU_percent` | 🟡 Partial | Same estimate over the primary digital driver; 0 when none is open |
| `AIL_digital_latency` | 🟢 Implemented | Queries miniaudio device period for real latency |
| `AIL_digital_configuration` | 🟢 Implemented | |
| `DllMain` | 🟢 Implemented | |
| `AIL_file_error` | 🟢 Implemented | |
| `AIL_file_read` | 🟢 Implemented | |
| `AIL_file_size` | 🟢 Implemented | |
| `AIL_file_type` | 🟢 Implemented | |
| `AIL_file_write` | 🟢 Implemented | |
| `AIL_set_file_callbacks` | 🟢 Implemented | |
| `AIL_file_callbacks` | 🟢 Implemented | v9 spelling of `AIL_set_file_callbacks`; same (open, close, seek, read) VFS install |
| `AIL_set_file_async_callbacks` | 🟢 Implemented | |
| `AIL_startup` | 🟢 Implemented | Registers the built-in ASI interface under both `"ASI codec"` and `"ASI stream"` and scans for external plugins |
| `AIL_shutdown` | 🟢 Implemented | Tears down digital and MIDI drivers |
| `AIL_set_redist_directory` | 🟢 Implemented | Stores path (MAX_PATH limit: 260 UTF-16 units, 780 bytes of UTF-8; a longer one is refused, reported on stderr, and leaves the previous directory in place) and triggers provider scanning on existing drivers |
| `AIL_last_error` | 🟢 Implemented | Returns last error set by API calls; empty string when none |
| `AIL_get_preference` | 🟢 Implemented | A number past the 512-slot table returns 0 and is logged |
| `AIL_set_preference` | 🟢 Implemented | A number past the 512-slot table is dropped, logged, and returns 0 |
| `AIL_serve` | 🟢 Implemented | Mixes on miniaudio's own audio thread; the call itself advances the sources that asked for automatic 3D dead reckoning by the time since the previous serve |

## RIB / ASI Plugin System
*(v5+: interface API, provider management, enumeration and the ASI codecs)*
| Function | Status | Notes |
|----------|--------|-------|
| `AIL_request_EOB_ASI_reset` | 🟢 Implemented | |
| `RIB_enumerate_interface` | 🟢 Implemented | Yields entries in the provider's registration order; name pointers stay valid until the provider is freed |
| `RIB_error` | 🟢 Implemented | |
| `RIB_find_file_dec_provider` | 🟢 Implemented | |
| `RIB_find_file_provider` | 🟢 Implemented | |
| `RIB_find_provider` | 🟢 Implemented | |
| `RIB_free_provider_library` | 🟢 Implemented | |
| `RIB_load_provider_library` | 🟢 Implemented | |
| `RIB_load_static_provider_library` | 🟢 Implemented | Runs a linked-in provider's `RIB_Main` and adopts it into the application registry; null on a null or failing entry point |
| `RIB_provider_system_data` | 🟢 Implemented | |
| `RIB_provider_user_data` | 🟢 Implemented | |
| `RIB_request_interface_entry` | 🟢 Implemented | |
| `RIB_set_provider_system_data` | 🟢 Implemented | |
| `RIB_set_provider_user_data` | 🟢 Implemented | |
| `RIB_type_string` | 🟢 Implemented | |
| `RIB_alloc_provider_handle` | 🟢 Implemented | Creates and returns a new Provider |
| `RIB_free_provider_handle` | 🟢 Implemented | Deinitializes provider |
| `RIB_register_interface` | 🟢 Implemented | Registers interface entries on a provider |
| `RIB_unregister_interface` | 🟢 Implemented | Removes interface by name from provider |
| `RIB_provider_library_handle` | 🟢 Implemented | Returns current loading provider or startup provider |
| `RIB_load_application_providers` | 🟢 Implemented | Scans directory for .asi/.m3d/.flt plugins; returns the number of providers registered, 0 when none were |
| `RIB_enumerate_providers` | 🟢 Implemented | Iterates all registered providers matching requested interface |
| `RIB_request_interface` | 🟢 Implemented | Copies built-in ASI interface entries |
| `RIB_find_files_provider` | 🟢 Implemented | Delegates to RIB_enumerate_providers |
| `AIL_open_ASI_provider` | 🟢 Implemented | Writes buffer to a temp file (%TEMP% via GetTempPathW, $TMPDIR elsewhere, cwd as last resort) and loads it via Provider.load. An image already open is not loaded again: the same bytes (matched by content) return the module already loaded, and each open of it owes a close. Not exported by any build (`never_export`) |
| `AIL_close_ASI_provider` | 🟢 Implemented | Unloads the module and deletes its temp image when the close answers the last open of that image. Not exported by any build (`never_export`) |
| `AIL_ASI_provider_attribute` | 🟢 Implemented | Searches registered interfaces. Not exported by any build (`never_export`) |

## Digital Audio Driver
*(v3-v6.0 via `AIL_waveOutOpen`, v6.1+ via `AIL_open_digital_driver`)*
| Function | Status | Notes |
|----------|--------|-------|
| `AIL_primary_digital_driver` | 🟢 Implemented | |
| `AIL_process_digital_audio` | 🟢 Implemented | Captures engine output via onProcess callback; returns 16-bit PCM with optional mono down-mix |
| `AIL_set_digital_driver_processor` | 🟡 Partial | Callback is stored and returned on subsequent set (round-tripping); not invoked during processing |
| `AIL_size_processed_digital_audio` | 🟢 Implemented | Computes output size from format parameters |
| `AIL_open_digital_driver` | 🟢 Implemented | Uses miniaudio engine; `bits` parameter ignored. Counted open of the one process-wide device: a second open takes a reference on the driver already open |
| `AIL_close_digital_driver` | 🟢 Implemented | Releases one open; the device is torn down with the last one |
| `AIL_set_digital_master_volume` | 🟢 Implemented | Linear final gain, 0-127 mapped to 0.0-1.0 (no perceptual curve, per the SDK) |
| `AIL_digital_master_volume` | 🟢 Implemented | Returns current engine volume mapped to 0-127 |

## Sample Management
*(Appeared in MSS v3+)*
| Function | Status | Notes |
|----------|--------|-------|
| `AIL_WAV_file_write` | 🟢 Implemented | |
| `AIL_WAV_info` | 🟢 Implemented | |
| `AIL_allocate_file_sample` | 🟢 Implemented | |
| `AIL_compress_ADPCM` | 🟢 Implemented | |
| `AIL_decompress_ADPCM` | 🟢 Implemented | |
| `AIL_load_sample_buffer` | 🟢 Implemented | True double-buffered streaming: with a format set via `AIL_set_sample_type`, feeds the buffer (zero-copy) into a custom `ma_data_source` that ping-pongs the two app buffers. A slot that still holds an unsubmitted buffer is refused: -1 with the reason in `AIL_last_error`, and no SOB |
| `AIL_minimum_sample_buffer_size` | ⚪ Stub | Ignores `rate`/`format`, returns a constant 2048 for a live driver (0 for null); the SDK formula needs driver values miniaudio does not expose |
| `AIL_register_EOB_callback` | 🟢 Implemented | |
| `AIL_register_SOB_callback` | 🟢 Implemented | |
| `AIL_sample_buffer_info` | 🟢 Implemented | Returns pos/len of both stream buffers (matches MSS `pos0/len0/pos1/len1` signature) |
| `AIL_sample_buffer_ready` | 🟢 Implemented | Returns the index (0/1) of a free stream buffer slot, or -1 if both are full (MSS semantics) |
| `AIL_sample_granularity` | 🟢 Implemented | Source-format frame size (mono-8=1, mono-16/stereo-8=2, stereo-16=4) parsed from the WAV header, or the ADPCM block size when set; matches the SDK `SS_granularity`, stable across reverb/level changes |
| `AIL_sample_reverb` | 🟢 Implemented | Returns current room_type, level, reflect_time |
| `AIL_sample_user_data` | 🟢 Implemented | |
| `AIL_set_sample_adpcm_block_size` | 🟢 Implemented | Stores block size hint on Sample (miniaudio handles actual decoding) |
| `AIL_set_sample_loop_block` | 🟢 Implemented | |
| `AIL_set_sample_processor` | 🟡 Partial | Callback stored per stage (input/output) for round-tripping; not invoked |
| `AIL_set_sample_reverb` | 🟢 Implemented | Creates ma_delay_node per-sample; maps room_type→decay, level→wet/dry, reflect_time→delay frames |
| `AIL_set_sample_user_data` | 🟢 Implemented | |
| `AIL_allocate_sample_handle` | 🟢 Implemented | |
| `AIL_release_sample_handle` | 🟢 Implemented | |
| `AIL_init_sample` | 🟢 Implemented | Full SDK reset: volume/pan/loop/3D state plus reverb levels (dry 1.0 / wet 0.0), low-pass (open), per-sample volume levels (1.0), obstruction/occlusion/exclusion (0), and ADPCM block size, matching `wavefile.cpp AIL_init_sample`, so a reused handle carries no stale state |
| `AIL_set_sample_file` | 🟢 Implemented | Memory-based decoding via miniaudio |
| `AIL_set_named_sample_file` | 🟢 Implemented | Same as `set_sample_file`; ignores file type string |
| `AIL_set_sample_address` | 🟢 Implemented | Loads from memory via miniaudio decoder |
| `AIL_set_sample_type` | 🟢 Implemented | Configures raw PCM format before playback |
| `AIL_start_sample` | 🟢 Implemented | Rewinds to the beginning before playing (SDK `buf[tail].pos = 0`), not a resume-in-place |
| `AIL_stop_sample` | 🟢 Implemented | No-op unless currently SMP_PLAYING; stops in place (no rewind) → SMP_STOPPED, so `AIL_resume_sample` continues from the stop point |
| `AIL_pause_sample` | 🟢 Implemented | Not exported by any build (`never_export`); `AIL_resume_sample` is the exported counterpart |
| `AIL_resume_sample` | 🟢 Implemented | Continues from the current position (works from SMP_STOPPED/SMP_DONE) |
| `AIL_end_sample` | 🟢 Implemented | Transitions to SMP_DONE (vs SMP_STOPPED for stop) and fires the EOB+EOS callbacks once, only on the live→DONE transition |
| `AIL_sample_status` | 🟢 Implemented | Returns SMP_DONE/SMP_STOPPED/SMP_PLAYING |
| `AIL_sample_volume` | 🟢 Implemented | Returns current volume as 0-127 |
| `AIL_sample_pan` | 🟢 Implemented | Returns current pan as 0-127 |
| `AIL_sample_playback_rate` | 🟢 Implemented | Returns the set rate, else the loaded file's native rate, else the 11025 init default (per `original_playback_rate`); 0 on null |
| `AIL_set_sample_volume` | 🟢 Implemented | Cubic perceptual curve (0-127 → ~60dB range) matching original MSS attenuation |
| `AIL_set_sample_pan` | 🟢 Implemented | |
| `AIL_set_sample_volume_pan` | 🟢 Implemented | Sets both volume and pan; stores them verbatim for the F32 getter (no clamp), so `AIL_sample_volume_pan` round-trips out-of-range values like the SDK |
| `AIL_set_sample_low_pass_cut_off` / `AIL_sample_low_pass_cut_off` | 🟢 Implemented | Normalized 0..1 cutoff (1.0 = open) drives a per-sample built-in LPF node and forwards to an attached filter; composes with reverb/bus routing (see `AIL_set_stream_low_pass_cut_off`) |
| `AIL_set_sample_playback_rate` | 🟢 Implemented | Adjusts pitch relative to native sample rate |
| `AIL_set_sample_loop_count` | 🟢 Implemented | 0 = infinite, 1 = once, N = plays N times; handled via EOS callback chaining |
| `AIL_sample_ms_position` | 🟢 Implemented | Returns total and current position in ms |
| `AIL_set_sample_ms_position` | 🟢 Implemented | Seeks to ms position |
| `AIL_sample_position` | 🟢 Implemented | Returns position in bytes using actual format info; falls back to 16-bit stereo |
| `AIL_set_sample_position` | 🟢 Implemented | Seeks to byte position using actual format info; falls back to 16-bit stereo |
| `AIL_sample_loop_count` | 🟢 Implemented | Returns the remaining loop count (SDK `S->loop_count`); -1 on null |
| `AIL_active_sample_count` | 🟢 Implemented | Returns number of currently playing samples |
| `AIL_register_EOS_callback` | 🟢 Implemented | Stores callback; fires from miniaudio end-of-sound event |

## Streaming Audio
*(Appeared in MSS v3+)*
| Function | Status | Notes |
|----------|--------|-------|
| `AIL_register_EOF_callback` | 🟢 Implemented | |
| `AIL_service_stream` | 🟢 Implemented | Streams are fully preloaded so there is no IO to service; returns 0 bytes on a live stream, -1 on a null/finished stream (SDK sentinel) |
| `AIL_set_stream_loop_block` | 🟢 Implemented | |
| `AIL_set_stream_position` | 🟢 Implemented | |
| `AIL_set_stream_processor` | 🟡 Partial | Callback stored per stage (input/output) for round-tripping; not invoked |
| `AIL_set_stream_reverb` | 🟢 Implemented | Same ma_delay_node reverb as sample reverb |
| `AIL_set_stream_low_pass_cut_off` / `AIL_stream_low_pass_cut_off` | 🟢 Implemented | Normalized 0..1 cutoff (1.0 = open) driving the same per-sample built-in LPF node as `AIL_set_sample_low_pass_cut_off`; `AIL_quick_set_low_pass_cut_off` is its quick spelling; occlusion drives it via `AIL_set_sample_occlusion` |
| `AIL_set_stream_user_data` | 🟢 Implemented | |
| `AIL_stream_info` | 🟢 Implemented | |
| `AIL_stream_position` | 🟢 Implemented | S32 byte position; -1 on null (SDK) |
| `AIL_stream_reverb` | 🟢 Implemented | |
| `AIL_stream_user_data` | 🟢 Implemented | |
| `AIL_open_stream` | 🟢 Implemented | File-based streaming via miniaudio; returns a Sample internally |
| `AIL_close_stream` | 🟢 Implemented | |
| `AIL_start_stream` | 🟢 Implemented | |
| `AIL_pause_stream` | 🟢 Implemented | |
| `AIL_set_stream_volume` | 🟢 Implemented | |
| `AIL_set_stream_pan` | 🟢 Implemented | |
| `AIL_set_stream_playback_rate` | 🟢 Implemented | |
| `AIL_set_stream_loop_count` | 🟢 Implemented | Same mechanism as sample loop count |
| `AIL_set_stream_ms_position` | 🟢 Implemented | |
| `AIL_stream_status` | 🟢 Implemented | SDK stream mapping: paused or not-yet-started → SMP_STOPPED, playing → SMP_PLAYING, finished → SMP_DONE, -1 on null (distinct from the 2D `AIL_sample_status` view) |
| `AIL_stream_volume` | 🟢 Implemented | |
| `AIL_stream_pan` | 🟢 Implemented | |
| `AIL_stream_playback_rate` | 🟢 Implemented | |
| `AIL_stream_loop_count` | 🟢 Implemented | Remaining loop count (preload → `AIL_sample_loop_count`); -1 on null |
| `AIL_stream_ms_position` | 🟢 Implemented | Returns total and current position in ms |
| `AIL_register_stream_callback` | 🟢 Implemented | Stores callback; fires at end-of-stream via EOS mechanism |
| `AIL_auto_service_stream` | ⚪ Stub | No-op; miniaudio handles servicing internally |

## MIDI API
*(Appeared in MSS v3+)*
| Function | Status | Notes |
|----------|--------|-------|
| `AIL_MIDI_handle_reacquire` | ⚪ Stub | Returns 1; device sharing not applicable |
| `AIL_MIDI_handle_release` | ⚪ Stub | Returns 1; device sharing not applicable |
| `AIL_create_wave_synthesizer` | 🟢 Implemented | |
| `AIL_destroy_wave_synthesizer` | 🟢 Implemented | |
| `AIL_map_sequence_channel` | 🟢 Implemented | Per-sequence 16-channel mapping applied in MIDI event dispatch |
| `AIL_register_ICA_array` | 🟢 Implemented | Sends initial CC values per channel to TinySoundFont |
| `AIL_true_sequence_channel` | 🟢 Implemented | Returns mapped physical channel from sequence channel_map |
| `AIL_filter_DLS_attribute` | 🟢 Implemented | Reads Cutoff/Compression DLS prefs from MidiDriver |
| `AIL_filter_DLS_with_XMI` | 🟡 Partial | Pass-through: returns full DLS copy (all XMI-referenced instruments retained); no size-pruning |
| `AIL_set_DLS_processor` | 🟡 Partial | Callback stored for round-tripping; not invoked |
| `AIL_set_filter_DLS_preference` | 🟢 Implemented | Stores Cutoff/Compression DLS prefs on MidiDriver |
| `DLSMSSGetCPU` | 🟡 Partial | Delegates to digital driver CPU estimate |
| `DLSSetAttribute` | 🟢 Implemented | Stores Cutoff/Compression attributes on MidiDriver |
| `AIL_open_midi_driver` | 🟢 Implemented | Uses TinySoundFont. Not exported by any build (`never_export`); the exported spelling is `AIL_open_XMIDI_driver` |
| `AIL_close_midi_driver` | 🟢 Implemented | Not exported by any build (`never_export`); the exported spelling is `AIL_close_XMIDI_driver` |
| `AIL_open_XMIDI_driver` | 🟢 Implemented | Alias for `AIL_open_midi_driver` |
| `AIL_close_XMIDI_driver` | 🟢 Implemented | Alias for `AIL_close_midi_driver` |
| `AIL_DLS_load_file` | 🟢 Implemented | Loads SF2 soundfont banks; a repeat of a load already in place keeps that bank and returns the same handle |
| `AIL_DLS_unload_file` | 🟢 Implemented | Closes and clears the loaded soundfont. Not exported by any build (`never_export`); the exported spelling is `AIL_DLS_unload` |
| `AIL_DLS_load_memory` | 🟢 Implemented | Loads SF2 soundfont from memory; an image already loaded keeps that bank and returns the same handle |
| `AIL_DLS_unload` | 🟢 Implemented | Alias for unload_file |
| `AIL_DLS_compact` | ⚪ Stub | No-op (miniaudio handles memory management) |
| `AIL_DLS_get_info` | 🟢 Implemented | Fills the soundfont memory footprint (`CurrentDLSMemory`, `LargestSize`, `MaxDLSMemory`, `GMAvailable`, `GMBankSize`) in the `AILDLSINFO` struct, and reports `*PercentCPU` as 0 (not measured) |
| `AIL_DLS_get_reverb` / `AIL_DLS_set_reverb` | 🟢 Implemented | Stores room_type/level/reflect_time on MidiDriver |
| `AIL_DLS_open` | 🟢 Implemented | Opens MIDI driver with DLS bank |
| `AIL_DLS_close` | 🟢 Implemented | |
| `AIL_allocate_sequence_handle` | 🟢 Implemented | |
| `AIL_release_sequence_handle` | 🟢 Implemented | |
| `AIL_init_sequence` | 🟢 Implemented | Loads MIDI data from memory |
| `AIL_start_sequence` | 🟢 Implemented | Real-time rendering via miniaudio data source |
| `AIL_stop_sequence` | 🟢 Implemented | |
| `AIL_pause_sequence` | 🟢 Implemented | Not exported by any build (`never_export`) |
| `AIL_resume_sequence` | 🟢 Implemented | |
| `AIL_end_sequence` | 🟢 Implemented | Alias for stop |
| `AIL_sequence_status` | 🟢 Implemented | Returns SEQ_DONE/SEQ_PLAYING/SEQ_STOPPED |
| `AIL_set_sequence_volume` | 🟢 Implemented | Fades correctly using miniaudio fade logic |
| `AIL_sequence_volume` | 🟢 Implemented | |
| `AIL_set_sequence_loop_count` | 🟢 Implemented | |
| `AIL_sequence_loop_count` | 🟢 Implemented | |
| `AIL_sequence_ms_position` / `AIL_set_sequence_ms_position` | 🟢 Implemented | Tracks running ms accumulator; seek replays channel state |
| `AIL_sequence_tempo` / `AIL_set_sequence_tempo` | 🟢 Implemented | Supports gradual tempo fade over `ms` duration via linear interpolation |
| `AIL_active_sequence_count` | 🟢 Implemented | |
| `AIL_sequence_position` | 🟢 Implemented | Returns current beat and measure |
| `AIL_sequence_user_data` / `AIL_set_sequence_user_data` | 🟢 Implemented | |
| `AIL_branch_index` | 🟢 Implemented | Sets branch index internally |
| `AIL_channel_notes` | 🟢 Implemented | Counts active voices per channel via TinySoundFont |
| `AIL_controller_value` | 🟢 Implemented | Reads directly from TinySoundFont |
| `AIL_send_channel_voice_message` | 🟢 Implemented | Parses and forwards to TSF; a pitch bend is the full 14-bit pair (8192 centre), the value the XMIDI path forwards |
| `AIL_send_sysex_message` | 🟢 Implemented | Recognizes GM/GS/XG reset; resets all channels (notes off, controllers, volume, pan) |
| `AIL_lock_channel` / `AIL_release_channel` | 🟢 Implemented | Global 16-channel reservation system; lock returns first free non-drum channel |
| `AIL_register_beat_callback` | 🟢 Implemented | Fires continuously during playback |
| `AIL_register_event_callback` | 🟢 Implemented | Fires on Control Change messages |
| `AIL_register_prefix_callback` | 🟢 Implemented | Handles system exclusive prefixes |
| `AIL_register_trigger_callback` | 🟢 Implemented | Fires on CC 119 (XMIDI trigger) |
| `AIL_register_sequence_callback` | 🟢 Implemented | Fires when sequence ends naturally |
| `AIL_register_timbre_callback` | 🟢 Implemented | Fires on Program Change |
| `AIL_XMIDI_master_volume` / `AIL_set_XMIDI_master_volume` | 🟢 Implemented | Scales global TSF output volume |
| `AIL_MIDI_to_XMI` | 🟢 Implemented | Passes data through as-is; AIL_init_sequence handles both SMF and XMIDI |
| `AIL_extract_DLS` / `AIL_find_DLS` | 🟢 Implemented | Split a merged XMI+DLS image by signature (XMI=IFF FORM/CAT, DLS=RIFF `DLS `); find returns interior pointers, extract returns C-allocated copies |
| `AIL_merge_DLS_with_XMI` | 🟢 Implemented | Concatenates XMI image + DLS bank into the merged format find/extract split |
| `AIL_list_DLS` / `AIL_list_MIDI` | 🟢 Implemented | Build human-readable listings (DLS: size + instrument count from `colh`; MIDI: format/tracks/division) |
| `AIL_compress_DLS` | ⚪ Stub | Returns 0; DLS wave-pool encoding unsupported (decoders only) |
| `DLSClose` / `DLSLoadFile` / `DLSLoadMemFile` / `DLSMSSOpen` | 🟢 Implemented | Aliases for corresponding AIL_DLS_* functions |
| `DLSUnloadFile` | 🟢 Implemented | Alias for AIL_DLS_unload |
| `DLSCompactMemory` | ⚪ Stub | No-op (miniaudio handles memory management) |
| `DLSUnloadAll` | 🟢 Implemented | Unloads all soundfonts from the MidiDriver |
| `DLSGetInfo` | 🟢 Implemented | Delegates to `AIL_DLS_get_info` |

## 3D Audio API
*(Appeared in MSS v5+)*
| Function | Status | Notes |
|----------|--------|-------|
| `AIL_3D_provider_attribute` | 🟢 Implemented | Reads the open digital driver's factors, whatever handle the provider is (an enumerated `HPROVIDER` is a RIB provider, not a driver) |
| `AIL_3D_sample_attribute` | 🟢 Implemented | |
| `AIL_auto_update_3D_position` | 🟢 Implemented | The source is then advanced by its velocity on every `AIL_serve`, by the time the frame took |
| `AIL_enumerate_3D_provider_attributes` | 🟢 Implemented | |
| `AIL_enumerate_3D_sample_attributes` | 🟢 Implemented | |
| `AIL_set_3D_provider_preference` | 🟢 Implemented | Same driver resolution as `AIL_3D_provider_attribute`; delegates to the dedicated factor setters |
| `AIL_set_3D_sample_info` | 🟢 Implemented | |
| `AIL_set_3D_sample_loop_block` | 🟢 Implemented | |
| `AIL_set_3D_sample_preference` | 🟢 Implemented | |
| `AIL_set_3D_velocity_vector` | 🟢 Implemented | |
| `AIL_update_3D_position` | 🟢 Implemented | Dead-reckons the source over `dt_ms` at its stored velocity, regardless of automatic updating |
| `AIL_allocate_3D_sample_handle` | 🟢 Implemented | Allocates Sample3D with full spatial audio support |
| `AIL_release_3D_sample_handle` | 🟢 Implemented | Frees Sample3D handle |
| `AIL_set_3D_sample_file` | 🟢 Implemented | Loads audio data from memory buffer into Sample3D |
| `AIL_set_3D_position` | 🟢 Implemented | Sets position on Sample3D via miniaudio spatial audio |
| `AIL_set_3D_velocity` | 🟢 Implemented | Sets velocity on Sample3D via miniaudio spatial audio |
| `AIL_set_3D_orientation` | 🟡 Partial | Sets forward + up for listener (up reaches `ma_engine_listener_set_world_up`); for a sample, forward reaches `ma_sound_set_direction` and up is stored normalized but not applied (miniaudio per-sound limitation) |
| `AIL_set_3D_sample_distances` | 🟢 Implemented | Sets min/max distance via miniaudio spatial audio |
| `AIL_set_listener_3D_position` | 🟢 Implemented | Sets listener position via `ma_engine_listener_set_position` |
| `AIL_set_listener_3D_velocity` | 🟢 Implemented | Sets listener velocity via `ma_engine_listener_set_velocity` |
| `AIL_set_listener_3D_orientation` | 🟢 Implemented | Sets listener direction + world-up via miniaudio |
| `AIL_enumerate_3D_providers` | 🟢 Implemented | Returns built-in OpenMiles Software 3D provider |
| `AIL_start_3D_sample` | 🟢 Implemented | Starts 3D sample playback |
| `AIL_stop_3D_sample` | 🟢 Implemented | Stops 3D sample |
| `AIL_resume_3D_sample` | 🟢 Implemented | Resumes 3D sample |
| `AIL_end_3D_sample` | 🟢 Implemented | Transitions to SMP_DONE (vs SMP_STOPPED for stop) and fires the registered 3D EOS callback once, only on the live→DONE transition |
| `AIL_3D_sample_status` | 🟢 Implemented | Returns SMP_DONE/SMP_STOPPED/SMP_PLAYING |
| `AIL_3D_sample_volume` | 🟢 Implemented | |
| `AIL_set_3D_sample_volume` | 🟢 Implemented | |
| `AIL_3D_sample_loop_count` | 🟢 Implemented | Returns the remaining loop count (SDK `S->loop_count`), like `AIL_sample_loop_count`; 0 on null |
| `AIL_set_3D_sample_loop_count` | 🟢 Implemented | |
| `AIL_3D_sample_playback_rate` | 🟢 Implemented | |
| `AIL_set_3D_sample_playback_rate` | 🟢 Implemented | |
| `AIL_3D_sample_offset` | 🟢 Implemented | Returns PCM byte offset |
| `AIL_set_3D_sample_offset` | 🟢 Implemented | Seeks to PCM byte offset |
| `AIL_3D_sample_length` | 🟢 Implemented | Returns total PCM length |
| `AIL_3D_sample_ms_position` | 🟢 Implemented | Not exported by any build (`never_export`) |
| `AIL_set_3D_sample_ms_position` | 🟢 Implemented | Not exported by any build (`never_export`) |
| `AIL_register_3D_EOS_callback` | 🟢 Implemented | |
| `AIL_active_3D_sample_count` | 🟢 Implemented | |
| `AIL_3D_user_data` / `AIL_set_3D_user_data` | 🟢 Implemented | |
| `AIL_3D_sample_distances` / `AIL_set_sample_3D_distances` | 🟢 Implemented | min/max + auto-wet-atten kept in the S3D struct (defaults max 200 / min 1), so they round-trip before init; setter swaps min>max like the SDK |
| `AIL_set_3D_sample_cone` / `AIL_3D_sample_cone` | 🟢 Implemented | Uses miniaudio sound cones; getter round-trips the source degrees + verbatim outer-volume (defaults 360/360/1.0), valid before init |
| `AIL_set_3D_sample_effects_level` / `AIL_3D_sample_effects_level` | 🟢 Implemented | |
| `AIL_set_3D_sample_obstruction` / `AIL_3D_sample_obstruction` | 🟢 Implemented | Stored verbatim (no clamp), per SDK; clamping only at the mix use-site |
| `AIL_set_3D_sample_occlusion` / `AIL_3D_sample_occlusion` | 🟢 Implemented | Stored verbatim (no clamp), per SDK; clamping only at the mix use-site |
| `AIL_3D_distance_factor` / `AIL_set_3D_distance_factor` | 🟢 Implemented | |
| `AIL_3D_doppler_factor` / `AIL_set_3D_doppler_factor` | 🟢 Implemented | Maps to miniaudio engine doppler |
| `AIL_3D_rolloff_factor` / `AIL_set_3D_rolloff_factor` | 🟢 Implemented | Maps to miniaudio engine rolloff |
| `AIL_3D_room_type` / `AIL_set_3D_room_type` | 🟢 Implemented | EAX-provider room type (stored). The HDIGDRIVER `AIL_set_room_type` / `AIL_set_digital_master_room_type` also apply the 26-entry EAX `rooms[]` preset (dry 1.0 / wet=level / time / predelay / damping) to the master reverb |
| `AIL_3D_speaker_type` / `AIL_set_3D_speaker_type` | 🟢 Implemented | |
| `AIL_open_3D_provider` / `AIL_close_3D_provider` | 🟢 Implemented | Returns driver handle as 3D provider |
| `AIL_open_3D_listener` / `AIL_close_3D_listener` | 🟢 Implemented | Returns provider as listener handle |
| `AIL_open_3D_object` / `AIL_close_3D_object` | 🟢 Implemented | Allocates/frees Sample3D |
| `AIL_3D_orientation` / `AIL_3D_position` / `AIL_3D_velocity` | 🟢 Implemented | Returns listener/object orientation/position/velocity from the stored MSS-space S3D struct (round-trips before init; Z-handedness flip confined to the miniaudio write path) |
| `AIL_update_sample_3D_position` / `AIL_update_listener_3D_position` | 🟢 Implemented | Advances position by velocity × dt_ms (velocity is per-millisecond, per `m3d.cpp`); early-outs below MSS_EPSILON |

## Filter API
*(Appeared in MSS v6+)*
| Function | Status | Notes |
|----------|--------|-------|
| `AIL_enumerate_filter_attributes` | 🟢 Implemented | Enumerates Cutoff and Order attributes |
| `AIL_enumerate_filter_sample_attributes` | 🟢 Implemented | Enumerates Cutoff and Order attributes |
| `AIL_enumerate_filter_properties` | 🟢 Implemented | v7+ spelling of `AIL_enumerate_filter_attributes`; fills `RIB_INTERFACE_ENTRY` (name/token/`RIB_FLOAT` subtype) for Cutoff/Order |
| `AIL_enumerate_filter_sample_properties` | 🟢 Implemented | v7+ spelling of `AIL_enumerate_filter_sample_attributes`; same RIB-entry Cutoff/Order walk (does not consult the sample's attached filter) |
| `AIL_filter_property` | 🟢 Implemented | v7+ before/new/after triplet over the opened filter, keyed on its provider; `RIB_NOERR`/`RIB_NOT_FOUND` |
| `AIL_sample_stage_property` | 🟢 Implemented | Filter stages (`SP_FILTER_0..7`) read/set the sample's attached filter; other stages report `RIB_NOT_FOUND` |
| `AIL_enumerate_sample_stage_properties` | 🟢 Implemented | Walks the attached filter's Cutoff/Order RIB entries on filter stages only |
| `AIL_filter_sample_attribute` | 🟢 Implemented | Reads Cutoff/Order from the sample's attached filter; no exported call attaches one (`AIL_set_sample_filter` is `never_export`), so an external caller reads 0. The exported 6.x setter is `AIL_set_filter_sample_preference` |
| `AIL_filter_stream_attribute` | 🟢 Implemented | Reads Cutoff/Order from the stream's attached filter; same unreachable-attach caveat as the sample spelling (6.x only) |
| `AIL_set_filter_preference` | 🟢 Implemented | Sets Cutoff/Order on filter handle (6.x only) |
| `AIL_set_filter_sample_preference` | 🟢 Implemented | Sets Cutoff/Order via the sample's attached filter; no exported call attaches one, so an external caller changes nothing (6.x only) |
| `AIL_set_filter_stream_preference` | 🟢 Implemented | Sets Cutoff/Order via the stream's attached filter; same unreachable-attach caveat as the sample spelling (6.x only) |
| `AIL_open_filter` | 🟢 Implemented | Creates Filter with miniaudio ma_lpf_node for low-pass filtering |
| `AIL_close_filter` | 🟢 Implemented | Detaches all samples and frees filter node |
| `AIL_set_sample_filter` | 🟢 Implemented | Routes sample audio through filter's LPF node. Not exported by any build (`never_export`) |
| `AIL_filter_attribute` | 🟢 Implemented | Reads Cutoff (Hz) and Order attributes |
| `AIL_set_filter_attribute` | 🟢 Implemented | Sets Cutoff (Hz) and Order; reinitializes LPF in real-time. Not exported by any build (`never_export`); the exported 6.x setter is `AIL_set_filter_preference` |
| `AIL_enumerate_filters` | 🟢 Implemented | Returns built-in OpenMiles Low-Pass Filter |

## Timer API
*(Appeared in MSS v3+)*
| Function | Status | Notes |
|----------|--------|-------|
| `AIL_get_timer_highest_delay` | 🟢 Implemented | |
| `AIL_release_all_timers` | 🟢 Implemented | |
| `AIL_set_timer_divisor` | 🟢 Implemented | Legacy 8254 PIT rate: period = divisor / 1193180 s (divisor 0 = 65536) |
| `AIL_set_timer_user` | 🟢 Implemented | |
| `AIL_register_timer` | 🟢 Implemented | Creates timer with callback thread |
| `AIL_set_timer_frequency` | 🟢 Implemented | Sets timer period from frequency |
| `AIL_set_timer_period` | 🟢 Implemented | Sets timer period in microseconds |
| `AIL_set_timer_user_data` | 🟢 Implemented | Sets user data passed to callback. Not exported by any build (`never_export`); the exported spelling is `AIL_set_timer_user`, which instead returns the previous value |
| `AIL_start_timer` | 🟢 Implemented | Starts timer thread |
| `AIL_stop_timer` | 🟢 Implemented | Stops timer thread |
| `AIL_release_timer_handle` | 🟢 Implemented | Stops and frees timer |
| `AIL_start_all_timers` | 🟢 Implemented | Starts all registered timers via global timer registry |
| `AIL_stop_all_timers` | 🟢 Implemented | Stops all registered timers via global timer registry |

## Quick API
*(Appeared in MSS v3+)*
| Function | Status | Notes |
|----------|--------|-------|
| `AIL_quick_halt` | 🟢 Implemented | |
| `AIL_quick_handles` | 🟢 Implemented | |
| `AIL_quick_load_and_play` | 🟢 Implemented | |
| `AIL_quick_set_reverb` | 🟢 Implemented | |
| `AIL_quick_type` | 🟢 Implemented | |
| `AIL_quick_startup` | 🟢 Implemented | Opens digital and/or MIDI driver based on flags |
| `AIL_quick_shutdown` | 🟢 Implemented | Closes digital and MIDI drivers |
| `AIL_quick_load` | 🟢 Implemented | File-based loading |
| `AIL_quick_load_mem` | 🟢 Implemented | Memory-based loading; the handle owns a copy of the image, so it survives the caller reusing its buffer and stays copyable |
| `AIL_quick_copy` | 🟢 Implemented | Duplicates the sample's own image; returns null (with `AIL_last_error` set) for a sample that holds none, such as a bounded streaming mount |
| `AIL_quick_unload` | 🟢 Implemented | |
| `AIL_quick_play` | 🟢 Implemented | |
| `AIL_quick_stop` | 🟢 Implemented | Not exported by any build (`never_export`); `AIL_quick_halt` is the exported near-equivalent (ends the sample rather than stopping it in place) |
| `AIL_quick_status` | 🟢 Implemented | |
| `AIL_quick_set_volume` | 🟢 Implemented | |
| `AIL_quick_set_speed` | 🟢 Implemented | Delegates to playback rate (pitch-based) |
| `AIL_quick_ms_length` | 🟢 Implemented | Queries miniaudio for total length |
| `AIL_quick_ms_position` | 🟢 Implemented | Queries miniaudio for current position |
| `AIL_quick_set_ms_position` | 🟢 Implemented | Seeks to ms position |

## Redbook (CD) API
*(Appeared in MSS v3+)*
| Function | Status | Notes |
|----------|--------|-------|
| `AIL_redbook_open` / `AIL_redbook_open_drive` | 🟢 Implemented | Creates emulated Redbook handle |
| `AIL_redbook_close` | 🟢 Implemented | Frees handle |
| `AIL_redbook_play` | 🟢 Implemented | Tracks play state (start/end track); no actual audio (no CD) |
| `AIL_redbook_stop` | 🟢 Implemented | |
| `AIL_redbook_pause` | 🟢 Implemented | Pauses and remembers position |
| `AIL_redbook_resume` | 🟢 Implemented | Resumes from paused position |
| `AIL_redbook_status` | 🟢 Implemented | Returns stopped/playing/paused |
| `AIL_redbook_tracks` | 🟢 Implemented | Returns 0 (no physical disc; games fall back gracefully) |
| `AIL_redbook_track` | 🟢 Implemented | Returns current track |
| `AIL_redbook_track_info` | 🟢 Implemented | Returns zeros (no disc) |
| `AIL_redbook_position` | 🟢 Implemented | Disc offset in ms, counted from the `start_ms` `AIL_redbook_play` was given; `AIL_redbook_track` is a track number and stays 0 (the emulated drive has no disc) |
| `AIL_redbook_eject` | 🟢 Implemented | Stops playback |
| `AIL_redbook_retract` | 🟢 Implemented | No-op (declared `void` in the SDK header) |
| `AIL_redbook_id` | 🟢 Implemented | Returns empty string (no disc ID) |
| `AIL_redbook_set_volume` | 🟢 Implemented | Stored volume (0-127) |
| `AIL_redbook_volume` | 🟢 Implemented | Returns stored volume |

## Memory API
*(Appeared in MSS v3+)*
| Function | Status | Notes |
|----------|--------|-------|
| `AIL_mem_use_free` | 🟡 Partial | Stores callback pointer for round-tripping; OpenMiles uses its own allocator internally |
| `AIL_mem_use_malloc` | 🟡 Partial | Stores callback pointer for round-tripping; OpenMiles uses its own allocator internally |
| `AIL_set_mem_callbacks` | 🟡 Partial | Stores callback pointers for round-tripping; OpenMiles uses its own allocator internally. Not exported by any build (`never_export`) |
| `AIL_mem_alloc_lock` | 🟢 Implemented | Uses C allocator |
| `AIL_mem_free_lock` | 🟢 Implemented | |
| `AIL_mem_open` | 🟢 Implemented | Opens a growable memory stream over a caller buffer (v8+) |
| `AIL_mem_close` | 🟢 Implemented | Copies the stream contents out and frees the stream (v8+) |
| `AIL_mem_write` | 🟢 Implemented | Appends to the stream memory, growing its buffer as needed (v8+) |
| `AIL_mem_seek` | 🟢 Implemented | Seeks within the stream memory (v8+) |
| `AIL_mem_printf` | 🟢 Implemented | Formats variadic arguments into the stream; a result that does not fit the 4096-byte buffer writes nothing and returns 0 (v8+, in `src/bindings/c_impl.c`) |

## Compression API
*(Appeared in MSS v5+)*
| Function | Status | Notes |
|----------|--------|-------|
| `AIL_compress_ASI` | 🟢 Implemented | Encodes input file to IMA-ADPCM WAV (~4:1) via the bundled ADPCM encoder; symmetric with `AIL_decompress_ASI` |
| `AIL_decompress_ASI` | 🟢 Implemented | Decodes to 16-bit PCM at the source's channels and rate via miniaudio, writes as WAV |

## Input API
*(These names from MSS v6; 5.0g..5.0r had `AIL_input_open`/`AIL_input_close`, which no build exports)*
| Function | Status | Notes |
|----------|--------|-------|
| `AIL_close_input` | 🟢 Implemented | Stops and frees miniaudio capture device |
| `AIL_get_input_info` | 🟢 Implemented | Returns current captured sample count |
| `AIL_open_input` | 🟢 Implemented | Creates miniaudio ma_device in capture mode (16-bit mono 44100Hz) |
| `AIL_set_input_state` | 🟢 Implemented | Starts/stops capture; records into internal ring buffer |

## Legacy Compatibility
| Function | Status | Notes |
|----------|--------|-------|
| `AIL_waveOutClose` | 🟢 Implemented | Releases one open of the digital driver; same close as `AIL_close_digital_driver` |
| `AIL_midiOutClose` | ⚪ Stub | No-op; legacy midiOut not applicable |
| `AIL_midiOutOpen` | 🟢 Implemented | Returns driver as handle so games that null-check succeed |
| `AIL_waveOutOpen` | 🟢 Implemented | Counted open of the same digital driver `AIL_open_digital_driver` returns; returns dummy waveOut handle |
| `AIL_digital_handle_release` | ⚪ Stub | Returns 1 for a live driver, 0 for null; holds no OS handle to release |
| `AIL_digital_handle_reacquire` | ⚪ Stub | Returns 1, or 0 for a null driver handle |

## Event System & SoundBanks (v8/v9)
*(Appeared in MSS v8; `Miles*` names are the v9 spelling)*
| Function | Status | Notes |
|----------|--------|-------|
| `AIL_create_event` / `AIL_close_event` | 🟢 Implemented | Byte-faithful event-text constructor (`mssevent.cpp` encodings) |
| `AIL_add_*_event_step` (all step types) | 🟢 Implemented | start_sound, control_sounds, ramp, set_lfo, set_blend, move_var, persist, sound_limit, apply_env, cache/uncache_sounds, enable_limit, exec_event, comment, clear_state; each encodes its fields faithfully |
| `AIL_next_event_step` | 🟢 Implemented | Decodes every step type into `EVENT_STEP_INFO` (layout matches the SDK field-for-field); splits cache/purge sound lists into `namelist` |
| `MilesSetVarI/F` / `MilesGetVarI/F` | 🟢 Implemented | Per-system variable store (default + named systems) |
| `MilesStartupEventSystem` / `MilesAddEventSystem` / `MilesShutdownEventSystem` | 🟢 Implemented | Event-system lifecycle (linked list of systems) |
| `MilesGetEventSystemState` | 🟢 Implemented | Reports live command-buffer size, loaded-bank / loaded-sound / playing-sound / persist counts (memory stats remain 0) |
| `AIL_open_soundbank` / `MilesAddSoundBank` / `*ReleaseSoundBank` | 🟢 Implemented | Loads the `BANK` format; registers in the global container in load order (a name defined by two banks resolves to the one loaded first); enumerates event/sound/preset/env assets. One bank per file: reopening a loaded file returns the bank already in the container and takes a second reference, and each open needs its own close |
| `MilesFindEvent` / `AIL_get_event_contents` | 🟢 Implemented | Resolves a named event's step bytecode (`hlbank.cpp`) |
| `AIL_sound_asset_filename` | 🟢 Implemented | Formats `*<bank><sound>` path and returns the sound's DataLen. Exported for v8 only (`src/main.zig` gates it ver 80..80); no v9 target carries the name, so a v9 build does not export it |
| `AIL_sound_asset_info` | 🟢 Implemented | Fills `MILESBANKSOUNDINFO` from the `Sound` struct (v9 export) |
| `MilesEnqueueEvent*` / `MilesEnqueueEventByName` / `MilesStartSoundInstance` | 🟢 Implemented | Parse the event bytecode and create tracked sound instances per start_sound step (durations resolved via the bank container) |
| `Miles*SoundInstances` (Enumerate/Stop/Pause/Resume) | 🟢 Implemented | Full instance lifecycle (PENDING→PLAYING→COMPLETE, duration-driven) with status-bitmask + label-query (token/glob) filtering and per-label concurrent caps |
| `MilesBegin/CompleteEventQueueProcessing` / `MilesClearEventQueue` | 🟢 Implemented | Process-cycle state transitions and reaping |
| `MilesGetEventLength` | 🟢 Implemented | `Container_GetEvent` → first start_sound → `Container_GetSound.DurationMs` |
| `MilesSetSoundStartOffset` | 🟢 Implemented | Seeks the tracked instance's clock to the offset (ms, or samples at 44.1 kHz); unknown ids change nothing |
| `MilesSetSoundLabelLimits` / `MilesEnumeratePresetPersists` / `MilesTextDumpEventSystem` | 🟢 Implemented | Per-label caps; persisted-preset list; diagnostic dump |
| Audio output for event-driven sounds | ⚪ Not wired | Instances are duration-tracked, **not** routed through the miniaudio mixer (blocked on the bank's embedded-audio data format); ramp/blend/LFO are not yet applied to live volume/pitch |
| Async file I/O (`MilesAsync*`) | ⚪ Stub | Startup/shutdown return 1; read/cancel/status return 0, so no file is served asynchronously |

## Legend
- 🟢 Implemented: functional
- 🟡 Partial: works, with known limitations
- ⚪ Stub: exported for compatibility, no-op or returns default

## Test coverage (2026-04-14)
Verified end-to-end with **Europa 1400 Gold: The Guild** (TL edition) under Wine 11.6:
- `AIL_startup` → 4 external ASI plugins loaded, built-in codec registered
- `AIL_waveOutOpen` → 3 digital drivers opened (WASAPI backend)
- 48 `AIL_allocate_sample_handle` calls succeeded
- `AIL_open_stream` → MP3 file streaming confirmed (`KraeuterUndPhiolen.mp3`)
- `AIL_set_named_sample_file` → WAV sample loading confirmed (RIFF, 252 bytes)
- Volume, pan, loop count, position seek, pause/resume all exercised
- Build: `zig build -Dtarget=x86-windows -Doptimize=ReleaseFast`

## Toolchain notes (2026-05-29, Zig 0.16; current toolchain Zig 0.17.1)
- The Zig 0.16 port (now 0.17.1, see `build.zig.zon`) restored RIB/ASI
  loading of original MSS `.asi`/`.m3d`/`.flt` plugin DLLs.
  `std.DynLib` dropped its Windows backend (`@compileError` in the
  inner-type switch's `else` branch). `src/utils/dynlib.zig` uses
  `LoadLibraryA`/`GetProcAddress`/`FreeLibrary` on Windows and delegates
  to `std.DynLib` elsewhere.
- Windows (`x86-windows` ReleaseFast) and native `libmss32.so` both build
  clean. The native test suite runs 722 declared unit tests (716 passed,
  6 skipped in the default native build on this host; `make check-tests-collected` asserts
  every declared test ran) plus a multi-seed fuzz harness that calls every
  exported function taking caller input with adversarial inputs; all pass. On
  a glibc host plain `zig build test` suffices: build.zig retargets the native
  test executables to musl (same architecture, host CPU) to avoid a
  host-toolchain linker error (gcc `crt1.o` `.sframe` relocations the Zig
  self-linker rejects). Only native test-exe linking is affected, not the
  library or any source code.

## Export-ABI parity (2026-05-31)
Every swept `-Dmss-version` build diffs to **zero missing exports** against its
reference `mss32.dll` (decorated stdcall names, via `scripts/check_exports.py`):

| Build | Reference | Missing |
|-------|-----------|---------|
| v3 | 3.6a | 0 |
| v4 | 4.0g | 0 |
| v5 | 5.0b | 0 |
| v6.1 | 6.1d | 0 |
| v6.5 | 6.5h | 0 |
| v7 | 7.0k | 0 |
| v8 | 8.0e | 0 |
| v9 | 9.1d | 0 |

The reference column is the canonical per-version set
`scripts/check_all_versions.sh` sweeps against. `-Dmss-version=6` and
`-Dmss-version=6.6` both encode 66, a surface of its own (the 6.5/6.6
sub-line), and `6.0` encodes 60; none of the three is swept (no 6.0 or 6.6
reference DLL is committed). `scripts/check_versions.py` keeps that set in step
with `scripts/check_all_versions.sh`; `scripts/check_header.py` still checks
all three against the export table.

Per-version export aliases reproduce arity differences exactly (e.g.
`AIL_init_sample` `@4→@12→@8`, the v5 5-arg `AIL_3D_sample_distances@20`, the
v7-only `@16` DSP-stage API, `MIX_RIB_MAIN` `@8`/`@20`, and the v8-vs-v9
`Miles*` event-API arities), and renames across a version boundary the same
way: 6.0 exports `AIL_input_info@4` and 6.1+ `AIL_get_input_info@4` for the
same shape, and a v6.0 build emits only the first.

## Behavioural fidelity audit (2026-06)
A pass cross-checking each implementation against the MSS 9.x SDK source
(`wavefile.cpp`, `m3d.cpp`, `genericdig.cpp`, `mssstrm.cpp`, `genericmss.cpp`)
corrected divergences the export `@N` check cannot see (return values,
defaults, state transitions, field reads). Each fix landed with a regression
test; all 8 swept versions stay at 0 MISSING / 0 DECORATION.

- **Verbatim-store getters**: `set_sample_volume_pan`, the 3D
  obstruction/occlusion/exclusion, the F32 master volume level, and the sample
  reverb levels store their inputs un-clamped so the F32 getters round-trip
  out-of-range values (clamping moved to the mix use-site), matching the SDK.
- **Struct-backed S3D getters**: `AIL_sample_3D_position`/`velocity`/`cone`
  and `AIL_sample_3D_distances` read the stored MSS-space S3D fields instead
  of the live miniaudio node, so they round-trip before the voice is
  initialized and stay stable across reverb/level rebuilds; the Z-handedness
  flip is confined to the miniaudio write path.
- **Sample lifecycle**: `start` rewinds to 0; `stop` is a no-op unless playing
  and stops in place (no rewind); `resume` continues from the stop point;
  `end` fires EOB/EOS once on the live→DONE transition. Same model for the 3D
  handles.
- **Stream status/getters**: `stream_status` uses the SDK stream state mapping
  (paused/idle → SMP_STOPPED) and returns -1 on null; `stream_position`,
  `stream_loop_count`, `service_stream`, `sample_loop_count`, and
  `sample_buffer_available` return the SDK -1/sentinel on null.
- **Defaults & re-init**: master reverb wet defaults to the neutral 1.0;
  `set_room_type` applies the 26-entry EAX `rooms[]` preset to the master
  reverb; 3D cone/distance defaults match `AIL_init_sample` (360/360/1.0,
  200/1); `AIL_init_sample` fully resets reverb/low-pass/level/occlusion/ADPCM
  state so a reused handle carries no stale values.
- **Conversions**: `update_(sample|listener)_3D_position` advance by
  velocity × dt_ms (per-millisecond velocity, not dt/1000); `set_timer_divisor`
  implements the legacy 8254 PIT rate; `sample_granularity` reports the source
  sample format (`SS_granularity`), not the decoder output.