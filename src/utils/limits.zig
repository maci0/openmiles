//! Shared size limits and the regular-file check.
//!
//! Leaf module: imports only std and builtin, so any layer may use it
//! without a cycle. Not in root.zig: pure engine files (dls_container, xmidi,
//! audio_detect) need it, and importing root.zig (mutable global allocator)
//! would pull the stateful hub into them while root.zig imports them back.
//! `root.max_file_load_bytes` re-exports it under the public name.

const std = @import("std");
const builtin = @import("builtin");

/// Largest file any load path reads into memory. Game assets are far below
/// this; a larger length is a corrupt or hostile stat result, and honouring it
/// means allocating whatever the caller claims.
pub const max_file_load_bytes: u64 = 256 * 1024 * 1024;

/// True when `file` still measures `size_at_open` bytes. Whole-file readers
/// size from the stat, then read that many bytes; trusting the read alone
/// accepts a grown file's first `size_at_open` bytes as the whole image, so
/// a file written concurrently with its load decodes truncated with no
/// signal. Checked on the open handle after the read, before the image
/// reaches a decoder. A stat failure is false: unprovable identity refuses.
pub fn sameLengthAfterRead(file: anytype, io: anytype, size_at_open: u64) bool {
    const now = file.length(io) catch return false;
    return now == size_at_open;
}

/// Whether a stat `kind` proves a regular file. `.unknown` proves nothing,
/// so it is accepted only where std.Io cannot classify entries (Windows,
/// UEFI); on POSIX a plain file stats as `.file` and `.unknown` is a
/// directory, FIFO, or device the check must refuse.
pub fn isRegularKind(kind: std.Io.File.Kind) bool {
    if (kind == .file) return true;
    if (kind != .unknown) return false;
    return builtin.os.tag == .windows or builtin.os.tag == .uefi;
}

const testing = std.testing;

test "sameLengthAfterRead accepts unchanged size and refuses grown or shrunk" {
    const io: std.Io = std.Io.Threaded.global_single_threaded.io();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const f = try tmp.dir.createFile(io, "same.bin", .{});
    defer f.close(io);
    try f.writeStreamingAll(io, "abcd");
    try testing.expect(sameLengthAfterRead(f, io, 4));
    try testing.expect(!sameLengthAfterRead(f, io, 3));
    try testing.expect(!sameLengthAfterRead(f, io, 5));
}

test "isRegularKind accepts only a proven regular file" {
    try testing.expect(isRegularKind(.file));
    try testing.expect(!isRegularKind(.directory));
    try testing.expect(!isRegularKind(.sym_link));
    try testing.expect(!isRegularKind(.block_device));
    if (builtin.os.tag == .windows or builtin.os.tag == .uefi) {
        try testing.expect(isRegularKind(.unknown));
    } else {
        try testing.expect(!isRegularKind(.unknown));
    }
}
