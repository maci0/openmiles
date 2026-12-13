//! ASI plugin stream decoder: decoded plugin output presented as a miniaudio source.

const std = @import("std");
// Leaf imports, not the root hub: readWholeFile from its utils/file_io.zig
// owner (and log, fs, ceiling, result text, handle registry, allocator
// from their utils owners), and RIB_INTERFACE_ENTRY from its rib/ owner
// (filter.zig pattern). io is the single-threaded global, as in input.zig.
const file_io = @import("../utils/file_io.zig");
const rib_provider = @import("../rib/provider.zig");
const handle_registry = @import("../utils/handle_registry.zig");
const io: std.Io = std.Io.Threaded.global_single_threaded.io();
const ma = @import("ma_c");
const log = @import("../utils/logger.zig").log;
const fs_compat = @import("../utils/fs_compat.zig");
const limits = @import("../utils/limits.zig");
const ceilings = @import("../utils/ceilings.zig");
const maResultDescription = @import("../utils/ma_result.zig").maResultDescription;
const audio_encoding = @import("audio_encoding.zig");
const alloc_mod = @import("../utils/allocator.zig");
const textkey = @import("../utils/textkey.zig");

// Match Miles' MP3 decoder: 16-bit PCM at the source's channels and rate
// (OUTPUT CHANNELS and OUTPUT RATE attributes). ASI process and seek use raw
// bytes and scale by bytesPerFrame.
const output_bits: u16 = 16;

/// Most live ASI streams. Each holds an open decoder (a file handle and its
/// decode buffers), freed only by its close, so an open-without-close loop
/// must stop here; a real game streams a handful at once.
const max_open_asi_streams: usize = 256;
var live_asi_streams: std.atomic.Value(usize) = .init(0);

/// Built-in ASI (Audio Stream Interface) codec implementation backed by miniaudio.
/// Decodes MP3, WAV, and FLAC to 16-bit PCM at the source's channels and rate.
/// Ogg Vorbis has no decoder compiled in (miniaudio's stb_vorbis backend needs
/// an stb_vorbis.h this tree does not vendor), so `.ogg` streams stay with an
/// external `Mssogg.asi`/`Ogg.asi` plugin when a game ships one.
const ASI_Stream_Impl = struct {
    decoder: ma.ma_decoder,
    /// Whole-file image the decoder reads from memory. Kept for the
    /// decoder's life: decoding from the file (`ma_decoder_init_file`)
    /// re-read the disk on every process/seek call, which a game thread
    /// driving stream fill waits on per chunk, and sized its internal
    /// allocation from whatever the header claimed with no cap. Loading
    /// through the same bounded whole-file read as every other loader
    /// caps both the allocation and every later read at the stat size;
    /// a file grown after the stat is refused there, not decoded
    /// truncated. Freed in close, after the decoder uninitialises.
    image: []u8 = &.{},
    /// Bytes in one decoded frame, from the decoder's channel count.
    fn bytesPerFrame(self: *const ASI_Stream_Impl) usize {
        return (output_bits / 8) * @as(usize, @max(self.decoder.outputChannels, 1));
    }
    pub fn open(filename: []const u8) !*ASI_Stream_Impl {
        if (!ceilings.claimSlot(&live_asi_streams, max_open_asi_streams)) {
            log("ASI_Stream_Impl.open: refusing '{s}': {d} streams are already open (the ceiling); close one before opening another\n", .{ filename, max_open_asi_streams });
            return error.TooManyStreams;
        }
        errdefer ceilings.releaseSlot(&live_asi_streams);
        const self = try alloc_mod.global_allocator.create(ASI_Stream_Impl);
        errdefer alloc_mod.global_allocator.destroy(self);
        self.* = .{ .decoder = undefined };
        // One bounded whole-file read, the same cap every loader uses.
        // readWholeFile refuses an empty or past-cap stat, a short read,
        // and a file that grew after its stat, so the decoder's extent is
        // the allocation, never the header's claim.
        self.image = file_io.readWholeFile(filename) catch |err| {
            log("ASI_Stream_Impl.open: cannot read '{s}' ({any})\n", .{ filename, err });
            return error.DecoderInitFailed;
        };
        errdefer alloc_mod.global_allocator.free(self.image);
        // Channels and rate 0: the decoder's own, so callers sizing buffers
        // from the source format get the source's frames (not 44100 Hz stereo).
        var config = ma.ma_decoder_config_init(ma.ma_format_s16, 0, 0);
        const result = ma.ma_decoder_init_memory(self.image.ptr, self.image.len, &config, &self.decoder);
        if (result != ma.MA_SUCCESS) {
            // Log the file and status: error.DecoderInitFailed does not tell a
            // missing file from a corrupt one or a device/format rejection.
            log("ASI_Stream_Impl.open: ma_decoder_init_memory('{s}') failed with {d} ({s})\n", .{ filename, result, maResultDescription(result) });
            return error.DecoderInitFailed;
        }
        handle_registry.trackLiveHandle(.asi_stream, @intFromPtr(self));
        return self;
    }
    pub fn close(self: *ASI_Stream_Impl) void {
        // Claim by address first, touching no field, as Sample.deinit
        // does: a repeat release names freed memory.
        if (!handle_registry.claimHandleRelease(.asi_stream, @intFromPtr(self))) {
            log("ASI_Stream_Impl.close: this handle has already been released; the close is ignored\n", .{});
            return;
        }
        ceilings.releaseSlot(&live_asi_streams);
        _ = ma.ma_decoder_uninit(&self.decoder);
        alloc_mod.global_allocator.free(self.image);
        alloc_mod.global_allocator.destroy(self);
    }
};

const ASI_stream = anyopaque;

fn openmiles_ASI_stream_open(file_tag: u32, filename: [*:0]const u8, open_flags: u32) callconv(.c) ?*ASI_stream {
    const bounded_name = limits.boundedCString(filename, std.fs.max_path_bytes) orelse {
        log("openmiles.ASI_stream_open: file name has no terminator within the path limit (tag={d}, flags={d})\n", .{ file_tag, open_flags });
        return null;
    };
    log("openmiles.ASI_stream_open: {s} (tag={d}, flags={d})\n", .{ bounded_name, file_tag, open_flags });
    const stream = ASI_Stream_Impl.open(bounded_name) catch |err| {
        log("ASI_stream_open('{s}', tag={d}): failed ({any})\n", .{ bounded_name, file_tag, err });
        return null;
    };
    return @ptrCast(stream);
}

fn openmiles_ASI_stream_close(stream: *ASI_stream) callconv(.c) void {
    log("openmiles.ASI_stream_close: {*}\n", .{stream});
    const s: *ASI_Stream_Impl = @ptrCast(@alignCast(stream));
    s.close();
}

fn openmiles_ASI_stream_process(stream: *ASI_stream, buffer: *anyopaque, len: i32) callconv(.c) i32 {
    if (len <= 0) return 0;
    const s: *ASI_Stream_Impl = @ptrCast(@alignCast(stream));
    var frames_read: u64 = 0;
    const bytes_per_frame = s.bytesPerFrame();
    if (bytes_per_frame == 0) return 0;
    const frames_to_read = @as(u64, @intCast(len)) / bytes_per_frame;
    const result = ma.ma_decoder_read_pcm_frames(&s.decoder, buffer, frames_to_read, &frames_read);
    // A read error leaves frames_read at 0, which reads as end of stream; log
    // the status so a corrupt file is not taken for one that ended.
    if (result != ma.MA_SUCCESS and result != ma.MA_AT_END) {
        log("openmiles.ASI_stream_process: ma_decoder_read_pcm_frames failed with {d} ({s})\n", .{ result, maResultDescription(result) });
        return 0;
    }
    return @intCast(@min(frames_read *| @as(u64, @intCast(bytes_per_frame)), std.math.maxInt(i32)));
}

fn openmiles_ASI_stream_seek(stream: *ASI_stream, pos: i32) callconv(.c) i32 {
    if (pos < 0) return 0;
    const s: *ASI_Stream_Impl = @ptrCast(@alignCast(stream));
    const bytes_per_frame = s.bytesPerFrame();
    if (bytes_per_frame == 0) return 0;
    const frame = @as(u64, @intCast(pos)) / bytes_per_frame;
    // A failed seek reports 0 (the SDK's failure return), not the requested
    // offset: the stream did not move.
    const result = ma.ma_decoder_seek_to_pcm_frame(&s.decoder, frame);
    if (result != ma.MA_SUCCESS) {
        log("openmiles.ASI_stream_seek: seek to frame {d} failed with {d} ({s})\n", .{ frame, result, maResultDescription(result) });
        return 0;
    }
    return @intCast(@min(frame *| @as(u64, @intCast(bytes_per_frame)), std.math.maxInt(i32)));
}

fn openmiles_ASI_stream_attribute(stream: *ASI_stream, name: [*:0]const u8) callconv(.c) i32 {
    const s: *ASI_Stream_Impl = @ptrCast(@alignCast(stream));
    const attr = limits.boundedCString(name, limits.max_caller_string_bytes) orelse return 0;
    // Attribute names are identity keys like every other name registry
    // (textkey: full case folding plus NFC), so a game asking "output bits"
    // gets the same answer as "OUTPUT BITS" instead of a silent 0.
    // Saturate: u32 decoder values may not fit the i32 attribute return.
    if (textkey.eqlFolded(attr, "OUTPUT RATE")) return std.math.cast(i32, s.decoder.outputSampleRate) orelse std.math.maxInt(i32);
    if (textkey.eqlFolded(attr, "OUTPUT CHANNELS")) return std.math.cast(i32, s.decoder.outputChannels) orelse std.math.maxInt(i32);
    if (textkey.eqlFolded(attr, "OUTPUT BITS")) return output_bits;
    return 0;
}

pub fn get_ASI_INTERFACE() [7]rib_provider.RIB_INTERFACE_ENTRY {
    return [_]rib_provider.RIB_INTERFACE_ENTRY{
        .{ .entry_type = .RIB_FUNCTION, .name = "ASI stream open", .token = @intFromPtr(&openmiles_ASI_stream_open), .subtype = 0 },
        .{ .entry_type = .RIB_FUNCTION, .name = "ASI stream close", .token = @intFromPtr(&openmiles_ASI_stream_close), .subtype = 0 },
        .{ .entry_type = .RIB_FUNCTION, .name = "ASI stream process", .token = @intFromPtr(&openmiles_ASI_stream_process), .subtype = 0 },
        .{ .entry_type = .RIB_FUNCTION, .name = "ASI stream seek", .token = @intFromPtr(&openmiles_ASI_stream_seek), .subtype = 0 },
        .{ .entry_type = .RIB_FUNCTION, .name = "ASI stream attribute", .token = @intFromPtr(&openmiles_ASI_stream_attribute), .subtype = 0 },
        .{ .entry_type = .RIB_ATTRIBUTE, .name = "Input file types", .token = @intFromPtr(".mp3\x00.wav\x00.flac\x00"), .subtype = 0 },
        .{ .entry_type = .RIB_ATTRIBUTE, .name = "Output file types", .token = @intFromPtr(".raw\x00.pcm\x00"), .subtype = 0 },
    };
}

test "ASI stream read and seek move the decode position" {
    const testing = std.testing;
    const pcm_frames: usize = 4410;
    const pcm = try testing.allocator.alloc(u8, pcm_frames * 2);
    defer testing.allocator.free(pcm);
    for (0..pcm_frames) |i| std.mem.writeInt(i16, pcm[i * 2 ..][0..2], @intCast(i), .little);
    const wav = try audio_encoding.buildWavFromPcm(testing.allocator, pcm, 1, 22050, 16);
    defer testing.allocator.free(wav);

    // Per-test tmp dir: a fixed cwd name reused a killed run's stale ramp.wav.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "ramp.wav", .data = wav });
    var path_buf: [256]u8 = @splat(0);
    // ASI_stream_open spans a sentinel-terminated name, so the buffer must be
    // zero-filled; a bufPrint slice leaves stack garbage past its end.
    const path = try std.fmt.bufPrint(&path_buf, ".zig-cache{c}tmp{c}{s}{c}ramp.wav", .{ std.fs.path.sep, std.fs.path.sep, &tmp.sub_path, std.fs.path.sep });

    const stream = openmiles_ASI_stream_open(0, @ptrCast(path), 0) orelse return error.StreamOpenFailed;
    defer openmiles_ASI_stream_close(stream);

    // The attributes report the source format (mono, 22050 Hz here), the
    // frame size process and seek scale by.
    try testing.expectEqual(@as(i32, output_bits), openmiles_ASI_stream_attribute(stream, "OUTPUT BITS"));
    try testing.expectEqual(@as(i32, 1), openmiles_ASI_stream_attribute(stream, "OUTPUT CHANNELS"));
    try testing.expectEqual(@as(i32, 22050), openmiles_ASI_stream_attribute(stream, "OUTPUT RATE"));
    // Attribute names fold like every other identity key: a lower-case
    // spelling of the same name gets the same answer, not a silent 0.
    try testing.expectEqual(@as(i32, output_bits), openmiles_ASI_stream_attribute(stream, "output bits"));
    try testing.expectEqual(@as(i32, 22050), openmiles_ASI_stream_attribute(stream, "Output Rate"));
    const bytes_per_frame: usize = 2;

    // The mono ramp comes back as it went in, one 16-bit sample a frame.
    var buf: [4096]u8 align(4) = undefined;
    try testing.expectEqual(@as(i32, 400), openmiles_ASI_stream_process(stream, &buf, 400));
    try testing.expectEqual(@as(i16, 0), std.mem.readInt(i16, buf[0..2], .little));
    try testing.expectEqual(@as(i16, 1), std.mem.readInt(i16, buf[2..4], .little));

    // A seek inside the file reports the offset reached, and the next read
    // decodes from there.
    const seek_bytes: i32 = 4000;
    try testing.expectEqual(seek_bytes, openmiles_ASI_stream_seek(stream, seek_bytes));
    try testing.expect(openmiles_ASI_stream_process(stream, &buf, 400) > 0);
    try testing.expectEqual(@as(i16, @intCast(seek_bytes / @as(i32, @intCast(bytes_per_frame)))), std.mem.readInt(i16, buf[0..2], .little));
}

test "ASI stream open refuses a file past the image cap" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const wav = try audio_encoding.buildWavFromPcm(testing.allocator, "abcd", 1, 22050, 16);
    defer testing.allocator.free(wav);
    try tmp.dir.writeFile(io, .{ .sub_path = "cap.wav", .data = wav });
    var path_buf: [256]u8 = @splat(0);
    const path = try std.fmt.bufPrint(&path_buf, ".zig-cache{c}tmp{c}{s}{c}cap.wav", .{ std.fs.path.sep, std.fs.path.sep, &tmp.sub_path, std.fs.path.sep });
    const ok = ASI_Stream_Impl.open(path) catch return error.StreamOpenFailed;
    ok.close();
    const f = try fs_compat.openFile(io, path, .{ .mode = .read_write });
    defer f.close(io);
    var zeros: [4096]u8 = @splat(0);
    var written: u64 = 0;
    const target = limits.max_file_load_bytes + 1;
    while (written < target) {
        const want: usize = @intCast(@min(target - written, @as(u64, zeros.len)));
        try f.writePositionalAll(io, zeros[0..want], written);
        written += want;
    }
    const refused = ASI_Stream_Impl.open(path);
    try testing.expectError(error.DecoderInitFailed, refused);
}

test "ASI stream registry refuses streams past its ceiling" {
    const testing = std.testing;
    const wav = try audio_encoding.buildWavFromPcm(testing.allocator, "abcd", 1, 22050, 16);
    defer testing.allocator.free(wav);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "cap2.wav", .data = wav });
    var path_buf: [256]u8 = @splat(0);
    const path = try std.fmt.bufPrint(&path_buf, ".zig-cache{c}tmp{c}{s}{c}cap2.wav", .{ std.fs.path.sep, std.fs.path.sep, &tmp.sub_path, std.fs.path.sep });
    var streams: std.ArrayListUnmanaged(*ASI_Stream_Impl) = .empty;
    defer {
        for (streams.items) |s| s.close();
        streams.deinit(testing.allocator);
    }
    while (streams.items.len < max_open_asi_streams) {
        try streams.append(testing.allocator, try ASI_Stream_Impl.open(path));
    }
    const refused = ASI_Stream_Impl.open(path);
    try testing.expectError(error.TooManyStreams, refused);
}
