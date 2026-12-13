//! Shared size limits and the regular-file check.
//!
//! Leaf module: imports only std, so any layer may use it
//! without a cycle. Not in root.zig: pure engine files (dls_container, xmidi,
//! audio_detect) need it, and importing root.zig (mutable global allocator)
//! would pull the stateful hub into them while root.zig imports them back.
//! `root.max_file_load_bytes` re-exports it under the public name.

const std = @import("std");

/// Largest file any load path reads into memory. Game assets are far below
/// this; a larger length is a corrupt or hostile stat result, and honouring it
/// means allocating whatever the caller claims.
pub const max_file_load_bytes: u64 = 256 * 1024 * 1024;

/// True when `file` still measures `size_at_open` bytes. Whole-file readers
/// size from the stat, then read that many bytes; trusting the read alone
/// accepts a grown file's first `size_at_open` bytes as the whole image, so
/// a file written concurrently with its load decodes truncated with no
/// signal. Checked on the open handle after the read, before the image
/// reaches a decoder. Returns `error.StatFailed` when the re-stat fails:
/// the refusal is the same, but the caller's log must not pass a failed
/// stat off as a size change. A length mismatch is false, not an error.
pub fn sameLengthAfterRead(file: anytype, io: anytype, size_at_open: u64) !bool {
    const now = file.length(io) catch return error.StatFailed;
    return now == size_at_open;
}

/// Whether a stat `kind` proves a regular file. `.unknown` proves nothing
/// and is refused everywhere: on POSIX a plain file stats as `.file`, and
/// on Windows std.Io classifies a plain file as `.file` too (see
/// windowsFileInformation in std.Io.Threaded), while a junction or other
/// non-surrogate reparse point stats as `.unknown`. Accepting `.unknown`
/// where std.Io cannot classify therefore admitted a junction through
/// checks whose point is refusing a link the rename would replace
/// (`writeWholeFile`'s pre-rename stat, the logger's append gate):
/// on Windows the final component could be a junction and the
/// staged rename would replace the junction entry itself, writing
/// where the caller did not name. No platform needs the `.unknown`
/// acceptance: every supported target classifies plain files.
pub fn isRegularKind(kind: std.Io.File.Kind) bool {
    return kind == .file;
}

/// Longest caller C string any entry point accepts, terminator included:
/// paths fit `std.fs.max_path_bytes`, identity strings (event/sound/bank
/// names, labels, attribute names) fit 64 KiB. A longer, or unterminated,
/// string is refused rather than scanned with `std.mem.span`, which reads
/// until a NUL byte and faults or leaks past the caller's allocation when
/// none is in reach. The scan is byte-wise, so it never reads past the
/// terminator it returns and never forms an extent slice of `max_bytes`
/// (the optimizer could read that whole extent, as `AIL_set_error`
/// records). `max_bytes` counts the terminator: a string whose NUL sits
/// at index `max_bytes` is refused.
pub const max_caller_string_bytes: usize = 65536;

pub fn boundedCString(ptr: [*:0]const u8, max_bytes: usize) ?[]const u8 {
    const bytes: [*]const u8 = ptr;
    var n: usize = 0;
    while (n < max_bytes) : (n += 1) {
        if (bytes[n] == 0) return bytes[0..n];
    }
    return null;
}

const testing = std.testing;

test "sameLengthAfterRead accepts unchanged size and refuses grown or shrunk" {
    const io: std.Io = std.Io.Threaded.global_single_threaded.io();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const f = try tmp.dir.createFile(io, "same.bin", .{});
    defer f.close(io);
    try f.writeStreamingAll(io, "abcd");
    try testing.expect(try sameLengthAfterRead(f, io, 4));
    try testing.expect(!(try sameLengthAfterRead(f, io, 3)));
    try testing.expect(!(try sameLengthAfterRead(f, io, 5)));
}

test "sameLengthAfterRead reports a failed re-stat as StatFailed, never false" {
    const io: std.Io = std.Io.Threaded.global_single_threaded.io();
    // A stub whose length errors: sameLengthAfterRead must surface
    // StatFailed so callers log the stat failure, not a phantom resize.
    // (A real bad handle panics in std Debug: BADF is a programmer bug.)
    const Stub = struct {
        fn length(self: @This(), io_: std.Io) !u64 {
            _ = self;
            _ = io_;
            return error.AccessDenied;
        }
    };
    try testing.expectError(error.StatFailed, sameLengthAfterRead(Stub{}, io, 4));
}

test "isRegularKind accepts only a proven regular file" {
    try testing.expect(isRegularKind(.file));
    try testing.expect(!isRegularKind(.directory));
    try testing.expect(!isRegularKind(.sym_link));
    try testing.expect(!isRegularKind(.block_device));
    // `.unknown` is refused on every target, Windows included: a junction
    // (non-surrogate reparse point) stats as `.unknown` there, and the
    // checks built on this predicate must refuse a link.
    try testing.expect(!isRegularKind(.unknown));
}

test "boundedCString refuses an unterminated or over-long string" {
    // A caller string with no NUL in reach must refuse, not scan past the
    // caller's allocation. A terminator inside the bound still reads whole;
    // one at the bound itself (index == max_bytes) refuses.
    var unterminated: [64]u8 = undefined;
    @memset(&unterminated, 'a');
    try testing.expect(boundedCString(@ptrCast(&unterminated), 16) == null);
    var terminated: [64]u8 = undefined;
    @memset(&terminated, 'b');
    terminated[3] = 0;
    try testing.expectEqualStrings("bbb", boundedCString(@ptrCast(&terminated), 16).?);
    try testing.expect(boundedCString(@ptrCast(&terminated), 3) == null);
}
