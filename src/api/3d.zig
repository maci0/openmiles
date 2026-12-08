//! 3D-sample C ABI (pre-v7 MSS): provider enumeration, sample handles, listener state.

const std = @import("std");
const openmiles = @import("openmiles");
const log = openmiles.log;
const DigitalDriver = openmiles.DigitalDriver;
const Provider = openmiles.Provider;

pub fn AIL_enumerate_3D_providers(next: *?*anyopaque, handle: *?*Provider, name: *[*:0]const u8) callconv(.winapi) i32 {
    log("AIL_enumerate_3D_providers(next={*}, handle={*}, name={*})\n", .{ next, handle, name });
    const idx: usize = if (next.*) |v| @intFromPtr(v) else 0;
    if (idx == 0 and openmiles.startupProvider() != null) {
        handle.* = openmiles.startupProvider();
        name.* = "OpenMiles Software 3D";
        next.* = @ptrFromInt(1);
        return 1;
    }
    next.* = null;
    handle.* = null;
    return 0;
}
pub fn AIL_allocate_3D_sample_handle(driver_opt: ?*DigitalDriver) callconv(.winapi) ?*anyopaque {
    const driver = driver_opt orelse return null;
    log("AIL_allocate_3D_sample_handle(driver={*})\n", .{driver});
    const s = openmiles.Sample3D.init(driver) catch |err| {
        log("AIL_allocate_3D_sample_handle(driver={*}): Sample3D.init failed ({any})\n", .{ driver, err });
        openmiles.setLastError("Failed to allocate 3D sample handle");
        return null;
    };
    return @ptrCast(s);
}
pub fn AIL_release_3D_sample_handle(s: ?*anyopaque) callconv(.winapi) void {
    const p = s orelse return;
    log("AIL_release_3D_sample_handle(s={*})\n", .{p});
    const sample: *openmiles.Sample3D = @ptrCast(@alignCast(p));
    sample.deinit();
}
pub fn AIL_set_3D_sample_file(s: ?*anyopaque, data: ?*anyopaque) callconv(.winapi) i32 {
    const p = s orelse return 0;
    const d = data orelse return 0;
    log("AIL_set_3D_sample_file(s={*}, data={*})\n", .{ p, d });
    const sample: *openmiles.Sample3D = @ptrCast(@alignCast(p));
    const raw: [*]const u8 = @ptrCast(@alignCast(d));
    sample.loadFromUnownedPointer(raw) catch |err| {
        log("AIL_set_3D_sample_file(s={*}): cannot decode the image at {*} ({any})\n", .{ p, d, err });
        openmiles.setLastError("AIL_set_3D_sample_file: cannot decode the image");
        return 0;
    };
    return 1;
}
// MSS uses the same function for both listener and sample positioning; the obj handle determines which.
pub fn AIL_set_3D_position(obj: ?*anyopaque, x: f32, y: f32, z: f32) callconv(.winapi) void {
    const o = obj orelse return;
    if (openmiles.isKnownDriver(o)) {
        const dig: *DigitalDriver = @ptrCast(@alignCast(o));
        dig.setListenerPosition(x, y, z);
    } else {
        const sample: *openmiles.Sample3D = @ptrCast(@alignCast(o));
        sample.setPosition(x, y, z);
    }
}
pub fn AIL_set_3D_velocity(obj: ?*anyopaque, x: f32, y: f32, z: f32, factor: f32) callconv(.winapi) void {
    const o = obj orelse return;
    if (openmiles.isKnownDriver(o)) {
        const dig: *DigitalDriver = @ptrCast(@alignCast(o));
        dig.setListenerVelocity(x * factor, y * factor, z * factor);
    } else {
        const sample: *openmiles.Sample3D = @ptrCast(@alignCast(o));
        sample.setVelocity(x * factor, y * factor, z * factor);
    }
}
pub fn AIL_set_3D_orientation(obj: ?*anyopaque, fx: f32, fy: f32, fz: f32, ux: f32, uy: f32, uz: f32) callconv(.winapi) void {
    const o = obj orelse return;
    if (openmiles.isKnownDriver(o)) {
        const dig: *DigitalDriver = @ptrCast(@alignCast(o));
        dig.setListenerDirection(fx, fy, fz);
        dig.setListenerWorldUp(ux, uy, uz);
    } else {
        const sample: *openmiles.Sample3D = @ptrCast(@alignCast(o));
        sample.setOrientation(fx, fy, fz, ux, uy, uz);
    }
}
pub fn AIL_set_3D_sample_distances(s: ?*anyopaque, max_dist: f32, min_dist: f32) callconv(.winapi) void {
    const p = s orelse return;
    log("AIL_set_3D_sample_distances(s={*}, max={d}, min={d})\n", .{ p, max_dist, min_dist });
    const sample: *openmiles.Sample3D = @ptrCast(@alignCast(p));
    sample.setMinMaxDistance(min_dist, max_dist);
}
// v5 ABI (4.0 has no 3D sample API): AIL_(set_)3D_sample_distances were
// 5-arg (@20); 5.0m..5.0r add a *_float_distances @20 pair, which no build
// exports (never_export: 5.0b lacks it). Disassembly of 5.0h confirms
// the H3DSAMPLE handle plus four trailing slots (the v6 max/min and two further
// distance-model values whose meaning no available SDK documents). The two
// _distances_v5 variants satisfy the @20 imports, applying the known max/min
// in v6 argument order and ignoring the extra two, so v5 games link and get
// approximately correct distance falloff. The v6+ build exports the 3-arg
// (@12) form above.
pub fn AIL_set_3D_sample_distances_v5(s: ?*anyopaque, max_dist: f32, min_dist: f32, a3: f32, a4: f32) callconv(.winapi) void {
    _ = a3;
    _ = a4;
    AIL_set_3D_sample_distances(s, max_dist, min_dist);
}
pub fn AIL_3D_sample_distances_v5(s: ?*openmiles.Sample3D, max_dist: ?*f32, min_dist: ?*f32, a3: ?*f32, a4: ?*f32) callconv(.winapi) void {
    AIL_3D_sample_distances(s, max_dist, min_dist);
    if (a3) |p| p.* = 0;
    if (a4) |p| p.* = 0;
}
pub fn AIL_set_3D_sample_float_distances_v5(s: ?*anyopaque, max_dist: f32, min_dist: f32, a3: f32, a4: f32) callconv(.winapi) void {
    AIL_set_3D_sample_distances_v5(s, max_dist, min_dist, a3, a4);
}
pub fn AIL_3D_sample_float_distances_v5(s: ?*openmiles.Sample3D, max_dist: ?*f32, min_dist: ?*f32, a3: ?*f32, a4: ?*f32) callconv(.winapi) void {
    AIL_3D_sample_distances_v5(s, max_dist, min_dist, a3, a4);
}
pub fn AIL_set_listener_3D_position(dig_opt: ?*DigitalDriver, x: f32, y: f32, z: f32) callconv(.winapi) void {
    const dig = dig_opt orelse return;
    dig.setListenerPosition(x, y, z);
}
pub fn AIL_set_listener_3D_velocity(dig_opt: ?*DigitalDriver, x: f32, y: f32, z: f32, factor: f32) callconv(.winapi) void {
    const dig = dig_opt orelse return;
    dig.setListenerVelocity(x * factor, y * factor, z * factor);
}
pub fn AIL_set_listener_3D_orientation(dig_opt: ?*DigitalDriver, fx: f32, fy: f32, fz: f32, ux: f32, uy: f32, uz: f32) callconv(.winapi) void {
    const dig = dig_opt orelse return;
    dig.setListenerDirection(fx, fy, fz);
    dig.setListenerWorldUp(ux, uy, uz);
}
pub fn AIL_start_3D_sample(s: ?*anyopaque) callconv(.winapi) void {
    const p = s orelse return;
    const sample: *openmiles.Sample3D = @ptrCast(@alignCast(p));
    sample.start();
}
pub fn AIL_stop_3D_sample(s: ?*anyopaque) callconv(.winapi) void {
    const p = s orelse return;
    const sample: *openmiles.Sample3D = @ptrCast(@alignCast(p));
    sample.pause();
}
pub fn AIL_resume_3D_sample(s: ?*anyopaque) callconv(.winapi) void {
    const p = s orelse return;
    const sample: *openmiles.Sample3D = @ptrCast(@alignCast(p));
    sample.resumePlayback();
}
pub fn AIL_end_3D_sample(s: ?*anyopaque) callconv(.winapi) void {
    const p = s orelse return;
    const sample: *openmiles.Sample3D = @ptrCast(@alignCast(p));
    sample.end();
}
pub fn AIL_3D_sample_status(s: ?*anyopaque) callconv(.winapi) u32 {
    const p = s orelse return 0;
    const sample: *openmiles.Sample3D = @ptrCast(@alignCast(p));
    return @backingInt(sample.status());
}
pub fn AIL_3D_sample_volume(s: ?*anyopaque) callconv(.winapi) i32 {
    const p = s orelse return 0;
    const sample: *openmiles.Sample3D = @ptrCast(@alignCast(p));
    return sample.original_volume;
}
pub fn AIL_set_3D_sample_volume(s: ?*anyopaque, volume: i32) callconv(.winapi) void {
    const p = s orelse return;
    const sample: *openmiles.Sample3D = @ptrCast(@alignCast(p));
    sample.setVolume(volume);
}
pub fn AIL_3D_sample_loop_count(s: ?*anyopaque) callconv(.winapi) i32 {
    const p = s orelse return 0;
    const sample: *openmiles.Sample3D = @ptrCast(@alignCast(p));
    // The SDK field this reads is S->loop_count, the count that decrements during
    // playback, so it reports the remaining plays -- exactly as
    // AIL_sample_loop_count and AIL_stream_loop_count do. Reading our stored
    // original instead froze the value at the count the app set.
    return sample.loops_remaining.load(.acquire);
}
pub fn AIL_set_3D_sample_loop_count(s: ?*anyopaque, count: i32) callconv(.winapi) void {
    const p = s orelse return;
    const sample: *openmiles.Sample3D = @ptrCast(@alignCast(p));
    sample.setLoopCount(count);
}
pub fn AIL_3D_sample_playback_rate(s: ?*anyopaque) callconv(.winapi) i32 {
    const p = s orelse return 0;
    const sample: *openmiles.Sample3D = @ptrCast(@alignCast(p));
    return sample.playbackRate();
}
pub fn AIL_set_3D_sample_playback_rate(s: ?*anyopaque, rate: i32) callconv(.winapi) void {
    const p = s orelse return;
    const sample: *openmiles.Sample3D = @ptrCast(@alignCast(p));
    sample.setPlaybackRate(rate);
}
pub fn AIL_3D_sample_offset(s: ?*anyopaque) callconv(.winapi) u32 {
    const p = s orelse return 0;
    const sample: *openmiles.Sample3D = @ptrCast(@alignCast(p));
    return sample.getOffset();
}
pub fn AIL_set_3D_sample_offset(s: ?*anyopaque, offset: u32) callconv(.winapi) void {
    const p = s orelse return;
    const sample: *openmiles.Sample3D = @ptrCast(@alignCast(p));
    sample.setOffset(offset);
}
pub fn AIL_3D_sample_length(s: ?*anyopaque) callconv(.winapi) u32 {
    const p = s orelse return 0;
    const sample: *openmiles.Sample3D = @ptrCast(@alignCast(p));
    return sample.getLength();
}
pub fn AIL_3D_sample_ms_position(s: ?*anyopaque, total_ms: ?*i32, current_ms: ?*i32) callconv(.winapi) void {
    const p = s orelse return;
    const sample: *openmiles.Sample3D = @ptrCast(@alignCast(p));
    const pos = sample.getMsPosition();
    if (total_ms) |t| t.* = pos.total;
    if (current_ms) |c| c.* = pos.current;
}
pub fn AIL_set_3D_sample_ms_position(s: ?*anyopaque, ms: i32) callconv(.winapi) void {
    const p = s orelse return;
    const sample: *openmiles.Sample3D = @ptrCast(@alignCast(p));
    sample.setMsPosition(ms);
}
pub fn AIL_register_3D_EOS_callback(s: ?*anyopaque, callback: ?*anyopaque) callconv(.winapi) ?*anyopaque {
    const p = s orelse return null;
    const sample: *openmiles.Sample3D = @ptrCast(@alignCast(p));
    return @ptrFromInt(sample.eos_callback.swap(if (callback) |cb| @intFromPtr(cb) else 0, .acq_rel));
}
pub fn AIL_active_3D_sample_count(dig_opt: ?*DigitalDriver) callconv(.winapi) u32 {
    const dig = dig_opt orelse return 0;
    return dig.get3DActiveSampleCount(std.math.maxInt(u32));
}
pub fn AIL_3D_user_data(s: ?*anyopaque, index: i32) callconv(.winapi) u32 {
    const p = s orelse return 0;
    const sample: *openmiles.Sample3D = @ptrCast(@alignCast(p));
    return sample.user_data[openmiles.userDataIndex(index)];
}
pub fn AIL_set_3D_user_data(s: ?*anyopaque, index: i32, value: u32) callconv(.winapi) void {
    const p = s orelse return;
    const sample: *openmiles.Sample3D = @ptrCast(@alignCast(p));
    sample.user_data[openmiles.userDataIndex(index)] = value;
}
pub fn AIL_set_3D_sample_info(s: ?*anyopaque, info: ?*anyopaque) callconv(.winapi) i32 {
    const p = s orelse return 0;
    const i = info orelse return 0;
    const sample: *openmiles.Sample3D = @ptrCast(@alignCast(p));
    const si: *openmiles.AILSOUNDINFO = @ptrCast(@alignCast(i));
    if (si.data_ptr == null or si.data_len == 0) return 0;
    // data_len is a caller-supplied u32 and the only other bound on this buffer
    // is the caller's word: channels and bits are clamped just below, but a
    // length was not, so a game with a bad AILSOUNDINFO asks loadFromPcm to
    // build a 4 GiB slice over a pointer of unknown extent. The cap is the one
    // every other untrusted image in the library is held to (see
    // root.max_file_load_bytes); a PCM image past it is not one this call can
    // have been handed.
    if (@as(u64, si.data_len) > openmiles.max_file_load_bytes) {
        log("AIL_set_3D_sample_info: data_len {d} is over the {d}-byte image cap; the sample is not loaded\n", .{ si.data_len, openmiles.max_file_load_bytes });
        openmiles.setLastErrorFmt("AIL_set_3D_sample_info: data_len {d} exceeds the {d}-byte image cap", .{ si.data_len, openmiles.max_file_load_bytes });
        return 0;
    }
    const data: [*]const u8 = @ptrCast(si.data_ptr.?);
    // Clamp untrusted AILSOUNDINFO fields to valid ranges before narrowing to
    // u16 (a raw @intCast of a huge/negative i32 would panic).
    const channels: u16 = @intCast(std.math.clamp(si.channels, 1, 8));
    const bits: u16 = if (si.bits == 8) 8 else 16;
    sample.loadFromPcm(data[0..si.data_len], channels, si.rate, bits) catch |err| {
        log("AIL_set_3D_sample_info(s={*}, {d} PCM bytes, {d} ch, rate {d}, {d} bits): load failed ({any})\n", .{ p, si.data_len, channels, si.rate, bits, err });
        openmiles.setLastErrorFmt("AIL_set_3D_sample_info: cannot load {d} PCM bytes", .{si.data_len});
        return 0;
    };
    return 1;
}
pub fn AIL_set_3D_sample_loop_block(s: ?*anyopaque, loop_start: i32, loop_end: i32) callconv(.winapi) void {
    const p = s orelse return;
    const sample: *openmiles.Sample3D = @ptrCast(@alignCast(p));
    const block = openmiles.resolveLoopBlock(sample, loop_start, loop_end) orelse return;
    sample.setLoopBlock(block[0], block[1]);
}
// AIL_set_3D_sample_cone(H3DSAMPLE, F32 inner_angle, F32 outer_angle, S32 outer_volume)
// outer_volume is an MSS 0-127 scalar; stored internally as a 0..1 gain.
pub fn AIL_set_3D_sample_cone(s: ?*anyopaque, inner_angle: f32, outer_angle: f32, outer_volume: i32) callconv(.winapi) void {
    const p = s orelse return;
    const sample: *openmiles.Sample3D = @ptrCast(@alignCast(p));
    // A non-finite angle keeps the stored cone. A finite but huge angle
    // saturates via satConeRad (engine/digital.zig) instead of storing
    // deg*deg2rad verbatim, so the getter and the spatializer see a
    // bounded value (1.0e6 degrees) rather than ~1e38.
    if (std.math.isFinite(inner_angle)) sample.cone_inner_rad = openmiles.satConeRad(inner_angle * openmiles.deg2rad);
    if (std.math.isFinite(outer_angle)) sample.cone_outer_rad = openmiles.satConeRad(outer_angle * openmiles.deg2rad);
    const clamped: f32 = @floatFromInt(@min(@max(outer_volume, 0), 127));
    sample.cone_outer_volume = clamped / 127.0;
    sample.applyCone();
}
// AIL_3D_sample_cone(H3DSAMPLE, F32* inner_angle, F32* outer_angle, S32* outer_volume)
pub fn AIL_3D_sample_cone(s: ?*anyopaque, inner_angle: ?*f32, outer_angle: ?*f32, outer_volume: ?*i32) callconv(.winapi) void {
    const p = s orelse return;
    const sample: *openmiles.Sample3D = @ptrCast(@alignCast(p));
    if (inner_angle) |a| a.* = openmiles.coneDegFromRad(sample.cone_inner_rad);
    if (outer_angle) |a| a.* = openmiles.coneDegFromRad(sample.cone_outer_rad);
    // Round to nearest through clampUnitOr + unitToMidi127 (the pair every
    // other unit->127 path uses) instead of truncating after a hand-added
    // 0.5: the +0.5 form handed back 381 for a cone volume of 3.0 and -126
    // for -1.0, both reachable verbatim-finite writes through the attribute
    // path, where the MSS 0..127 domain's answer is 127 and 0.
    if (outer_volume) |a| a.* = openmiles.unitToMidi127(openmiles.clampUnitOr(sample.cone_outer_volume, 0.0));
}
pub fn AIL_set_3D_sample_effects_level(s: ?*anyopaque, effects_level: f32) callconv(.winapi) void {
    const p = s orelse return;
    const sample: *openmiles.Sample3D = @ptrCast(@alignCast(p));
    sample.effects_level = openmiles.clampUnit(effects_level);
}
pub fn AIL_3D_sample_effects_level(s: ?*anyopaque) callconv(.winapi) f32 {
    const p = s orelse return 0.0;
    const sample: *openmiles.Sample3D = @ptrCast(@alignCast(p));
    return sample.effects_level;
}
pub fn AIL_set_3D_sample_obstruction(s: ?*anyopaque, obstruction: f32) callconv(.winapi) void {
    const p = s orelse return;
    const sample: *openmiles.Sample3D = @ptrCast(@alignCast(p));
    sample.setObstruction(obstruction);
}
pub fn AIL_3D_sample_obstruction(s: ?*anyopaque) callconv(.winapi) f32 {
    const p = s orelse return 0.0;
    const sample: *openmiles.Sample3D = @ptrCast(@alignCast(p));
    return sample.obstruction;
}
pub fn AIL_set_3D_sample_occlusion(s: ?*anyopaque, occlusion: f32) callconv(.winapi) void {
    const p = s orelse return;
    const sample: *openmiles.Sample3D = @ptrCast(@alignCast(p));
    sample.setOcclusion(occlusion);
}
pub fn AIL_3D_sample_occlusion(s: ?*anyopaque) callconv(.winapi) f32 {
    const p = s orelse return 0.0;
    const sample: *openmiles.Sample3D = @ptrCast(@alignCast(p));
    return sample.occlusion;
}
// 6.1 through 6.6 only: H3DSAMPLE exclusion attenuation hint (stored, queried
// back; the gate is ver 61..66 in src/main.zig).
// SDK m3d.cpp AIL_API_set_sample_exclusion stores `S->exclusion = exclusion`
// verbatim (no clamp), so the getter must round-trip out-of-range values.
pub fn AIL_set_3D_sample_exclusion(s: ?*anyopaque, exclusion: f32) callconv(.winapi) void {
    const p = s orelse return;
    const sample: *openmiles.Sample3D = @ptrCast(@alignCast(p));
    sample.exclusion = exclusion;
}
pub fn AIL_3D_sample_exclusion(s: ?*anyopaque) callconv(.winapi) f32 {
    const p = s orelse return 0.0;
    const sample: *openmiles.Sample3D = @ptrCast(@alignCast(p));
    return sample.exclusion;
}
pub fn AIL_set_3D_sample_preference(s: ?*anyopaque, name: [*:0]const u8, val: *anyopaque) callconv(.winapi) void {
    const p = s orelse return;
    const sample: *openmiles.Sample3D = @ptrCast(@alignCast(p));
    const n = std.mem.span(name);
    if (std.mem.eql(u8, n, "Obstruction")) {
        const v: *const f32 = @ptrCast(@alignCast(val));
        sample.setObstruction(v.*);
    } else if (std.mem.eql(u8, n, "Occlusion")) {
        const v: *const f32 = @ptrCast(@alignCast(val));
        sample.setOcclusion(v.*);
    } else if (std.mem.eql(u8, n, "Effects level")) {
        const v: *const f32 = @ptrCast(@alignCast(val));
        // Same clamp as AIL_set_3D_sample_effects_level: two entry points
        // writing one field, and the unclamped one let a preference file
        // raise it past 1.0 while the setter could not.
        sample.effects_level = openmiles.clampUnit(v.*);
    } else if (std.mem.eql(u8, n, "Exclusion")) {
        const v: *const f32 = @ptrCast(@alignCast(val));
        sample.exclusion = v.*;
    } else if (std.mem.eql(u8, n, "Position")) {
        const v: *const [3]f32 = @ptrCast(@alignCast(val));
        sample.setPosition(v.*[0], v.*[1], v.*[2]);
    } else if (std.mem.eql(u8, n, "Velocity")) {
        const v: *const [4]f32 = @ptrCast(@alignCast(val));
        // The 4th component is the magnitude, as the getter writes it (1.0
        // there, since the getter has no magnitude out-param): scale by it,
        // like AIL_set_3D_velocity scales by its factor. Dropping it made a
        // [dir, 2] write land at unit speed.
        sample.setVelocity(v.*[0] * v.*[3], v.*[1] * v.*[3], v.*[2] * v.*[3]);
    } else if (std.mem.eql(u8, n, "Orientation")) {
        const v: *const [6]f32 = @ptrCast(@alignCast(val));
        sample.setOrientation(v.*[0], v.*[1], v.*[2], v.*[3], v.*[4], v.*[5]);
    } else if (std.mem.eql(u8, n, "Frequency") or std.mem.eql(u8, n, "Playback rate")) {
        const v: *const i32 = @ptrCast(@alignCast(val));
        sample.setPlaybackRate(v.*);
    } else if (std.mem.eql(u8, n, "Volume")) {
        const v: *const i32 = @ptrCast(@alignCast(val));
        sample.setVolume(v.*);
    } else if (std.mem.eql(u8, n, "Minimum distance")) {
        const v: *const f32 = @ptrCast(@alignCast(val));
        // Through the pair setter, so the SDK's min <= max swap applies here as
        // it does in AIL_set_3D_sample_distances: writing the field alone left
        // min > max, the regime the spatializer leaves undefined.
        sample.setMinMaxDistance(v.*, sample.max_distance);
    } else if (std.mem.eql(u8, n, "Maximum distance")) {
        const v: *const f32 = @ptrCast(@alignCast(val));
        sample.setMinMaxDistance(sample.min_distance, v.*);
    } else if (std.mem.eql(u8, n, "Cone inner angle")) {
        const v: *const f32 = @ptrCast(@alignCast(val));
        if (std.math.isFinite(v.*)) sample.cone_inner_rad = openmiles.satConeRad(v.* * openmiles.deg2rad);
        sample.applyCone();
    } else if (std.mem.eql(u8, n, "Cone outer angle")) {
        const v: *const f32 = @ptrCast(@alignCast(val));
        if (std.math.isFinite(v.*)) sample.cone_outer_rad = openmiles.satConeRad(v.* * openmiles.deg2rad);
        sample.applyCone();
    } else if (std.mem.eql(u8, n, "Cone outer volume")) {
        const v: *const f32 = @ptrCast(@alignCast(val));
        // Same non-finite guard as the two angle branches above: @min/@max
        // below would skip a NaN and leave a silent full-volume cone, and an
        // Inf gain would hand the spatializer an infinite multiplier.
        if (std.math.isFinite(v.*)) sample.cone_outer_volume = v.*;
        sample.applyCone();
    } else if (std.mem.eql(u8, n, "Loop count")) {
        const v: *const i32 = @ptrCast(@alignCast(val));
        sample.setLoopCount(v.*);
    }
}
pub fn AIL_3D_sample_attribute(s: ?*anyopaque, name: [*:0]const u8, val: *anyopaque) callconv(.winapi) void {
    const sp = s orelse return;
    const sample: *openmiles.Sample3D = @ptrCast(@alignCast(sp));
    const n = std.mem.span(name);
    if (std.mem.eql(u8, n, "Obstruction")) {
        const v: *f32 = @ptrCast(@alignCast(val));
        v.* = sample.obstruction;
    } else if (std.mem.eql(u8, n, "Occlusion")) {
        const v: *f32 = @ptrCast(@alignCast(val));
        v.* = sample.occlusion;
    } else if (std.mem.eql(u8, n, "Effects level")) {
        const v: *f32 = @ptrCast(@alignCast(val));
        v.* = sample.effects_level;
    } else if (std.mem.eql(u8, n, "Position")) {
        // Read the stored MSS-space position (the ma_sound copy carries a negated
        // Z for miniaudio's right-handed space, so reading it back would flip Z).
        const v: *[3]f32 = @ptrCast(@alignCast(val));
        v.*[0] = sample.pos_x;
        v.*[1] = sample.pos_y;
        v.*[2] = sample.pos_z;
    } else if (std.mem.eql(u8, n, "Velocity")) {
        const v: *[4]f32 = @ptrCast(@alignCast(val));
        v.*[0] = sample.velocity_x;
        v.*[1] = sample.velocity_y;
        v.*[2] = sample.velocity_z;
        v.*[3] = 1.0;
    } else if (std.mem.eql(u8, n, "Orientation")) {
        const v: *[6]f32 = @ptrCast(@alignCast(val));
        v.*[0] = sample.orient_fx;
        v.*[1] = sample.orient_fy;
        v.*[2] = sample.orient_fz;
        v.*[3] = sample.orient_ux;
        v.*[4] = sample.orient_uy;
        v.*[5] = sample.orient_uz;
    } else if (std.mem.eql(u8, n, "Minimum distance")) {
        const v: *f32 = @ptrCast(@alignCast(val));
        v.* = if (sample.is_initialized) openmiles.ma.ma_sound_get_min_distance(&sample.sound) else sample.min_distance;
    } else if (std.mem.eql(u8, n, "Maximum distance")) {
        const v: *f32 = @ptrCast(@alignCast(val));
        v.* = if (sample.is_initialized) openmiles.ma.ma_sound_get_max_distance(&sample.sound) else sample.max_distance;
    } else if (std.mem.eql(u8, n, "Cone inner angle")) {
        const v: *f32 = @ptrCast(@alignCast(val));
        v.* = openmiles.coneDegFromRad(sample.cone_inner_rad);
    } else if (std.mem.eql(u8, n, "Cone outer angle")) {
        const v: *f32 = @ptrCast(@alignCast(val));
        v.* = openmiles.coneDegFromRad(sample.cone_outer_rad);
    } else if (std.mem.eql(u8, n, "Cone outer volume")) {
        const v: *f32 = @ptrCast(@alignCast(val));
        v.* = sample.cone_outer_volume;
    } else if (std.mem.eql(u8, n, "Frequency") or std.mem.eql(u8, n, "Playback rate")) {
        const v: *i32 = @ptrCast(@alignCast(val));
        v.* = sample.playbackRate();
    } else if (std.mem.eql(u8, n, "Volume")) {
        const v: *i32 = @ptrCast(@alignCast(val));
        v.* = sample.original_volume;
    } else if (std.mem.eql(u8, n, "Exclusion")) {
        const v: *f32 = @ptrCast(@alignCast(val));
        v.* = sample.exclusion;
    } else if (std.mem.eql(u8, n, "Status")) {
        const v: *u32 = @ptrCast(@alignCast(val));
        v.* = @backingInt(sample.status());
    } else if (std.mem.eql(u8, n, "Loop count")) {
        const v: *i32 = @ptrCast(@alignCast(val));
        // The remaining count, matching AIL_3D_sample_loop_count: the SDK field
        // behind this name decrements during playback, so returning the stored
        // original made the two readers of one field disagree while playing.
        v.* = sample.loops_remaining.load(.acquire);
    }
}
pub fn AIL_auto_update_3D_position(s: ?*anyopaque, onoff: i32) callconv(.winapi) void {
    const p = s orelse return;
    const sample: *openmiles.Sample3D = @ptrCast(@alignCast(p));
    sample.auto_update = (onoff != 0);
}
pub fn AIL_update_3D_position(s: ?*anyopaque, dt: f32) callconv(.winapi) void {
    const p = s orelse return;
    const sample: *openmiles.Sample3D = @ptrCast(@alignCast(p));
    // SDK m3d.cpp: dt is milliseconds and velocity is per-millisecond, so the
    // position advances by velocity * dt directly (no unit conversion). This
    // call is the dead-reckoning step itself, so it advances the source whether
    // or not AIL_auto_update_3D_position was asked for; the flag only selects
    // whether the driver advances it on its own as well. Gating it on the flag
    // left a moving source frozen whenever a game only called this.
    sample.updatePositionExplicit(dt);
}
pub fn AIL_set_3D_velocity_vector(s: ?*anyopaque, x: f32, y: f32, z: f32) callconv(.winapi) void {
    const p = s orelse return;
    const sample: *openmiles.Sample3D = @ptrCast(@alignCast(p));
    sample.setVelocity(x, y, z);
}
pub fn AIL_set_3D_distance_factor(dig_opt: ?*DigitalDriver, factor: f32) callconv(.winapi) void {
    const dig = dig_opt orelse return;
    // A non-finite factor would poison every sample's doppler factor for the
    // driver's life (the product stays NaN/Inf); keep the current one, as the
    // rate-factor setter does.
    if (!std.math.isFinite(factor)) return;
    dig.distance_factor = factor;
    // MSS folds distance_factor into the Doppler velocity scale; push the
    // combined factor to every live sample's miniaudio doppler factor.
    pushDopplerFactor(dig);
}
pub fn AIL_3D_distance_factor(dig_opt: ?*DigitalDriver) callconv(.winapi) f32 {
    const dig = dig_opt orelse return 0.0; // SDK (mssds3d.cpp): null handle -> 0.0, not the 1.0 default
    return dig.distance_factor;
}
pub fn AIL_set_3D_doppler_factor(dig_opt: ?*DigitalDriver, factor: f32) callconv(.winapi) void {
    const dig = dig_opt orelse return;
    if (!std.math.isFinite(factor)) return; // see distance_factor
    dig.doppler_factor = factor;
    // ma's doppler factor multiplies velocity, matching MSS's combined
    // distance_factor * doppler_factor scaling.
    pushDopplerFactor(dig);
}

/// Push the driver's combined doppler scaling to every live 3D sample.
fn pushDopplerFactor(dig: *DigitalDriver) void {
    const eff = dig.effectiveDoppler();
    for (dig.samples_3d.items) |s| {
        if (s.is_initialized) openmiles.ma.ma_sound_set_doppler_factor(&s.sound, eff);
    }
}
pub fn AIL_3D_doppler_factor(dig_opt: ?*DigitalDriver) callconv(.winapi) f32 {
    const dig = dig_opt orelse return 0.0; // SDK: null handle -> 0.0, not the 1.0 default
    return dig.doppler_factor;
}
pub fn AIL_set_3D_rolloff_factor(dig_opt: ?*DigitalDriver, factor: f32) callconv(.winapi) void {
    const dig = dig_opt orelse return;
    if (!std.math.isFinite(factor)) return; // see distance_factor
    dig.rolloff_factor = factor;
    for (dig.samples_3d.items) |s| {
        if (s.is_initialized) openmiles.ma.ma_sound_set_rolloff(&s.sound, factor);
    }
}
pub fn AIL_3D_rolloff_factor(dig_opt: ?*DigitalDriver) callconv(.winapi) f32 {
    const dig = dig_opt orelse return 0.0; // SDK: null handle -> 0.0, not the 1.0 default
    return dig.rolloff_factor;
}
pub fn AIL_set_3D_room_type(dig_opt: ?*DigitalDriver, room_type: i32) callconv(.winapi) void {
    const dig = dig_opt orelse return;
    dig.room_type = room_type;
}
pub fn AIL_3D_room_type(dig_opt: ?*DigitalDriver) callconv(.winapi) i32 {
    const dig = dig_opt orelse return 0;
    return dig.room_type;
}
pub fn AIL_set_3D_speaker_type(dig_opt: ?*DigitalDriver, speaker_type: i32) callconv(.winapi) void {
    const dig = dig_opt orelse return;
    dig.speaker_type = speaker_type;
}
pub fn AIL_3D_speaker_type(dig_opt: ?*DigitalDriver) callconv(.winapi) i32 {
    const dig = dig_opt orelse return 0;
    return dig.speaker_type;
}
// Real MSS: M3DRESULT AIL_open_3D_provider(HPROVIDER lib) @4 — initialize the
// 3D provider, returning M3D_NOERR (0) on success. Our miniaudio engine is
// always the 3D provider and 3D objects are created against the active digital
// driver (see AIL_open_3D_object), so this just validates and reports success.
pub fn AIL_open_3D_provider(lib: ?*anyopaque) callconv(.winapi) i32 {
    _ = lib;
    return 0; // M3D_NOERR
}
pub fn AIL_3D_update_position(obj: ?*anyopaque, dt_milliseconds: f32) callconv(.winapi) void {
    const p = obj orelse return;
    const s: *openmiles.Sample3D = @ptrCast(@alignCast(p));
    s.updatePositionExplicit(dt_milliseconds);
}
pub fn AIL_3D_auto_update_position(obj: ?*anyopaque, enable: i32) callconv(.winapi) void {
    const p = obj orelse return;
    const s: *openmiles.Sample3D = @ptrCast(@alignCast(p));
    s.auto_update = (enable != 0);
}
pub fn AIL_close_3D_provider(handle: *anyopaque) callconv(.winapi) void {
    _ = handle; // Driver lifetime managed by AIL_close_digital_driver
}
pub fn AIL_open_3D_listener(provider: *anyopaque) callconv(.winapi) ?*anyopaque {
    return provider;
}
pub fn AIL_close_3D_listener(listener: *anyopaque) callconv(.winapi) void {
    _ = listener;
}
pub fn AIL_open_3D_object(provider: *anyopaque) callconv(.winapi) ?*anyopaque {
    const dig = providerDriver(provider) orelse {
        openmiles.setLastError("No digital driver for 3D object");
        return null;
    };
    const s = openmiles.Sample3D.init(dig) catch |err| {
        log("AIL_open_3D_object(provider={*}): Sample3D.init failed ({any})\n", .{ provider, err });
        openmiles.setLastError("Failed to allocate 3D object");
        return null;
    };
    return @ptrCast(s);
}
pub fn AIL_close_3D_object(obj: *anyopaque) callconv(.winapi) void {
    const s: *openmiles.Sample3D = @ptrCast(@alignCast(obj));
    s.deinit();
}
// A provider handle from AIL_enumerate_3D_providers is a *Provider (the RIB
// registration), not a driver, so reading driver fields off it would walk off
// the end of the provider. Resolve the active driver the way
// AIL_open_3D_object does, and only treat the handle as a driver when it
// really is one.
fn providerDriver(provider: *anyopaque) ?*DigitalDriver {
    if (openmiles.isKnownDriver(provider)) return @ptrCast(@alignCast(provider));
    return openmiles.lastDigitalDriver();
}
pub fn AIL_3D_provider_attribute(provider: *anyopaque, name: [*:0]const u8, val: *anyopaque) callconv(.winapi) void {
    const dig = providerDriver(provider) orelse return;
    const n = std.mem.span(name);
    if (std.mem.eql(u8, n, "Rolloff factor")) {
        const v: *f32 = @ptrCast(@alignCast(val));
        v.* = dig.rolloff_factor;
    } else if (std.mem.eql(u8, n, "Doppler factor")) {
        const v: *f32 = @ptrCast(@alignCast(val));
        v.* = dig.doppler_factor;
    } else if (std.mem.eql(u8, n, "Distance factor")) {
        const v: *f32 = @ptrCast(@alignCast(val));
        v.* = dig.distance_factor;
    } else if (std.mem.eql(u8, n, "Maximum supported samples")) {
        // How many 3D sample handles the provider can play at once. Games
        // size their 3D voice pool from it (LithTech Talon's sound manager,
        // AvP2), reading it into an uninitialised local: left unanswered,
        // the pool was whatever the stack held -- one voice, so one sound
        // at a time. OpenMiles mixes any number; report the software
        // mixer's default channel count. The DIG_MIXER_CHANNELS preference
        // is the single source: report its live value, not a second copy
        // of its default, so a game that raised the preference sizes its
        // pool to match the mixer it actually got.
        const v: *i32 = @ptrCast(@alignCast(val));
        v.* = openmiles.getPreference(if (openmiles.mss_version >= 90) 3 else @backingInt(openmiles.Pref.DIG_MIXER_CHANNELS));
    } else if (std.mem.eql(u8, n, "EAX environment selection")) {
        // -1: no EAX (games test the attribute against -1 to detect EAX).
        const v: *i32 = @ptrCast(@alignCast(val));
        v.* = -1;
    }
}
pub fn AIL_set_3D_provider_preference(provider: *anyopaque, name: [*:0]const u8, val: *anyopaque) callconv(.winapi) void {
    const dig = providerDriver(provider) orelse return;
    const n = std.mem.span(name);
    // Delegate to the dedicated setters so these also propagate to live samples
    // (ma rolloff / doppler), exactly like the AIL_set_3D_*_factor entry points.
    if (std.mem.eql(u8, n, "Rolloff factor")) {
        AIL_set_3D_rolloff_factor(dig, @as(*const f32, @ptrCast(@alignCast(val))).*);
    } else if (std.mem.eql(u8, n, "Doppler factor")) {
        AIL_set_3D_doppler_factor(dig, @as(*const f32, @ptrCast(@alignCast(val))).*);
    } else if (std.mem.eql(u8, n, "Distance factor")) {
        AIL_set_3D_distance_factor(dig, @as(*const f32, @ptrCast(@alignCast(val))).*);
    }
}
// The cursor in `next` is the table index; 0 on the first call.
fn enumerateAttrs(next: *?*anyopaque, name: *[*:0]const u8, table: []const [*:0]const u8) i32 {
    const idx: usize = if (next.*) |v| @intFromPtr(v) else 0;
    if (idx < table.len) {
        name.* = table[idx];
        next.* = @ptrFromInt(idx + 1);
        return 1;
    }
    next.* = null;
    return 0;
}
pub fn AIL_enumerate_3D_provider_attributes(provider: *anyopaque, next: *?*anyopaque, name: *[*:0]const u8) callconv(.winapi) i32 {
    _ = provider;
    return enumerateAttrs(next, name, &openmiles.provider_3d_attr_names);
}
pub fn AIL_enumerate_3D_sample_attributes(s: ?*anyopaque, next: *?*anyopaque, name: *[*:0]const u8) callconv(.winapi) i32 {
    _ = s;
    return enumerateAttrs(next, name, &openmiles.sample_3d_attr_names);
}
pub fn AIL_3D_orientation(obj: *anyopaque, fx: ?*f32, fy: ?*f32, fz: ?*f32, ux: ?*f32, uy: ?*f32, uz: ?*f32) callconv(.winapi) void {
    if (openmiles.isKnownDriver(obj)) {
        const dig: *DigitalDriver = @ptrCast(@alignCast(obj));
        const fwd = dig.getListenerDirection();
        const up = dig.getListenerWorldUp();
        if (fx) |p| p.* = fwd.x;
        if (fy) |p| p.* = fwd.y;
        if (fz) |p| p.* = fwd.z;
        if (ux) |p| p.* = up.x;
        if (uy) |p| p.* = up.y;
        if (uz) |p| p.* = up.z;
    } else {
        const s: *openmiles.Sample3D = @ptrCast(@alignCast(obj));
        if (fx) |p| p.* = s.orient_fx;
        if (fy) |p| p.* = s.orient_fy;
        if (fz) |p| p.* = s.orient_fz;
        if (ux) |p| p.* = s.orient_ux;
        if (uy) |p| p.* = s.orient_uy;
        if (uz) |p| p.* = s.orient_uz;
    }
}
pub fn AIL_3D_position(obj: *anyopaque, x: ?*f32, y: ?*f32, z: ?*f32) callconv(.winapi) void {
    if (openmiles.isKnownDriver(obj)) {
        const dig: *DigitalDriver = @ptrCast(@alignCast(obj));
        const pos = dig.getListenerPosition();
        if (x) |p| p.* = pos.x;
        if (y) |p| p.* = pos.y;
        if (z) |p| p.* = pos.z;
    } else {
        const s: *openmiles.Sample3D = @ptrCast(@alignCast(obj));
        if (x) |p| p.* = s.pos_x;
        if (y) |p| p.* = s.pos_y;
        if (z) |p| p.* = s.pos_z;
    }
}
// AIL_3D_velocity(H3DPOBJECT obj, F32 *dX_per_ms, F32 *dY_per_ms, F32 *dZ_per_ms)
// Getter takes no magnitude out-param (unlike the setter).
pub fn AIL_3D_velocity(obj: *anyopaque, x: ?*f32, y: ?*f32, z: ?*f32) callconv(.winapi) void {
    if (openmiles.isKnownDriver(obj)) {
        const dig: *DigitalDriver = @ptrCast(@alignCast(obj));
        const vel = dig.getListenerVelocity();
        if (x) |p| p.* = vel.x;
        if (y) |p| p.* = vel.y;
        if (z) |p| p.* = vel.z;
    } else {
        const s: *openmiles.Sample3D = @ptrCast(@alignCast(obj));
        if (x) |p| p.* = s.velocity_x;
        if (y) |p| p.* = s.velocity_y;
        if (z) |p| p.* = s.velocity_z;
    }
}
// NOTE: this is the v6+ 3-arg ABI (`_AIL_3D_sample_distances@12`, matching the
// 6.1 and combined SDK headers). The 5.0 mss32.dll exports a wider `@20`
// (5-arg) variant, and 5.0m..5.0r add `AIL_3D_sample_float_distances@20`; their
// two extra parameters are not documented by any available SDK header. The
// `AIL_3D_sample_distances@20` import is satisfied by
// AIL_3D_sample_distances_v5 above, which forwards the known max/min and
// drops the two undocumented slots.
pub fn AIL_3D_sample_distances(s_opt: ?*openmiles.Sample3D, max_dist: ?*f32, min_dist: ?*f32) callconv(.winapi) void {
    const sample = s_opt orelse return;
    if (sample.is_initialized) {
        if (max_dist) |p| p.* = openmiles.ma.ma_sound_get_max_distance(&sample.sound);
        if (min_dist) |p| p.* = openmiles.ma.ma_sound_get_min_distance(&sample.sound);
    } else {
        if (max_dist) |p| p.* = sample.max_distance;
        if (min_dist) |p| p.* = sample.min_distance;
    }
}
