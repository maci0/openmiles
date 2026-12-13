# Miles Sound System (MSS) Standard Plugins & Codecs

MSS uses external providers for 3D audio, DSP filters and compressed audio
decoding, usually in the application directory or a `redist` folder.

## 1. 3D Audio Providers (`.m3d`)
These plugins implement 3D spatialization. MSS typically ships software fallbacks and hardware-specific wrappers.

| File | Provider Name | Description |
|------|---------------|-------------|
| `Mssfast.m3d` | Miles Fast 2D | Optimized 2D software mixing with basic panning. |
| `Mss3d.m3d` | Miles 3D Audio | Standard software-based 3D spatialization. |
| `Mssds3d.m3d` | DirectSound3D | Wrapper for Microsoft DirectSound3D hardware acceleration. |
| `Msseax.m3d` | Creative EAX | Support for Environmental Audio Extensions (EAX 1.0 - 4.0). |
| `Mssrsx.m3d` | Intel RSX | Intel Realistic Sound Experience spatializer. |
| `Mssq3d.m3d` | QSound Q3D | QSound's proprietary 3D audio technology. |
| `Mssa3d.m3d` | Aureal A3D | Hardware acceleration for Aureal Vortex sound cards. |
| `Msssens.m3d` | Sensaura 3D | Multi-platform 3D audio technology (common on early AC'97). |
| `Mssdolby.m3d` | Dolby Surround | Encoding logic for matrix-based surround sound. |

## 2. Digital Filter Providers (`.flt`)
Filters are opened with `AIL_open_filter`; attachment to a sample is
internal-only (see below), so external callers get filtered audio through
`AIL_set_sample_low_pass_cut_off` instead.

| File | Filter Name | Common Use Cases |
|------|-------------|------------------|
| `Msslowp.flt` | Low-pass Filter | Underwater effects, muffled sounds behind walls. |
| `Mssreverb.flt` | Environmental Reverb | Hallways, caves, large open spaces. |
| `Mssdsp.flt` | General DSP | Parametric EQ, pitch shifting, and custom effects. |

## 3. Audio Stream Interface (ASI) Codecs (`.asi`)

ASI providers are decoders for compressed formats. They register with the RIB (RAD Interface Broker) system during `AIL_startup()` and are queried by the game via `RIB_enumerate_providers("ASI stream", ...)` before calling `AIL_open_stream`.

### Known ASI Plugins

| File(s) | Codec | Introduced | Handled Formats | Proprietary? |
|---------|-------|-----------|-----------------|--------------|
| `Mp3dec.asi` | MPEG Layer 3 (early) | MSS 3.x | `.mp3` | Yes |
| `Mssmp3.asi` | MPEG Layer 3 (optimized) | MSS 5.x | `.mp3` | Yes |
| `Mss64mp3.asi` | MPEG Layer 3 (x64) | MSS 6.1+ | `.mp3` | Yes |
| `Mssogg.asi` / `Ogg.asi` | Ogg Vorbis | MSS 6.1+ | `.ogg` | External plugin only |
| `Mss64ogg.asi` | Ogg Vorbis (x64) | MSS 6.1+ | `.ogg` | External plugin only |
| `Mssvoice.asi` | Voxware MetaVoice (meta) | MSS 5.x | `.wav` (encoded) | Yes |
| `Mssv12.asi` | Voxware MetaVoice VR12 | MSS 5.x | `.wav` (1200 bps speech) | Yes |
| `Mssv24.asi` | Voxware MetaVoice RT24 | MSS 5.x | `.wav` (2400 bps speech) | Yes |
| `Mssv29.asi` | Voxware MetaVoice RT29 | MSS 5.x | `.wav` (2900 bps speech) | Yes |
| `Binkawin.asi` / `Bink.asi` | Bink Audio | MSS 9.x | Bink audio (`AILFILETYPE_BINKA`) | Yes (RAD) |
| `Binkawin64.asi` | Bink Audio (x64) | MSS 9.x | Bink audio (`AILFILETYPE_BINKA`) | Yes (RAD) |
| `Mss32.asi` | Legacy Bridge | MSS 6.x | (compatibility shim) | Yes |

### RIB Interface Registration

Every ASI plugin registers **two** interfaces with the RIB system:

1. **`"ASI codec"`**: identifies the plugin as an audio codec provider.
2. **`"ASI stream"`**: identifies streaming/playback capability; this is what games query.

Games call `RIB_enumerate_providers("ASI stream", ...)` to check whether MP3/etc. streaming is available. If no provider with an `"ASI stream"` interface is found, the game silently skips background music.

### ASI Interface Entry Reference

Each interface is an array of `RIB_INTERFACE_ENTRY` structs. The core entries every ASI codec must provide:

| Entry Name | Type | Purpose |
|-----------|------|---------|
| `ASI stream open` | `RIB_FUNCTION` | Opens a compressed file and returns an opaque stream handle. Signature: `(file_tag: u32, filename: [*:0]const u8, open_flags: u32) -> ?*ASI_stream` |
| `ASI stream close` | `RIB_FUNCTION` | Closes and frees a stream handle. |
| `ASI stream process` | `RIB_FUNCTION` | Decodes the next chunk of PCM data from the stream into a caller-supplied buffer. Returns bytes written. |
| `ASI stream seek` | `RIB_FUNCTION` | Seeks to a byte position within the decoded PCM output. |
| `ASI stream attribute` | `RIB_FUNCTION` | Queries a named attribute of the stream (for example `"OUTPUT RATE"`, `"OUTPUT CHANNELS"`, `"OUTPUT BITS"`). |
| `Input file types` | `RIB_ATTRIBUTE` | Null-separated list of handled extensions, for example `".mp3\0"`, `".wav\0"`, `".flac\0"`. |
| `Output file types` | `RIB_ATTRIBUTE` | Null-separated list of output formats, typically `".raw\0.pcm\0"`. |

Real MSS plugins register additional codec-specific entries (10-23 total per interface), including:

| Entry Name | Type | Notes |
|-----------|------|-------|
| `Minimum input block size` | `RIB_ATTRIBUTE` | Minimum buffer size the codec needs to decode a single frame. |
| `ASI stream property` | `RIB_FUNCTION` | Advanced property get/set (codec-specific). |
| `Name` | `RIB_ATTRIBUTE` | Human-readable codec name (for example `"Miles MP3 Decoder"`). |
| `Version` | `RIB_ATTRIBUTE` | Version string. |

OpenMiles registers a **7-entry simplified interface** covering the 5 core functions plus 2 file-type attributes. Games only call the core 5 functions.

### Stream Attribute Names

Standard attribute names for `ASI stream attribute(stream, name)`:

| Attribute Name | Returns | Description |
|---------------|---------|-------------|
| `"OUTPUT RATE"` | `i32` | Sample rate of the decoded PCM (for example 44100). |
| `"OUTPUT CHANNELS"` | `i32` | Number of channels (1 = mono, 2 = stereo). |
| `"OUTPUT BITS"` | `i32` | Bits per sample in the decoded PCM. For a stream OpenMiles decoded, the value is the decoder's output depth (16 for the formats it handles). |

## 4. Console Specific Providers (v7.x+)
On consoles like PS2, Xbox, and Wii, providers often managed specific hardware DMA channels.

- **`Mssps2.m3d`**: PS2 SPU2 hardware acceleration.
- **`Mssxbox.m3d`**: Original Xbox MCPX hardware acceleration.

## 5. OpenMiles Built-in Replacement Status

### How It Works

`AIL_startup()` registers the built-in ASI provider as `"ASI codec"` and
`"ASI stream"`. Games can find it with
`RIB_enumerate_providers("ASI stream", ...)` before calling `AIL_open_stream`,
which decodes supported formats with miniaudio. On v5 and later builds
(`first_plugin_version` in `src/root.zig`), `AIL_startup()` also scans the
game directory for external `.asi`, `.m3d`, and `.flt` files, opening a
digital driver scans the redist directory set with
`AIL_set_redist_directory`, and `RIB_load_application_providers(dir)` scans
any directory the game names. Loaded plugins supplement the built-in
provider; the decoder behind `AIL_open_stream` always uses miniaudio, so an
external `.asi` never takes over that call. v3 and v4 builds scan nothing.

### Coverage Matrix

| Format | Original Plugin | OpenMiles Built-in | Status |
|--------|----------------|-------------------|--------|
| MP3 | `Mp3dec.asi` / `Mssmp3.asi` | miniaudio `ma_decoder` | Decoded by the built-in |
| Ogg Vorbis | `Mssogg.asi` / `Ogg.asi` | none (no Vorbis backend compiled in) | Not decoded: `AIL_file_type` still names the format, and an external `.asi` can supplement the provider |
| WAV / PCM | (native in MSS) | miniaudio `ma_decoder` | Decoded by the built-in |
| FLAC | (not in original MSS) | miniaudio `ma_decoder` | Decoded by the built-in (beyond original MSS) |
| Voxware VR12 | `Mssv12.asi` | Not implemented | Not decoded by the built-in |
| Voxware RT24 | `Mssv24.asi` | Not implemented | Not decoded by the built-in |
| Voxware RT29 | `Mssv29.asi` | Not implemented | Not decoded by the built-in |
| Bink Audio | `Binkawin.asi` | Not implemented | Not decoded by the built-in |

### Filter Coverage

| Filter Type | Original Plugin | OpenMiles Built-in | Status |
|-------------|----------------|-------------------|--------|
| Low-pass Filter | `Msslowp.flt` | miniaudio `ma_lpf_node` | Openable and tunable through the Filter API; no export attaches an opened filter to a sample, so filtered playback goes through `AIL_set_sample_low_pass_cut_off`, which drives a built-in per-sample low-pass node (see below) |
| Environmental Reverb | `Mssreverb.flt` | Not implemented as a `.flt` plugin | Per-sample reverb available via `AIL_set_sample_reverb` (ma_delay_node) |
| General DSP | `Mssdsp.flt` | Not implemented | An external `.flt` can supplement the provider |

Open the built-in low-pass filter with `AIL_open_filter`. It can be tuned
by cutoff and order through `AIL_filter_property` (v7+) or, in 6.x,
`AIL_filter_attribute` (`MSS_BEFORE(67)` in `src/mss.h`), which clamps the
cutoff to 20 Hz to the driver's Nyquist. No Miles release exported the
attachment setter, so an external caller cannot route a sample through an
opened filter (see below); `AIL_set_sample_low_pass_cut_off` gives filtered
audio without one.
The v7+ `AIL_filter_property` takes the provider handle the filter was
opened for, name and before/new/after triplet. It applies the same clamping
and returns 0, or 2 for an unknown property
or a provider without an open filter. `AIL_sample_stage_property` does the
same for the sample's attached filter at `SP_FILTER_0..7`.
`AIL_enumerate_*_properties` fills Cutoff and Order `RIB_INTERFACE_ENTRY`
records with a name, index token, and `RIB_FLOAT` subtype.

No Miles release exported 6.x `AIL_set_sample_filter` or
`AIL_set_filter_attribute`, so both are in `never_export`, and no build
exports sample filter attachment. The exported 6.x setters
(`AIL_set_filter_preference`, `AIL_set_filter_sample_preference`,
`AIL_set_filter_stream_preference`) operate on attached filters, and the
6.x getters (`AIL_filter_sample_attribute`, `AIL_filter_stream_attribute`)
read them, but nothing exported attaches one first, so an external caller
reaches the attached-filter paths only through the internal
`AIL_set_sample_filter` that tests call directly.
`AIL_set_sample_low_pass_cut_off` (v6.5+) stores the normalized cutoff,
forwards it if a filter is attached, and drives a built-in per-sample
low-pass node otherwise, so external callers get filtered audio without
attaching a filter. See
[docs/API_STATUS.md](API_STATUS.md) for the per-function list and
`src/mss.h` for the declarations.

Per-sample reverb (via `AIL_set_sample_reverb`/`AIL_set_stream_reverb`/`AIL_quick_set_reverb`) uses a `ma_delay_node` that maps `room_type`→decay, `level`→wet/dry mix, `reflect_time`→delay frames. It is independent of the Filter API.

### What Would Be Needed for Full Replacement

| Codec | Difficulty | Approach |
|-------|-----------|----------|
| **Voxware MetaVoice** | Hard | Proprietary low-bitrate speech codec (1200-2900 bps) with no open-source implementation. Few games rely on it heavily. |
| **Bink Audio** | Medium | RAD Game Tools' proprietary codec. FFmpeg has an open-source Bink audio decoder (`libavcodec/binkaudio.c`) that a lightweight decode wrapper could integrate. |

### Architecture Diagram

```mermaid
graph TD
    A["Game calls<br/>AIL_open_stream('music.mp3')"] --> B

    B["OpenMiles AIL_open_stream<br/><i>src/api/stream.zig</i>"] --> C

    C["Sample.loadFromFile()<br/><i>src/engine/digital.zig</i><br/><br/>Uses miniaudio ma_decoder<br/>MP3 (dr_mp3)<br/>WAV (dr_wav) | FLAC (dr_flac)"] --> D

    D["miniaudio ma_engine<br/>WASAPI / PulseAudio / CoreAudio"]
```

RIB's `"ASI stream"` registration only lets games check codec support before
calling `AIL_open_stream`. OpenMiles decodes directly through miniaudio.
