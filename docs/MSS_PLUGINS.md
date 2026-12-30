# Miles Sound System (MSS) Plugins & Codecs

MSS loads external providers (`.m3d`, `.flt`, `.asi`) from the app or `redist` directory.

## Standard MSS Providers

- **3D (`.m3d`):** `Mssfast.m3d` (2D software), `Mss3d.m3d` (software 3D), `Mssds3d.m3d` (DirectSound3D), `Msseax.m3d` (EAX 1-4), `Mssrsx.m3d` (Intel RSX), `Mssq3d.m3d` (QSound), `Mssa3d.m3d` (Aureal A3D), `Msssens.m3d` (Sensaura), `Mssdolby.m3d` (Dolby Surround); console v7+: `Mssps2.m3d` (SPU2), `Mssxbox.m3d` (MCPX).
- **Filters (`.flt`):** `Msslowp.flt` (low-pass), `Mssreverb.flt` (reverb), `Mssdsp.flt` (general DSP).
- **ASI Codecs (`.asi`):** `Mp3dec.asi` (v3.x), `Mssmp3.asi` (v5.x), `Mss64mp3.asi` (v6.1+ x64) for `.mp3`; `Mssogg.asi`/`Ogg.asi`/`Mss64ogg.asi` (v6.1+, external only) for `.ogg`; `Mssvoice.asi` (meta), `Mssv12.asi` (VR12 1200 bps), `Mssv24.asi` (RT24 2400 bps), `Mssv29.asi` (RT29 2900 bps) (v5.x Voxware); `Binkawin.asi`/`Bink.asi`/`Binkawin64.asi` (v9.x, `AILFILETYPE_BINKA`); `Mss32.asi` (v6.x shim).

## RIB / ASI Interface

ASI plugins register `"ASI codec"` and `"ASI stream"` with RIB (games query `"ASI stream"` via `RIB_enumerate_providers` before `AIL_open_stream`; if none is found, games silently skip background music). OpenMiles registers a 7-entry interface (the 5 core functions games actually call + 2 file-type attributes; real plugins register 10-23 total entries per interface, such as `Minimum input block size`, `ASI stream property`, `Name`, `Version`):

| Entry | Type | Purpose |
|-------|------|---------|
| `ASI stream open` | `RIB_FUNCTION` | `(file_tag: u32, filename: [*:0]const u8, open_flags: u32) -> ?*ASI_stream` |
| `ASI stream close` / `process` / `seek` / `attribute` | `RIB_FUNCTION` | Close stream; decode PCM chunk (returns bytes); seek PCM byte pos; query `"OUTPUT RATE"` (`i32`), `"OUTPUT CHANNELS"` (`i32`, 1/2), `"OUTPUT BITS"` (`i32`, 16 for built-in) |
| `Input file types` / `Output file types` | `RIB_ATTRIBUTE` | Null-separated extensions (`".mp3\0"`, `".wav\0"`, `".flac\0"` -> `".raw\0.pcm\0"`) |

## OpenMiles Built-in Replacement

`AIL_startup()` registers the built-in ASI provider (`"ASI codec"`/`"ASI stream"`). On v5+ (`first_plugin_version`), `AIL_startup()`, `AIL_set_redist_directory` (driver open), and `RIB_load_application_providers(dir)` scan for `.asi`/`.m3d`/`.flt` to supplement built-ins; `AIL_open_stream` always decodes via miniaudio (`Sample.loadFromFile` -> `ma_decoder` -> `ma_engine`), never external `.asi`. v3/v4 scan nothing.

| Format / Filter | Built-in | Status |
|-----------------|----------|--------|
| MP3, WAV/PCM, FLAC | miniaudio `ma_decoder` | Decoded built-in (FLAC beyond original MSS) |
| Ogg Vorbis | None | `AIL_file_type` detects; external `.asi` supplements samples only (not `AIL_open_stream`) |
| Voxware VR12/RT24/RT29 | None | Unimplemented (proprietary, no OSS decoder) |
| Bink Audio | None | Unimplemented (FFmpeg `libavcodec/binkaudio.c` could wrap) |
| Low-pass (`Msslowp.flt`) | `ma_lpf_node` | Openable via `AIL_open_filter`, tunable (20 Hz..Nyquist, order) via `AIL_filter_property` (v7+, returns 0/2) or `AIL_filter_attribute` (6.x `MSS_BEFORE(67)`), `AIL_sample_stage_property` (`SP_FILTER_0..7`), `AIL_enumerate_*_properties`. `AIL_set_sample_filter`/`AIL_set_filter_attribute` are `never_export` (no Miles release exported them); external callers use `AIL_set_sample_low_pass_cut_off` (v6.5+, built-in per-sample LPF). |
| Reverb (`Mssreverb.flt`) / DSP (`Mssdsp.flt`) | `ma_delay_node` / None | Per-sample reverb via `AIL_set_sample_reverb`/`stream`/`quick` (`room_type`->decay, `level`->wet/dry, `reflect_time`->delay); external `.flt` can supplement DSP. |

See [docs/API_STATUS.md](API_STATUS.md) and `src/mss.h`.
