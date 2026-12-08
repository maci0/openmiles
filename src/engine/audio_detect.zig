//! Media container sniffing: derive byte lengths from container headers
//! (RIFF/WAV, AIFF/FORM, MIDI, …) for streaming reads, inspect WAV headers into
//! an AILSOUNDINFO, and classify buffers into AILFILETYPE_* codes. Shared by the
//! api/ modules through the openmiles facade so no api file imports another.

const std = @import("std");
// Leaf imports, not the root hub: this file needs only the scan bound, the
// AILSOUNDINFO layout and the file-load ceiling — all utils leaves — so it
// does not pull root's mutable shared state (or root's import of this file)
// into a pure byte-sniffing module. The api/ modules still reach it through
// the openmiles facade.
const soundinfo = @import("../utils/soundinfo.zig");
const limits = @import("../utils/limits.zig");
const mp3 = @import("mp3.zig");
const audio_encoding = @import("audio_encoding.zig");

pub const streaming_sentinel_size: usize = 16 * 1024 * 1024;

/// Largest extent these pointer-based sniffers may report from header-declared
/// sizes. The API carries no true buffer length, so a lying RIFF/FORM body size
/// would otherwise drive reads up to ~4 GiB past the caller's buffer. The same
/// bound as `limits.max_file_load_bytes`, taken from it so the two cannot drift:
/// no legitimate image can be larger than what a load path will read.
pub const max_declared_image_size: usize = @intCast(limits.max_file_load_bytes);

/// The flat size `detectImageClass` reports, for callers that only need a
/// byte count (0 = unrecognized, the sentinel = streaming). One sniffing
/// walk decides both shapes, so a format added to one cannot be missed by
/// the other.
pub fn detectAudioSize(raw: [*]const u8) usize {
    return switch (detectImageClass(raw) orelse return 0) {
        .sized => |n| n,
        .streaming => streaming_sentinel_size,
    };
}

/// The AILFILETYPE_* codes `detectFileType` returns (src/mss.h), named once
/// here so a return site cannot drift from the header by a mistyped literal:
/// 7, 8 and 14 exist in no MSS numbering, and header_test.zig holds this set
/// against the header's declares. WAV format tags (1, 0x0011, ...) are a
/// different constant space and stay raw numbers at their switch.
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
        const n = detectMidiSize(raw);
        // A walk that cannot finish reports the sentinel; that is the
        // streaming class, never a sized extent of exactly that many bytes.
        if (n == streaming_sentinel_size) return .streaming;
        return .{ .sized = n };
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

pub fn detectMidiSize(raw: [*]const u8) usize {
    if (raw[0] == 'F' and raw[1] == 'O' and raw[2] == 'R' and raw[3] == 'M') {
        const body = std.mem.readInt(u32, raw[4..8], .big);
        return @min(@as(usize, body) +| 8, max_declared_image_size);
    }
    if (raw[0] == 'M' and raw[1] == 'T' and raw[2] == 'h' and raw[3] == 'd') {
        const hdr_size = std.mem.readInt(u32, raw[4..8], .big);
        const num_tracks = std.mem.readInt(u16, raw[10..12], .big);
        var pos: usize = @as(usize, 8) +| hdr_size;
        var tracks_found: u16 = 0;
        while (tracks_found < num_tracks) {
            if (pos +| 8 > streaming_sentinel_size) return streaming_sentinel_size;
            // A chunk that is not MTrk did not measure the image (same rule
            // as dls_container.smfImageSizePtr): report the sentinel, not
            // the offset reached, so AIL_init_sequence refuses it instead
            // of slicing a header-sized prefix as the whole sequence.
            if (!std.mem.eql(u8, raw[pos .. pos + 4], "MTrk")) return streaming_sentinel_size;
            const trk_raw = raw + pos + 4;
            const trk_len = std.mem.readInt(u32, trk_raw[0..4], .big);
            if (trk_len > streaming_sentinel_size - pos - 8) return streaming_sentinel_size;
            pos = pos +| 8 +| trk_len;
            tracks_found += 1;
        }
        return pos;
    }
    return streaming_sentinel_size;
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

/// Classify a media buffer into an AILFILETYPE_* code (AIL_file_type core,
/// miscutil.cpp). The codes are the MSS 3.x-9.x numbering and are NOT
/// sequential: UNKNOWN=0, PCM_WAV=1, ADPCM_WAV=2, MIDI=5, XMIDI=6, the MPEG
/// layers 11-13. Pure byte inspection; the api/file.zig export is a thin ABI
/// wrapper over this.
pub fn detectFileType(data: *anyopaque, len: u32) i32 {
    if (len < 8) return @backingInt(FileType.unknown); // AILFILETYPE_UNKNOWN (SDK: data==0 || size<8)
    const buf = @as([*]const u8, @ptrCast(@alignCast(data)))[0..@intCast(len)];
    const AILSOUNDINFO = soundinfo.AILSOUNDINFO;

    // 1. WAV: classify via the robust AIL_WAV_info parser (needs a data chunk).
    var si: AILSOUNDINFO = .{};
    var mp3_off: usize = 0;
    var mp3_len: usize = buf.len;
    if (wavInfoBounded(buf.ptr, buf.len, &si) != 0) {
        switch (si.format) {
            // EXTENSIBLE PCM is reported as 1 by WAV_info. Only 8/16-bit PCM
            // is AILFILETYPE_PCM_WAV; other widths (24/32-bit, float-tagged-as-1)
            // are OTHER_WAV, mirroring the ADPCM bits guards below.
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
            // Only 'S'/'s' can open "Speex", so both cases are found with
            // indexOfScalarPos the way the 'MThd' scan below resumes at the
            // next candidate byte, instead of folding case at every offset.
            // The five-byte case fold runs only at a candidate.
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
    // Unbounded by design (the caller hands us the whole image), so the
    // per-offset cost is what matters: only 'm' or 'M' can open 'MThd', so the
    // search resumes at the next candidate byte in either case instead of
    // testing one offset at a time, and the four-byte case fold runs only at
    // a candidate. Two resumes, one per case: folding each byte to test one
    // case is the per-offset cost this replaces.
    var mi: usize = 0;
    while (true) {
        const next_up = std.mem.indexOfScalarPos(u8, buf, mi, 'M') orelse std.math.maxInt(usize);
        const next_low = std.mem.indexOfScalarPos(u8, buf, mi, 'm') orelse std.math.maxInt(usize);
        const next = @min(next_up, next_low);
        if (next == std.math.maxInt(usize)) break;
        if (eqi(buf, next, "MThd")) return @backingInt(FileType.midi);
        mi = next + 1;
    }
    return @backingInt(FileType.unknown);
}

/// WAV header inspector bounded to `max_len` bytes of `raw`. Chunk-walk reads
/// never run past `min(declared RIFF size, max_len)`, so a lying in-file RIFF
/// size cannot cause an out-of-bounds read when the real buffer length is known.
pub fn wavInfoBounded(raw: [*]const u8, max_len: usize, info: *anyopaque) i32 {
    if (max_len < 12) return 0;
    if (raw[0] != 'R' or raw[1] != 'I' or raw[2] != 'F' or raw[3] != 'F') return 0;
    if (raw[8] != 'W' or raw[9] != 'A' or raw[10] != 'V' or raw[11] != 'E') return 0;
    const out: *soundinfo.AILSOUNDINFO = @ptrCast(@alignCast(info));
    // Use the RIFF chunk size to determine the file end boundary, clamped to the
    // known buffer length so a lying RIFF size cannot read past the allocation.
    // The add saturates: riff_body is a file-controlled u32, and on the 32-bit
    // target (where usize is u32) a body of 0xffffffff plus 8 is a checked
    // overflow, so a 12-byte file would trap the host process instead of
    // parsing. Saturating makes it clamp to max_len, which is the same bound the
    // min already applies.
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
            // WAVEFORMATEXTENSIBLE: read cbSize, dwChannelMask, and the SubFormat
            // GUID so we can validate/convert PCMEX the way the SDK does.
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
            // The chunk walk is bounded by file_end, but chunk_size is not: a
            // crafted WAV can declare a data chunk far larger than the bytes
            // that follow. Reporting it unclamped hands every consumer of
            // info->data_len (a decode, a copy, a sample-count computation) a
            // length that runs past the caller's buffer, so cap it at the bytes
            // actually present.
            data_len = @min(chunk_size, @as(u32, @intCast(file_end - offset)));
            // Data is usually last; stopping here matches the SDK's
            // data-found exit.
            break;
        }
        const next = offset +| chunk_size +| (chunk_size & 1); // pad to even (saturating)
        if (next < offset - 8) break; // wrap only; next == offset is a zero-size chunk
        offset = next;
    }
    if (data_ptr == null) return 0;
    // Per AIL_API_WAV_info (wavefile.cpp): info->format is the WAVE format_tag
    // (1=PCM, 0x11=IMA ADPCM, 0x02=MS ADPCM), NOT a DIG_F_ code; channel_mask is
    // ~0U; initial_ptr is always data_ptr; and `samples` is the per-channel frame
    // count: (data_len*8)/(bits*channels) for PCM, block-derived for IMA ADPCM.
    // The SDK sizes decoded output as samples*channels*16/8 and stores the IMA
    // fact value in the same slot, so a stereo file must not report twice the
    // per-channel count.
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
        // WAVEFORMATEXTENSIBLE: the SDK only accepts a 16-bit PCM subformat whose
        // block alignment is channels*2, reports it as plain WAVE_FORMAT_PCM, and
        // carries the file's dwChannelMask. Anything else is rejected (return 0).
        if (ext_cbsize < 22 or !ext_subformat_pcm or block_align != num_channels *| 2) return 0;
        out.format = 1; // WAVE_FORMAT_PCM
        if (@hasField(soundinfo.AILSOUNDINFO, "channel_mask")) out.channel_mask = ext_channel_mask;
    }
    if (audio_format == 0x0011 and bits_per_sample == 4) {
        // IMA ADPCM: use the fact chunk's sample count if present, else derive
        // from the block size (SDK formula).
        if (fact_samples) |fs| {
            out.samples = fs;
        } else if (block_align > 0 and num_channels > 0) {
            // The IMA ADPCM block header holds 4 bytes per channel, so the
            // samples-per-block divisor is 4 * channels. A shift by
            // channels/2 only matches that for powers of two: 3 channels gave
            // 8 instead of 12 and over-reported the sample count by half.
            const header_bytes: u32 = 4 * @as(u32, num_channels);
            if (block_align > header_bytes) {
                const samples_per_block: u32 = audio_encoding.imaSamplesPerBlock(block_align, num_channels);
                const blocks: u32 = (data_len +| (block_align - 1)) / block_align;
                out.samples = blocks *| samples_per_block;
            } else out.samples = 0;
        } else out.samples = 0;
    } else if (bits_per_sample > 0 and num_channels > 0) {
        out.samples = @intCast(@min((@as(u64, data_len) * 8) / (@as(u64, bits_per_sample) * num_channels), std.math.maxInt(u32)));
    } else out.samples = 0;
    return 1;
}
