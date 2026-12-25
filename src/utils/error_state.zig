//! Process-wide AIL_last_error / AIL_file_error buffers.
//!
//! Leaf module: imports only std and utils siblings (logger, wide),
//! so engine files reach the error setters without importing root.zig, the
//! stateful hub that imports them back. Same pattern as limits.zig and
//! speaker.zig. `root.zig` re-exports every name here under its public
//! spelling (`openmiles.setLastError`, `openmiles.last_error_buf`, ...);
//! `ailFileRead`/`ailFileSize` stay in root.zig as the AIL file cores and
//! reach the file-error setter here by leaf path.

const std = @import("std");
const logger = @import("logger.zig");
const wide = @import("wide.zig");
const io: std.Io = std.Io.Threaded.global_single_threaded.io();

// Both buffers are process-wide: every API entry point writes them from the
// calling game thread, and AIL_last_error / AIL_file_error hand out raw
// pointers into them. Serialized so a reader gets one whole message, not an
// unterminated body or two threads' messages spliced.
var error_buf_mutex: std.Io.Mutex = .init;

pub var last_error_buf: [256:0]u8 = @splat(0);
pub var last_file_error_buf: [256:0]u8 = @splat(0);
pub fn setLastError(msg: []const u8) void {
    error_buf_mutex.lockUncancelable(io);
    defer error_buf_mutex.unlock(io);
    writeErrorLocked(&last_error_buf, msg);
}

/// `setLastError` for a message naming the offending value (a file, a sample,
/// a byte count). A message too long for the buffer says so instead of
/// leaving a truncation that reads as the whole error.
pub fn setLastErrorFmt(comptime fmt: []const u8, args: anytype) void {
    error_buf_mutex.lockUncancelable(io);
    defer error_buf_mutex.unlock(io);
    writeErrorFmtLocked(&last_error_buf, fmt, args);
}

fn writeErrorFmtLocked(buf: *[256:0]u8, comptime fmt: []const u8, args: anytype) void {
    var scratch: [1024]u8 = undefined;
    const formatted = std.fmt.bufPrint(&scratch, fmt, args) catch {
        // A message that does not fit the scratch is reported as too long,
        // never as a silently cut prefix.
        writeErrorLocked(buf, "Error message too long");
        return;
    };
    if (formatted.len > buf.len - 1) {
        writeErrorLocked(buf, "Error message too long");
        return;
    }
    writeErrorLocked(buf, formatted);
}

pub fn clearLastError() void {
    error_buf_mutex.lockUncancelable(io);
    defer error_buf_mutex.unlock(io);
    last_error_buf[0] = 0;
}

pub fn setFileError(msg: []const u8) void {
    error_buf_mutex.lockUncancelable(io);
    defer error_buf_mutex.unlock(io);
    writeErrorLocked(&last_file_error_buf, msg);
}

/// Same as `setFileError`, for a message that names the file it applies to.
pub fn setFileErrorFmt(comptime fmt: []const u8, args: anytype) void {
    error_buf_mutex.lockUncancelable(io);
    defer error_buf_mutex.unlock(io);
    writeErrorFmtLocked(&last_file_error_buf, fmt, args);
}

/// Copy into one of the two error buffers. Callers hold error_buf_mutex.
fn writeErrorLocked(buf: *[256:0]u8, msg: []const u8) void {
    // Scrub controls/bidi like a log record (these strings name caller
    // paths and reach `AIL_last_error` verbatim), cut on a character
    // boundary, and zero the tail past the NUL: a shorter message must
    // not leave the previous one readable past its terminator.
    const stored = logger.scrubErrorCopy(buf[0..], msg);
    const cut = wide.utf8Prefix(stored, buf.len - 1);
    const len = cut.len;
    @memset(buf[len + 1 ..], 0);
    buf[len] = 0;
}

/// Name a failed open of `path` for `AIL_file_error`.
///
/// Actionable cases (permission denial, a name the host rejects, a
/// directory) get their own message; anything unrecognised carries its error
/// name rather than reading as "File not found".
pub fn setOpenFileError(err: anyerror, path: []const u8) void {
    switch (err) {
        error.FileNotFound => setFileError("File not found"),
        error.AccessDenied => setFileError("File access denied"),
        error.OutOfMemory => setFileError("Out of memory"),
        error.NameTooLong => setFileErrorFmt("File name too long: '{s}'", .{path}),
        error.IsDir => setFileErrorFmt("Path is a directory, not a file: '{s}'", .{path}),
        else => setFileErrorFmt("Cannot open '{s}': {s}", .{ path, @errorName(err) }),
    }
}

pub fn clearFileError() void {
    error_buf_mutex.lockUncancelable(io);
    defer error_buf_mutex.unlock(io);
    last_file_error_buf[0] = 0;
}

/// A snapshot of one error buffer, copied under error_buf_mutex into a
/// thread-local. Handing out the shared buffer itself lets a game thread
/// read it (sliceTo, strcmp) while another thread rewrites it
/// mid-message; a snapshot is one whole message and stays valid after
/// the lock drops. One thread-local per buffer kind, so the SDK's
/// cached-pointer behaviour holds per thread without exposing the
/// shared buffer to races.
threadlocal var last_error_snapshot: [256:0]u8 = @splat(0);
threadlocal var last_file_error_snapshot: [256:0]u8 = @splat(0);

fn snapshotError(buf: *[256:0]u8, snapshot: *[256:0]u8) [*:0]const u8 {
    error_buf_mutex.lockUncancelable(io);
    defer error_buf_mutex.unlock(io);
    @memcpy(snapshot, buf);
    return snapshot;
}

pub fn lastErrorSnapshot() [*:0]const u8 {
    return snapshotError(&last_error_buf, &last_error_snapshot);
}

pub fn lastFileErrorSnapshot() [*:0]const u8 {
    return snapshotError(&last_file_error_buf, &last_file_error_snapshot);
}

test "setLastError stores, clears, reports too-long, and scrubs controls" {
    // AIL_last_error hands the caller this buffer verbatim: a message
    // that silently truncates, survives clear, or keeps a control/bidi
    // character reads as a different error in a game log or UI. Pin
    // each arm: store, clear, too-long placeholder, control scrub.
    setLastError("disk gone");
    try std.testing.expectEqualStrings("disk gone", std.mem.span(lastErrorSnapshot()));
    clearLastError();
    try std.testing.expectEqualStrings("", std.mem.span(lastErrorSnapshot()));
    // Over the 255-byte buffer: reports too long, not a cut prefix that
    // reads as the whole message.
    var long_msg: [600]u8 = @splat('x');
    setLastErrorFmt("file {s} missing", .{long_msg[0..]});
    try std.testing.expectEqualStrings("Error message too long", std.mem.span(lastErrorSnapshot()));
    // A raw control/bidi byte in a caller path is scrubbed to '.'.
    setLastError("bad\x01name");
    try std.testing.expectEqualStrings("bad.name", std.mem.span(lastErrorSnapshot()));
    clearLastError();
}

test "setFileError family: store, clear, and open-error names the path" {
    setFileError("File not found");
    try std.testing.expectEqualStrings("File not found", std.mem.span(lastFileErrorSnapshot()));
    clearFileError();
    try std.testing.expectEqualStrings("", std.mem.span(lastFileErrorSnapshot()));
    setOpenFileError(error.FileNotFound, "gone.wav");
    try std.testing.expectEqualStrings("File not found", std.mem.span(lastFileErrorSnapshot()));
    setOpenFileError(error.AccessDenied, "locked.wav");
    try std.testing.expectEqualStrings("File access denied", std.mem.span(lastFileErrorSnapshot()));
    setOpenFileError(error.IsDir, "somedir");
    try std.testing.expectEqualStrings("Path is a directory, not a file: 'somedir'", std.mem.span(lastFileErrorSnapshot()));
    // Unrecognised errors carry the error name and path, never a bare
    // "File not found" that misleads the caller.
    setOpenFileError(error.OutOfMemory, "big.wav");
    try std.testing.expectEqualStrings("Out of memory", std.mem.span(lastFileErrorSnapshot()));
    setFileErrorFmt("open {s} failed", .{"x.wav"});
    try std.testing.expectEqualStrings("open x.wav failed", std.mem.span(lastFileErrorSnapshot()));
    clearFileError();
}
