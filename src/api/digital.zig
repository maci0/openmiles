//! Digital-audio C ABI: driver/sample lifecycle, WAV/ADPCM helpers.

const std = @import("std");
const openmiles = @import("openmiles");
const log = openmiles.log;
const DigitalDriver = openmiles.DigitalDriver;
const Sample = openmiles.Sample;
const Provider = openmiles.Provider;
const Sequence = openmiles.Sequence;
const Filter = openmiles.Filter;
const AILSOUNDINFO = openmiles.AILSOUNDINFO;

/// Channel ceiling AIL_WAV_file_write puts in a WAV header: miniaudio's
/// MA_MAX_CHANNELS, the widest the engine mixes; a header claiming more is
/// undecodable. Tied to the constant so a vendored-header bump moves it.
const max_wav_channels: u16 = @intCast(openmiles.ma.MA_MAX_CHANNELS);

// Miles startup is reference-counted: AIL_startup returns the new use count (1
// on the first call); the public AIL_startup maps to AIL_startup_reg/_stack in
// mss.h. AIL_shutdown stays void. Nested calls do not re-init the engine.
//
// Shutdown honours the count: games (and Quick API users) pair each of several
// AIL_startup calls with an AIL_shutdown, so only the shutdown reaching zero
// tears down.
var g_startup_count: std.atomic.Value(i32) = .init(0);
pub fn AIL_startup() callconv(.winapi) i32 {
    log("ENTER AIL_startup\n", .{});
    openmiles.startup();
    const count = g_startup_count.fetchAdd(1, .acq_rel) + 1;
    log("EXIT AIL_startup\n", .{});
    return count;
}
pub fn AIL_shutdown() callconv(.winapi) void {
    log("AIL_shutdown()\n", .{});
    if (!releaseStartupUse()) return;
    openmiles.shutdown();
}

/// Drop one use and report whether this call should tear the engine down.
/// Decrement and decision are one compare-exchange, so two threads releasing
/// the last use cannot both tear down. A count already 0 still reports
/// teardown: startup() can publish a provider without AIL_startup, and
/// openmiles.shutdown releases nothing already gone.
fn releaseStartupUse() bool {
    const first = g_startup_count.load(.acquire);
    if (first <= 0) return true;
    var remaining = first;
    while (remaining > 0) {
        if (g_startup_count.cmpxchgWeak(remaining, remaining - 1, .acq_rel, .acquire)) |actual| {
            remaining = actual;
        } else {
            const last = remaining == 1;
            if (!last) {
                log("AIL_shutdown: {d} use(s) still open, the engine stays up\n", .{remaining - 1});
            }
            return last;
        }
    }
    // Lost the race for the last use: the thread that stored 0 tears down.
    return false;
}

/// Outstanding AIL_startup uses. Not an SDK export: tests drain the count via
/// AIL_shutdown to prove teardown lands on the last use, which a hardcoded
/// shutdown count would miss when earlier tests left uses behind.
pub fn startupUseCount() i32 {
    return g_startup_count.load(.acquire);
}
pub fn AIL_set_redist_directory(path: [*:0]const u8) callconv(.winapi) [*:0]const u8 {
    // SDK returns char*, the stored redist directory, so callers can read it
    // back (a void return leaves EAX undefined). An unterminated or over-long
    // path is refused before any scan or log of it: keep the previous
    // directory, as setRedistDirectory refuses an over-long one.
    const bounded = openmiles.boundedCString(path, std.fs.max_path_bytes) orelse {
        openmiles.setLastError("AIL_set_redist_directory: path has no terminator within the path limit");
        return openmiles.redistDirectoryZ();
    };
    log("AIL_set_redist_directory(path={s})\n", .{bounded});
    openmiles.setRedistDirectory(bounded);
    return openmiles.redistDirectoryZ();
}
pub fn AIL_last_error() callconv(.winapi) [*:0]const u8 {
    // SDK (genericmss.cpp) always returns &AIL_error, a stable pointer to the
    // 256-byte buffer ("" when no error is set). A separate "" literal would
    // not reflect later errors for callers that cache the pointer. The
    // pointer is a thread-local snapshot (see lastErrorSnapshot): reading
    // the shared buffer directly races a concurrent setter.
    return @ptrCast(openmiles.lastErrorSnapshot());
}
pub fn AIL_get_preference(number: u32) callconv(.winapi) i32 {
    return openmiles.getPreference(number);
}
pub fn AIL_set_preference(number: u32, value: i32) callconv(.winapi) i32 {
    log("AIL_set_preference(number={d}, value={d})\n", .{ number, value });
    return openmiles.setPreference(number, value);
}
pub fn AIL_waveOutOpen(drvr_ptr: ?*?*DigitalDriver, lphwo: ?*u32, device_id: i32, format: ?*anyopaque) callconv(.winapi) u32 {
    log("AIL_waveOutOpen(drvr_ptr={*}, lphwo={*}, device_id={d}, format={*})\n", .{ drvr_ptr, lphwo, device_id, format });
    if (drvr_ptr) |ptr| {
        // The same process-wide device and counted open as
        // AIL_open_digital_driver: a second engine would put two miniaudio
        // devices on one output (the second open can fail) and leave
        // waveOutClose as the only release of the first.
        const driver = openmiles.openDigitalDriver(44100, 16, 2) orelse {
            log("AIL_waveOutOpen: digital driver init failed\n", .{});
            return 1;
        }; // MMSYSERR_ERROR
        ptr.* = driver;
    }
    if (lphwo) |ptr| {
        ptr.* = 0x12345678; // waveOut handle value no caller reads back
    }
    return 0; // MMSYSERR_NOERROR
}
pub fn AIL_digital_handle_release(driver_opt: ?*DigitalDriver) callconv(.winapi) i32 {
    const driver = driver_opt orelse return 0;
    log("AIL_digital_handle_release(driver={*})\n", .{driver});
    return 1;
}
pub fn AIL_digital_handle_reacquire(driver_opt: ?*DigitalDriver) callconv(.winapi) i32 {
    const driver = driver_opt orelse return 0;
    log("AIL_digital_handle_reacquire(driver={*})\n", .{driver});
    return 1;
}
pub fn AIL_set_named_sample_file(s_opt: ?*Sample, file_type: [*:0]const u8, file_image: *const anyopaque, size: i32, flags: u32) callconv(.winapi) i32 {
    openmiles.clearLastError();
    const s = s_opt orelse {
        openmiles.setLastError("AIL_set_named_sample_file: sample is null");
        return 0;
    };
    const ft = openmiles.boundedCString(file_type, openmiles.max_caller_string_bytes) orelse {
        openmiles.setLastError("AIL_set_named_sample_file: type string has no terminator within the limit");
        return 0;
    };
    log("AIL_set_named_sample_file(s={*}, type={s}, image={*}, size={d}, flags={d})\n", .{ s, ft, file_image, size, flags });
    const is_raw = std.ascii.eqlIgnoreCase(ft, "raw") or
        std.ascii.eqlIgnoreCase(ft, ".raw") or
        std.ascii.eqlIgnoreCase(ft, "pcm") or
        std.ascii.eqlIgnoreCase(ft, ".pcm");
    if (is_raw and size > 0) {
        s.setAddress(@constCast(file_image), @intCast(size)) catch |err| {
            log("AIL_set_named_sample_file: raw PCM setAddress failed ({any})\n", .{err});
            openmiles.setLastError("Failed to load raw PCM sample");
            return 0;
        };
        return 1;
    }
    if (size >= 16) {
        const ptr: [*]const u8 = @ptrCast(file_image);
        log("AIL_set_named_sample_file: Header bytes: {X}\n", .{ptr[0..16]});
    }
    s.load(@constCast(file_image), size) catch |err| {
        log("AIL_set_named_sample_file: Failed to load sample file ({any})\n", .{err});
        openmiles.setLastError("Failed to load named sample file");
        return 0;
    };
    return 1;
}
pub fn AIL_sample_volume(s_opt: ?*Sample) callconv(.winapi) i32 {
    const s = s_opt orelse return 0;
    return s.original_volume;
}
pub fn AIL_sample_pan(s_opt: ?*Sample) callconv(.winapi) i32 {
    const s = s_opt orelse return 0;
    return s.original_pan;
}
pub fn AIL_sample_playback_rate(s_opt: ?*Sample) callconv(.winapi) i32 {
    const s = s_opt orelse return 0;
    return s.playbackRate();
}
// SDK: AIL_set_sample_volume_pan(HSAMPLE, F32 volume, F32 pan): floats in 0.0..1.0,
// not the S32 0..127 of set_sample_volume/set_sample_pan.
pub fn AIL_set_sample_volume_pan(s_opt: ?*Sample, volume: f32, pan: f32) callconv(.winapi) void {
    const s = s_opt orelse return;
    log("AIL_set_sample_volume_pan(s={*}, volume={d}, pan={d})\n", .{ s, volume, pan });
    s.setVolumePanF(volume, pan);
}
pub fn AIL_active_sample_count(driver_opt: ?*DigitalDriver) callconv(.winapi) u32 {
    const driver = driver_opt orelse return 0;
    return driver.getActiveSampleCount(std.math.maxInt(u32));
}
pub fn AIL_sample_ms_position(s_opt: ?*Sample, total_ms: ?*i32, current_ms: ?*i32) callconv(.winapi) void {
    const s = s_opt orelse return;
    const pos = s.getMsPosition();
    if (total_ms) |t| t.* = pos.total;
    if (current_ms) |c| c.* = pos.current;
}
pub fn AIL_set_sample_ms_position(s_opt: ?*Sample, ms: i32) callconv(.winapi) void {
    const s = s_opt orelse return;
    log("AIL_set_sample_ms_position(s={*}, ms={d})\n", .{ s, ms });
    s.setMsPosition(ms);
}
pub fn AIL_sample_position(s_opt: ?*Sample) callconv(.winapi) u32 {
    const s = s_opt orelse return 0;
    return s.getPosition();
}
pub fn AIL_set_sample_position(s_opt: ?*Sample, pos: u32) callconv(.winapi) void {
    const s = s_opt orelse return;
    log("AIL_set_sample_position(s={*}, pos={d})\n", .{ s, pos });
    s.setPosition(pos);
}
pub fn AIL_sample_loop_count(s_opt: ?*Sample) callconv(.winapi) i32 {
    const s = s_opt orelse return -1; // SDK (wavefile.cpp) returns -1 on null, not 0
    // SDK returns S->loop_count, the remaining loops (decrements in playback);
    // orig_loop_count (AIL_sample_loop_block) holds the original.
    // loops_remaining tracks the same value (reset to loop_count on start).
    return s.loops_remaining.load(.acquire);
}
pub fn AIL_register_EOS_callback(s_opt: ?*Sample, callback: ?*anyopaque) callconv(.winapi) ?*anyopaque {
    const s = s_opt orelse return null;
    log("AIL_register_EOS_callback(s={*}, callback={*})\n", .{ s, callback });
    return @ptrFromInt(s.eos_callback.swap(if (callback) |cb| @intFromPtr(cb) else 0, .acq_rel));
}
pub fn AIL_open_digital_driver(frequency: u32, bits: i32, channels: i32, flags: u32) callconv(.winapi) ?*DigitalDriver {
    log("AIL_open_digital_driver(freq={d}, bits={d}, chans={d}, flags={d})\n", .{ frequency, bits, channels, flags });
    return openmiles.openDigitalDriver(frequency, bits, channels);
}
pub fn AIL_close_digital_driver(driver_opt: ?*DigitalDriver) callconv(.winapi) void {
    const driver = driver_opt orelse return;
    log("AIL_close_digital_driver(driver={*})\n", .{driver});
    openmiles.closeDigitalDriver(driver);
}
pub fn AIL_serve() callconv(.winapi) void {
    openmiles.serveAllDrivers();
}
pub fn AIL_set_digital_master_volume(driver_opt: ?*DigitalDriver, master_volume: i32) callconv(.winapi) void {
    const driver = driver_opt orelse return;
    log("AIL_set_digital_master_volume(driver={*}, volume={d})\n", .{ driver, master_volume });
    // Master volume is a LINEAR final gain (AIL_set_digital_master_volume_level
    // sets dig->master_volume with no curve, wavefile.cpp), unlike the
    // perceptual ^(10/6) sample-volume curve.
    if (openmiles.mss_version < 65) {
        // Miles 6: master in 0..128; each sample's level is computed with it
        // (mss_math.v6Scale128), so sample gains follow it.
        // Miles 6 master is 0..128 (128 = full); the getter clamps to 127.
        driver.v6_master_volume.store(std.math.clamp(master_volume, 0, 128), .release);
        driver.setMasterVolume(@as(f32, @floatFromInt(openmiles.v6Scale128(driver.v6_master_volume.load(.acquire)))) / 128.0);
        // Hold registry_mutex: a concurrent release frees its handle under
        // it, so an unlocked walk could touch freed storage. setVolume fires
        // no user callback.
        driver.registry_mutex.lockUncancelable(openmiles.io);
        defer driver.registry_mutex.unlock(openmiles.io);
        for (driver.samples.items) |s| s.setVolume(s.original_volume);
        return;
    }
    const clamped: f32 = @floatFromInt(std.math.clamp(master_volume, 0, 127));
    driver.setMasterVolume(clamped / 127.0);
}
pub fn AIL_digital_master_volume(driver_opt: ?*DigitalDriver) callconv(.winapi) i32 {
    const driver = driver_opt orelse return 0;
    if (openmiles.mss_version < 65) return std.math.clamp(driver.v6_master_volume.load(.acquire), 0, 127);
    return openmiles.satI32(@round(driver.getMasterVolume() * 127.0));
}
pub fn AIL_allocate_sample_handle(driver_opt: ?*DigitalDriver) callconv(.winapi) ?*Sample {
    openmiles.clearLastError();
    const driver = driver_opt orelse {
        openmiles.setLastError("AIL_allocate_sample_handle: driver is null");
        return null;
    };
    log("AIL_allocate_sample_handle(driver={*})\n", .{driver});
    return openmiles.Sample.init(driver) catch |err| {
        log("AIL_allocate_sample_handle(driver={*}): Sample.init failed ({any})\n", .{ driver, err });
        openmiles.setLastError("Failed to allocate sample handle");
        return null;
    };
}
pub fn AIL_release_sample_handle(s_opt: ?*Sample) callconv(.winapi) void {
    const s = s_opt orelse return;
    log("AIL_release_sample_handle(s={*})\n", .{s});
    s.deinit();
}
pub fn AIL_init_sample(s_opt: ?*Sample) callconv(.winapi) void {
    const s = s_opt orelse return;
    log("AIL_init_sample(s={*})\n", .{s});
    s.reset();
}
// v7 carried two extra (now-unused) slots: void AIL_init_sample(HSAMPLE, S32, S32) @12.
pub fn AIL_init_sample_v7(s_opt: ?*Sample, a1: i32, a2: i32) callconv(.winapi) void {
    _ = a1;
    _ = a2;
    AIL_init_sample(s_opt);
}
// v8+ gained a `format` argument: S32 AIL_init_sample(HSAMPLE S, S32 format) @8.
// Exported as _AIL_init_sample@8 for v8/v9 via a symbol override.
pub fn AIL_init_sample_v8(s_opt: ?*Sample, format: i32) callconv(.winapi) i32 {
    openmiles.clearLastError();
    const s = s_opt orelse {
        openmiles.setLastError("AIL_init_sample: sample is null");
        return 0;
    };
    _ = format; // output format selection: the miniaudio mixer is format-agnostic
    s.reset();
    return 1;
}
pub fn AIL_set_sample_file(s_opt: ?*Sample, data: *anyopaque, block: i32) callconv(.winapi) i32 {
    openmiles.clearLastError();
    const s = s_opt orelse {
        openmiles.setLastError("AIL_set_sample_file: sample is null");
        return 0;
    };
    log("AIL_set_sample_file(s={*}, data={*}, block={d})\n", .{ s, data, block });
    // Always loads a complete file image; chunked double-buffered streaming
    // uses AIL_set_sample_type + AIL_load_sample_buffer, so block is unused.
    s.load(data, -1) catch |err| {
        log("AIL_set_sample_file: load failed ({any})\n", .{err});
        openmiles.setLastError("Failed to load sample file");
        return 0;
    };
    return 1;
}
pub fn AIL_set_sample_address(s_opt: ?*Sample, data: *anyopaque, size: u32) callconv(.winapi) void {
    openmiles.clearLastError();
    const s = s_opt orelse {
        openmiles.setLastError("AIL_set_sample_address: sample is null");
        return;
    };
    log("AIL_set_sample_address(s={*}, data={*}, size={d})\n", .{ s, data, size });
    s.setAddress(data, size) catch |err| {
        log("AIL_set_sample_address: failed: {any}\n", .{err});
        openmiles.setLastError("Failed to set sample address");
    };
}
pub fn AIL_set_sample_type(s_opt: ?*Sample, format: i32, flags: u32) callconv(.winapi) void {
    const s = s_opt orelse return;
    log("AIL_set_sample_type(s={*}, format={d}, flags={d})\n", .{ s, format, flags });
    // The DIG_F_* format is a bitmask; the sign bit of an invalid format is
    // its only difference from the engine's u32, and @bitCast keeps the bits.
    s.setType(@bitCast(format), flags);
}
pub fn AIL_start_sample(s_opt: ?*Sample) callconv(.winapi) void {
    const s = s_opt orelse return;
    log("AIL_start_sample(s={*})\n", .{s});
    s.start();
}
pub fn AIL_stop_sample(s_opt: ?*Sample) callconv(.winapi) void {
    const s = s_opt orelse return;
    log("AIL_stop_sample(s={*})\n", .{s});
    s.stop();
}
pub fn AIL_pause_sample(s_opt: ?*Sample) callconv(.winapi) void {
    const s = s_opt orelse return;
    log("AIL_pause_sample(s={*})\n", .{s});
    s.pause();
}
pub fn AIL_resume_sample(s_opt: ?*Sample) callconv(.winapi) void {
    const s = s_opt orelse return;
    log("AIL_resume_sample(s={*})\n", .{s});
    s.resumePlayback();
}
pub fn AIL_end_sample(s_opt: ?*Sample) callconv(.winapi) void {
    const s = s_opt orelse return;
    log("AIL_end_sample(s={*})\n", .{s});
    s.end();
}
pub fn AIL_sample_status(s_opt: ?*Sample) callconv(.winapi) u32 {
    const s = s_opt orelse return 0;
    return @backingInt(s.status());
}
pub fn AIL_set_sample_volume(s_opt: ?*Sample, volume: i32) callconv(.winapi) void {
    const s = s_opt orelse return;
    log("AIL_set_sample_volume(s={*}, volume={d})\n", .{ s, volume });
    s.setVolume(volume);
}
pub fn AIL_set_sample_pan(s_opt: ?*Sample, pan: i32) callconv(.winapi) void {
    const s = s_opt orelse return;
    log("AIL_set_sample_pan(s={*}, pan={d})\n", .{ s, pan });
    s.setPan(pan);
}
pub fn AIL_set_sample_playback_rate(s_opt: ?*Sample, rate: i32) callconv(.winapi) void {
    const s = s_opt orelse return;
    log("AIL_set_sample_playback_rate(s={*}, rate={d})\n", .{ s, rate });
    s.setPlaybackRate(rate);
}
pub fn AIL_set_sample_loop_count(s_opt: ?*Sample, count: i32) callconv(.winapi) void {
    const s = s_opt orelse return;
    log("AIL_set_sample_loop_count(s={*}, count={d})\n", .{ s, count });
    s.setLoopCount(count);
}
pub fn AIL_sample_user_data(s_opt: ?*Sample, index: i32) callconv(.winapi) u32 {
    const s = s_opt orelse return 0;
    return s.user_data[openmiles.userDataIndex(index)].load(.acquire);
}
pub fn AIL_set_sample_user_data(s_opt: ?*Sample, index: i32, value: u32) callconv(.winapi) void {
    const s = s_opt orelse return;
    s.user_data[openmiles.userDataIndex(index)].store(value, .release);
}
// SDK (mss.h 6.x): AIL_(set_)sample_reverb(HSAMPLE, F32 reverb_level,
// F32 reverb_reflect_time, F32 reverb_decay_time) -- there is NO "room_type" arg.
// The engine's setReverb takes (decay, wet level, delay), so map accordingly.
pub fn AIL_sample_reverb(s_opt: ?*Sample, reverb_level: ?*f32, reverb_reflect_time: ?*f32, reverb_decay_time: ?*f32) callconv(.winapi) void {
    const s = s_opt orelse return;
    const rev = s.getReverb(); // .room_type holds the decay, .level wet, .reflect_time delay
    if (reverb_level) |p| p.* = rev.level;
    if (reverb_reflect_time) |p| p.* = rev.reflect_time;
    if (reverb_decay_time) |p| p.* = rev.room_type;
}
pub fn AIL_set_sample_reverb(s_opt: ?*Sample, reverb_level: f32, reverb_reflect_time: f32, reverb_decay_time: f32) callconv(.winapi) void {
    const s = s_opt orelse return;
    s.setReverb(reverb_decay_time, reverb_level, reverb_reflect_time);
}
pub fn AIL_set_sample_loop_block(s_opt: ?*Sample, loop_start: i32, loop_end: i32) callconv(.winapi) void {
    const s = s_opt orelse return;
    const block = openmiles.resolveLoopBlock(s, loop_start, loop_end) orelse return;
    s.setLoopBlock(block[0], block[1]);
}
pub fn AIL_set_sample_adpcm_block_size(s_opt: ?*Sample, block_size: u32) callconv(.winapi) void {
    const s = s_opt orelse return;
    s.adpcm_block_size = block_size;
}
// SDK: AIL_sample_granularity(HSAMPLE S): seek granularity in bytes, the
// ADPCM block size for ADPCM samples, else bytes-per-frame (SS_granularity).
// NOT a driver-level constant.
pub fn AIL_sample_granularity(s_opt: ?*Sample) callconv(.winapi) u32 {
    const s = s_opt orelse return 0;
    if (s.adpcm_block_size > 0) return s.adpcm_block_size;
    // SDK SS_granularity is the SOURCE frame size (mono-8=1, mono-16/stereo-8=2,
    // stereo-16=4), not miniaudio's decoded one. Use the WAV-parsed source bpf
    // when known (stable across reverb/level changes that rebuild the decoded
    // node), else the decoded frame size.
    if (s.src_bpf > 0) return s.src_bpf;
    const bpf = s.bytesPerFrame();
    return if (bpf == 0) 1 else bpf;
}
pub fn AIL_minimum_sample_buffer_size(driver_opt: ?*DigitalDriver, rate: i32, format: i32) callconv(.winapi) u32 {
    const driver = driver_opt orelse return 0;
    // The SDK derives this from hardware buffer duration, rate and frame
    // size (wavefile.cpp). miniaudio does not expose a hardware buffer, so
    // keep the SDK's shape over its own values: ~46 ms of audio (2048 bytes
    // at 44.1 kHz stereo 16-bit) at the caller's rate/format, floored by
    // that base so no valid format asks for less than before. A zero or
    // negative rate falls back to the driver's rate (its DMA_rate).
    const use_rate: u64 = if (rate > 0) @intCast(rate) else @as(u64, driver.engine_sample_rate);
    const fmt: u32 = @bitCast(@as(i32, format));
    // DIG_F_MULTICHANNEL_MASK (8.0+): channel count in the high 16 bits.
    var channels: u64 = if ((fmt & openmiles.dig_f_multichannel_mask) != 0 and openmiles.mss_version >= 80) @as(u64, fmt >> 16) else if ((fmt & openmiles.dig_f_stereo_mask) != 0) 2 else 1;
    if (channels == 0) channels = 1;
    if (channels > openmiles.ma.MA_MAX_CHANNELS) channels = openmiles.ma.MA_MAX_CHANNELS;
    const bytes_per_channel: u64 = if ((fmt & openmiles.dig_f_16bits_mask) != 0) 2 else 1;
    const frames = @divFloor(use_rate * 46 + 999, 1000); // ceil(46 ms of frames)
    const bytes = frames *| channels *| bytes_per_channel;
    return @intCast(@min(@max(bytes, 2048), @as(u64, std.math.maxInt(u32))));
}
pub fn AIL_allocate_file_sample(driver_opt: ?*DigitalDriver, data: *anyopaque, flags: u32) callconv(.winapi) ?*Sample {
    openmiles.clearLastError();
    const driver = driver_opt orelse {
        openmiles.setLastError("AIL_allocate_file_sample: driver is null");
        return null;
    };
    log("AIL_allocate_file_sample\n", .{});
    _ = flags;
    const s = openmiles.Sample.init(driver) catch |err| {
        log("AIL_allocate_file_sample(driver={*}): Sample.init failed ({any})\n", .{ driver, err });
        openmiles.setLastError("Failed to allocate file sample");
        return null;
    };
    const raw: [*]const u8 = @ptrCast(@alignCast(data));
    // A streaming sentinel is a bound, not a length: slicing it would copy
    // 16 MiB past a shorter buffer. Use the bounded-callback loader, which
    // needs no real length.
    const cls = openmiles.detectImageClass(raw) orelse {
        // Unknown format: an empty handle would read as a loaded sample
        // with no sound and no reason. Fail like the decode errors below.
        log("AIL_allocate_file_sample(driver={*}): no recognized audio format at the sample image\n", .{driver});
        openmiles.setLastError("AIL_allocate_file_sample: unrecognized sample format");
        s.deinit();
        return null;
    };
    switch (cls) {
        // The header declares the extent; nothing proves the caller's
        // allocation backs it, so decode through the bounded callbacks at
        // that extent instead of slicing (and copying) past it.
        .sized => |size| s.loadFromBoundedPointer(raw, size) catch |err| {
            log("AIL_allocate_file_sample: loadFromMemory failed ({any})\n", .{err});
            openmiles.setLastError("Failed to load sample from memory");
            s.deinit();
            return null;
        },
        .streaming => s.loadFromUnownedMemoryUnknownSize(raw) catch |err| {
            log("AIL_allocate_file_sample: load failed ({any})\n", .{err});
            openmiles.setLastError("Failed to load sample from memory");
            s.deinit();
            return null;
        },
    }
    return s;
}
/// The SDK's MSS_BUFFER_HEAD (-1): pass as buff_num for the ring's head slot.
const MSS_BUFFER_HEAD: i32 = -1;
pub fn AIL_load_sample_buffer(s_opt: ?*Sample, buff_num: i32, data: ?*anyopaque, len: u32) callconv(.winapi) i32 {
    // SDK (wavefile.cpp) returns S32: -1 on a null sample or an out-of-range
    // slot (signed compare, so MSS_BUFFER_HEAD = -1 passes); otherwise the
    // resolved buffer number that was loaded (or removed).
    openmiles.clearLastError();
    const s = s_opt orelse {
        openmiles.setLastError("AIL_load_sample_buffer: sample is null");
        return -1;
    };
    if (buff_num >= s.n_buffers) {
        openmiles.setLastErrorFmt("AIL_load_sample_buffer: buffer {d} is out of range ({d} buffers)", .{ buff_num, s.n_buffers });
        return -1;
    }
    var bn = buff_num;
    var head_advanced = false;
    var head_next: i32 = 0;
    if (bn == MSS_BUFFER_HEAD) {
        const n = if (s.n_buffers > 0) s.n_buffers else 1;
        bn = s.stream_head;
        // The cursor moves only once its slot is taken, so after a refusal the
        // head still names the slot AIL_sample_buffer_ready reports.
        head_next = @mod(bn + 1, n);
        head_advanced = true;
    }
    if (bn < 0) {
        openmiles.setLastErrorFmt("AIL_load_sample_buffer: buffer {d} is out of range", .{bn});
        return -1;
    } // defensive: SDK would index buf[<0]; we stay safe
    if (s.pcm_format != null) {
        // Raw PCM + known format = MSS double-buffer streaming: feed the ping-pong
        // stream source (zero-copy; the app owns the buffer until EOB). A null
        // buffer is the end-of-stream marker, which removes the slot from the
        // ring without dropping what it holds.
        s.loadStreamBuffer(@intCast(bn), data, if (data == null) 0 else len) catch |err| {
            log("AIL_load_sample_buffer: stream feed failed: {any}\n", .{err});
            openmiles.setLastErrorFmt("AIL_load_sample_buffer: buffer {d} rejected ({any})", .{ bn, err });
            return -1;
        };
    } else {
        if (data == null) {
            // A whole-image sample has no ring slot: nothing loaded or removed.
            openmiles.setLastErrorFmt("AIL_load_sample_buffer: buffer {d} has nothing to load", .{bn});
            return -1;
        }
        // No format hint: treat as a complete encoded file image (whole-buffer).
        // Refuse a length past the load bound before Sample.load slices it:
        // clamping to maxInt(i32) would read billions of bytes past a short
        // caller buffer, and Sample.load's own bound check would then read
        // the clamped (still lying) length as in-bound. The bound is below
        // maxInt(i32), so the cast cannot truncate.
        if (@as(u64, len) > openmiles.max_file_load_bytes) {
            openmiles.setLastErrorFmt("AIL_load_sample_buffer: length {d} exceeds the {d}-byte image cap", .{ len, openmiles.max_file_load_bytes });
            return -1;
        }
        s.load(data.?, @intCast(len)) catch |err| {
            log("AIL_load_sample_buffer: load failed: {any}\n", .{err});
            openmiles.setLastErrorFmt("AIL_load_sample_buffer: buffer {d} rejected ({any})", .{ bn, err });
            return -1;
        };
    }
    if (head_advanced) s.stream_head = head_next;
    // Reported only after acceptance, so a rejected feed leaves
    // AIL_sample_buffer_ready describing the real ring.
    s.last_loaded_buffer.store(bn, .release);
    // Fire SOB (Start Of Buffer) callback for the accepted buffer.
    // AILSAMPLECB: void callback(HSAMPLE S); the app queries buffer state separately.
    openmiles.fireSampleCallback(&s.sob_callback, s);
    return bn;
}
pub fn AIL_sample_buffer_ready(s_opt: ?*Sample) callconv(.winapi) i32 {
    const s = s_opt orelse return 0;
    // Streaming: index of a free buffer slot, or -1 when the ring is full.
    if (s.stream_active) return s.streamBufferReady();
    // Non-streaming whole-buffer samples: "ready" once finished or not yet started.
    if (s.is_done.load(.acquire) or !s.is_initialized) return 0;
    if (openmiles.ma.ma_sound_at_end(&s.sound) != 0) return 0;
    return -1;
}
// v3-v7 form: 5 args @20, both double-buffer slots (pos/len each). Exported as
// _AIL_sample_buffer_info@20 for v3-v7.
pub fn AIL_sample_buffer_info_old(s_opt: ?*Sample, pos0: ?*u32, len0: ?*u32, pos1: ?*u32, len1: ?*u32) callconv(.winapi) void {
    if (pos0) |p| p.* = 0;
    if (len0) |p| p.* = 0;
    if (pos1) |p| p.* = 0;
    if (len1) |p| p.* = 0;
    const s = s_opt orelse return;
    if (s.stream_active) {
        var p0: u32 = 0;
        var l0: u32 = 0;
        var p1: u32 = 0;
        var l1: u32 = 0;
        s.stream_src.bufferInfo(&p0, &l0, &p1, &l1);
        if (pos0) |p| p.* = p0;
        if (len0) |p| p.* = l0;
        if (pos1) |p| p.* = p1;
        if (len1) |p| p.* = l1;
    } else if (s.owned_buffer) |buf| {
        // Same saturating narrowing as the v8+ form below (clamps past 4 GiB).
        if (len0) |p| p.* = @intCast(@min(buf.len, std.math.maxInt(u32)));
    }
}
// v8+ form: S32 AIL_sample_buffer_info(HSAMPLE S, S32 buff_num, U32 *pos,
// U32 *len, S32 *head, S32 *tail) @24.
// SDK (wavefile.cpp): pos/len of buffer buff_num, the ring head/tail indices;
// returns S->starved (0 when healthy), NOT a success flag. A null sample
// yields pos/len 0 and head/tail -1.
pub fn AIL_sample_buffer_info(s_opt: ?*Sample, buff_num: i32, pos: ?*u32, len: ?*u32, head: ?*i32, tail: ?*i32) callconv(.winapi) i32 {
    const s = s_opt orelse {
        if (pos) |p| p.* = 0;
        if (len) |p| p.* = 0;
        if (head) |p| p.* = -1;
        if (tail) |p| p.* = -1;
        return 0;
    };
    if (head) |p| p.* = s.stream_head;
    if (tail) |p| p.* = s.stream_head; // single ring pointer in our ping-pong model
    if (s.stream_active) {
        var p0: u32 = 0;
        var l0: u32 = 0;
        // MSS_BUFFER_HEAD (-1) names the ring head, as in
        // AIL_load_sample_buffer; any other negative is out of range and
        // slotsInfo reports zeros for it past the depth, so clamp only
        // negatives other than -1 to a safe index.
        const slot: usize = if (buff_num == MSS_BUFFER_HEAD)
            @intCast(@max(s.stream_head, 0))
        else
            @intCast(@max(buff_num, 0));
        s.stream_src.slotInfo(slot, &p0, &l0);
        if (pos) |p| p.* = p0;
        if (len) |l| l.* = l0;
        return if (s.stream_src.isStarved()) 1 else 0;
    }
    if (pos) |p| p.* = 0;
    if (len) |p| p.* = if (s.owned_buffer) |buf| @intCast(@min(buf.len, std.math.maxInt(u32))) else 0;
    return 0;
}
pub fn AIL_register_EOB_callback(s_opt: ?*Sample, callback: ?*anyopaque) callconv(.winapi) ?*anyopaque {
    const s = s_opt orelse return null;
    return @ptrFromInt(s.eob_callback.swap(if (callback) |cb| @intFromPtr(cb) else 0, .acq_rel));
}
pub fn AIL_register_SOB_callback(s_opt: ?*Sample, callback: ?*anyopaque) callconv(.winapi) ?*anyopaque {
    const s = s_opt orelse return null;
    return @ptrFromInt(s.sob_callback.swap(if (callback) |cb| @intFromPtr(cb) else 0, .acq_rel));
}
pub fn AIL_set_sample_processor(s_opt: ?*Sample, stage: i32, processor: ?*anyopaque) callconv(.winapi) ?*anyopaque {
    const s = s_opt orelse return null;
    const idx: usize = @intCast(@min(@max(stage, 0), 1));
    return @ptrFromInt(s.sample_processors[idx].swap(if (processor) |p| @intFromPtr(p) else 0, .acq_rel));
}
// AIL_primary_digital_driver(HDIGDRIVER new_primary) -> HDIGDRIVER
// Passing a driver makes it the primary; null queries the current primary.
pub fn AIL_primary_digital_driver(new_primary: ?*DigitalDriver) callconv(.winapi) ?*DigitalDriver {
    if (new_primary) |d| openmiles.setLastDigitalDriver(d);
    return openmiles.lastDigitalDriver();
}
pub fn AIL_digital_CPU_percent(driver_opt: ?*DigitalDriver) callconv(.winapi) i32 {
    const driver = driver_opt orelse return 0;
    // Estimate CPU load as active sounds over a nominal budget of 32; miniaudio
    // exposes no CPU usage, and this suffices for games that throttle sound
    // spawning on it. SDK returns S32 (integer percent in EAX), not F32.
    // Past 32 the answer is 100, so one combined cap stops counting there,
    // skipping the 3D list once 2D samples saturate it.
    return driver.cpuPercent();
}
pub fn AIL_digital_latency(driver_opt: ?*DigitalDriver) callconv(.winapi) u32 {
    const driver = driver_opt orelse return 0; // SDK: null -> 0
    if (openmiles.ma.ma_engine_get_device(&driver.engine)) |device_ptr| {
        const device = device_ptr.*;
        const period = device.playback.internalPeriodSizeInFrames;
        const periods = @max(device.playback.internalPeriods, 1);
        const rate = device.playback.internalSampleRate;
        if (rate > 0 and period > 0) {
            // SDK (genericdig.cpp) reports TOTAL output buffering,
            // (hw_buffer_ms) * DIG_DS_MIX_FRAGMENT_CNT, not one period: the full
            // device buffer, internalPeriods x internalPeriodSizeInFrames.
            // 64-bit intermediate: period*periods*1000 overflows u32 for large
            // devices (e.g. 384000-frame periods x 32).
            const total_frames = @as(u64, period) * periods;
            return @intCast(@min(total_frames *| 1000 / rate, std.math.maxInt(u32)));
        }
    }
    // Fallback for no-device engines (tests) or missing period info
    return 10;
}
// Real MSS: AIL_digital_configuration(HDIGDRIVER dig, S32 *rate, S32 *format,
// char *string): mixer output rate, a DIG_F code, and a short human-readable
// driver description.
pub fn AIL_digital_configuration(driver_opt: ?*DigitalDriver, rate: ?*i32, format: ?*i32, string: ?[*]u8) callconv(.winapi) void {
    const driver = driver_opt orelse return;
    if (rate) |p| p.* = @intCast(driver.engine_sample_rate);
    if (format) |p| p.* = openmiles.digFormatCode(driver.engine_channels, true);
    if (string) |buf| {
        // The SDK call carries no buffer size, so the write is unbounded.
        const name = "OpenMiles (miniaudio)";
        @memcpy(buf[0..name.len], name);
        buf[name.len] = 0;
    }
}
// Legacy 3.x exports. DirectSound-specific ones report "unsupported": the
// miniaudio backend has no DirectSound buffers/DS3D.
pub fn AIL_get_DirectSound3D_info(_: ?*anyopaque, _: ?*anyopaque, _: ?*anyopaque, _: u32) callconv(.winapi) void {}
pub fn AIL_set_direct_buffer_control(s_opt: ?*Sample, command: u32) callconv(.winapi) i32 {
    _ = s_opt;
    _ = command;
    return 0; // no DirectSound secondary buffer to control
}
pub fn AIL_start_sample_at(s_opt: ?*Sample, offset: u32) callconv(.winapi) void {
    const s = s_opt orelse return;
    // An explicit offset is a new start, not a duplicate: clear the
    // already-started flag so start() seeks and plays from `offset`.
    s.is_started.store(false, .release);
    s.setPosition(offset);
    s.start();
}
// void AIL_get_DirectSound_info(HSAMPLE S, AILLPDIRECTSOUND *lplpDS, AILLPDIRECTSOUNDBUFFER *lplpDSB)
// No DirectSound object/buffer exists (miniaudio/WASAPI): null the out-pointers.
pub fn AIL_get_DirectSound_info(s_opt: ?*Sample, lplpDS: ?*?*anyopaque, lplpDSB: ?*?*anyopaque) callconv(.winapi) void {
    _ = s_opt;
    if (lplpDS) |p| p.* = null;
    if (lplpDSB) |p| p.* = null;
}
// SDK (mss.h 3.x/6.1): S32 status (1; 0 for a null driver). No DirectSound
// backend, so a no-op that reports OK.
pub fn AIL_set_DirectSound_HWND(driver_opt: ?*DigitalDriver, hwnd: *anyopaque) callconv(.winapi) i32 {
    _ = driver_opt orelse return 0;
    _ = hwnd;
    return 1;
}
pub fn AIL_set_digital_driver_processor(driver_opt: ?*DigitalDriver, stage: i32, processor: ?*anyopaque) callconv(.winapi) ?*anyopaque {
    const driver = driver_opt orelse return null;
    const idx: usize = @intCast(@min(@max(stage, 0), 1));
    return @ptrFromInt(driver.driver_processors[idx].swap(if (processor) |p| @intFromPtr(p) else 0, .acq_rel));
}
// One normalized mixer input: 16-bit interleaved samples plus its geometry.
const MixSrc = struct {
    s16: []const i16 = &[_]i16{},
    owned: ?[]i16 = null, // freed by the caller if set
    channels: u32 = 1,
    points: usize = 0, // per-channel sample count
    rate: u32 = 0,
    // An 8-bit source, still unsigned. widenU8Prefix converts only the samples
    // the mix reaches, once the output length is known.
    pending_u8: ?[]const u8 = null,
};

// A mixer input plus the resample cursor the mix loop advances. The source
// position for output frame j is floor(j * rate / dest_rate); carrying the
// quotient/remainder of rate/dest_rate keeps the hot loop division-free (one
// add + compare per source per frame instead of a dominating 64-bit divide).
const MixCursor = struct {
    src: MixSrc,
    step_q: u64, // floor(rate / dest_rate): whole source points per output frame
    step_r: u64, // rate % dest_rate: fractional remainder carried between frames
    rem: u64 = 0, // accumulated remainder, always < dest_rate
    pos: u64 = 0, // current source position == floor(j * rate / dest_rate)

    // Advance from frame j's position to j+1's: the quotient, plus one when
    // the carried remainder crosses dest_rate.
    fn advance(self: *MixCursor, dest_rate: u64) void {
        self.pos += self.step_q;
        self.rem += self.step_r;
        if (self.rem >= dest_rate) {
            self.rem -= dest_rate;
            self.pos += 1;
        }
    }
};

// Frames one source can be read at from an output of `out_frames` frames:
// frame j reads floor(j * rate / dest_rate), so the last read is
// floor((out_frames - 1) * rate / dest_rate); +1 covers that frame and,
// at out_frames == 0, gives the nothing-read bound. Saturating throughout.
fn reachedFrames(out_frames: u64, rate: u64, dest_rate: u64) u64 {
    if (out_frames == 0 or rate == 0) return 0;
    const last = (out_frames - 1) *| rate / dest_rate;
    return @min(last +| 1, std.math.maxInt(u64));
}

// Decode one IMA-ADPCM source's raw blocks to owned interleaved 16-bit PCM via
// the same wrap-and-decode path as AIL_decompress_ADPCM, at most
// `max_frames` frames (the prefix the mix reaches; see reachedFrames).
fn decodeAdpcmSource(info: *const AILSOUNDINFO, max_frames: u64) ?MixSrc {
    if (info.data_ptr == null or info.data_len == 0 or info.samples == 0) return null;
    // Lying-length guard as in AIL_decompress_ADPCM: data_len is a header
    // value with no extent proof; past the load bound the slice would read
    // past the caller's buffer before wrapAdpcmInWav runs. The refusal is
    // logged like the decode failures below: an omitted source otherwise
    // has no trace, and a lying length is the reportable case.
    if (@as(u64, info.data_len) > openmiles.max_file_load_bytes or @as(u64, info.samples) * 2 * 2 > openmiles.max_file_load_bytes) {
        log("decodeAdpcmSource: refusing ADPCM source ({d} bytes, {d} samples); past the {d}-byte size limit, that source is omitted from this mix\n", .{ info.data_len, info.samples, openmiles.max_file_load_bytes });
        return null;
    }
    const adpcm: []const u8 = @as([*]const u8, @ptrCast(@alignCast(info.data_ptr.?)))[0..info.data_len];
    const ch: u16 = @intCast(@max(1, @min(2, info.channels)));
    const block_size: u32 = if (info.block_size > 4 * @as(u32, ch)) info.block_size else 512;
    const wav = openmiles.wrapAdpcmInWav(openmiles.global_allocator.*, adpcm, block_size, ch, info.rate, info.samples) catch |err| {
        log("decodeAdpcmSource: wrapping {d} ADPCM bytes failed ({any}); that source is omitted from this mix\n", .{ adpcm.len, err });
        return null;
    };
    defer openmiles.global_allocator.*.free(wav);
    const pcm = openmiles.decodeWavToPcmFrameLimit(openmiles.global_allocator.*, wav, max_frames) catch |err| {
        log("decodeAdpcmSource: {d} byte ADPCM image failed to decode ({any})\n", .{ wav.len, err });
        return null;
    };
    return .{
        .s16 = pcm.samples,
        .owned = pcm.samples,
        .channels = pcm.channels,
        .points = pcm.samples.len / pcm.channels,
        .rate = if (info.rate == 0) 22050 else info.rate,
    };
}

/// Widen every 8-bit source in `part` to 16-bit, only as far as the mix reaches
/// in `dest_points` output frames: the last point read is
/// floor((dest_points - 1) * rate / dest_rate), each spanning `channels`
/// interleaved samples. A failed allocation drops that source (the mix loop
/// finds it exhausted).
fn widenU8Prefix(part: []MixCursor, dest_points: usize, dest_rate: u64) void {
    for (part) |*c| {
        const u8d = c.src.pending_u8 orelse continue;
        const last_frame: u64 = @intCast(dest_points - 1);
        // Saturating: dest_points (from dest_size) times the source rate can
        // overflow usize on the 32-bit target. The clamp to points below keeps
        // the result in range; no frame past the source's length is read.
        const last_pos: u64 = @min(last_frame *| c.src.rate / dest_rate, std.math.maxInt(usize));
        const total = c.src.points * @as(usize, c.src.channels);
        const needed: usize = @min(last_pos *| c.src.channels +| c.src.channels, total);
        const buf = openmiles.global_allocator.*.alloc(i16, needed) catch {
            // The source must be dropped (the mix reads 16-bit); log the
            // allocation size so it does not look as if it was never queued.
            log("AILMIXINFO mixer: cannot allocate {d} bytes to widen an 8-bit source; that source is omitted from this mix\n", .{needed * @sizeOf(i16)});
            c.src.points = 0; // exhausted: the mix loop drops it, owning nothing
            continue;
        };
        for (0..needed) |k| buf[k] = (@as(i16, u8d[k]) - 128) << 8;
        c.src.s16 = buf;
        c.src.owned = buf;
        c.src.points = needed / c.src.channels;
    }
}

/// SDK cap on the `operations[]` array an AILMIXINFO mixer call may name
/// (wavefile.cpp bounds `num_srcs` to 256 before walking it).
const max_mix_operations: usize = 256;

// S32 AIL_process_digital_audio(void *dest, S32 dest_size, U32 dest_rate, U32 dest_format, S32 num_srcs, AILMIXINFO *src)
// Offline software mixer (wavefile.cpp): resample each source to dest_rate, sum,
// write dest_format into dest, and return the byte count. MSS's exact mix lives
// in the closed mixer RIB, so, like the rest of OpenMiles' DSP, this mixes
// functionally (nearest-neighbor resample, clipped sum), not byte-identically.
// The dest_points / nbytes_written contract matches the SDK.
pub fn AIL_process_digital_audio(dest: ?*anyopaque, dest_size: i32, dest_rate: u32, dest_format: u32, num_srcs: i32, src: ?*anyopaque) callconv(.winapi) i32 {
    if (dest == null or src == null or num_srcs <= 0 or dest_rate == 0 or dest_size <= 0) return 0;
    // dest_size is the write bound: past the load bound it lies about a
    // shorter buffer (as each source extent is also checked), so refuse
    // before mixing into dest.
    if (@as(u64, @intCast(dest_size)) > openmiles.max_file_load_bytes) return 0;
    const n: usize = @min(@as(usize, @intCast(num_srcs)), max_mix_operations);
    const srcs: [*]const openmiles.AILMIXINFO = @ptrCast(@alignCast(src.?));

    // Output frames dest_size can hold, before any source length is known:
    // the mix emits at most this many, so the 16-bit copy and the ADPCM
    // decode below read only the prefix a source can be reached at (the
    // 8-bit arm already widened a prefix; see reachedFrames). A source
    // running out first still caps dest_points below.
    const dest_cap_points: u64 = @intCast(@as(usize, @intCast(dest_size)) / @as(usize, if ((dest_format & openmiles.dig_f_stereo_mask) != 0) 2 else 1) / @as(usize, if ((dest_format & openmiles.dig_f_16bits_mask) != 0) 2 else 1));

    // Cursors are partitioned by channel count at build time, keeping the
    // mono/stereo test out of the per-frame loop. Each partition drops
    // exhausted cursors (pos only grows) instead of re-testing them.
    var stereo: [max_mix_operations]MixCursor = undefined;
    var nstereo: usize = 0;
    var mono: [max_mix_operations]MixCursor = undefined;
    var nmono: usize = 0;
    defer {
        for (stereo[0..nstereo]) |c| {
            if (c.src.owned) |owned_buf| openmiles.global_allocator.*.free(owned_buf);
        }
        for (mono[0..nmono]) |c| {
            if (c.src.owned) |owned_buf| openmiles.global_allocator.*.free(owned_buf);
        }
    }

    var max_points: u64 = 0;
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const info = &srcs[i].Info;
        var ms: MixSrc = .{ .channels = @intCast(@max(1, @min(2, info.channels))), .rate = if (info.rate == 0) dest_rate else info.rate };
        // data_len has no extent proof: past the load bound the slices would
        // read past the caller's buffer (decodeAdpcmSource refuses the same).
        if (info.data_ptr != null and info.data_len > 0 and @as(u64, info.data_len) <= openmiles.max_file_load_bytes) {
            if (info.format == 0x0011 and info.bits == 4) {
                if (decodeAdpcmSource(info, reachedFrames(dest_cap_points, ms.rate, dest_rate))) |dec| ms = dec;
            } else if (info.bits == 16) {
                // Caller buffer is byte data: copy it out little-endian (see
                // copyLePcm16Owned) rather than casting to an i16 slice. Only
                // the reached prefix is copied: frames past
                // reachedFrames(dest_cap_points, ...) are never read by the
                // mix, whose dest_points is capped by dest_size below.
                const total = info.data_len / 2;
                const copied: u64 = @min(reachedFrames(dest_cap_points, ms.rate, dest_rate) *| @as(u64, ms.channels), @as(u64, @intCast(total)));
                if (openmiles.copyLePcm16Owned(openmiles.global_allocator.*, info.data_ptr.?, @intCast(copied), openmiles.max_file_load_bytes)) |owned16| {
                    ms.s16 = owned16;
                    ms.owned = owned16;
                    // copied <= total (info.data_len/2), bounded by the load
                    // bound via the data_len guard above (<= max/2) and
                    // owned16.len == copied, so the cast fits usize on the
                    // 32-bit x86-windows target.
                    ms.points = @intCast(copied / ms.channels);
                } else {
                    // Null here is copyLePcm16Owned refusing the size or
                    // failing its allocation (the call site passed the
                    // bound). An omitted source otherwise reads as silence
                    // with the mix still reporting success, so name it.
                    log("AIL_process_digital_audio: cannot copy {d} bytes of 16-bit source {d}; that source is omitted from this mix\n", .{ info.data_len, i });
                    openmiles.setLastErrorFmt("AIL_process_digital_audio: cannot copy source {d} ({d} bytes)", .{ i, info.data_len });
                }
            } else if (info.bits == 8) {
                const u8d: [*]const u8 = @ptrCast(info.data_ptr.?);
                const total: usize = info.data_len;
                // Left unsigned until dest_points is known (an 8-bit source
                // often outruns the output); widenU8Prefix converts the prefix.
                ms.pending_u8 = u8d[0..total];
                ms.points = total / ms.channels;
            }
        }
        // A zero-point source contributes nothing: drop it now (freeing any
        // owned decode buffer) so the mix loop never visits it.
        if (ms.points == 0) {
            if (ms.owned) |owned| openmiles.global_allocator.*.free(owned);
            continue;
        }
        const cursor: MixCursor = .{ .src = ms, .step_q = ms.rate / dest_rate, .step_r = ms.rate % dest_rate };
        if (ms.channels == 2) {
            stereo[nstereo] = cursor;
            nstereo += 1;
        } else {
            mono[nmono] = cursor;
            nmono += 1;
        }
        // Output frames the source spans at dest_rate: ceil(points * dest /
        // rate), because frame j reads floor(j * rate / dest) for every j
        // whose source position exists (points-1 >= j*rate/dest), i.e.
        // j < points*dest/rate rounded up; truncating gives 0 for a 1-point
        // source downsampled (48000 -> 44100) and drops the last partial
        // frame otherwise. u128 keeps points*dest from wrapping before the
        // division; saturate to usize: a source rate far below dest_rate
        // pushes pts past 2^32, and @intCast would panic on the 32-bit
        // target. dest_size caps the real output.
        const pts128: u128 = (@as(u128, ms.points) * dest_rate + ms.rate - 1) / ms.rate;
        const pts: u64 = @min(pts128, std.math.maxInt(usize));
        if (pts > max_points) max_points = pts;
    }

    const dest_chan: usize = if ((dest_format & openmiles.dig_f_stereo_mask) != 0) 2 else 1;
    const dest_bps: usize = if ((dest_format & openmiles.dig_f_16bits_mask) != 0) 2 else 1;
    const dps = dest_chan * dest_bps;
    var dest_points: usize = @as(usize, @intCast(dest_size)) / dps;
    if (max_points < dest_points) dest_points = @intCast(max_points);
    if (dest_points == 0) return 0;
    widenU8Prefix(stereo[0..nstereo], dest_points, dest_rate);
    widenU8Prefix(mono[0..nmono], dest_points, dest_rate);

    const out: [*]u8 = @ptrCast(dest.?);
    const dest_stereo16 = dest_chan == 2 and dest_bps == 2;
    const dest_mono16 = dest_chan == 1 and dest_bps == 2;
    var o: usize = 0;
    var j: usize = 0;
    while (j < dest_points) : (j += 1) {
        var accL: i32 = 0;
        var accR: i32 = 0;
        var si: usize = 0;
        while (si < nstereo) {
            const c = &stereo[si];
            // Exhausted sources (pos only grows) are dropped by moving the last
            // cursor into this slot, which takes the source out of the deferred
            // sweep over [0, nstereo): free its owned decode buffer here or it
            // leaks on every mix that outruns the shortest source.
            if (c.pos >= c.src.points) {
                if (c.src.owned) |owned_buf| openmiles.global_allocator.*.free(owned_buf);
                nstereo -= 1;
                stereo[si] = stereo[nstereo];
                continue;
            }
            const spi: usize = @intCast(c.pos);
            accL += c.src.s16[spi * 2];
            accR += c.src.s16[spi * 2 + 1];
            c.advance(dest_rate);
            si += 1;
        }
        var mi: usize = 0;
        while (mi < nmono) {
            const c = &mono[mi];
            if (c.pos >= c.src.points) {
                if (c.src.owned) |owned_buf| openmiles.global_allocator.*.free(owned_buf);
                nmono -= 1;
                mono[mi] = mono[nmono];
                continue;
            }
            const v: i32 = c.src.s16[@intCast(c.pos)];
            accL += v;
            accR += v;
            c.advance(dest_rate);
            mi += 1;
        }
        const L: i32 = std.math.clamp(accL, -32768, 32767);
        const R: i32 = std.math.clamp(accR, -32768, 32767);
        // Format is fixed per call: const guards keep the dest_bps test
        // and the 16-bit pointer write out of the per-frame loop.
        if (dest_stereo16) {
            std.mem.writeInt(i16, out[o..][0..2], @intCast(L), .little);
            std.mem.writeInt(i16, out[o + 2 ..][0..2], @intCast(R), .little);
            o += 4;
        } else if (dest_mono16) {
            // Floor, not truncation: (32767 + -32768)/2 must be -1, not 0.
            // @divTrunc rounds toward zero, biasing every odd negative sum
            // up by half a sample unit.
            const m: i32 = std.math.clamp(@divFloor(accL + accR, 2), -32768, 32767);
            std.mem.writeInt(i16, out[o..][0..2], @intCast(m), .little);
            o += 2;
        } else if (dest_chan == 2) {
            // 8-bit stereo: dest_bps is 1 here (the 16-bit forms matched
            // above). Floor division by 256 is the arithmetic shift,
            // bit-identical.
            out[o] = @intCast((L >> 8) + 128);
            out[o + 1] = @intCast((R >> 8) + 128);
            o += 2;
        } else {
            out[o] = @intCast((std.math.clamp(@divFloor(accL + accR, 2), -32768, 32767) >> 8) + 128);
            o += 1;
        }
    }
    return @intCast(o);
}

// 16-bit -> 8-bit unsigned by arithmetic shift (floor): v = -1 is code
// 127, not 128 (silence). Truncation (divTrunc) biases the negative
// half up by one code. The mix loop's 8-bit forms above shift directly.
// Real MSS: S32 AIL_size_processed_digital_audio(U32 dest_rate, U32 dest_format,
// S32 num_srcs, AILMIXINFO const* src) @16: buffer size for what
// AIL_process_digital_audio writes for these sources at the destination
// rate/format, including the SDK's 256 bytes of slop. An upper bound to
// allocate, not that call's exact byte count.
pub fn AIL_size_processed_digital_audio(dest_rate: u32, dest_format: u32, num_srcs: i32, src: ?*const anyopaque) callconv(.winapi) i32 {
    if (num_srcs <= 0 or dest_rate == 0) return 0;
    const sp = src orelse return 0;
    // Mirror AIL_API_size_processed_digital_audio (wavefile.cpp): a "point" is one
    // time position (mono sample / stereo pair). ADPCM packs 2 samples/byte,
    // 16-bit is 2 bytes/sample, a stereo point 2 samples. Size the dest from the
    // largest source's point count resampled to dest_rate.
    const srcs: [*]const openmiles.AILMIXINFO = @ptrCast(@alignCast(sp));
    // SDK cap as in AIL_process_digital_audio: num_srcs (attacker-supplied)
    // sizes operations[].
    const n: usize = @min(@as(usize, @intCast(num_srcs)), max_mix_operations);
    var max_points: u64 = 0;
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const info = &srcs[i].Info;
        var points: u64 = info.data_len;
        if (info.format == 0x0011 and info.bits == 4) { // WAVE_FORMAT_IMA_ADPCM
            points <<= 1;
        } else if (info.bits != 8) {
            points >>= 1;
        }
        if (info.channels == 2) points >>= 1;
        const src_rate: u64 = if (info.rate == 0) dest_rate else info.rate;
        // Ceil, as in AIL_process_digital_audio: the mix emits every output
        // frame whose source position exists, so a 1-point source at
        // 48000 Hz into a 44100 Hz dest is 1 point, not 0. u128 keeps
        // points*dest exact before the division; saturate at u64 max.
        const scaled: u128 = (@as(u128, points) * dest_rate + src_rate - 1) / src_rate;
        points = @min(scaled, std.math.maxInt(u64));
        if (points > max_points) max_points = points;
    }
    // dest point size = (stereo?2:1) * (16-bit?2:1) -- DIG_F_16BITS_MASK / DIG_F_STEREO_MASK.
    const dest_point_size: u64 = (if ((dest_format & openmiles.dig_f_stereo_mask) != 0) @as(u64, 2) else 1) * (if ((dest_format & openmiles.dig_f_16bits_mask) != 0) @as(u64, 2) else 1);
    return @intCast(@min(dest_point_size *| max_points +| 256, std.math.maxInt(i32))); // +256 slop (SDK)
}
pub fn AIL_ms_count() callconv(.winapi) u32 {
    return openmiles.getMsCount();
}
pub fn AIL_us_count() callconv(.winapi) u32 {
    return openmiles.getUsCount();
}
pub fn AIL_delay(ms: u32) callconv(.winapi) void {
    const duration = std.Io.Duration.fromNanoseconds(@as(i96, ms) * std.time.ns_per_ms);
    openmiles.sleep(duration);
}
pub fn AIL_lock() callconv(.winapi) void {}
pub fn AIL_unlock() callconv(.winapi) void {}
pub fn AIL_lock_mutex() callconv(.winapi) void {}
pub fn AIL_unlock_mutex() callconv(.winapi) void {}
pub fn AIL_background() callconv(.winapi) ?*anyopaque {
    return null;
}
pub fn AIL_MMX_available() callconv(.winapi) i32 {
    // The 32-bit Windows target always runs on an x86 with MMX (Pentium MMX, 1997+).
    return 1;
}
pub fn AIL_HWND() callconv(.winapi) ?*anyopaque {
    return null;
}
pub fn AIL_set_error(msg: ?[*:0]const u8) callconv(.winapi) void {
    // SDK (genericmss.cpp): a NULL message clears the error rather than crashing.
    const m = msg orelse {
        openmiles.clearLastError();
        return;
    };
    // An unterminated caller string scans past its allocation: copy
    // byte-wise, stopping at the terminator or the error buffer's
    // capacity. Forming a 256-byte slice of `m` instead lets the optimizer
    // read the whole extent (measured: a 64-byte string stored 65 bytes in
    // ReleaseFast, and the scan can run past the caller's page); the scalar
    // copy reads at most the 255 bytes it stores, as the SDK's bounded copy
    // does. The stored message is cut to 255 bytes by writeErrorLocked
    // regardless.
    var scratch: [openmiles.last_error_buf.len - 1]u8 = undefined;
    var n: usize = 0;
    const bytes: [*]const volatile u8 = @ptrCast(m);
    while (n < scratch.len) : (n += 1) {
        const b = bytes[n];
        if (b == 0) break;
        scratch[n] = b;
    }
    openmiles.setLastError(scratch[0..n]);
}
// AIL_debug_printf, AIL_sprintf and AIL_mem_printf are C (src/bindings/c_impl.c):
// Zig's LLVM backend refuses C varargs (std.lang.VaList) on x86_64-windows.

pub fn AIL_WAV_info(data: *anyopaque, info: *anyopaque) callconv(.winapi) i32 {
    // Size-less SDK ABI: the caller guarantees the bare pointer spans the
    // declared RIFF size. Internal callers that know the real length must use
    // wavInfoBounded (openmiles facade). The bound here is the declared-image
    // ceiling: no hostile RIFF or chunk size walks the parse past it, and a
    // larger chunk is not a real image.
    return openmiles.wavInfoBounded(
        @ptrCast(@alignCast(data)),
        openmiles.max_declared_image_size,
        info,
    );
}

pub fn AIL_WAV_file_write(filename: [*:0]const u8, data: *anyopaque, len: u32, rate: i32, format: i32) callconv(.winapi) i32 {
    // The 5th arg is a DIG_F format code (mss.h), NOT a bit depth:
    //   DIG_F_16BITS_MASK (1) -> 16-bit else 8-bit; DIG_F_STEREO_MASK (2) -> stereo.
    openmiles.clearFileError();
    if (rate <= 0) {
        openmiles.setFileErrorFmt("AIL_WAV_file_write: rate {d} is not positive", .{rate});
        return 0;
    }
    const out_path = openmiles.boundedCString(filename, std.fs.max_path_bytes) orelse {
        openmiles.setFileError("File name too long");
        return 0;
    };
    // (pointer, len) has no extent proof: a len past the whole-file load bound
    // lies about a shorter buffer, so refuse it before reading past the
    // allocation, as Sample.load and AIL_compress_ADPCM do. The `..` refusal is
    // AIL_file_write's confused-deputy guard: a name built from level/save
    // strings must not leave the caller's tree to overwrite an arbitrary .wav.
    if (@as(u64, len) > openmiles.max_file_load_bytes) {
        openmiles.setFileErrorFmt("AIL_WAV_file_write: {d} bytes exceeds the size limit", .{len});
        return 0;
    }
    if (!openmiles.isSafeWritePath(out_path)) {
        openmiles.setFileErrorFmt("AIL_WAV_file_write: '{s}' contains '..' or names a device/stream", .{out_path});
        return 0;
    }
    // A partial write leaves a short file; naming it keeps a later
    // AIL_file_size from reading it as complete.
    errdefer openmiles.setFileErrorFmt("AIL_WAV_file_write: '{s}' is incomplete", .{out_path});
    // MSS 8.0+ (msssys.c AIL_API_WAV_file_write) honors DIG_F_MULTICHANNEL_MASK
    // (bit 16): the channel count is in the high 16 bits. Pre-8.0 has no
    // multichannel path (bit 16 was DIG_F_USING_ASI, unrelated), so only the
    // stereo bit applies. Gated per release.
    const channels: u16 = blk: {
        // The app-supplied channel count can be 0 (bit 16 set, high word empty)
        // or up to 65535: 0 makes buildWavFromPcm write byte_rate and block_align
        // 0, and past the channel cap both saturate into an undecodable header.
        // Clamp to the writable range, with the stereo arm's one-channel floor.
        const raw: u16 = if (openmiles.mss_version >= 80 and (format & @as(i32, @bitCast(openmiles.dig_f_multichannel_mask))) != 0)
            @intCast(@as(u32, @bitCast(format)) >> 16)
        else if (format & @as(i32, @bitCast(openmiles.dig_f_stereo_mask)) != 0) 2 else 1;
        break :blk std.math.clamp(raw, 1, max_wav_channels);
    };
    const bits: u16 = if (format & @as(i32, @bitCast(openmiles.dig_f_16bits_mask)) != 0) 16 else 8;
    const pcm_data: []const u8 = @as([*]const u8, @ptrCast(@alignCast(data)))[0..len];
    const wav = openmiles.buildWavFromPcm(openmiles.global_allocator.*, pcm_data, channels, @intCast(rate), bits) catch |err| {
        log("AIL_WAV_file_write('{s}', {d} bytes): cannot build a WAV ({any})\n", .{ out_path, pcm_data.len, err });
        openmiles.setFileErrorFmt("AIL_WAV_file_write: cannot build a WAV for '{s}'", .{out_path});
        return 0;
    };
    defer openmiles.global_allocator.*.free(wav);
    const io = openmiles.io;
    // Staged like AIL_file_write: a failed or short write stores nothing, so
    // an injected short write is reported and any previous file is intact.
    const written = openmiles.fs_compat.writeWholeFile(io, out_path, wav) catch |err| {
        log("AIL_WAV_file_write: writing {d} bytes to '{s}' failed ({any}); nothing was stored\n", .{ wav.len, out_path, err });
        openmiles.setFileErrorFmt("AIL_WAV_file_write: write of {d} bytes to '{s}' failed", .{ wav.len, out_path });
        return 0;
    };
    if (written != wav.len) {
        openmiles.setFileErrorFmt("AIL_WAV_file_write: write of {d} bytes to '{s}' failed", .{ wav.len, out_path });
        return 0;
    }
    return 1;
}
/// Malloc the caller's buffer for a `payload_len` PCM WAV, write the header
/// into it, and return it (payload offset 44). The payload is copied in once
/// instead of being wrapped in a Zig buffer and malloc-copied. Null after
/// setting the error when the header does not fit or malloc fails. The
/// caller frees with AIL_mem_free_lock.
fn mallocPcmWavOut(payload_len: usize, channels: u16, rate: u32, outdata: **anyopaque, outsize: *u32) ?[*]u8 {
    // The header add and the u32 narrowing both need the bound the
    // AIL_decompress_ASI twin enforces at its call site; do it here so
    // neither copy can wrap into an undersized malloc (safe builds panic,
    // ReleaseFast wraps) or truncate `outsize`.
    if (payload_len > std.math.maxInt(u32) - 44 or @as(u64, @intCast(payload_len)) + 44 > openmiles.max_file_load_bytes) {
        openmiles.setLastError("Cannot allocate the output buffer");
        return null;
    }
    const total = payload_len + 44;
    const buf: [*]u8 = @ptrCast(std.c.malloc(total) orelse {
        openmiles.setLastError("Cannot allocate the output buffer");
        return null;
    });
    if (!openmiles.writePcmWavHeaderIfValid(buf[0..total], channels, rate, 16, payload_len)) {
        _ = std.c.free(buf);
        openmiles.setLastError("Cannot allocate the output buffer");
        return null;
    }
    outdata.* = buf;
    outsize.* = @intCast(total);
    return buf;
}

/// Allocates a buffer the caller frees with AIL_mem_free_lock.
pub fn AIL_compress_ADPCM(info: *const AILSOUNDINFO, outdata: **anyopaque, outsize: *u32) callconv(.winapi) i32 {
    openmiles.clearLastError();
    if (info.data_ptr == null or info.data_len == 0) {
        openmiles.setLastError("AIL_compress_ADPCM: source has no PCM data");
        return 0;
    }
    // data_len bounds the source reads and the 16-bit promotion allocation;
    // refuse past the file-load bound like every caller-sized image (see
    // AIL_set_3D_sample_info).
    if (@as(u64, info.data_len) > openmiles.max_file_load_bytes) {
        openmiles.setLastError("AIL_compress_ADPCM: source exceeds the size limit");
        return 0;
    }
    // SDK (mssadpcm.cpp): source must be PCM, 8- or 16-bit, mono or stereo.
    if (info.format != 1) {
        openmiles.setLastError("AIL_compress_ADPCM: data is already compressed");
        return 0;
    }
    if ((info.bits != 8 and info.bits != 16) or (info.channels != 1 and info.channels != 2)) {
        openmiles.setLastErrorFmt("AIL_compress_ADPCM: unsupported source format ({d} bits, {d} channels)", .{ info.bits, info.channels });
        return 0;
    }
    const channels: u16 = @intCast(info.channels);
    const bytes_per_sample: usize = if (info.bits == 8) 1 else 2;
    const total_per_ch: usize = @as(usize, info.data_len) / (bytes_per_sample * @as(usize, channels));
    // Under one frame: nothing to encode, and a header-only image returned as
    // success would decode as silence.
    if (total_per_ch == 0) {
        openmiles.setLastError("AIL_compress_ADPCM: source holds less than one sample frame");
        return 0;
    }
    // The encoder works on 16-bit samples; promote 8-bit unsigned PCM (128 = 0).
    var pcm16_owned: ?[]i16 = null;
    defer if (pcm16_owned) |p| openmiles.global_allocator.*.free(p);
    const pcm: [*]const i16 = blk: {
        if (info.bits == 8) {
            const u8data: [*]const u8 = @ptrCast(info.data_ptr.?);
            const n: usize = info.data_len;
            const tmp = openmiles.global_allocator.*.alloc(i16, n) catch {
                openmiles.setLastErrorFmt("AIL_compress_ADPCM: cannot allocate {d} bytes for the 16-bit source", .{n * 2});
                return 0;
            };
            for (0..n) |i| tmp[i] = (@as(i16, u8data[i]) - 128) << 8;
            pcm16_owned = tmp;
            break :blk tmp.ptr;
        }
        // 16-bit LE PCM from a caller buffer: copy out (see copyLePcm16Owned).
        const tmp16 = openmiles.copyLePcm16Owned(openmiles.global_allocator.*, info.data_ptr.?, @as(usize, info.data_len) / 2, openmiles.max_file_load_bytes) orelse {
            openmiles.setLastError("AIL_compress_ADPCM: cannot allocate the 16-bit source copy");
            return 0;
        };
        pcm16_owned = tmp16;
        break :blk tmp16.ptr;
    };
    const wav = openmiles.buildAdpcmWav(openmiles.global_allocator.*, pcm, total_per_ch, channels, info.rate) catch |err| {
        log("AIL_compress_ADPCM({d} bytes, {d} ch, rate {d}): cannot encode ({any})\n", .{ info.data_len, channels, info.rate, err });
        openmiles.setLastError("AIL_compress_ADPCM: cannot encode the PCM source");
        return 0;
    };
    defer openmiles.global_allocator.*.free(wav);
    const out_ptr: [*]u8 = @ptrCast(std.c.malloc(wav.len) orelse {
        openmiles.setLastError("Cannot allocate the output buffer");
        return 0;
    });
    @memcpy(out_ptr[0..wav.len], wav);
    outdata.* = out_ptr;
    outsize.* = @intCast(wav.len);
    return 1;
}
/// AIL_decompress_ADPCM(AILSOUNDINFO const *info, void **outdata, U32 *outsize)
/// Decodes the ADPCM image described by `info` to a 16-bit PCM WAV. Allocates
/// `outdata` (free with AIL_mem_free_lock) and sets `outsize`. Returns 1 on success.
pub fn AIL_decompress_ADPCM(info: *const AILSOUNDINFO, outdata: **anyopaque, outsize: *u32) callconv(.winapi) i32 {
    openmiles.clearLastError();
    // SDK (miscutil.cpp): info->data_ptr is RAW IMA ADPCM block data (as
    // AIL_WAV_info reports it), not a WAV image. Validate as the SDK: data,
    // samples, and an IMA ADPCM 4-bit source.
    if (info.data_ptr == null or info.data_len == 0 or info.samples == 0) {
        openmiles.setLastError("AIL_decompress_ADPCM: source has no ADPCM data");
        return 0;
    }
    if (info.format != 0x0011 or info.bits != 4) {
        openmiles.setLastError("AIL_decompress_ADPCM: data is not IMA compressed");
        return 0;
    }
    // Both lengths come from an untrusted header (AIL_WAV_info): data_len
    // bounds the slice, samples the zero-extended output allocation; neither
    // may pass the file-load bound.
    if (@as(u64, info.data_len) > openmiles.max_file_load_bytes or @as(u64, info.samples) * 2 * 2 > openmiles.max_file_load_bytes) {
        openmiles.setLastError("AIL_decompress_ADPCM: declared size exceeds the size limit");
        return 0;
    }
    const adpcm: []const u8 = @as([*]const u8, @ptrCast(@alignCast(info.data_ptr.?)))[0..info.data_len];
    // Reconstruct an IMA ADPCM WAV around the raw blocks so the decoder can read
    // it (block_size/channels/rate come from the AILSOUNDINFO).
    const src_channels: u16 = @intCast(@max(1, @min(2, info.channels)));
    const block_size: u32 = if (info.block_size > 4 * @as(u32, src_channels)) info.block_size else 512;
    const adpcm_wav = openmiles.wrapAdpcmInWav(openmiles.global_allocator.*, adpcm, block_size, src_channels, info.rate, info.samples) catch |err| {
        log("AIL_decompress_ADPCM: wrapping {d} ADPCM blocks failed ({any})\n", .{ info.data_len, err });
        openmiles.setLastError("Failed to wrap ADPCM image for decoding");
        return 0;
    };
    defer openmiles.global_allocator.*.free(adpcm_wav);
    const pcm = openmiles.decodeWavToPcm(openmiles.global_allocator.*, adpcm_wav) catch |err| {
        switch (err) {
            error.DecoderInitFailed => openmiles.setLastError("Failed to open ADPCM image for decoding"),
            error.DecodeFailed => openmiles.setLastError("ADPCM decode failed mid-stream"),
            error.EmptyResult => openmiles.setLastError("AIL_decompress_ADPCM: the image decoded to no audio"),
            error.OutOfMemory => openmiles.setLastError("AIL_decompress_ADPCM: out of memory while decoding"),
        }
        return 0;
    };
    defer openmiles.global_allocator.*.free(pcm.samples);
    const channels = pcm.channels;
    const rate = pcm.rate;
    const decoded: []const u8 = std.mem.sliceAsBytes(pcm.samples);

    // SDK (miscutil.cpp): output is exactly info->samples frames
    // (size = samples*channels*16/8). IMA block padding can add up to spb-1
    // frames in the final block, so clamp to the declared count to match MSS
    // byte-for-byte. A short decode is zero-extended to that size (MSS leaves
    // the tail uninitialized; we write deterministic silence).
    // Never zero-extend past the decoded frames: info->samples is
    // header-controlled (wrapAdpcmInWav already refused a count the blocks
    // cannot hold), so a larger claim could only size an allocation the
    // data cannot fill.
    const target_bytes: usize = @min(@as(usize, @intCast(@min(@as(u64, info.samples) *| @as(u64, channels) *| 2, std.math.maxInt(usize)))), decoded.len);
    const kept = @min(decoded.len, target_bytes);
    var resized: ?[]u8 = null;
    defer if (resized) |r| openmiles.global_allocator.*.free(r);
    if (kept != target_bytes) {
        // Without the zero-extension the output silently falls short of
        // info->samples, so its allocation failure fails the call.
        resized = openmiles.global_allocator.*.alloc(u8, target_bytes) catch {
            log("AIL_decompress_ADPCM: cannot zero-extend to {d} bytes (short by {d})\n", .{ target_bytes, target_bytes - kept });
            openmiles.setLastError("AIL_decompress_ADPCM: cannot allocate the zero-extended output");
            return 0;
        };
        @memcpy(resized.?[0..kept], decoded[0..kept]);
        @memset(resized.?[kept..], 0);
    }
    const out_pcm: []const u8 = resized orelse decoded[0..kept];

    // Header + payload land directly in the caller's malloc'd buffer:
    // wrap, decode, re-wrap, and adopt previously held two extra payloads.
    const buf = mallocPcmWavOut(out_pcm.len, @intCast(channels), rate, outdata, outsize) orelse {
        log("AIL_decompress_ADPCM({d} bytes, {d} ch, rate {d}): cannot build the output WAV\n", .{ out_pcm.len, channels, rate });
        openmiles.setLastError("AIL_decompress_ADPCM: cannot build the output WAV");
        return 0;
    };
    @memcpy(buf[44..][0..out_pcm.len], out_pcm);
    return 1;
}
pub fn AIL_waveOutClose(driver_opt: ?*DigitalDriver) callconv(.winapi) void {
    const driver = driver_opt orelse return;
    openmiles.closeDigitalDriver(driver);
}
