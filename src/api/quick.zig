//! Quick C ABI: the one-call startup/load/play shorthand over the digital and MIDI drivers.

const std = @import("std");
const openmiles = @import("openmiles");
const log = openmiles.log;

const DigitalDriver = openmiles.DigitalDriver;
const Sample = openmiles.Sample;

pub fn AIL_quick_startup(use_dig: i32, use_midi: i32, rate: u32, bits: i32, channels: i32) callconv(.winapi) void {
    log("AIL_quick_startup(use_dig={d}, use_midi={d}, rate={d}, bits={d}, channels={d})\n", .{ use_dig, use_midi, rate, bits, channels });
    // Create the startup provider so plugins can register via
    // RIB_provider_library_handle(); Quick API users may skip AIL_startup.
    openmiles.startup();
    // A failed device open must not read as success, and a second open must
    // not erase the first's last-error text: open*Driver clears and sets the
    // shared buffer. Each arm is checked before the next runs its clear, and
    // the final restatement names whichever arm failed last in this call.
    if (use_dig != 0 and openmiles.openDigitalDriver(rate, bits, channels) == null) {
        log("AIL_quick_startup: the digital driver did not open\n", .{});
        if (use_midi == 0) return;
        openmiles.setLastError("Failed to initialize digital driver");
    }
    if (use_midi != 0 and openmiles.openMidiDriver() == null) {
        log("AIL_quick_startup: the MIDI driver did not open\n", .{});
        openmiles.setLastError("Failed to initialize MIDI driver");
    }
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
// releases the partial sample.
fn loadQuickSample(d: *DigitalDriver, filename: [*:0]const u8) ?*Sample {
    const bounded_name = openmiles.boundedCString(filename, std.fs.max_path_bytes) orelse {
        openmiles.setLastError("AIL_quick_load: file name has no terminator within the path limit");
        return null;
    };
    const s = newQuickSample(d, "Failed to allocate sample for quick load") orelse return null;
    if (openmiles.currentFileCallbacks() != null) {
        if (openmiles.fileCallbackReadAll(d.allocator, filename)) |b| {
            // loadFromOwnedMemory frees `b` on failure; success owns it.
            s.loadFromOwnedMemory(b) catch |err| {
                log("AIL_quick_load: decoding '{s}' failed ({any})\n", .{ bounded_name, err });
                openmiles.setLastErrorFmt("AIL_quick_load: cannot decode '{s}' ({any})", .{ bounded_name, err });
                s.deinit();
                return null;
            };
            return s;
        } else |err| {
            // The app replaced the filesystem: a read it cannot serve fails the
            // load rather than falling through to an unrelated same-named file
            // on disk.
            log("AIL_quick_load: callback read of '{s}' failed ({any})\n", .{ bounded_name, err });
            openmiles.setLastErrorFmt("AIL_quick_load: callback cannot read '{s}' ({any})", .{ bounded_name, err });
            s.deinit();
            return null;
        }
    }
    s.loadFromFile(bounded_name) catch |err| {
        log("AIL_quick_load: reading '{s}' failed ({any})\n", .{ bounded_name, err });
        openmiles.setLastErrorFmt("AIL_quick_load: cannot read '{s}' ({any})", .{ bounded_name, err });
        s.deinit();
        return null;
    };
    return s;
}
pub fn AIL_quick_load(filename: [*:0]const u8) callconv(.winapi) ?*Sample {
    const bounded_name = openmiles.boundedCString(filename, std.fs.max_path_bytes) orelse {
        openmiles.setLastError("AIL_quick_load: file name has no terminator within the path limit");
        return null;
    };
    log("AIL_quick_load(filename={s})\n", .{bounded_name});
    openmiles.clearLastError();
    const d = openmiles.lastDigitalDriver() orelse {
        openmiles.setLastError("AIL_quick_load: no digital driver is open");
        return null;
    };
    return loadQuickSample(d, filename);
}
pub fn AIL_quick_load_mem(data: *anyopaque, size: u32) callconv(.winapi) ?*Sample {
    log("AIL_quick_load_mem(data={*}, size={d})\n", .{ data, size });
    openmiles.clearLastError();
    const d = openmiles.lastDigitalDriver() orelse {
        openmiles.setLastError("AIL_quick_load_mem: no digital driver is open");
        return null;
    };
    const s = newQuickSample(d, "Failed to allocate sample for quick load") orelse return null;
    // The handle owns a copy of its image: a quick sample is played, copied
    // and unloaded independently of the caller's buffer, which the app may
    // reuse, and AIL_quick_copy needs an image to duplicate.
    if (size == 0) {
        // No length given: fall back to header/bounded detection, which has
        // no image to copy from.
        s.load(data, -1) catch |err| {
            log("AIL_quick_load_mem: decoding {d} bytes failed ({any})\n", .{ size, err });
            openmiles.setLastErrorFmt("AIL_quick_load_mem: cannot decode {d} bytes ({any})", .{ size, err });
            s.deinit();
            return null;
        };
    } else if (@as(u64, size) > openmiles.max_file_load_bytes) {
        // Past the file-load bound: copying `size` bytes would own up to
        // 4 GiB from an image of unknown extent. Refuse like an over-cap load.
        log("AIL_quick_load_mem: refusing {d} bytes, past the {d}-byte image cap\n", .{ size, openmiles.max_file_load_bytes });
        openmiles.setLastErrorFmt("AIL_quick_load_mem: {d} bytes exceeds the size limit", .{size});
        s.deinit();
        return null;
    } else {
        const raw: [*]const u8 = @ptrCast(@alignCast(data));
        const bytes = raw[0..size];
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
// AIL_quick_load_mem plus a filename format hint; the loader detects the
// format from the data, so the name is advisory.
pub fn AIL_quick_load_named_mem(data: ?*anyopaque, filename: ?[*:0]const u8, size: u32) callconv(.winapi) ?*Sample {
    openmiles.clearLastError();
    const d = data orelse {
        openmiles.setLastError("AIL_quick_load_named_mem: data is null");
        return null;
    };
    if (filename) |f| {
        log("AIL_quick_load_named_mem(data={*}, filename={s}, size={d})\n", .{ d, openmiles.boundedCString(f, std.fs.max_path_bytes) orelse "<unterminated>", size });
    } else {
        log("AIL_quick_load_named_mem(data={*}, filename=null, size={d})\n", .{ d, size });
    }
    return AIL_quick_load_mem(d, size);
}
pub fn AIL_quick_copy(s_opt: ?*Sample) callconv(.winapi) ?*Sample {
    openmiles.clearLastError();
    const s = s_opt orelse {
        openmiles.setLastError("AIL_quick_copy: sample is null");
        return null;
    };
    log("AIL_quick_copy(s={*})\n", .{s});
    const d = openmiles.lastDigitalDriver() orelse {
        openmiles.setLastError("AIL_quick_copy: no digital driver is open");
        return null;
    };
    const new_s = newQuickSample(d, "Failed to allocate sample for quick copy") orelse return null;
    const buf = s.owned_buffer orelse {
        // A sample with no owned image (a bounded streaming mount, or one
        // loaded from a bare pointer) has nothing to duplicate; an empty
        // handle would report success and play silence.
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
    // SDK: S32, 0 on a null/invalid handle, non-zero once playing. A loaded
    // quick-audio sample always starts here, so report 1.
    const s = s_opt orelse return 0;
    log("AIL_quick_play(s={*}, loop_count={d})\n", .{ s, loop_count });
    // A repeat quick_play of a voice already playing is the same logical
    // play Sample.start no-ops on; re-seeding the loop count there would
    // replay passes already elapsed. A paused or idle voice still takes
    // the new count, as a fresh play does. (AIL_set_sample_loop_count
    // keeps its mid-play reset: the setter, not the play, is its operation.)
    if (!(s.is_started.load(.acquire) and !s.is_paused.load(.acquire))) {
        s.setLoopCount(loop_count);
    }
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
    // A never-played sample is SMP_DONE but QSTAT_LOADED; QSTAT_DONE only
    // after it has played and finished.
    const st: i32 = switch (s.status()) {
        .playing, .playing_but_released => @backingInt(openmiles.QuickStatus.playing),
        .done => if (s.has_played.load(.acquire)) @backingInt(openmiles.QuickStatus.done) else @backingInt(openmiles.QuickStatus.loaded),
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
// 6.2 and later (6.5h, 7.0k): F32 volume/extravol on the 0.0..1.0 scale. See
// the version split at the export table in src/main.zig.
pub fn AIL_quick_set_volume_f32(s_opt: ?*Sample, volume: f32, extravol: f32) callconv(.winapi) void {
    const s = s_opt orelse return;
    log("AIL_quick_set_volume_f32(s={*}, volume={d}, extravol={d})\n", .{ s, volume, extravol });
    // NaN fails safe (silence), as in the other volume entry points:
    // clamp() maps NaN to the upper bound, i.e. full volume.
    const v = openmiles.clampUnitOr(volume, 0.0) *
        openmiles.clampUnitOr(extravol, 0.0);
    s.setVolume(openmiles.unitToMidi127(v));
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
    // Real MSS AIL_quick_halt calls AIL_end_sample (stop + mark done) and
    // clears the HAUDIO's handle reference; it does NOT free the sample, so
    // later AIL_quick_* calls on the handle (reload/replay) stay valid.
    s.end();
}
// SDK (mss.h): AIL_quick_set_reverb(HAUDIO, F32 reverb_level,
// F32 reverb_reflect_time, F32 reverb_decay_time), no "room_type". Mapped onto
// the engine's setReverb(decay, wet level, delay).
pub fn AIL_quick_set_reverb(s_opt: ?*Sample, reverb_level: f32, reverb_reflect_time: f32, reverb_decay_time: f32) callconv(.winapi) void {
    const s = s_opt orelse return;
    s.setReverb(reverb_decay_time, reverb_level, reverb_reflect_time);
}
pub fn AIL_quick_load_and_play(filename: [*:0]const u8, loop_count: i32, start_paused: i32) callconv(.winapi) ?*Sample {
    openmiles.clearLastError();
    const d = openmiles.lastDigitalDriver() orelse {
        openmiles.setLastError("AIL_quick_load_and_play: no digital driver is open");
        return null;
    };
    const s = loadQuickSample(d, filename) orelse return null;
    s.setLoopCount(loop_count);
    if (start_paused == 0) s.start();
    return s;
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
// MSS 3.x form, @8 (digital + MIDI driver handles, no DLS slot). Exported as
// _AIL_quick_handles@8 for v3 only.
pub fn AIL_quick_handles_v3(dig_ptr: ?*?*DigitalDriver, midi_ptr: ?*?*openmiles.MidiDriver) callconv(.winapi) void {
    if (dig_ptr) |p| p.* = openmiles.lastDigitalDriver();
    if (midi_ptr) |p| p.* = openmiles.lastMidiDriver();
}
