//! App VFS file callbacks and whole-file reads.
//!
//! Leaf module: imports only std and utils siblings (fs_compat, limits,
//! allocator, logger), so engine files reach `readWholeFile` without
//! importing root.zig, the stateful hub that imports them back. Same
//! pattern as limits.zig and speaker.zig. `root.zig` re-exports every
//! name here under its public spelling (`openmiles.readWholeFile`,
//! `openmiles.setFileCallbacks`, ...); the AIL_file_read/size cores stay
//! in root.zig beside the error buffers they set.

const std = @import("std");
const logger = @import("logger.zig");
const fs_compat = @import("fs_compat.zig");
const limits = @import("limits.zig");
const alloc_mod = @import("allocator.zig");
const io: std.Io = std.Io.Threaded.global_single_threaded.io();
const log = logger.log;
const max_file_load_bytes: u64 = limits.max_file_load_bytes;
const sameLengthAfterRead = limits.sameLengthAfterRead;

// SEEK_* (mss.h): whence values for the VFS seek callback.
pub const SEEK_SET: u32 = 0;
pub const SEEK_CUR: u32 = 1;
pub const SEEK_END: u32 = 2;

pub const FileCallbacks = struct {
    open: ?*const fn ([*:0]const u8, *u32) callconv(.winapi) u32 = null,
    close: ?*const fn (u32) callconv(.winapi) void = null,
    read: ?*const fn (u32, *anyopaque, u32) callconv(.winapi) u32 = null,
    seek: ?*const fn (u32, i32, u32) callconv(.winapi) i32 = null,
};

var file_callbacks: FileCallbacks = .{};
var file_callbacks_mutex: std.Io.Mutex = .init;

/// Install the app's VFS, or remove it when every argument is null. The four
/// pointers are published together: a reader copies the whole set, so a load
/// cannot open with one VFS and read or close with the next one installed.
/// Argument order matches AIL_set_file_callbacks: open, close, seek, read.
pub fn setFileCallbacks(
    open_fn: ?*const fn ([*:0]const u8, *u32) callconv(.winapi) u32,
    close_fn: ?*const fn (u32) callconv(.winapi) void,
    seek_fn: ?*const fn (u32, i32, u32) callconv(.winapi) i32,
    read_fn: ?*const fn (u32, *anyopaque, u32) callconv(.winapi) u32,
) void {
    file_callbacks_mutex.lockUncancelable(io);
    defer file_callbacks_mutex.unlock(io);
    file_callbacks = .{ .open = open_fn, .close = close_fn, .read = read_fn, .seek = seek_fn };
}

/// The installed VFS, or null when the app registered no open callback. The
/// result is a copy, so the caller keeps this generation for the whole load.
pub fn currentFileCallbacks() ?FileCallbacks {
    file_callbacks_mutex.lockUncancelable(io);
    defer file_callbacks_mutex.unlock(io);
    if (file_callbacks.open == null) return null;
    return file_callbacks;
}

/// A VFS file opened and sized, ready for a whole-file read. `close` releases
/// the handle; on every error path out of `openVfsSized` it has already run,
/// so a caller that got a value owns exactly one close.
const VfsOpened = struct {
    close_fn: *const fn (u32) callconv(.winapi) void,
    read_fn: *const fn (u32, *anyopaque, u32) callconv(.winapi) u32,
    handle: u32,
    size: u32,
};

/// Open `filename` through the installed VFS and resolve its length.
/// A 0 size closes the handle and reports FileNotFound (open returns the
/// length, so 0 names an unopenable file); an oversized report is capped as
/// the direct path caps it, so a lying or huge stat cannot become an
/// allocation, or a caller-buffer write, of arbitrary size.
fn openVfsSized(filename: [*:0]const u8) !VfsOpened {
    const cbs = currentFileCallbacks() orelse return error.NoCallbacks;
    const open_fn = cbs.open orelse return error.NoCallbacks;
    const close_fn = cbs.close orelse return error.NoCallbacks;
    const read_fn = cbs.read orelse return error.NoCallbacks;

    // open returns the length (0: not opened) and writes the handle out.
    var handle: u32 = 0;
    const file_size = resolveVfsSize(cbs, open_fn(filename, &handle), handle);
    if (file_size == 0) {
        close_fn(handle);
        return error.FileNotFound;
    }
    if (@as(u64, file_size) > max_file_load_bytes) {
        close_fn(handle);
        return error.BadSize;
    }
    return .{ .close_fn = close_fn, .read_fn = read_fn, .handle = handle, .size = file_size };
}

/// Read a whole file via the game's VFS (callbacks must be set) into a fresh
/// slice from `allocator`, then close it. Free with that allocator: handing
/// the buffer to a Sample hands over the free, so the allocators must match.
pub fn fileCallbackReadAll(allocator: std.mem.Allocator, filename: [*:0]const u8) ![]u8 {
    const opened = try openVfsSized(filename);
    defer opened.close_fn(opened.handle);

    const buf = try allocator.alloc(u8, opened.size);
    errdefer allocator.free(buf);
    const bytes_read = opened.read_fn(opened.handle, buf.ptr, opened.size);
    if (bytes_read != opened.size) return error.ReadFailed;
    return buf;
}

/// Read a whole file via the game's VFS (callbacks must be set) straight into
/// a fresh malloc'd buffer (free with `std.c.free`), then close it. A caller
/// handing out malloc'd memory skips the allocator form's second allocation
/// and memcpy.
pub fn fileCallbackReadAllMalloc(filename: [*:0]const u8) ![]u8 {
    const opened = try openVfsSized(filename);
    defer opened.close_fn(opened.handle);

    const raw: [*]u8 = @ptrCast(std.c.malloc(opened.size) orelse return error.OutOfMemory);
    const bytes_read = opened.read_fn(opened.handle, raw, opened.size);
    if (bytes_read != opened.size) {
        std.c.free(raw);
        return error.ReadFailed;
    }
    return raw[0..opened.size];
}

/// Read the whole VFS file into a caller buffer with room for its full length
/// (the direct path's `dest` capacity contract), then close it. Returns the
/// byte count read. No allocation, one read, no copy.
pub fn fileCallbackReadAllInto(filename: [*:0]const u8, dest: [*]u8) !usize {
    const opened = try openVfsSized(filename);
    defer opened.close_fn(opened.handle);

    const bytes_read = opened.read_fn(opened.handle, dest, opened.size);
    if (bytes_read != opened.size) return error.ReadFailed;
    return opened.size;
}

/// Resolve the length `open` reported for the file it just opened on `handle`.
///
/// Some VFS open fine but report length 0 until a seek-to-end names the size,
/// so a 0 result is not yet "not found". Shared by both read paths so they
/// agree on closing the handle when the size is unresolvable.
pub fn resolveVfsSize(cbs: FileCallbacks, reported: u32, handle: u32) u32 {
    if (reported != 0) return reported;
    const seek_fn = cbs.seek orelse return 0;
    const end_pos = seek_fn(handle, 0, SEEK_END);
    if (end_pos <= 0) return 0;
    // The following read starts at the file offset, so a failed rewind
    // (negative position) would read nothing from end-of-file. Refusing the
    // size makes that the callers' FileNotFound, not a silent zero-byte load
    // logged as success.
    if (seek_fn(handle, 0, SEEK_SET) < 0) {
        log("resolveVfsSize: rewinding a {d}-byte VFS file to its start failed; the size is refused and the handle is closed by the caller\n", .{end_pos});
        return 0;
    }
    return @intCast(end_pos);
}

/// Read a whole file via the app's file callbacks when set, otherwise directly
/// from the filesystem. Caller frees the returned buffer with global_allocator.
pub fn readWholeFile(path: []const u8) ![]u8 {
    if (currentFileCallbacks() != null) {
        var zbuf: [std.fs.max_path_bytes:0]u8 = undefined;
        if (path.len >= zbuf.len) return error.NameTooLong;
        @memcpy(zbuf[0..path.len], path);
        zbuf[path.len] = 0;
        return fileCallbackReadAll(alloc_mod.global_allocator, @ptrCast(&zbuf));
    }
    const f = fs_compat.openFile(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return error.FileNotFound,
        else => {
            // Log the cause here, as Sample.loadFromFile's twin does: the
            // narrowed FileOpenFailed discards it, and the callers above log
            // only the narrowed error, so a permission denial reads as a
            // plain open failure with no reason anywhere.
            log("readWholeFile: cannot open '{s}' ({any})\n", .{ path, err });
            return error.FileOpenFailed;
        },
    };
    defer f.close(io);
    const sz = f.length(io) catch |err| {
        log("readWholeFile: cannot stat '{s}' ({any})\n", .{ path, err });
        return error.UnknownSize;
    };
    if (sz == 0 or sz > max_file_load_bytes) return error.BadSize;
    const buf = try alloc_mod.global_allocator.alloc(u8, @intCast(sz));
    errdefer alloc_mod.global_allocator.free(buf);
    // A read short of the stat size (an unfinished write) is rejected below.
    const read_len = fs_compat.readLength(path, buf.len);
    const n = f.readPositionalAll(io, buf[0..read_len], 0) catch |err| {
        log("readWholeFile: cannot read '{s}' ({any})\n", .{ path, err });
        return error.ReadFailed;
    };
    if (n < buf.len) {
        log("readWholeFile: '{s}' ended after {d} of {d} bytes; refusing the truncated image\n", .{ path, n, buf.len });
        return error.ReadFailed;
    }
    const unchanged = sameLengthAfterRead(f, io, sz) catch |err| {
        log("readWholeFile: cannot re-stat '{s}' after its read ({any}); refusing the image\n", .{ path, err });
        return error.ReadFailed;
    };
    if (!unchanged) {
        log("readWholeFile: '{s}' changed size during its read; refusing the image\n", .{path});
        return error.ReadFailed;
    }
    return buf;
}
