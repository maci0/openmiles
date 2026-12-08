//! WAV/IMA-ADPCM encoding helpers shared by the digital engine and audio detection.

const std = @import("std");
const root = @import("../root.zig");
const log = root.log;

/// Bytes an IMA ADPCM WAV header occupies before its payload.
pub const adpcm_header_size: usize = 8 + 4 + 8 + 20 + 8 + 4 + 8;

/// Samples one IMA ADPCM block holds per channel: the 4-byte-per-channel block
/// header contributes one sample per channel, and each remaining nibble one
/// more. `block_size` must exceed the header (`4 * channels`), or the
/// subtraction underflows; both callers check that first. One formula for the
/// writers here and the reader in audio_detect.zig, so the block walk and the
/// sample count cannot drift apart.
pub fn imaSamplesPerBlock(block_size: u32, channels: u32) u32 {
    return (block_size - 4 * channels) * 8 / (4 * channels) + 1;
}

/// Write the RIFF/WAVE + fmt (IMA ADPCM) + fact + data header for a `data_size`
/// byte payload into the front of `buf`, which must be at least
/// `adpcm_header_size` long. Returns the offset the payload starts at.
/// `block_size` must be a valid u16 block alignment (both callers check),
/// `samples_per_block` is samples per block and `total_per_ch` the fact-chunk
/// sample count.
fn writeAdpcmWavHeader(
    buf: []u8,
    channels: u16,
    rate: u32,
    block_size: u32,
    samples_per_block: u32,
    total_per_ch: u32,
    data_size: u32,
) usize {
    const avg_bps: u32 = @intCast(@min(@as(u64, rate) * block_size / samples_per_block, std.math.maxInt(u32)));
    var o: usize = 0;
    const wr16 = struct {
        fn f(b: []u8, p: *usize, v: u16) void {
            std.mem.writeInt(u16, b[p.*..][0..2], v, .little);
            p.* += 2;
        }
    }.f;
    const wr32 = struct {
        fn f(b: []u8, p: *usize, v: u32) void {
            std.mem.writeInt(u32, b[p.*..][0..4], v, .little);
            p.* += 4;
        }
    }.f;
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

/// Wrap already-encoded IMA ADPCM block data in a WAV container so a standard
/// WAV decoder (miniaudio) can decode it. Mirrors buildAdpcmWav's header layout
/// but copies the supplied ADPCM bytes verbatim instead of encoding. `block_size`
/// is the ADPCM block alignment; `total_per_ch` is the decoded sample count per
/// channel (the fact-chunk value).
pub fn wrapAdpcmInWav(alloc: std.mem.Allocator, adpcm: []const u8, block_size: u32, channels: u16, rate: u32, total_per_ch: u32) ![]u8 {
    if (channels == 0 or channels > 2) return error.InvalidParam;
    const ch: u32 = channels;
    // block_size is a u16 WAV field; reject out-of-range values so neither the
    // u16 store nor the (block_size-4*ch)*8 math can overflow/panic.
    if (block_size <= 4 * ch or block_size > 0xFFFF) return error.InvalidParam;
    const samples_per_block: u32 = imaSamplesPerBlock(block_size, ch);
    // wSamplesPerBlock is a u16 field; a block alignment inside the u16 range
    // can still imply more samples than that (mono block_size 65535 -> 131063),
    // which the header store below would truncate.
    if (samples_per_block > 0xFFFF) return error.InvalidParam;
    if (adpcm.len > std.math.maxInt(u32)) return error.InvalidParam;
    const data_size: u32 = @intCast(adpcm.len);
    var buf = try alloc.alloc(u8, adpcm_header_size + adpcm.len);
    errdefer alloc.free(buf);
    const o = writeAdpcmWavHeader(buf, channels, rate, block_size, samples_per_block, total_per_ch, data_size);
    @memcpy(buf[o..], adpcm);
    return buf;
}

pub fn buildWavFromPcm(allocator: std.mem.Allocator, pcm_data: []const u8, channels: u16, sample_rate: u32, bits: u16) ![]u8 {
    if (pcm_data.len > std.math.maxInt(u32) - 44) return error.InvalidParam;
    // Reject parameters no whole-byte PCM header can represent exactly:
    // zero channels or a sub-byte non-multiple-of-8 bit depth would write a
    // block_align/byte_rate that understates the frame size (bits/8 floors),
    // and a channel count whose frame size overflows the u16 block_align
    // field would saturate there while byte_rate saturates at u32, so the
    // two header fields would disagree. Callers that clamped first keep
    // working; fuzz inputs that overflow now error instead of emitting an
    // internally inconsistent WAV.
    if (channels == 0 or bits == 0 or bits % 8 != 0) return error.InvalidParam;
    const bytes_per_sample: u32 = @as(u32, bits) / 8;
    if (@as(u32, channels) *| bytes_per_sample > std.math.maxInt(u16)) return error.InvalidParam;
    const byte_rate: u32 = sample_rate *| @as(u32, channels) *| bytes_per_sample;
    const block_align: u16 = @intCast(@as(u32, channels) * bytes_per_sample);
    const data_len: u32 = @intCast(pcm_data.len);
    const riff_size: u32 = 36 + data_len;
    const total_size = 8 + riff_size;
    const buf = try allocator.alloc(u8, total_size);
    @memcpy(buf[0..4], "RIFF");
    std.mem.writeInt(u32, buf[4..8], riff_size, .little);
    @memcpy(buf[8..12], "WAVE");
    @memcpy(buf[12..16], "fmt ");
    std.mem.writeInt(u32, buf[16..20], 16, .little); // fmt chunk size
    std.mem.writeInt(u16, buf[20..22], 1, .little); // PCM
    std.mem.writeInt(u16, buf[22..24], channels, .little);
    std.mem.writeInt(u32, buf[24..28], sample_rate, .little);
    std.mem.writeInt(u32, buf[28..32], byte_rate, .little);
    std.mem.writeInt(u16, buf[32..34], block_align, .little);
    std.mem.writeInt(u16, buf[34..36], bits, .little);
    @memcpy(buf[36..40], "data");
    std.mem.writeInt(u32, buf[40..44], data_len, .little);
    @memcpy(buf[44..], pcm_data);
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
    // step_idx is 0..88 on entry by invariant: every caller seeds 0 and the
    // update at the foot of this fn clamps it back to 0..88, so the table
    // read needs no per-sample clamp. The foot clamp is what keeps it.
    const step = ima_step_table[@intCast(step_idx.*)];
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
    if (diff >= step >> 1) {
        nibble |= 2;
        diff -= step >> 1;
    }
    if (diff >= step >> 2) {
        nibble |= 1;
    }
    var delta: i32 = step >> 3;
    if (nibble & 4 != 0) delta += step;
    if (nibble & 2 != 0) delta += step >> 1;
    if (nibble & 1 != 0) delta += step >> 2;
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
    // MSS block alignment (mssadpcm.cpp): 256<<(channels/2) — 256 mono, 512
    // stereo — scaled up with the sample rate above 11025 Hz. Computed in u64 so
    // an adversarial rate can't overflow; clamped to the u16 blockalign field.
    var bs: u64 = @as(u64, 256) << @intCast(ch / 2);
    if (rate > 11025) bs *= (@as(u64, rate) + 5000) / 11025;
    if (bs <= 4 * ch or bs > 0xFFFF) return error.InvalidParam;
    const block_size: u32 = @intCast(bs);
    const samples_per_block: u32 = imaSamplesPerBlock(block_size, ch);
    // wSamplesPerBlock is a u16 field: a block alignment inside the u16 range
    // can still imply more samples per block than that stores.
    if (samples_per_block > 0xFFFF) return error.InvalidParam;
    // Bound the sample count before the round-up and the product below: on the
    // 32-bit target `total_per_ch + samples_per_block - 1` and
    // `num_blocks * block_size` both wrap before any of these checks could see
    // it.
    if (total_per_ch > std.math.maxInt(u32)) return error.InvalidParam;
    const num_blocks: usize = total_per_ch / samples_per_block + @intFromBool(total_per_ch % samples_per_block != 0);
    // Reject inputs whose encoded size would not fit the 32-bit WAV size fields.
    const data_bytes: usize = num_blocks *| block_size;
    if (data_bytes > std.math.maxInt(u32)) return error.InvalidParam;
    const data_size: u32 = @intCast(data_bytes);
    var buf = try alloc.alloc(u8, adpcm_header_size + data_size);
    errdefer alloc.free(buf);
    var o = writeAdpcmWavHeader(buf, channels, rate, block_size, samples_per_block, @intCast(total_per_ch), data_size);
    // MSS (mssadpcm.cpp) initializes the IMA step index to 0 once and CARRIES it
    // across every block (convert_to_adpcm reads/writes *plstepi/*prstepi), while
    // the predictor is reset to each block's first sample. Each block header thus
    // stores the step index carried in from the previous block, not a fresh 0.
    // Carrying it here makes our encoded image byte-identical to MSS for multi-
    // block audio (the per-block reset would diverge from block 2 on).
    var sidx: i32 = 0;
    var sl: i32 = 0;
    var sr: i32 = 0;
    for (0..num_blocks) |blk| {
        const blk_start = blk * samples_per_block;
        const blk_out = buf[o .. o + block_size];
        o += block_size;
        if (channels == 1) {
            const init_s: i16 = if (blk_start < total_per_ch) pcm[blk_start] else 0;
            var pred: i32 = init_s;
            std.mem.writeInt(i16, blk_out[0..2][0..2], init_s, .little);
            blk_out[2] = @intCast(sidx);
            blk_out[3] = 0;
            var si: usize = 1;
            var ob: usize = 4;
            while (ob < block_size) : (ob += 1) {
                const s0: i16 = if (blk_start + si < total_per_ch) pcm[blk_start + si] else 0;
                si += 1;
                const s1: i16 = if (blk_start + si < total_per_ch) pcm[blk_start + si] else 0;
                si += 1;
                blk_out[ob] = imaEncode(s0, &pred, &sidx) | (imaEncode(s1, &pred, &sidx) << 4);
            }
        } else {
            const il: i16 = if (blk_start < total_per_ch) pcm[blk_start * 2] else 0;
            const ir: i16 = if (blk_start < total_per_ch) pcm[blk_start * 2 + 1] else 0;
            var pl: i32 = il;
            var pr: i32 = ir;
            std.mem.writeInt(i16, blk_out[0..2][0..2], il, .little);
            blk_out[2] = @intCast(sl);
            blk_out[3] = 0;
            std.mem.writeInt(i16, blk_out[4..6][0..2], ir, .little);
            blk_out[6] = @intCast(sr);
            blk_out[7] = 0;
            var grp: usize = 0;
            var ob: usize = 8;
            while (ob + 8 <= block_size) : ({
                grp += 1;
                ob += 8;
            }) {
                const base = blk_start + 1 + grp * 8;
                for (0..4) |b| {
                    const si0 = base + b * 2;
                    const si1 = base + b * 2 + 1;
                    const l0: i16 = if (si0 < total_per_ch) pcm[si0 * 2] else 0;
                    const l1: i16 = if (si1 < total_per_ch) pcm[si1 * 2] else 0;
                    blk_out[ob + b] = imaEncode(l0, &pl, &sl) | (imaEncode(l1, &pl, &sl) << 4);
                }
                for (0..4) |b| {
                    const si0 = base + b * 2;
                    const si1 = base + b * 2 + 1;
                    const r0: i16 = if (si0 < total_per_ch) pcm[si0 * 2 + 1] else 0;
                    const r1: i16 = if (si1 < total_per_ch) pcm[si1 * 2 + 1] else 0;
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

/// Decode a WAV-wrapped IMA-ADPCM image to owned interleaved 16-bit PCM.
/// Shared by the mixer source path and AIL_decompress_ADPCM, which both wrap
/// the raw blocks and drive the same miniaudio decode; the two copies had
/// drifted (differing scratch sizes, and a zero-channel divide guard that only
/// one of them carried). The channel count is clamped to at least 1 so the
/// frames-per-chunk division below cannot divide by zero.
pub fn decodeWavToPcm(allocator: std.mem.Allocator, wav: []const u8) !DecodedPcm {
    var decoder: root.ma.ma_decoder = undefined;
    var cfg = root.ma.ma_decoder_config_init(root.ma.ma_format_s16, 0, 0);
    if (root.ma.ma_decoder_init_memory(wav.ptr, wav.len, &cfg, &decoder) != root.ma.MA_SUCCESS) {
        return error.DecoderInitFailed;
    }
    defer _ = root.ma.ma_decoder_uninit(&decoder);

    const channels = @max(@as(u32, decoder.outputChannels), 1);
    const rate = @as(u32, decoder.outputSampleRate);

    var list: std.ArrayListUnmanaged(i16) = .empty;
    errdefer list.deinit(allocator);
    // Reserve the decoder-reported PCM size up front so appendSlice never
    // realloc-copies the whole buffer mid-decode. The frame count is
    // header-derived (a header can claim hours of audio in a kilobyte
    // image), so the hint is capped at the decoded bound below: uncapped,
    // ensureTotalCapacity commits the claimed extent up front (bomb);
    // the loop's cap bounds only appends, never the reservation.
    var length_frames: u64 = 0;
    const length_result = root.ma.ma_decoder_get_length_in_pcm_frames(&decoder, &length_frames);
    if (length_result != root.ma.MA_SUCCESS) {
        log("decodeWavToPcm: measuring the decoded length failed ({d}: {s}); the decode grows on demand\n", .{ length_result, root.maResultDescription(length_result) });
    }
    if (length_frames > 0) {
        const hint: u64 = @min(@min(length_frames *| @as(u64, channels), std.math.maxInt(usize)), root.max_file_load_bytes / 2);
        list.ensureTotalCapacity(allocator, @intCast(hint)) catch |err| {
            log("decodeWavToPcm: reserving {d} samples failed ({any}); the decode grows on demand\n", .{ hint, err });
        };
    }

    // Heap scratch (16-byte aligned) — avoids the stack-layout-dependent
    // misaligned ma_int16 write inside miniaudio's IMA decoder that a stack
    // array did not reliably prevent.
    const chunk = try allocator.alignedAlloc(i16, .@"16", 4096 * 4);
    defer allocator.free(chunk);
    const chunk_frames: u64 = chunk.len / channels;
    while (true) {
        var fr: u64 = 0;
        const read_result = root.ma.ma_decoder_read_pcm_frames(&decoder, chunk.ptr, chunk_frames, &fr);
        // A decoder error leaves fr at 0, indistinguishable from a clean end of
        // stream. Fail the decode instead of returning a silently truncated
        // image, and name the status the callers cannot see.
        if (read_result != root.ma.MA_SUCCESS and read_result != root.ma.MA_AT_END) {
            log("decodeWavToPcm: ma_decoder_read_pcm_frames failed with {d} ({s})\n", .{ read_result, root.maResultDescription(read_result) });
            return error.DecodeFailed;
        }
        if (fr == 0) break;
        // Cap the decoded PCM at the same bound every file load carries: a
        // small compressed image must not expand without limit into owned
        // memory (decompression bomb via a crafted header/length).
        if (@as(u64, @intCast(list.items.len)) + fr * channels > root.max_file_load_bytes / 2) {
            return error.DecodeFailed;
        }
        list.appendSlice(allocator, chunk[0..@intCast(fr * channels)]) catch return error.OutOfMemory;
    }
    if (list.items.len == 0) return error.EmptyResult;
    // toOwnedSlice leaves the list intact when it fails, and the catch returns
    // an error, so the errdefer above is what frees it. Calling deinit here as
    // well freed the same backing store twice.
    const samples = list.toOwnedSlice(allocator) catch return error.OutOfMemory;
    return .{ .samples = samples, .channels = channels, .rate = rate };
}
