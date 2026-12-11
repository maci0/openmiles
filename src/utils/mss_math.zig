//! Pure MSS numeric helpers shared across layers.
//!
//! Leaf module: imports only std and build_options, so engine files reach
//! these without the root hub (and its mutable global state). `root.zig`
//! re-exports every name here, so `openmiles.clampUnitOr` and friends keep
//! their spelling for `api/` and the tests. Same pattern as limits.zig and
//! speaker.zig (soundinfo.zig also reads build_options).

const std = @import("std");
const testing = std.testing;

pub const deg2rad = std.math.pi / 180.0;

/// MSS_EPSILON, the level/velocity threshold the SDK tests against:
/// a level at or below this is silent, a velocity inside it is at rest.
pub const mss_epsilon: f32 = 0.0001;

/// Clamp a gain or pan to 0..1, non-finite input to 0: std.math.clamp maps
/// NaN to hi, so a NaN level would otherwise become full volume.
pub fn clampUnit(v: f32) f32 {
    if (!std.math.isFinite(v)) return 0.0;
    return std.math.clamp(v, 0.0, 1.0);
}

/// `clampUnit` with a caller-chosen NaN fallback (0 for volume, 0.5 for pan;
/// clamp alone gives full volume / hard right). Infinite inputs clamp to the
/// nearer bound.
pub fn clampUnitOr(v: f32, nan_fallback: f32) f32 {
    if (std.math.isNan(v)) return nan_fallback;
    return std.math.clamp(v, 0.0, 1.0);
}

/// Slots in the per-handle user/system data array every AIL_/RIB_*_user_data
/// call indexes: eight per handle, as in the MSS SDK, for Sample, Sample3D,
/// Sequence and Provider.
pub const user_data_slots: usize = 8;

/// Clamp a caller-supplied user/system data slot index into
/// `0..user_data_slots`. The index crosses the C ABI and may name no slot;
/// every entry point uses this one bound instead of spelling its own.
pub fn userDataIndex(index: i32) usize {
    return @intCast(std.math.clamp(index, 0, @as(i32, @intCast(user_data_slots - 1))));
}

/// Miles 6.0/6.1 (before 6.5) work integer volumes in 0..128: a 0..127 sample
/// or master volume v scales to v * 128 / 127, rounded down, and a sample's
/// level is (sample * master) >> 7, over 128 (measured from the real Miles
/// 6.0i mss32.dll, every case within 0.01 dB). So a quiet sample under a
/// master below full loses its fraction: master 88, sample volume 1 is silent
/// and 2 is a full 6 dB down.
pub fn v6Scale128(value: i32) i32 {
    return @divTrunc(std.math.clamp(value, 0, 127) * 128, 127);
}

/// MSS centre-pan factor `0.5^0.3`, measured from the real SDK: the float32
/// nearest the exact value, which the centre branch returns verbatim instead
/// of calling `pow`. All centre and front/back factors name this one value
/// so the copies cannot drift.
pub const pan_center_factor: f32 = 0.812252196;

/// MSS pan law `x^0.3` evaluated by `pow`. x is a unit-clamped pan (0..1)
/// at every caller, so x == 0 and x == 1 are exact (pow(0, 0.3) == 0,
/// pow(1, 0.3) == 1) and skip the libm call those callers otherwise pay
/// at hard pans and silent volumes.
pub fn panPow03(x: f32) f32 {
    if (x == 0.0) return 0.0;
    if (x == 1.0) return 1.0;
    return std.math.pow(f32, x, 0.3);
}

/// MSS volume law `v^(10/6)` evaluated by `pow`, with the same exact-zero
/// skip: v == 0 and v == 1 are exact, and every caller clamps v to 0..1 first.
pub fn volumePow(v: f32) f32 {
    if (v == 0.0) return 0.0;
    if (v == 1.0) return 1.0;
    return std.math.pow(f32, v, 10.0 / 6.0);
}

/// Inverse pan law `x^-0.3` for the volume reconstructions, which call it
/// only on a pan above MSS_EPSILON. x == 1 is exact (pow(1, -0.3) == 1);
/// every other x keeps the libm call and its bits.
pub fn invPanPow03(x: f32) f32 {
    if (x == 1.0) return 1.0;
    return std.math.pow(f32, x, -0.3);
}

/// Inverse volume law `v^(6/10)` for the level reconstructions, applied
/// to `@max(save_volume, 0)`. v == 0 and v == 1 are exact; every other v
/// keeps the libm call and its bits.
pub fn invVolumePow06(v: f32) f32 {
    if (v == 0.0) return 0.0;
    if (v == 1.0) return 1.0;
    return std.math.pow(f32, v, 6.0 / 10.0);
}

/// Level-ratio law `rl^(10/3)` for the pan reconstructions, where rl is an
/// already-clamped finite-or-nonfinite ratio. rl == 0 and rl == 1 are
/// exact; every other rl keeps the libm call and its bits (NaN and Inf
/// included, which the callers branch on).
pub fn panRatioPow10_3(rl: f32) f32 {
    if (rl == 0.0) return 0.0;
    if (rl == 1.0) return 1.0;
    return std.math.pow(f32, rl, 10.0 / 3.0);
}

/// Convert an MSS 0-127 volume to a linear gain (0.0-1.0) with a perceptual
/// curve approximating original MSS attenuation (~60 dB dynamic range), where
/// low values (e.g. 30/127) attenuate dramatically. The curve `(v/127)^(10/6)`
/// matches `AIL_API_set_sample_volume_pan` (0.5 -> -10 dB): value 30 -> gain
/// ~0.090 (vs linear ~0.236). See `volume_to_gain_table`.
pub fn mssVolumeToGain(value: i32) f32 {
    if (value <= 0) return 0.0;
    if (value >= 127) return 1.0;
    return volume_to_gain_table[@intCast(value)];
}

/// Inverse of mssVolumeToGain: convert a linear gain back to MSS 0-127.
/// Binary-searches the precomputed gain table, then picks the nearest neighbor.
pub fn gainToMssVolume(gain: f32) i32 {
    if (std.math.isNan(gain)) return 0; // otherwise the search below converges on 127
    if (gain <= 0.0) return 0;
    if (gain >= 1.0) return 127;
    var lo: i32 = 1;
    var hi: i32 = 126;
    while (lo <= hi) {
        const mid = lo + @divTrunc(hi - lo, 2);
        const mid_gain = volume_to_gain_table[@intCast(mid)];
        if (gain < mid_gain) {
            hi = mid - 1;
        } else {
            lo = mid + 1;
        }
    }
    // gain below table[1]: pick 0 or 1 by their midpoint (a master gain of
    // 1e-6 is nearer 0).
    if (hi <= 0) return if (gain <= volume_to_gain_table[1] * 0.5) 0 else 1;
    const lo_clamped: usize = @intCast(@min(lo, 127));
    const g_lo = volume_to_gain_table[@intCast(hi)];
    const g_hi = volume_to_gain_table[lo_clamped];
    return if (gain - g_lo <= g_hi - gain) hi else @intCast(lo_clamped);
}

// Miles 6.0/6.1's integer 0..127 sample volume is linear in amplitude,
// gain = volume / 127, measured from the real Miles 6.0i mss32.dll (a 440 Hz
// tone recorded at each volume): 64 is -6.0 dB, 32 -12.0, 4 -30.0, where
// v^(10/6) gives -10, -20, -50. The steeper curve made every quiet sound in a
// Miles 6 game (e.g. a distant speaker, attenuated by volume) far too quiet.
const volume_to_gain_table: [128]f32 = blk: {
    @setEvalBranchQuota(200000);
    var table: [128]f32 = undefined;
    table[0] = 0.0;
    for (1..128) |i| {
        const n: f64 = @as(f64, @floatFromInt(i)) / 127.0;
        if (@import("build_options").mss_version < 65) {
            table[i] = @floatCast(n);
        } else {
            table[i] = @floatCast(std.math.pow(f64, n, 10.0 / 6.0));
        }
    }
    break :blk table;
};

test "panPow03/volumePow exact at 0 and 1, pow otherwise" {
    try testing.expectEqual(@as(f32, 0.0), panPow03(0.0));
    try testing.expectEqual(@as(f32, 1.0), panPow03(1.0));
    try testing.expectEqual(@as(f32, 0.0), volumePow(0.0));
    try testing.expectEqual(@as(f32, 1.0), volumePow(1.0));
    try testing.expectEqual(std.math.pow(f32, @as(f32, 0.25), 0.3), panPow03(0.25));
    try testing.expectEqual(std.math.pow(f32, @as(f32, 0.25), 10.0 / 6.0), volumePow(0.25));
    // -0.0 compares equal to 0.0 and returns +0.0; pow(-0.0, 0.3) is +0.0 too.
    try testing.expectEqual(@as(f32, 0.0), panPow03(-0.0));
    try testing.expectEqual(@as(f32, 1.0), invPanPow03(1.0));
    try testing.expectEqual(std.math.pow(f32, @as(f32, 0.25), -0.3), invPanPow03(0.25));
    try testing.expectEqual(@as(f32, 0.0), invVolumePow06(0.0));
    try testing.expectEqual(@as(f32, 1.0), invVolumePow06(1.0));
    try testing.expectEqual(std.math.pow(f32, @as(f32, 0.25), 6.0 / 10.0), invVolumePow06(0.25));
    try testing.expectEqual(@as(f32, 0.0), panRatioPow10_3(0.0));
    try testing.expectEqual(@as(f32, 1.0), panRatioPow10_3(1.0));
    try testing.expectEqual(std.math.pow(f32, @as(f32, 0.25), 10.0 / 3.0), panRatioPow10_3(0.25));
}
