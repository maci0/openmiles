# OpenMiles API Implementation Status

Behavioural status of MSS v3-v9. Swept `-Dmss-version` builds (`3`, `4`, `5`, `6.1`, `6.5`, `7`, `8`, `9`) match reference `mss32.dll` decorated tables with 0 missing exports (`scripts/check_all_versions.sh`); `6`/`6.6` (66) and `6.0` (60) are unswept (header-checked via `scripts/check_header.py`). Zig unit/fuzz tests cover every export; CI runs `native_rib_test` (`make harnesses`), not the four Windows C harnesses. `never_export` (`src/main.zig`, 36 names) are omitted from `src/mss.h` and DLLs (Zig tests only). `ver`/`ver_max` in `src/main.zig` gates each range.

Legend: 🟢 Implemented | 🟡 Partial | ⚪ Stub

## Core System *(v3+, redist/latency/VFS v6+)*
| Function | Status | Notes |
|----------|--------|-------|
| `AIL_HWND` | ⚪ Stub | Returns null; not applicable under miniaudio |
| `AIL_background` | ⚪ Stub | Returns null; not applicable |
| `AIL_lock` | ⚪ Stub | No-op; miniaudio manages synchronization |
| `AIL_lock_mutex` | ⚪ Stub | No-op; miniaudio manages synchronization |
| `AIL_unlock` | ⚪ Stub | No-op; miniaudio manages synchronization |
| `AIL_unlock_mutex` | ⚪ Stub | No-op; miniaudio manages synchronization |
| `AIL_debug_printf` | ⚪ Stub | Discards args; uses Zig logger |
| `AIL_get_DirectSound_info` | ⚪ Stub | No-op; nulls out-params (no DirectSound) |
| `AIL_set_DirectSound_HWND` | ⚪ Stub | No-op (no DirectSound) |
| `AIL_digital_CPU_percent` | 🟡 Partial | Active voices vs 32-voice budget |
| `AIL_background_CPU_percent` | 🟡 Partial | Same estimate over primary driver; 0 if closed |
| `AIL_MMX_available`, `AIL_delay`, `AIL_ms_count`, `AIL_us_count`, `AIL_set_error`, `AIL_last_error`, `AIL_sprintf`, `AIL_digital_configuration`, `DllMain`, `AIL_digital_latency`, `AIL_serve` | 🟢 Implemented | `MMX`=1; `last_error`=`""`; `serve` advances auto-3D (audio thread mixes) |
| `AIL_file_error`, `AIL_file_read`, `AIL_file_size`, `AIL_file_type`, `AIL_file_write`, `AIL_set_file_callbacks`, `AIL_file_callbacks`, `AIL_set_file_async_callbacks` | 🟢 Implemented | `AIL_file_callbacks` v9 VFS; async runs sync |
| `AIL_startup`, `AIL_shutdown`, `AIL_set_redist_directory`, `AIL_get_preference`, `AIL_set_preference` | 🟢 Implemented | `startup` registers `"ASI codec"`/`"ASI stream"` + scans; `redist` <=259 UTF-16 / 779 B (refused path keeps prior dir); prefs >=N_PREFS (46 pre-9, 40 at 9.x) -> 0 + log |

## RIB / ASI Plugin System *(v5+)*
| Function | Status | Notes |
|----------|--------|-------|
| `AIL_request_EOB_ASI_reset`, `RIB_error`, `RIB_type_string`, `RIB_alloc_provider_handle`, `RIB_free_provider_handle`, `RIB_register_interface`, `RIB_unregister_interface`, `RIB_provider_library_handle`, `RIB_provider_system_data`, `RIB_set_provider_system_data`, `RIB_provider_user_data`, `RIB_set_provider_user_data`, `RIB_request_interface`, `RIB_request_interface_entry`, `RIB_enumerate_interface`, `RIB_enumerate_providers`, `RIB_find_provider`, `RIB_find_file_provider`, `RIB_find_files_provider`, `RIB_find_file_dec_provider`, `RIB_load_provider_library`, `RIB_free_provider_library`, `RIB_load_application_providers`, `RIB_load_static_provider_library` | 🟢 Implemented | Registration-order enum; `.asi`/`.m3d`/`.flt` scan; static calls linked `RIB_Main` |
| `AIL_open_ASI_provider`, `AIL_close_ASI_provider`, `AIL_ASI_provider_attribute` | 🟢 Implemented | `never_export`; temp-file load (`%TEMP%`/`$TMPDIR`/cwd), content-deduped, refcounted |

## Digital Audio Driver *(v3-v6.0 `waveOut`, v6.1+ `open_digital_driver`)*
| Function | Status | Notes |
|----------|--------|-------|
| `AIL_set_digital_driver_processor` | 🟡 Partial | Callback stored and round-tripped; not invoked |
| `AIL_primary_digital_driver`, `AIL_open_digital_driver`, `AIL_close_digital_driver`, `AIL_process_digital_audio`, `AIL_size_processed_digital_audio`, `AIL_set_digital_master_volume`, `AIL_digital_master_volume` | 🟢 Implemented | Refcounted miniaudio engine (`bits` ignored); 16-bit PCM + mono downmix; linear master 0-127 |

## Sample Management *(v3+)*
| Function | Status | Notes |
|----------|--------|-------|
| `AIL_minimum_sample_buffer_size` | 🟡 Partial | ~46 ms at rate/format, >=2048 B (0 null); approximates hardware buffer |
| `AIL_set_sample_processor` | 🟡 Partial | Callback stored per stage; not invoked |
| `AIL_allocate_sample_handle`, `AIL_release_sample_handle`, `AIL_allocate_file_sample`, `AIL_init_sample`, `AIL_WAV_file_write`, `AIL_WAV_info`, `AIL_compress_ADPCM`, `AIL_decompress_ADPCM`, `AIL_set_sample_adpcm_block_size`, `AIL_sample_granularity`, `AIL_set_sample_file`, `AIL_set_named_sample_file`, `AIL_set_sample_address`, `AIL_set_sample_type`, `AIL_active_sample_count`, `AIL_sample_user_data`, `AIL_set_sample_user_data`, `AIL_load_sample_buffer`, `AIL_sample_buffer_info`, `AIL_sample_buffer_ready`, `AIL_register_SOB_callback`, `AIL_register_EOB_callback`, `AIL_register_EOS_callback` | 🟢 Implemented | `init_sample` resets all state; `granularity` matches `SS_granularity`; zero-copy ping-pong `ma_data_source` (full slot -> -1 + error) |
| `AIL_start_sample`, `AIL_stop_sample`, `AIL_resume_sample`, `AIL_end_sample`, `AIL_sample_status`, `AIL_pause_sample`, `AIL_sample_volume`, `AIL_set_sample_volume`, `AIL_sample_pan`, `AIL_set_sample_pan`, `AIL_set_sample_volume_pan`, `AIL_sample_playback_rate`, `AIL_set_sample_playback_rate`, `AIL_sample_loop_count`, `AIL_set_sample_loop_count`, `AIL_set_sample_loop_block`, `AIL_sample_ms_position`, `AIL_set_sample_ms_position`, `AIL_sample_position`, `AIL_set_sample_position`, `AIL_sample_reverb`, `AIL_set_sample_reverb`, `AIL_set_sample_low_pass_cut_off`, `AIL_sample_low_pass_cut_off` | 🟢 Implemented | `start` rewinds; `stop` in place; `end` -> `SMP_DONE` + EOB/EOS once; `pause_sample` `never_export`; curve `(v/127)^(10/6)` (linear pre-6.5); `volume_pan` verbatim; rate default 11025; loop count `0=inf, 1=once` (-1 on null); `ma_delay_node` reverb; per-sample LPF |

## Streaming Audio *(v3+)*
| Function | Status | Notes |
|----------|--------|-------|
| `AIL_set_stream_processor` | 🟡 Partial | Callback stored per stage; not invoked |
| `AIL_auto_service_stream` | ⚪ Stub | No-op; miniaudio services internally |
| `AIL_open_stream`, `AIL_close_stream`, `AIL_start_stream`, `AIL_pause_stream`, `AIL_service_stream`, `AIL_stream_status`, `AIL_stream_info`, `AIL_stream_position`, `AIL_set_stream_position`, `AIL_stream_ms_position`, `AIL_set_stream_ms_position`, `AIL_stream_volume`, `AIL_set_stream_volume`, `AIL_stream_pan`, `AIL_set_stream_pan`, `AIL_stream_playback_rate`, `AIL_set_stream_playback_rate`, `AIL_stream_loop_count`, `AIL_set_stream_loop_count`, `AIL_set_stream_loop_block`, `AIL_stream_reverb`, `AIL_set_stream_reverb`, `AIL_stream_user_data`, `AIL_set_stream_user_data`, `AIL_register_stream_callback`, `AIL_register_EOF_callback`, `AIL_set_stream_low_pass_cut_off`, `AIL_stream_low_pass_cut_off`, `AIL_set_stream_volume_pan`, `AIL_stream_volume_pan`, `AIL_set_stream_volume_levels`, `AIL_stream_volume_levels`, `AIL_set_stream_reverb_levels`, `AIL_stream_reverb_levels` | 🟢 Implemented | Preloaded `Sample`; `service_stream` 0/-1; `stream_status` paused/idle -> `SMP_STOPPED` (-1 null); `volume_pan`/`volume_levels`/`reverb_levels` 6.5-6.6 only |

## MIDI API *(v3+)*
| Function | Status | Notes |
|----------|--------|-------|
| `AIL_MIDI_handle_reacquire` | ⚪ Stub | Returns 1; device sharing N/A |
| `AIL_MIDI_handle_release` | ⚪ Stub | Returns 1; device sharing N/A |
| `AIL_DLS_compact` | ⚪ Stub | No-op (miniaudio manages memory) |
| `DLSCompactMemory` | ⚪ Stub | No-op (miniaudio manages memory) |
| `AIL_compress_DLS` | ⚪ Stub | Returns 0; wave-pool encoding unsupported |
| `AIL_filter_DLS_with_XMI` | 🟡 Partial | Full DLS copy; no size-pruning |
| `AIL_set_DLS_processor` | 🟡 Partial | Callback stored; not invoked |
| `DLSMSSGetCPU` | 🟡 Partial | Digital driver CPU estimate |
| `AIL_open_XMIDI_driver`, `AIL_close_XMIDI_driver`, `AIL_open_midi_driver`, `AIL_close_midi_driver`, `AIL_create_wave_synthesizer`, `AIL_destroy_wave_synthesizer`, `AIL_DLS_open`, `AIL_DLS_close`, `AIL_DLS_load_file`, `AIL_DLS_load_memory`, `AIL_DLS_unload`, `AIL_DLS_unload_file`, `AIL_DLS_get_info`, `AIL_DLS_get_reverb`, `AIL_DLS_set_reverb`, `AIL_filter_DLS_attribute`, `AIL_set_filter_DLS_preference`, `DLSSetAttribute`, `DLSClose`, `DLSLoadFile`, `DLSLoadMemFile`, `DLSMSSOpen`, `DLSUnloadFile`, `DLSUnloadAll`, `DLSGetInfo`, `AIL_allocate_sequence_handle`, `AIL_release_sequence_handle`, `AIL_init_sequence`, `AIL_start_sequence`, `AIL_stop_sequence`, `AIL_pause_sequence`, `AIL_resume_sequence`, `AIL_end_sequence`, `AIL_sequence_status`, `AIL_sequence_volume`, `AIL_set_sequence_volume`, `AIL_sequence_loop_count`, `AIL_set_sequence_loop_count`, `AIL_sequence_ms_position`, `AIL_set_sequence_ms_position`, `AIL_sequence_tempo`, `AIL_set_sequence_tempo`, `AIL_active_sequence_count`, `AIL_sequence_position`, `AIL_sequence_user_data`, `AIL_set_sequence_user_data`, `AIL_branch_index`, `AIL_map_sequence_channel`, `AIL_true_sequence_channel`, `AIL_register_ICA_array`, `AIL_channel_notes`, `AIL_controller_value`, `AIL_send_channel_voice_message`, `AIL_send_sysex_message`, `AIL_lock_channel`, `AIL_release_channel`, `AIL_XMIDI_master_volume`, `AIL_set_XMIDI_master_volume`, `AIL_MIDI_to_XMI`, `AIL_extract_DLS`, `AIL_find_DLS`, `AIL_merge_DLS_with_XMI`, `AIL_list_DLS`, `AIL_list_MIDI`, `AIL_register_beat_callback`, `AIL_register_event_callback`, `AIL_register_prefix_callback`, `AIL_register_trigger_callback`, `AIL_register_sequence_callback`, `AIL_register_timbre_callback` | 🟢 Implemented | TinySoundFont SF2; repeat load dedups; `AIL_open_midi_driver`, `AIL_close_midi_driver`, `AIL_DLS_unload_file`, `AIL_pause_sequence` `never_export`; `AIL_DLS_get_info` `*PercentCPU=0`; seek replays CCs; tempo fade; GM/GS/XG sysex; 16-ch lock skips ch 9 |

## 3D Audio API *(v5+)*
| Function | Status | Notes |
|----------|--------|-------|
| `AIL_set_3D_orientation` | 🟡 Partial | Listener sets forward+up; sample sets forward only (up stored, not applied in miniaudio) |
| `AIL_enumerate_3D_providers`, `AIL_open_3D_provider`, `AIL_close_3D_provider`, `AIL_open_3D_listener`, `AIL_close_3D_listener`, `AIL_open_3D_object`, `AIL_close_3D_object`, `AIL_allocate_3D_sample_handle`, `AIL_release_3D_sample_handle`, `AIL_set_3D_sample_file`, `AIL_set_3D_sample_info`, `AIL_set_3D_sample_loop_block`, `AIL_3D_provider_attribute`, `AIL_set_3D_provider_preference`, `AIL_3D_sample_attribute`, `AIL_set_3D_sample_preference`, `AIL_enumerate_3D_provider_attributes`, `AIL_enumerate_3D_sample_attributes`, `AIL_start_3D_sample`, `AIL_stop_3D_sample`, `AIL_resume_3D_sample`, `AIL_end_3D_sample`, `AIL_3D_sample_status`, `AIL_3D_sample_volume`, `AIL_set_3D_sample_volume`, `AIL_3D_sample_loop_count`, `AIL_set_3D_sample_loop_count`, `AIL_3D_sample_playback_rate`, `AIL_set_3D_sample_playback_rate`, `AIL_3D_sample_offset`, `AIL_set_3D_sample_offset`, `AIL_3D_sample_length`, `AIL_3D_sample_ms_position`, `AIL_set_3D_sample_ms_position`, `AIL_register_3D_EOS_callback`, `AIL_active_3D_sample_count`, `AIL_3D_user_data`, `AIL_set_3D_user_data`, `AIL_set_3D_position`, `AIL_set_3D_velocity`, `AIL_set_3D_velocity_vector`, `AIL_set_listener_3D_position`, `AIL_set_listener_3D_velocity`, `AIL_set_listener_3D_orientation`, `AIL_3D_orientation`, `AIL_3D_position`, `AIL_3D_velocity`, `AIL_auto_update_3D_position`, `AIL_update_3D_position`, `AIL_update_sample_3D_position`, `AIL_update_listener_3D_position`, `AIL_set_3D_sample_distances`, `AIL_3D_sample_distances`, `AIL_set_sample_3D_distances`, `AIL_set_3D_sample_cone`, `AIL_3D_sample_cone`, `AIL_set_3D_sample_effects_level`, `AIL_3D_sample_effects_level`, `AIL_set_3D_sample_obstruction`, `AIL_3D_sample_obstruction`, `AIL_set_3D_sample_occlusion`, `AIL_3D_sample_occlusion`, `AIL_3D_distance_factor`, `AIL_set_3D_distance_factor`, `AIL_3D_doppler_factor`, `AIL_set_3D_doppler_factor`, `AIL_3D_rolloff_factor`, `AIL_set_3D_rolloff_factor`, `AIL_3D_room_type`, `AIL_set_3D_room_type`, `AIL_3D_speaker_type`, `AIL_set_3D_speaker_type` | 🟢 Implemented | Software 3D; `AIL_3D_sample_ms_position`/`set_*` `never_export`; S3D getters read MSS-space struct (Z-flip on miniaudio write); `3D_sample_loop_count` returns 0 on null; obstruction/occlusion verbatim (clamped at mix); `update_*` uses velocity * dt_ms; `AIL_set_3D_room_type` stores only (`AIL_set_room_type`/`AIL_set_digital_master_room_type` apply 26 EAX presets) |

## Filter, Timer, Quick, Redbook, Memory, Compression, Input & Legacy
| Function | Status | Notes |
|----------|--------|-------|
| `AIL_mem_use_free` | 🟡 Partial | Callback stored; internal allocator used |
| `AIL_mem_use_malloc` | 🟡 Partial | Callback stored; internal allocator used |
| `AIL_set_mem_callbacks` | 🟡 Partial | Callback stored; internal allocator used (`never_export`) |
| `AIL_midiOutClose` | ⚪ Stub | No-op; legacy midiOut N/A |
| `AIL_digital_handle_release` | ⚪ Stub | Returns 1 live, 0 null; no OS handle |
| `AIL_digital_handle_reacquire` | ⚪ Stub | Returns 1 live, 0 null |
| **Filter (v6+):** `AIL_open_filter`, `AIL_close_filter`, `AIL_enumerate_filters`, `AIL_filter_attribute`, `AIL_filter_property`, `AIL_sample_stage_property`, `AIL_enumerate_filter_attributes`, `AIL_enumerate_filter_sample_attributes`, `AIL_enumerate_filter_properties`, `AIL_enumerate_filter_sample_properties`, `AIL_enumerate_sample_stage_properties`, `AIL_set_filter_preference`, `AIL_filter_sample_attribute`, `AIL_filter_stream_attribute`, `AIL_set_filter_sample_preference`, `AIL_set_filter_stream_preference`, `AIL_set_sample_filter`, `AIL_set_filter_attribute` | 🟢 Implemented | `ma_lpf_node` (Cutoff/Order); `AIL_set_filter_attribute` (`never_export`) exported 6.x counterpart is `AIL_set_filter_preference`. No export attaches a filter (`AIL_set_sample_filter` is `never_export`), so external `AIL_filter_sample_attribute`/`AIL_filter_stream_attribute` read 0 and matching setters change nothing; use `AIL_set_sample_low_pass_cut_off` for filtered audio |
| **Timer (v3+):** `AIL_register_timer`, `AIL_release_timer_handle`, `AIL_release_all_timers`, `AIL_start_timer`, `AIL_stop_timer`, `AIL_start_all_timers`, `AIL_stop_all_timers`, `AIL_set_timer_frequency`, `AIL_set_timer_period`, `AIL_set_timer_divisor`, `AIL_set_timer_user`, `AIL_get_timer_highest_delay`, `AIL_set_timer_user_data` | 🟢 Implemented | 8254 PIT `d/1193180 s` (0=65536); `AIL_set_timer_user` returns prior value (`AIL_set_timer_user_data` `never_export`) |
| **Quick (v3+):** `AIL_quick_startup`, `AIL_quick_shutdown`, `AIL_quick_load`, `AIL_quick_load_mem`, `AIL_quick_load_and_play`, `AIL_quick_copy`, `AIL_quick_unload`, `AIL_quick_play`, `AIL_quick_halt`, `AIL_quick_status`, `AIL_quick_handles`, `AIL_quick_type`, `AIL_quick_set_volume`, `AIL_quick_set_speed`, `AIL_quick_set_reverb`, `AIL_quick_ms_length`, `AIL_quick_ms_position`, `AIL_quick_set_ms_position`, `AIL_quick_stop` | 🟢 Implemented | `quick_load_mem` owns copy; `quick_copy` returns null if sample holds no image; `quick_stop` `never_export` (use `quick_halt`) |
| **Redbook (v3+):** `AIL_redbook_open`, `AIL_redbook_open_drive`, `AIL_redbook_close`, `AIL_redbook_play`, `AIL_redbook_stop`, `AIL_redbook_pause`, `AIL_redbook_resume`, `AIL_redbook_status`, `AIL_redbook_tracks`, `AIL_redbook_track`, `AIL_redbook_track_info`, `AIL_redbook_position`, `AIL_redbook_eject`, `AIL_redbook_retract`, `AIL_redbook_id`, `AIL_redbook_set_volume`, `AIL_redbook_volume` | 🟢 Implemented | Emulated drive (silent; tracks=0, id=`""`, ms offsets) |
| **Memory (v3+/v8+):** `AIL_mem_alloc_lock`, `AIL_mem_free_lock`, `AIL_mem_open`, `AIL_mem_close`, `AIL_mem_write`, `AIL_mem_seek`, `AIL_mem_printf` | 🟢 Implemented | `AIL_mem_printf` 4096 B cap (overflow writes nothing, returns 0; v8+, `c_impl.c`) |
| **Compression (v5+):** `AIL_compress_ASI`, `AIL_decompress_ASI` | 🟢 Implemented | IMA-ADPCM WAV (~4:1) / miniaudio 16-bit PCM WAV |
| **Input (v6+):** `AIL_open_input`, `AIL_close_input`, `AIL_get_input_info`, `AIL_set_input_state` | 🟢 Implemented | 16-bit mono 44.1 kHz ring; returns frame count only (`AIL_input_open`/`close` `never_export`) |
| **Legacy:** `AIL_waveOutOpen`, `AIL_waveOutClose`, `AIL_midiOutOpen` | 🟢 Implemented | Refcounted digital driver / dummy handles |

## Event System & SoundBanks *(v8/v9; `Miles*` v9)*
| Function | Status | Notes |
|----------|--------|-------|
| `AIL_enqueue_event_*` / `AIL_event_system_command_queue_remaining` | 🟡 Partial | Builders track context/buffer/vars and enqueue on `end_named`; selection/filter/pos/vel accepted without gating |
| Audio output for event-driven sounds | ⚪ Not wired | Duration-tracked only, not routed to mixer (blocked on bank embedded audio); ramp/blend/LFO not live |
| Async file I/O (`MilesAsync*`) | ⚪ Stub | Startup/shutdown 1; read/cancel/status 0 |
| `AIL_create_event`, `AIL_close_event`, `AIL_add_*_event_step`, `AIL_next_event_step`, `MilesSetVarI/F`, `MilesGetVarI/F`, `MilesStartupEventSystem`, `MilesAddEventSystem`, `MilesShutdownEventSystem`, `MilesGetEventSystemState`, `AIL_open_soundbank`, `MilesAddSoundBank`, `*ReleaseSoundBank`, `MilesFindEvent`, `AIL_get_event_contents`, `AIL_sound_asset_filename`, `AIL_sound_asset_info`, `MilesEnqueueEvent*`, `MilesEnqueueEventByName`, `MilesStartSoundInstance`, `Miles*SoundInstances`, `MilesBegin/CompleteEventQueueProcessing`, `MilesClearEventQueue`, `MilesGetEventLength`, `MilesSetSoundStartOffset`, `MilesSetSoundLabelLimits`, `MilesEnumeratePresetPersists`, `MilesTextDumpEventSystem` | 🟢 Implemented | Byte-faithful `EVENT_STEP_INFO`; `MilesGetEventSystemState` memory stats stay 0; `BANK` path-deduped/refcounted, load-order lookup; `sound_asset_filename` v8 only; `PENDING`->`PLAYING`->`COMPLETE`, label glob/caps |

## Verification Notes

- **E2E (2026-04-14):** *Europa 1400 Gold* (Wine 11.6, `x86-windows` `ReleaseFast`): 4 ASI plugins + built-in codec, 3 WASAPI drivers, 48 samples, MP3 stream, WAV SFX.
- **Toolchain (Zig 0.17.1):** `src/utils/dynlib.zig` uses Win32 `LoadLibrary`/`GetProcAddress`/`FreeLibrary` on Windows (`std.DynLib` elsewhere).
- **Export parity (2026-05-31):** All 8 swept versions (3.6a, 4.0g, 5.0b, 6.1d, 6.5h, 7.0k, 8.0e, 9.1d) have 0 missing / 0 decoration mismatch (`AIL_init_sample` `@4->@12->@8`, v5 5-arg 3D distances, v7 DSP-stage `@16`, `MIX_RIB_MAIN` `@8/@20`, v8 vs v9 `Miles*`, v6.0 `AIL_input_info@4` vs v6.1+ `AIL_get_input_info@4`). `6`/`6.6`/`6.0` are `UNSWEPT`.
- **Behavioural audit (2026-06 vs MSS 9.x SDK):** Verbatim F32 getters; struct-backed MSS-space S3D getters; SDK sample/3D/stream lifecycles & -1 sentinels; master wet default 1.0, 26 EAX presets, 3D defaults (360/360/1.0, 200/1), full `AIL_init_sample` reset; per-ms velocity, 8254 PIT, source `SS_granularity`.
