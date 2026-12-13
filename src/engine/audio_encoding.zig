//! WAV/IMA-ADPCM encoding helpers shared by the digital engine and audio detection.

const std = @import("std");
// Leaf imports, not the root hub: `audio_detect` imports this file and root
// imports both, so taking `ma`, `log` and the load ceiling from their leaf
// owners keeps the edge one-way (the limits.zig/speaker.zig pattern).
const ma = @import("ma_c");
const log = @import("../utils/logger.zig").log;
const builtin = @import("builtin");
const limits = @import("../utils/limits.zig");
const maResultDescription = @import("../utils/ma_result.zig").maResultDescription;

/// Bytes an IMA ADPCM WAV header occupies before its payload.
const adpcm_header_size: usize = 8 + 4 + 8 + 20 + 8 + 4 + 8;

fn wr16(b: []u8, p: *usize, v: u16) void {
    std.mem.writeInt(u16, b[p.*..][0..2], v, .little);
    p.* += 2;
}

fn wr32(b: []u8, p: *usize, v: u32) void {
    std.mem.writeInt(u32, b[p.*..][0..4], v, .little);
    p.* += 4;
}

/// Samples per channel in one IMA ADPCM block: one from the 4-byte-per-channel
/// header plus one per remaining nibble. `block_size` must exceed the header
/// (`4 * channels`) or the subtraction underflows; both callers check first.
/// Shared by the writers here and the reader in audio_detect.zig so block walk
/// and sample count cannot drift.
pub fn imaSamplesPerBlock(block_size: u32, channels: u32) u32 {
    return @divFloor((block_size - 4 * channels) * 8, 4 * channels) + 1;
}

/// Write the RIFF/WAVE + fmt (IMA ADPCM) + fact + data header for a `data_size`
/// byte payload into the front of `buf` (at least `adpcm_header_size` long).
/// Returns the payload offset. `block_size` must be a valid u16 block
/// alignment (both callers check); `total_per_ch` is the fact-chunk sample
/// count.
fn writeAdpcmWavHeader(
    buf: []u8,
    channels: u16,
    rate: u32,
    block_size: u32,
    samples_per_block: u32,
    total_per_ch: u32,
    data_size: u32,
) usize {
    const avg_bps: u32 = @intCast(@min(@divFloor(@as(u64, rate) * block_size, samples_per_block), std.math.maxInt(u32)));
    var o: usize = 0;
    @memcpy(buf[o .. o + 4], "RIFF");
    o += 4;
    wr32(buf, &o, @intCast(buf.len - 8));
    @memcpy(buf[o .. o + 4], "WAVE");
    o += 4;
    @memcpy(buf[o .. o + 4], "fmt ");
    o += 4;
    wr32(buf, &o, 20);
    wr16(buf, &o, 0x0011); // WAVE_FORMAT_IMA_ADPCM
    wr16(buf, &o, channels);
    wr32(buf, &o, rate);
    wr32(buf, &o, avg_bps);
    wr16(buf, &o, @intCast(block_size));
    wr16(buf, &o, 4); // bits per sample
    wr16(buf, &o, 2); // cbSize
    wr16(buf, &o, @intCast(samples_per_block)); // wSamplesPerBlock
    @memcpy(buf[o .. o + 4], "fact");
    o += 4;
    wr32(buf, &o, 4);
    wr32(buf, &o, total_per_ch);
    @memcpy(buf[o .. o + 4], "data");
    o += 4;
    wr32(buf, &o, data_size);
    return o;
}

/// Copy `sample_count` little-endian 16-bit samples out of a caller buffer
/// the engine does not own. The buffer is byte data (the C ABI gives void*):
/// casting it to a const i16 pointer assumes the caller aligned it to 2
/// bytes, which traps on the strict-alignment claimed targets (aarch64,
/// riscv64, ARM, thumb) and reads byte-swapped on a big-endian host, since
/// WAV PCM is little-endian. Bytes in, explicit endian out; null past
/// `max_bytes` (`sample_count` samples are 2x bytes) or on allocation
/// failure. The caller frees the copy with `allocator`.
pub fn copyLePcm16Owned(allocator: std.mem.Allocator, ptr: *const anyopaque, sample_count: usize, max_bytes: u64) ?[]i16 {
    if (@as(u64, @intCast(sample_count)) > max_bytes / 2) return null;
    const bytes: [*]const u8 = @ptrCast(ptr);
    const out = allocator.alloc(i16, sample_count) catch |err| {
        // Null also answers an oversize request above, so name which and the
        // size: the mixer (the one caller that omits rather than fails)
        // reports only this log, not a last-error string.
        log("copyLePcm16Owned: cannot allocate {d} bytes for {d} samples ({any})\n", .{ sample_count * @sizeOf(i16), sample_count, err });
        return null;
    };
    const src = bytes[0 .. sample_count * 2];
    if (builtin.cpu.arch.endian() == .little) {
        // Native little-endian (every claimed target): one memcpy, no swap
        // test or per-sample readInt. Still byte-wise, never a cast: the
        // caller buffer may be unaligned.
        @memcpy(@as([]u8, @ptrCast(out)), src);
    } else {
        for (0..sample_count) |i| out[i] = std.mem.readInt(i16, src[i * 2 ..][0..2], .little);
    }
    return out;
}

/// Wrap encoded IMA ADPCM blocks in a WAV container for a standard WAV decoder
/// (miniaudio). Same header as buildAdpcmWav, payload copied verbatim.
/// `block_size` is the block alignment; `total_per_ch` the decoded samples per
/// channel (the fact-chunk value).
pub fn wrapAdpcmInWav(alloc: std.mem.Allocator, adpcm: []const u8, block_size: u32, channels: u16, rate: u32, total_per_ch: u32) ![]u8 {
    if (channels == 0 or channels > 2) return error.InvalidParam;
    const ch: u32 = channels;
    // block_size is a u16 WAV field; reject out-of-range values so neither the
    // u16 store nor the (block_size-4*ch)*8 math can overflow.
    if (block_size <= 4 * ch or block_size > 0xFFFF) return error.InvalidParam;
    const samples_per_block: u32 = imaSamplesPerBlock(block_size, ch);
    // wSamplesPerBlock is u16; an in-range block alignment can imply more
    // (mono block_size 65535 -> 131063), which the store would truncate.
    if (samples_per_block > 0xFFFF) return error.InvalidParam;
    // Bound before allocating: callers pass file-derived slices, and the
    // wrapped copy must stay within the shared load ceiling.
    if (@as(u64, @intCast(adpcm.len)) > limits.max_file_load_bytes) return error.InvalidParam;
    if (adpcm.len > std.math.maxInt(u32)) return error.InvalidParam;
    // total_per_ch is a header value at every caller that asks for a wrap, so
    // bound it by the maximum the supplied blocks can hold (one partial final
    // block still occupies a whole block). A lying count otherwise inflates
    // the wrapped header alone, and the decoder then trusts it over the
    // blocks actually present.
    {
        const max_total: u64 = @divFloor(@as(u64, adpcm.len + block_size - 1), block_size) * samples_per_block; // ceil blocks
        if (@as(u64, total_per_ch) > max_total) return error.InvalidParam;
    }
    const data_size: u32 = @intCast(adpcm.len);
    var buf = try alloc.alloc(u8, adpcm_header_size + adpcm.len);
    errdefer alloc.free(buf);
    const o = writeAdpcmWavHeader(buf, channels, rate, block_size, samples_per_block, total_per_ch, data_size);
    @memcpy(buf[o..], adpcm);
    return buf;
}

/// Write the RIFF/WAVE + fmt (PCM) + data header for `data_size` payload
/// bytes into the front of `buf` (at least 44 long). Returns the payload
/// offset. `block_align` is the (already validated) frame size.
fn writePcmWavHeader(
    buf: []u8,
    channels: u16,
    sample_rate: u32,
    bits: u16,
    block_align: u16,
    data_size: u32,
) usize {
    const byte_rate: u32 = sample_rate *| @as(u32, channels) *| (@as(u32, bits) / 8);
    const riff_size: u32 = 36 + data_size;
    var o: usize = 0;
    @memcpy(buf[o .. o + 4], "RIFF");
    o += 4;
    wr32(buf, &o, riff_size);
    @memcpy(buf[o .. o + 4], "WAVE");
    o += 4;
    @memcpy(buf[o .. o + 4], "fmt ");
    o += 4;
    wr32(buf, &o, 16); // fmt chunk size
    wr16(buf, &o, 1); // PCM
    wr16(buf, &o, channels);
    wr32(buf, &o, sample_rate);
    wr32(buf, &o, byte_rate);
    wr16(buf, &o, block_align);
    wr16(buf, &o, bits);
    @memcpy(buf[o .. o + 4], "data");
    o += 4;
    wr32(buf, &o, data_size);
    return o;
}

/// Block alignment for a PCM header, or null when no header represents the
/// parameters exactly: zero channels or a non-multiple-of-8 bit depth
/// understate block_align/byte_rate (bits/8 floors), a frame size
/// overflowing the u16 block_align saturates there, and byte_rate past
/// u32 saturates at u32, so the fields disagree. Overflowing inputs are
/// refused instead of emitting an inconsistent WAV.
fn pcmBlockAlign(channels: u16, sample_rate: u32, bits: u16) ?u16 {
    if (channels == 0 or bits == 0 or bits % 8 != 0) return null;
    const bytes_per_sample: u32 = @as(u32, bits) / 8;
    if (@as(u32, channels) *| bytes_per_sample > std.math.maxInt(u16)) return null;
    // byte_rate must also fit its u32 field exactly: 2e9 Hz stereo 16-bit
    // is 8e9 B/s, and saturating the field would disagree with
    // rate*channels*bytes_per_sample.
    const byte_rate_wide: u64 = @as(u64, sample_rate) * @as(u64, channels) * @as(u64, bytes_per_sample);
    if (byte_rate_wide > std.math.maxInt(u32)) return null;
    return @intCast(@as(u32, channels) * bytes_per_sample);
}

/// Write a 44-byte PCM WAV header for `data_size` payload bytes into `buf`
/// (at least 44 long), leaving the payload area untouched. Returns false
/// when no header represents the parameters exactly (the checks
/// `buildWavFromPcm` makes); `buf` is then untouched.
pub fn writePcmWavHeaderIfValid(
    buf: []u8,
    channels: u16,
    sample_rate: u32,
    bits: u16,
    data_size: usize,
) bool {
    if (buf.len < 44) return false;
    if (data_size + 44 > limits.max_file_load_bytes) return false;
    if (data_size > std.math.maxInt(u32) - 44) return false;
    const block_align = pcmBlockAlign(channels, sample_rate, bits) orelse return false;
    _ = writePcmWavHeader(buf, channels, sample_rate, bits, block_align, @intCast(data_size));
    return true;
}

pub fn buildWavFromPcm(allocator: std.mem.Allocator, pcm_data: []const u8, channels: u16, sample_rate: u32, bits: u16) ![]u8 {
    // Bound before allocating (+44 header fits inside the same ceiling).
    if (@as(u64, @intCast(pcm_data.len)) + 44 > limits.max_file_load_bytes) return error.InvalidParam;
    if (pcm_data.len > std.math.maxInt(u32) - 44) return error.InvalidParam;
    const block_align = pcmBlockAlign(channels, sample_rate, bits) orelse return error.InvalidParam;
    const buf = try allocator.alloc(u8, pcm_data.len + 44);
    const o = writePcmWavHeader(buf, channels, sample_rate, bits, block_align, @intCast(pcm_data.len));
    @memcpy(buf[o..], pcm_data);
    return buf;
}

pub const ima_step_table = [89]i32{
    7,     8,     9,     10,    11,    12,    13,    14,    16,    17,   19,   21,   23,    25,    28,    31,
    34,    37,    41,    45,    50,    55,    60,    66,    73,    80,   88,   97,   107,   118,   130,   143,
    157,   173,   190,   209,   230,   253,   279,   307,   337,   371,  408,  449,  494,   544,   598,   658,
    724,   796,   876,   963,   1060,  1166,  1282,  1411,  1552,  1707, 1878, 2066, 2272,  2499,  2749,  3024,
    3327,  3660,  4026,  4428,  4871,  5358,  5894,  6484,  7132,  7845, 8630, 9493, 10442, 11487, 12635, 13899,
    15289, 16818, 18500, 20350, 22385, 24623, 27086, 29794, 32767,
};
pub const ima_index_table = [16]i32{ -1, -1, -1, -1, 2, 4, 6, 8, -1, -1, -1, -1, 2, 4, 6, 8 };

fn imaEncode(sample: i16, predictor: *i32, step_idx: *i32) u8 {
    // step_idx is 0..88 on entry: callers seed 0 and the clamp at the foot of
    // this fn keeps it there, so the table read needs no per-sample clamp.
    const step = ima_step_table[@intCast(step_idx.*)];
    const step_half = step >> 1;
    const step_quarter = step >> 2;
    var diff: i32 = @as(i32, sample) - predictor.*;
    var nibble: u8 = 0;
    if (diff < 0) {
        nibble = 8;
        diff = -diff;
    }
    if (diff >= step) {
        nibble |= 4;
        diff -= step;
    }
    if (diff >= step_half) {
        nibble |= 2;
        diff -= step_half;
    }
    if (diff >= step_quarter) {
        nibble |= 1;
    }
    var delta: i32 = step >> 3;
    if (nibble & 4 != 0) delta += step;
    if (nibble & 2 != 0) delta += step_half;
    if (nibble & 1 != 0) delta += step_quarter;
    if (nibble & 8 != 0) predictor.* -= delta else predictor.* += delta;
    predictor.* = std.math.clamp(predictor.*, -32768, 32767);
    // Clamp keeps step_idx in 0..88 for the next call (the table deltas
    // include +8 at the top and -1 at the bottom).
    step_idx.* = std.math.clamp(step_idx.* + ima_index_table[nibble], 0, 88);
    return nibble;
}

pub fn buildAdpcmWav(alloc: std.mem.Allocator, pcm: [*]const i16, total_per_ch: usize, channels: u16, rate: u32) ![]u8 {
    // IMA ADPCM WAV is mono or stereo only; >2 channels would underflow the
    // `block_size - 4*ch` samples-per-block computation below.
    if (channels == 0 or channels > 2) return error.InvalidParam;
    const ch: u32 = channels;
    // MSS block alignment (mssadpcm.cpp): 256<<(channels/2) (256 mono, 512
    // stereo), scaled up with the sample rate above 11025 Hz. Computed in u64 so
    // an adversarial rate can't overflow; clamped to the u16 blockalign field.
    var bs: u64 = @as(u64, 256) << @intCast(ch / 2);
    if (rate > 11025) bs *= (@as(u64, rate) + 5000) / 11025;
    if (bs <= 4 * ch or bs > 0xFFFF) return error.InvalidParam;
    const block_size: u32 = @intCast(bs);
    const samples_per_block: u32 = imaSamplesPerBlock(block_size, ch);
    // wSamplesPerBlock is u16; an in-range block alignment can imply more.
    if (samples_per_block > 0xFFFF) return error.InvalidParam;
    // Bound the sample count first: on the 32-bit target
    // `total_per_ch + samples_per_block - 1` and `num_blocks * block_size`
    // wrap before later checks could see it.
    if (total_per_ch > std.math.maxInt(u32)) return error.InvalidParam;
    const num_blocks: usize = total_per_ch / samples_per_block + @intFromBool(total_per_ch % samples_per_block != 0);
    // Samples past the end encode as 0 in every block below; hoist the
    // per-sample bounds checks into this remainder count (samples present
    // in the last block; every earlier block is full).
    const last_blk_samples: usize = if (num_blocks == 0) 0 else total_per_ch - (num_blocks - 1) * samples_per_block;
    // Reject inputs whose encoded size would not fit the 32-bit WAV size fields.
    const data_bytes: usize = num_blocks *| block_size;
    if (@as(u64, @intCast(data_bytes)) + adpcm_header_size > limits.max_file_load_bytes) return error.InvalidParam;
    if (data_bytes > std.math.maxInt(u32)) return error.InvalidParam;
    const data_size: u32 = @intCast(data_bytes);
    var buf = try alloc.alloc(u8, adpcm_header_size + data_size);
    errdefer alloc.free(buf);
    var o = writeAdpcmWavHeader(buf, channels, rate, block_size, samples_per_block, @intCast(total_per_ch), data_size);
    // MSS (mssadpcm.cpp) sets the IMA step index to 0 once and CARRIES it
    // across blocks (convert_to_adpcm reads/writes *plstepi/*prstepi), while
    // the predictor resets to each block's first sample, so each header
    // stores the carried step index, not 0. Carrying it keeps multi-block
    // output byte-identical to MSS (a per-block reset diverges from block 2).
    var sidx: i32 = 0;
    var sl: i32 = 0;
    var sr: i32 = 0;
    for (0..num_blocks) |blk| {
        const blk_start = blk * samples_per_block;
        // Present samples in this block: full except the last, which
        // holds the remainder (total_per_ch % samples_per_block, or a
        // full block when the total divides evenly).
        const blk_present: usize = if (blk + 1 < num_blocks) samples_per_block else last_blk_samples;
        const blk_out = buf[o .. o + block_size];
        o += block_size;
        if (channels == 1) {
            const init_s: i16 = if (blk_present > 0) pcm[blk_start] else 0;
            var pred: i32 = init_s;
            std.mem.writeInt(i16, blk_out[0..2][0..2], init_s, .little);
            blk_out[2] = @intCast(sidx);
            blk_out[3] = 0;
            var si: usize = 1;
            var ob: usize = 4;
            if (blk_present == samples_per_block) {
                // Full block: the byte loop stays inside total_per_ch, so
                // the per-sample bounds test cannot fire.
                while (ob < block_size) : (ob += 1) {
                    const s0 = pcm[blk_start + si];
                    si += 1;
                    const s1 = pcm[blk_start + si];
                    si += 1;
                    blk_out[ob] = imaEncode(s0, &pred, &sidx) | (imaEncode(s1, &pred, &sidx) << 4);
                }
            } else {
                while (ob < block_size) : (ob += 1) {
                    const s0: i16 = if (si < blk_present) pcm[blk_start + si] else 0;
                    si += 1;
                    const s1: i16 = if (si < blk_present) pcm[blk_start + si] else 0;
                    si += 1;
                    blk_out[ob] = imaEncode(s0, &pred, &sidx) | (imaEncode(s1, &pred, &sidx) << 4);
                }
            }
        } else {
            const il: i16 = if (blk_present > 0) pcm[blk_start * 2] else 0;
            const ir: i16 = if (blk_present > 0) pcm[blk_start * 2 + 1] else 0;
            var pl: i32 = il;
            var pr: i32 = ir;
            std.mem.writeInt(i16, blk_out[0..2][0..2], il, .little);
            blk_out[2] = @intCast(sl);
            blk_out[3] = 0;
            std.mem.writeInt(i16, blk_out[4..6][0..2], ir, .little);
            blk_out[6] = @intCast(sr);
            blk_out[7] = 0;
            // Full blocks need no per-sample bounds test: every earlier
            // block is full (blk_present == samples_per_block), so the
            // group is present whenever it starts inside the block.
            const full_blk = blk_present == samples_per_block;
            var grp: usize = 0;
            var ob: usize = 8;
            while (ob + 8 <= block_size) : ({
                grp += 1;
                ob += 8;
            }) {
                const base = blk_start + 1 + grp * 8;
                if (full_blk) {
                    for (0..4) |b| {
                        const si0 = base + b * 2;
                        const si1 = base + b * 2 + 1;
                        blk_out[ob + b] = imaEncode(pcm[si0 * 2], &pl, &sl) | (imaEncode(pcm[si1 * 2], &pl, &sl) << 4);
                    }
                    for (0..4) |b| {
                        const si0 = base + b * 2;
                        const si1 = base + b * 2 + 1;
                        blk_out[ob + 4 + b] = imaEncode(pcm[si0 * 2 + 1], &pr, &sr) | (imaEncode(pcm[si1 * 2 + 1], &pr, &sr) << 4);
                    }
                    continue;
                }
                const rel = base - blk_start;
                for (0..4) |b| {
                    const si0 = base + b * 2;
                    const si1 = base + b * 2 + 1;
                    const l0: i16 = if (rel + b * 2 < blk_present) pcm[si0 * 2] else 0;
                    const l1: i16 = if (rel + b * 2 + 1 < blk_present) pcm[si1 * 2] else 0;
                    blk_out[ob + b] = imaEncode(l0, &pl, &sl) | (imaEncode(l1, &pl, &sl) << 4);
                }
                for (0..4) |b| {
                    const si0 = base + b * 2;
                    const si1 = base + b * 2 + 1;
                    const r0: i16 = if (rel + b * 2 < blk_present) pcm[si0 * 2 + 1] else 0;
                    const r1: i16 = if (rel + b * 2 + 1 < blk_present) pcm[si1 * 2 + 1] else 0;
                    blk_out[ob + 4 + b] = imaEncode(r0, &pr, &sr) | (imaEncode(r1, &pr, &sr) << 4);
                }
            }
        }
    }
    return buf;
}

pub const DecodedPcm = struct {
    samples: []i16, // owned; free with the allocator passed to decodeWavToPcm
    channels: u32,
    rate: u32,
};

/// Decode at most `max_frames` frames of a WAV-wrapped IMA-ADPCM image to
/// owned interleaved 16-bit PCM (null = to the end, as
/// decodeWavToPcm). The mixer passes the frames its output reaches as a
/// prefix bound: frames past the bound are never read by the mix, and the
/// decoder is sequential, so stopping there yields the same prefix bits.
pub fn decodeWavToPcmFrameLimit(allocator: std.mem.Allocator, wav: []const u8, max_frames: ?u64) !DecodedPcm {
    var decoder: ma.ma_decoder = undefined;
    var cfg = ma.ma_decoder_config_init(ma.ma_format_s16, 0, 0);
    const init_result = ma.ma_decoder_init_memory(wav.ptr, wav.len, &cfg, &decoder);
    if (init_result != ma.MA_SUCCESS) {
        log("decodeWavToPcm: ma_decoder_init_memory failed ({d}: {s})\n", .{ init_result, maResultDescription(init_result) });
        return error.DecoderInitFailed;
    }
    defer _ = ma.ma_decoder_uninit(&decoder);

    const channels = @max(@as(u32, decoder.outputChannels), 1);
    const rate = @as(u32, decoder.outputSampleRate);

    var list: std.ArrayListUnmanaged(i16) = .empty;
    errdefer list.deinit(allocator);
    // Reserve the decoder-reported PCM size so appendSlice never
    // realloc-copies mid-decode. The frame count is header-derived (hours of
    // audio can be claimed in a kilobyte), so the hint is capped at the decoded
    // bound below; the loop's cap bounds only appends, not the reservation.
    var length_frames: u64 = 0;
    const length_result = ma.ma_decoder_get_length_in_pcm_frames(&decoder, &length_frames);
    if (length_result != ma.MA_SUCCESS) {
        log("decodeWavToPcm: measuring the decoded length failed ({d}: {s}); the decode grows on demand\n", .{ length_result, maResultDescription(length_result) });
    }
    const frame_cap: u64 = blk: {
        // A prefix bound past the stream length still decodes to the end.
        const by_limit = max_frames orelse std.math.maxInt(u64);
        const bound = @min(by_limit, length_frames);
        break :blk if (length_result == ma.MA_SUCCESS) bound else by_limit;
    };
    if (length_frames > 0) {
        const hint_frames = @min(length_frames, frame_cap);
        const hint: u64 = @min(@min(hint_frames *| @as(u64, channels), std.math.maxInt(usize)), limits.max_file_load_bytes / 2);
        list.ensureTotalCapacity(allocator, @intCast(hint)) catch |err| {
            log("decodeWavToPcm: reserving {d} samples failed ({any}); the decode grows on demand\n", .{ hint, err });
        };
    }

    // Decode straight into the reserved tail: one decoder call per chunk
    // and no memcpy from a scratch buffer. The chunk is the min of the
    // 16K-frame stride and the reserved tail, so a header-sized image
    // decodes in one read with zero copies; an unreserved (length-less)
    // decode grows geometrically and reads into the spanning capacity.
    // Heap-buffered (16-byte aligned): a stack array did not reliably
    // prevent a misaligned ma_int16 write inside miniaudio's IMA decoder.
    const chunk_items: usize = 4096 * 4;
    while (@as(u64, list.items.len) / channels < frame_cap) {
        const spare = list.capacity - list.items.len;
        const want: usize = if (spare >= chunk_items) chunk_items else blk: {
            if (spare == 0) {
                const grow: usize = @min(@max(list.items.len, chunk_items), limits.max_file_load_bytes / 2 -| list.items.len);
                list.ensureTotalCapacity(allocator, list.items.len + grow) catch return error.OutOfMemory;
            }
            break :blk list.capacity - list.items.len;
        };
        const buf = list.allocatedSlice()[list.items.len..];
        const have_frames: u64 = @as(u64, @intCast(list.items.len)) / channels;
        const chunk_frames: u64 = @min(@as(u64, @intCast(@min(want, buf.len) / channels)), frame_cap - have_frames);
        if (chunk_frames == 0) return error.DecodeFailed;
        var fr: u64 = 0;
        const read_result = ma.ma_decoder_read_pcm_frames(&decoder, buf.ptr, chunk_frames, &fr);
        // A decoder error leaves fr at 0 like a clean end of stream. Fail and
        // log the status rather than return a silently truncated image.
        if (read_result != ma.MA_SUCCESS and read_result != ma.MA_AT_END) {
            log("decodeWavToPcm: ma_decoder_read_pcm_frames failed with {d} ({s})\n", .{ read_result, maResultDescription(read_result) });
            return error.DecodeFailed;
        }
        if (fr == 0) break;
        // Cap decoded PCM at the file-load bound: a crafted header/length must
        // not expand a small image without limit (decompression bomb).
        // Saturating add: `fr` is decoder-reported, so a plain add can wrap
        // past the cap and admit the oversize decode it guards.
        if (@as(u64, @intCast(list.items.len)) +| fr *| channels > limits.max_file_load_bytes / 2) {
            return error.DecodeFailed;
        }
        list.items.len += @intCast(fr * channels);
    }
    if (list.items.len == 0) return error.EmptyResult;
    // A failed toOwnedSlice leaves the list intact and the catch returns an
    // error, so the errdefer above frees it; a deinit here double-frees.
    const samples = list.toOwnedSlice(allocator) catch return error.OutOfMemory;
    return .{ .samples = samples, .channels = channels, .rate = rate };
}

/// Decode a WAV-wrapped IMA-ADPCM image to owned interleaved 16-bit PCM.
/// Shared by the mixer source path and AIL_decompress_ADPCM, which wrap the
/// raw blocks and drive the same miniaudio decode. The channel count is
/// clamped to at least 1 so the frames-per-chunk division cannot divide by 0.
pub fn decodeWavToPcm(allocator: std.mem.Allocator, wav: []const u8) !DecodedPcm {
    return decodeWavToPcmFrameLimit(allocator, wav, null);
}

test "build helpers refuse inputs past the load ceiling before allocating" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const big = try alloc.alloc(u8, @as(usize, @intCast(limits.max_file_load_bytes)) + 1);
    defer alloc.free(big);
    @memset(big, 0);
    try testing.expectError(error.InvalidParam, wrapAdpcmInWav(alloc, big, 512, 1, 22050, 1));
    try testing.expectError(error.InvalidParam, buildWavFromPcm(alloc, big, 1, 22050, 16));
}

test "copyLePcm16Owned reads little-endian bytes and refuses past the ceiling" {
    const testing = std.testing;
    const alloc = testing.allocator;
    // Unaligned source: byte 1 of an owned buffer, as a caller buffer may be.
    const raw = try alloc.alloc(u8, 9);
    defer alloc.free(raw);
    const bytes = [_]u8{ 0xff, 0x01, 0x00, 0xff, 0x7f, 0x00, 0x80, 0x34, 0x12 };
    @memcpy(raw, &bytes);
    const pcm = copyLePcm16Owned(alloc, @ptrCast(raw.ptr + 1), 4, limits.max_file_load_bytes).?;
    defer alloc.free(pcm);
    try testing.expectEqual(@as(i16, 0x1234), pcm[3]);
    try testing.expectEqualSlices(i16, &.{ 1, 32767, -32768 }, pcm[0..3]);
    // Past the ceiling: refused before allocating.
    try testing.expect(copyLePcm16Owned(alloc, @ptrCast(raw.ptr), 4, 6) == null);
}
