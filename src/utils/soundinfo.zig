//! MSS wire-layout constants and structs shared across layers.
//!
//! Leaf module: imports only `build_options` (the selected MSS version), so
//! pure engine files (audio_detect.zig) take the AILSOUNDINFO layout and the
//! file-header scan bound from here instead of importing root.zig, the
//! stateful hub that imports them back. Same pattern as limits.zig and
//! speaker.zig. `root.zig` re-exports the names (`openmiles.AILSOUNDINFO`,
//! `openmiles.AILMIXINFO` keep public spellings); scripts/check_header.py
//! reads the structs here.

const std = @import("std");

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

/// ADPCMDATA (mss.h): per-stream IMA ADPCM decode state. Only used here to size
/// AILMIXINFO correctly; UINTa fields are pointer-sized.
const ADPCMDATA = extern struct {
    blocksize: u32 = 0,
    extrasamples: u32 = 0,
    blockleft: u32 = 0,
    step: u32 = 0,
    savesrc: usize = 0,
    sample: u32 = 0,
    destend: usize = 0,
    srcend: usize = 0,
    samplesL: u32 = 0,
    samplesR: u32 = 0,
    moresamples: [16]u16 = @splat(0),
};
comptime {
    // ADPCMDATA sizes AILMIXINFO.mss_adpcm and so that struct's stride. Lock
    // the mss.h field order (UINTa savesrc/destend/srcend are pointer-sized;
    // the rest U32 + U16[16]).
    const field_names = @typeInfo(ADPCMDATA).@"struct".field_names;
    const order = [_][]const u8{
        "blocksize",   "extrasamples", "blockleft", "step",     "savesrc",
        "sample",      "destend",      "srcend",    "samplesL", "samplesR",
        "moresamples",
    };
    if (field_names.len != order.len) @compileError("ADPCMDATA field count drifted");
    for (order, 0..) |fname, i| {
        if (!std.mem.eql(u8, field_names[i], fname)) @compileError("ADPCMDATA field order drifted at " ++ fname);
    }
}

/// AILMIXINFO (mss.h): one input to the software mixer. Begins with an
/// AILSOUNDINFO, so an AILSOUNDINFO* and an AILMIXINFO* coincide for the first
/// source; the full layout is needed to stride an array of sources.
pub const AILMIXINFO = extern struct {
    Info: AILSOUNDINFO = .{},
    mss_adpcm: ADPCMDATA = .{},
    src_fract: u32 = 0,
    left_val: i32 = 0,
    right_val: i32 = 0,
};
comptime {
    // AIL_size_processed_digital_audio / AIL_process_digital_audio stride an
    // AILMIXINFO array by @sizeOf and alias an AILSOUNDINFO* over the first
    // source's Info, so Info MUST be at offset 0 and the field order is ABI.
    // Lock both (a leading-field change would mis-stride every source).
    if (@offsetOf(AILMIXINFO, "Info") != 0) @compileError("AILMIXINFO.Info must be at offset 0 (AILSOUNDINFO* aliases AILMIXINFO*)");
    const field_names = @typeInfo(AILMIXINFO).@"struct".field_names;
    const order = [_][]const u8{ "Info", "mss_adpcm", "src_fract", "left_val", "right_val" };
    if (field_names.len != order.len) @compileError("AILMIXINFO field count drifted");
    for (order, 0..) |fname, i| {
        if (!std.mem.eql(u8, field_names[i], fname)) @compileError("AILMIXINFO field order drifted at " ++ fname);
    }
}
