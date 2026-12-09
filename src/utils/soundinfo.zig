//! MSS wire-layout constants and structs shared across layers.
//!
//! Leaf module: imports only `build_options` (the selected MSS version), so
//! pure engine files (audio_detect.zig) take the AILSOUNDINFO layout and the
//! file-header scan bound from here instead of importing root.zig, the
//! stateful hub that imports them back. Same pattern as limits.zig and
//! speaker.zig. `root.zig` re-exports both names (`openmiles.AILSOUNDINFO`
//! keeps its public spelling); scripts/check_header.py reads the struct here.

// AIL_MAX_FILE_HEADER_SIZE bounds how far AIL_file_type scans for an MPEG frame
// sync (miscutil.cpp clamps the scan length to it). MSS 7.0 doubled it from 4096
// to 8192, per AIL_file_type disassembly: 6.5h clamps with immediate 0x1000,
// 7.0k and 8.0e with 0x2000. Must match the target version: a larger limit can
// false-positive on non-MPEG junk holding a sync pattern past the real cutoff.
pub const max_file_header_size: usize = if (@import("build_options").mss_version >= 70) 8192 else 4096;

// MSS 8.0 added `channel_mask` (U32) between `channels` and `samples` (for
// multichannel WAVE_FORMAT_EXTENSIBLE). Per AIL_API_set_sample_info
// disassembly: 8.0e and 9.1d read channel_mask at info+0x18 (cmp ~0U), shift
// `channels << 16` for the multichannel DIG_F path, and read block_size at
// info+0x20 (10 fields, 40 bytes). 7.0k has neither and reads block_size at
// info+0x1c (9 fields, 36 bytes, as the 3.x/6.1 headers). Boundary: 8.0, not 9.0.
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
