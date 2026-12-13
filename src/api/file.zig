//! File C ABI: AIL_file_* whole-file reads/writes and type sniffing.

const std = @import("std");
const openmiles = @import("openmiles");
const log = openmiles.log;
const fs_compat = openmiles.fs_compat;
const io = openmiles.io;

pub fn AIL_file_error() callconv(.winapi) [*:0]const u8 {
    const snap = openmiles.lastFileErrorSnapshot();
    if (@as([*:0]const u8, @ptrCast(snap))[0] == 0) return "No error";
    return snap;
}
pub fn AIL_file_read(filename: [*:0]const u8, dest: ?*anyopaque) callconv(.winapi) ?*anyopaque {
    return openmiles.ailFileRead(filename, dest);
}
pub fn AIL_file_size(filename: [*:0]const u8) callconv(.winapi) u32 {
    return openmiles.ailFileSize(filename);
}
pub fn AIL_file_type(data: ?*anyopaque, len: u32) callconv(.winapi) i32 {
    // The SDK returns unknown for null data. Guard it here as in
    // AIL_file_type_named because detectFileType only checks short lengths.
    const d = data orelse return 0;
    // Same bound as every caller-length slice: a larger len lies about a
    // shorter buffer, and detectFileType walks the whole extent (WAV walk,
    // MPEG scan, MThd scan).
    if (@as(u64, len) > openmiles.max_file_load_bytes) return 0;
    return openmiles.detectFileType(d, len);
}
pub fn AIL_file_write(filename: [*:0]const u8, data: *anyopaque, len: u32) callconv(.winapi) i32 {
    openmiles.clearFileError();
    const path = openmiles.boundedCString(filename, std.fs.max_path_bytes) orelse {
        openmiles.setFileError("File name too long");
        return 0;
    };
    // The ABI's (pointer, len) has no extent proof: refuse a len past the
    // whole-file load bound before the slice reads past the caller's buffer,
    // as the read side and Sample.load do. A name built from level/save
    // strings must not leave the caller's directory tree: refuse `..` like
    // every other path gate, since this truncating create writes arbitrary
    // bytes.
    if (@as(u64, len) > openmiles.max_file_load_bytes) {
        openmiles.setFileError("Oversized file");
        return 0;
    }
    if (!openmiles.isSafeWritePath(path)) {
        openmiles.setFileError("Path contains '..' or names a device/stream");
        return 0;
    }
    const buf: [*]const u8 = @ptrCast(@alignCast(data));
    // Staged whole-file write: bytes land in an entropy-named neighbour and
    // rename over `path` only when complete, so a failed or short write
    // stores nothing and any previous file at `path` stays intact.
    const written = fs_compat.writeWholeFile(io, path, buf[0..len]) catch |err| {
        // AIL_file_error() is this call's only channel: name the file and
        // reason so a missing directory is distinguishable from a full disk.
        log("AIL_file_write: writing {d} bytes to '{s}' failed ({any}); nothing was stored\n", .{ len, path, err });
        openmiles.setFileErrorFmt("Write of {d} bytes to '{s}' failed", .{ len, path });
        return 0;
    };
    if (written != len) {
        // writeWholeFile reports a short write as an error, so this is
        // unreachable; keep the refusal explicit.
        openmiles.setFileErrorFmt("Write of {d} bytes to '{s}' failed", .{ len, path });
        return 0;
    }
    return 1;
}
// SDK arg order is (open, close, SEEK, READ), not (open, close, read, seek).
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
