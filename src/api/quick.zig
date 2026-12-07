const std = @import("std");
const openmiles = @import("openmiles");
const log = openmiles.log;

const DigitalDriver = openmiles.DigitalDriver;
const Sample = openmiles.Sample;

pub fn AIL_quick_startup(use_dig: i32, use_midi: i32, rate: u32, bits: i32, channels: i32) callconv(.winapi) void {
    log("AIL_quick_startup(use_dig={d}, use_midi={d}, rate={d}, bits={d}, channels={d})\n", .{ use_dig, use_midi, rate, bits, channels });
    // Ensure the startup provider exists so plugins can call RIB_provider_library_handle()
    // to register themselves (AIL_startup is not always called when using the Quick API).
    openmiles.startup();
    if (use_dig != 0) _ = openmiles.openDigitalDriver(rate, bits, channels);
    if (use_midi != 0) _ = openmiles.openMidiDriver();
}
pub fn AIL_quick_shutdown() callconv(.winapi) void {
    log("AIL_quick_shutdown()\n", .{});
    openmiles.closeAllDrivers();
}
// The handle every quick entry starts from. `what` names the caller in the
// last-error text, so an allocation failure says which entry ran.
fn newQuickSample(d: *DigitalDriver, what: []const u8) ?*Sample {
    return openmiles.Sample.init(d) catch |err| {
        log("newQuickSample({s}, driver={*}): Sample.init failed ({any})\n", .{ what, d, err });
        openmiles.setLastError(what);
        return null;
    };
}

// Read `filename` into a fresh quick sample: through the app's VFS callbacks
// when it installed any, off disk otherwise. A failure sets the last error and
// releases the partial sample, so every caller gets the same outcome.
fn loadQuickSample(d: *DigitalDriver, filename: [*:0]const u8) ?*Sample {
    const s = newQuickSample(d, "Failed to allocate sample for quick load") orelse return null;
    if (openmiles.currentFileCallbacks() != null) {
        if (openmiles.fileCallbackReadAll(d.allocator, filename)) |b| {
            s.loadFromOwnedMemory(b) catch |err| {
                d.allocator.free(b);
                log("AIL_quick_load: decoding '{s}' failed ({any})\n", .{ filename, err });
                openmiles.setLastErrorFmt("AIL_quick_load: cannot decode '{s}' ({any})", .{ filename, err });
                s.deinit();
                return null;
            };
            return s;
        } else |err| {
            // The app replaced the filesystem, so a read it could not serve is a
            // failed load, not a hint to read a different file off disk: falling
            // through loaded an unrelated same-named file, or reported a disk
            // failure for an asset the VFS never had.
            log("AIL_quick_load: callback read of '{s}' failed ({any})\n", .{ filename, err });
            openmiles.setLastErrorFmt("AIL_quick_load: callback cannot read '{s}' ({any})", .{ filename, err });
            s.deinit();
            return null;
        }
    }
    s.loadFromFile(std.mem.span(filename)) catch |err| {
        log("AIL_quick_load: reading '{s}' failed ({any})\n", .{ filename, err });
        openmiles.setLastErrorFmt("AIL_quick_load: cannot read '{s}' ({any})", .{ filename, err });
        s.deinit();
        return null;
    };
    return s;
}
pub fn AIL_quick_load(filename: [*:0]const u8) callconv(.winapi) ?*Sample {
    log("AIL_quick_load(filename={s})\n", .{filename});
    openmiles.clearLastError();
    const d = openmiles.lastDigitalDriver() orelse return null;
    return loadQuickSample(d, filename);
}
pub fn AIL_quick_load_mem(data: *anyopaque, size: u32) callconv(.winapi) ?*Sample {
    log("AIL_quick_load_mem(data={*}, size={d})\n", .{ data, size });
    openmiles.clearLastError();
    const d = openmiles.lastDigitalDriver() orelse return null;
    const s = newQuickSample(d, "Failed to allocate sample for quick load") orelse return null;
    // The handle owns its image. A quick sample is a self-contained asset
    // the game plays, copies, and unloads independently of the buffer it
    // passed in: borrowing the caller's memory left AIL_quick_copy with
    // nothing to duplicate (it returned a handle holding no audio at all)
    // and left the sample reading memory the app was free to reuse.
    if (size == 0) {
        // No length given: fall back to header/bounded detection, which has
        // no image to copy from.
        s.load(data, -1) catch |err| {
            log("AIL_quick_load_mem: decoding {d} bytes failed ({any})\n", .{ size, err });
            openmiles.setLastErrorFmt("AIL_quick_load_mem: cannot decode {d} bytes ({any})", .{ size, err });
            s.deinit();
            return null;
        };
    } else {
        const raw: [*]const u8 = @ptrCast(@alignCast(data));
        const bytes = raw[0..@min(size, @as(u32, std.math.maxInt(i32)))];
        s.loadFromMemory(bytes, true) catch |err| {
            log("AIL_quick_load_mem: decoding {d} bytes failed ({any})\n", .{ bytes.len, err });
            openmiles.setLastErrorFmt("AIL_quick_load_mem: cannot decode {d} bytes ({any})", .{ bytes.len, err });
            s.deinit();
            return null;
        };
    }
    return s;
}
// AIL_quick_load_named_mem(void const *mem, char const *filename, U32 size) -> HAUDIO
// Like AIL_quick_load_mem, but the filename supplies a format hint. Our loader
// auto-detects the format from the data, so the name is advisory only.
pub fn AIL_quick_load_named_mem(data: ?*anyopaque, filename: ?[*:0]const u8, size: u32) callconv(.winapi) ?*Sample {
    const d = data orelse return null;
    if (filename) |f| {
        log("AIL_quick_load_named_mem(data={*}, filename={s}, size={d})\n", .{ d, f, size });
    } else {
        log("AIL_quick_load_named_mem(data={*}, filename=null, size={d})\n", .{ d, size });
    }
    return AIL_quick_load_mem(d, size);
}
pub fn AIL_quick_copy(s_opt: ?*Sample) callconv(.winapi) ?*Sample {
    const s = s_opt orelse return null;
    log("AIL_quick_copy(s={*})\n", .{s});
    openmiles.clearLastError();
    const d = openmiles.lastDigitalDriver() orelse return null;
    const new_s = newQuickSample(d, "Failed to allocate sample for quick copy") orelse return null;
    const buf = s.owned_buffer orelse {
        // A sample with no owned image (a bounded streaming mount, or one
        // loaded from a bare pointer) has nothing to duplicate. Handing back
        // an empty handle instead reported success and the copy then played
        // silence forever, with no way for the caller to tell.
        openmiles.setLastError("Cannot copy a sample that holds no image");
        new_s.deinit();
        return null;
    };
    new_s.loadFromMemory(buf, true) catch |err| {
        log("AIL_quick_copy: decoding {d} bytes failed ({any})\n", .{ buf.len, err });
        openmiles.setLastErrorFmt("AIL_quick_copy: cannot copy {d} bytes ({any})", .{ buf.len, err });
        new_s.deinit();
        return null;
    };
    return new_s;
}
pub fn AIL_quick_unload(s_opt: ?*Sample) callconv(.winapi) void {
    const s = s_opt orelse return;
    log("AIL_quick_unload(s={*})\n", .{s});
    s.deinit();
}
pub fn AIL_quick_play(s_opt: ?*Sample, loop_count: i32) callconv(.winapi) i32 {
    // SDK: S32 result — 0 on a null/invalid handle, non-zero once the sample is
    // playing. A loaded quick-audio sample always starts here, so report 1.
    const s = s_opt orelse return 0;
    log("AIL_quick_play(s={*}, loop_count={d})\n", .{ s, loop_count });
    s.setLoopCount(loop_count);
    s.start();
    return 1;
}
pub fn AIL_quick_stop(s_opt: ?*Sample) callconv(.winapi) void {
    const s = s_opt orelse return;
    log("AIL_quick_stop(s={*})\n", .{s});
    s.stop();
}
pub fn AIL_quick_status(s_opt: ?*Sample) callconv(.winapi) i32 {
    const s = s_opt orelse return 0;
    // The Quick API uses its own QSTAT_* enum (DONE=1, LOADED=2, PLAYING=3),
    // NOT the SMP_* sample-status bitmask (FREE=1/DONE=2/PLAYING=4/STOPPED=8).
    // A loaded-but-never-played sample is SMP_DONE at the sample level, but the
    // Quick API reports it as QSTAT_LOADED; only after it has actually played and
    // finished is it QSTAT_DONE.
    const st: i32 = switch (s.status()) {
        .playing, .playing_but_released => @backingInt(openmiles.QuickStatus.playing),
        .done => if (s.has_played) @backingInt(openmiles.QuickStatus.done) else @backingInt(openmiles.QuickStatus.loaded),
        .free, .stopped => @backingInt(openmiles.QuickStatus.loaded),
    };
    return st;
}
// v3 through 6.1: S32 volume/extravol on the legacy 0..127 scale.
pub fn AIL_quick_set_volume(s_opt: ?*Sample, volume: i32, extravol: i32) callconv(.winapi) void {
    const s = s_opt orelse return;
    log("AIL_quick_set_volume(s={*}, volume={d}, extravol={d})\n", .{ s, volume, extravol });
    // MSS scales the primary 0..127 volume by the secondary 0..127 extravol.
    const ev = std.math.clamp(extravol, 0, 127);
    const scaled: i32 = @intCast(@divTrunc(@as(i64, std.math.clamp(volume, 0, 127)) * ev, 127));
    s.setVolume(scaled);
}
// 6.2 and later (6.5h, 7.0k): the float API uses F32 volume/extravol on the
// 0.0..1.0 scale. See the version split at the export table in src/main.zig.
pub fn AIL_quick_set_volume_f32(s_opt: ?*Sample, volume: f32, extravol: f32) callconv(.winapi) void {
    const s = s_opt orelse return;
    log("AIL_quick_set_volume_f32(s={*}, volume={d}, extravol={d})\n", .{ s, volume, extravol });
    // NaN fails safe (silence): clamp() maps NaN to the upper bound, so a
    // garbage float would otherwise come out at full volume, as the other
    // volume entry points already avoid.
    const v = (if (std.math.isNan(volume)) 0.0 else std.math.clamp(volume, 0.0, 1.0)) *
        (if (std.math.isNan(extravol)) 0.0 else std.math.clamp(extravol, 0.0, 1.0));
    s.setVolume(@intFromFloat(v * 127.0));
}
pub fn AIL_quick_set_speed(s_opt: ?*Sample, rate: i32) callconv(.winapi) void {
    const s = s_opt orelse return;
    log("AIL_quick_set_speed(s={*}, rate={d})\n", .{ s, rate });
    s.setPlaybackRate(rate);
}
pub fn AIL_quick_ms_length(s_opt: ?*Sample) callconv(.winapi) i32 {
    const s = s_opt orelse return 0;
    return s.getMsPosition().total;
}
pub fn AIL_quick_ms_position(s_opt: ?*Sample) callconv(.winapi) i32 {
    const s = s_opt orelse return 0;
    return s.getMsPosition().current;
}
pub fn AIL_quick_set_ms_position(s_opt: ?*Sample, ms: i32) callconv(.winapi) void {
    const s = s_opt orelse return;
    log("AIL_quick_set_ms_position(s={*}, ms={d})\n", .{ s, ms });
    s.setMsPosition(ms);
}
pub fn AIL_quick_halt(s_opt: ?*Sample) callconv(.winapi) void {
    const s = s_opt orelse return;
    log("AIL_quick_halt(s={*})\n", .{s});
    // Real MSS AIL_quick_halt calls AIL_end_sample (stop + mark done) and then
    // clears the HAUDIO's handle reference — it does NOT free the sample. The
    // backing handle stays valid so the title can reload/replay it. Freeing
    // here would dangle every later AIL_quick_* call on the same handle.
    s.end();
}
// SDK (mss.h): AIL_quick_set_reverb(HAUDIO, F32 reverb_level,
// F32 reverb_reflect_time, F32 reverb_decay_time) -- no "room_type". The engine's
// setReverb takes (decay, wet level, delay), so map accordingly.
pub fn AIL_quick_set_reverb(s_opt: ?*Sample, reverb_level: f32, reverb_reflect_time: f32, reverb_decay_time: f32) callconv(.winapi) void {
    const s = s_opt orelse return;
    s.setReverb(reverb_decay_time, reverb_level, reverb_reflect_time);
}
pub fn AIL_quick_load_and_play(filename: [*:0]const u8, loop_count: i32, start_paused: i32) callconv(.winapi) ?*Sample {
    openmiles.clearLastError();
    if (openmiles.lastDigitalDriver()) |d| {
        const s = openmiles.Sample.init(d) catch |err| {
            log("AIL_quick_load_and_play('{s}'): Sample.init failed ({any})\n", .{ filename, err });
            openmiles.setLastError("Failed to allocate sample for quick load and play");
            return null;
        };
        var load_err: ?anyerror = null;
        loaded: {
            if (openmiles.currentFileCallbacks() != null) {
                if (openmiles.fileCallbackReadAll(d.allocator, filename)) |b| {
                    s.loadFromOwnedMemory(b) catch |err| {
                        d.allocator.free(b);
                        load_err = err;
                        break :loaded;
                    };
                    s.setLoopCount(loop_count);
                    if (start_paused == 0) s.start();
                    return s;
                } else |err| {
                    // As in AIL_quick_load: a VFS the app installed is the
                    // filesystem, so a read it could not serve fails the load
                    // rather than reaching for a same-named file on disk.
                    log("AIL_quick_load_and_play: callback read failed ({any})\n", .{err});
                    load_err = err;
                    break :loaded;
                }
            }
            s.loadFromFile(std.mem.span(filename)) catch |err| {
                load_err = err;
                break :loaded;
            };
            s.setLoopCount(loop_count);
            if (start_paused == 0) s.start();
            return s;
        }
        if (load_err) |err| {
            log("AIL_quick_load_and_play: loading '{s}' failed ({any})\n", .{ filename, err });
            openmiles.setLastErrorFmt("AIL_quick_load_and_play: cannot load '{s}' ({any})", .{ filename, err });
        } else {
            openmiles.setLastError("Failed to load quick sample file");
        }
        s.deinit();
        return null;
    }
    return null;
}
pub fn AIL_quick_type(s_opt: ?*Sample) callconv(.winapi) i32 {
    if (s_opt == null) return 0;
    return 1; // AILFMT_PCM
}
pub fn AIL_quick_handles(quick_ptr: ?*?*Sample, dig_ptr: ?*?*DigitalDriver, midi_ptr: ?*?*openmiles.MidiDriver) callconv(.winapi) void {
    if (quick_ptr) |p| p.* = null;
    if (dig_ptr) |p| p.* = openmiles.lastDigitalDriver();
    if (midi_ptr) |p| p.* = openmiles.lastMidiDriver();
}
// MSS 3.x form: 2 args @8 (digital + MIDI driver handles, no DLS slot).
// Exported as _AIL_quick_handles@8 for v3 only.
pub fn AIL_quick_handles_v3(dig_ptr: ?*?*DigitalDriver, midi_ptr: ?*?*openmiles.MidiDriver) callconv(.winapi) void {
    if (dig_ptr) |p| p.* = openmiles.lastDigitalDriver();
    if (midi_ptr) |p| p.* = openmiles.lastMidiDriver();
}
