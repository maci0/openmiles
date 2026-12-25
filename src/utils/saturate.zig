//! Saturating float-to-integer conversions.
//!
//! Guard the `@intFromFloat` panic against adversarial floats from decoded
//! images, plugin-supplied lengths, and out-of-range i32 -> f32 -> i32 round
//! trips. Leaf module: touches no engine state, so any layer may use it.

const std = @import("std");

/// Saturating float -> i32 (NaN -> 0, out-of-range -> clamped). Covers the
/// i32 -> f32 -> i32 round trip where INT_MAX rounds up to 2^31, and TML event
/// times (u32 ms) that exceed maxInt(i32) on long or crafted sequences. f32
/// arguments widen losslessly.
pub fn satI32(v: f64) i32 {
    if (std.math.isNan(v)) return 0;
    if (v >= 2147483647.0) return std.math.maxInt(i32);
    if (v <= -2147483648.0) return std.math.minInt(i32);
    return @intFromFloat(v);
}

/// Saturating float -> u32 (NaN/negative -> 0, overflow -> clamped). f32
/// arguments widen losslessly, as in satI32.
pub fn satU32(v: f64) u32 {
    if (!(v >= 0)) return 0; // false for NaN and negatives
    if (v >= 4294967295.0) return std.math.maxInt(u32);
    return @intFromFloat(v);
}

/// Unit float (0..1) -> MIDI 0..127, rounded to nearest (truncation puts 0.5
/// at 63, one below the S32 setter's centre 64, so set-then-get across domains
/// drifts a step). Callers clamp first (clampUnitOr), so the product is in
/// [0,127] and satI32 only guards the conversion; NaN maps to 0, so callers
/// apply their fallback before calling.
pub fn unitToMidi127(v: f32) i32 {
    return satI32(@round(@as(f64, v) * 127.0));
}

/// Saturating float -> u64 (NaN/negative -> 0, overflow -> clamped), for
/// negative or huge positions from external callers.
pub fn satU64(v: f64) u64 {
    if (!(v >= 0)) return 0; // false for NaN and negatives
    // f64s just below 2^64 are exact integers (ulp 2048), so convert
    // them; 2^64 itself overflows u64, so saturate there. A decimal
    // approximation of 2^64 sits below it and would saturate those
    // exact values early.
    if (v >= 18446744073709551616.0) return std.math.maxInt(u64);
    return @intFromFloat(v);
}

const testing = std.testing;

test "satI32 clamps non-finite and out-of-range, truncates in-range" {
    try testing.expectEqual(@as(i32, 0), satI32(std.math.nan(f64)));
    try testing.expectEqual(std.math.maxInt(i32), satI32(std.math.inf(f64)));
    try testing.expectEqual(std.math.minInt(i32), satI32(-std.math.inf(f64)));
    try testing.expectEqual(std.math.maxInt(i32), satI32(2147483647.0));
    try testing.expectEqual(std.math.maxInt(i32), satI32(3.0e9));
    try testing.expectEqual(std.math.minInt(i32), satI32(-2147483648.0));
    try testing.expectEqual(std.math.minInt(i32), satI32(-3.0e9));
    try testing.expectEqual(std.math.maxInt(i32), satI32(@floatCast(@as(f32, @floatFromInt(std.math.maxInt(i32))))));
    try testing.expectEqual(@as(i32, 0), satI32(0.0));
    try testing.expectEqual(@as(i32, -42), satI32(-42.9));
    try testing.expectEqual(@as(i32, 42), satI32(42.9));
}

test "satU32 clamps non-finite and out-of-range, truncates in-range" {
    try testing.expectEqual(@as(u32, 0), satU32(std.math.nan(f64)));
    try testing.expectEqual(@as(u32, 0), satU32(std.math.nan(f32)));
    try testing.expectEqual(@as(u32, 0), satU32(-1.0));
    try testing.expectEqual(@as(u32, 0), satU32(-std.math.inf(f64)));
    try testing.expectEqual(std.math.maxInt(u32), satU32(std.math.inf(f64)));
    try testing.expectEqual(std.math.maxInt(u32), satU32(4294967295.0));
    try testing.expectEqual(std.math.maxInt(u32), satU32(1.0e12));
    try testing.expectEqual(@as(u32, 0), satU32(0.9));
    try testing.expectEqual(@as(u32, 4294967294), satU32(4294967294.9));
    try testing.expectEqual(@as(u32, 7), satU32(@as(f32, 7.9)));
}

test "satU64 clamps non-finite and out-of-range, truncates in-range" {
    try testing.expectEqual(@as(u64, 0), satU64(std.math.nan(f64)));
    try testing.expectEqual(@as(u64, 0), satU64(std.math.nan(f32)));
    try testing.expectEqual(@as(u64, 0), satU64(-1.0));
    try testing.expectEqual(@as(u64, 0), satU64(-std.math.inf(f64)));
    try testing.expectEqual(std.math.maxInt(u64), satU64(std.math.inf(f64)));
    try testing.expectEqual(std.math.maxInt(u64), satU64(1.9e19));
    // The largest f64 below 2^64 (2^64 - 2048) converts to itself, not
    // maxInt: it stays under the 2^64 threshold, so @intFromFloat is exact.
    try testing.expectEqual(@as(u64, 18446744073709549568), satU64(18446744073709549568.0));
    try testing.expectEqual(@as(u64, 0), satU64(0.9));
    try testing.expectEqual(@as(u64, 1) << 63, satU64(9223372036854775808.0));
    try testing.expectEqual(@as(u64, 12_345_678), satU64(12_345_678.9));
}

test "unitToMidi127 rounds to nearest, endpoints exact" {
    try testing.expectEqual(@as(i32, 0), unitToMidi127(0.0));
    try testing.expectEqual(@as(i32, 127), unitToMidi127(1.0));
    try testing.expectEqual(@as(i32, 64), unitToMidi127(0.5));
    try testing.expectEqual(@as(i32, 32), unitToMidi127(0.25));
    try testing.expectEqual(@as(i32, 95), unitToMidi127(0.75));
    try testing.expectEqual(@as(i32, 0), unitToMidi127(std.math.nan(f32)));
}
