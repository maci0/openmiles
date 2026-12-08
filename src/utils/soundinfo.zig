//! MSS wire-layout constants and structs shared across layers.
//!
//! A leaf module: imports only `build_options` (the selected MSS version),
//! so pure engine files that name the AILSOUNDINFO layout or the file-header
//! scan bound (audio_detect.zig) take them from here instead of importing
//! root.zig — the stateful hub that imports them back. Same pattern as
//! limits.zig (max_file_load_bytes) and speaker.zig. `root.zig` re-exports
//! both names, so `openmiles.AILSOUNDINFO` keeps its public spelling, and
//! scripts/check_header.py reads the struct from this file.

// AIL_MAX_FILE_HEADER_SIZE bounds how far AIL_file_type scans for an MPEG frame
// sync (miscutil.cpp clamps the scan length to it). MSS 7.0 doubled it from 4096
// to 8192 — verified by disassembling AIL_file_type in the reference DLLs: 6.5h
// clamps with the immediate 0x1000, while 7.0k and 8.0e use 0x2000. A too-large
// limit can false-positive a non-MPEG file whose junk happens to contain a sync
// pattern past the real cutoff, so the value must match the target version.
pub const max_file_header_size: usize = if (@import("build_options").mss_version >= 70) 8192 else 4096;

// MSS 8.0 added a `channel_mask` (U32) field between `channels` and `samples`
// (for multichannel WAVE_FORMAT_EXTENSIBLE data). Confirmed by disassembling
// AIL_API_set_sample_info across the reference DLLs: 8.0e and 9.1d read
// channel_mask at info+0x18 (cmp ~0U), do `channels << 16` for the multichannel
// DIG_F path, and read block_size at info+0x20 — the 10-field/40-byte layout.
// 7.0k has no channel_mask, no multichannel shift, and reads block_size at
// info+0x1c — the 9-field/36-byte layout, matching the 3.x/6.1 headers. So the
// boundary is 8.0, not 9.0.
pub const AILSOUNDINFO = if (@import("build_options").mss_version >= 80) extern struct {
    format: i32 = 0,
    data_ptr: ?*const anyopaque = null,
    data_len: u32 = 0,
    rate: u32 = 0,
    bits: i32 = 0,
    channels: i32 = 0,
    channel_mask: u32 = 0,
    samples: u32 = 0,
    block_size: u32 = 0,
    initial_ptr: ?*const anyopaque = null,
} else extern struct {
    format: i32 = 0,
    data_ptr: ?*const anyopaque = null,
    data_len: u32 = 0,
    rate: u32 = 0,
    bits: i32 = 0,
    channels: i32 = 0,
    samples: u32 = 0,
    block_size: u32 = 0,
    initial_ptr: ?*const anyopaque = null,
};
