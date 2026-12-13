//! Media container sniffing: derive byte lengths from container headers
//! (RIFF/WAV, AIFF/FORM, MIDI, …) for streaming reads, inspect WAV headers into
//! an AILSOUNDINFO, and classify buffers into AILFILETYPE_* codes. Shared by the
//! api/ modules through the openmiles facade so no api file imports another.

const std = @import("std");
// Leaf imports, not the root hub: this pure byte-sniffing module needs only
// the scan bound, the AILSOUNDINFO layout and the file-load ceiling (all utils
// leaves), not root's mutable state or root's import of this file. The api/
// modules still reach it through the openmiles facade.
const soundinfo = @import("../utils/soundinfo.zig");
const limits = @import("../utils/limits.zig");
const mp3 = @import("mp3.zig");
const audio_encoding = @import("audio_encoding.zig");

pub const streaming_sentinel_size: usize = 16 * 1024 * 1024;

/// Largest extent these pointer-based sniffers report from header-declared
/// sizes. The API carries no true buffer length, so a lying RIFF/FORM body
/// size could drive reads ~4 GiB past the caller's buffer. Taken from
/// `limits.max_file_load_bytes` so they cannot drift: no legitimate image
/// exceeds what a load path reads.
pub const max_declared_image_size: usize = @intCast(limits.max_file_load_bytes);

/// `detectImageClass` as a flat byte count (0 = unrecognized, the sentinel =
/// streaming). One sniffing walk decides both, so they cannot diverge.
pub fn detectAudioSize(raw: [*]const u8) usize {
    return switch (detectImageClass(raw) orelse return 0) {
        .sized => |n| n,
        .streaming => streaming_sentinel_size,
    };
}

/// The AILFILETYPE_* codes `detectFileType` returns (src/mss.h), named once so
/// no return site drifts by a mistyped literal: 7, 8 and 14 exist in no MSS
/// numbering, and header_test.zig checks this set against the header. WAV
/// format tags (1, 0x0011, ...) are a different space and stay raw numbers.
pub const FileType = enum(i32) {
    unknown = 0, // AILFILETYPE_UNKNOWN
    pcm_wav = 1, // AILFILETYPE_PCM_WAV
    adpcm_wav = 2, // AILFILETYPE_ADPCM_WAV
    other_wav = 3, // AILFILETYPE_OTHER_WAV
    voc = 4, // AILFILETYPE_VOC
    midi = 5, // AILFILETYPE_MIDI
    xmidi = 6, // AILFILETYPE_XMIDI
    dls = 9, // AILFILETYPE_DLS
    mls = 10, // AILFILETYPE_MLS
    mpeg_l1 = 11, // AILFILETYPE_MPEG_L1_AUDIO
    mpeg_l2 = 12, // AILFILETYPE_MPEG_L2_AUDIO
    mpeg_l3 = 13, // AILFILETYPE_MPEG_L3_AUDIO
    xbox_adpcm_wav = 15, // AILFILETYPE_XBOX_ADPCM_WAV
    ogg_vorbis = 16, // AILFILETYPE_OGG_VORBIS
    v12_voice = 17, // AILFILETYPE_V12_VOICE
    v24_voice = 18, // AILFILETYPE_V24_VOICE
    v29_voice = 19, // AILFILETYPE_V29_VOICE
    ogg_speex = 20, // AILFILETYPE_OGG_SPEEX
    s8_voice = 21, // AILFILETYPE_S8_VOICE
    s16_voice = 22, // AILFILETYPE_S16_VOICE
    s32_voice = 23, // AILFILETYPE_S32_VOICE
    binka = 24, // AILFILETYPE_BINKA
    flac = 25, // AILFILETYPE_FLAC (OpenMiles-only; MSS has no FLAC type)
    _,
};

/// Unknown-size class: `sized` = header extent, `streaming` = sentinel. Null if unrecognized.
pub const DetectedImage = union(enum) {
    sized: usize,
    streaming,
};

pub fn detectImageClass(raw: [*]const u8) ?DetectedImage {
    if (raw[0] == 'R' and raw[1] == 'I' and raw[2] == 'F' and raw[3] == 'F') {
        const body = std.mem.readInt(u32, raw[4..8], .little);
        return .{ .sized = @min(@as(usize, body) +| 8, max_declared_image_size) };
    }
    if (raw[0] == 'F' and raw[1] == 'O' and raw[2] == 'R' and raw[3] == 'M') {
        const body = std.mem.readInt(u32, raw[4..8], .big);
        return .{ .sized = @min(@as(usize, body) +| 8, max_declared_image_size) };
    }
    if (raw[0] == 'M' and raw[1] == 'T' and raw[2] == 'h' and raw[3] == 'd') {
        // An unfinished walk is streaming, never a sized extent; a walk that
        // measures exactly the sentinel is still sized (the typed result
        // keeps the two apart, where the flat usize conflated them).
        return switch (detectMidiSize(raw)) {
            .sized => |n| .{ .sized = n },
            .unmeasurable => .streaming,
        };
    }
    if (raw[0] == 'O' and raw[1] == 'g' and raw[2] == 'g' and raw[3] == 'S') return .streaming;
    if ((raw[0] == 0xFF and (raw[1] & 0xE0) == 0xE0) or
        (raw[0] == 'I' and raw[1] == 'D' and raw[2] == '3'))
    {
        return .streaming;
    }
    if (raw[0] == 'f' and raw[1] == 'L' and raw[2] == 'a' and raw[3] == 'C') return .streaming;
    return null;
}

/// Measured MIDI-image extent, or unmeasurable. A flat `usize` with the
/// streaming sentinel as the unmeasurable marker conflated the two: a walk
/// measuring exactly `streaming_sentinel_size` bytes compared equal to the
/// sentinel, so `AIL_init_sequence` refused a valid 16 MiB image and
/// `detectImageClass` reported it streaming. The typed result separates
/// "measured, this many bytes" from "no extent was measured".
pub const MidiSize = union(enum) {
    sized: usize,
    unmeasurable,
};

pub fn detectMidiSize(raw: [*]const u8) MidiSize {
    if (raw[0] == 'F' and raw[1] == 'O' and raw[2] == 'R' and raw[3] == 'M') {
        const body = std.mem.readInt(u32, raw[4..8], .big);
        return .{ .sized = @min(@as(usize, body) +| 8, max_declared_image_size) };
    }
    if (raw[0] == 'M' and raw[1] == 'T' and raw[2] == 'h' and raw[3] == 'd') {
        const hdr_size = std.mem.readInt(u32, raw[4..8], .big);
        const num_tracks = std.mem.readInt(u16, raw[10..12], .big);
        var pos: usize = @as(usize, 8) +| hdr_size;
        // An untouched header is not a measured image: with 0 tracks the
        // loop below never runs, so a huge hdr_size would otherwise return
        // pos past the sentinel and slice as a length. Bound the starting
        // cursor too, as the per-track checks do.
        if (pos > streaming_sentinel_size) return .unmeasurable;
        var tracks_found: u16 = 0;
        while (tracks_found < num_tracks) {
            if (pos +| 8 > streaming_sentinel_size) return .unmeasurable;
            // A non-MTrk chunk did not measure the image (as in
            // dls_container.smfImageSizePtr): unmeasurable, not the offset,
            // so AIL_init_sequence refuses it instead of taking a
            // header-sized prefix as the sequence.
            if (!std.mem.eql(u8, raw[pos .. pos + 4], "MTrk")) return .unmeasurable;
            const trk_raw = raw + pos + 4;
            const trk_len = std.mem.readInt(u32, trk_raw[0..4], .big);
            if (trk_len > streaming_sentinel_size - pos - 8) return .unmeasurable;
            pos = pos +| 8 +| trk_len;
            tracks_found += 1;
        }
        return .{ .sized = pos };
    }
    return .unmeasurable;
}

// Exact / case-insensitive 4..N-byte magic compares with bounds checking.
fn eq(buf: []const u8, off: usize, lit: []const u8) bool {
    return off + lit.len <= buf.len and std.mem.eql(u8, buf[off .. off + lit.len], lit);
}
fn eqi(buf: []const u8, off: usize, lit: []const u8) bool {
    return off + lit.len <= buf.len and std.ascii.eqlIgnoreCase(buf[off .. off + lit.len], lit);
}

// MPEG audio detection: ID3v2 skip then a frame-sync scan (miscutil.cpp).
fn detectMpeg(in: []const u8) ?FileType {
    var s = in;
    if (s.len >= 10 and mp3.isId3v2(s.ptr)) {
        const skip = mp3.id3v2TotalLen(s.ptr);
        if (skip > 0 and @as(usize, @intCast(skip)) < s.len) s = s[@intCast(skip)..] else return null;
    }
    const lim = @min(s.len, soundinfo.max_file_header_size); // AIL_MAX_FILE_HEADER_SIZE (4096 pre-7.0, else 8192)
    var ftype: FileType = .unknown;
    var p: usize = 0;
    while (p + 4 <= lim) {
        const w16: u16 = @as(u16, s[p]) | (@as(u16, s[p + 1]) << 8); // LE read
        if ((w16 & 0xF0FF) == 0xF0FF) { // 11-bit frame sync candidate
            const w32: u32 = @as(u32, s[p]) | (@as(u32, s[p + 1]) << 8) | (@as(u32, s[p + 2]) << 16) | (@as(u32, s[p + 3]) << 24);
            if (w32 != 0xFFFFFFFF and ((w32 >> 18) & 0x3f) != 0x3F) {
                switch ((w16 >> 9) & 3) {
                    1 => return .mpeg_l3,
                    2 => ftype = .mpeg_l2,
                    3 => ftype = .mpeg_l1,
                    else => {},
                }
            }
            p += 3;
        }
        p += 1;
    }
    return if (ftype != .unknown) ftype else null;
}

/// Bytes swept by `detectFileType`'s whole-image `MThd` scan (step 4)
/// since it was last reset: each probe charges the span its
/// `indexOfScalarPos` search crosses plus one per `eqi` fold, so
/// re-asking a case from an advanced cursor charges the tail again and
/// lands quadratic, and a fold re-read per candidate (a multi-byte
/// compare rescanned per 'M'/'m') moves the counter instead of hiding
/// inside the probe spans. Test-only work counter, the same shape
/// `enumerate_for_test_visits` guards for enumeration: it lets a test
/// fail when the scan rescans its tail per candidate. Each case's next
/// candidate is cached, so the other case's probe at the same cursor
/// crosses no byte twice once per case. Production code never reads it.
pub var detect_file_type_mthd_scan_for_test: usize = 0;

/// Classify a media buffer into an AILFILETYPE_* code (AIL_file_type core,
/// miscutil.cpp). MSS 3.x-9.x codes, NOT sequential: UNKNOWN=0, PCM_WAV=1,
/// ADPCM_WAV=2, MIDI=5, XMIDI=6, MPEG layers 11-13. Pure byte inspection; the
/// api/file.zig export is a thin ABI wrapper.
pub fn detectFileType(data: *anyopaque, len: u32) i32 {
    if (len < 8) return @backingInt(FileType.unknown); // AILFILETYPE_UNKNOWN (SDK: data==0 || size<8)
    const buf = @as([*]const u8, @ptrCast(@alignCast(data)))[0..@intCast(len)];
    const AILSOUNDINFO = soundinfo.AILSOUNDINFO;

    // 1. WAV: classify via the AIL_WAV_info parser (needs a data chunk).
    var si: AILSOUNDINFO = .{};
    var mp3_off: usize = 0;
    var mp3_len: usize = buf.len;
    if (wavInfoBounded(buf.ptr, buf.len, &si) != 0) {
        switch (si.format) {
            // WAV_info reports EXTENSIBLE PCM as 1. Only 8/16-bit PCM is
            // AILFILETYPE_PCM_WAV; other widths (24/32-bit, float-tagged-as-1)
            // are OTHER_WAV, like the ADPCM bits guards below.
            1 => return @backingInt(if (si.bits == 8 or si.bits == 16) FileType.pcm_wav else FileType.other_wav),
            0x0011 => return @backingInt(if (si.bits == 4) FileType.adpcm_wav else FileType.other_wav),
            0x0069 => return @backingInt(if (si.bits == 4) FileType.xbox_adpcm_wav else FileType.other_wav),
            0x77 => return @backingInt(FileType.v12_voice),
            0x74 => return @backingInt(FileType.v24_voice),
            0x75 => return @backingInt(FileType.v29_voice),
            85 => { // MPEG wrapped in a WAV: scan the data chunk as MP3 below
                const base = @intFromPtr(si.data_ptr) -% @intFromPtr(data);
                if (base < buf.len) {
                    mp3_off = base;
                    mp3_len = @min(@as(usize, si.data_len), buf.len - base);
                }
            },
            else => return @backingInt(FileType.other_wav), // no ASI provider registry to consult
        }
    } else {
        // 2. Non-WAV container magic (SDK uses case-insensitive compares).
        if (eq(buf, 0, "1FCB")) return @backingInt(FileType.binka); // (*(S32*)data == 'BCF1' on LE)
        if (eqi(buf, 0, "OggS")) {
            const ogg_lim = @min(buf.len, 128);
            // Only 'S'/'s' can open "Speex": find each case with
            // indexOfScalarPos (like the 'MThd' scan below) and run the
            // five-byte case fold only at a candidate.
            var i: usize = 0;
            while (i + 5 <= ogg_lim) {
                const next_up = std.mem.indexOfScalarPos(u8, buf[0..ogg_lim], i, 'S') orelse std.math.maxInt(usize);
                const next_low = std.mem.indexOfScalarPos(u8, buf[0..ogg_lim], i, 's') orelse std.math.maxInt(usize);
                const next = @min(next_up, next_low);
                if (next == std.math.maxInt(usize) or next + 5 > ogg_lim) break;
                if (eqi(buf, next, "Speex")) return @backingInt(FileType.ogg_speex);
                i = next + 1;
            }
            return @backingInt(FileType.ogg_vorbis);
        }
        if (eq(buf, 0, "fLaC")) return @backingInt(FileType.flac);
        if (eqi(buf, 0, "Creative")) return @backingInt(FileType.voc);
        if (eqi(buf, 0, "FORM") and eqi(buf, 8, "XDIR")) return @backingInt(FileType.xmidi);
        if (eq(buf, 0, "RIFF")) {
            if (eq(buf, 8, "DLS ")) return @backingInt(FileType.dls);
            if (eq(buf, 8, "MLS ")) return @backingInt(FileType.mls);
        }
    }

    // 3. MPEG audio (also reached for an MPEG-in-WAV after unwrapping).
    if (detectMpeg(buf[mp3_off .. mp3_off + mp3_len])) |t| return @backingInt(t);

    // 4. Last resort: scan the whole image for an 'MThd' header -> MIDI.
    // Unbounded by design (the caller passes the whole image), so per-offset
    // cost matters: only 'm'/'M' can open 'MThd'. Cache each case's next
    // candidate and refill only the case just consumed: re-querying the
    // absent case from each advance rescanned the tail once per candidate
    // (O(n^2) on an image dense in the other case), and re-querying both
    // from the nearer cursor still rescans the absent case's tail. With
    // the cache each byte is searched once per case. The fold runs only
    // at a candidate.
    var cand_up = std.mem.indexOfScalarPos(u8, buf, 0, 'M');
    detect_file_type_mthd_scan_for_test += (cand_up orelse buf.len) - 0;
    var cand_low = std.mem.indexOfScalarPos(u8, buf, 0, 'm');
    detect_file_type_mthd_scan_for_test += (cand_low orelse buf.len) - 0;
    while (true) {
        const next_up = cand_up orelse std.math.maxInt(usize);
        const next_low = cand_low orelse std.math.maxInt(usize);
        const next = @min(next_up, next_low);
        if (next == std.math.maxInt(usize)) break;
        // One per fold: a byte-wise compare passing a candidate whose
        // tail rescans the image bounds-pad must move the counter.
        detect_file_type_mthd_scan_for_test += 4;
        if (eqi(buf, next, "MThd")) return @backingInt(FileType.midi);
        const from = next + 1;
        if (next_up <= next_low) {
            cand_up = std.mem.indexOfScalarPos(u8, buf, from, 'M');
            detect_file_type_mthd_scan_for_test += (cand_up orelse buf.len) - from;
        } else {
            cand_low = std.mem.indexOfScalarPos(u8, buf, from, 'm');
            detect_file_type_mthd_scan_for_test += (cand_low orelse buf.len) - from;
        }
    }
    return @backingInt(FileType.unknown);
}

/// WAV header inspector bounded to `max_len` bytes of `raw`. Chunk-walk reads
/// stop at `min(declared RIFF size, max_len)`, so a lying RIFF size cannot
/// read out of bounds when the real buffer length is known.
pub fn wavInfoBounded(raw: [*]const u8, max_len: usize, info: *anyopaque) i32 {
    if (max_len < 12) return 0;
    if (raw[0] != 'R' or raw[1] != 'I' or raw[2] != 'F' or raw[3] != 'F') return 0;
    if (raw[8] != 'W' or raw[9] != 'A' or raw[10] != 'V' or raw[11] != 'E') return 0;
    const out: *soundinfo.AILSOUNDINFO = @ptrCast(@alignCast(info));
    // File end is the RIFF chunk size clamped to the buffer length, so a lying
    // RIFF size cannot read past the allocation. The add saturates: riff_body
    // is a file-controlled u32, and on the 32-bit target 0xffffffff + 8 is a
    // checked overflow that would trap the host on a 12-byte file; saturated,
    // the min clamps it to max_len.
    const riff_body = std.mem.readInt(u32, raw[4..8][0..4], .little);
    const file_end: usize = @min(@as(usize, riff_body) +| 8, max_len);
    var offset: usize = 12;
    var audio_format: u16 = 1;
    var num_channels: u16 = 1;
    var sample_rate: u32 = 44100;
    var bits_per_sample: u16 = 16;
    var block_align: u16 = 2;
    var data_ptr: ?*const anyopaque = null;
    var data_len: u32 = 0;
    var fact_samples: ?u32 = null;
    // WAVEFORMATEXTENSIBLE (0xFFFE) extension fields, captured if present.
    var ext_cbsize: u16 = 0;
    var ext_channel_mask: u32 = 0;
    var ext_subformat_pcm: bool = false;
    while (offset + 8 <= file_end) {
        const tag = raw[offset .. offset + 4];
        const chunk_size = std.mem.readInt(u32, raw[offset + 4 .. offset + 8][0..4], .little);
        offset += 8;
        if (std.mem.eql(u8, tag, "fmt ") and chunk_size >= 16 and offset + 16 <= file_end) {
            audio_format = std.mem.readInt(u16, raw[offset .. offset + 2][0..2], .little);
            num_channels = std.mem.readInt(u16, raw[offset + 2 .. offset + 4][0..2], .little);
            sample_rate = std.mem.readInt(u32, raw[offset + 4 .. offset + 8][0..4], .little);
            block_align = std.mem.readInt(u16, raw[offset + 12 .. offset + 14][0..2], .little);
            bits_per_sample = std.mem.readInt(u16, raw[offset + 14 .. offset + 16][0..2], .little);
            // WAVEFORMATEXTENSIBLE: read cbSize, dwChannelMask and the SubFormat
            // GUID to validate/convert PCMEX like the SDK.
            if (audio_format == 0xFFFE and chunk_size >= 40 and offset + 40 <= file_end) {
                ext_cbsize = std.mem.readInt(u16, raw[offset + 16 .. offset + 18][0..2], .little);
                ext_channel_mask = std.mem.readInt(u32, raw[offset + 20 .. offset + 24][0..4], .little);
                // KSDATAFORMAT_SUBTYPE_PCM = {00000001-0000-0010-8000-00aa00389b71}
                const pcm_guid = [16]u8{ 0x01, 0, 0, 0, 0, 0, 0x10, 0, 0x80, 0, 0, 0xaa, 0, 0x38, 0x9b, 0x71 };
                ext_subformat_pcm = std.mem.eql(u8, raw[offset + 24 .. offset + 40], &pcm_guid);
            }
        } else if (std.mem.eql(u8, tag, "fact") and chunk_size >= 4 and offset + 4 <= file_end) {
            fact_samples = std.mem.readInt(u32, raw[offset .. offset + 4][0..4], .little);
        } else if (std.mem.eql(u8, tag, "data")) {
            data_ptr = raw + offset;
            // file_end bounds the walk but not chunk_size: a crafted WAV can
            // declare a data chunk larger than the bytes that follow, handing
            // every info->data_len consumer (decode, copy, sample count) a
            // length past the buffer. Cap it at the bytes present.
            data_len = @min(chunk_size, @as(u32, @intCast(file_end - offset)));
            // Stop here, like the SDK's data-found exit.
            break;
        }
        const next = offset +| chunk_size +| (chunk_size & 1); // pad to even (saturating)
        // Wrap guard: `offset` here is already past the chunk header, so a
        // wrapped `next` lands below the header start (old offset - 8 =
        // current offset), not below `offset - 8`. The old bound let a
        // 32-bit wrap to a value in [header_start, offset) re-enter the
        // walk above the current chunk instead of stopping. `next ==
        // offset` is a zero-size chunk and still advances by the header.
        if (next < offset) break;
        offset = next;
    }
    if (data_ptr == null) return 0;
    // Per AIL_API_WAV_info (wavefile.cpp): info->format is the WAVE format_tag
    // (1=PCM, 0x11=IMA ADPCM, 0x02=MS ADPCM), NOT a DIG_F_ code; channel_mask is
    // ~0U; initial_ptr is always data_ptr; `samples` is the per-channel frame
    // count: (data_len*8)/(bits*channels) for PCM, block-derived for IMA ADPCM.
    // The SDK sizes decoded output as samples*channels*16/8 and stores the IMA
    // fact value in that slot, so stereo must not report double.
    out.format = audio_format;
    out.data_ptr = data_ptr;
    out.data_len = data_len;
    out.rate = sample_rate;
    out.bits = bits_per_sample;
    out.channels = num_channels;
    out.block_size = block_align;
    out.initial_ptr = data_ptr;
    if (@hasField(soundinfo.AILSOUNDINFO, "channel_mask")) out.channel_mask = ~@as(u32, 0);
    if (audio_format == 0xFFFE) {
        // WAVEFORMATEXTENSIBLE: the SDK accepts only a 16-bit PCM subformat with
        // block alignment channels*2, reports it as WAVE_FORMAT_PCM with the
        // file's dwChannelMask, and rejects anything else (return 0).
        if (ext_cbsize < 22 or !ext_subformat_pcm or block_align != num_channels *| 2) return 0;
        out.format = 1; // WAVE_FORMAT_PCM
        if (@hasField(soundinfo.AILSOUNDINFO, "channel_mask")) out.channel_mask = ext_channel_mask;
    }
    if (audio_format == 0x0011 and bits_per_sample == 4) {
        // IMA ADPCM: use the fact chunk's sample count if present, else derive
        // from the block size (SDK formula). The fact count is file-controlled,
        // so clamp it to what the data present can decode: one partial final
        // block still needs a whole block in the file, and each block holds
        // samples_per_block frames. An unclamped lie (50M samples over a
        // 512-byte block) otherwise sizes the zero-extension allocation in
        // AIL_decompress_ADPCM and the fact value games read back.
        const derived_max: u32 = blk: {
            // The IMA ADPCM block header holds 4 bytes per channel, so the
            // divisor is 4 * channels. A shift by channels/2 matches only for
            // powers of two (3 channels: 8, not 12).
            const header_bytes: u32 = 4 * @as(u32, num_channels);
            if (block_align <= header_bytes or num_channels == 0) break :blk 0;
            const samples_per_block: u32 = audio_encoding.imaSamplesPerBlock(block_align, num_channels);
            const blocks: u64 = @divFloor(@as(u64, data_len) + block_align - 1, block_align); // ceil: a partial block counts
            const max64 = blocks * @as(u64, samples_per_block);
            break :blk @intCast(@min(max64, @as(u64, std.math.maxInt(u32))));
        };
        if (fact_samples) |fs| {
            out.samples = @min(fs, derived_max);
        } else out.samples = derived_max;
    } else if (bits_per_sample > 0 and num_channels > 0) {
        out.samples = @intCast(@min(@divFloor(@as(u64, data_len) * 8, @as(u64, bits_per_sample) * num_channels), std.math.maxInt(u32)));
    } else out.samples = 0;
    return 1;
}
