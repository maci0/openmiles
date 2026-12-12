//! src/mss.h is what a consumer compiles against, so a number in it is as much
//! a contract as an export in main.zig. scripts/check_header.py checks the
//! function declarations against the export table but not constants, and the
//! AILFILETYPE_* block is the one place the header hands a consumer a raw
//! number to compare a return value against. Drift is silent: the header
//! keeps compiling, the engine renumbers, and every consumer's file-type
//! switch falls through to its default arm.
//!
//! So the constants are read from the header and driven through the real
//! classifier, one fixture per name; a fixture that stops classifying as the
//! header says fails here rather than in a game.

const std = @import("std");
const testing = std.testing;
const openmiles = @import("openmiles");
const api_v8 = @import("api/v8.zig");

const header = @embedFile("mss.h");

/// One AILFILETYPE_* name, without the prefix, and its src/mss.h value. The
/// name slices the embedded header rather than a built string, so the parsed
/// table holds no pointer a later comptime allocation could invalidate.
const Constant = struct { name: []const u8, value: i32 };

const define_prefix = "#define ";
const file_type_prefix = define_prefix ++ "AILFILETYPE_";

/// The header's AILFILETYPE_* block, parsed once at compile time however many
/// names tests resolve. Fixed-capacity and copied out by value: a global
/// cannot point into a comptime var.
const Parsed = struct { items: [64]Constant, len: usize };

const file_type_constants: Parsed = blk: {
    @setEvalBranchQuota(500_000);
    var buf: [64]Constant = undefined;
    var n: usize = 0;
    var lines = std.mem.splitScalar(u8, header, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (!std.mem.startsWith(u8, trimmed, file_type_prefix)) continue;
        const rest = trimmed[file_type_prefix.len..];
        const space = std.mem.indexOfScalar(u8, rest, ' ') orelse continue;
        buf[n] = .{
            .name = rest[0..space],
            .value = std.fmt.parseInt(i32, std.mem.trim(u8, rest[space..], " \t\r"), 10) catch continue,
        };
        n += 1;
    }
    break :blk .{ .items = buf, .len = n };
};

/// The src/mss.h value of AILFILETYPE_<name>, or a compile error when the
/// header lacks that name: a row whose constant was renamed must stop the
/// build, not pass.
fn aILFileType(comptime name: []const u8) i32 {
    // Searched at comptime even for a runtime caller, so only a name the
    // header dropped reaches the compile error.
    const value: ?i32 = comptime blk: {
        for (file_type_constants.items[0..file_type_constants.len]) |c| {
            if (std.mem.eql(u8, c.name, name)) break :blk c.value;
        }
        break :blk null;
    };
    return value orelse @compileError("mss.h declares no AILFILETYPE_" ++ name);
}

/// The value of a `#define <name> <decimal>` line outside the AILFILETYPE
/// block, or null when the header has no such define. A parenthesized value
/// (MSS_BUFFER_HEAD's -1) parses like a bare one. Only the block above, read
/// once per fixture, is pre-parsed; a one-off lookup scans for itself.
fn headerDefine(comptime name: []const u8) ?i32 {
    return comptime blk: {
        @setEvalBranchQuota(500_000);
        const prefix = define_prefix ++ name;
        var lines = std.mem.splitScalar(u8, header, '\n');
        while (lines.next()) |line| {
            const trimmed = std.mem.trim(u8, line, " \t\r");
            if (!std.mem.startsWith(u8, trimmed, prefix)) continue;
            var rest = std.mem.trim(u8, trimmed[prefix.len..], " \t\r");
            if (rest.len >= 2 and rest[0] == '(' and rest[rest.len - 1] == ')') {
                rest = std.mem.trim(u8, rest[1 .. rest.len - 1], " \t\r");
            }
            break :blk std.fmt.parseInt(i32, rest, 0) catch null;
        }
        break :blk null;
    };
}

test "mss.h declares exactly the AILFILETYPE_* set this test drives" {
    // 23 declared, 23 driven: a constant added to the header without a
    // fixture here is unchecked against the engine.
    try testing.expectEqual(@as(usize, 23), file_type_constants.len);
}

// A 4-byte frame header plus padding: the sync scan wants 0xFxx on the first
// two bytes, a non-all-ones word, and a byte 2 whose top six bits are not set.
const mpeg_l1 = "\xFF\xF7\x00\x00\x00\x00\x00\x00";
const mpeg_l2 = "\xFF\xF5\x00\x00\x00\x00\x00\x00";
const mpeg_l3 = "\xFF\xF3\x00\x00\x00\x00\x00\x00";

const pcm_wav = "RIFF" ++ "\x2C\x00\x00\x00" ++ "WAVE" ++ "fmt " ++ "\x10\x00\x00\x00" ++
    "\x01\x00\x02\x00" ++ "\x44\xAC\x00\x00" ++ "\x88\x58\x01\x00" ++
    "\x04\x00\x10\x00" ++ "data" ++ "\x00\x00\x00\x00";

// IMA ADPCM at 4 bits: format tag 0x0011 is what separates ADPCM_WAV from
// OTHER_WAV on a WAV this parser accepts.
const adpcm_wav = "RIFF" ++ "\x70\x00\x00\x00" ++ "WAVE" ++
    "fmt " ++ "\x10\x00\x00\x00" ++ "\x11\x00\x01\x00" ++ "\x22\x56\x00\x00" ++
    "\x00\x2C\x00\x00" ++ "\x00\x01\x04\x00" ++
    "fact" ++ "\x04\x00\x00\x00" ++ "\x40\x00\x00\x00" ++
    "data" ++ "\x40\x00\x00\x00" ++ "\x11\x22\x33\x44" ++ @as([60]u8, @splat(0x55));

// Two plain WAVs differing only in fmt format tag: 0x0003 is a codec this
// build has no name for, so it falls back to OTHER_WAV; 0x0069 at 4 bits is
// XBOX ADPCM with its own code. Both use a 16-byte fmt chunk, because the
// chunk walk stops at a WAVE_FORMATEXTENSIBLE whose SubFormat is not PCM.
const other_wav = "RIFF" ++ "\x2C\x00\x00\x00" ++ "WAVE" ++ "fmt " ++ "\x10\x00\x00\x00" ++
    "\x03\x00\x01\x00" ++ "\x44\xAC\x00\x00" ++ "\x88\x58\x01\x00" ++
    "\x04\x00\x10\x00" ++ "data" ++ "\x00\x00\x00\x00";

const xbox_adpcm_wav = "RIFF" ++ "\x2C\x00\x00\x00" ++ "WAVE" ++ "fmt " ++ "\x10\x00\x00\x00" ++
    "\x69\x00\x01\x00" ++ "\x44\xAC\x00\x00" ++ "\x88\x58\x01\x00" ++
    "\x04\x00\x04\x00" ++ "data" ++ "\x00\x00\x00\x00";

const ogg = "OggS" ++ "\x00\x02\x00\x00\x00\x00\x00\x00\x00\x00" ++ @as([120]u8, @splat(0));
const speex = "OggS" ++ "\x00\x02\x00\x00\x00\x00\x00\x00\x00\x00" ++ "Speex   " ++ "Speex   " ++ "1.2rc1";
const voc = "Creative Voice File\x1A" ++ "\x1A\x00\x00";
const midi = "MThd" ++ "\x00\x00\x00\x06\x00\x01\x00\x01\x01\xE0";
const xmidi = "FORM" ++ "\x10\x00\x00\x00" ++ "XDIR" ++ "CAT " ++ "\x04\x00\x00\x00" ++ "XMID";
const dls = "RIFF" ++ "\x08\x00\x00\x00" ++ "DLS " ++ "\x01\x00";
const mls = "RIFF" ++ "\x08\x00\x00\x00" ++ "MLS " ++ "\x01\x00";
const binka = "1FCB" ++ "\x00\x00\x00\x00";
const flac = "fLaC" ++ @as([60]u8, @splat(0));

test "mss.h AILFILETYPE_* names classify what the header says they do" {
    // Each row drives a real image through the same path AIL_file_type takes.
    const images = [_]struct { name: []const u8, image: []const u8 }{
        .{ .name = "PCM_WAV", .image = pcm_wav },
        .{ .name = "ADPCM_WAV", .image = adpcm_wav },
        .{ .name = "OTHER_WAV", .image = other_wav },
        .{ .name = "XBOX_ADPCM_WAV", .image = xbox_adpcm_wav },
        .{ .name = "VOC", .image = voc },
        .{ .name = "MIDI", .image = midi },
        .{ .name = "XMIDI", .image = xmidi },
        .{ .name = "DLS", .image = dls },
        .{ .name = "MLS", .image = mls },
        .{ .name = "MPEG_L1_AUDIO", .image = mpeg_l1 },
        .{ .name = "MPEG_L2_AUDIO", .image = mpeg_l2 },
        .{ .name = "MPEG_L3_AUDIO", .image = mpeg_l3 },
        .{ .name = "OGG_VORBIS", .image = ogg },
        .{ .name = "OGG_SPEEX", .image = speex },
        .{ .name = "BINKA", .image = binka },
        .{ .name = "FLAC", .image = flac },
    };
    // inline: each row's constant resolves at compile time, so a name the
    // header dropped is a compile error, not a row that passes.
    inline for (images) |row| {
        const got = openmiles.detectFileType(@constCast(row.image.ptr), @intCast(row.image.len));
        try testing.expectEqual(aILFileType(row.name), got);
    }
}

test "mss.h AILFILETYPE_* names the suffix-only codes reach" {
    // Voxware and Speex voice files carry no magic of their own, so these six
    // exist only on the AIL_file_type_named path.
    const named = [_]struct { name: []const u8, file: [:0]const u8 }{
        .{ .name = "V12_VOICE", .file = "voice.v12" },
        .{ .name = "V24_VOICE", .file = "voice.V24" },
        .{ .name = "V29_VOICE", .file = "voice.v29" },
        .{ .name = "S8_VOICE", .file = "voice.speex8" },
        .{ .name = "S16_VOICE", .file = "voice.speex16" },
        .{ .name = "S32_VOICE", .file = "voice.speex32" },
    };
    inline for (named) |row| {
        const got = api_v8.AIL_file_type_named(@constCast(pcm_wav.ptr), row.file, @intCast(pcm_wav.len));
        try testing.expectEqual(aILFileType(row.name), got);
    }
}

test "AILFILETYPE_UNKNOWN is 0, and is what an unusable buffer reports" {
    try testing.expectEqual(@as(i32, 0), aILFileType("UNKNOWN"));
    // Shorter than the 8 bytes the classifier reads before it starts.
    const stub = "RIFF";
    try testing.expectEqual(
        aILFileType("UNKNOWN"),
        openmiles.detectFileType(@constCast(stub.ptr), @intCast(stub.len)),
    );
    // A suffix that names no known voice format leaves the content to decide.
    try testing.expectEqual(
        aILFileType("PCM_WAV"),
        api_v8.AIL_file_type_named(@constCast(pcm_wav.ptr), "voice", @intCast(pcm_wav.len)),
    );
}

test "MSS_BUFFER_HEAD is the -1 AIL_load_sample_buffer resolves a ring head from" {
    // The header names the head slot and the engine reads a literal -1 from
    // the argument, so a sign change in either shows up here.
    try testing.expectEqual(@as(i32, -1), headerDefine("MSS_BUFFER_HEAD").?);
}

test "mss.h status/format constants match the engine enums" {
    try testing.expectEqual(@as(i32, @intCast(@as(u32, @backingInt(openmiles.SampleStatus.free)))), headerDefine("SMP_FREE").?);
    try testing.expectEqual(@as(i32, @intCast(@as(u32, @backingInt(openmiles.SampleStatus.done)))), headerDefine("SMP_DONE").?);
    try testing.expectEqual(@as(i32, @intCast(@as(u32, @backingInt(openmiles.SampleStatus.playing)))), headerDefine("SMP_PLAYING").?);
    try testing.expectEqual(@as(i32, @intCast(@as(u32, @backingInt(openmiles.SampleStatus.stopped)))), headerDefine("SMP_STOPPED").?);
    try testing.expectEqual(@as(i32, @intCast(@as(u32, @backingInt(openmiles.SampleStatus.playing_but_released)))), headerDefine("SMP_PLAYINGBUTRELEASED").?);
    try testing.expectEqual(@as(i32, @intCast(@as(u32, @backingInt(openmiles.MidiStatus.free)))), headerDefine("SEQ_FREE").?);
    try testing.expectEqual(@as(i32, @intCast(@as(u32, @backingInt(openmiles.MidiStatus.done)))), headerDefine("SEQ_DONE").?);
    try testing.expectEqual(@as(i32, @intCast(@as(u32, @backingInt(openmiles.MidiStatus.playing)))), headerDefine("SEQ_PLAYING").?);
    try testing.expectEqual(@as(i32, @intCast(@as(u32, @backingInt(openmiles.MidiStatus.stopped)))), headerDefine("SEQ_STOPPED").?);
    try testing.expectEqual(@as(i32, @intCast(@as(u32, @backingInt(openmiles.MidiStatus.playing_but_released)))), headerDefine("SEQ_PLAYINGBUTRELEASED").?);
    try testing.expectEqual(@as(i32, @intCast(@as(u32, @backingInt(openmiles.RedbookStatus.stopped)))), headerDefine("REDBOOK_STOPPED").?);
    try testing.expectEqual(@as(i32, @intCast(@as(u32, @backingInt(openmiles.RedbookStatus.playing)))), headerDefine("REDBOOK_PLAYING").?);
    try testing.expectEqual(@as(i32, @intCast(@as(u32, @backingInt(openmiles.RedbookStatus.paused)))), headerDefine("REDBOOK_PAUSED").?);
    try testing.expectEqual(@as(i32, @intCast(@as(u32, openmiles.redbook_status_error))), headerDefine("REDBOOK_ERROR").?);
    try testing.expectEqual(@as(i32, @intCast(@as(u32, @backingInt(openmiles.RedbookStatus.@"error")))), headerDefine("REDBOOK_ERROR").?);
    // The enum is the closed REDBOOK_* set: every header code is a variant,
    // so a new code in mss.h cannot land without an engine spelling.
    try testing.expectEqual(@as(usize, 4), @typeInfo(openmiles.RedbookStatus).@"enum".field_names.len);
    try testing.expectEqual(@as(i32, @intCast(@as(u32, @backingInt(openmiles.DigFormat.mono_8)))), headerDefine("DIG_F_MONO_8").?);
    try testing.expectEqual(@as(i32, @intCast(@as(u32, @backingInt(openmiles.DigFormat.mono_16)))), headerDefine("DIG_F_MONO_16").?);
    try testing.expectEqual(@as(i32, @intCast(@as(u32, @backingInt(openmiles.DigFormat.stereo_8)))), headerDefine("DIG_F_STEREO_8").?);
    try testing.expectEqual(@as(i32, @intCast(@as(u32, @backingInt(openmiles.DigFormat.stereo_16)))), headerDefine("DIG_F_STEREO_16").?);
    try testing.expectEqual(@as(i32, @intCast(openmiles.dig_f_16bits_mask)), headerDefine("DIG_F_16BITS_MASK").?);
    try testing.expectEqual(@as(i32, @intCast(openmiles.dig_f_stereo_mask)), headerDefine("DIG_F_STEREO_MASK").?);
    try testing.expectEqual(@as(i32, @intCast(@as(u32, @backingInt(openmiles.QuickStatus.done)))), headerDefine("QSTAT_DONE").?);
    try testing.expectEqual(@as(i32, @intCast(@as(u32, @backingInt(openmiles.QuickStatus.loaded)))), headerDefine("QSTAT_LOADED").?);
    try testing.expectEqual(@as(i32, @intCast(@as(u32, @backingInt(openmiles.QuickStatus.playing)))), headerDefine("QSTAT_PLAYING").?);
    if (openmiles.mss_version >= 80) {
        try testing.expectEqual(@as(i32, @intCast(openmiles.dig_f_multichannel_mask)), headerDefine("DIG_F_MULTICHANNEL_MASK").?);
    } else {
        try testing.expectEqual(@as(i32, @intCast(openmiles.dig_f_using_asi_mask)), headerDefine("DIG_F_USING_ASI").?);
    }
    try testing.expectEqual(@as(i32, @intCast(openmiles.miles_events.STATUS_PENDING)), headerDefine("MILESEVENTSOUNDSTATUS_PENDING").?);
    try testing.expectEqual(@as(i32, @intCast(openmiles.miles_events.STATUS_PLAYING)), headerDefine("MILESEVENTSOUNDSTATUS_PLAYING").?);
    try testing.expectEqual(@as(i32, @intCast(openmiles.miles_events.STATUS_COMPLETE)), headerDefine("MILESEVENTSOUNDSTATUS_COMPLETE").?);
    try testing.expectEqual(@as(i32, @backingInt(openmiles.miles_events.MilesSoundStatus.pending)), headerDefine("MILESEVENTSOUNDSTATUS_PENDING").?);
    try testing.expectEqual(@as(i32, @backingInt(openmiles.miles_events.MilesSoundStatus.playing)), headerDefine("MILESEVENTSOUNDSTATUS_PLAYING").?);
    try testing.expectEqual(@as(i32, @backingInt(openmiles.miles_events.MilesSoundStatus.complete)), headerDefine("MILESEVENTSOUNDSTATUS_COMPLETE").?);
    try testing.expectEqual(@as(usize, 3), @typeInfo(openmiles.miles_events.MilesSoundStatus).@"enum".field_names.len);
    try testing.expectEqual(@as(i32, @intCast(openmiles.miles_events.ENQUEUE_FREE_EVENT)), headerDefine("MILESEVENT_ENQUEUE_FREE_EVENT").?);
    try testing.expectEqual(@as(i32, @intCast(openmiles.SEEK_SET)), headerDefine("SEEK_SET").?);
    try testing.expectEqual(@as(i32, @intCast(openmiles.SEEK_CUR)), headerDefine("SEEK_CUR").?);
    try testing.expectEqual(@as(i32, @intCast(openmiles.SEEK_END)), headerDefine("SEEK_END").?);
}

test "openmiles.FileType carries exactly the AILFILETYPE_* set mss.h declares" {
    // A header code without an engine variant (or the reverse) makes that
    // classifier arm a bare literal again, so both directions fail here.
    // UNKNOWN is both variant and define (0).
    const info = @typeInfo(openmiles.FileType).@"enum";
    comptime var named = 0;
    inline for (info.field_names) |name| {
        named += 1;
        try testing.expect(aILFileTypeComptime(name) != null);
    }
    // field_names holds only named variants (`_` is not a field), so the
    // counts compare directly.
    try testing.expectEqual(file_type_constants.len, named);
}

fn aILFileTypeComptime(comptime name: []const u8) ?i32 {
    return comptime blk: {
        const upper = [_]u8{};
        _ = upper;
        for (file_type_constants.items[0..file_type_constants.len]) |c| {
            if (fileTypeNameMatches(name, c.name)) break :blk c.value;
        }
        break :blk null;
    };
}

fn fileTypeNameMatches(comptime variant: []const u8, header_name: []const u8) bool {
    // Variant spellings are lowercase file-type words (mpeg_l3, v12_voice);
    // the header spells AILFILETYPE_MPEG_L3_AUDIO. Upper-case the variant and
    // match it as a prefix of the header name, allowing the _AUDIO or _WAV
    // suffix the header adds beyond the variant's own tail.
    comptime var up: [32]u8 = undefined;
    comptime var n: usize = 0;
    for (variant) |ch| {
        up[n] = std.ascii.toUpper(ch);
        n += 1;
    }
    if (header_name.len < n) return false;
    if (!std.mem.eql(u8, header_name[0..n], up[0..n])) return false;
    const rest = header_name[n..];
    return std.mem.eql(u8, rest, "") or std.mem.eql(u8, rest, "_AUDIO") or std.mem.eql(u8, rest, "_WAV");
}
