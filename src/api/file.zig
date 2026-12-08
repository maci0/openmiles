//! File C ABI: AIL_file_* whole-file reads/writes and type sniffing.

const std = @import("std");
const openmiles = @import("openmiles");
const log = openmiles.log;
const fs_compat = openmiles.fs_compat;
const io = openmiles.io;

pub fn AIL_file_error() callconv(.winapi) [*:0]const u8 {
    if (openmiles.last_file_error_buf[0] == 0) return "No error";
    return &openmiles.last_file_error_buf;
}
pub fn AIL_file_read(filename: [*:0]const u8, dest: ?*anyopaque) callconv(.winapi) ?*anyopaque {
    return openmiles.ailFileRead(filename, dest);
}
pub fn AIL_file_size(filename: [*:0]const u8) callconv(.winapi) u32 {
    return openmiles.ailFileSize(filename);
}
pub fn AIL_file_type(data: ?*anyopaque, len: u32) callconv(.winapi) i32 {
    // SDK: data == 0 is one of the two ways to ask for an unknown type, and
    // detectFileType only short-circuits on a short length. The named sibling
    // (AIL_file_type_named) already null-checks; this one reaches it from the
    // ABI with a raw null.
    const d = data orelse return 0;
    // Same bound as every other caller-length slice: a len past it is a
    // lying length over a shorter buffer, and detectFileType walks the
    // whole extent (WAV walk, MPEG scan, MThd scan) before returning.
    if (@as(u64, len) > openmiles.max_file_load_bytes) return 0;
    return openmiles.detectFileType(d, len);
}
pub fn AIL_file_write(filename: [*:0]const u8, data: *anyopaque, len: u32) callconv(.winapi) i32 {
    const path = std.mem.span(filename);
    openmiles.clearFileError();
    // The ABI carries (pointer, len) with no extent proof, so a len past the
    // whole-file load bound is a lying length over a shorter buffer: refuse
    // it before the slice below reads past the caller's allocation, exactly
    // as the read side and Sample.load refuse theirs. And a name built from
    // level/save strings must not walk out of the caller's directory tree:
    // `..` is the traversal spelling every other path gate here refuses, and
    // this truncating create is the write that reaches arbitrary bytes.
    if (@as(u64, len) > openmiles.max_file_load_bytes) {
        openmiles.setFileError("Oversized file");
        return 0;
    }
    if (!openmiles.isSafeWritePath(path)) {
        openmiles.setFileError("Path contains '..' or names a device/stream");
        return 0;
    }
    const file = fs_compat.createFileTruncating(io, path) catch |err| {
        // AIL_file_error() is the only channel this call has: a bare 0 with
        // "No error" behind it leaves the application with no way to tell a
        // missing directory from a full disk. Name the file and the reason.
        log("AIL_file_write: cannot create '{s}' ({any})\n", .{ path, err });
        openmiles.setFileErrorFmt("Cannot create '{s}'", .{path});
        return 0;
    };
    const buf: [*]const u8 = @ptrCast(@alignCast(data));
    // Through the compat shim, like every other whole-file write the engine
    // performs, so an injected truncate_write schedule can produce the short
    // write this reports rather than only a real disk failure.
    const written = fs_compat.writeAll(io, file, path, buf[0..len]) catch |err| {
        log("AIL_file_write: writing {d} bytes to '{s}' failed ({any}); the partial file is removed\n", .{ len, path, err });
        file.close(io);
        fs_compat.deleteFile(io, path) catch |del_err| {
            log("AIL_file_write: cannot remove partial '{s}' ({any}); it stays on disk\n", .{ path, del_err });
        };
        openmiles.setFileErrorFmt("Write of {d} bytes to '{s}' failed", .{ len, path });
        return 0;
    };
    // A short write is a failed write: the file on disk holds a prefix, and a
    // caller told it succeeded would read a truncated image back. Remove the
    // prefix so a later read cannot take it for the complete file.
    if (written != len) {
        log("AIL_file_write: wrote {d} of {d} bytes to '{s}'; the partial file is removed\n", .{ written, len, path });
        file.close(io);
        fs_compat.deleteFile(io, path) catch |del_err| {
            log("AIL_file_write: cannot remove partial '{s}' ({any}); it stays on disk\n", .{ path, del_err });
        };
        openmiles.setFileErrorFmt("Write of {d} bytes to '{s}' failed", .{ len, path });
        return 0;
    }
    file.close(io);
    return 1;
}
// SDK arg order is (open, close, SEEK, READ) — not (open, close, read, seek).
pub fn AIL_set_file_callbacks(open_fn: ?*anyopaque, close_fn: ?*anyopaque, seek_fn: ?*anyopaque, read_fn: ?*anyopaque) callconv(.winapi) void {
    log("AIL_set_file_callbacks\n", .{});
    openmiles.setFileCallbacks(
        if (open_fn) |f| @ptrCast(f) else null,
        if (close_fn) |f| @ptrCast(f) else null,
        if (seek_fn) |f| @ptrCast(f) else null,
        if (read_fn) |f| @ptrCast(f) else null,
    );
}
pub fn AIL_set_file_async_callbacks(open_fn: ?*anyopaque, close_fn: ?*anyopaque, seek_fn: ?*anyopaque, read_fn: ?*anyopaque, callback_fn: ?*anyopaque) callconv(.winapi) void {
    _ = callback_fn;
    AIL_set_file_callbacks(open_fn, close_fn, seek_fn, read_fn);
}

test "file callbacks install and clear as one set" {
    const Ops = struct {
        fn open(_: [*:0]const u8, _: *u32) callconv(.winapi) u32 {
            return 0;
        }
        fn close(_: u32) callconv(.winapi) void {}
        fn seek(_: u32, _: i32, _: u32) callconv(.winapi) i32 {
            return 0;
        }
        fn read(_: u32, _: *anyopaque, _: u32) callconv(.winapi) u32 {
            return 0;
        }
    };
    AIL_set_file_callbacks(@ptrCast(@constCast(&Ops.open)), @ptrCast(@constCast(&Ops.close)), @ptrCast(@constCast(&Ops.seek)), @ptrCast(@constCast(&Ops.read)));
    try std.testing.expect(openmiles.currentFileCallbacks() != null);
    const got = openmiles.currentFileCallbacks().?;
    try std.testing.expectEqual(@intFromPtr(&Ops.open), @intFromPtr(got.open));
    try std.testing.expectEqual(@intFromPtr(&Ops.close), @intFromPtr(got.close));
    try std.testing.expectEqual(@intFromPtr(&Ops.seek), @intFromPtr(got.seek));
    try std.testing.expectEqual(@intFromPtr(&Ops.read), @intFromPtr(got.read));
    AIL_set_file_callbacks(null, null, null, null);
    try std.testing.expect(openmiles.currentFileCallbacks() == null);
}
