//! MSS v7+ unified API.
//!
//! Miles 7 merged 2D/3D, low-pass and reverb on `HSAMPLE`. These exports
//! reuse the v6 wrappers' engine methods and follow the MSS 9.x SDK's unified
//! `mss.h` signatures. The `src/main.zig` table gates them at `.ver = 70`
//! for the selected `-Dmss-version`.
//!
//! Output-filter providers lack an engine equivalent and return safe
//! defaults (`AIL_digital_output_filter` null, the attribute and
//! preference calls no-ops) so v7 titles link and run. Pipeline-stage
//! properties route filter stages to the sample's attached filter
//! (`AIL_sample_stage_property` in api/v8.zig, `AIL_sample_stage_attribute`
//! below); the processor getters return the callback the setter stored.

const std = @import("std");
const openmiles = @import("openmiles");
const ma = openmiles.ma;
const log = openmiles.log;
const Sample = openmiles.Sample;
const DigitalDriver = openmiles.DigitalDriver;
const Redbook = openmiles.Redbook;
const MidiDriver = openmiles.MidiDriver;
const AILSOUNDINFO = openmiles.AILSOUNDINFO;
const speaker = openmiles.speaker;

// Guards the D3D speaker/receiver configuration below. The getters hand out
// raw pointers into these arrays (SDK ABI), so a caller reading through one
// races a setter's memcpy by design; what the lock does pin is setter-vs-
// setter overlap, and the count-vs-copy pair in
// AIL_set_listener_relative_receiver_array (a torn count would expose a
// half-copied spec array). All four arrays sit under this one lock.
var d3d_config_mutex: std.Io.Mutex = .init;

// EAX_ENVIRONMENT_* indexes wet level, decay time, predelay and damping
// copied verbatim from m3d.cpp's `static ROOM_PARAMS rooms[]` ("MSS 6 values",
// active #if 1). AIL_set_room_type applies them to software master reverb.
const RoomParams = struct { level: f32, time: f32, predelay: f32, damping: f32 };
const eax_rooms = [_]RoomParams{
    .{ .level = 0.0, .time = 1.493, .predelay = 0.5, .damping = 0.011 }, // GENERIC
    .{ .level = 0.25, .time = 0.1, .predelay = 0.1, .damping = 0.002 }, // PADDEDCELL
    .{ .level = 0.417, .time = 0.4, .predelay = 0.666, .damping = 0.003 }, // ROOM
    .{ .level = 0.75, .time = 1.499, .predelay = 0.166, .damping = 0.011 }, // BATHROOM
    .{ .level = 0.208, .time = 0.478, .predelay = 0.1, .damping = 0.004 }, // LIVINGROOM
    .{ .level = 0.3, .time = 2.309, .predelay = 0.68, .damping = 0.017 }, // STONEROOM
    .{ .level = 0.403, .time = 4.279, .predelay = 0.5, .damping = 0.03 }, // AUDITORIUM
    .{ .level = 0.5, .time = 3.961, .predelay = 0.5, .damping = 0.029 }, // CONCERTHALL
    .{ .level = 0.5, .time = 2.886, .predelay = 1.304, .damping = 0.022 }, // CAVE
    .{ .level = 0.361, .time = 7.284, .predelay = 0.332, .damping = 0.03 }, // ARENA
    .{ .level = 0.5, .time = 10.0, .predelay = 0.3, .damping = 0.03 }, // HANGAR
    .{ .level = 0.153, .time = 0.259, .predelay = 0.55, .damping = 0.03 }, // CARPETEDHALLWAY
    .{ .level = 0.361, .time = 1.493, .predelay = 0.50, .damping = 0.011 }, // HALLWAY
    .{ .level = 0.444, .time = 2.697, .predelay = 0.638, .damping = 0.02 }, // STONECORRIDOR
    .{ .level = 0.25, .time = 1.752, .predelay = 0.776, .damping = 0.011 }, // ALLEY
    .{ .level = 0.111, .time = 3.145, .predelay = 0.472, .damping = 0.088 }, // FOREST
    .{ .level = 0.111, .time = 2.767, .predelay = 0.224, .damping = 0.011 }, // CITY
    .{ .level = 0.2, .time = 0.8, .predelay = 0.2, .damping = 0.300 }, // MOUNTAINS
    .{ .level = 0.55, .time = 3.00, .predelay = 0.55, .damping = 0.043 }, // QUARRY
    .{ .level = 0.12, .time = 0.8, .predelay = 0.18, .damping = 0.100 }, // PLAIN
    .{ .level = 0.208, .time = 1.652, .predelay = 1.5, .damping = 0.012 }, // PARKINGLOT
    .{ .level = 0.652, .time = 2.886, .predelay = 0.25, .damping = 0.021 }, // SEWERPIPE
    .{ .level = 1.0, .time = 1.499, .predelay = 0.1, .damping = 0.011 }, // UNDERWATER
    .{ .level = 0.875, .time = 8.392, .predelay = 1.388, .damping = 0.011 }, // DRUGGED
    .{ .level = 0.139, .time = 10.00, .predelay = 1.5, .damping = 0.011 }, // DIZZY
    .{ .level = 0.486, .time = 7.563, .predelay = 2.5, .damping = 0.011 }, // PSYCHOTIC
};

// --- Unified 3D on HSAMPLE (reuses the sample's miniaudio spatial state) -----

fn enable3D(s: *Sample) void {
    s.is_3D = 1; // SDK: specifying a 3D position enables 3D until re-init (m3d.cpp)
    if (s.is_initialized) ma.ma_sound_set_spatialization_enabled(&s.sound, ma.MA_TRUE);
}

// Like Sample3D/the listener, negate Z crossing into miniaudio (MSS
// left-handed +Z forward, miniaudio right-handed -Z) so all three coordinate
// spaces agree. See Sample3D.setPosition.
pub fn AIL_set_sample_3D_position(obj: ?*Sample, x: f32, y: f32, z: f32) callconv(.winapi) void {
    const s = obj orelse return;
    enable3D(s);
    // Finite axes store verbatim (MSS space); a non-finite axis keeps the old
    // coordinate, like the velocity guard below, so later dead-reckoning
    // steps are not poisoned.
    const px = if (std.math.isFinite(x)) x else s.s3d_pos[0];
    const py = if (std.math.isFinite(y)) y else s.s3d_pos[1];
    const pz = if (std.math.isFinite(z)) z else s.s3d_pos[2];
    s.s3d_pos = .{ px, py, pz };
    if (s.is_initialized) ma.ma_sound_set_position(&s.sound, px, py, -pz);
}
pub fn AIL_set_sample_3D_velocity(obj: ?*Sample, dx: f32, dy: f32, dz: f32, magnitude: f32) callconv(.winapi) void {
    // SDK (m3d.cpp): scale the (unit-ish) direction by magnitude, then defer to
    // the vector form; without magnitude every call is unit speed.
    AIL_set_sample_3D_velocity_vector(obj, dx * magnitude, dy * magnitude, dz * magnitude);
}
pub fn AIL_set_sample_3D_velocity_vector(obj: ?*Sample, dx: f32, dy: f32, dz: f32) callconv(.winapi) void {
    const s = obj orelse return;
    // NaN/Inf guard as in every velocity entry point (Sample3D.setVelocity,
    // AIL_set_listener_3D_velocity): a non-finite component reaches the
    // Doppler pitch and dead reckoning unchecked and poisons the position.
    const vx = if (std.math.isFinite(dx)) dx else 0.0;
    const vy = if (std.math.isFinite(dy)) dy else 0.0;
    const vz = if (std.math.isFinite(dz)) dz else 0.0;
    s.s3d_vel = .{ vx, vy, vz }; // SDK stores S3D.velocity verbatim (MSS space)
    if (s.is_initialized) ma.ma_sound_set_velocity(&s.sound, vx, vy, -vz);
}
pub fn AIL_set_sample_3D_orientation(obj: ?*Sample, fx: f32, fy: f32, fz: f32, ux: f32, uy: f32, uz: f32) callconv(.winapi) void {
    const s = obj orelse return;
    // SDK (m3d.cpp) normalizes and stores face and up; up has no miniaudio
    // analogue but is kept for the getter round-trip.
    s.setOrientation(fx, fy, fz, ux, uy, uz);
}
pub fn AIL_set_sample_3D_cone(obj: ?*Sample, inner_angle: f32, outer_angle: f32, outer_volume_level: f32) callconv(.winapi) void {
    const s = obj orelse return;
    // MSS takes full (diameter) cone angles in degrees and stores half-angle
    // radians (DEGS_TO_DIAMS = deg*pi/360); miniaudio takes the full angle in
    // radians and halves it (cos(angle*0.5)), so deg->rad makes the
    // inner/outer cutoffs match MSS.
    // Known deviation: in the inner..outer band MSS lerps gain linearly in
    // ANGLE (alpha=(outer-angle)/(outer-inner)), miniaudio in COSINE; endpoints
    // match, mid-band differs a few percent. Matching would mean bypassing
    // ma's per-frame spatializer, so the (rarely used) curve is left to ma.
    // The S3D struct is the source of truth (SDK stores DEGS_TO_DIAMS(angle)
    // and outer_volume verbatim; the getter recovers degrees): keep raw
    // degrees / gain so the getter round-trips before voice init.
    // A non-finite angle/gain keeps the previous value per axis, not a NaN
    // the getter would hand back forever.
    const ia = if (std.math.isFinite(inner_angle)) inner_angle else s.s3d_cone_inner_deg;
    const oa = if (std.math.isFinite(outer_angle)) outer_angle else s.s3d_cone_outer_deg;
    const ov = if (std.math.isFinite(outer_volume_level)) outer_volume_level else s.s3d_cone_outer_vol;
    s.s3d_cone_inner_deg = ia;
    s.s3d_cone_outer_deg = oa;
    s.s3d_cone_outer_vol = ov;
    if (s.is_initialized) ma.ma_sound_set_cone(&s.sound, openmiles.coneRadFromDeg(ia), openmiles.coneRadFromDeg(oa), openmiles.clampUnit(ov));
}
pub fn AIL_set_sample_3D_distances(obj: ?*Sample, max_dist: f32, min_dist: f32, auto_3D_wet_atten: i32) callconv(.winapi) void {
    const s = obj orelse return;
    s.s3d_auto_atten = auto_3D_wet_atten; // SDK stores S3D.auto_3D_atten verbatim
    // SDK (m3d.cpp) swaps the pair when min > max so min_dist <= max_dist;
    // miniaudio's attenuation is undefined for min > max. A non-finite bound
    // fails that comparison both ways and would store verbatim: keep the
    // current bound per axis (as the cone setter does), then order the pair.
    var lo = if (std.math.isFinite(min_dist)) min_dist else s.s3d_min_dist;
    var hi = if (std.math.isFinite(max_dist)) max_dist else s.s3d_max_dist;
    if (lo > hi) std.mem.swap(f32, &lo, &hi);
    // S3D struct is the source of truth (round-trips even before init).
    s.s3d_min_dist = lo;
    s.s3d_max_dist = hi;
    if (s.is_initialized) {
        ma.ma_sound_set_min_distance(&s.sound, lo);
        ma.ma_sound_set_max_distance(&s.sound, hi);
    }
}
pub fn AIL_update_sample_3D_position(obj: ?*Sample, dt_ms: f32) callconv(.winapi) void {
    const s = obj orelse return;
    if (!std.math.isFinite(dt_ms)) return; // NaN/Inf guard
    // SDK m3d.cpp: S3D.position += velocity * dt, velocity already per-ms
    // (dX_per_ms), so dt is NOT converted to seconds. Skipped when velocity is
    // ~0; applied via the position API (stores S3D.position, drives ma_sound).
    const vx = s.s3d_vel[0];
    const vy = s.s3d_vel[1];
    const vz = s.s3d_vel[2];
    const eps: f32 = openmiles.mss_epsilon;
    if (@abs(vx) < eps and @abs(vy) < eps and @abs(vz) < eps) return;
    // Saturate like Sample3D.advancePositionUnchecked: finite velocity * dt
    // can overflow to Inf, which the setter would store and return verbatim.
    AIL_set_sample_3D_position(s, openmiles.finiteSaturated(s.s3d_pos[0] + vx * dt_ms), openmiles.finiteSaturated(s.s3d_pos[1] + vy * dt_ms), openmiles.finiteSaturated(s.s3d_pos[2] + vz * dt_ms));
}

pub fn AIL_sample_3D_position(obj: ?*Sample, x: ?*f32, y: ?*f32, z: ?*f32) callconv(.winapi) i32 {
    const s = obj orelse return 0;
    // SDK returns S->S3D.position verbatim (valid pre-init); our field is in
    // MSS space, so no Z flip.
    if (x) |p| p.* = s.s3d_pos[0];
    if (y) |p| p.* = s.s3d_pos[1];
    if (z) |p| p.* = s.s3d_pos[2];
    return s.is_3D; // SDK returns S->is_3D
}
pub fn AIL_sample_3D_velocity(obj: ?*Sample, dx: ?*f32, dy: ?*f32, dz: ?*f32) callconv(.winapi) void {
    const s = obj orelse return;
    if (dx) |p| p.* = s.s3d_vel[0]; // SDK returns S->S3D.velocity verbatim
    if (dy) |p| p.* = s.s3d_vel[1];
    if (dz) |p| p.* = s.s3d_vel[2];
}
pub fn AIL_sample_3D_orientation(obj: ?*Sample, fx: ?*f32, fy: ?*f32, fz: ?*f32, ux: ?*f32, uy: ?*f32, uz: ?*f32) callconv(.winapi) void {
    const s = obj orelse return;
    // Return the stored, normalized face & up exactly as the SDK does.
    if (fx) |p| p.* = s.s3d_face[0];
    if (fy) |p| p.* = s.s3d_face[1];
    if (fz) |p| p.* = s.s3d_face[2];
    if (ux) |p| p.* = s.s3d_up[0];
    if (uy) |p| p.* = s.s3d_up[1];
    if (uz) |p| p.* = s.s3d_up[2];
}
pub fn AIL_sample_3D_cone(obj: ?*Sample, inner_angle: ?*f32, outer_angle: ?*f32, outer_volume_level: ?*f32) callconv(.winapi) void {
    const s = obj orelse return;
    // SDK returns DIAMS_TO_DEGS(S3D.inner/outer_angle) and S3D.outer_volume
    // verbatim: the degrees / gain the app set (valid pre-init).
    if (inner_angle) |p| p.* = s.s3d_cone_inner_deg;
    if (outer_angle) |p| p.* = s.s3d_cone_outer_deg;
    if (outer_volume_level) |p| p.* = s.s3d_cone_outer_vol;
}
pub fn AIL_sample_3D_distances(obj: ?*Sample, max_dist: ?*f32, min_dist: ?*f32, auto_3D_wet_atten: ?*i32) callconv(.winapi) void {
    const s = obj orelse return;
    // SDK returns S->S3D.max_dist/min_dist/auto_3D_atten verbatim (valid pre-init).
    if (max_dist) |p| p.* = s.s3d_max_dist;
    if (min_dist) |p| p.* = s.s3d_min_dist;
    if (auto_3D_wet_atten) |p| p.* = s.s3d_auto_atten;
}

// --- Unified sample volume / pan / reverb / low-pass (reuse v6 engine) --------

pub fn AIL_set_sample_volume_levels(s_opt: ?*Sample, left_level: f32, right_level: f32) callconv(.winapi) void {
    const s = s_opt orelse return;
    s.setVolumeLevels(left_level, right_level);
}
pub fn AIL_sample_volume_levels(s_opt: ?*Sample, left_level: ?*f32, right_level: ?*f32) callconv(.winapi) void {
    const s = s_opt orelse return;
    // SDK returns left_volume/right_volume verbatim (the front pair).
    if (left_level) |p| p.* = s.v51_levels[0];
    if (right_level) |p| p.* = s.v51_levels[1];
}
pub fn AIL_sample_volume_pan(s_opt: ?*Sample, volume: ?*f32, pan: ?*f32) callconv(.winapi) void {
    const s = s_opt orelse return;
    // The exact 0..1 volume/pan the app set (the SDK getter inverts the gain
    // curve and returns save_pan), NOT the internal balance pan, and not
    // quantized through the i32 0..127 fields.
    if (volume) |p| p.* = s.save_vol_f;
    if (pan) |p| p.* = s.save_pan_f;
}
pub fn AIL_set_sample_low_pass_cut_off(s_opt: ?*Sample, channel: i32, cut_off: f32) callconv(.winapi) void {
    _ = channel;
    const s = s_opt orelse return;
    // cut_off is MSS's normalized 0..1 cutoff (not Hz); the engine converts.
    s.setLowPassNormalized(cut_off);
}
pub fn AIL_sample_low_pass_cut_off(s_opt: ?*Sample, channel: i32) callconv(.winapi) f32 {
    _ = channel;
    // SDK (wavefile.cpp) returns 1.0 (fully open) for a null handle or no
    // active low-pass, never 0.
    const s = s_opt orelse return 1.0;
    return s.low_pass_cutoff_norm;
}
pub fn AIL_set_sample_reverb_levels(s_opt: ?*Sample, dry_level: f32, wet_level: f32) callconv(.winapi) void {
    const s = s_opt orelse return;
    // SDK (AIL_API_set_sample_reverb_levels) stores dry and wet verbatim
    // (independent, need not sum to 1) for the getter. Drive the engine with a
    // clamped wet, then store the verbatim wet.
    s.setReverbLevels(dry_level, wet_level);
}
pub fn AIL_sample_reverb_levels(s_opt: ?*Sample, dry_level: ?*f32, wet_level: ?*f32) callconv(.winapi) void {
    // SDK (wavefile.cpp AIL_API_sample_reverb_levels): unlike the volume
    // getters, a null handle writes 0.0 to both out-params.
    const s = s_opt orelse {
        if (dry_level) |p| p.* = 0.0;
        if (wet_level) |p| p.* = 0.0;
        return;
    };
    if (dry_level) |p| p.* = s.reverb_dry_level;
    if (wet_level) |p| p.* = s.reverb_level;
}
pub fn AIL_set_sample_info(s_opt: ?*Sample, info: *const AILSOUNDINFO) callconv(.winapi) i32 {
    openmiles.clearLastError();
    const s = s_opt orelse {
        openmiles.setLastError("AIL_set_sample_info: sample is null");
        return 0;
    }; // SDK (wavefile.cpp): 0 on null S/info
    // Channel-count selection mirrors AIL_API_set_sample_info (verified by
    // disassembling 7.0k vs 8.0e/9.1d). The arm is chosen at compile time from
    // the AILSOUNDINFO shape: v8/v9 add a `channel_mask` field, v7 and earlier
    // do not.
    //   v8/v9: count = max(1, channels), no reduction to mono/stereo.
    //   v7 and earlier: stereo only when channels==2, else mono (>2 channels
    //          becomes mono, NOT stereo).
    const ch: u16 = blk: {
        if (@hasField(AILSOUNDINFO, "channel_mask")) {
            const want = @max(@as(i32, 1), @min(info.channels, 0xFFFF));
            break :blk @intCast(want);
        }
        break :blk if (info.channels == 2) 2 else 1;
    };
    const bits: u16 = if (info.bits == 8) 8 else 16;
    s.pcm_format = .{ .channels = ch, .bits = bits };
    if (@hasField(AILSOUNDINFO, "channel_mask")) s.channel_mask = info.channel_mask;
    return 1; // success (the miniaudio mixer accepts any PCM/ADPCM format we set)
}

// Obstruction / occlusion / exclusion: Sample3D semantics on the unified
// handle. Obstruction and exclusion are stored only (never read into a gain);
// occlusion also drives the low-pass cutoff, below.
pub fn AIL_set_sample_obstruction(s_opt: ?*Sample, obstruction: f32) callconv(.winapi) void {
    const s = s_opt orelse return;
    s.v7_obstruction = obstruction; // SDK (m3d.cpp) stores verbatim, no clamp
}
pub fn AIL_sample_obstruction(s_opt: ?*Sample) callconv(.winapi) f32 {
    const s = s_opt orelse return 0;
    return s.v7_obstruction;
}
pub fn AIL_set_sample_occlusion(s_opt: ?*Sample, occlusion: f32) callconv(.winapi) void {
    const s = s_opt orelse return;
    s.v7_occlusion = occlusion; // SDK (m3d.cpp) stores verbatim, no clamp
    // MSS (m3d.cpp AIL_API_set_sample_occlusion) sets the low-pass cutoff to
    // (1-occlusion)+0.01, so occluded sources are muffled, not just tracked.
    s.setLowPassNormalized((1.0 - s.v7_occlusion) + 0.01);
}
pub fn AIL_sample_occlusion(s_opt: ?*Sample) callconv(.winapi) f32 {
    const s = s_opt orelse return 0;
    return s.v7_occlusion;
}
pub fn AIL_set_sample_exclusion(s_opt: ?*Sample, exclusion: f32) callconv(.winapi) void {
    const s = s_opt orelse return;
    s.v7_exclusion = exclusion; // SDK (m3d.cpp) stores verbatim, no clamp
}
pub fn AIL_sample_exclusion(s_opt: ?*Sample) callconv(.winapi) f32 {
    const s = s_opt orelse return 0;
    return s.v7_exclusion;
}

// --- Listener (reuse the engine's miniaudio listener) ------------------------

pub fn AIL_listener_3D_position(dig_opt: ?*DigitalDriver, x: ?*f32, y: ?*f32, z: ?*f32) callconv(.winapi) void {
    const d = dig_opt orelse return;
    const v = d.getListenerPosition();
    if (x) |p| p.* = v.x;
    if (y) |p| p.* = v.y;
    if (z) |p| p.* = v.z;
}
pub fn AIL_listener_3D_velocity(dig_opt: ?*DigitalDriver, dx: ?*f32, dy: ?*f32, dz: ?*f32) callconv(.winapi) void {
    const d = dig_opt orelse return;
    const v = d.getListenerVelocity();
    if (dx) |p| p.* = v.x;
    if (dy) |p| p.* = v.y;
    if (dz) |p| p.* = v.z;
}
pub fn AIL_listener_3D_orientation(dig_opt: ?*DigitalDriver, fx: ?*f32, fy: ?*f32, fz: ?*f32, ux: ?*f32, uy: ?*f32, uz: ?*f32) callconv(.winapi) void {
    const d = dig_opt orelse return;
    const face = d.getListenerDirection();
    const up = d.getListenerWorldUp();
    if (fx) |p| p.* = face.x;
    if (fy) |p| p.* = face.y;
    if (fz) |p| p.* = face.z;
    if (ux) |p| p.* = up.x;
    if (uy) |p| p.* = up.y;
    if (uz) |p| p.* = up.z;
}
pub fn AIL_set_listener_3D_velocity_vector(dig_opt: ?*DigitalDriver, dx: f32, dy: f32, dz: f32) callconv(.winapi) void {
    const d = dig_opt orelse return;
    d.setListenerVelocity(dx, dy, dz);
}
pub fn AIL_update_listener_3D_position(dig_opt: ?*DigitalDriver, dt_ms: f32) callconv(.winapi) void {
    const dig = dig_opt orelse return;
    if (!std.math.isFinite(dt_ms)) return; // NaN/Inf guard
    // SDK m3d.cpp: listener velocity is per-ms, so position += velocity * dt_ms
    // (NOT dt/1000); early-out when velocity is ~0.
    const v = dig.getListenerVelocity();
    const eps: f32 = openmiles.mss_epsilon;
    if (@abs(v.x) < eps and @abs(v.y) < eps and @abs(v.z) < eps) return;
    const p = dig.getListenerPosition();
    dig.setListenerPosition(openmiles.finiteSaturated(p.x + v.x * dt_ms), openmiles.finiteSaturated(p.y + v.y * dt_ms), openmiles.finiteSaturated(p.z + v.z * dt_ms));
}

// --- Master volume / reverb / room (reuse DigitalDriver) ---------------------

pub fn AIL_digital_master_volume_level(dig_opt: ?*DigitalDriver) callconv(.winapi) f32 {
    const d = dig_opt orelse return 0;
    return d.getMasterVolume();
}
pub fn AIL_set_digital_master_volume_level(dig_opt: ?*DigitalDriver, master_volume: f32) callconv(.winapi) void {
    const d = dig_opt orelse return;
    // SDK (genericdig.cpp AIL_API_set_digital_master_volume_level): stores
    // `dig->master_volume = master_volume` VERBATIM; only the hardware mix is
    // clamped downstream. The getter returns the raw field, so clamping here
    // would break the round-trip for out-of-range values.
    d.setMasterVolume(master_volume);
}
pub fn AIL_set_digital_master_reverb(dig_opt: ?*DigitalDriver, bus_index: i32, reverb_decay_time: f32, reverb_predelay: f32, reverb_damping: f32) callconv(.winapi) void {
    _ = bus_index;
    const d = dig_opt orelse return;
    d.setV7MasterReverbDecay(reverb_decay_time);
    d.setV7MasterReverbPredelay(reverb_predelay);
    d.setV7MasterReverbDamping(reverb_damping);
}
pub fn AIL_digital_master_reverb(dig_opt: ?*DigitalDriver, bus_index: i32, reverb_time: ?*f32, reverb_predelay: ?*f32, reverb_damping: ?*f32) callconv(.winapi) void {
    _ = bus_index;
    const d = dig_opt orelse return;
    if (reverb_time) |p| p.* = d.v7MasterReverbDecay();
    if (reverb_predelay) |p| p.* = d.v7MasterReverbPredelay();
    if (reverb_damping) |p| p.* = d.v7MasterReverbDamping();
}
pub fn AIL_set_digital_master_reverb_levels(dig_opt: ?*DigitalDriver, bus_index: i32, dry_level: f32, wet_level: f32) callconv(.winapi) void {
    _ = bus_index;
    const d = dig_opt orelse return;
    d.setV7MasterReverbDry(dry_level);
    d.setV7MasterReverbWet(wet_level);
}
pub fn AIL_digital_master_reverb_levels(dig_opt: ?*DigitalDriver, bus_index: i32, dry_level: ?*f32, wet_level: ?*f32) callconv(.winapi) void {
    _ = bus_index;
    const d = dig_opt orelse return;
    if (dry_level) |p| p.* = d.v7MasterReverbDry();
    if (wet_level) |p| p.* = d.v7MasterReverbWet();
}
pub fn AIL_set_room_type(dig_opt: ?*DigitalDriver, bus_index: i32, room_type: i32) callconv(.winapi) void {
    _ = bus_index;
    const d = dig_opt orelse return;
    // SDK m3d.cpp: dig->reverb[0].room_type = EAX_room_type (stored verbatim).
    d.v7_room_type.store(room_type, .release);
    // Software-reverb path: apply the EAX preset to the master reverb so the
    // master_reverb / master_reverb_levels getters reflect the room.
    //   dry = 1.0, wet = rooms[rt].level, decay/predelay/damping = rooms[rt].*
    // The SDK indexes rooms[EAX_room_type] unchecked; we bounds-check (the
    // fuzzer drives it out of range).
    if (room_type >= 0 and room_type < eax_rooms.len) {
        const r = eax_rooms[@intCast(room_type)];
        d.setV7MasterReverbDry(1.0);
        d.setV7MasterReverbWet(r.level);
        d.setV7MasterReverbDecay(r.time);
        d.setV7MasterReverbPredelay(r.predelay);
        d.setV7MasterReverbDamping(r.damping);
    }
}
pub fn AIL_room_type(dig_opt: ?*DigitalDriver, bus_index: i32) callconv(.winapi) i32 {
    _ = bus_index;
    const d = dig_opt orelse return 0;
    return d.v7_room_type.load(.acquire);
}

// --- Redbook volume (reuse) --------------------------------------------------

// SDK: F32 AIL_redbook_set_volume_level(HREDBOOK, F32 volume) returns the
// PREVIOUS level (F32 in ST(0)); void would leave the caller's float undefined.
pub fn AIL_redbook_set_volume_level(hand: ?*Redbook, volume: f32) callconv(.winapi) f32 {
    const rb = hand orelse return 0;
    const old = @as(f32, @floatFromInt(rb.volume)) / 127.0;
    // NaN fails safe to silence; clamp() alone maps NaN to full volume.
    const cv = openmiles.clampUnitOr(volume, 0.0);
    rb.volume = @intCast(openmiles.unitToMidi127(cv));
    return old;
}
pub fn AIL_redbook_volume_level(hand: ?*Redbook) callconv(.winapi) f32 {
    const rb = hand orelse return 0;
    return @as(f32, @floatFromInt(rb.volume)) / 127.0;
}

// --- Quick API extras (reuse) ------------------------------------------------

pub fn AIL_quick_set_low_pass_cut_off(audio: ?*Sample, channel: i32, cut_off: f32) callconv(.winapi) void {
    AIL_set_sample_low_pass_cut_off(audio, channel, cut_off);
}
pub fn AIL_quick_set_reverb_levels(audio: ?*Sample, dry_level: f32, wet_level: f32) callconv(.winapi) void {
    AIL_set_sample_reverb_levels(audio, dry_level, wet_level);
}

// --- Stream/DLS handle bridges ----------------------------------------------

pub fn AIL_stream_sample_handle(stream: ?*Sample) callconv(.winapi) ?*anyopaque {
    return @ptrCast(stream); // a stream IS a Sample in OpenMiles
}
pub fn AIL_DLS_sample_handle(dls: ?*MidiDriver) callconv(.winapi) ?*anyopaque {
    const d = dls orelse return null;
    // The DLS "sample" is the loaded SoundFont the driver renders MIDI through.
    return @ptrCast(d.currentSoundfont());
}

// --- find_filter (reuse the built-in filter provider) ------------------------

pub fn AIL_find_filter(name: [*:0]const u8, ret: ?*?*openmiles.Provider) callconv(.winapi) i32 {
    // Lookup by name: an unknown name fails, which callers check before
    // passing the provider to AIL_open_filter.
    const p = openmiles.startupProvider();
    if (p == null) {
        if (ret) |rp| rp.* = null;
        return 0;
    }
    // Identity compare per textkey, as bank/event/filter names: a
    // differently cased or decomposed spelling of the enumerated name
    // finds the same filter, where byte equality missed it.
    if (!openmiles.textkey.eqlFolded(openmiles.boundedCString(name, openmiles.max_caller_string_bytes) orelse {
        if (ret) |rp| rp.* = null;
        return 0;
    }, std.mem.span(openmiles.builtin_filter_name))) {
        if (ret) |rp| rp.* = null;
        return 0;
    }
    if (ret) |rp| rp.* = p;
    return 1;
}

// SDK returns S32 (integer percent in EAX), not F32. No driver argument: the
// estimate covers the primary digital driver, as AIL_digital_CPU_percent
// scales. No opened driver means no load.
pub fn AIL_background_CPU_percent() callconv(.winapi) i32 {
    const driver = openmiles.lastDigitalDriver() orelse return 0;
    return driver.cpuPercent();
}

// --- v7 subsystems with no engine equivalent -------------------------------
// Output-filter providers and pipeline-stage processors return defaults so v7
// titles link and run. The processor queries read back the callback the
// AIL_set_*_processor setters (api/digital.zig) store per stage, clamping the
// stage as the setters do.

pub fn AIL_sample_processor(s_opt: ?*Sample, pipeline_stage: i32) callconv(.winapi) ?*anyopaque {
    const s = s_opt orelse return null;
    const idx: usize = @intCast(@min(@max(pipeline_stage, 0), 1));
    return @ptrFromInt(s.sample_processors[idx].load(.acquire));
}
pub fn AIL_digital_driver_processor(dig_opt: ?*DigitalDriver, pipeline_stage: i32) callconv(.winapi) ?*anyopaque {
    const driver = dig_opt orelse return null;
    const idx: usize = @intCast(@min(@max(pipeline_stage, 0), 1));
    return @ptrFromInt(driver.driver_processors[idx].load(.acquire));
}
pub fn AIL_sample_stage_attribute(s_opt: ?*Sample, name: [*:0]const u8, val: *anyopaque) callconv(.winapi) void {
    // No stage slot: the attached filter is the only stage with attributes
    // in this build (see AIL_enumerate_sample_stage_properties in
    // api/v8.zig), so this reads exactly like AIL_filter_sample_attribute.
    const s = s_opt orelse return;
    const out: *f32 = @ptrCast(@alignCast(val));
    out.* = s.filterAttribute(openmiles.boundedCString(name, openmiles.max_caller_string_bytes) orelse {
        out.* = 0.0;
        return;
    });
}
pub fn AIL_set_sample_stage_preference(s_opt: ?*Sample, name: [*:0]const u8, val: *const anyopaque) callconv(.winapi) void {
    const s = s_opt orelse return;
    const v: *const f32 = @ptrCast(@alignCast(val));
    s.setFilterAttribute(openmiles.boundedCString(name, openmiles.max_caller_string_bytes) orelse return, v.*);
}
pub fn AIL_enumerate_sample_stage_attributes(s_opt: ?*Sample, next: *?*anyopaque, dest: *anyopaque) callconv(.winapi) i32 {
    // A sample with an attached filter enumerates its Cutoff/Order, as
    // AIL_enumerate_filter_sample_attributes does; any other sample (or a
    // null argument) has no stage attributes and the walk ends cleared.
    const s = s_opt orelse {
        next.* = null;
        return 0;
    };
    if (s.attached_filter == null) {
        next.* = null;
        return 0;
    }
    const names = [_][*:0]const u8{ "Cutoff", "Order" };
    const idx: usize = openmiles.enumCursorIndex(next.*);
    if (idx < names.len) {
        const out: *[*:0]const u8 = @ptrCast(@alignCast(dest));
        out.* = names[idx];
        next.* = @ptrFromInt(idx + 1);
        return 1;
    }
    next.* = null;
    return 0;
}
// Logical output channels the routing tables cover: the widest DirectSound
// speaker config (speaker.max_logical_channels), the width of the
// channel-level matrix and speaker-order rows below.
const max_logical_channels = speaker.max_logical_channels;

// Number of source channels carried by the sample (S->n_channels).
fn sampleSourceChannels(s: *Sample) u32 {
    if (s.pcm_format) |f| return @max(1, f.channels);
    if (s.decoder) |d| return @max(1, @as(u32, d.outputChannels));
    return 1;
}
// speaker_enum_to_source_chan (wavefile.cpp): the source channel carrying an
// MSS_SPEAKER, from channel_mask: the Nth set bit maps to source N. `routed`
// is `@min(sampleSourceChannels(s), max_logical_channels)`, computed once by
// the caller (the channel-level walks call this per entry).
fn srcChanOfRouted(s: *Sample, spk: i32, routed: u32) i32 {
    if (spk < 0 or spk > 31) return -1;
    const bit = @as(u32, 1) << @intCast(spk);
    if (s.channel_mask & bit == 0) return -1;
    const idx: u32 = @popCount(s.channel_mask & (bit - 1));
    // The channel-level matrix is [9][9]: source lanes beyond it are unroutable
    // even when set_sample_info accepted a wider channel count.
    return if (idx >= routed) -1 else @intCast(idx);
}
// Default mono/stereo routing (set_user_channel_defaults) used until the matrix
// is explicitly set: stereo source is identity; mono source feeds outputs 0 & 1.
// `src_ch` is sampleSourceChannels(s), hoisted by the caller's loop.
fn defaultChannelLevelCh(src_ch: u32, dest: usize, src: usize) f32 {
    if (src_ch >= 2) return if (dest < 2 and dest == src) 1.0 else 0.0;
    return if (src == 0 and dest < 2) 1.0 else 0.0;
}
// Logical output channels of a sample's own driver engine, capped at the
// routing-table width. Captured once at init (DigitalDriver.engine_channels):
// the engine's count is fixed for its life.
fn logicalChannels(driver: *DigitalDriver) usize {
    return @min(@as(usize, driver.engine_channels), max_logical_channels);
}
// Driver channel for speaker `spk` in a routing row, or -1 out of range.
fn routedChannel(row: [speaker.spk_count]i8, spk: i32) i32 {
    if (spk < 0 or spk > speaker.SPK_MAX_INDEX) return -1;
    return row[@intCast(spk)];
}
pub fn AIL_sample_channel_levels(s_opt: ?*Sample, src: ?*const anyopaque, dst: ?*const anyopaque, levels: ?*f32, n_levels: i32) callconv(.winapi) void {
    const s = s_opt orelse return;
    const src_idx: [*]const i32 = @ptrCast(@alignCast(src orelse return));
    const dst_idx: [*]const i32 = @ptrCast(@alignCast(dst orelse return));
    const lv: [*]f32 = @ptrCast(@alignCast(levels orelse return));
    if (n_levels <= 0) return;
    const row = speaker.output_speaker_index[logicalChannels(s.driver)];
    // Cap the walk at the channel-matrix width: an uncapped count reads
    // src_idx/dst_idx/levels past an array sized to the SDK's speaker/channel
    // range before the per-entry range checks below can skip it.
    const n_capped: usize = @min(@as(usize, @intCast(n_levels)), max_logical_channels);
    const src_ch = sampleSourceChannels(s);
    const routed: u32 = @intCast(@min(src_ch, max_logical_channels));
    var i: usize = 0;
    while (i < n_capped) : (i += 1) {
        const sc = srcChanOfRouted(s, src_idx[i], routed);
        const dspk = dst_idx[i];
        const dc: i32 = routedChannel(row, dspk);
        if (sc < 0 or dc < 0) {
            lv[i] = 0.0;
            continue;
        }
        lv[i] = if (s.user_channel_levels_set) s.user_channel_levels[@intCast(dc)][@intCast(sc)] else defaultChannelLevelCh(src_ch, @intCast(dc), @intCast(sc));
    }
}
pub fn AIL_set_sample_channel_levels(s_opt: ?*Sample, src: ?*const anyopaque, dst: ?*const anyopaque, levels: ?*const f32, n_levels: i32) callconv(.winapi) void {
    const s = s_opt orelse return;
    // SDK: null source/dest/levels resets the matrix to the channel defaults.
    if (src == null or dst == null or levels == null) {
        s.user_channel_levels_set = false;
        return;
    }
    const src_idx: [*]const i32 = @ptrCast(@alignCast(src.?));
    const dst_idx: [*]const i32 = @ptrCast(@alignCast(dst.?));
    const lv: [*]const f32 = @ptrCast(@alignCast(levels.?));
    if (n_levels <= 0) return;
    // Materialize the current defaults before the first explicit edit so
    // unspecified entries keep their default routing.
    if (!s.user_channel_levels_set) {
        const src_ch = sampleSourceChannels(s);
        for (0..max_logical_channels) |d| for (0..max_logical_channels) |c| {
            s.user_channel_levels[d][c] = defaultChannelLevelCh(src_ch, d, c);
        };
        s.user_channel_levels_set = true;
    }
    const row = speaker.output_speaker_index[logicalChannels(s.driver)];
    // Cap as the getter above does.
    const n_capped: usize = @min(@as(usize, @intCast(n_levels)), max_logical_channels);
    const routed: u32 = @intCast(@min(sampleSourceChannels(s), max_logical_channels));
    var i: usize = 0;
    while (i < n_capped) : (i += 1) {
        const sc = srcChanOfRouted(s, src_idx[i], routed);
        const dspk = dst_idx[i];
        const dc: i32 = routedChannel(row, dspk);
        if (sc < 0 or dc < 0) continue;
        s.user_channel_levels[@intCast(dc)][@intCast(sc)] = lv[i];
    }
}
pub fn AIL_listener_relative_receiver_array(dig_opt: ?*DigitalDriver, n_receivers: ?*i32) callconv(.winapi) ?*anyopaque {
    _ = dig_opt orelse {
        if (n_receivers) |p| p.* = 0;
        return null;
    };
    d3d_config_mutex.lockUncancelable(openmiles.io);
    const n_now = g_n_receiver_specs;
    d3d_config_mutex.unlock(openmiles.io);
    if (n_receivers) |p| p.* = n_now;
    return @ptrCast(&g_receiver_specs[0]); // SDK returns dig->D3D.receiver_specifications
}
pub fn AIL_set_listener_relative_receiver_array(dig_opt: ?*DigitalDriver, array: ?*anyopaque, n_receivers: i32) callconv(.winapi) void {
    // SDK (wavefile.cpp): clamp to MAX_RECEIVER_SPECS, store the count, and copy
    // the receiver specs in. A null driver is a no-op.
    _ = dig_opt orelse return;
    const n: i32 = @min(@max(n_receivers, 0), MAX_RECEIVER_SPECS);
    // Count and copy under one lock: publishing the count before the copy
    // (or interleaved with another setter's copy) exposes torn specs.
    d3d_config_mutex.lockUncancelable(openmiles.io);
    defer d3d_config_mutex.unlock(openmiles.io);
    g_n_receiver_specs = n;
    if (n > 0) {
        if (array) |a| {
            const src: [*]const MSS_RECEIVER_LIST = @ptrCast(@alignCast(a));
            @memcpy(g_receiver_specs[0..@intCast(n)], src[0..@intCast(n)]);
        } else {
            g_n_receiver_specs = 0; // null array with a positive count = nothing stored
        }
    }
}
pub const MSSVECTOR3D = extern struct { x: f32, y: f32, z: f32 };
// MSS_RECEIVER_LIST (mss.h): one listener-relative receiver direction. No
// pointer fields, so its 88-byte layout is identical on 32- and 64-bit.
pub const MSS_RECEIVER_LIST = extern struct {
    direction: MSSVECTOR3D = .{ .x = 0, .y = 0, .z = 0 },
    speaker_index: [9]i32 = @splat(0), // MAX_SPEAKERS
    speaker_level: [9]f32 = @splat(0),
    n_speakers_affected: i32 = 0,
};
comptime {
    // AIL_set/listener_relative_receiver_array exchange this struct with the
    // caller: its 88-byte size (MSSVECTOR3D + 2*MAX_SPEAKERS[9] arrays + S32)
    // and mss.h field order are ABI, locked here.
    if (@sizeOf(MSS_RECEIVER_LIST) != 88) @compileError("MSS_RECEIVER_LIST must be 88 bytes (vec3 + 9+9 + S32)");
    const field_names = @typeInfo(MSS_RECEIVER_LIST).@"struct".field_names;
    const order = [_][]const u8{ "direction", "speaker_index", "speaker_level", "n_speakers_affected" };
    if (field_names.len != order.len) @compileError("MSS_RECEIVER_LIST field count drifted");
    for (order, 0..) |fname, i| {
        if (!std.mem.eql(u8, field_names[i], fname)) @compileError("MSS_RECEIVER_LIST field order drifted at " ++ fname);
    }
}
const MAX_RECEIVER_SPECS: i32 = 32;
var g_receiver_specs: [32]MSS_RECEIVER_LIST = @splat(.{}); // dig->D3D.receiver_specifications
var g_n_receiver_specs: i32 = 0;
// Default stereo speaker layout (mssdig.cpp): left-handed frame (face=+Z,
// right=+X, up=+Y), speakers at ±45° -> x=∓1/√2, z=1/√2. Mutable storage so the
// returned pointer matches the SDK's driver-owned (writable) array.
const rsqrtf: f32 = 0.707106781;
// MAX_SPEAKERS positions; [0]/[1] default to the stereo ±45° layout, the rest 0.
var g_speaker_positions = [_]MSSVECTOR3D{
    .{ .x = -rsqrtf, .y = 0.0, .z = rsqrtf }, // front-left
    .{ .x = rsqrtf, .y = 0.0, .z = rsqrtf }, // front-right
} ++ @as([7]MSSVECTOR3D, @splat(.{ .x = 0, .y = 0, .z = 0 }));
var g_falloff_power: f32 = 1.0; // D3D.falloff_power, set/queried via the pair below
pub fn AIL_speaker_configuration(dig_opt: ?*DigitalDriver, n_physical: ?*i32, n_logical: ?*i32, falloff_power: ?*f32, channel_spec: ?*anyopaque) callconv(.winapi) ?*MSSVECTOR3D {
    _ = dig_opt orelse return null; // SDK (wavefile.cpp): NULL dig -> NULL
    _ = channel_spec;
    if (n_physical) |p| p.* = 2;
    if (n_logical) |p| p.* = 2;
    d3d_config_mutex.lockUncancelable(openmiles.io);
    const power_now = g_falloff_power;
    d3d_config_mutex.unlock(openmiles.io);
    if (falloff_power) |p| p.* = power_now;
    return &g_speaker_positions[0]; // SDK returns dig->D3D.speaker_positions
}
pub fn AIL_set_speaker_configuration(dig_opt: ?*DigitalDriver, array: ?*anyopaque, n_channels: i32, falloff_power: f32) callconv(.winapi) void {
    // SDK (wavefile.cpp): store falloff_power, then copy the first n_channels
    // speaker positions (any beyond n_channels keep their current values). A
    // null array / 0 count changes only the falloff power.
    _ = dig_opt orelse return;
    d3d_config_mutex.lockUncancelable(openmiles.io);
    defer d3d_config_mutex.unlock(openmiles.io);
    g_falloff_power = falloff_power;
    if (array) |a| {
        if (n_channels > 0) {
            const pos: [*]const MSSVECTOR3D = @ptrCast(@alignCast(a));
            const n: usize = @min(@as(usize, @intCast(n_channels)), g_speaker_positions.len);
            @memcpy(g_speaker_positions[0..n], pos[0..n]);
        }
    }
}
// The inverse routing table lives in utils/speaker.zig beside the forward
// map it inverts (openmiles.speaker.output_speaker_order).
var g_speaker_wet_reverb: [9]f32 = @splat(1.0); // D3D.speaker_wet_reverb_response
var g_speaker_dry_reverb: [9]f32 = @splat(1.0); // D3D.speaker_dry_reverb_response
pub fn AIL_speaker_reverb_levels(dig_opt: ?*DigitalDriver, wet_array: ?*?*f32, dry_array: ?*?*f32, speaker_index_array: ?*?*const anyopaque) callconv(.winapi) i32 {
    // SDK (wavefile.cpp): hand back pointers to the driver's per-speaker wet/dry
    // reverb response arrays and the speaker order, returning the channel count.
    const d = dig_opt orelse return 0;
    const logical = logicalChannels(d);
    if (logical == 0) return 0;
    d3d_config_mutex.lockUncancelable(openmiles.io);
    defer d3d_config_mutex.unlock(openmiles.io);
    if (speaker_index_array) |p| p.* = @ptrCast(&speaker.output_speaker_order[logical][0]);
    if (wet_array) |p| p.* = &g_speaker_wet_reverb[0];
    if (dry_array) |p| p.* = &g_speaker_dry_reverb[0];
    return @intCast(logical);
}
pub fn AIL_set_speaker_reverb_levels(dig_opt: ?*DigitalDriver, wet_array: ?*const f32, dry_array: ?*const f32, speaker_index_array: ?*const anyopaque, n_levels: i32) callconv(.winapi) void {
    // SDK (wavefile.cpp): a null wet/speaker (resp. dry/speaker) array resets
    // that response to 1.0; a null speaker array returns after resetting; else
    // store per-speaker levels at the mapped driver channel.
    const d = dig_opt orelse return;
    const logical = logicalChannels(d);
    if (logical == 0) return;
    d3d_config_mutex.lockUncancelable(openmiles.io);
    defer d3d_config_mutex.unlock(openmiles.io);
    if (wet_array == null or speaker_index_array == null) {
        for (0..logical) |i| g_speaker_wet_reverb[i] = 1.0;
    }
    if (dry_array == null or speaker_index_array == null) {
        for (0..logical) |i| g_speaker_dry_reverb[i] = 1.0;
    }
    const spk = speaker_index_array orelse return;
    const spks: [*]const i32 = @ptrCast(@alignCast(spk));
    const n: usize = @min(@as(usize, @intCast(@max(n_levels, 0))), logical);
    const row = speaker.output_speaker_index[logical];
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const s = spks[i];
        const dch: i32 = routedChannel(row, s);
        if (dch < 0) continue;
        if (wet_array) |w| {
            const wp: [*]const f32 = @ptrCast(@alignCast(w));
            g_speaker_wet_reverb[@intCast(dch)] = wp[i];
        }
        if (dry_array) |dr| {
            const dp: [*]const f32 = @ptrCast(@alignCast(dr));
            g_speaker_dry_reverb[@intCast(dch)] = dp[i];
        }
    }
}
// Real MSS computes per-speaker gains for a positioned 3D source. That math has
// no miniaudio equivalent (ma_sound spatializes internally), so these report
// success and leave channel_levels untouched. Signature: v7 @56 (14 args), v8+
// @68 (adds listener up-vector + doppler velocity/shift).
pub fn AIL_calculate_3D_channel_levels(
    _: ?*DigitalDriver,
    _: ?*f32,
    _: ?*anyopaque,
    _: ?*anyopaque,
    _: ?*anyopaque,
    _: ?*anyopaque,
    _: f32,
    _: f32,
    _: f32,
    _: f32,
    _: f32,
    _: ?*anyopaque,
    _: ?*anyopaque,
    _: ?*anyopaque,
    _: f32,
    _: ?*anyopaque,
    doppler_shift: ?*f32,
) callconv(.winapi) i32 {
    if (doppler_shift) |p| p.* = 1.0; // no pitch shift
    return 0;
}
// v7 form: 14 args @56 (no listener up-vector / doppler). Exported as
// _AIL_calculate_3D_channel_levels@56 for v7 only.
pub fn AIL_calculate_3D_channel_levels_v7(
    dig: ?*DigitalDriver,
    channel_levels: ?*f32,
    speaker_array: ?*anyopaque,
    src_pos: ?*anyopaque,
    src_face: ?*anyopaque,
    src_up: ?*anyopaque,
    src_inner_angle: f32,
    src_outer_angle: f32,
    src_outer_volume: f32,
    src_max_dist: f32,
    src_min_dist: f32,
    listen_pos: ?*anyopaque,
    listen_face: ?*anyopaque,
    rolloff_factor: f32,
) callconv(.winapi) i32 {
    return AIL_calculate_3D_channel_levels(
        dig,
        channel_levels,
        speaker_array,
        src_pos,
        src_face,
        src_up,
        src_inner_angle,
        src_outer_angle,
        src_outer_volume,
        src_max_dist,
        src_min_dist,
        listen_pos,
        listen_face,
        null, // listener up-vector, added after v7
        rolloff_factor,
        null, // doppler velocity, added after v7
        null, // doppler shift, added after v7
    );
}
pub fn AIL_digital_output_filter(dig_opt: ?*DigitalDriver) callconv(.winapi) ?*anyopaque {
    _ = dig_opt;
    return null;
}
pub fn AIL_output_filter_driver_attribute(lib: ?*anyopaque, name: [*:0]const u8, val: *anyopaque) callconv(.winapi) void {
    _ = lib;
    _ = name;
    _ = val;
}
pub fn AIL_set_output_filter_driver_preference(lib: ?*anyopaque, name: [*:0]const u8, val: *const anyopaque) callconv(.winapi) void {
    _ = lib;
    _ = name;
    _ = val;
}
pub fn AIL_enumerate_output_filter_driver_attributes(lib: ?*anyopaque, next: *?*anyopaque, dest: *anyopaque) callconv(.winapi) i32 {
    _ = lib;
    _ = dest;
    next.* = null;
    return 0;
}
pub fn AIL_enumerate_output_filter_sample_attributes(lib: ?*anyopaque, next: *?*anyopaque, dest: *anyopaque) callconv(.winapi) i32 {
    _ = lib;
    _ = dest;
    next.* = null;
    return 0;
}
// SDK (mssutil.cpp / mss.h): `void AIL_inspect_MP3(...)` only populates the
// inspection state; AIL_enumerate_MP3_frames reports per-frame validity. An
// invalid image leaves the state zeroed.
pub fn AIL_inspect_MP3(inspection_state: ?*anyopaque, mp3_image: ?*anyopaque, image_size: i32) callconv(.winapi) void {
    const es: *openmiles.mp3.MP3_INFO = @ptrCast(@alignCast(inspection_state orelse return));
    const img: [*]u8 = @ptrCast(mp3_image orelse {
        es.* = .{};
        return;
    });
    if (image_size <= 0) {
        es.* = .{};
        return;
    }
    // Lying-length refusal as for every caller-sized image (AIL_file_type,
    // AIL_decompress_ASI): enumerateFrames slices ptr[0..bytes_left], so a size
    // past the load bound reads up to gigabytes past the caller's allocation.
    if (@as(u64, @intCast(image_size)) > openmiles.max_file_load_bytes) {
        es.* = .{};
        return;
    }
    openmiles.mp3.inspect(es, img, image_size);
}
pub fn AIL_enumerate_MP3_frames(inspection_state: ?*anyopaque) callconv(.winapi) i32 {
    const es: *openmiles.mp3.MP3_INFO = @ptrCast(@alignCast(inspection_state orelse return 0));
    return openmiles.mp3.enumerateFrames(es);
}
pub fn RIB_load_static_provider_library(main_fn: ?*anyopaque, description: [*:0]const u8) callconv(.winapi) ?*anyopaque {
    const fn_ptr = main_fn orelse return null;
    const rib_main: openmiles.RIB_Main_ptr = @ptrCast(@alignCast(fn_ptr));
    const fail_msg = "Failed to load static provider library";
    const provider = openmiles.Provider.init(openmiles.global_allocator.*) catch |err| {
        log("RIB_load_static_provider_library: allocation failed ({any})\n", .{err});
        openmiles.setLastError(fail_msg);
        return null;
    };
    var owned = true;
    defer if (owned) provider.deinit();
    // The provider's name is the caller's description; the static entry point
    // has no library path to take a basename from.
    const description_slice = openmiles.boundedCString(description, openmiles.max_caller_string_bytes) orelse {
        openmiles.setLastError(fail_msg);
        return null;
    };
    const name = openmiles.global_allocator.*.dupeSentinel(u8, description_slice, 0) catch {
        openmiles.setLastError(fail_msg);
        return null;
    };
    openmiles.global_allocator.*.free(provider.name);
    provider.name = name;
    const status = openmiles.callStaticRibMain(provider, rib_main, 1);
    if (status == 0) {
        log("RIB_load_static_provider_library: RIB_Main for '{s}' reported failure (returned 0)\n", .{description_slice});
        openmiles.setLastError(fail_msg);
        return null;
    }
    // Adopt into the application registry so enumeration and interface
    // lookups find it like a file-loaded provider. adoptPlugin frees the
    // provider on failure, so disarm the errdefer first to avoid a double free.
    owned = false;
    if (!openmiles.adoptPlugin(provider, null)) {
        openmiles.setLastError(fail_msg);
        return null;
    }
    return @ptrCast(provider);
}
pub fn RIB_MAIN(self: ?*anyopaque, dll_name: [*:0]const u8) callconv(.winapi) i32 {
    _ = self;
    _ = dll_name;
    return 0;
}

// v7/v8 ABI: the master-reverb, room-type and low-pass-cutoff calls predate the
// v9 bus mixer and lack the bus_index/channel second argument v9 inserted.
// These narrower variants forward to the v9 implementations on bus/channel 0;
// the v9 build exports the wider forms above. Export ranges differ per call
// (follow the export table, not v7..v8): master-reverb 6.5..8.x (ver 65..80),
// room-type v7..8.x (ver 70..80), low-pass cutoff 6.5..7.0 (ver 65..70; 8.0
// renamed it to the v9 wide form).
pub fn AIL_room_type_v7(dig_opt: ?*DigitalDriver) callconv(.winapi) i32 {
    return AIL_room_type(dig_opt, 0);
}
pub fn AIL_set_room_type_v7(dig_opt: ?*DigitalDriver, room_type: i32) callconv(.winapi) void {
    AIL_set_room_type(dig_opt, 0, room_type);
}
// 6.5/6.6-only spelling of the master room-type setter (@8: driver, room_type).
pub fn AIL_set_digital_master_room_type(dig_opt: ?*DigitalDriver, room_type: i32) callconv(.winapi) void {
    AIL_set_room_type(dig_opt, 0, room_type);
}
pub fn AIL_digital_master_reverb_v7(dig_opt: ?*DigitalDriver, reverb_time: ?*f32, reverb_predelay: ?*f32, reverb_damping: ?*f32) callconv(.winapi) void {
    AIL_digital_master_reverb(dig_opt, 0, reverb_time, reverb_predelay, reverb_damping);
}
pub fn AIL_set_digital_master_reverb_v7(dig_opt: ?*DigitalDriver, reverb_decay_time: f32, reverb_predelay: f32, reverb_damping: f32) callconv(.winapi) void {
    AIL_set_digital_master_reverb(dig_opt, 0, reverb_decay_time, reverb_predelay, reverb_damping);
}
pub fn AIL_digital_master_reverb_levels_v7(dig_opt: ?*DigitalDriver, dry_level: ?*f32, wet_level: ?*f32) callconv(.winapi) void {
    AIL_digital_master_reverb_levels(dig_opt, 0, dry_level, wet_level);
}
pub fn AIL_set_digital_master_reverb_levels_v7(dig_opt: ?*DigitalDriver, dry_level: f32, wet_level: f32) callconv(.winapi) void {
    AIL_set_digital_master_reverb_levels(dig_opt, 0, dry_level, wet_level);
}
pub fn AIL_sample_low_pass_cut_off_v7(s_opt: ?*Sample) callconv(.winapi) f32 {
    return AIL_sample_low_pass_cut_off(s_opt, 0);
}
pub fn AIL_set_sample_low_pass_cut_off_v7(s_opt: ?*Sample, cut_off: f32) callconv(.winapi) void {
    AIL_set_sample_low_pass_cut_off(s_opt, 0, cut_off);
}
pub fn AIL_quick_set_low_pass_cut_off_v7(audio: ?*Sample, cut_off: f32) callconv(.winapi) void {
    AIL_quick_set_low_pass_cut_off(audio, 0, cut_off);
}

// --- v7-only ABI variants (arities that differ from v8/v9) -------------------
// Exact stdcall decorations of the 7.0b mss32.dll. Parameters v7 carried and
// later dropped (DSP stage index, per-call channel-level source/dest matrices)
// are accepted for ABI fidelity; the rest forward to the v8/v9 implementation.

// stage DSP attributes were v7-only and carried a stage index as the second arg.
// SAMPLESTAGE (mss.h, as in api/v8.zig): SP_ASI_DECODER = 0, SP_FILTER_0..7 =
// 1..8, SP_MERGE = 9. Only the filter stages route to the attached filter;
// ASI-decoder and merge stages have no attributes here, so their calls keep
// the read untouched (the v8 stage-property spelling reports not-found).
const sp_filter_first: i32 = 1;
const sp_filter_last: i32 = 8;
fn isFilterStage(stage_index: i32) bool {
    return stage_index >= sp_filter_first and stage_index <= sp_filter_last;
}
pub fn AIL_sample_stage_attribute_v7(s_opt: ?*Sample, stage_index: i32, name: [*:0]const u8, val: *anyopaque) callconv(.winapi) void {
    if (!isFilterStage(stage_index)) return;
    AIL_sample_stage_attribute(s_opt, name, val);
}
pub fn AIL_set_sample_stage_preference_v7(s_opt: ?*Sample, stage_index: i32, name: [*:0]const u8, val: *const anyopaque) callconv(.winapi) void {
    if (!isFilterStage(stage_index)) return;
    AIL_set_sample_stage_preference(s_opt, name, val);
}
pub fn AIL_enumerate_sample_stage_attributes_v7(s_opt: ?*Sample, stage_index: i32, next: *?*anyopaque, dest: *anyopaque) callconv(.winapi) i32 {
    if (!isFilterStage(stage_index)) {
        next.* = null;
        return 0;
    }
    return AIL_enumerate_sample_stage_attributes(s_opt, next, dest);
}
// channel levels: v7 @8/@12 lacked the src/dst speaker-matrix pointers v8 added.
// The v7 arrays are indexed by logical output channel, so the identity matrix
// reproduces the old call; null src/dst would hit the v8 reset branch and
// discard the caller's levels.
fn v7ChannelMatrix(buf: *[max_logical_channels]i32, n: usize) [*]const i32 {
    for (0..n) |i| buf[i] = @intCast(i);
    return @ptrCast(&buf[0]);
}
pub fn AIL_sample_channel_levels_v7(s_opt: ?*Sample, levels: ?*f32) callconv(.winapi) void {
    const s = s_opt orelse return;
    const lv = levels orelse return;
    const n = logicalChannels(s.driver);
    var ids: [max_logical_channels]i32 = undefined;
    const idx = v7ChannelMatrix(&ids, n);
    AIL_sample_channel_levels(s, idx, idx, lv, @intCast(n));
}
pub fn AIL_set_sample_channel_levels_v7(s_opt: ?*Sample, levels: ?*const f32, n_levels: i32) callconv(.winapi) void {
    const s = s_opt orelse return;
    const lv = levels orelse return AIL_set_sample_channel_levels(s, null, null, null, n_levels);
    const n: usize = @min(@as(usize, @intCast(@max(n_levels, 0))), logicalChannels(s.driver));
    if (n == 0) return;
    var ids: [max_logical_channels]i32 = undefined;
    const idx = v7ChannelMatrix(&ids, n);
    AIL_set_sample_channel_levels(s, idx, idx, lv, @intCast(n));
}
// speaker reverb levels: v7 @16 lacked the per-speaker index array v8 added, so
// its arrays are already in driver-channel order; forward the driver row.
pub fn AIL_set_speaker_reverb_levels_v7(dig_opt: ?*DigitalDriver, wet_array: ?*f32, dry_array: ?*f32, n_levels: i32) callconv(.winapi) void {
    const d = dig_opt orelse return;
    const logical = logicalChannels(d);
    if (logical == 0) return;
    AIL_set_speaker_reverb_levels(dig_opt, wet_array, dry_array, @ptrCast(&speaker.output_speaker_order[logical][0]), n_levels);
}
