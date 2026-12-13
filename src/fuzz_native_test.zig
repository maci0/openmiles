//! Coverage-guided fuzz targets (std.testing.fuzz) for the parsers that take
//! the most untrusted bytes per input:
//!   * the SoundBank event-step decoder (`event.nextStep`, a hand-written
//!     recursive-descent bytecode reader that copies names into a caller
//!     scratch buffer);
//!   * the XMIDI IFF to SMF converter (`xmidiToSmf` / `xmidiBareToSmf`);
//!   * the BANK image loader behind the bank query API;
//!   * the WAV container readers that classify a file, and the WAV cue-point
//!     marker API (count / by-index / by-name over a nested LIST-adtl-labl
//!     chunk tree);
//!   * the Miles 9.x event enqueue, which turns a parsed event string into
//!     sound instances, cached names, persisted presets and per-label caps;
//!   * the MP3 image inspector and frame enumerator (ID3v2 skips, the
//!     frame-sync search, the bitrate-derived frame length handed to the
//!     decoder per frame);
//!   * the DLS container split (find / extract / list over a merged .mil);
//!   * the plugin loader's directory-entry name filter, which every untrusted
//!     name in a game directory passes before being opened as code;
//!   * the ASI compress / decompress pair, whose decompressor takes an image of
//!     unknown provenance and returns a buffer whose reported length is the
//!     only bound on every caller read.
//!
//! fuzz_test.zig drives these with fixed-seed PRNG bytes. Here the input picks
//! the shapes (a field's ASCII, IFF chunk nesting, whether a declared chunk
//! size lies), and each target asserts invariants, not just "did not crash",
//! so a correctness bug becomes a failing input.
//!
//! The corpora run in `zig build test`; `zig build test --fuzz` (the build
//! runner's flag) runs them coverage-guided. Each seed is a well-formed or
//! near-well-formed image of the shape real data has, so mutation starts from
//! one instead of noise.

const std = @import("std");
const testing = std.testing;
const openmiles = @import("openmiles");
const api_v8 = @import("api/v8.zig");
const api_miles = @import("api/miles.zig");
const api_dls = @import("api/dls.zig");
const api_midi = @import("api/midi.zig");
const api_rib = @import("api/rib.zig");
const api_memory = @import("api/memory.zig");

const Weight = std.testing.Smith.Weight;

fn w(min: u8, max: u8, weight: u64) Weight {
    return .{ .min = min, .max = max, .weight = weight };
}

/// The C allocator's free, for the buffers the AIL_* exports hand back.
fn freeLock(p: ?*anyopaque) void {
    if (p) |ptr| api_memory.AIL_mem_free_lock(ptr);
}

// --- Target 1: the event-step decoder ---------------------------------------

/// The Miles event string alphabet: step-type digits, hex field digits, the
/// ';' field separator, the ':' name-list separator, and name characters.
const event_byte_weights: []const Weight = &.{
    w('0', '9', 40), // step types, version, hex digits
    w('a', 'z', 20), // names, float digits
    w('A', 'Z', 20),
    w(';', ';', 60), // field separator
    w(':', ':', 20), // cache/purge name-list separator
    w(' ', ' ', 10), // float field padding
    w('-', '.', 10), // float sign and decimal point
    w('/', '/', 5), // "<bank>/<sound>" sound references
    w('_', '_', 5),
    w('<', '>', 5), // separator noise the decoder has to tolerate
};

const event_ctx = struct {
    buf: [1024]u8 = undefined,
    scratch: [512]u8 = undefined,
};

/// Every decoded string must be readable for `len` bytes plus a terminator and
/// point into the caller's scratch (the copy path, always NUL-terminated) or
/// the source text (the un-copied path on scratch overflow, ended by the
/// field's own ';' or NUL). Anything else is a wild pointer.
fn expectReadableString(s: openmiles.event.MSSStringC, text: []const u8, scratch: []const []const u8) !void {
    const p = s.str orelse return;
    const n: usize = @intCast(@max(0, s.len));
    const addr = @intFromPtr(p);
    for (scratch) |sc| {
        const lo = @intFromPtr(sc.ptr);
        if (addr >= lo and addr +| n +| 1 <= lo +| sc.len) {
            try testing.expectEqual(@as(u8, 0), p[n]);
            return;
        }
    }
    const lo = @intFromPtr(text.ptr);
    if (addr >= lo and addr +| n +| 1 <= lo +| text.len) {
        // Source field: the decoder stops the field at ';' or at the NUL.
        try testing.expect(p[n] == 0 or p[n] == ';');
        return;
    }
    return error.StringOutOfBounds;
}

/// A cached/purged name-list entry must be a NUL-terminated name inside the
/// scratch, never uninitialized memory (a trailing-colon list reserves one
/// slot more than it writes).
fn expectScratchName(entry: [*]const u8, scratch: []const []const u8) !void {
    const addr = @intFromPtr(entry);
    for (scratch) |sc| {
        const lo = @intFromPtr(sc.ptr);
        if (addr < lo or addr >= lo +| sc.len) continue;
        const tail = entry[0 .. lo +| sc.len - addr];
        if (std.mem.indexOfScalar(u8, tail, 0) != null) return;
    }
    return error.NameNotInScratch;
}

fn expectReadableStepStrings(step: openmiles.event.EVENT_STEP_INFO, text: []const u8, scratch: []const []const u8) !void {
    const S = openmiles.event;
    switch (@as(S.StepType, @fromBackingInt(step.type))) {
        .start_sound => {
            const s = step.u.start;
            try expectReadableString(s.soundname, text, scratch);
            try expectReadableString(s.presetname, text, scratch);
            try expectReadableString(s.eventname, text, scratch);
            try expectReadableString(s.labels, text, scratch);
            try expectReadableString(s.markerstart, text, scratch);
            try expectReadableString(s.markerend, text, scratch);
            try expectReadableString(s.startoffset, text, scratch);
            try expectReadableString(s.statevar, text, scratch);
            try expectReadableString(s.varinit, text, scratch);
        },
        .control_sounds => {
            const s = step.u.control;
            try expectReadableString(s.labels, text, scratch);
            try expectReadableString(s.markerstart, text, scratch);
            try expectReadableString(s.markerend, text, scratch);
            try expectReadableString(s.position, text, scratch);
            try expectReadableString(s.presetname, text, scratch);
        },
        .apply_env => try expectReadableString(step.u.env.envname, text, scratch),
        .comment => try expectReadableString(step.u.comment.comment, text, scratch),
        .cache_sounds, .purge_sounds => {
            const s = step.u.load;
            try expectReadableString(s.lib, text, scratch);
            try testing.expect(s.namecount >= 0);
            const count: usize = @intCast(s.namecount);
            const list = s.namelist orelse {
                try testing.expectEqual(@as(usize, 0), count);
                return;
            };
            for (0..count) |i| {
                if (list[i]) |entry| try expectScratchName(entry, scratch);
            }
        },
        .set_limits => {
            try expectReadableString(step.u.limits.name, text, scratch);
            try expectReadableString(step.u.limits.limits, text, scratch);
        },
        .persist => {
            const s = step.u.persist;
            try expectReadableString(s.name, text, scratch);
            try expectReadableString(s.presetname, text, scratch);
            try expectReadableString(s.labels, text, scratch);
        },
        .ramp => {
            const s = step.u.ramp;
            try expectReadableString(s.name, text, scratch);
            try expectReadableString(s.labels, text, scratch);
            try expectReadableString(s.target, text, scratch);
        },
        .set_blend => try expectReadableString(step.u.blend.name, text, scratch),
        .exec_event => try expectReadableString(step.u.exec.eventname, text, scratch),
        .enable_limit => try expectReadableString(step.u.enablelimit.limitname, text, scratch),
        .set_lfo => {
            const s = step.u.setlfo;
            try expectReadableString(s.name, text, scratch);
            try expectReadableString(s.base, text, scratch);
            try expectReadableString(s.amplitude, text, scratch);
            try expectReadableString(s.freq, text, scratch);
        },
        .move_var => try expectReadableString(step.u.movevar.name, text, scratch),
        else => {},
    }
}

fn fuzzEventStepsOne(ctx: *event_ctx, smith: *std.testing.Smith) anyerror!void {
    const n: usize = @intCast(smith.sliceWeighted(
        &ctx.buf,
        &.{.{ .min = 1, .max = ctx.buf.len, .weight = 1 }},
        event_byte_weights,
    ));
    if (n == 0) return;
    const text = ctx.buf[0..n];
    // A real event string is NUL-terminated, so the malformation that matters
    // is a cut at an arbitrary point: punch in terminators to truncate fields.
    const holes: u32 = smith.valueRangeAtMost(u32, 0, 4);
    var h: u32 = 0;
    while (h < holes) : (h += 1) text[smith.index(n)] = 0;
    text[n - 1] = 0;

    // A small scratch overflows the copy path, which then hands back source
    // pointers instead of copies.
    const scratch_len: usize = @intCast(smith.valueRangeAtMost(u32, 0, ctx.scratch.len));
    const sc = ctx.scratch[0..scratch_len];

    var p: [*:0]const u8 = @ptrCast(text.ptr);
    const terminator = @intFromPtr(text.ptr) + n - 1;
    var steps: usize = 0;
    while (steps < 256) : (steps += 1) {
        var step: openmiles.event.EVENT_STEP_INFO = .{};
        const next = openmiles.event.nextStep(p, &step, sc) orelse break;
        const cur = @intFromPtr(next);
        // Every step consumes its type byte and separator; a cursor that does
        // not move never terminates.
        try testing.expect(cur > @intFromPtr(p));
        // The caller dereferences the cursor until the terminator, so it may
        // never point past it.
        try testing.expect(cur <= terminator);
        try expectReadableStepStrings(step, text, &.{sc});
        p = next;
    }
}

const event_corpus = [_][]const u8{
    // A start_sound step as the event VM writes it: names, a state-var list,
    // then the "%f" range fields.
    "1;FILE.SND;FILE.SND;0;EVENTNAME;M_START;M_END;STATEVAR;VARINIT;LABELS;0;0;0;0;0;0;0;0;0.000000;0.000000;-127.000000;127.000000;-127.000000;127.000000;0.000000;0;0;",
    // A cache_sounds step: the ':'-separated name list is the field whose
    // pointer array is carved out of the scratch.
    "5;MUS.MLB;snd1:snd2:snd3;0;0;",
    // A version header before a ramp step: the header re-enters the decoder,
    // so one call moves the cursor across two steps.
    "9;4;:name;labels;target;1.500000;1;1;2;",
    // A trailing-colon name list, which reserves one slot more than it writes.
    "6;;lib.a:;0;0;",
    "7;limname;1,2,3;",
    // Truncations: a half-written bank record on disk is a prefix of a
    // well-formed step.
    "1;FILE.SND;FILE.SND",
    "5;MUS.MLB;snd1:",
    "9;4",
    "9",
    "",
};

test "fuzz: event step decoder" {
    var ctx: event_ctx = .{};
    try std.testing.fuzz(&ctx, fuzzEventStepsOne, .{ .corpus = &event_corpus });
}

// --- Target 2: the XMIDI to SMF converter -----------------------------------

const xmidi_ctx = struct {
    buf: [512]u8 = undefined,
    evnt: [200]u8 = undefined,
};

/// The sizes a real file declares, plus the ones a hostile one does: zero, one
/// byte over, doubled, and the whole u32 range.
fn declaredSize(smith: *std.testing.Smith, correct: usize) u32 {
    return switch (smith.index(6)) {
        0 => @intCast(correct),
        1 => 0,
        2 => @intCast(correct + 1),
        3 => @intCast(correct * 2),
        4 => @intCast(correct / 2),
        else => std.math.maxInt(u32),
    };
}

fn putBe32(buf: []u8, at: usize, v: u32) void {
    std.mem.writeInt(u32, buf[at..][0..4], v, .big);
}

/// EVNT bytes: delta-time VLQs and MIDI status bytes, so the event loop walks
/// the real note/meta/sysex branches instead of stopping at the first odd byte.
const evnt_byte_weights: []const Weight = &.{
    w(0x00, 0x7F, 60), // delta times and data bytes
    w(0x80, 0x8F, 20), // note-off
    w(0x90, 0x9F, 20), // note-on (XMIDI adds a duration VLQ after it)
    w(0xB0, 0xBF, 10), // control change
    w(0xC0, 0xDF, 10), // program change / channel pressure
    w(0xFF, 0xFF, 10), // meta event
    w(0xF0, 0xF7, 5), // sysex
};

/// Lay out one canonical XMIDI image; the fuzzer picks which chunk sizes lie.
/// Returns the whole image and its bare FORM/XMID part, which the converter
/// also accepts alone.
fn buildXmidiImage(ctx: *xmidi_ctx, smith: *std.testing.Smith) struct { image: []u8, bare: []u8 } {
    const evnt_len: usize = @intCast(smith.sliceWeighted(
        &ctx.evnt,
        &.{.{ .min = 0, .max = ctx.evnt.len, .weight = 1 }},
        evnt_byte_weights,
    ));
    const evnt_padded = evnt_len + (evnt_len & 1); // IFF pads odd chunks
    const evnt_chunk = 8 + evnt_padded;
    const xmid_body = 4 + evnt_chunk; // "XMID" + EVNT chunk
    const cat_body = 4 + 8 + xmid_body; // "XMID" + FORM/XMID chunk
    const xdir_body = 4 + 8 + cat_body; // "XDIR" + CAT chunk

    // FORM <size> XDIR { CAT <size> XMID { FORM <size> XMID { EVNT ... } } }
    const xdir_at: usize = 0;
    const cat_at: usize = 8 + 4;
    const xmid_at: usize = cat_at + 8 + 4;
    const evnt_at: usize = xmid_at + 8 + 4;
    const bare_end: usize = xmid_at + 8 + xmid_body;

    @memcpy(ctx.buf[xdir_at..][0..4], "FORM");
    putBe32(ctx.buf[0..], xdir_at + 4, declaredSize(smith, xdir_body));
    @memcpy(ctx.buf[xdir_at + 8 ..][0..4], "XDIR");
    @memcpy(ctx.buf[cat_at..][0..4], "CAT ");
    putBe32(ctx.buf[0..], cat_at + 4, declaredSize(smith, cat_body));
    @memcpy(ctx.buf[cat_at + 8 ..][0..4], "XMID");
    @memcpy(ctx.buf[xmid_at..][0..4], "FORM");
    putBe32(ctx.buf[0..], xmid_at + 4, declaredSize(smith, xmid_body));
    @memcpy(ctx.buf[xmid_at + 8 ..][0..4], "XMID");
    @memcpy(ctx.buf[evnt_at..][0..4], "EVNT");
    putBe32(ctx.buf[0..], evnt_at + 4, declaredSize(smith, evnt_padded));
    @memcpy(ctx.buf[evnt_at + 8 ..][0..evnt_len], ctx.evnt[0..evnt_len]);

    return .{ .image = ctx.buf[0..bare_end], .bare = ctx.buf[xmid_at..bare_end] };
}

fn fuzzXmidiOne(ctx: *xmidi_ctx, smith: *std.testing.Smith) anyerror!void {
    const built = buildXmidiImage(ctx, smith);
    // Drive both entry points (wrapped image or bare FORM/XMID), and a
    // sequence number past the end.
    const from = if (smith.boolWeighted(1, 1)) built.image else built.bare;
    const seq = smith.index(3);

    const smf = openmiles.xmidiToSmf(testing.allocator, from, seq) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return,
    };
    defer testing.allocator.free(smf);
    try expectValidSmf(smf, from.len);

    if (openmiles.xmidiBareToSmf(testing.allocator, from)) |bare| {
        defer testing.allocator.free(bare);
        try expectValidSmf(bare, from.len);
    } else |err| switch (err) {
        error.OutOfMemory => return err,
        else => {},
    }

    // The time-signature reader, the other consumer of a converted file, must
    // return a usable value for any emitted track.
    if (openmiles.parseSmfBeatsPerMeasure(smf) <= 0) return error.BadTimeSignature;

    // Cross-check the length-aware container walkers on the same bytes: every
    // reported slice lies in the image, and an XDIR image measures as the
    // extent its outer size declared.
    if (openmiles.dls_container.findXmi(from)) |xmi| {
        try testing.expect(@intFromPtr(xmi.ptr) >= @intFromPtr(from.ptr));
        try testing.expect(@intFromPtr(xmi.ptr) + xmi.len <= @intFromPtr(from.ptr) + from.len);
    }
    const sized = openmiles.dls_container.xmiImageSize(from);
    try testing.expect(sized <= from.len);
    if (std.mem.eql(u8, from[0..4], "FORM") and std.mem.eql(u8, from[8..12], "XDIR")) {
        const declared = 8 + @as(usize, std.mem.readInt(u32, from[4..8], .big));
        if (declared <= from.len) try testing.expectEqual(declared, sized);
    }
}

/// Every converted SMF must be complete and self-consistent: a 14-byte MThd,
/// then one MTrk whose declared length is exactly the rest of the buffer,
/// ending in an end-of-track meta event. Most players open a file with a
/// dropped or miscounted byte, so only these assertions catch it; the input
/// bound keeps a 4-byte EVNT from yielding a gigabyte of track.
fn expectValidSmf(smf: []const u8, input_len: usize) !void {
    try testing.expect(smf.len >= 22);
    try testing.expect(smf.len <= 22 + 16 * input_len);
    try testing.expectEqualStrings("MThd", smf[0..4]);
    try testing.expectEqual(@as(u32, 6), std.mem.readInt(u32, smf[4..8], .big));
    try testing.expectEqual(@as(u16, 0), std.mem.readInt(u16, smf[8..10], .big));
    try testing.expectEqual(@as(u16, 1), std.mem.readInt(u16, smf[10..12], .big));
    try testing.expectEqual(@as(u16, 120), std.mem.readInt(u16, smf[12..14], .big));
    try testing.expectEqualStrings("MTrk", smf[14..18]);
    try testing.expectEqual(@as(usize, smf.len - 22), std.mem.readInt(u32, smf[18..22], .big));
    try testing.expectEqualSlices(u8, &.{ 0xFF, 0x2F, 0x00 }, smf[smf.len - 4 ..]);
}

const evnt_seed = [12]u8{ 0x00, 0xFF, 0x51, 0x03, 0x0F, 0x42, 0x40, 0x60, 0x90, 0x3C, 0x64, 0x30 };
const xmidi_seed = "FORM" ++ "\x00\x00\x00\x2C" ++ "XDIR" ++
    "CAT " ++ "\x00\x00\x00\x24" ++ "XMID" ++
    "FORM" ++ "\x00\x00\x00\x18" ++ "XMID" ++
    "EVNT" ++ "\x00\x00\x00\x0C" ++ evnt_seed[0..];

const xmidi_corpus = [_][]const u8{
    // A complete XDIR/XMID image with a tempo meta event and one note-on.
    xmidi_seed,
    // The same image with a lying outer size and a zero-length CAT.
    "FORM" ++ "\xFF\xFF\xFF\xFF" ++ "XDIR" ++ "CAT " ++ "\x00\x00\x00\x00" ++ "XMID" ++ evnt_seed[0..],
    // Not XMIDI: a RIFF/DLS bank and a plain SMF, the two halves of a merged
    // .mil file.
    "RIFF" ++ "\x10\x00\x00\x00" ++ "DLS " ++ "LIST" ++ "\x04\x00\x00\x00" ++ "INFO",
    "MThd" ++ "\x00\x00\x00\x06" ++ "\x00\x00\x00\x01\x00\x78" ++ "MTrk" ++ "\x00\x00\x00\x04" ++ "\x00\xFF\x2F\x00",
    // Truncated and empty images.
    xmidi_seed[0..16],
    xmidi_seed[0..12],
    "",
};

test "fuzz: XMIDI to SMF conversion" {
    var ctx: xmidi_ctx = .{};
    try std.testing.fuzz(&ctx, fuzzXmidiOne, .{ .corpus = &xmidi_corpus });
}

// --- Target 3: the SoundBank (BANK) image loader ----------------------------
//
// A .mbnk file comes from the game's data directory, so its header, four asset
// tables and every name/data offset are untrusted. fuzz_test.zig only proves
// the loader survives random bytes; this target builds banks of real *shape*
// (header, four tables, string/data pool) and lies about individual fields,
// the mutation that reaches the offset arithmetic. Every accessor is checked
// against the metadata it claims to copy from.

const BankAssetKind = openmiles.soundbank.AssetKind;
const all_asset_kinds = [_]BankAssetKind{ .events, .environments, .presets, .sounds };

// Header field offsets of the 32-bit on-disk layout (soundbank.zig).
const bank_header_size: usize = 60;
const bank_entry_size: u32 = 8;

const bank_ctx = struct {
    img: [768]u8 = undefined,
    pool: [256]u8 = undefined,
    fname: [16]u8 = undefined,
};

const bank_name_weights: []const Weight = &.{
    w('a', 'z', 40), // asset names
    w('A', 'Z', 20), // case that the name index must fold
    w('0', '9', 10),
    w(' ', ' ', 5), // a name with embedded space, and an empty one
    w(0, 0, 10), // the terminator itself
};

/// A u32 the fuzzer keeps honest or pushes where the bounds checks must reject
/// it: the image end, one past it, zero (the "no name" and "no table"
/// sentinel), and the top of the 32-bit range, where the 32-bit DLL target's
/// `off + n > len` check would wrap.
fn bankOffset(smith: *std.testing.Smith, honest: u32, img_len: usize) u32 {
    return switch (smith.index(6)) {
        0 => honest,
        1 => @intCast(img_len),
        2 => @intCast(img_len + 1),
        3 => 0,
        4 => std.math.maxInt(u32),
        else => @intCast(honest +| @as(u32, @intCast(smith.index(64)))),
    };
}

fn fuzzSoundBankOne(ctx: *bank_ctx, smith: *std.testing.Smith) anyerror!void {
    @memset(&ctx.img, 0);
    @memset(&ctx.pool, 0);

    // A string/data pool the tables can legitimately point into.
    const name_count: usize = 1 + smith.index(6);
    var name_offs: [8]u32 = undefined;
    var data_offs: [8]u32 = undefined;
    var pool: usize = 0;
    for (0..name_count) |i| {
        const len: usize = smith.index(8); // 0 gives an empty name
        const n: usize = @intCast(smith.sliceWeighted(
            ctx.pool[pool..][0..len],
            &.{.{ .min = len, .max = len, .weight = 1 }},
            bank_name_weights,
        ));
        name_offs[i] = @intCast(pool);
        @memcpy(ctx.pool[pool..][0..n], ctx.pool[pool..][0..n]);
        pool += n;
        ctx.pool[pool] = 0;
        pool += 1;
        data_offs[i] = @intCast(pool);
        pool += len; // payload bytes follow, so a data offset is in bounds too
    }
    // The pool lives after the header and the tables.
    const table_bytes: usize = all_asset_kinds.len * 3 * bank_entry_size;
    const pool_at: usize = bank_header_size + table_bytes;
    @memcpy(ctx.img[pool_at..][0..pool], ctx.pool[0..pool]);
    const img_len: usize = pool_at + pool;

    // Four tables back to back, each with its own count and base.
    const table_off_at = [_]usize{ 20, 24, 28, 32 };
    const count_off_at = [_]usize{ 40, 44, 48, 52 };
    for (all_asset_kinds, 0..) |_, ki| {
        const count: u32 = @intCast(smith.index(4));
        const base: u32 = @intCast(bank_header_size + ki * 3 * bank_entry_size);
        std.mem.writeInt(u32, ctx.img[table_off_at[ki]..][0..4], bankOffset(smith, base, img_len), .little);
        std.mem.writeInt(u32, ctx.img[count_off_at[ki]..][0..4], count, .little);
        for (0..count) |e| {
            const at = bank_header_size + ki * 3 * bank_entry_size + e * bank_entry_size;
            std.mem.writeInt(u32, ctx.img[at..][0..4], bankOffset(smith, name_offs[smith.index(name_count)], img_len), .little);
            std.mem.writeInt(u32, ctx.img[at + 4 ..][0..4], bankOffset(smith, data_offs[smith.index(name_count)], img_len), .little);
        }
    }

    // The bank name goes into a fixed 4-byte on-disk field; any length is legal
    // input, and the sound-record formatting must account for its length.
    const fname_len: usize = smith.index(ctx.fname.len);
    const fname_n: usize = @intCast(smith.sliceWeighted(
        ctx.fname[0..fname_len],
        &.{.{ .min = fname_len, .max = fname_len, .weight = 1 }},
        bank_name_weights,
    ));
    const fname = ctx.fname[0..fname_n];

    // meta_size decides how much is copied; a lie truncates the image or
    // claims more than was passed.
    const honest_meta: u32 = @intCast(img_len);
    const meta_size: u32 = switch (smith.index(5)) {
        0 => honest_meta,
        1 => bank_header_size,
        2 => honest_meta / 2,
        3 => honest_meta +| @as(u32, @intCast(1 + smith.index(4096))),
        else => @intCast(smith.index(80)), // below header_size: always rejected
    };
    std.mem.writeInt(u32, ctx.img[0..4], openmiles.soundbank.BANK_TAG, .little);
    std.mem.writeInt(i32, ctx.img[4..8], openmiles.soundbank.BANK_VERSION, .little);
    std.mem.writeInt(i32, ctx.img[8..12], @bitCast(meta_size), .little);
    @memcpy(ctx.img[56..60], "ABNK");

    const before = openmiles.soundbank.loadedCount();
    const bank = openmiles.soundbank.loadFromMemory(testing.allocator, fname, ctx.img[0..img_len]) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => {
            // A rejected image must leave the container exactly as it was.
            try testing.expectEqual(before, openmiles.soundbank.loadedCount());
            return;
        },
    };
    try testing.expectEqual(before + 1, openmiles.soundbank.loadedCount());

    // The load copied exactly meta_size bytes plus a sentinel keeping a
    // C-string reader of a fixed-width field inside the allocation.
    try testing.expectEqual(@as(usize, @intCast(meta_size)) + 1, bank.meta.len);
    try testing.expectEqual(@as(u8, 0), bank.meta[bank.meta.len - 1]);
    try testing.expectEqual(meta_size, @as(u32, @bitCast(bank.metaSize())));
    // The 4-byte on-disk name field is handed out as a C string, so it must
    // terminate within those 4 bytes whatever they contain.
    const bank_name = std.mem.span(bank.name());
    try testing.expect(bank_name.len <= 4);
    try testing.expectEqualStrings(bank_name, std.mem.sliceTo(ctx.img[56..][0..4], 0));

    for (all_asset_kinds) |kind| {
        const cnt = bank.assetCount(kind);
        const limit = @min(cnt, 24);
        var i: u32 = 0;
        while (i < limit) : (i += 1) {
            const name_ptr = bank.assetName(kind, i) orelse continue;
            try expectInBank(bank, name_ptr);
            const name = std.mem.span(name_ptr);
            // A repeated query must answer the same, or a consumer re-reading a
            // bank mid-game sees it change underfoot.
            try testing.expectEqual(@intFromPtr(name_ptr), @intFromPtr(bank.assetName(kind, i).?));
            // A reported name must resolve by that name, to data inside the
            // metadata.
            if (bank.assetData(kind, name)) |data| {
                try expectInBank(bank, data);
                try testing.expectEqual(@intFromPtr(data), @intFromPtr(bank.assetData(kind, name).?));
            }
            // The sound record is the only accessor formatting into a caller
            // buffer, so its declared size and written string must agree.
            if (kind == .sounds) try expectSoundRecord(bank, name);
        }
        // An index past the declared count is out of range whatever the table says.
        try testing.expect(bank.assetName(kind, cnt) == null);
        try testing.expect(bank.assetName(kind, std.math.maxInt(u32)) == null);
    }

    bank.deinit();
    try testing.expectEqual(before, openmiles.soundbank.loadedCount());
}

fn expectInBank(bank: *const openmiles.soundbank.Bank, p: [*]const u8) !void {
    const lo = @intFromPtr(bank.meta.ptr);
    const addr = @intFromPtr(p);
    if (addr < lo or addr - lo >= bank.meta.len) return error.PointerOutsideMetadata;
}

/// `soundAssetInfo` returns the buffer size it needs, `soundAssetFilename` the
/// record's DataLen. Both format "*" + bank filename + the sound's file name
/// into a buffer the C API takes with no size, so the returned number and the
/// written string must match in length, and the copied sound record must be
/// the bytes at that offset. Writes go into a buffer sized from the other entry
/// point's report, the contract callers program against: an under-reporting
/// pair overruns it.
fn expectSoundRecord(bank: *const openmiles.soundbank.Bank, name: []const u8) !void {
    var info: [44]u8 = undefined;
    @memset(&info, 0xAA);
    // Query the requirement with no buffer, before anything is written.
    const req = bank.soundAssetInfo(name, null, null);
    if (req == 0) {
        var none: [1]u8 = undefined;
        try testing.expectEqual(@as(i32, 0), bank.soundAssetInfo(name, &none, null));
        try testing.expectEqual(@as(u8, 0), none[0]);
        return;
    }
    try testing.expect(req >= 2);
    const out = try testing.allocator.alloc(u8, @intCast(req));
    defer testing.allocator.free(out);
    @memset(out, 0xAA);
    const written_req = bank.soundAssetInfo(name, out.ptr, &info);
    try testing.expectEqual(req, written_req);
    const written = std.mem.span(@as([*:0]u8, @ptrCast(out.ptr)));
    try testing.expectEqual(@as(usize, @intCast(req)) - 1, written.len);
    try testing.expectEqual(@as(u8, '*'), written[0]);

    // data_off is where assetData resolved the record. A long enough record's
    // info copy and duration must be exactly the bytes at that offset; for a
    // truncated one, the accessors report it short without reading past the
    // metadata.
    const data = bank.assetData(.sounds, name) orelse return;
    const off = @intFromPtr(data) - @intFromPtr(bank.meta.ptr);
    if (bank.meta.len -| off >= 12 + info.len) {
        try testing.expectEqualSlices(u8, bank.meta[off + 12 ..][0..info.len], &info);
    }
    if (bank.meta.len -| off >= 40) {
        try testing.expectEqual(
            std.mem.readInt(u32, bank.meta[off + 24 ..][0..4], .little),
            bank.soundDurationMs(name).?,
        );
    }

    // soundAssetFilename writes the same string into the buffer the
    // requirement was measured against.
    @memset(out, 0xAA);
    const dlen = bank.soundAssetFilename(name, out.ptr);
    if (dlen == -1) {
        try testing.expectEqual(@as(u8, 0), out[0]);
    } else {
        try testing.expectEqual(@as(u8, '*'), out[0]);
        try testing.expectEqual(@as(usize, @intCast(req)) - 1, std.mem.span(@as([*:0]u8, @ptrCast(out.ptr))).len);
    }
    // A sound that resolves has a duration; one that does not has none.
    try testing.expectEqual(bank.assetData(.sounds, name) != null, bank.soundDurationMs(name) != null);
}

// A loadable bank: header, one event entry, one sound entry, a 44-byte sound
// record, and their string pool. Every seed below mutates it, so a run starts
// from an image the accessors answer for, not one rejected at the first field.
const seed_meta_size: u32 = 181;
fn makeBankSeed() [seed_meta_size]u8 {
    var s: [seed_meta_size]u8 = @splat(0);
    @memcpy(s[0..4], "BANK");
    std.mem.writeInt(i32, s[4..8], openmiles.soundbank.BANK_VERSION, .little);
    std.mem.writeInt(i32, s[8..12], @bitCast(seed_meta_size), .little);
    // Events table at the header, sounds table after it; environments and
    // presets empty, as in a bank shipping one library.
    std.mem.writeInt(u32, s[20..24], bank_header_size, .little);
    std.mem.writeInt(u32, s[32..36], bank_header_size + bank_entry_size, .little);
    std.mem.writeInt(u32, s[40..44], 1, .little);
    std.mem.writeInt(u32, s[52..56], 1, .little);
    // Entry 0 (event "kick"): name and the event-step text after it.
    std.mem.writeInt(u32, s[60..64], 168, .little);
    std.mem.writeInt(u32, s[64..68], 178, .little);
    // Entry 1 (sound "KICK"): name and the sound record.
    std.mem.writeInt(u32, s[68..72], 173, .little);
    std.mem.writeInt(u32, s[72..76], 128, .little);
    // The sound record: FileNameOffset is relative to the record, and the
    // MILESBANKSOUNDINFO that soundAssetInfo copies verbatim follows at +12.
    std.mem.writeInt(u32, s[132..136], 40, .little);
    std.mem.writeInt(i32, s[140..144], 1, .little); // ChannelCount
    std.mem.writeInt(i32, s[152..156], 22050, .little); // Rate
    std.mem.writeInt(i32, s[156..160], 4096, .little); // DataLen
    std.mem.writeInt(u32, s[164..168], 1500, .little); // DurationMs
    // Pool: the sound's file name, the same name in another case, the event text.
    @memcpy(s[168..173], "kick\x00");
    @memcpy(s[173..178], "KICK\x00");
    @memcpy(s[178..181], "E0\x00");
    return s;
}

/// The image with one header field replaced; derives each malformed seed below.
fn withU32(img: [seed_meta_size]u8, at: usize, v: u32) [seed_meta_size]u8 {
    var s = img;
    std.mem.writeInt(u32, s[at..][0..4], v, .little);
    return s;
}
fn withI32(img: [seed_meta_size]u8, at: usize, v: i32) [seed_meta_size]u8 {
    var s = img;
    std.mem.writeInt(i32, s[at..][0..4], v, .little);
    return s;
}

const bank_seed_arr = makeBankSeed();
const bank_seed: []const u8 = &bank_seed_arr;
// The sound record's DataOffset at the top of the 32-bit range: the bounds
// checks must reject it, not wrap into a small in-bounds offset.
const bank_seed_wrapping: []const u8 = &withU32(bank_seed_arr, 72, std.math.maxInt(u32));
// A meta_size that stops inside the tables.
const bank_seed_short_meta: []const u8 = &withI32(bank_seed_arr, 8, 61);
// A table count that overruns the metadata.
const bank_seed_overrun: []const u8 = &withU32(bank_seed_arr, 40, 0x10000);
// A sound name that resolves to a data offset past the end of the metadata.
const bank_seed_unterminated: []const u8 = &withU32(bank_seed_arr, 68, 173);

const bank_corpus = [_][]const u8{
    bank_seed,
    bank_seed_wrapping,
    bank_seed_short_meta,
    bank_seed_overrun,
    bank_seed_unterminated,
    // Not a bank: a RIFF image and a plain SMF, as shipped beside .mbnk files.
    "RIFF" ++ "\x10\x00\x00\x00" ++ "DLS " ++ "LIST" ++ "\x04\x00\x00\x00" ++ "INFO",
    "MThd" ++ "\x00\x00\x00\x06" ++ "\x00\x00\x00\x01\x00\x78" ++ "MTrk" ++ "\x00\x00\x00\x04" ++ "\x00\xFF\x2F\x00",
    "",
};

test "fuzz: SoundBank image loader and asset queries" {
    var ctx: bank_ctx = .{};
    try std.testing.fuzz(&ctx, fuzzSoundBankOne, .{ .corpus = &bank_corpus });
}

// --- Target 4: the WAV container readers and file classification ------------
//
// `wavInfoBounded` walks attacker-declared chunk sizes and returns a data
// pointer and length every downstream consumer (decode, copy, sample count)
// trusts; `detectFileType` classifies the same bytes independently. This target
// writes a well-formed IMA ADPCM WAV, reads it back with both, corrupts it and
// reads again, cross-checking the parsers against each other and the bytes.

const wav_ctx = struct {
    adpcm: [512]u8 = undefined,
    wav: [1024]u8 = undefined,
};

/// WAV bytes: the chunk ids and RIFF magic the readers look for, plus the
/// noise a truncated or mislabelled file carries between them.
const wav_byte_weights: []const Weight = &.{
    w('R', 'W', 5), // "RIFF" / "WAVE"
    w('A', 'E', 5),
    w('f', 'm', 10), // "fmt ", "fact"
    w('d', 'd', 5), // "data"
    w('t', 't', 5),
    w(' ', ' ', 20), // the space in "fmt " and "data"
    w(0, 0xFF, 20), // chunk sizes, sample bytes, everything else
};

fn fuzzWavOne(ctx: *wav_ctx, smith: *std.testing.Smith) anyerror!void {
    // ADPCM payload: wrapAdpcmInWav copies it untouched, so it is the
    // untrusted half of the round trip.
    const adpcm_len: usize = smith.sliceWeighted(
        &ctx.adpcm,
        &.{.{ .min = 1, .max = ctx.adpcm.len, .weight = 1 }},
        wav_byte_weights,
    );
    const adpcm = ctx.adpcm[0..adpcm_len];
    // The encoder rejects block_size <= 4*channels; the rejection is part of
    // the contract, so both outcomes run.
    const channels: u16 = if (smith.boolWeighted(1, 1)) 1 else 2;
    const block_size: u32 = switch (smith.index(5)) {
        0 => if (channels == 1) 256 else 512,
        1 => 512,
        2 => 4 * @as(u32, channels), // the boundary the guard rejects
        3 => 0xFFFF, // the largest a WAV block-alignment field can hold
        else => 8 * @as(u32, channels) + @as(u32, @intCast(smith.index(2048))),
    };
    const rate: u32 = switch (smith.index(4)) {
        0 => 22050,
        1 => 11025,
        2 => 44100,
        else => smith.valueRangeAtMost(u32, 0, std.math.maxInt(u32)), // absurd: must saturate, never wrap
    };
    const total: u32 = @intCast(smith.index(4096));

    const wav = openmiles.wrapAdpcmInWav(testing.allocator, adpcm, block_size, channels, rate, total) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return,
    };
    defer testing.allocator.free(wav);
    try expectAdpcmRoundTrip(wav, adpcm.len, channels, rate, block_size, total);
    try expectClassification(wav);

    // Corrupt like a bad download or hostile pack: flip a few bytes, then cut
    // anywhere. The readers must still report a data range inside the input.
    const flips: u32 = smith.valueRangeAtMost(u32, 0, 6);
    var f: u32 = 0;
    while (f < flips) : (f += 1) wav[smith.index(wav.len)] = smith.valueRangeAtMost(u8, 0, 255);
    try expectClassification(wav);
    const cut: usize = smith.index(wav.len);
    try expectBoundedInfo(wav.ptr, cut);
    try expectClassification(wav[0..cut]);

    // Random chunk tags and sizes, including a declared data length far past
    // the end.
    const noise_len: usize = 12 + smith.index(600);
    const n: usize = @intCast(smith.sliceWeighted(
        ctx.wav[0..noise_len],
        &.{.{ .min = noise_len, .max = noise_len, .weight = 1 }},
        wav_byte_weights,
    ));
    const noise = ctx.wav[0..n];
    @memcpy(noise[0..4], "RIFF");
    @memcpy(noise[8..12], "WAVE");
    try expectBoundedInfo(noise.ptr, n);
    try expectClassification(noise);
}

/// The reader must return everything the writer put in the header; they walk
/// the chunks independently, so a disagreement is a bug in one of them.
fn expectAdpcmRoundTrip(
    wav: []const u8,
    adpcm_len: usize,
    channels: u16,
    rate: u32,
    block_size: u32,
    total: u32,
) !void {
    var info: openmiles.AILSOUNDINFO = .{};
    try testing.expectEqual(@as(i32, 1), openmiles.wavInfoBounded(wav.ptr, wav.len, &info));
    try testing.expectEqual(@as(i32, 0x0011), info.format);
    try testing.expectEqual(@as(i32, 4), info.bits);
    try testing.expectEqual(@as(i32, channels), info.channels);
    try testing.expectEqual(rate, info.rate);
    try testing.expectEqual(block_size, info.block_size);
    try testing.expectEqual(@as(u32, @intCast(adpcm_len)), info.data_len);
    // The fact chunk carries the per-channel sample count the writer was given.
    try testing.expectEqual(total, info.samples);
    const lo = @intFromPtr(wav.ptr);
    const data = @intFromPtr(info.data_ptr.?);
    try testing.expect(data >= lo + 12);
    try testing.expect(data - lo + @as(usize, info.data_len) <= wav.len);
}

/// The reader's clamp: a declared data length never runs past the bytes the
/// caller passed, and the reported pointer lies inside them.
fn expectBoundedInfo(raw: [*]const u8, len: usize) !void {
    if (len < 12) return;
    var info: openmiles.AILSOUNDINFO = .{};
    if (openmiles.wavInfoBounded(raw, len, &info) == 0) return;
    const lo = @intFromPtr(raw);
    const data = @intFromPtr(info.data_ptr orelse return);
    if (data < lo or data - lo > len) return error.DataPointerOutsideImage;
    try testing.expect(data - lo + @as(usize, info.data_len) <= len);
}

/// `detectFileType` must agree with the WAV reader it delegates to: an image the
/// reader accepts as IMA ADPCM classifies as ADPCM_WAV (2) or OTHER_WAV (3), and
/// an image it rejects never classifies as a WAV type at all.
fn expectClassification(img: []const u8) !void {
    if (img.len < 8) return;
    const kind = openmiles.detectFileType(@constCast(img.ptr), @intCast(img.len));
    var info: openmiles.AILSOUNDINFO = .{};
    const parsed = openmiles.wavInfoBounded(img.ptr, img.len, &info) != 0;
    if (!parsed) {
        // 1/2/3/15 are the WAV classifications; a rejected image gets none.
        try testing.expect(kind != 1 and kind != 2 and kind != 3 and kind != 15);
        return;
    }
    switch (info.format) {
        1 => try testing.expectEqual(@as(i32, 1), kind),
        0x0011 => try testing.expect(kind == 2 or kind == 3),
        0x0069 => try testing.expect(kind == 15 or kind == 3),
        0x77 => try testing.expectEqual(@as(i32, 17), kind), // V12_VOICE
        0x74 => try testing.expectEqual(@as(i32, 18), kind), // V24_VOICE
        0x75 => try testing.expectEqual(@as(i32, 19), kind), // V29_VOICE
        // Other format tags are OTHER_WAV, except MPEG-wrapped WAV, which falls
        // through to the MPEG scan and reports an audio type.
        else => try testing.expect(kind == 3 or kind == 0 or kind > 19),
    }
}

const adpcm_seed = [_]u8{ 0x11, 0x22, 0x33, 0x44 } ++ @as([60]u8, @splat(0x55));
const adpcm_wav_seed = "RIFF" ++ "\x4A\x00\x00\x00" ++ "WAVE" ++
    "fmt " ++ "\x28\x00\x00\x00" ++ "\x11\x00\x01\x00" ++ "\x22\x56\x00\x00" ++
    "\x00\x2C\x00\x00" ++ "\x00\x01\x04\x00" ++ "\x02\x00" ++
    "fact" ++ "\x04\x00\x00\x00" ++ "\x40\x00\x00\x00" ++
    "data" ++ "\x40\x00\x00\x00" ++ adpcm_seed[0..];

const wav_corpus = [_][]const u8{
    // A complete IMA ADPCM WAV, as the wrapper produces it; the reader must
    // agree field for field.
    adpcm_wav_seed,
    // The same file with a lying RIFF size and a data chunk running past the end.
    adpcm_wav_seed[0..40] ++ "\xFF\xFF\xFF\xFF" ++ adpcm_seed[0..],
    // A plain PCM WAV, and an extensible one whose subformat is not PCM.
    "RIFF" ++ "\x2C\x00\x00\x00" ++ "WAVE" ++ "fmt " ++ "\x10\x00\x00\x00" ++
        "\x01\x00\x02\x00" ++ "\x44\xAC\x00\x00" ++ "\x88\x58\x01\x00" ++
        "\x04\x00\x10\x00" ++ "data" ++ "\x00\x00\x00\x00",
    "RIFF" ++ "\x64\x00\x00\x00" ++ "WAVE" ++ "fmt " ++ "\x28\x00\x00\x00" ++
        "\xFE\xFF\x02\x00" ++ "\x44\xAC\x00\x00" ++ "\x88\x58\x01\x00" ++ "\x04\x00\x10\x00" ++
        "\x16\x00\x00\x00" ++ "\x03\x00\x00\x00" ++ "\x00\x00\x10\x00\x80\x00\x00\xAA\x00\x38\x9B\x71" ++
        "data" ++ "\x00\x00\x00\x00",
    // Not a WAV at all: the container magics the classifier knows.
    "FORM" ++ "\x10\x00\x00\x00" ++ "XDIR" ++ "CAT " ++ "\x04\x00\x00\x00" ++ "XMID",
    "OggS" ++ "\x00\x02\x00\x00\x00\x00\x00\x00\x00\x00" ++ "Speex   " ++ "Speex   " ++ "1.2rc1",
    "RIFF" ++ "\x10\x00\x00\x00" ++ "DLS ",
    "MThd" ++ "\x00\x00\x00\x06" ++ "\x00\x00\x00\x01\x00\x78" ++ "MTrk" ++ "\x00\x00\x00\x04" ++ "\x00\xFF\x2F\x00",
    // Truncated headers and empty input.
    adpcm_wav_seed[0..12],
    adpcm_wav_seed[0..4],
    "",
};

test "fuzz: WAV container round trip and file classification" {
    var ctx: wav_ctx = .{};
    try std.testing.fuzz(&ctx, fuzzWavOne, .{ .corpus = &wav_corpus });
}

// --- Target 5: the WAV cue-point ("marker") API -----------------------------
//
// AIL_WAV_marker_count / _by_index / _by_name take a bare `wav_image` pointer
// with no length and resolve a marker by walking a 'cue ' chunk of fixed-size
// records and a LIST/adtl chunk holding one 'labl' chunk per cue id. Four
// file-supplied lengths feed the returned pointer: the RIFF size, the chunk
// sizes, the cue count, and the labl body, which must contain a NUL for the
// label to be readable. The PRNG suite only passes a null image, so this
// target builds the chunk tree, lets the fuzzer lie about each declared size,
// and checks the three entry points against each other, not just for crashes.

const marker_ctx = struct {
    img: [1536]u8 = undefined,
    labels: [4][24]u8 = undefined,
};

/// The marker name alphabet. The "no such marker" probe below uses a byte
/// outside it, so it never matches a name the image carries.
const marker_name_weights: []const Weight = &.{
    w('a', 'z', 40),
    w('0', '9', 10),
    w(' ', ' ', 5),
    w('-', '_', 5),
};

const no_such_marker = "~no-such-marker~";

/// Cursor over the image being built: writes a chunk as "id, declared size,
/// body" in one place, so the honest size is never recomputed by hand.
const ChunkWriter = struct {
    buf: []u8,
    at: usize = 0,
    body_at: usize = 0,
    body_len: usize = 0,

    fn begin(self: *ChunkWriter, id: *const [4]u8, body_len: usize, declared: u32) void {
        @memcpy(self.buf[self.at..][0..4], id);
        std.mem.writeInt(u32, self.buf[self.at + 4 ..][0..4], declared, .little);
        self.at += 8;
        self.body_at = self.at;
        self.body_len = body_len;
    }

    /// Close the chunk: pad an odd body to a word, leave the cursor one past
    /// the chunk. An off-by-one reads a tag out of the pad byte, so it is
    /// written, not left undefined.
    fn end(self: *ChunkWriter) void {
        if (self.body_len & 1 != 0) self.buf[self.body_at + self.body_len] = 0;
        self.at = self.body_at + self.body_len + (self.body_len & 1);
    }

    fn put32(self: *ChunkWriter, v: u32) void {
        std.mem.writeInt(u32, self.buf[self.at..][0..4], v, .little);
        self.at += 4;
    }
};

/// Lay out one RIFF/WAVE image with a 'cue ' chunk and a LIST/adtl chunk of
/// 'labl' chunks. The fuzzer picks the counts, the cue ids, whether a label is
/// NUL-terminated, and which of the four declared sizes lie.
fn buildMarkerImage(ctx: *marker_ctx, smith: *std.testing.Smith, labels_terminated: bool) []u8 {
    @memset(&ctx.img, 0);
    @memcpy(ctx.img[0..4], "RIFF");
    @memcpy(ctx.img[8..12], "WAVE");
    var cw: ChunkWriter = .{ .buf = ctx.img[0..], .at = 12 };

    // A minimal PCM fmt chunk, so the image is a WAV a tagger would produce,
    // not just a container carrying a cue list.
    cw.begin("fmt ", 16, 16);
    cw.put32(1); // PCM
    cw.put32(1); // mono
    cw.put32(22050); // rate
    cw.put32(22050 * 2); // byte rate
    cw.put32(2); // block align
    cw.put32(16); // bits
    cw.end();

    const cue_count: usize = smith.index(4);
    cw.begin("cue ", 4 + cue_count * 24, declaredSize(smith, 4 + cue_count * 24));
    // The record loop trusts the count, so it gets its own lie: more records
    // than the chunk holds, fewer, or enough to wrap the record offset on the
    // 32-bit target.
    const declared_cue: u32 = switch (smith.index(5)) {
        0 => @intCast(cue_count),
        1 => 0,
        2 => @intCast(cue_count + 1),
        3 => std.math.maxInt(u32),
        else => @intCast(smith.index(16)),
    };
    cw.put32(declared_cue);
    var cue_ids: [4]u32 = undefined;
    for (0..cue_count) |i| {
        cue_ids[i] = if (smith.boolWeighted(3, 1)) @as(u32, @intCast(smith.index(8))) else @intCast(i);
        cw.put32(cue_ids[i]);
        cw.put32(0); // dwPosition
        cw.put32(0); // fccChunk: "data"
        cw.put32(0); // dwChunkStart
        cw.put32(0); // dwBlockStart
        cw.put32(smith.valueRangeAtMost(u32, 0, 1 << 24)); // dwSampleOffset
    }
    cw.end();

    // LIST <size> "adtl" { "labl" <size> <cue id> <name> ... }
    // Label lengths come first so the LIST size can be the honest total of the
    // following chunks, padding included: the walk must not stop one byte
    // short of the LIST's last label.
    const labl_count: usize = smith.index(4);
    var name_lens: [4]usize = undefined;
    var labl_total: usize = 4; // "adtl"
    for (0..labl_count) |i| {
        name_lens[i] = smith.index(ctx.labels[i].len);
        const body = 4 + name_lens[i];
        labl_total += 8 + body + (body & 1);
    }
    cw.begin("LIST", labl_total, declaredSize(smith, labl_total));
    @memcpy(ctx.img[cw.at..][0..4], if (smith.boolWeighted(4, 1)) "adtl" else "INFO");
    cw.at += 4;
    var labl_ids: [4]u32 = undefined;
    for (0..labl_count) |i| {
        const n = name_lens[i];
        // The label's cue id is one in the list (a lookup resolves), one not
        // in it, or a repeat of an earlier label (the first match must win).
        labl_ids[i] = switch (smith.index(4)) {
            0 => @intCast(smith.index(8)),
            1 => if (cue_count == 0) 0 else cue_ids[smith.index(cue_count)],
            2 => if (i == 0) 0 else labl_ids[0],
            else => @intCast(smith.index(64)),
        };
        const body = 4 + n;
        cw.begin("labl", body, declaredSize(smith, body));
        cw.put32(labl_ids[i]);
        const n_written: usize = @intCast(smith.sliceWeighted(
            ctx.labels[i][0..n],
            &.{.{ .min = n, .max = n, .weight = 1 }},
            marker_name_weights,
        ));
        for (ctx.labels[i][0..n_written], 0..) |*dst, k| {
            dst.* = if (labels_terminated) ctx.labels[i][k] else 'a' + @as(u8, @truncate(smith.index(26)));
        }
        cw.at += n;
        cw.end();
    }
    cw.end();

    // A data chunk after the marker chunks, as in a real file; the walk
    // reaches it when a declared size is short.
    const data_len: usize = smith.index(64);
    cw.begin("data", data_len, declaredSize(smith, data_len));
    for (0..data_len) |i| ctx.img[cw.at + i] = @truncate(smith.index(256));
    cw.at += data_len;
    cw.end();

    const len = cw.at;
    // The RIFF size stays honest: the marker API reads exactly riff_size + 8
    // bytes, so a lie there is a truncated file the length-less signature
    // cannot detect, not a parser bug. The nested chunk sizes carry the lies.
    std.mem.writeInt(u32, ctx.img[4..8], @intCast(len - 8), .little);
    return ctx.img[0..len];
}

fn fuzzWavMarkersOne(ctx: *marker_ctx, smith: *std.testing.Smith) anyerror!void {
    const img = buildMarkerImage(ctx, smith, true);
    const exact = try testing.allocator.dupe(u8, img);
    defer testing.allocator.free(exact);
    try expectMarkers(exact);

    // A few bytes flipped: chunk ids, cue ids and label bodies are what a
    // truncated or rewritten download leaves behind, and a reader trusting a
    // stale offset must reject them.
    const flips: u32 = smith.valueRangeAtMost(u32, 0, 5);
    var f: u32 = 0;
    while (f < flips) : (f += 1) exact[smith.index(exact.len)] = smith.valueRangeAtMost(u8, 0, 255);
    try expectMarkers(exact);

    // Labels with no NUL in their chunk: cueLabel requires the terminator, so
    // the lookup must miss, not hand out a string running into the next chunk.
    const unterminated = buildMarkerImage(ctx, smith, false);
    const exact_unterminated = try testing.allocator.dupe(u8, unterminated);
    defer testing.allocator.free(exact_unterminated);
    try expectMarkers(exact_unterminated);
}

/// The three marker entry points share one contract: the count is what the
/// 'cue ' chunk holds, every index below it answers, every name the index form
/// returns points inside the image and is NUL-terminated there, and by-name
/// answers the offset of the first cue with that name. Any disagreement is a
/// bug in one of them.
fn expectMarkers(img: []const u8) !void {
    if (img.len < 12) return;
    const lo = @intFromPtr(img.ptr);
    const hi = lo + img.len;
    const raw: *const anyopaque = img.ptr;

    const count = api_v8.AIL_WAV_marker_count(raw);
    try testing.expect(count >= 0);
    if (count == 0) {
        try testing.expectEqual(@as(i32, -1), api_v8.AIL_WAV_marker_by_index(raw, 0, null));
        return;
    }
    // At and far past the declared count, and a negative index: out of range
    // whatever the file claims.
    try testing.expectEqual(@as(i32, -1), api_v8.AIL_WAV_marker_by_index(raw, count, null));
    try testing.expectEqual(@as(i32, -1), api_v8.AIL_WAV_marker_by_index(raw, std.math.maxInt(i32), null));
    try testing.expectEqual(@as(i32, -1), api_v8.AIL_WAV_marker_by_index(raw, -1, null));

    const limit: i32 = @intCast(@min(count, 24));
    var offs: [24]i32 = undefined;
    var labels: [24]?[*:0]const u8 = undefined;
    var i: i32 = 0;
    var answered: usize = 0;
    while (i < limit) : (i += 1) {
        var name: ?[*:0]const u8 = null;
        const off = api_v8.AIL_WAV_marker_by_index(raw, i, &name);
        // The count is capped by the cue chunk's records, so an index below it
        // that does not answer is a bug, not a short image.
        if (off < 0) return error.MarkerBelowCountMissing;
        offs[@intCast(i)] = off;
        labels[@intCast(i)] = name;
        answered += 1;
        if (name) |p| {
            try testing.expect(@intFromPtr(p) >= lo and @intFromPtr(p) < hi);
            const label = std.mem.span(p); // the NUL has to be inside the image
            try testing.expect(label.len < img.len);
        }
    }

    for (0..answered) |idx| {
        const p = labels[idx] orelse continue;
        // by-name answers the first cue with this name, possibly an earlier
        // marker, so compare against the first index whose label matches.
        const want = blk: {
            for (0..idx + 1) |j| {
                const q = labels[j] orelse continue;
                if (std.mem.eql(u8, std.mem.span(q), std.mem.span(p))) break :blk offs[j];
            }
            continue;
        };
        try testing.expectEqual(want, api_v8.AIL_WAV_marker_by_name(raw, @ptrCast(p)));
    }
    // A name the image cannot carry, and no name at all, resolve to nothing.
    try testing.expectEqual(@as(i32, -1), api_v8.AIL_WAV_marker_by_name(raw, no_such_marker));
    try testing.expectEqual(@as(i32, -1), api_v8.AIL_WAV_marker_by_name(raw, null));
    // The index form's name out-parameter receives a pointer: an index that
    // resolves with no label must set it null, not an uninitialized pointer.
    var unset: ?[*:0]const u8 = @ptrCast(&no_such_marker);
    if (api_v8.AIL_WAV_marker_by_index(raw, 0, &unset) >= 0) {
        if (unset) |p| try testing.expect(@intFromPtr(p) >= lo and @intFromPtr(p) < hi);
    }
}

/// One tagged WAV with two cue points and the adtl list naming them, built at
/// comptime so the malformed seeds below replace a field by recorded offset,
/// not a guessed index into a string literal.
const marker_seed_bytes: usize = 192;
const marker_seed_layout = blk: {
    const Seed = struct { bytes: [marker_seed_bytes]u8, len: usize, cue_count: usize, list_type: usize, labl1_body: usize, labl1_size: usize, labl2_size: usize, data_size: usize };
    var s: [marker_seed_bytes]u8 = @splat(0);
    var cw: ChunkWriter = .{ .buf = s[0..] };
    @memcpy(s[0..4], "RIFF");
    @memcpy(s[8..12], "WAVE");
    cw.at = 12;
    cw.begin("fmt ", 16, 16);
    cw.put32(1);
    cw.put32(1);
    cw.put32(22050);
    cw.put32(22050 * 2);
    cw.put32(2);
    cw.put32(16);
    cw.end();
    cw.begin("cue ", 4 + 2 * 24, 4 + 2 * 24);
    const cue_count = cw.at;
    cw.put32(2);
    for ([_]u32{ 1, 2 }, 0..) |id, i| {
        cw.put32(id);
        cw.put32(0);
        cw.put32(0);
        cw.put32(0);
        cw.put32(0);
        cw.put32(if (i == 0) 0 else 22050);
    }
    cw.end();
    cw.begin("LIST", 4 + 2 * (8 + 10), 4 + 2 * (8 + 10));
    const list_type = cw.at;
    @memcpy(s[cw.at..][0..4], "adtl");
    cw.at += 4;
    cw.begin("labl", 9, 9);
    cw.put32(1);
    const labl1_body = cw.at;
    @memcpy(s[cw.at..][0..5], "mark\x00");
    cw.at += 5;
    cw.end();
    cw.begin("labl", 9, 9);
    cw.put32(2);
    @memcpy(s[cw.at..][0..5], "ends\x00");
    cw.at += 5;
    cw.end();
    cw.end();
    cw.begin("data", 4, 4);
    cw.put32(0);
    cw.end();
    std.mem.writeInt(u32, s[4..8], @intCast(cw.at - 8), .little);
    break :blk Seed{
        .bytes = s,
        .len = cw.at,
        .cue_count = cue_count,
        .list_type = list_type,
        .labl1_body = labl1_body,
        .labl1_size = labl1_body - 4,
        .labl2_size = labl1_body + 4 + 8,
        .data_size = cw.at - 4,
    };
};

const marker_seed_arr = marker_seed_layout.bytes;
const marker_seed: []const u8 = marker_seed_arr[0..marker_seed_layout.len];

/// The image with one field replaced; derives each malformed seed below.
/// Returned by value, so a caller's `&` at comptime names a constant with
/// static storage.
fn markerWithU32(at: usize, v: u32) [marker_seed_bytes]u8 {
    var s = marker_seed_arr;
    std.mem.writeInt(u32, s[at..][0..4], v, .little);
    return s;
}

fn markerWithBytes(at: usize, bytes: []const u8) [marker_seed_bytes]u8 {
    var s = marker_seed_arr;
    @memcpy(s[at..][0..bytes.len], bytes);
    return s;
}

const marker_corpus = [_][]const u8{
    marker_seed,
    // A cue count larger than the records the chunk holds.
    &markerWithU32(marker_seed_layout.cue_count, 0xFFFF),
    // A labl body with no NUL, and the chunk's size pushed past the image.
    &markerWithBytes(marker_seed_layout.labl1_body, "mark!"),
    &markerWithU32(marker_seed_layout.labl1_size, std.math.maxInt(u32)),
    &markerWithU32(marker_seed_layout.labl2_size, 0),
    // A LIST that is not an adtl list, and a data chunk running past the end.
    &markerWithBytes(marker_seed_layout.list_type, "INFO"),
    &markerWithU32(marker_seed_layout.data_size, std.math.maxInt(u32)),
    // RIFF/DLS, RIFF/RMID and RIFF/XMID, shipped beside a WAV: the chunk walk
    // must pass them without finding a cue list.
    "RIFF" ++ "\x10\x00\x00\x00" ++ "DLS ",
    "RIFF" ++ "\x10\x00\x00\x00" ++ "RMID",
    "RIFF" ++ "\x10\x00\x00\x00" ++ "XMID",
    // A WAV header with nothing after it, a cue chunk with no records, an
    // image cut inside its cue chunk, and an empty image.
    "RIFF" ++ "\x04\x00\x00\x00" ++ "WAVE",
    "RIFF" ++ "\x10\x00\x00\x00" ++ "WAVE" ++ "cue " ++ "\x04\x00\x00\x00" ++ "\x00\x00\x00\x00",
    marker_seed[0..48],
    "",
};

test "fuzz: WAV cue-point marker lookup" {
    var ctx: marker_ctx = .{};
    try std.testing.fuzz(&ctx, fuzzWavMarkersOne, .{ .corpus = &marker_corpus });
}

// Pins the seed image: a fuzz target whose shapes never reach the resolving
// branch would pass on anything.
test "WAV marker API resolves a well-formed tagged WAV" {
    const raw: *const anyopaque = marker_seed.ptr;
    try testing.expectEqual(@as(i32, 2), api_v8.AIL_WAV_marker_count(raw));

    var first: ?[*:0]const u8 = null;
    try testing.expectEqual(@as(i32, 0), api_v8.AIL_WAV_marker_by_index(raw, 0, &first));
    try testing.expectEqualStrings("mark", std.mem.span(first.?));
    var second: ?[*:0]const u8 = null;
    try testing.expectEqual(@as(i32, 22050), api_v8.AIL_WAV_marker_by_index(raw, 1, &second));
    try testing.expectEqualStrings("ends", std.mem.span(second.?));

    try testing.expectEqual(@as(i32, 0), api_v8.AIL_WAV_marker_by_name(raw, "mark"));
    try testing.expectEqual(@as(i32, 22050), api_v8.AIL_WAV_marker_by_name(raw, "ends"));
    try testing.expectEqual(@as(i32, -1), api_v8.AIL_WAV_marker_by_name(raw, "missing"));

    // Cue count raised past the chunk's records: the count is capped at what
    // the chunk carries, the two real records resolve, and the rest report -1
    // instead of being read from the chunks after it.
    const overrun = markerWithU32(marker_seed_layout.cue_count, 99);
    try testing.expectEqual(@as(i32, 2), api_v8.AIL_WAV_marker_count(overrun[0..].ptr));
    try testing.expectEqual(@as(i32, 22050), api_v8.AIL_WAV_marker_by_index(overrun[0..].ptr, 1, null));
    try testing.expectEqual(@as(i32, -1), api_v8.AIL_WAV_marker_by_index(overrun[0..].ptr, 2, null));

    // A labl body with no NUL is unreadable: the lookup misses instead of
    // handing out a string running into the next chunk.
    const unterminated = markerWithBytes(marker_seed_layout.labl1_body, "mark!");
    var unterminated_name: ?[*:0]const u8 = @ptrCast(&no_such_marker);
    try testing.expectEqual(@as(i32, 0), api_v8.AIL_WAV_marker_by_index(unterminated[0..].ptr, 0, &unterminated_name));
    try testing.expect(unterminated_name == null);
    try testing.expectEqual(@as(i32, -1), api_v8.AIL_WAV_marker_by_name(unterminated[0..].ptr, "mark"));
}

// --- Target 6: the Miles 9.x event enqueue ----------------------------------
//
// An event string reaches enqueue from game data: a soundbank event resolved
// by name, or text passed straight to MilesEnqueueEvent. The decoder is Target
// 1; enqueue turns a decoded step into library-owned state: one tracked
// SoundInstance per start_sound (names and labels copied onto the global
// allocator), names added to and removed from the cache set, presets added to
// the persist set, and per-label caps evicting instances. fuzz_test.zig fuzzes
// the caps and label grammar through MilesStartSoundInstance; this target
// drives the same state from the parse side and pairs entry points that must
// agree (decode walk vs instance list, enumeration vs pause/stop, persist list
// vs reported PersistCount).
//
// Choices come from a PRNG seeded by the input, not Smith draws: one weighted
// slice consumes the rest of the seed, so later draws would run dry and repeat
// the same minimal event. Hashing the whole seed also keeps seeds sharing a
// prefix apart.

const miles_ctx = struct {
    text: [1025]u8 = undefined,
    name: [25]u8 = undefined,
    other: [33]u8 = undefined,
    labels: [25]u8 = undefined,
    // The last start_sound step's label list, apart from `labels` so the query
    // below is the one a caller would write for this event.
    last_labels: [25]u8 = undefined,
};

const Range = struct { min: u8, max: u8, weight: u64 };

/// A sound reference, bank name or preset name: any byte but the ';'
/// separator or NUL.
const miles_name_ranges = [_]Range{
    .{ .min = 'a', .max = 'z', .weight = 40 },
    .{ .min = 'A', .max = 'Z', .weight = 20 },
    .{ .min = '0', .max = '9', .weight = 20 },
    .{ .min = '_', .max = '_', .weight = 10 },
    .{ .min = '-', .max = '-', .weight = 5 },
    .{ .min = '.', .max = '.', .weight = 5 },
    .{ .min = '/', .max = '/', .weight = 5 },
    .{ .min = '*', .max = '?', .weight = 5 },
    .{ .min = 0x80, .max = 0xFF, .weight = 5 },
};

/// A label list: the label names, the ',' and ' ' the tokenizer splits on, and
/// the '*' / '?' globs a query is written with.
const miles_label_ranges = [_]Range{
    .{ .min = 'a', .max = 'z', .weight = 40 },
    .{ .min = 'A', .max = 'Z', .weight = 20 },
    .{ .min = ',', .max = ',', .weight = 20 },
    .{ .min = ' ', .max = ' ', .weight = 20 },
    .{ .min = '0', .max = '9', .weight = 10 },
    .{ .min = '*', .max = '?', .weight = 5 },
    .{ .min = 0x80, .max = 0xFF, .weight = 5 },
};

fn randFromRanges(rand: std.Random, comptime ranges: []const Range) u8 {
    comptime var total: u64 = 0;
    inline for (ranges) |r| total += r.weight;
    var pick = rand.intRangeAtMost(u64, 0, total - 1);
    inline for (ranges) |r| {
        if (pick < r.weight) return rand.intRangeAtMost(u8, r.min, r.max);
        pick -= r.weight;
    }
    unreachable;
}

/// A step kind, weighted towards those enqueue acts on: start_sound creates an
/// instance, cache/purge and persist move the two counted sets, the rest are
/// only walked over.
fn randStepKind(rand: std.Random) u8 {
    return switch (rand.intRangeAtMost(u8, 0, 19)) {
        0...7 => 0, // start_sound
        8, 9 => 1, // cache_sounds
        10, 11 => 2, // purge_sounds
        12, 13 => 3, // persist
        14 => 4, // set_limits
        15 => 5, // comment
        else => 6, // version
    };
}

/// A NUL-terminated field of 0..`buf.len - 1` bytes (the event VM writes an
/// empty sound name for an unset field).
fn randMilesField(rand: std.Random, buf: []u8, comptime ranges: []const Range) [:0]const u8 {
    const n = rand.intRangeAtMost(usize, 0, buf.len - 1);
    for (buf[0..n]) |*b| b.* = randFromRanges(rand, ranges);
    buf[n] = 0;
    return buf[0..n :0];
}

/// A ':'-separated cache/purge name list, which the decoder splits into a
/// pointer array carved from its scratch. Names are short so three fit the
/// field with separators.
fn randMilesNameList(rand: std.Random, buf: []u8) [:0]const u8 {
    var scratch: [8]u8 = undefined;
    var used: usize = 0;
    const parts = rand.intRangeAtMost(usize, 1, 3);
    for (0..parts) |p| {
        if (used + scratch.len >= buf.len) break;
        if (p > 0) {
            buf[used] = ':';
            used += 1;
        }
        const name = randMilesField(rand, &scratch, &miles_name_ranges);
        @memcpy(buf[used..][0..name.len], name);
        used += name.len;
    }
    buf[used] = 0;
    return buf[0..used :0];
}

/// How many start_sound steps the public step decoder reads from `text`.
/// Enqueue runs the same decoder with the same 512-byte scratch, so this is
/// the instance count the event asked for before cap eviction.
fn countStartSteps(text: []const u8) usize {
    var scratch: [512]u8 align(8) = undefined;
    var p: [*:0]const u8 = @ptrCast(@constCast(text.ptr));
    var starts: usize = 0;
    var guard: usize = 0;
    while (guard < 256) : (guard += 1) {
        var step_out: ?*openmiles.event.EVENT_STEP_INFO = null;
        const next = api_v8.AIL_next_event_step(@ptrCast(p), &step_out, &scratch, scratch.len) orelse break;
        if (step_out.?.type == @backingInt(openmiles.event.StepType.start_sound)) starts += 1;
        p = @ptrCast(next);
    }
    return starts;
}

/// Hands the library a malloc'd copy to own (FREE_EVENT), so parse and free
/// are one boundary: a length disagreeing with the allocation is a heap
/// overflow, and a queue still pointing into the freed buffer a use-after-free.
fn enqueueOwned(text: []const u8, user_buffer_len: i32) u64 {
    const buf: [*]u8 = @ptrCast(std.c.malloc(text.len + 1) orelse return 0);
    @memcpy(buf[0..text.len], text);
    buf[text.len] = 0;
    return api_miles.MilesEnqueueEvent(buf, null, user_buffer_len, 0x2, 0);
}

const InstanceView = struct {
    instance_id: u64,
    queued_id: u64,
    status: i32,
    sound: []const u8,
};

/// Every instance the enumeration reports, with the fields a caller reads back.
fn collectInstances(views: []InstanceView) usize {
    var next: ?*anyopaque = @ptrFromInt(std.math.maxInt(usize)); // MSS_FIRST
    var info: api_miles.MILESEVENTSOUNDINFO = undefined;
    var n: usize = 0;
    while (api_miles.MilesEnumerateSoundInstances(null, &next, 0, null, 0, @ptrCast(&info)) != 0) {
        if (n == views.len) return n;
        views[n] = .{
            .instance_id = info.InstanceID,
            .queued_id = info.QueuedID,
            .status = info.Status,
            .sound = std.mem.span(info.UsedSound.?),
        };
        n += 1;
    }
    return n;
}

fn countInstancesMatching(query: ?[*:0]const u8) u64 {
    var next: ?*anyopaque = @ptrFromInt(std.math.maxInt(usize));
    var info: api_miles.MILESEVENTSOUNDINFO = undefined;
    var n: u64 = 0;
    while (api_miles.MilesEnumerateSoundInstances(null, &next, 0, query, 0, @ptrCast(&info)) != 0) n += 1;
    return n;
}

fn countPersists() u64 {
    var next: ?*anyopaque = @ptrFromInt(std.math.maxInt(usize));
    var name: ?[*:0]const u8 = null;
    var n: u64 = 0;
    while (api_miles.MilesEnumeratePresetPersists(null, &next, &name) != 0) {
        _ = std.mem.span(name.?);
        n += 1;
    }
    return n;
}

fn milesState() api_miles.MILESEVENTSTATE {
    var st: api_miles.MILESEVENTSTATE = undefined;
    api_miles.MilesGetEventSystemState(null, &st);
    return st;
}

fn fuzzMilesEnqueueOne(ctx: *miles_ctx, smith: *std.testing.Smith) anyerror!void {
    // Outside a fuzzing build the whole seed is available; under the fuzzer
    // `in` is null and the draw is the fuzzer's, so a mutated input still
    // reaches every decision.
    const seed: u64 = if (smith.in) |bytes|
        std.hash.Wyhash.hash(0, bytes)
    else
        smith.value(u64);
    var prng = std.Random.DefaultPrng.init(seed);
    const rand = prng.random();

    api_miles.MilesClearEventQueue();
    defer {
        api_miles.MilesClearEventQueue();
        _ = api_miles.MilesSetSoundLabelLimits(null, "");
    }
    // Caps first, so start_sound steps with a capped label run the eviction.
    _ = api_miles.MilesSetSoundLabelLimits(null, randMilesField(rand, &ctx.other, &miles_label_ranges).ptr);

    // The shipped constructor builds the event: the fuzzer picks field
    // *values* (names, labels, name lists, cap strings) while the step layout
    // is one the encoder really writes. Layout is Target 1's job; this tests
    // what enqueue does with a decoded step.
    const ev = openmiles.event.EventConstruct.create(testing.allocator) orelse return error.NoEvent;
    const steps = rand.intRangeAtMost(usize, 1, 3);
    for (0..steps) |_| {
        switch (randStepKind(rand)) {
            0 => {
                const name = randMilesField(rand, &ctx.name, &miles_name_ranges);
                const labels = randMilesField(rand, &ctx.labels, &miles_label_ranges);
                @memcpy(ctx.last_labels[0..labels.len], labels);
                ctx.last_labels[labels.len] = 0;
                _ = ev.addStartSound(.{
                    .soundname = name.ptr,
                    .presetname = null,
                    .presetisdynamic = 0,
                    .eventname = null,
                    .markerstart = null,
                    .markerend = null,
                    .statevar = null,
                    .varinit = null,
                    .labels = labels.ptr,
                    .stream = 0,
                    .canload = 0,
                    .delaymin = 0,
                    .delaymax = 0,
                    .priority = 0,
                    .loopcount = 0,
                    .startoffset = null,
                    .volmin = 0,
                    .volmax = 0,
                    .pitchmin = -127,
                    .pitchmax = 127,
                    .fadeintime = 0,
                    .evictiontype = 0,
                    .selecttype = 0,
                });
            },
            1, 2 => {
                const lib = randMilesField(rand, &ctx.name, &miles_name_ranges);
                const list = randMilesNameList(rand, &ctx.other);
                _ = ev.addCacheSounds(if (rand.boolean()) .cache_sounds else .purge_sounds, lib.ptr, list.ptr);
            },
            3 => {
                const preset = randMilesField(rand, &ctx.name, &miles_name_ranges);
                const labels = randMilesField(rand, &ctx.labels, &miles_label_ranges);
                _ = ev.addPersist(preset.ptr, preset.ptr, labels.ptr, 0);
            },
            4 => {
                const name = randMilesField(rand, &ctx.name, &miles_name_ranges);
                const limits = randMilesField(rand, &ctx.other, &miles_label_ranges);
                _ = ev.addSoundLimit(name.ptr, limits.ptr);
            },
            5 => _ = ev.addOneString(.comment, randMilesField(rand, &ctx.name, &miles_name_ranges)),
            else => _ = ev.addOneString(.version, "4"),
        }
    }

    // close() consumes the builder; everything after works on a copy the
    // enqueue owns.
    const built = ev.close() orelse return error.NoEvent;
    defer std.c.free(built);
    const nul = std.mem.indexOfScalar(u8, built[0 .. ctx.text.len - 1], 0) orelse return;
    const raw = built[0..nul];
    if (raw.len == 0 or raw.len > ctx.text.len - 1) return;
    @memcpy(ctx.text[0..raw.len], raw);

    // Malformations: a cut anywhere (a half-written bank record), a NUL inside
    // a field, and raw bytes over a run of fields.
    var len: usize = raw.len;
    if (rand.intRangeAtMost(u8, 0, 7) == 0) len = rand.intRangeAtMost(usize, 0, raw.len);
    if (len == 0) return;
    if (rand.intRangeAtMost(u8, 0, 3) == 0) {
        const holes = rand.intRangeAtMost(usize, 1, 3);
        for (0..holes) |_| ctx.text[rand.intRangeAtMost(usize, 0, len - 1)] = 0;
    }
    if (rand.intRangeAtMost(u8, 0, 3) == 0) {
        const at = rand.intRangeAtMost(usize, 0, len - 1);
        const n = rand.intRangeAtMost(usize, 0, len - at);
        for (0..n) |j| ctx.text[at + j] = randFromRanges(rand, &miles_name_ranges);
    }
    const text = ctx.text[0..len];
    ctx.text[len] = 0; // however it was cut or overwritten, this is a C string

    const starts = countStartSteps(text);
    const first_qid = enqueueOwned(text, rand.intRangeAtMost(i32, -8, 64));
    try testing.expect(first_qid != 0);

    var views: [256]InstanceView = undefined;
    const n = collectInstances(&views);
    try testing.expect(n <= starts);
    for (views[0..n], 0..) |v, j| {
        // A name is copied from a field of the text; a longer one is a read
        // past the buffer the library was handed.
        try testing.expect(v.sound.len <= text.len);
        try testing.expect(v.instance_id != 0);
        try testing.expect(v.status == 0x1 or v.status == 0x2 or v.status == 0x4);
        // Two entries with one id: the array was compacted into a slot still
        // holding the pointer it moved out of.
        for (views[0..j]) |prev| try testing.expect(prev.instance_id != v.instance_id);
    }

    // Enumeration, pause and resume share one label predicate and must report
    // the same set. Half the time the query is this event's own start-step
    // label list, so the predicate must really match.
    const last: [*:0]const u8 = @ptrCast(&ctx.last_labels);
    const query: [*:0]const u8 = if (last[0] != 0 and rand.boolean())
        last
    else
        randMilesField(rand, &ctx.labels, &miles_label_ranges).ptr;
    const matched = countInstancesMatching(query);
    try testing.expectEqual(matched, api_miles.MilesPauseSoundInstances(query, 0));
    try testing.expectEqual(matched, api_miles.MilesResumeSoundInstances(query, 0));
    try testing.expectEqual(@as(u64, n), countInstancesMatching(null));

    // The cache and persist list are sets keyed by name, so a second enqueue
    // keeps both counts; growth per enqueue is the leak this catches.
    const st_before = milesState();
    const second_qid = enqueueOwned(text, 0);
    try testing.expect(second_qid != first_qid);
    const st_after = milesState();
    try testing.expectEqual(st_before.LoadedSoundCount, st_after.LoadedSoundCount);
    try testing.expectEqual(st_before.PersistCount, st_after.PersistCount);
    try testing.expectEqual(@as(i32, @intCast(countPersists())), st_after.PersistCount);
    try testing.expect(st_after.LoadedSoundCount >= 0);

    // Processing the queue runs the state machine over the same array.
    _ = api_miles.MilesBeginEventQueueProcessing();
    _ = api_miles.MilesCompleteEventQueueProcessing();
    const st_done = milesState();
    const total = collectInstances(&views);
    try testing.expect(total <= 2 * starts);
    try testing.expect(st_done.PlayingSoundCount >= 0);
    try testing.expect(st_done.PlayingSoundCount <= @as(i32, @intCast(total)));

    // Stopping all removes exactly what the enumeration reported; an emptied
    // queue enumerates empty.
    try testing.expectEqual(@as(u64, total), api_miles.MilesStopSoundInstances(null, 0));
    try testing.expectEqual(@as(usize, 0), collectInstances(&views));
}

// Seeds are real-data event shapes in the decoder's field order. A seed only
// needs to be long enough to carry a full event: the target's PRNG spreads it
// over every choice.
const seed_version = "9;4;";
const seed_start_music = "1;MUS/FLUTE;0;EVT_MUS;M_START;M_END;music,amb;0;0;0;0000;0000;00;00;;0.000000;0.000000;-127.000000;127.000000;0.000000;0;0;";
const seed_start_sfx = "1;SFX/KICK;0;EVT_SFX;M_START;M_END;sfx,amb;0;1;0;0000;0000;0a;00;;0.000000;1.000000;-127.000000;127.000000;0.000000;0;0;";
const seed_cache = "5;MUS.MLB;FLUTE:CLARINET:VIOLIN;";
const seed_purge = "6;MUS.MLB;VIOLIN;";
const seed_persist = "8;preset_a;save1;music;0;";
const seed_limits = "7;limname;music 2:amb 0:sfx 4;";
const seed_ramp = "10;VAR_pitch;music,amb;VAR_vol;1.500000;1;1;2;";
const seed_lfo = "15;LFO1;0;1.000000;2.000000;0;0;0;0;1;";
const seed_glob = "1;sound*?;0;;;;*music;0;0;0;0000;0000;00;00;;0.000000;0.000000;-127.000000;127.000000;0.000000;0;0;";
const seed_utf8 = "1;caf\xC3\xA9;0;;;;caf\xC3\xA9,amb;0;0;0;0000;0000;00;00;;0.000000;0.000000;-127.000000;127.000000;0.000000;0;0;";

const miles_corpus = [_][]const u8{
    // The full shape: two start_sound steps under a cap, a cached name list, a
    // purge of one of those names, a persisted preset and a limits step.
    seed_version ++ seed_start_music ++ seed_start_sfx ++ seed_cache ++ seed_purge ++ seed_persist ++ seed_limits,
    // A start step after a comment, with the cache set the counts are read from.
    seed_version ++ "4;level_one_music" ++ seed_start_music ++ seed_cache ++ seed_limits,
    // A ramp and an LFO between two start steps: the walk passes step types
    // enqueue ignores.
    seed_version ++ seed_start_sfx ++ seed_ramp ++ seed_lfo ++ seed_start_music,
    // Globs and multi-byte characters in the names, a trailing-colon name list,
    // and an empty sound name.
    seed_glob ++ seed_utf8 ++ "5;MUS.MLB;snd1:;" ++ "1;;;0;;;;music;0;0;0;0000;0000;00;00;;0.000000;0.000000;-127.000000;127.000000;0.000000;0;0;",
    // Truncations: a half-written bank record on disk is a prefix of a
    // well-formed event.
    (seed_version ++ seed_start_music ++ seed_cache ++ seed_persist)[0..160],
    (seed_version ++ seed_start_music ++ seed_cache)[0..120],
    (seed_version ++ seed_start_music)[0..80],
    (seed_version ++ seed_start_music)[0..24],
    seed_version,
    "",
};

test "fuzz: Miles event enqueue, instance lifecycle, and cache bookkeeping" {
    var ctx: miles_ctx = .{};
    try std.testing.fuzz(&ctx, fuzzMilesEnqueueOne, .{ .corpus = &miles_corpus });
}

// Pins that a well-formed event reaches the state the target above asserts
// on: two start_sound steps, a cached name list, a persist and a cap.
test "a well-formed Miles event enqueues the instances, cache and preset it names" {
    api_miles.MilesClearEventQueue();
    api_miles.MilesShutdownEventSystem(); // clears the cache and persist sets
    defer {
        api_miles.MilesClearEventQueue();
        _ = api_miles.MilesSetSoundLabelLimits(null, "");
    }
    const base = milesState();

    const ev = openmiles.event.EventConstruct.create(testing.allocator).?;
    for ([_][]const u8{ "kick:0", "snare:0" }) |name| {
        _ = ev.addStartSound(.{
            .soundname = @ptrCast(@constCast(name.ptr)),
            .presetname = null,
            .presetisdynamic = 0,
            .eventname = null,
            .markerstart = null,
            .markerend = null,
            .statevar = null,
            .varinit = null,
            .labels = @constCast("music,amb"),
            .stream = 0,
            .canload = 0,
            .delaymin = 0,
            .delaymax = 0,
            .priority = 0,
            .loopcount = 0,
            .startoffset = null,
            .volmin = 0,
            .volmax = 0,
            .pitchmin = -127,
            .pitchmax = 127,
            .fadeintime = 0,
            .evictiontype = 0,
            .selecttype = 0,
        });
    }
    _ = ev.addCacheSounds(.cache_sounds, "MUS.MLB", "a:bee:cee");
    _ = ev.addPersist("preset_a", "save1", "music", 0);
    _ = ev.addSoundLimit("limname", "music 2:amb 2");
    // close() consumes the builder, so the text is the only copy of the event.
    const built = ev.close().?;
    defer std.c.free(built);
    const text = built[0..std.mem.indexOfScalar(u8, built[0..1024], 0).?];

    // The decoder walk the target compares against sees both start steps.
    try testing.expectEqual(@as(usize, 2), countStartSteps(text));
    _ = api_miles.MilesSetSoundLabelLimits(null, "music 2:amb 2");
    try testing.expect(enqueueOwned(text, 0) != 0);

    var views: [16]InstanceView = undefined;
    const n = collectInstances(&views);
    try testing.expectEqual(@as(usize, 2), n);
    try testing.expectEqualStrings("kick", views[0].sound);
    try testing.expectEqualStrings("snare", views[1].sound);
    try testing.expectEqual(views[0].queued_id, views[1].queued_id);
    try testing.expect(views[0].instance_id != views[1].instance_id);
    try testing.expectEqual(@as(u64, 2), countInstancesMatching("music"));
    try testing.expectEqual(@as(u64, 2), countInstancesMatching("amb"));

    const after = milesState();
    try testing.expectEqual(base.LoadedSoundCount + 3, after.LoadedSoundCount);
    try testing.expectEqual(base.PersistCount + 1, after.PersistCount);
    try testing.expectEqual(after.PersistCount, @as(i32, @intCast(countPersists())));

    // Re-enqueuing adds no cache or preset names (sets keyed by name), and the
    // two caps keep the instance list from growing.
    try testing.expect(enqueueOwned(text, 0) != 0);
    const again = milesState();
    try testing.expectEqual(after.LoadedSoundCount, again.LoadedSoundCount);
    try testing.expectEqual(after.PersistCount, again.PersistCount);
    try testing.expectEqual(@as(usize, 2), collectInstances(&views));
    try testing.expectEqual(@as(u64, 2), api_miles.MilesStopSoundInstances(null, 0));
    try testing.expectEqual(@as(usize, 0), collectInstances(&views));

    // A cap of 0 evicts every instance with the label before the enforcing
    // step adds its own, so one run of the two start steps leaves only the
    // second instance.
    _ = api_miles.MilesSetSoundLabelLimits(null, "music 0");
    try testing.expect(enqueueOwned(text, 0) != 0);
    try testing.expectEqual(@as(u64, 1), countInstancesMatching("music"));
    try testing.expectEqual(@as(usize, 1), collectInstances(&views));
    try testing.expectEqual(@as(u64, 1), api_miles.MilesStopSoundInstances(null, 0));
    try testing.expectEqual(@as(usize, 0), collectInstances(&views));
}

// --- Target 7: the MP3 image inspector and frame enumerator ------------------
//
// `mp3.inspect` takes a raw image pointer and an i32 size from the filesystem;
// `mp3.enumerateFrames` walks it: skips an ID3v2 tag anywhere in the stream,
// slides a 4-byte window for an 11-bit frame sync, and turns each header's
// bitrate/sample-rate fields into a frame length it consumes. All are
// attacker-declared, and one miscomputed frame length desynchronizes every
// later frame, so returned lengths and pointers are consistent only if nothing
// was miscounted. fuzz_test.zig feeds random bytes and asserts only a step
// cap; this target builds images from real Layer III frames, ID3v2 tags and
// VBR headers, lies about individual header fields, and checks the cursor
// invariant after every step.

const mp3_ctx = struct {
    buf: [2048]u8 = undefined,
};

/// MP3 bytes: the 0xFF/0xE0 frame syncs, the ASCII of a Xing/Info/LAME header
/// and an ID3v1 "TAG", the rest arbitrary.
const mp3_byte_weights: []const Weight = &.{
    w(0xFF, 0xFF, 30), // frame sync lead
    w(0xE0, 0xEF, 20), // frame sync follow
    w(0x00, 0x7F, 20), // side info, payloads
    w('X', 'X', 4),
    w('i', 'i', 4),
    w('n', 'n', 4),
    w('g', 'g', 4),
    w('I', 'I', 2),
    w('f', 'f', 2),
    w('o', 'o', 2),
    w('T', 'T', 2),
    w('A', 'A', 2),
    w('G', 'G', 2),
};

/// Write a 4-byte Layer III header. The two fixed bytes are sync + MPEG-1 +
/// Layer III + no CRC; the other two carry the frame-length fields, so 0xF
/// (bad bitrate) or 3 (reserved sample rate) must be rejected unconsumed.
fn putFrameHeader(buf: []u8, at: usize, bitrate_index: u8, sf_index: u8, padding: bool) void {
    buf[at] = 0xFF;
    buf[at + 1] = 0xFB;
    buf[at + 2] = (bitrate_index << 4) | (sf_index << 2) | (@as(u8, @intFromBool(padding)) << 1);
    buf[at + 3] = 0xC0; // stereo
}

/// The frame length the parser derives from a header, or 0 if rejected.
/// Written out, not reused from mp3.zig, so the corpus and assertions check
/// the SDK rule independently.
fn mpeg1Layer3FrameLen(bitrate: i32, sample_rate: i32, padding: bool) usize {
    if (sample_rate <= 0 or bitrate <= 0) return 0;
    return @intCast(@divTrunc(144 * bitrate, sample_rate) + @as(i32, @intFromBool(padding)));
}

/// An ID3v2.3/2.4 header with a 28-bit synchsafe body size, optionally with
/// the v2.4 footer flag. Both the initial and mid-stream skip must survive a
/// size claiming more than the image holds.
fn putId3v2(buf: []u8, at: usize, body_len: u32, footer: bool) void {
    @memcpy(buf[at..][0..3], "ID3");
    buf[at + 3] = 3; // version
    buf[at + 4] = 0;
    buf[at + 5] = if (footer) 0x10 else 0;
    const s: u32 = body_len & 0x0FFF_FFFF;
    buf[at + 6] = @intCast((s >> 21) & 0x7F);
    buf[at + 7] = @intCast((s >> 14) & 0x7F);
    buf[at + 8] = @intCast((s >> 7) & 0x7F);
    buf[at + 9] = @intCast(s & 0x7F);
}

/// Build one stream into `ctx.buf` and return its length: an optional leading
/// ID3v2 tag, frames (the first optionally carrying a Xing/Info VBR header),
/// an optional ID3v2 tag between frames, and an optional trailing ID3v1 tag.
/// Drawn sizes are written as declared, so the image often claims more than
/// it holds.
fn buildMp3Image(ctx: *mp3_ctx, smith: *std.testing.Smith) usize {
    var at: usize = 0;
    if (smith.boolWeighted(1, 2)) {
        const body: usize = smith.index(64);
        if (at + 10 + body > ctx.buf.len) return at;
        const declared: u32 = switch (smith.index(6)) {
            0 => @intCast(body),
            1 => @intCast(body + 1),
            2 => 0x0FFF_FFFF,
            3 => @as(u32, @intCast(body)) -| 1,
            else => @intCast(smith.index(256)),
        };
        putId3v2(&ctx.buf, at, declared, smith.boolWeighted(2, 1));
        at += 10;
        smith.bytesWeighted(ctx.buf[at..][0..body], mp3_byte_weights);
        at += body;
    }

    const frames: usize = 2 + smith.index(5);
    var f: usize = 0;
    while (f < frames) : (f += 1) {
        if (at + 8 > ctx.buf.len) break;
        // Bitrate index 1..14 is tabulated; 0 (free format) and 0xF (bad)
        // occur in real files and must be refused, not turned into a length.
        const bitrate_index: u8 = switch (smith.index(8)) {
            0 => 0,
            1 => 0x0F,
            else => 1 + @as(u8, @intCast(smith.index(14))),
        };
        const sf_index: u8 = switch (smith.index(5)) {
            0 => 3, // reserved
            else => @intCast(smith.index(3)),
        };
        const padding = smith.boolWeighted(1, 1);
        putFrameHeader(&ctx.buf, at, bitrate_index, sf_index, padding);
        const body = mpeg1Layer3FrameLen(
            openmiles.mp3.MPEG_bit_rate[0][@min(bitrate_index, 14)],
            openmiles.mp3.MPEG_sample_rate[0][0][sf_index & 3],
            padding,
        );
        if (at + 4 + body > ctx.buf.len) {
            at += 4;
            break;
        }
        smith.bytesWeighted(ctx.buf[at + 4 ..][0..body], mp3_byte_weights);
        at += 4 + body;

        // A VBR header goes in the first frame's payload, where the parser
        // looks before consuming the frame.
        if (f == 0 and smith.boolWeighted(1, 2)) {
            const tag: usize = smith.index(16);
            if (at + tag <= ctx.buf.len) {
                smith.bytesWeighted(ctx.buf[at..][0..tag], mp3_byte_weights);
                // Written after the fill: the parser finds the tag by these
                // four identifier bytes.
                @memcpy(ctx.buf[at..][0..4], if (smith.boolWeighted(1, 1)) "Xing" else "Info");
            }
        }
        // A tag between frames: the mid-stream skip in enumerateFrames.
        if (f + 1 < frames and smith.boolWeighted(3, 1)) {
            const tag_body: usize = smith.index(48);
            if (at + 10 + tag_body > ctx.buf.len) break;
            putId3v2(&ctx.buf, at, @intCast(tag_body + smith.index(4)), smith.boolWeighted(1, 2));
            at += 10 + tag_body;
        }
    }

    if (smith.boolWeighted(1, 1) and at + 128 <= ctx.buf.len) {
        @memcpy(ctx.buf[at..][0..3], "TAG");
        smith.bytesWeighted(ctx.buf[at + 3 ..][0..125], mp3_byte_weights);
        at += 128;
    }
    return at;
}

/// After every step the cursor and remaining-byte count must describe the same
/// window: the enumerator advances `ptr` one byte per byte taken off
/// `bytes_left`, so they agree only if no read walked off either end. A
/// frame's numbers must be usable to decode `data_size` bytes from
/// `byte_offset`.
fn expectCursorState(es: *const openmiles.mp3.MP3_INFO, img: [*]const u8, img_len: usize) !void {
    const ptr = es.ptr orelse return error.NoCursor;
    const start = es.start_MP3_data orelse return error.NoStart;
    const end = es.end_MP3_data orelse return error.NoEnd;
    const lo = @intFromPtr(img);
    const hi = lo + img_len;
    try testing.expect(@intFromPtr(start) >= lo and @intFromPtr(start) <= hi);
    try testing.expect(@intFromPtr(end) >= @intFromPtr(start) and @intFromPtr(end) < hi);
    try testing.expect(@intFromPtr(ptr) >= @intFromPtr(start) and @intFromPtr(ptr) <= @intFromPtr(end) + 1);
    try testing.expectEqual(@intFromPtr(end) + 1, @intFromPtr(ptr) + @as(usize, @intCast(es.bytes_left)));
    try testing.expect(es.bytes_left >= 0);
    // Offsets are relative to the first MP3 byte, so they cannot precede it.
    try testing.expect(es.byte_offset >= 0);
    try testing.expect(es.next_frame_expected >= 0);
}

fn expectFrameState(es: *const openmiles.mp3.MP3_INFO, img: [*]const u8, img_len: usize) !void {
    try expectCursorState(es, img, img_len);
    const start = es.start_MP3_data orelse return error.NoStart;
    const lo = @intFromPtr(img);
    const hi = lo + img_len;
    // A reported frame is one the decoder will be handed.
    try testing.expect(es.data_size > 0);
    try testing.expect(es.header_size == 4 or es.header_size == 6);
    try testing.expect(es.bit_rate > 0);
    try testing.expect(es.sample_rate > 0);
    try testing.expect(es.channels_per_sample == 1 or es.channels_per_sample == 2);
    try testing.expect(es.samples_per_frame == 576 or es.samples_per_frame == 1152);
    try testing.expect(es.MPEG1 == 0 or es.MPEG1 == 1);
    try testing.expect(es.MPEG25 == 0 or es.MPEG25 == 1);
    // The frame runs from the header at byte_offset to the cursor; a caller
    // decodes that span, so it must fit in the image.
    const frame_start = @intFromPtr(start) + @as(usize, @intCast(es.byte_offset));
    try testing.expect(frame_start >= lo);
    try testing.expect(frame_start <= @intFromPtr(es.end_MP3_data.?) + 1);
    try testing.expect(hi - frame_start >= @as(usize, @intCast(es.data_size + es.header_size + es.side_info_size)));
    // LAME delay/padding are 12-bit fields; out of range reports -1, never a
    // wrapped value.
    try testing.expect(es.enc_delay >= -1 and es.enc_delay <= 4096);
    try testing.expect(es.enc_padding >= -1 and es.enc_padding <= 4096);
}

fn fuzzMp3One(ctx: *mp3_ctx, smith: *std.testing.Smith) anyerror!void {
    const len = buildMp3Image(ctx, smith);
    if (len == 0) return;
    const img = ctx.buf[0..len];

    var es: openmiles.mp3.MP3_INFO = .{};
    openmiles.mp3.inspect(&es, @ptrCast(img.ptr), @intCast(len));
    try testing.expectEqual(@as(i32, @intCast(len)), es.MP3_image_size);
    try expectCursorState(&es, img.ptr, len);
    // The tag pointer names the tag at the image head; audio starts at the
    // tag's end (a tag that fits) or the image head (one claiming more than
    // the file holds).
    if (es.ID3v2) |p| {
        try testing.expectEqual(@intFromPtr(img.ptr), @intFromPtr(p));
        try testing.expect(es.ID3v2_size > 0);
        if (es.start_MP3_data) |s| {
            try testing.expect(@intFromPtr(s) == @intFromPtr(p) or
                @intFromPtr(s) >= @intFromPtr(p) + @as(usize, @intCast(es.ID3v2_size)));
        }
    }
    if (es.ID3v1) |p| {
        try testing.expect(@intFromPtr(p) + 128 <= @intFromPtr(img.ptr) + len);
    }

    // Walk every frame, checking the cursor and progress after each: two
    // successive frames at one offset would spin a caller's decode loop.
    var prev: usize = 0;
    var frames: usize = 0;
    while (openmiles.mp3.enumerateFrames(&es) != 0) {
        try expectFrameState(&es, img.ptr, len);
        const at = @intFromPtr(es.ptr.?) - @intFromPtr(img.ptr);
        try testing.expect(at > prev);
        try testing.expect(at <= len);
        prev = at;
        frames += 1;
        if (frames > 100_000) return error.WalkDidNotTerminate;
    }
    // A stopped walk leaves the cursor inside the image with a non-negative
    // remainder, whatever half-finished header it stopped on.
    try expectCursorState(&es, img.ptr, len);
}

const mp3_frame_seed = [_]u8{ 0xFF, 0xFB, 0x90, 0xC0 };
const mp3_xing_seed = "ID3" ++ "\x03\x00\x00" ++ "\x00\x00\x00\x0A" ++ "abcdefghij" ++
    mp3_frame_seed[0..] ++ "\x00\x00\x00\x00\x00\x00\x00\x00" ++
    "Xing" ++ "\x00\x00\x00\x0F" ++ "\x00\x00\x00\x0A" ++ "\x00\x00\x30\x00" ++
    mp3_frame_seed[0..] ++ "\x00\x00\x00\x00\x00\x00\x00\x00";

const mp3_corpus = [_][]const u8{
    // A tagged VBR stream: ID3v2, a Xing frame, a plain frame, ID3v1.
    mp3_xing_seed,
    // The same stream without the tags, so the first bytes are a frame header.
    mp3_frame_seed[0..] ++ "\x00\x00\x00\x00\x00\x00\x00\x00",
    // A header the parser must reject (bad bitrate, reserved sample rate,
    // free format) before a good one.
    mp3_frame_seed[0..] ++ "\xFF\xFF\xFF\xFF" ++ mp3_frame_seed[0..] ++ "\x00\x00\x00\x00",
    // A tag claiming 256 MiB of body, then a frame.
    "ID3" ++ "\x03\x00\x00" ++ "\x7F\x7F\x7F\x7F" ++ mp3_frame_seed[0..] ++ "\x00\x00",
    // A lone sync with nothing behind it.
    "\xFF\xFB",
    "",
};

test "fuzz: MP3 image inspector and frame enumerator" {
    var ctx: mp3_ctx = .{};
    try std.testing.fuzz(&ctx, fuzzMp3One, .{ .corpus = &mp3_corpus });
}

// --- Target 8: the DLS container split (find / extract / list) ---------------
//
// A merged .mil image holds an XMIDI sequence and a RIFF/DLS bank in one
// buffer. `AIL_find_DLS` reports where each starts without copying;
// `AIL_extract_DLS` copies them out for a caller loading the halves
// separately. Callers dereference every returned pointer and length unchecked.
// fuzz_test.zig runs them over random bytes; this target builds both
// containers as they nest in a real file, lies about their declared sizes, and
// checks the returned bytes are the input bytes, at a length that fits.

const dls_ctx = struct {
    buf: [2048]u8 = undefined,
};

/// Write an XDIR-wrapped XMIDI image (FORM/XDIR/CAT/XMID/FORM/XMID/EVNT) and
/// return the offset the DLS bank should start at.
fn buildXmiImage(buf: []u8, smith: *std.testing.Smith) usize {
    const evnt_len: usize = 8 + smith.index(24);
    const xmid_inner: usize = 8 + 8 + evnt_len;
    const cat_body: usize = 4 + xmid_inner;
    var at: usize = 0;
    @memcpy(buf[at..][0..4], "FORM");
    putBe32(buf, at + 4, declaredSize(smith, 4 + 4 + 4 + cat_body));
    @memcpy(buf[at + 8 ..][0..4], "XDIR");
    at += 12;
    @memcpy(buf[at..][0..4], "CAT ");
    putBe32(buf, at + 4, declaredSize(smith, cat_body));
    @memcpy(buf[at + 8 ..][0..4], "XMID");
    at += 12;
    @memcpy(buf[at..][0..4], "FORM");
    putBe32(buf, at + 4, declaredSize(smith, xmid_inner));
    @memcpy(buf[at + 8 ..][0..4], "XMID");
    at += 12;
    @memcpy(buf[at..][0..4], "EVNT");
    putBe32(buf, at + 4, declaredSize(smith, evnt_len));
    smith.bytes(buf[at + 8 ..][0..evnt_len]);
    return at + 8 + evnt_len;
}

/// Write a RIFF/DLS bank: a LIST/INFO group, an instrument collection, and a
/// LIST/adtl group with a `labl` chunk, from which the listing reads the
/// instrument count.
fn buildDlsImage(buf: []u8, at: usize, smith: *std.testing.Smith) usize {
    var p = at;
    @memcpy(buf[p..][0..4], "RIFF");
    putBe32(buf, p + 4, declaredSize(smith, 4 + 4 + 8 + 8 + 12 + 8 + 4 + 8));
    @memcpy(buf[p + 8 ..][0..4], "DLS ");
    p += 12;
    @memcpy(buf[p..][0..4], "LIST");
    putBe32(buf, p + 4, declaredSize(smith, 4 + 8));
    @memcpy(buf[p + 8 ..][0..4], "INFO");
    p += 12;
    @memcpy(buf[p..][0..4], "colh");
    putBe32(buf, p + 4, declaredSize(smith, 12));
    putBe32(buf, p + 8, @intCast(smith.index(64)));
    p += 20;
    @memcpy(buf[p..][0..4], "LIST");
    putBe32(buf, p + 4, declaredSize(smith, 4 + 8 + 4));
    @memcpy(buf[p + 8 ..][0..4], "adtl");
    @memcpy(buf[p + 12 ..][0..4], "labl");
    putBe32(buf, p + 16, declaredSize(smith, 4));
    putBe32(buf, p + 20, @intCast(smith.index(4)));
    return p + 24;
}

fn fuzzDlsSplitOne(ctx: *dls_ctx, smith: *std.testing.Smith) anyerror!void {
    // A merged .mil puts the XMIDI sequence before the DLS bank; a standalone
    // bank has none. Every input reaches the split with a bank in it.
    var at: usize = if (smith.index(2) == 0) buildXmiImage(&ctx.buf, smith) else 0;
    if (at + 64 > ctx.buf.len) return;
    at = buildDlsImage(&ctx.buf, at, smith);
    const img = ctx.buf[0..at];

    var xo: ?*anyopaque = null;
    var xl: u32 = 0;
    var do_: ?*anyopaque = null;
    var dl: u32 = 0;
    const found = api_dls.AIL_find_DLS(@ptrCast(img.ptr), @intCast(img.len), &xo, &xl, &do_, &dl);

    // Every returned pointer is interior to this buffer and its length must
    // fit: a caller walks these without a bounds check.
    const lo = @intFromPtr(img.ptr);
    if (do_) |p| {
        const off = @intFromPtr(p) - lo;
        try testing.expect(off <= img.len);
        try testing.expectEqual(@as(usize, dl), img.len - off);
    } else try testing.expectEqual(@as(u32, 0), dl);
    if (xo) |p| {
        const off = @intFromPtr(p) - lo;
        try testing.expect(off <= img.len);
        try testing.expect(@as(usize, xl) <= img.len - off);
    } else try testing.expectEqual(@as(u32, 0), xl);
    // A reported XMI ends where the bank begins; an overlap would make the
    // second load re-read the first one's bytes.
    if (xo != null and do_ != null) try testing.expect(xl == @intFromPtr(do_.?) - lo);

    // extract_DLS copies the same regions, byte-identical to what find_DLS
    // reported.
    var exo: ?*anyopaque = null;
    var exl: u32 = 0;
    var edo: ?*anyopaque = null;
    var edl: u32 = 0;
    const extracted = api_dls.AIL_extract_DLS(@ptrCast(img.ptr), @intCast(img.len), &exo, &exl, &edo, &edl, null);
    defer freeLock(exo);
    defer freeLock(edo);
    if (extracted != 0) {
        const bank: ?[*]const u8 = if (edo) |p| @ptrCast(p) else null;
        const at_off: usize = if (do_) |p| @intFromPtr(p) - lo else img.len;
        if (bank) |b| try testing.expectEqualSlices(u8, img[at_off..][0..@intCast(edl)], b[0..@intCast(edl)]);
        try testing.expectEqual(@as(u32, dl), edl);
    }
    if (exo) |p| {
        const x: [*]const u8 = @ptrCast(p);
        const off: usize = if (xo) |q| @intFromPtr(q) - lo else 0;
        try testing.expectEqualSlices(u8, img[off..][0..@intCast(exl)], x[0..@intCast(exl)]);
    }
    try testing.expectEqual(found == 1, extracted == 1);

    // The listing is a C string a game prints: its terminator lies inside the
    // block the caller frees, and its length equals the reported size.
    var lst: ?*anyopaque = null;
    var lsz: u32 = 0;
    if (api_dls.AIL_list_DLS(@ptrCast(img.ptr), &lst, &lsz, 0, "fuzz") != 0) {
        defer freeLock(lst);
        const text: [*:0]const u8 = @ptrCast(@alignCast(lst.?));
        try testing.expectEqual(@as(usize, lsz), std.mem.span(text).len);
        try testing.expect(lsz > 0);
        try testing.expect(std.mem.indexOf(u8, std.mem.span(text), "fuzz") != null);
    } else {
        try testing.expectEqual(@as(u32, 0), lsz);
    }
}

const dls_corpus = [_][]const u8{
    // A merged image: XMIDI sequence first, DLS bank after it.
    "FORM" ++ "\x00\x00\x00\x28" ++ "XDIR" ++ "CAT " ++ "\x00\x00\x00\x20" ++ "XMID" ++
        "FORM" ++ "\x00\x00\x00\x14" ++ "XMID" ++ "EVNT" ++ "\x00\x00\x00\x08" ++ "\x00\xFF\x51\x03\x0F\x42\x40\x60" ++
        "RIFF" ++ "\x00\x00\x00\x40" ++ "DLS " ++ "LIST" ++ "\x00\x00\x00\x0C" ++ "INFO" ++
        "colh" ++ "\x0C\x00\x00\x00" ++ "\x04\x00\x00\x00" ++ "\x00\x00\x00\x00",
    // The bank alone, with a lying RIFF size.
    "RIFF" ++ "\xFF\xFF\xFF\xFF" ++ "DLS " ++ "LIST" ++ "\x00\x00\x00\x0C" ++ "INFO" ++
        "colh" ++ "\x0C\x00\x00\x00" ++ "\xFF\xFF\xFF\xFF" ++ "\x00\x00\x00\x00",
    // The sequence alone, and a plain SMF (not XMIDI at all).
    "FORM" ++ "\x00\x00\x00\x14" ++ "XMID" ++ "EVNT" ++ "\x00\x00\x00\x04" ++ "\x00\xFF\x2F\x00",
    "MThd" ++ "\x00\x00\x00\x06" ++ "\x00\x00\x00\x01\x00\x78" ++ "MTrk" ++ "\x00\x00\x00\x04" ++ "\x00\xFF\x2F\x00",
    "",
};

test "fuzz: DLS container split, extract, and listing" {
    var ctx: dls_ctx = .{};
    try std.testing.fuzz(&ctx, fuzzDlsSplitOne, .{ .corpus = &dls_corpus });
}

// --- Target 9: the plugin directory-entry name filter -----------------------
//
// Every name the plugin loader's directory scan returns is untrusted: users,
// installers and archive unpacks drop files in the game directory, and the
// name is joined to a path and loaded as code. `isPluginExtension` and
// `isSafePluginFilename` are the whole gate, so this target asserts the
// properties the loader relies on, not just that they return without
// trapping: an accepted name carries no traversal, separator, NTFS stream
// colon, stripped trailing dot or space, or DOS device stem; and both verdicts
// survive ASCII case folding, since the device and extension checks are
// case-insensitive and a slip there would let "NUL.asi" or "decoder.ASI" past.

const plugin_name_weights: []const Weight = &.{
    w('a', 'z', 24), // stems, and the letters of the device names
    w('A', 'Z', 24),
    w('0', '9', 10), // COM1..COM9 / LPT1..LPT9
    w('.', '.', 24), // the extension dot, and the stem terminator
    w(' ', ' ', 8), // stripped off a Windows name before it is stored
    w('/', '/', 5),
    w('\\', '\\', 5),
    w(':', ':', 5), // NTFS named stream
    w('$', '$', 2), // CLOCK$
    w(0x01, 0x7F, 6),
    w(0x80, 0xFF, 4), // a non-ASCII game directory
};

const plugin_ctx = struct {
    name: [256]u8 = undefined,
    upper: [256]u8 = undefined,
};

fn asciiUpper(s: []const u8, buf: []u8) []const u8 {
    for (s, buf[0..s.len]) |c, *d| d.* = std.ascii.toUpper(c);
    return buf[0..s.len];
}

/// A DOS device name as the resolver reads it: the part before the first dot,
/// case-insensitive.
fn namesDosDevice(name: []const u8) bool {
    const stem = name[0 .. std.mem.indexOfScalar(u8, name, '.') orelse name.len];
    const fixed = [_][]const u8{ "con", "prn", "aux", "nul", "clock$" };
    for (fixed) |d| {
        if (std.ascii.eqlIgnoreCase(stem, d)) return true;
    }
    if (stem.len != 4) return false;
    if (!std.ascii.startsWithIgnoreCase(stem, "com") and !std.ascii.startsWithIgnoreCase(stem, "lpt")) return false;
    return stem[3] >= '1' and stem[3] <= '9';
}

fn fuzzPluginNameOne(ctx: *plugin_ctx, smith: *std.testing.Smith) anyerror!void {
    const n: usize = @intCast(smith.sliceWeighted(
        &ctx.name,
        &.{.{ .min = 1, .max = ctx.name.len, .weight = 1 }},
        plugin_name_weights,
    ));
    var name = ctx.name[0..n];
    // Often append a real extension, so names reach the stem checks instead
    // of failing the extension check first.
    if (smith.boolWeighted(1, 2)) {
        const exts = [_][]const u8{ ".asi", ".m3d", ".flt", ".ASI", ".Asi" };
        const ext = exts[smith.index(exts.len)];
        if (n + ext.len <= ctx.name.len) {
            @memcpy(ctx.name[n..][0..ext.len], ext);
            name = ctx.name[0 .. n + ext.len];
        }
    }

    const safe = openmiles.isSafePluginFilename(name);
    if (safe) {
        // The loader must open the listed file inside the scanned directory;
        // a name with any of these opens something else.
        try testing.expect(std.mem.indexOf(u8, name, "..") == null);
        try testing.expect(std.mem.indexOfScalar(u8, name, '/') == null);
        try testing.expect(std.mem.indexOfScalar(u8, name, '\\') == null);
        try testing.expect(std.mem.indexOfScalar(u8, name, ':') == null);
        try testing.expect(name.len == 0 or (name[name.len - 1] != '.' and name[name.len - 1] != ' '));
        try testing.expect(!namesDosDevice(name));
        // Prefixed with a directory component it names a different file, so
        // the filter must reject that too (a head-only check would not).
        var wrapped: [ctx.name.len + 4]u8 = undefined;
        @memcpy(wrapped[0..4], "sub/");
        @memcpy(wrapped[4..][0..name.len], name);
        try testing.expect(!openmiles.isSafePluginFilename(wrapped[0 .. name.len + 4]));
        @memcpy(wrapped[0..2], "..");
        @memcpy(wrapped[2..][0..name.len], name);
        try testing.expect(!openmiles.isSafePluginFilename(wrapped[0 .. name.len + 2]));
    }

    // Case folding must not change either verdict: the filesystem may return
    // an entry in any case.
    const upper = asciiUpper(name, &ctx.upper);
    try testing.expectEqual(safe, openmiles.isSafePluginFilename(upper));
    const ext_ok = openmiles.isPluginExtension(name);
    try testing.expectEqual(ext_ok, openmiles.isPluginExtension(upper));
    if (ext_ok) {
        try testing.expect(name.len >= 4);
        const tail = name[name.len - 4 ..];
        try testing.expect(std.ascii.eqlIgnoreCase(tail, ".asi") or
            std.ascii.eqlIgnoreCase(tail, ".m3d") or
            std.ascii.eqlIgnoreCase(tail, ".flt"));
    }
}

const plugin_corpus = [_][]const u8{
    // What a game directory holds: the providers, and the files beside them.
    "mss32.asi",
    "Miles Decoder.asi",
    "adpcm.flt",
    "a3d.m3d",
    "readme.txt",
    "",
    // Names the Windows filesystem resolves away from the file the entry named.
    "nul.asi",
    "CON.m3d",
    "com1.asi",
    "lpt9.flt",
    "clock$.asi",
    "com0.asi",
    // Traversal, separators, and a stream: names an archive or sync client can
    // plant, each opening something the scan did not list.
    "..\\evil.asi",
    "../evil.asi",
    "sub/evil.asi",
    "evil.asi:payload",
    "decoder.asi ",
    "decoder.asi.",
    "..",
    ".",
    // Non-ASCII stems, as in a localized game directory.
    "Aventura \xC3\x89pica.asi",
    "\xE3\x83\x86\xE3\x82\xB9\xE3\x83\x88.m3d",
};

test "fuzz: plugin directory-entry name filter" {
    var ctx: plugin_ctx = .{};
    try std.testing.fuzz(&ctx, fuzzPluginNameOne, .{ .corpus = &plugin_corpus });
}

// --- Target 10: the ASI compress / decompress pair -----------------------------

/// AIL_decompress_ASI takes an image of unknown provenance and returns a fresh
/// malloc'd buffer through two out-parameters; the written length bounds every
/// later read, and nothing in the C ABI re-checks it. Unlike the other targets
/// this one produces the length, where a hostile header has most room to lie.
const asi_ctx = struct {
    data: [16 * 1024]u8 = undefined,
    pcm: [4096]u8 = undefined,
    out: ?*anyopaque = null,
    out_size: u32 = 0,
};

/// Compressed-image bytes: the tags a decoder keys on, the hex ASCII some
/// headers spell sizes in, zero / 0xFF for lying size fields, and the rest of
/// the range for payload.
const asi_byte_weights: []const Weight = &.{
    w(0, 0, 15),
    w(1, 0x1F, 20),
    w('0', '9', 10),
    w('A', 'F', 10),
    w('a', 'f', 10),
    w('R', 'S', 5), // RIFF / RIFX
    w('W', 'W', 5), // WAVE
    w('f', 'l', 5), // fLaC
    w('m', 'm', 5), // MP3 frame sync region
    w('I', 'I', 5), // ID3
    w(0x80, 0xFF, 15),
};

/// Byte offset of an interior pointer from the start of the image it came from.
fn asiOffset(base: [*]const u8, p: *const anyopaque) usize {
    return @intCast(@intFromPtr(p) -% @intFromPtr(base));
}

/// A hostile header: a real PCM WAV whose declared sizes no longer match the
/// bytes. The payload stays decodable, so the reported length must come from
/// the bytes, not the header.
fn asiLyingWavHeader(ctx: *asi_ctx, smith: *std.testing.Smith) void {
    @memcpy(ctx.data[0..4], "RIFF");
    @memcpy(ctx.data[8..12], "WAVE");
    @memcpy(ctx.data[12..16], "fmt ");
    std.mem.writeInt(u32, ctx.data[16..20], 16, .little);
    std.mem.writeInt(u16, ctx.data[20..22], 1, .little);
    std.mem.writeInt(u16, ctx.data[22..24], 2, .little);
    std.mem.writeInt(u32, ctx.data[24..28], 44100, .little);
    std.mem.writeInt(u32, ctx.data[28..32], 44100 * 4, .little);
    std.mem.writeInt(u16, ctx.data[32..34], 4, .little);
    std.mem.writeInt(u16, ctx.data[34..36], 16, .little);
    @memcpy(ctx.data[36..40], "data");
    // The two size fields a decode trusts and the image does not honour.
    const declared: u32 = switch (smith.index(4)) {
        0 => 0, // empty payload
        1 => std.math.maxInt(u32), // past the end of any buffer
        2 => smith.value(u32) & 0xFFFF, // a little more or less than there is
        else => 1024 * 1024,
    };
    std.mem.writeInt(u32, ctx.data[40..44], declared, .little);
    std.mem.writeInt(u32, ctx.data[4..8], declared +| 36, .little);
}

fn fuzzAsiOne(ctx: *asi_ctx, smith: *std.testing.Smith) anyerror!void {
    const n: usize = @intCast(smith.sliceWeighted(
        &ctx.data,
        &.{.{ .min = 16, .max = ctx.data.len, .weight = 1 }},
        asi_byte_weights,
    ));
    // A third of inputs get a container tag at offset zero, the only way a
    // decoder walks a real header; the rest are noise it must reject on the
    // first bytes.
    if (smith.boolWeighted(1, 3)) {
        const tags = [_][]const u8{ "RIFF", "RIFX", "FORM", "fLaC", "OggS", "ID3\x04\x00\x00\x00\x00\x00\x00" };
        const tag = tags[smith.index(tags.len)];
        @memcpy(ctx.data[0..tag.len], tag);
    }
    if (smith.boolWeighted(1, 4)) asiLyingWavHeader(ctx, smith);

    ctx.out = null;
    ctx.out_size = 0;
    const ok = api_rib.AIL_decompress_ASI(
        @ptrCast(ctx.data[0..n].ptr),
        @intCast(n),
        "asi",
        &ctx.out,
        &ctx.out_size,
        null,
    );
    const out = ctx.out orelse {
        // A failed call returns no buffer: the caller frees through
        // AIL_mem_free_lock and cannot free one it never received.
        try testing.expectEqual(@as(i32, 0), ok);
        try testing.expectEqual(@as(u32, 0), ctx.out_size);
        return;
    };
    defer api_memory.AIL_mem_free_lock(out);
    try testing.expectEqual(@as(i32, 1), ok);
    if (ok != 1) return;

    const wav: [*]const u8 = @ptrCast(out);
    // The reported length alone bounds every later caller read.
    try testing.expect(ctx.out_size > 44);
    var info: openmiles.AILSOUNDINFO = .{};
    if (openmiles.wavInfoBounded(wav, ctx.out_size, &info) == 0) return;
    // The output is the documented PCM image (s16, stereo, 44.1 kHz) whatever
    // the input.
    try testing.expectEqual(@as(i32, 1), info.format);
    try testing.expectEqual(@as(u16, 16), info.bits);
    try testing.expectEqual(@as(u16, 2), info.channels);
    try testing.expectEqual(@as(u32, 44100), info.rate);
    // The data chunk lies inside the buffer the length describes and holds
    // whole frames.
    const data_off = asiOffset(wav, info.data_ptr.?);
    try testing.expect(data_off + info.data_len <= ctx.out_size);
    try testing.expectEqual(@as(u32, 0), info.data_len % 4);
}

const asi_corpus = [_][]const u8{
    // A decodable PCM WAV, as a game ships a compressed .asi.
    "RIFF" ++ "\x44\x00\x00\x00" ++ "WAVE" ++ "fmt " ++ "\x10\x00\x00\x00" ++
        "\x01\x00\x02\x00" ++ "\x44\xAC\x00\x00" ++ "\x10\x44\x01\x00" ++
        "\x04\x00\x10\x00" ++ "data" ++ "\x04\x00\x00\x00" ++ "\x00\x00\x00\x00",
    // The same image with sizes not matching the bytes.
    "RIFF" ++ "\xFF\xFF\xFF\xFF" ++ "WAVE" ++ "fmt " ++ "\x10\x00\x00\x00" ++
        "\x01\x00\x02\x00" ++ "\x44\xAC\x00\x00" ++ "\x10\x44\x01\x00" ++
        "\x04\x00\x10\x00" ++ "data" ++ "\xFF\xFF\xFF\xFF" ++ "\x00\x00\x00\x00",
    "RIFF" ++ "\x00\x00\x00\x00" ++ "WAVE" ++ "data",
    // Other containers a decoder is handed under the same name.
    "fLaC" ++ "\x00\x00\x00\x22" ++ "fLaC" ++ "\x00\x00\x00\x22" ++ "\x80\x00\x00\x00\x00\x00\x00\x00",
    "OggS" ++ "\x00\x02\x00\x00\x00\x00\x00\x00\x00\x00" ++ "\x01\x1E" ++ "vorbis",
    "ID3\x04\x00\x00\x00\x00\x00\x0A" ++ "TIT2\x00\x00\x00\x04\x00\x00\x00\x00" ++ "\xFF\xFB\x90\x00",
    "",
};

test "fuzz: ASI image decompression" {
    var ctx: asi_ctx = .{};
    try std.testing.fuzz(&ctx, fuzzAsiOne, .{ .corpus = &asi_corpus });
}

// --- Target 11: the ASI compress / decompress round trip ----------------------

/// AIL_compress_ASI and AIL_decompress_ASI are two halves of one format: what
/// one writes the other must read. Only here does the encoder (its own IMA
/// ADPCM blocks) meet the decoder (a standard WAV reader), across target 10's
/// trust boundary: a later call takes the compressed image as untrusted.
fn fuzzAsiRoundTripOne(ctx: *asi_ctx, smith: *std.testing.Smith) anyerror!void {
    // Real caller lengths: a few samples, one block, several blocks, and a
    // frame count not a multiple of the block size.
    const frames: usize = 1 + smith.index(4096 / 4);
    for (0..frames * 2) |i| {
        ctx.pcm[i] = @truncate(@as(u32, @intCast(i)) * 7919 / (frames * 2));
    }
    const pcm = ctx.pcm[0 .. frames * 4];

    var info: openmiles.AILSOUNDINFO = .{};
    info.data_ptr = pcm.ptr;
    info.data_len = @intCast(pcm.len);
    info.rate = 44100;
    info.bits = 16;
    info.channels = 2;
    info.format = 1;

    var asi: ?*anyopaque = null;
    var asi_size: u32 = 0;
    try testing.expectEqual(@as(i32, 1), api_rib.AIL_compress_ASI(&info, "asi", &asi, &asi_size, null));
    const compressed = asi orelse {
        try testing.expect(asi_size == 0);
        return;
    };
    defer api_memory.AIL_mem_free_lock(compressed);

    // The compressed image is a container like any other: every declared
    // field must sit inside the buffer the length describes.
    const img: [*]const u8 = @ptrCast(compressed);
    var cinfo: openmiles.AILSOUNDINFO = .{};
    try testing.expectEqual(@as(i32, 1), openmiles.wavInfoBounded(img, asi_size, &cinfo));
    const c_off = asiOffset(img, cinfo.data_ptr.?);
    try testing.expect(c_off + cinfo.data_len <= asi_size);
    // The fact chunk carries the decoded frame count; N frames per channel
    // must declare N, or every consumer sizes its output wrong.
    try testing.expectEqual(@as(u32, @intCast(frames)), cinfo.samples);
    // ADPCM is lossy: the round trip preserves the frame count and signal
    // shape, not exact samples.
    try testing.expect(cinfo.samples >= @as(u32, @intCast(frames)) -| cinfo.block_size);

    var wav: ?*anyopaque = null;
    var wav_size: u32 = 0;
    const ok = api_rib.AIL_decompress_ASI(compressed, asi_size, "asi", &wav, &wav_size, null);
    if (ok != 1) {
        // The decoder must read what the encoder produced: a failed round
        // trip is a defect in one half, not the input.
        std.debug.print("round trip failed: compressor produced {d} bytes, decoder returned 0\n", .{asi_size});
        return error.RoundTripFailed;
    }
    const out = wav orelse return error.RoundTripFailed;
    defer api_memory.AIL_mem_free_lock(out);
    try testing.expect(wav_size > 44);
    var dinfo: openmiles.AILSOUNDINFO = .{};
    try testing.expectEqual(@as(i32, 1), openmiles.wavInfoBounded(@ptrCast(out), wav_size, &dinfo));
    try testing.expectEqual(@as(i32, 1), dinfo.format);
    try testing.expectEqual(@as(u16, 2), dinfo.channels);
    try testing.expectEqual(@as(u16, 16), dinfo.bits);
    // The decoded image holds the source frames, within the block the ADPCM
    // encoder rounds the last one up to.
    const d_off = asiOffset(@ptrCast(out), dinfo.data_ptr.?);
    try testing.expect(dinfo.data_len <= wav_size - d_off);
    try testing.expect(dinfo.data_len / 4 >= @as(u32, @intCast(frames)));
}

test "fuzz: ASI compress/decompress round trip" {
    var ctx: asi_ctx = .{};
    try std.testing.fuzz(&ctx, fuzzAsiRoundTripOne, .{ .corpus = &asi_corpus });
}

// --- Target 12: the SMF time-signature reader --------------------------------
//
// `parseSmfBeatsPerMeasure` walks a Standard MIDI File's first track to its
// first time signature meta event; every sequencer beat and measure counter
// counts in the returned unit, so a wrong answer misplaces each bar line and
// seek-derived position. The hand-written walk reads untrusted bytes (a MIDI
// file off disk) and must handle three variable-length encodings to stay in
// step: the delta time before every event, the length inside a meta or sysex
// event, and channel messages (no running status) whose data length the
// status byte picks.
//
// fuzz_test.zig reaches it only with files this project converted itself.
// This target builds a track from well-formed events and predicts the answer
// from the construction, so a misread event length, a VLQ stopping one byte
// early, or a false meta match on a data byte becomes a failing input, not a
// silent wrong bar line.

/// Largest answer a 0x58 event can produce: the reader scales the notated
/// numerator, so the widest signature a `u8` numerator can spell is 255/1.
const max_beats_per_measure: i32 = 255 * 4;

const smf_max_events = 24;

/// One event the builder wrote, and what the reader must make of it.
const smf_event = struct {
    /// Offset just past the event in the finished image.
    end: u16,
    /// 0 for a channel message, otherwise the meta event's type byte.
    meta_type: u8,
    /// The answer this event yields, when it is a time signature.
    beats: i32,
};

const smf_ctx = struct {
    data: [4096]u8 = undefined,
    events: [smf_max_events]smf_event = undefined,
};

/// Real signatures with the quarter-note beats each names: the numerator
/// scaled by the denominator's log2, rounded to the nearest quarter. 7/8 and
/// 5/8 round; a `dd` past 8 (a unit below a 64th note, which no signature
/// means) reads as 4/4.
const smf_signatures = [_]struct { numerator: u8, dd: u8, beats: i32 }{
    .{ .numerator = 4, .dd = 2, .beats = 4 }, // 4/4
    .{ .numerator = 3, .dd = 2, .beats = 3 }, // 3/4
    .{ .numerator = 6, .dd = 2, .beats = 6 }, // 6/4
    .{ .numerator = 2, .dd = 1, .beats = 4 }, // 2/1, two half notes
    .{ .numerator = 3, .dd = 1, .beats = 6 }, // 3/1, three half notes
    .{ .numerator = 2, .dd = 0, .beats = 8 }, // 2/0, two whole notes
    .{ .numerator = 6, .dd = 3, .beats = 3 }, // 6/8, three quarters
    .{ .numerator = 7, .dd = 3, .beats = 4 }, // 7/8, rounded up
    .{ .numerator = 5, .dd = 3, .beats = 3 }, // 5/8, rounded up
    .{ .numerator = 9, .dd = 3, .beats = 5 }, // 9/8
    .{ .numerator = 1, .dd = 0, .beats = 4 }, // 1/0, one whole note
    .{ .numerator = 1, .dd = 1, .beats = 2 }, // 1/1, one half note
    .{ .numerator = 0, .dd = 2, .beats = 4 }, // no numerator reads as 4/4
    .{ .numerator = 4, .dd = 9, .beats = 4 }, // a dd past 8 reads as 4/4
};

/// The expected answer for a built track: the first reachable time signature,
/// or 4 at end of track, out of bytes, or with no signature.
fn expectedBeats(events: []const smf_event, trk_end: usize) i32 {
    for (events) |ev| {
        if (ev.end > trk_end) return 4; // cut off: the walk cannot reach it
        if (ev.meta_type == 0x2F) return 4; // end of track ends the walk
        if (ev.meta_type == 0x58) return ev.beats;
    }
    return 4;
}

fn fuzzSmfTimeSignatureOne(ctx: *smf_ctx, smith: *std.testing.Smith) anyerror!void {
    if (!smith.boolWeighted(1, 3)) {
        // A quarter of inputs are raw bytes, checking only the reader's own
        // bounds: any in-range answer is valid; a trap or runaway index is
        // not, at full length or any truncation.
        const n: usize = @intCast(smith.slice(&ctx.data));
        for (0..@min(n, 96) + 1) |k| {
            const r = openmiles.parseSmfBeatsPerMeasure(ctx.data[0..k]);
            try testing.expect(r >= 1 and r <= max_beats_per_measure);
        }
        return;
    }

    @memcpy(ctx.data[0..4], "MThd");
    std.mem.writeInt(u32, ctx.data[4..8], 6, .big);
    std.mem.writeInt(u16, ctx.data[8..10], @intCast(smith.index(3)), .big); // format
    std.mem.writeInt(u16, ctx.data[10..12], 1, .big); // one track, as built below
    std.mem.writeInt(u16, ctx.data[12..14], @intCast(smith.index(0x8001)), .big); // division
    @memcpy(ctx.data[14..18], "MTrk");

    var pos: usize = 22;
    const n_events = 1 + smith.index(smf_max_events);
    var count: usize = 0;
    while (count < n_events and pos + 8 < ctx.data.len) : (count += 1) {
        // Every event has a delta time; long tracks use the multi-byte form,
        // and the VLQ loop must consume all four bytes or every later event
        // lands mid-stream.
        if (smith.boolWeighted(4, 1)) {
            ctx.data[pos] = 0x81;
            ctx.data[pos + 1] = 0x80;
            ctx.data[pos + 2] = 0x80;
            ctx.data[pos + 3] = 0x00;
            pos += 4;
        } else {
            ctx.data[pos] = @intCast(smith.index(0x80)); // no continuation bit
            pos += 1;
        }

        const kind = smith.index(10);
        var meta_type: u8 = 0;
        var beats: i32 = 0;
        if (kind == 0) { // note on, two data bytes
            const ev = [_]u8{ 0x90, 0x40, 0x64 };
            @memcpy(ctx.data[pos..][0..3], &ev);
            pos += 3;
        } else if (kind == 1) { // note off, two data bytes
            const ev = [_]u8{ 0x80, 0x40, 0x40 };
            @memcpy(ctx.data[pos..][0..3], &ev);
            pos += 3;
        } else if (kind == 2) { // program change, one data byte
            const ev = [_]u8{ 0xC0, 0x05 };
            @memcpy(ctx.data[pos..][0..2], &ev);
            pos += 2;
        } else if (kind == 3) { // sysex, a VLQ length the reader has to skip
            const payload = smith.index(6);
            ctx.data[pos] = 0xF0;
            ctx.data[pos + 1] = @intCast(payload); // under four bytes: one VLQ byte
            pos += 2;
            @memset(ctx.data[pos..][0..payload], 0x7E);
            pos += payload;
        } else if (kind == 4) { // end of track: the walk stops here
            const ev = [_]u8{ 0xFF, 0x2F, 0x00 };
            @memcpy(ctx.data[pos..][0..3], &ev);
            meta_type = 0x2F;
            pos += 3;
        } else if (kind == 5) { // a time signature
            const sig = smf_signatures[smith.index(smf_signatures.len)];
            const ev = [_]u8{ 0xFF, 0x58, 0x04, sig.numerator, sig.dd, 0x24 };
            @memcpy(ctx.data[pos..][0..6], &ev);
            meta_type = 0x58;
            beats = sig.beats;
            pos += 6;
        } else { // a text or set-tempo meta the reader must skip by its length
            const text_type: u8 = if (smith.boolWeighted(1, 1)) 0x01 else 0x51;
            const payload = 1 + smith.index(4);
            ctx.data[pos] = 0xFF;
            ctx.data[pos + 1] = text_type;
            ctx.data[pos + 2] = @intCast(payload);
            pos += 3;
            @memset(ctx.data[pos..][0..payload], 0x59);
            pos += payload;
            meta_type = text_type;
        }
        ctx.events[count] = .{ .end = @intCast(pos), .meta_type = meta_type, .beats = beats };
    }
    const events = ctx.events[0..count];

    // The declared track length bounds the walk and need not match what
    // follows; every truncated or hostile case must give the answer implied by
    // the events actually reached.
    const declared: u32 = switch (smith.index(5)) {
        0 => @intCast(pos - 22), // the truth
        1 => 0, // an interrupted write
        2 => 0xFFFF_FFFF, // a lying header
        3 => @intCast((pos - 22) / 2),
        else => smith.value(u32),
    };
    std.mem.writeInt(u32, ctx.data[18..22], declared, .big);

    // The file may also end before its track, on an event boundary, so the
    // walk runs out of bytes, not events.
    const dropped = if (count == 0) 0 else smith.index(count + 1);
    const len = if (count == 0) 22 else events[count - dropped - 1].end;
    const trk_end = @min(22 + @as(usize, declared), len);
    try testing.expectEqual(expectedBeats(events, trk_end), openmiles.parseSmfBeatsPerMeasure(ctx.data[0..len]));
}

const smf_corpus = [_][]const u8{
    // The smallest complete file: a header and one empty track.
    "MThd" ++ "\x00\x00\x00\x06" ++ "\x00\x00\x00\x01\x00\x78" ++ "MTrk" ++ "\x00\x00\x00\x04" ++ "\x00\xFF\x2F\x00",
    // A 4/4 bar, a note, a text meta to skip by its length, end of track.
    "MThd" ++ "\x00\x00\x00\x06" ++ "\x00\x00\x00\x01\x00\x60" ++ "MTrk" ++ "\x00\x00\x00\x1C" ++
        "\x00\xFF\x58\x04\x04\x02\x18\x08" ++ "\x00\x90\x40\x64" ++ "\x81\x80\x80\x00" ++
        "\x00\xFF\x01\x04test" ++ "\x00\xFF\x2F\x00",
    // 6/8, whose answer (3) is not its numerator, behind a sysex to skip.
    "MThd" ++ "\x00\x00\x00\x06" ++ "\x01\x00\x00\x01\x00\x78" ++ "MTrk" ++ "\x00\x00\x00\x14" ++
        "\x00\xF0\x03\x7E\x7E\x7E" ++ "\x00\xFF\x58\x04\x06\x03\x18\x08" ++ "\x00\xFF\x2F\x00",
    // A track that declares more than it holds: the walk stops at the bytes.
    "MThd" ++ "\x00\x00\x00\x06" ++ "\x00\x00\x00\x01\x00\x78" ++ "MTrk" ++ "\xFF\xFF\xFF\xFF" ++
        "\x00\xFF\x58\x04\x03\x02\x18\x08",
    // A track that declares less than it holds: the signature is out of reach.
    "MThd" ++ "\x00\x00\x00\x06" ++ "\x00\x00\x00\x01\x00\x78" ++ "MTrk" ++ "\x00\x00\x00\x00" ++
        "\x00\xFF\x58\x04\x07\x03\x18\x08" ++ "\x00\xFF\x2F\x00",
    // Cut off inside the time signature, and cut off before it.
    "MThd" ++ "\x00\x00\x00\x06" ++ "\x00\x00\x00\x01\x00\x78" ++ "MTrk" ++ "\x00\x00\x00\x04" ++ "\x00\xFF\x58\x04",
    "MThd" ++ "\x00\x00\x00\x06" ++ "\x00\x00\x00\x01\x00\x78" ++ "MTrk" ++ "\x00\x00\x00\x00" ++ "\x00",
    // Not a MIDI file at all.
    "RIFF" ++ "\x00\x00\x00\x20" ++ "WAVEfmt ",
    "",
};

test "fuzz: SMF time-signature reader" {
    var ctx: smf_ctx = .{};
    try std.testing.fuzz(&ctx, fuzzSmfTimeSignatureOne, .{ .corpus = &smf_corpus });
}

// --- Target 13: the MIDI / XMIDI listing export --------------------------------
//
// AIL_list_MIDI takes an image and size from the C caller, reads the header
// fields, and returns a malloc'd C string the caller prints and frees with
// AIL_mem_free_lock. No other fuzz target passes it an image (the
// export-adversary test passes null), so this covers reading an untrusted
// header and the allocation crossing the trust boundary. Caller invariants: a
// refusal leaves the out-parameters empty; a returned listing is
// NUL-terminated inside the block the caller frees, its length equals the
// reported size, and the three numbers it prints are the header's bytes.

const list_midi_ctx = struct {
    data: [2048]u8 = undefined,
    head: [64]u8 = undefined,
};

fn listMidiText(p: ?*anyopaque) []const u8 {
    const text: [*:0]const u8 = @ptrCast(@alignCast(p.?));
    return std.mem.span(text);
}

fn fuzzListMidiOne(ctx: *list_midi_ctx, smith: *std.testing.Smith) anyerror!void {
    const n: usize = @intCast(smith.slice(&ctx.data));
    const size: u32 = @intCast(if (n == 0) 0 else smith.index(n + 1));
    const img: [*]const u8 = @ptrCast(ctx.data[0..n].ptr);

    var lst: ?*anyopaque = null;
    var lsz: u32 = 0;
    const ok = api_midi.AIL_list_MIDI(@ptrCast(img), size, &lst, &lsz, 0);
    // The caller reads lst and lsz whatever the result, so a refusal leaving
    // either set means reading from a pointer no one owns.
    if (ok != 1) {
        try testing.expectEqual(@as(?*anyopaque, null), lst);
        try testing.expectEqual(@as(u32, 0), lsz);
        // Only an MThd or FORM head is recognized, and only when the declared
        // size covers the four tag bytes.
        if (size >= 4) {
            try testing.expect(!std.mem.eql(u8, ctx.data[0..4], "MThd"));
            try testing.expect(!std.mem.eql(u8, ctx.data[0..4], "FORM"));
        }
        return;
    }

    const out = lst orelse return error.MissingListing;
    defer freeLock(out);
    const text = listMidiText(out);
    try testing.expect(lsz > 0);
    // The terminator sits inside the block the caller frees, one byte past
    // the reported length.
    try testing.expectEqual(text.len, @as(usize, lsz));
    try testing.expectEqual(@as(u8, 0), @as([*]const u8, @ptrCast(out))[lsz]);

    const head = ctx.data[0..@min(size, 14)];
    var want: [96]u8 = undefined;
    if (std.mem.eql(u8, head[0..4], "MThd")) {
        try testing.expect(std.mem.indexOf(u8, text, "Standard MIDI File") != null);
        const format = std.fmt.bufPrint(&want, "Format: {d}", .{std.mem.readInt(u16, ctx.data[8..10], .big)}) catch unreachable;
        try testing.expect(std.mem.indexOf(u8, text, format) != null);
        const tracks = std.fmt.bufPrint(&want, "Tracks: {d}", .{std.mem.readInt(u16, ctx.data[10..12], .big)}) catch unreachable;
        try testing.expect(std.mem.indexOf(u8, text, tracks) != null);
        const division = std.fmt.bufPrint(&want, "Division: {d} ticks/quarter", .{std.mem.readInt(u16, ctx.data[12..14], .big)}) catch unreachable;
        try testing.expect(std.mem.indexOf(u8, text, division) != null);
    } else {
        // The XMIDI branch reports the size the caller passed.
        const size_line = std.fmt.bufPrint(&want, "Size: {d} bytes", .{size}) catch unreachable;
        try testing.expect(std.mem.indexOf(u8, text, size_line) != null);
        try testing.expect(std.mem.indexOf(u8, text, "XMIDI sequence") != null);
    }

    // The listing reads only the declared size, so the prefix passed alone
    // must produce the same text; reading past the size would differ.
    if (size >= 14 and size < n) {
        @memcpy(ctx.head[0..size], ctx.data[0..size]);
        var lst2: ?*anyopaque = null;
        var lsz2: u32 = 0;
        const ok2 = api_midi.AIL_list_MIDI(@ptrCast(ctx.head[0..size].ptr), size, &lst2, &lsz2, 0);
        if (ok2 == 1) {
            defer freeLock(lst2);
            try testing.expectEqualStrings(listMidiText(lst2), text);
            try testing.expectEqual(lsz, lsz2);
        }
    }
}

const list_midi_corpus = [_][]const u8{
    // A one-track file, and a format-1 file with a sequencer's division.
    "MThd" ++ "\x00\x00\x00\x06" ++ "\x00\x00\x00\x01\x00\x60" ++ "MTrk" ++ "\x00\x00\x00\x04" ++ "\x00\xFF\x2F\x00",
    "MThd" ++ "\x00\x00\x00\x06" ++ "\x01\x00\x00\x02\x02\x10" ++ "MTrk" ++ "\x00\x00\x00\x04" ++ "\x00\xFF\x2F\x00",
    // An XMIDI image, whose branch prints the size the caller declared.
    "FORM" ++ "\x00\x00\x00\x14" ++ "XMID" ++ "EVNT" ++ "\x00\x00\x00\x04" ++ "\x00\xFF\x2F\x00",
    // Cut inside the header, and cut before it.
    "MThd" ++ "\x00\x00",
    "M",
    // Non-MIDI tags, and nothing at all.
    "RIFF" ++ "\x00\x00\x00\x20" ++ "WAVEfmt ",
    "MThX" ++ "\x00\x00\x00\x06" ++ "\x00\x00\x00\x01\x00\x60",
    "",
};

test "fuzz: MIDI and XMIDI listing export" {
    var ctx: list_midi_ctx = .{};
    try std.testing.fuzz(&ctx, fuzzListMidiOne, .{ .corpus = &list_midi_corpus });
}

test "wavInfoBounded clamps a lying IMA fact sample count to the blocks present" {
    // One 512-byte mono IMA block holds 1017 frames; the fact chunk claims
    // 50M. The reader must report the decodable maximum, not the lie, and
    // the wrapper must refuse the lying total outright.
    var img: [572]u8 = @splat(0);
    @memcpy(img[0..4], "RIFF");
    std.mem.writeInt(u32, img[4..8][0..4], @intCast(img.len - 8), .little);
    @memcpy(img[8..12], "WAVE");
    @memcpy(img[12..16], "fmt ");
    std.mem.writeInt(u32, img[16..20][0..4], 20, .little);
    std.mem.writeInt(u16, img[20..22][0..2], 0x0011, .little);
    std.mem.writeInt(u16, img[22..24][0..2], 1, .little);
    std.mem.writeInt(u32, img[24..28][0..4], 22050, .little);
    std.mem.writeInt(u32, img[28..32][0..4], 22050 * 512 / 1017, .little);
    std.mem.writeInt(u16, img[32..34][0..2], 512, .little);
    std.mem.writeInt(u16, img[34..36][0..2], 4, .little);
    std.mem.writeInt(u16, img[36..38][0..2], 2, .little);
    std.mem.writeInt(u16, img[38..40][0..2], 1017, .little);
    @memcpy(img[40..44], "fact");
    std.mem.writeInt(u32, img[44..48][0..4], 4, .little);
    std.mem.writeInt(u32, img[48..52][0..4], 50_000_000, .little);
    @memcpy(img[52..56], "data");
    std.mem.writeInt(u32, img[56..60][0..4], 512, .little);
    var info: openmiles.AILSOUNDINFO = .{};
    try testing.expectEqual(@as(i32, 1), openmiles.wavInfoBounded(&img, img.len, &info));
    try testing.expectEqual(@as(u32, 1017), info.samples);
    try testing.expectEqual(@as(u32, 512), info.data_len);
    const blocks = img[60..];
    try testing.expectError(error.InvalidParam, openmiles.wrapAdpcmInWav(testing.allocator, blocks, 512, 1, 22050, 50_000_000));
    const wrapped = try openmiles.wrapAdpcmInWav(testing.allocator, blocks, 512, 1, 22050, 1017);
    defer testing.allocator.free(wrapped);
}
