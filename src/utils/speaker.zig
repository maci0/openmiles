//! Shared speaker routing tables for v7/v8.
//!
//! Leaf module: pure constant tables, no imports, no engine state. Both API
//! versions map MSS_SPEAKER indices to driver channels through the same
//! forward table; v7's inverse order table sits beside it so the pair cannot
//! drift. Living here removes the v7 -> v8 wrong-direction import. In utils/,
//! not engine/: a stateless table any layer may read, not a driver/codec/loader.

const std = @import("std");

/// MSS_SPEAKER enum max index (FL=0 .. TBR=17)
pub const SPK_MAX_INDEX: usize = 17;
pub const SPK_X: i8 = -1;
/// Entries per speaker row (one per MSS_SPEAKER). The rows below and every
/// `[SPK_MAX_INDEX + 1]` bound read this, so renumbering the enum widens them
/// all together, leaving no stale 18.
pub const spk_count: usize = SPK_MAX_INDEX + 1;
/// Widest logical output config the routing tables cover (9-channel 8.1): the
/// edge of the [9][9] channel-level matrix and the per-sample speaker-level
/// rows. v7/v8 cap engine channel counts here.
pub const max_logical_channels: usize = 9;

/// output_speaker_index[logical_channels][MSS_SPEAKER] -> driver channel, or -1
/// (wavefile.cpp). MSS_SPEAKER: FL=0,FR=1,FC=2,LFE=3,BL=4,BR=5,FLC=6,FRC=7,
/// BC=8,SL=9,SR=10,TC=11,TFL=12,TFC=13,TFR=14,TBL=15,TBC=16,TBR=17 (MAX=17).
pub const output_speaker_index = [max_logical_channels + 1][spk_count]i8{
    .{ SPK_X, SPK_X, SPK_X, SPK_X, SPK_X, SPK_X, SPK_X, SPK_X, SPK_X, SPK_X, SPK_X, SPK_X, SPK_X, SPK_X, SPK_X, SPK_X, SPK_X, SPK_X }, // 0: invalid
    .{ 0, SPK_X, SPK_X, SPK_X, SPK_X, SPK_X, SPK_X, SPK_X, SPK_X, SPK_X, SPK_X, SPK_X, SPK_X, SPK_X, SPK_X, SPK_X, SPK_X, SPK_X }, // 1: mono
    .{ 0, 1, SPK_X, SPK_X, SPK_X, SPK_X, SPK_X, SPK_X, SPK_X, SPK_X, SPK_X, SPK_X, SPK_X, SPK_X, SPK_X, SPK_X, SPK_X, SPK_X }, // 2: stereo
    .{ 0, 1, SPK_X, SPK_X, SPK_X, SPK_X, SPK_X, SPK_X, 2, SPK_X, SPK_X, SPK_X, SPK_X, SPK_X, SPK_X, SPK_X, SPK_X, SPK_X }, // 3: Dolby ProLogic
    .{ 0, 1, SPK_X, SPK_X, 2, 3, SPK_X, SPK_X, SPK_X, SPK_X, SPK_X, SPK_X, SPK_X, SPK_X, SPK_X, SPK_X, SPK_X, SPK_X }, // 4: quad
    .{ 0, 1, 2, SPK_X, 3, 4, SPK_X, SPK_X, SPK_X, SPK_X, SPK_X, SPK_X, SPK_X, SPK_X, SPK_X, SPK_X, SPK_X, SPK_X }, // 5: 5.0
    .{ 0, 1, 2, 3, 4, 5, SPK_X, SPK_X, SPK_X, SPK_X, SPK_X, SPK_X, SPK_X, SPK_X, SPK_X, SPK_X, SPK_X, SPK_X }, // 6: 5.1
    .{ 0, 1, 2, 3, 4, 5, SPK_X, SPK_X, 6, SPK_X, SPK_X, SPK_X, SPK_X, SPK_X, SPK_X, SPK_X, SPK_X, SPK_X }, // 7: 6.1
    .{ 0, 1, 2, 3, 4, 5, SPK_X, SPK_X, SPK_X, 6, 7, SPK_X, SPK_X, SPK_X, SPK_X, SPK_X, SPK_X, SPK_X }, // 8: 7.1
    .{ 0, 1, 2, 3, 4, 5, SPK_X, SPK_X, 6, 7, 8, SPK_X, SPK_X, SPK_X, SPK_X, SPK_X, SPK_X, SPK_X }, // 9: 8.1
};

/// output_speaker_order[m][channel] = the MSS_SPEAKER for output channel in an
/// m-channel config (wavefile.cpp), the exact inverse of
/// `output_speaker_index`. Only the first m entries are valid (-1 fill). FL=0 FR=1 FC=2 LFE=3 BL=4 BR=5 BC=8 SL=9 SR=10
pub const output_speaker_order = blk: {
    var r: [max_logical_channels + 1][spk_count]i32 = @splat(@splat(-1));
    for (&r, output_speaker_index) |*inv, fwd| {
        for (fwd, 0..) |ch, spk| {
            if (ch >= 0) inv[@intCast(ch)] = @intCast(spk);
        }
    }
    break :blk r;
};

const testing = std.testing;

test "speaker routing tables are exact inverses with no double-booked channel" {
    // v7/v8 map MSS_SPEAKER -> driver channel through output_speaker_index
    // and read the inverse order table back; a drifted entry routes a
    // speaker to the wrong channel or books two speakers onto one channel,
    // and no other test reads the raw tables directly.
    try testing.expectEqual(@as(usize, 18), spk_count);
    try testing.expectEqual(@as(usize, 9), max_logical_channels);
    for (output_speaker_index, 0..) |fwd_row, channels| {
        if (channels == 0) {
            for (fwd_row) |ch| try testing.expectEqual(@as(i8, SPK_X), ch);
            continue;
        }
        var seen: [max_logical_channels]bool = @splat(false);
        for (fwd_row, 0..) |ch, spk| {
            if (ch == SPK_X) continue;
            try testing.expect(ch >= 0 and @as(usize, @intCast(ch)) < channels);
            try testing.expect(!seen[@intCast(ch)]); // one speaker per channel
            seen[@intCast(ch)] = true;
            try testing.expectEqual(@as(i32, @intCast(spk)), output_speaker_order[channels][@intCast(ch)]);
        }
        for (output_speaker_order[channels][0..channels], 0..) |spk, ch| {
            try testing.expect(spk >= 0 and @as(usize, @intCast(spk)) < spk_count);
            try testing.expectEqual(@as(i8, @intCast(ch)), output_speaker_index[channels][@intCast(spk)]);
        }
        for (output_speaker_order[channels][channels..]) |spk| {
            try testing.expectEqual(@as(i32, -1), spk);
        }
    }
    // Spot-check the documented layouts the tables claim (5.1 puts LFE on
    // driver channel 3, 7.1 puts SL/SR on 6/7).
    try testing.expectEqual(@as(i8, 3), output_speaker_index[6][3]);
    try testing.expectEqual(@as(i8, 6), output_speaker_index[8][9]);
    try testing.expectEqual(@as(i8, 7), output_speaker_index[8][10]);
    try testing.expectEqual(@as(i32, 3), output_speaker_order[6][3]);
}
