//! Shared speaker routing tables for v7/v8.
//!
//! A leaf module: pure constant tables, no imports, no engine state. Both
//! API versions map MSS_SPEAKER indices to driver channels via the same
//! forward table, and v7's inverse order table lives beside it so the pair
//! cannot drift apart; extracting them here breaks the v7 -> v8
//! wrong-direction import. It sits in utils/ (with saturate/list) rather
//! than engine/ because it is exactly that: a stateless table any layer may
//! read, not a driver/codec/loader.

/// MSS_SPEAKER enum max index (MSS_SPEAKER enum: FL=0 .. TBR=17)
pub const SPK_MAX_INDEX: usize = 17;
pub const SPK_X: i8 = -1;
/// Entries per speaker row (one per MSS_SPEAKER). The speaker-order rows
/// below and every `[SPK_MAX_INDEX + 1]` bound read this, so renumbering the enum
/// widens all of them together instead of leaving a stale 18 behind.
pub const spk_count: usize = SPK_MAX_INDEX + 1;
/// Widest logical output config the routing tables cover (9-channel 8.1):
/// the edge of the [9][9] channel-level matrix and of the per-sample
/// speaker-level rows. v7/v8 cap engine channel counts here.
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
/// m-channel config (wavefile.cpp), derived as the exact inverse of
/// `output_speaker_index` so the pair cannot drift. Only the first m entries
/// are valid (-1 fill). FL=0 FR=1 FC=2 LFE=3 BL=4 BR=5 BC=8 SL=9 SR=10
pub const output_speaker_order = blk: {
    var r: [max_logical_channels + 1][spk_count]i32 = @splat(@splat(-1));
    for (&r, output_speaker_index) |*inv, fwd| {
        for (fwd, 0..) |ch, spk| {
            if (ch >= 0) inv[@intCast(ch)] = @intCast(spk);
        }
    }
    break :blk r;
};
