//! Stream C ABI: buffered streaming samples, app-fed buffers, and stream transport.

const std = @import("std");
const builtin = @import("builtin");
const openmiles = @import("openmiles");
const log = openmiles.log;
const Sample = openmiles.Sample;
const DigitalDriver = openmiles.DigitalDriver;

// Legacy 3.x AIL_open_stream_ex(dig, filename, stream_mem, flags) @16 — the
// extended form adds a flags word; we open the stream the same way and ignore
// the extra flags (they selected DirectSound buffer behavior on the old backend).
pub fn AIL_open_stream_ex(driver_opt: ?*DigitalDriver, filename_opt: ?[*:0]const u8, stream_mem: i32, flags: i32) callconv(.winapi) ?*Sample {
    _ = flags;
    return AIL_open_stream(driver_opt, filename_opt, stream_mem);
}
// `_AIL_open_stream_by_sample@16`: an undocumented internal, absent from every
// reference DLL (3.6a..9.1d) and from every SDK header, so there is no
// documented signature or behavior to reproduce. It is in `never_export` (see
// src/main.zig), which also files it under the wrong-name duplicates. The
// @16 arity is kept so internal and test callers resolve the symbol, backed by
// a stub that reports failure (null HSTREAM); the entry is never emitted as a
// PE export.
pub fn AIL_open_stream_by_sample(_: ?*anyopaque, _: ?*anyopaque, _: ?*anyopaque, _: i32) callconv(.winapi) ?*Sample {
    return null;
}
pub fn AIL_open_stream(driver_opt: ?*DigitalDriver, filename_opt: ?[*:0]const u8, stream_mem: i32) callconv(.winapi) ?*Sample {
    const driver = driver_opt orelse return null;
    const file_str = if (filename_opt) |ptr| std.mem.span(ptr) else "<null>";
    log("AIL_open_stream(driver={*}, filename='{s}', stream_mem={d})\n", .{ driver, file_str, stream_mem });
    openmiles.clearLastError();
    const s = openmiles.Sample.init(driver) catch |err| {
        log("AIL_open_stream: Failed to init Sample ({any})\n", .{err});
        openmiles.setLastError("Failed to allocate stream sample");
        return null;
    };

    if (filename_opt == null) {
        log("AIL_open_stream: Memory stream loading...\n", .{});
        // A negative stream_mem is a caller's error sentinel, not an address;
        // reading through the pointer it casts to dereferences 0xFFFFFFFF.
        if (stream_mem > 0) {
            const mem_ptr: [*]const u8 = @ptrFromInt(@as(usize, @as(u32, @bitCast(stream_mem))));
            s.loadFromUnownedMemoryUnknownSize(mem_ptr) catch |err| {
                log("AIL_open_stream: memory load failed ({any})\n", .{err});
                openmiles.setLastError("Failed to load stream from memory block");
                s.deinit();
                return null;
            };
            log("AIL_open_stream: Success via memory pointer\n", .{});
            return s;
        } else {
            log("AIL_open_stream: Null filename and null stream_mem!\n", .{});
            openmiles.setLastError("Null filename and null stream_mem");
            s.deinit();
            return null;
        }
    }
    const filename = filename_opt.?;

    if (openmiles.currentFileCallbacks() != null) {
        log("AIL_open_stream: Using custom file callbacks\n", .{});
        const buf = openmiles.fileCallbackReadAll(driver.allocator, filename) catch |err| {
            log("AIL_open_stream: fileCallbackReadAll failed ({any})\n", .{err});
            openmiles.setLastError("Failed to open stream file");
            s.deinit();
            return null;
        };
        // loadFromOwnedMemory frees `buf` on failure; success owns it.
        s.loadFromOwnedMemory(buf) catch |err| {
            log("AIL_open_stream: loadFromOwnedMemory failed ({any})\n", .{err});
            openmiles.setLastError("Failed to load stream from callback buffer");
            s.deinit();
            return null;
        };
        log("AIL_open_stream: Success via custom callbacks\n", .{});
        return s;
    }
    if (builtin.os.tag == .windows) {
        if (handleFromStreamName(file_str)) |h| {
            if (!isDiskFileHandle(h)) {
                log("AIL_open_stream: refusing handle stream: not a disk file handle\n", .{});
                openmiles.setLastError("Failed to read stream from file handle");
                s.deinit();
                return null;
            }
            log("AIL_open_stream: reading the open file handle {d}\n", .{@intFromPtr(h)});
            const buf = readRiffFromHandle(driver.allocator, h) catch |err| {
                log("AIL_open_stream: reading the file handle failed ({any})\n", .{err});
                openmiles.setLastError("Failed to read stream from file handle");
                s.deinit();
                return null;
            };
            // loadFromOwnedMemory frees `buf` on failure; success owns it.
            s.loadFromOwnedMemory(buf) catch |err| {
                log("AIL_open_stream: loadFromOwnedMemory failed ({any})\n", .{err});
                openmiles.setLastError("Failed to load stream from file handle");
                s.deinit();
                return null;
            };
            log("AIL_open_stream: Success via file handle\n", .{});
            return s;
        }
    }
    log("AIL_open_stream: loading via loadFromFile\n", .{});
    s.loadFromFile(file_str) catch |err| {
        log("AIL_open_stream: loadFromFile failed ({any})\n", .{err});
        openmiles.setLastError("Failed to open stream file");
        s.deinit();
        return null;
    };
    log("AIL_open_stream: Success via loadFromFile\n", .{});
    return s;
}
// Miles names an already-open Win32 file handle as "\\<handle in decimal>":
// the stream is read from the handle's current position, and the handle stays
// the caller's (it is neither moved back nor closed). LithTech streams a sound
// stored inside a .rez archive this way, with the handle seeked to the
// sound's offset in the archive.
const win32 = if (builtin.os.tag == .windows) struct {
    extern "kernel32" fn ReadFile(hFile: ?*anyopaque, lpBuffer: [*]u8, nNumberOfBytesToRead: u32, lpNumberOfBytesRead: *u32, lpOverlapped: ?*anyopaque) callconv(.winapi) i32;
    extern "kernel32" fn GetFileType(hFile: ?*anyopaque) callconv(.winapi) u32;
} else struct {};

/// FILE_TYPE_DISK (1) is the only handle type a handle-named stream may
/// read: the name parses to a raw handle value, and a pipe, console, or
/// device handle at that value would be consumed as RIFF bytes (a
/// blocking read on a pipe, keystrokes on a console). GetFileType returns
/// 0 on failure, which is FILE_TYPE_UNKNOWN and refused here too.
fn isDiskFileType(file_type: u32) bool {
    return file_type == 1;
}

fn isDiskFileHandle(h: ?*anyopaque) bool {
    if (builtin.os.tag != .windows) return false;
    return isDiskFileType(win32.GetFileType(h));
}

pub fn handleFromStreamName(name: []const u8) ?*anyopaque {
    // Two backslashes, or four: NOLF's LithTech engine writes "\\<n>", and
    // AvP2's and Primal Hunt's write "\\\\<n>" (their lithtech.exe's format
    // string is four backslash characters and "%d"), which Miles 6 accepts too.
    var lead: usize = 0;
    while (lead < name.len and name[lead] == '\\') lead += 1;
    if (lead != 2 and lead != 4) return null;
    if (name.len <= lead) return null;
    const n = std.fmt.parseInt(u32, name[lead..], 10) catch return null;
    if (n == 0) return null;
    return @ptrFromInt(n);
}

fn readExactFromHandle(h: ?*anyopaque, buf: []u8) !void {
    var off: usize = 0;
    while (off < buf.len) {
        const want: u32 = @intCast(@min(buf.len - off, 1 << 20));
        var got: u32 = 0;
        if (win32.ReadFile(h, buf.ptr + off, want, &got, null) == 0 or got == 0) return error.ReadFailed;
        off += got;
    }
}

// The handle is usually a whole archive, so its end is not the sound's: read
// the RIFF header and then exactly the bytes it says the file holds.
fn readRiffFromHandle(allocator: std.mem.Allocator, h: ?*anyopaque) ![]u8 {
    var hdr: [8]u8 = undefined;
    try readExactFromHandle(h, &hdr);
    if (!std.mem.eql(u8, hdr[0..4], "RIFF")) return error.NotRiff;
    const body = std.mem.readInt(u32, hdr[4..8], .little);
    if (body < 4 or body > openmiles.max_file_load_bytes) return error.BadRiffSize;
    const buf = try allocator.alloc(u8, @as(usize, body) + 8);
    errdefer allocator.free(buf);
    @memcpy(buf[0..8], &hdr);
    try readExactFromHandle(h, buf[8..]);
    return buf;
}

pub fn AIL_close_stream(s_opt: ?*Sample) callconv(.winapi) void {
    const s = s_opt orelse return;
    log("AIL_close_stream(s={*})\n", .{s});
    s.deinit();
}
pub fn AIL_start_stream(s_opt: ?*Sample) callconv(.winapi) void {
    const s = s_opt orelse return;
    log("AIL_start_stream(s={*})\n", .{s});
    s.start();
}
pub fn AIL_pause_stream(s_opt: ?*Sample, onoff: i32) callconv(.winapi) void {
    const s = s_opt orelse return;
    log("AIL_pause_stream(s={*}, onoff={d})\n", .{ s, onoff });
    if (onoff != 0) s.pause() else s.resumePlayback();
}
pub fn AIL_set_stream_volume(s_opt: ?*Sample, volume: i32) callconv(.winapi) void {
    const s = s_opt orelse return;
    log("AIL_set_stream_volume(s={*}, volume={d})\n", .{ s, volume });
    s.setVolume(volume);
}
pub fn AIL_set_stream_loop_count(s_opt: ?*Sample, count: i32) callconv(.winapi) void {
    const s = s_opt orelse return;
    log("AIL_set_stream_loop_count(s={*}, count={d})\n", .{ s, count });
    s.setLoopCount(count);
}
pub fn AIL_register_stream_callback(s_opt: ?*Sample, callback: ?*anyopaque) callconv(.winapi) ?*anyopaque {
    const s = s_opt orelse return null;
    log("AIL_register_stream_callback(s={*}, callback={*})\n", .{ s, callback });
    return @ptrFromInt(s.eos_callback.swap(if (callback) |cb| @intFromPtr(cb) else 0, .acq_rel));
}
pub fn AIL_auto_service_stream(s_opt: ?*Sample, onoff: i32) callconv(.winapi) void {
    const s = s_opt orelse return;
    log("AIL_auto_service_stream(s={*}, onoff={d})\n", .{ s, onoff });
}
pub fn AIL_set_stream_playback_rate(s_opt: ?*Sample, rate: i32) callconv(.winapi) void {
    const s = s_opt orelse return;
    log("AIL_set_stream_playback_rate(s={*}, rate={d})\n", .{ s, rate });
    s.setPlaybackRate(rate);
}
pub fn AIL_set_stream_pan(s_opt: ?*Sample, pan: i32) callconv(.winapi) void {
    const s = s_opt orelse return;
    log("AIL_set_stream_pan(s={*}, pan={d})\n", .{ s, pan });
    s.setPan(pan);
}
// Combined F32 volume/pan (0.0..1.0), the form modern v6+ titles use on streams.
pub fn AIL_set_stream_volume_pan(s_opt: ?*Sample, volume: f32, pan: f32) callconv(.winapi) void {
    const s = s_opt orelse return;
    log("AIL_set_stream_volume_pan(s={*}, volume={d}, pan={d})\n", .{ s, volume, pan });
    s.setVolumePanF(volume, pan);
}
pub fn AIL_set_stream_ms_position(s_opt: ?*Sample, ms: i32) callconv(.winapi) void {
    const s = s_opt orelse return;
    log("AIL_set_stream_ms_position(s={*}, ms={d})\n", .{ s, ms });
    s.setMsPosition(ms);
}
pub fn AIL_stream_status(s_opt: ?*Sample) callconv(.winapi) i32 {
    // SDK mssstrm.cpp returns S32 -1 for a null (or errored) stream.
    const s = s_opt orelse return -1;
    // SDK mssstrm.cpp AIL_API_stream_status maps stream states differently from a
    // plain HSAMPLE: a paused stream (playcontrol&8) OR a not-yet-started stream
    // (playcontrol==0) reports SMP_STOPPED -- whereas a paused 2D sample reports
    // SMP_PLAYING and a never-started sample reports SMP_DONE. Only a stream that
    // has actually finished reports SMP_DONE.
    const ma = openmiles.ma;
    const done: i32 = @backingInt(openmiles.SampleStatus.done);
    const stopped: i32 = @backingInt(openmiles.SampleStatus.stopped);
    if (s.is_done.load(.acquire)) return done;
    if (s.is_paused) return stopped;
    if (s.is_initialized) {
        if (ma.ma_sound_is_playing(&s.sound) != 0) return @backingInt(openmiles.SampleStatus.playing);
        if (ma.ma_sound_at_end(&s.sound) != 0) return done;
    }
    // Opened but not playing / explicitly stopped -> SMP_STOPPED.
    return stopped;
}
pub fn AIL_stream_playback_rate(s_opt: ?*Sample) callconv(.winapi) i32 {
    const s = s_opt orelse return 0;
    // A stream handle is a Sample (see the 6.5/6.6 note below), so this is
    // AIL_sample_playback_rate.
    return s.playbackRate();
}
pub fn AIL_stream_volume(s_opt: ?*Sample) callconv(.winapi) i32 {
    const s = s_opt orelse return 0;
    return s.original_volume;
}
pub fn AIL_stream_pan(s_opt: ?*Sample) callconv(.winapi) i32 {
    const s = s_opt orelse return 0;
    return s.original_pan;
}
pub fn AIL_stream_loop_count(s_opt: ?*Sample) callconv(.winapi) i32 {
    // SDK mssstrm.cpp AIL_API_stream_loop_count: returns -1 on a null stream, and
    // for a preloaded stream delegates to AIL_sample_loop_count -- which returns
    // the REMAINING loop count (S->loop_count), not the original. Our streams are
    // preloaded, so mirror AIL_sample_loop_count exactly (loops_remaining).
    const s = s_opt orelse return -1;
    return s.loops_remaining.load(.acquire);
}
pub fn AIL_stream_ms_position(s_opt: ?*Sample, total_ms: ?*i32, current_ms: ?*i32) callconv(.winapi) void {
    const s = s_opt orelse return;
    const pos = s.getMsPosition();
    if (total_ms) |t| t.* = pos.total;
    if (current_ms) |c| c.* = pos.current;
}
pub fn AIL_stream_position(s_opt: ?*Sample) callconv(.winapi) i32 {
    // SDK mssstrm.cpp AIL_API_stream_position returns S32 with -1 on a null
    // stream (for a preloaded stream the position is AIL_sample_position(samp)).
    const s = s_opt orelse return -1;
    const pos = s.getPosition();
    return if (pos > std.math.maxInt(i32)) std.math.maxInt(i32) else @intCast(pos);
}
pub fn AIL_set_stream_position(s_opt: ?*Sample, pos: u32) callconv(.winapi) void {
    const s = s_opt orelse return;
    s.setPosition(pos);
}
pub fn AIL_stream_user_data(s_opt: ?*Sample, index: i32) callconv(.winapi) u32 {
    const s = s_opt orelse return 0;
    return s.user_data[openmiles.userDataIndex(index)];
}
pub fn AIL_set_stream_user_data(s_opt: ?*Sample, index: i32, value: u32) callconv(.winapi) void {
    const s = s_opt orelse return;
    s.user_data[openmiles.userDataIndex(index)] = value;
}
// SDK: AIL_stream_reverb(HSTREAM, F32* reverb_level, F32* reverb_reflect_time,
// F32* reverb_decay_time). The engine's .room_type field holds the decay value.
pub fn AIL_stream_reverb(s_opt: ?*Sample, reverb_level: ?*f32, reverb_reflect_time: ?*f32, reverb_decay_time: ?*f32) callconv(.winapi) void {
    const s = s_opt orelse return;
    const rev = s.getReverb();
    if (reverb_level) |p| p.* = rev.level;
    if (reverb_reflect_time) |p| p.* = rev.reflect_time;
    if (reverb_decay_time) |p| p.* = rev.room_type;
}
// SDK (mss.h): AIL_set_stream_reverb(HSTREAM, F32 reverb_level,
// F32 reverb_reflect_time, F32 reverb_decay_time) -- no "room_type". Map onto the
// engine's setReverb(decay, wet level, delay).
pub fn AIL_set_stream_reverb(s_opt: ?*Sample, reverb_level: f32, reverb_reflect_time: f32, reverb_decay_time: f32) callconv(.winapi) void {
    const s = s_opt orelse return;
    s.setReverb(reverb_decay_time, reverb_level, reverb_reflect_time);
}
// Real MSS: AIL_stream_info(HSTREAM, S32 *datarate, S32 *sndtype, S32 *length,
// S32 *memory) — datarate in bytes/sec, sndtype a DIG_F format code, length in
// bytes, memory the stream's working-buffer size.
pub fn AIL_stream_info(s_opt: ?*Sample, datarate: ?*i32, sndtype: ?*i32, length: ?*i32, memory: ?*i32) callconv(.winapi) void {
    const s = s_opt orelse return;
    if (s.is_initialized and s.decoder != null) {
        const dec = s.decoder.?;
        const ch: u64 = @intCast(dec.outputChannels);
        const bps = openmiles.ma.ma_get_bytes_per_sample(dec.outputFormat);
        const bps64: u64 = if (bps > 0) bps else 2;
        const b: i32 = @intCast(bps64 * 8);
        if (datarate) |p| p.* = @intCast(@min(@as(u64, dec.outputSampleRate) * ch * bps64, std.math.maxInt(i32)));
        if (sndtype) |p| p.* = @intCast(switch (ch) {
            1 => if (b == 8) @backingInt(openmiles.DigFormat.mono_8) else @backingInt(openmiles.DigFormat.mono_16),
            else => if (b == 8) @backingInt(openmiles.DigFormat.stereo_8) else @backingInt(openmiles.DigFormat.stereo_16),
        });
        // cached_length_frames was captured once at load (finishDecoderLoad).
        // Re-querying ma_sound_get_length_in_pcm_frames here would rescan the
        // compressed stream on every poll of this API.
        const bpf: u64 = bps64 * ch;
        // Saturate the multiply: length_frames is decoder/header-derived, so the
        // product could otherwise overflow u64 before the clamp.
        if (length) |p| p.* = @intCast(@min(s.cached_length_frames *| bpf, std.math.maxInt(i32)));
        if (memory) |p| p.* = 0; // working-buffer size not separately tracked
    } else {
        // No decoder yet: report the driver's own rate/channel count, not a
        // hardcoded 44100 stereo. A driver opened at 22050 (or 8 channels)
        // described its streams as twice (or half) the data they actually
        // carried, and a caller sizing a buffer from datarate over- or
        // under-ran by that factor.
        const engine_rate = s.driver.engine_sample_rate;
        const engine_ch = s.driver.engine_channels;
        const rate: u64 = if (engine_rate > 0) engine_rate else 44100;
        const ch: u64 = if (engine_ch > 0) @intCast(engine_ch) else 2;
        if (datarate) |p| p.* = @intCast(@min(rate *| ch *| 2, std.math.maxInt(i32)));
        if (sndtype) |p| p.* = @intCast(switch (ch) {
            1 => @backingInt(openmiles.DigFormat.mono_16),
            else => @backingInt(openmiles.DigFormat.stereo_16),
        });
        if (length) |p| p.* = 0;
        if (memory) |p| p.* = 0;
    }
}
pub fn AIL_set_stream_loop_block(s_opt: ?*Sample, loop_start: i32, loop_end: i32) callconv(.winapi) void {
    const s = s_opt orelse return;
    const block = openmiles.resolveLoopBlock(s, loop_start, loop_end) orelse return;
    s.setLoopBlock(block[0], block[1]);
}
pub fn AIL_service_stream(s_opt: ?*Sample, onoff: i32) callconv(.winapi) i32 {
    _ = onoff; // `fillup`: block on pending async IO (no async IO in our model)
    // SDK mssstrm.cpp AIL_API_service_stream returns S32 -1 for a null stream or
    // one that has errored/finished (alldone), otherwise the number of bytes
    // serviced (start_IOs_if_we_can). Our streams are fully preloaded, so there
    // is never any IO to service -> 0 bytes on a live stream, -1 once finished.
    const s = s_opt orelse return -1;
    if (s.is_done.load(.acquire)) return -1;
    return 0;
}
pub fn AIL_register_EOF_callback(s_opt: ?*Sample, callback: ?*anyopaque) callconv(.winapi) ?*anyopaque {
    const s = s_opt orelse return null;
    return @ptrFromInt(s.eos_callback.swap(if (callback) |cb| @intFromPtr(cb) else 0, .acq_rel));
}
pub fn AIL_set_stream_processor(s_opt: ?*Sample, stage: i32, processor: ?*anyopaque) callconv(.winapi) ?*anyopaque {
    const s = s_opt orelse return null;
    const idx: usize = @intCast(@min(@max(stage, 0), 1));
    const prev: ?*anyopaque = @ptrFromInt(s.sample_processors[idx]);
    s.sample_processors[idx] = if (processor) |p| @intFromPtr(p) else 0;
    return prev;
}
pub fn AIL_filter_stream_attribute(s_opt: ?*Sample, name: [*:0]const u8, val: *anyopaque) callconv(.winapi) void {
    const s = s_opt orelse return;
    const out: *f32 = @ptrCast(@alignCast(val));
    out.* = if (s.attached_filter) |filter| filter.getAttribute(std.mem.span(name)) else 0.0;
}
pub fn AIL_set_filter_stream_preference(s_opt: ?*Sample, name: [*:0]const u8, val: *anyopaque) callconv(.winapi) void {
    const s = s_opt orelse return;
    if (s.attached_filter) |filter| {
        const v: *const f32 = @ptrCast(@alignCast(val));
        filter.setAttribute(std.mem.span(name), v.*);
    }
}

// --- 6.5/6.6-only stream attribute APIs --------------------------------------
// These existed only in MSS 6.5/6.6 (dropped in 7.x). A stream handle is a
// Sample, so each mirrors the corresponding AIL_*_sample_* form exactly.

// Per-channel volume levels, stored and returned verbatim, exactly as
// AIL_sample_volume_levels does for a non-streaming sample.
pub fn AIL_set_stream_volume_levels(s_opt: ?*Sample, left_level: f32, right_level: f32) callconv(.winapi) void {
    const s = s_opt orelse return;
    s.setVolumeLevels(left_level, right_level); // verbatim L/R, like the sample form
}
pub fn AIL_stream_volume_levels(s_opt: ?*Sample, left_level: ?*f32, right_level: ?*f32) callconv(.winapi) void {
    const s = s_opt orelse return;
    if (left_level) |p| p.* = s.v51_levels[0];
    if (right_level) |p| p.* = s.v51_levels[1];
}
// Combined volume/pan getter (the setter, AIL_set_stream_volume_pan, is above).
pub fn AIL_stream_volume_pan(s_opt: ?*Sample, volume: ?*f32, pan: ?*f32) callconv(.winapi) void {
    const s = s_opt orelse return;
    if (volume) |p| p.* = s.save_vol_f; // exact float (not i32-quantized)
    if (pan) |p| p.* = s.save_pan_f;
}
// Reverb dry/wet levels (stored independently). Matches AIL_sample_reverb_levels.
pub fn AIL_set_stream_reverb_levels(s_opt: ?*Sample, dry_level: f32, wet_level: f32) callconv(.winapi) void {
    const s = s_opt orelse return;
    s.setReverbLevels(dry_level, wet_level);
}
pub fn AIL_stream_reverb_levels(s_opt: ?*Sample, dry_level: ?*f32, wet_level: ?*f32) callconv(.winapi) void {
    const s = s_opt orelse return;
    if (dry_level) |p| p.* = s.reverb_dry_level;
    if (wet_level) |p| p.* = s.reverb_level;
}
// Low-pass cutoff (no-channel form, like the 6.5-7.x sample variant).
pub fn AIL_set_stream_low_pass_cut_off(s_opt: ?*Sample, cut_off: f32) callconv(.winapi) void {
    const s = s_opt orelse return;
    s.setLowPassNormalized(cut_off); // normalized 0..1 (MSS), not Hz
}
pub fn AIL_stream_low_pass_cut_off(s_opt: ?*Sample) callconv(.winapi) f32 {
    // 1.0 = fully open (no filtering) is the MSS default, returned for a null
    // handle too — consistent with AIL_sample_low_pass_cut_off (wavefile.cpp).
    const s = s_opt orelse return 1.0;
    return s.low_pass_cutoff_norm;
}

test "handle stream accepts only a disk file handle value" {
    // The handle a stream name parses to is read with ReadFile. A pipe,
    // console, or device handle at that value would be consumed as RIFF
    // bytes (a blocking read on a pipe, a keystroke stream on a console),
    // so only the disk-file type is accepted. FILE_TYPE_DISK is 1.
    try testing.expect(isDiskFileType(1));
    try testing.expect(!isDiskFileType(0));
    try testing.expect(!isDiskFileType(2));
    try testing.expect(!isDiskFileType(3));
    try testing.expect(!isDiskFileType(4));
}

const testing = std.testing;
