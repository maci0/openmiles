//! Filesystem compatibility shim. Wraps file/directory operations over std.Io
//! with native Windows calls for the path handling std.Io does not cover, so
//! the rest of the codebase has one portable surface (open a file, open a
//! directory, create a file, and the read and write length a whole-file
//! transfer asks for) regardless of target OS.

const std = @import("std");
const builtin = @import("builtin");
const logger = @import("logger.zig");
const wide = @import("wide.zig");

const log = logger.log;
const is_windows = builtin.os.tag == .windows;

const win = if (is_windows) struct {
    const HANDLE = ?*anyopaque;

    const FILETIME = extern struct {
        dwLowDateTime: u32,
        dwHighDateTime: u32,
    };

    pub const WIN32_FIND_DATAW = extern struct {
        dwFileAttributes: u32,
        ftCreationTime: FILETIME,
        ftLastAccessTime: FILETIME,
        ftLastWriteTime: FILETIME,
        nFileSizeHigh: u32,
        nFileSizeLow: u32,
        dwReserved0: u32,
        dwReserved1: u32,
        cFileName: [260]u16,
        cAlternateFileName: [14]u16,
    };

    pub const invalid_handle_value: HANDLE = @ptrFromInt(std.math.maxInt(usize));

    /// MAX_PATH, the bound on cFileName; a UTF-8 form of a name that long can
    /// need up to three bytes per unit.
    pub const MAX_PATH: usize = 260;

    // The W entry point, so a component whose name carries characters outside
    // the process ANSI code page is queried as written instead of mangled.
    extern "kernel32" fn FindFirstFileW(lpFileName: [*:0]const u16, lpFindFileData: *WIN32_FIND_DATAW) callconv(.winapi) HANDLE;
    extern "kernel32" fn FindClose(hFindFile: HANDLE) callconv(.winapi) i32;
} else struct {};

/// The name as it is spelled on disk, component by component, or null when
/// there is nothing to resolve it to: a non-Windows target, an empty or
/// oversized name, a wildcard, or a component the directory walk cannot find.
pub fn maybeResolveCaseInsensitivePath(path: []const u8, out_buf: []u8) ?[]const u8 {
    if (!is_windows or path.len == 0 or path.len >= out_buf.len) return null;
    if (std.mem.indexOfAny(u8, path, "*?") != null) return null;

    var out_len: usize = 0;
    var i: usize = 0;

    if (path.len >= 2 and path[1] == ':') {
        if (out_buf.len < 2) return null;
        out_buf[0] = path[0];
        out_buf[1] = ':';
        out_len = 2;
        i = 2;
        if (i < path.len and std.fs.path.PathType.windows.isSep(u8, path[i])) {
            if (out_buf.len < 3) return null;
            out_buf[2] = '\\';
            out_len = 3;
            while (i < path.len and std.fs.path.PathType.windows.isSep(u8, path[i])) : (i += 1) {}
        }
    } else if (path.len > 0 and std.fs.path.PathType.windows.isSep(u8, path[0])) {
        out_buf[0] = '\\';
        out_len = 1;
        while (i < path.len and std.fs.path.PathType.windows.isSep(u8, path[i])) : (i += 1) {}
    }

    while (i < path.len) {
        while (i < path.len and std.fs.path.PathType.windows.isSep(u8, path[i])) : (i += 1) {}
        if (i >= path.len) break;

        const start = i;
        while (i < path.len and !std.fs.path.PathType.windows.isSep(u8, path[i])) : (i += 1) {}
        const component = path[start..i];

        var next_index = i;
        while (next_index < path.len and std.fs.path.PathType.windows.isSep(u8, path[next_index])) : (next_index += 1) {}
        const has_more = next_index < path.len;

        const actual_component: []const u8 = if (std.mem.eql(u8, component, ".") or std.mem.eql(u8, component, ".."))
            component
        else blk: {
            var query_buf: [std.fs.max_path_bytes]u8 = undefined;
            var query_len: usize = 0;

            if (out_len > 0) {
                if (out_len >= query_buf.len) return null;
                @memcpy(query_buf[0..out_len], out_buf[0..out_len]);
                query_len = out_len;
            }
            if (query_len > 0 and query_buf[query_len - 1] != '\\') {
                if (query_len >= query_buf.len) return null;
                query_buf[query_len] = '\\';
                query_len += 1;
            }
            if (query_len + component.len >= query_buf.len) return null;
            @memcpy(query_buf[query_len..][0..component.len], component);
            query_len += component.len;

            var query_wbuf: [std.fs.max_path_bytes]u16 = undefined;
            const query_w = wide.toWide(query_buf[0..query_len], &query_wbuf) catch return null;

            var find_data: win.WIN32_FIND_DATAW = undefined;
            const handle = win.FindFirstFileW(query_w.ptr, &find_data);
            if (handle == win.invalid_handle_value) return null;
            defer _ = win.FindClose(handle);

            // cFileName is UTF-16; the rest of this function works in UTF-8.
            var name_buf: [win.MAX_PATH * 3]u8 = undefined;
            break :blk wide.toUtf8(find_data.cFileName[0..], &name_buf) catch return null;
        };

        if (out_len > 0 and out_buf[out_len - 1] != '\\') {
            if (out_len >= out_buf.len) return null;
            out_buf[out_len] = '\\';
            out_len += 1;
        }
        if (out_len + actual_component.len + @intFromBool(has_more) > out_buf.len) return null;
        @memcpy(out_buf[out_len..][0..actual_component.len], actual_component);
        out_len += actual_component.len;
        if (has_more) {
            out_buf[out_len] = '\\';
            out_len += 1;
        }
    }

    return out_buf[0..out_len];
}

/// Whether two paths a caller recorded name the same file on this host.
/// Windows accepts both separators and folds case, so `Plugins\Mock.asi`,
/// `plugins/mock.asi` and `C:\Games\mock.asi` vs `c:/games/MOCK.ASI` are one
/// file there. The case resolver above only rewrites a path it can stat
/// component by component: a path through a directory that does not resolve
/// keeps the caller's spelling, and an exact compare then treats one module
/// as two. Compare separator- and case-insensitively on Windows for that
/// fallback; elsewhere a path is its bytes, so `A.asi` and `a.asi` differ.
pub fn pathEql(a: []const u8, b: []const u8) bool {
    if (!is_windows) return std.mem.eql(u8, a, b);
    if (a.len != b.len) return false;
    for (a, b) |ca, cb| {
        if (ca == '/' or ca == '\\') {
            if (cb != '/' and cb != '\\') return false;
        } else if (std.ascii.toLower(ca) != std.ascii.toLower(cb)) {
            return false;
        }
    }
    return true;
}

fn logResolvedPath(original: []const u8, resolved: []const u8) void {
    if (!std.mem.eql(u8, original, resolved)) {
        log("fs_compat: resolved '{s}' -> '{s}'\n", .{ original, resolved });
    }
}

/// The name to retry `path` under after an open failed, or null when there is
/// nothing to retry: the resolver found nothing (a non-Windows target, a
/// wildcard, a name longer than the buffer), or it resolved to the name
/// already tried. `buf` holds the result and must outlive the call.
fn retryPath(path: []const u8, buf: []u8) ?[]const u8 {
    const resolved = maybeResolveCaseInsensitivePath(path, buf) orelse return null;
    if (std.mem.eql(u8, resolved, path)) return null;
    logResolvedPath(path, resolved);
    return resolved;
}

/// Fault injection at the library's file-I/O seam. The opens, creates, deletes,
/// and whole-file reads and writes the engine performs go through this module's
/// `openFile`, `openDir`, `createFile`, `createFileAbsolute`, `deleteFile`,
/// `readLength`, and `writeAll`, so a schedule installed here is what a
/// simulation replays to produce a failing open, a read that comes up short, or
/// a delete that cannot land. Null in production: one load of a global per call.
pub const Fault = struct {
    /// Fails the open of `path` with the error returned. Null lets it pass.
    open: ?*const fn (path: []const u8) ?anyerror = null,
    /// Bytes a whole-file read of `path` actually delivers, fewer than the
    /// file holds. Models a write that never finished, which a real disk
    /// cannot be made to do on demand. Null for no truncation.
    truncate_read: ?*const fn (path: []const u8) ?usize = null,
    /// Bytes a whole-file write of `path` actually stores, fewer than the
    /// caller offered. The complement of `truncate_read`: a short write leaves
    /// a file whose tail was never written, so a later read of it is short too.
    /// Null writes the whole buffer.
    truncate_write: ?*const fn (path: []const u8) ?usize = null,
    /// Fails the removal of `path` with the error returned. Models the delete
    /// that fails because the image is still mapped or the directory is not
    /// writable, which otherwise only happens under a load the simulation
    /// cannot reproduce. Null lets the removal pass.
    remove: ?*const fn (path: []const u8) ?anyerror = null,
};

pub var fault: ?*const Fault = null;

/// Bytes a whole-file read of `path` should ask for, after any injected
/// truncation. `len` when no fault is installed.
pub fn readLength(path: []const u8, len: usize) usize {
    const f = fault orelse return len;
    const hook = f.truncate_read orelse return len;
    const want = hook(path) orelse return len;
    return @min(want, len);
}

/// Bytes a whole-file write of `path` should store, after any injected
/// truncation. `len` when no fault is installed.
pub fn writeLength(path: []const u8, len: usize) usize {
    const f = fault orelse return len;
    const hook = f.truncate_write orelse return len;
    const want = hook(path) orelse return len;
    return @min(want, len);
}

/// The error an installed `open` fault names for `path`, or null when the
/// schedule lets the open proceed. One spelling for every verb that opens,
/// so a schedule cannot fail one route to a file and pass another.
fn checkOpenFault(path: []const u8) ?anyerror {
    const f = fault orelse return null;
    const hook = f.open orelse return null;
    return hook(path);
}

/// Write `bytes` to `file` in full, or to the length an installed schedule
/// names for `path`. `file` must be positioned at the write offset. Returns
/// the number of bytes stored, so the caller can tell a short write from a
/// complete one exactly as it would from the real call.
pub fn writeAll(io: std.Io, file: std.Io.File, path: []const u8, bytes: []const u8) !usize {
    const len = writeLength(path, bytes.len);
    try file.writeStreamingAll(io, bytes[0..len]);
    // Sync before reporting the bytes stored: `close` is void in Zig 0.17, so a
    // failed flush at close would otherwise read as a successful write. The
    // whole-file writers (AIL_file_write, WAV, temp ASI image) report through
    // this return, so a sync failure here is the durability signal they need.
    try file.sync(io);
    return len;
}

pub fn openFile(io: std.Io, path: []const u8, options: std.Io.Dir.OpenFileOptions) !std.Io.File {
    if (fault) |f| if (f.open) |hook| if (hook(path)) |err| return err;
    const absolute = std.fs.path.isAbsolute(path);
    return (if (absolute) std.Io.Dir.openFileAbsolute(io, path, options) else std.Io.Dir.cwd().openFile(io, path, options)) catch |err| {
        var resolved_buf: [std.fs.max_path_bytes]u8 = undefined;
        const resolved = retryPath(path, &resolved_buf) orelse return err;
        return (if (absolute) std.Io.Dir.openFileAbsolute(io, resolved, options) else std.Io.Dir.cwd().openFile(io, resolved, options)) catch |retry_err| {
            reportRetryFailure(path, err, resolved, retry_err);
            return retry_err;
        };
    };
}

/// Name both failures when a case-insensitive retry also fails. The retry's
/// error is the one returned, so the first is otherwise gone: a path that
/// failed AccessDenied and a resolved spelling the OS does not agree with are
/// then reported as a plain absence, and the caller writes "File not found" for
/// a file whose only problem was permission.
fn reportRetryFailure(original: []const u8, first: anyerror, resolved: []const u8, retry: anyerror) void {
    log("fs_compat: '{s}' failed ({any}); the retry as '{s}' failed too ({any})\n", .{ original, first, resolved, retry });
}

pub fn openDir(io: std.Io, path: []const u8, options: std.Io.Dir.OpenOptions) !std.Io.Dir {
    if (fault) |f| if (f.open) |hook| if (hook(path)) |err| return err;
    const absolute = std.fs.path.isAbsolute(path);
    return (if (absolute) std.Io.Dir.openDirAbsolute(io, path, options) else std.Io.Dir.cwd().openDir(io, path, options)) catch |err| {
        var resolved_buf: [std.fs.max_path_bytes]u8 = undefined;
        const resolved = retryPath(path, &resolved_buf) orelse return err;
        return (if (absolute) std.Io.Dir.openDirAbsolute(io, resolved, options) else std.Io.Dir.cwd().openDir(io, resolved, options)) catch |retry_err| {
            reportRetryFailure(path, err, resolved, retry_err);
            return retry_err;
        };
    };
}

pub fn createFile(io: std.Io, path: []const u8, flags: std.Io.Dir.CreateFileOptions) !std.Io.File {
    if (fault) |f| if (f.open) |hook| if (hook(path)) |err| return err;
    if (std.fs.path.isAbsolute(path)) {
        return std.Io.Dir.createFileAbsolute(io, path, flags);
    }
    // The case-insensitive retry the opens above get, and for the same reason:
    // MSS resolves names case-insensitively on Windows, so a game writing
    // "C:\Juegos\x.wav" into a directory spelled "juegos" creates the file, and
    // AIL_file_read of the same name has to find it. Without this, the read
    // succeeds and the write of the identical name fails.
    return std.Io.Dir.cwd().createFile(io, path, flags) catch |err| {
        var resolved_buf: [std.fs.max_path_bytes]u8 = undefined;
        const resolved = retryPath(path, &resolved_buf) orelse return err;
        return std.Io.Dir.cwd().createFile(io, resolved, flags) catch |retry_err| {
            reportRetryFailure(path, err, resolved, retry_err);
            return retry_err;
        };
    };
}

/// Create `path` by absolute route only. AIL_open_ASI_provider tries the temp
/// directory first and the process directory second, so it needs the absolute
/// create on its own rather than through `createFile`, which dispatches on
/// `isAbsolute` and would silently turn the first attempt into the second.
/// It carries the same `open` fault, so a schedule that fails this path fails
/// the attempt that would have created the file.
/// Create or truncate `path` for a whole-file write, refusing a final
/// component that is a symlink (or any non-regular file) instead of
/// following it. The two whole-file write exports name their file from
/// level/save strings, so a link planted at that name would redirect the
/// truncating create onto its target with the game user's authority: the
/// same confused-deputy write `isSafeWritePath` refuses for `..`, through
/// the filesystem instead of the spelling. An existing regular file is
/// truncated in place (the overwrite-the-save contract), and a missing
/// name is created. The refusal error is `PathAlreadyExists`, which no
/// caller here distinguishes from other create failures.
///
/// Atomicity: the exclusive create refuses a link or regular file alike,
/// so a regular-file overwrite goes exclusive-create-temp, check the
/// target is regular without following it, then rename over it. The
/// rename replaces the link itself rather than its target, so even a
/// link swapped in after the check cannot redirect the bytes; it is
/// replaced, which is the directory-write authority the caller already
/// has over that name. On Windows the rename also replaces the link, and
/// the no-follow stat reports a reparse point as `sym_link` there too.
pub fn createFileTruncating(io: std.Io, path: []const u8) !std.Io.File {
    if (fault) |f| if (f.open) |hook| if (hook(path)) |err| return err;
    return createFile(io, path, .{ .exclusive = true }) catch |first_err| createRegularOverwrite(io, path, first_err);
}

/// The overwrite half of `createFileTruncating`: `path` exists, so only a
/// no-follow stat showing a regular file may be replaced, by renaming an
/// empty exclusive-created neighbour over it. The rename replaces the
/// name itself, never a link target. Any other create failure (a missing
/// directory, a permission refusal) is returned unchanged rather than
/// masked as an existing file.
fn createRegularOverwrite(io: std.Io, path: []const u8, first_err: anyerror) !std.Io.File {
    if (first_err != error.PathAlreadyExists) return first_err;
    // The name exists (or the create failed for another reason): only a
    // no-follow stat showing a regular file may be overwritten, by rename.
    // A symlink, directory, or missing name never reaches that rename.
    const st = std.Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch |e| return e;
    if (st.kind != .file and st.kind != .unknown) return error.PathAlreadyExists;
    var tmp_buf: [std.fs.max_path_bytes]u8 = undefined;
    const tmp = std.fmt.bufPrint(&tmp_buf, "{s}.omtmp{d}", .{ path, @intFromPtr(&tmp_buf) }) catch return error.NameTooLong;
    // The neighbour must still exist when it is renamed: deleting it
    // first (to close the handle) leaves the rename source missing on
    // POSIX, so every regular-file overwrite failed instead of
    // replacing. Close, rename the empty neighbour over path, then
    // open the replaced file truncating.
    const tmpf = createFile(io, tmp, .{ .exclusive = true }) catch |e| return e;
    tmpf.close(io);
    // The temp neighbour must survive until the rename: deleting it first
    // made every overwrite of an existing regular file fail at rename
    // (ENOENT) after the create had already reported PathAlreadyExists.
    // Clean it up only on the error paths after its creation; a successful
    // rename moves it onto `path`, so the flag disarms the cleanup.
    // Rename the empty neighbour over `path` (replacing the name itself,
    // never following it): the exclusive create above proved the name is
    // a regular file or absent, so no link target can be redirected onto.
    var renamed = false;
    errdefer if (!renamed) {
        std.Io.Dir.cwd().deleteFile(io, tmp) catch |del_err| {
            log("fs_compat: cannot remove temp neighbour '{s}' after a failed overwrite of '{s}' ({any}); it stays on disk\n", .{ tmp, path, del_err });
        };
    };
    try std.Io.Dir.cwd().rename(tmp, std.Io.Dir.cwd(), path, io);
    renamed = true;
    return createFile(io, path, .{});
}

pub fn createFileAbsolute(io: std.Io, path: []const u8, flags: std.Io.Dir.CreateFileOptions) !std.Io.File {
    if (fault) |f| if (f.open) |hook| if (hook(path)) |err| return err;
    // Same case-insensitive retry as createFile: an exclusive create against a
    // differently-cased spelling of an existing file still reports
    // PathAlreadyExists, so the retry cannot manufacture a name that the
    // caller did not ask for.
    return std.Io.Dir.createFileAbsolute(io, path, flags) catch |err| {
        var resolved_buf: [std.fs.max_path_bytes]u8 = undefined;
        const resolved = retryPath(path, &resolved_buf) orelse return err;
        return std.Io.Dir.createFileAbsolute(io, resolved, flags) catch |retry_err| {
            reportRetryFailure(path, err, resolved, retry_err);
            return retry_err;
        };
    };
}

/// Delete `path`, by absolute route when it is absolute and process-directory
/// route when it is not, so a temp image written under either root is found. A
/// schedule that fails the removal fails both forms, which is what a real
/// locked image does: the file stays on disk and the caller reports it. Less
/// the fault, a miss retries under the on-disk spelling like every other verb
/// here: the engine resolves names case-insensitively on Windows, so a game
/// deleting the spelling it wrote ("C:\\Juegos\\x.wav") must find the file a
/// create under that same name made, which the retry in `createFile` above
/// already guarantees the write side of.
pub fn deleteFile(io: std.Io, path: []const u8) !void {
    if (fault) |f| if (f.remove) |hook| if (hook(path)) |err| return err;
    const absolute = std.fs.path.isAbsolute(path);
    return (if (absolute) std.Io.Dir.deleteFileAbsolute(io, path) else std.Io.Dir.cwd().deleteFile(io, path)) catch |err| {
        var resolved_buf: [std.fs.max_path_bytes]u8 = undefined;
        const resolved = retryPath(path, &resolved_buf) orelse return err;
        if (fault) |f| if (f.remove) |hook| if (hook(resolved)) |fault_err| return fault_err;
        return (if (absolute) std.Io.Dir.deleteFileAbsolute(io, resolved) else std.Io.Dir.cwd().deleteFile(io, resolved)) catch |retry_err| {
            reportRetryFailure(path, err, resolved, retry_err);
            return retry_err;
        };
    };
}

pub fn dupeResolvedPathZ(allocator: std.mem.Allocator, path: []const u8) ![:0]u8 {
    var resolved_buf: [std.fs.max_path_bytes]u8 = undefined;
    const resolved = maybeResolveCaseInsensitivePath(path, &resolved_buf) orelse path;
    logResolvedPath(path, resolved);
    return try allocator.dupeSentinel(u8, resolved, 0);
}

const testing = std.testing;

test "writeAll stores the bytes and syncs before reporting" {
    defer fault = null;
    fault = null;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.Io.Threaded.global_single_threaded.io();
    const f = try tmp.dir.createFile(io, "synced.bin", .{});
    defer f.close(io);
    try testing.expectEqual(@as(usize, 5), try writeAll(io, f, "synced.bin", "hello"));
    const back = try tmp.dir.readFileAlloc(io, "synced.bin", testing.allocator, .unlimited);
    defer testing.allocator.free(back);
    try testing.expectEqualSlices(u8, "hello", back);
}

test "writeAll reports the truncated length a fault schedule names" {
    // A short write must surface as a short return, not as success: both
    // whole-file writers (AIL_file_write, WAV) compare the return against
    // the offered length and refuse a prefix. Reporting `bytes.len` here
    // would let a truncated file read as complete.
    const Hooks = struct {
        fn short(p: []const u8) ?usize {
            return if (std.mem.endsWith(u8, p, "short.bin")) @as(?usize, 2) else null;
        }
    };
    defer fault = null;
    fault = &.{ .truncate_write = Hooks.short };
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.Io.Threaded.global_single_threaded.io();
    const f = try tmp.dir.createFile(io, "short.bin", .{});
    defer f.close(io);
    try testing.expectEqual(@as(usize, 2), try writeAll(io, f, "short.bin", "hello"));
    const back = try tmp.dir.readFileAlloc(io, "short.bin", testing.allocator, .unlimited);
    defer testing.allocator.free(back);
    try testing.expectEqualSlices(u8, "he", back);
}

test "readLength and writeLength without a fault return the length unchanged" {
    defer fault = null;
    try testing.expectEqual(@as(usize, 0), readLength("a.wav", 0));
    try testing.expectEqual(@as(usize, 7), readLength("a.wav", 7));
    try testing.expectEqual(@as(usize, 7), writeLength("a.wav", 7));
}

test "readLength and writeLength clamp to len and honor per-path hooks" {
    const Hooks = struct {
        fn short(p: []const u8) ?usize {
            return if (std.mem.endsWith(u8, p, "short.wav")) @as(?usize, 3) else null;
        }
        fn over(_: []const u8) ?usize {
            return 1_000_000;
        }
        fn none(_: []const u8) ?usize {
            return null;
        }
    };
    defer fault = null;

    // Hook names a shorter length: truncated (the short-write/short-read model).
    fault = &.{ .truncate_read = Hooks.short, .truncate_write = Hooks.short };
    try testing.expectEqual(@as(usize, 3), readLength("clip/short.wav", 10));
    try testing.expectEqual(@as(usize, 3), writeLength("clip/short.wav", 10));
    try testing.expectEqual(@as(usize, 10), readLength("clip/full.wav", 10));
    try testing.expectEqual(@as(usize, 10), writeLength("clip/full.wav", 10));
    // Shorter than the hook's answer: length wins, never grows past the buffer.
    try testing.expectEqual(@as(usize, 2), readLength("clip/short.wav", 2));

    // Hook overshoots: clamped to len, so a schedule cannot promise more
    // bytes than the caller asked for (which would over-read).
    fault = &.{ .truncate_read = Hooks.over, .truncate_write = Hooks.over };
    try testing.expectEqual(@as(usize, 10), readLength("any", 10));
    try testing.expectEqual(@as(usize, 10), writeLength("any", 10));
    try testing.expectEqual(@as(usize, 0), readLength("any", 0));

    // Hooks installed but answering null: unchanged.
    fault = &.{ .truncate_read = Hooks.none, .truncate_write = Hooks.none };
    try testing.expectEqual(@as(usize, 5), readLength("any", 5));
    try testing.expectEqual(@as(usize, 5), writeLength("any", 5));

    // Fault struct present but the relevant hook null: unchanged.
    fault = &.{ .truncate_read = null, .truncate_write = null };
    try testing.expectEqual(@as(usize, 5), readLength("any", 5));
    try testing.expectEqual(@as(usize, 5), writeLength("any", 5));
}

test "pathEql folds separator and case on Windows only" {
    try testing.expect(pathEql("zig-out/bin/mock.asi", "zig-out/bin/mock.asi"));
    if (is_windows) {
        try testing.expect(pathEql("Plugins\\Mock.ASI", "plugins/mock.asi"));
        try testing.expect(pathEql("C:\\Games\\mock.asi", "c:/games/MOCK.ASI"));
        try testing.expect(!pathEql("plugins\\mock.asi", "plugins\\other.asi"));
    } else {
        try testing.expect(!pathEql("Plugins/Mock.asi", "plugins/mock.asi"));
    }
}

test "createFileTruncating refuses a pre-planted symlink and leaves its target intact" {
    // The whole-file write exports create/truncate a name built from level
    // or save strings. A symlink planted at that name (by whatever wrote the
    // level) must not redirect the truncating create onto its target: that
    // is the same confused-deputy write the '..' refusal guards, through
    // the filesystem instead of the spelling. A plain new file still works.
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.Io.Threaded.global_single_threaded.io();
    const victim = try tmp.dir.createFile(io, "victim.txt", .{});
    try victim.writeStreamingAll(io, "precious");
    victim.close(io);
    try tmp.dir.symLink(io, "victim.txt", "planted.wav", .{});
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &dir_buf);
    const dir_path = dir_buf[0..dir_len];
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const planted = try std.fmt.bufPrint(&path_buf, "{s}{c}planted.wav", .{ dir_path, std.fs.path.sep });
    try testing.expectError(error.PathAlreadyExists, createFileTruncating(io, planted));
    const back = try tmp.dir.readFileAlloc(io, "victim.txt", testing.allocator, .unlimited);
    defer testing.allocator.free(back);
    try testing.expectEqualSlices(u8, "precious", back);
    var plain_buf: [std.fs.max_path_bytes]u8 = undefined;
    const plain = try std.fmt.bufPrint(&plain_buf, "{s}{c}plain.wav", .{ dir_path, std.fs.path.sep });
    const f = try createFileTruncating(io, plain);
    f.close(io);
}

test "createFileTruncating truncates an existing regular file" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.Io.Threaded.global_single_threaded.io();
    const seed = try tmp.dir.createFile(io, "save.wav", .{});
    try seed.writeStreamingAll(io, "old-bytes");
    seed.close(io);
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &dir_buf);
    const dir_path = dir_buf[0..dir_len];
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "{s}{c}save.wav", .{ dir_path, std.fs.path.sep });
    const f = try createFileTruncating(io, path);
    try f.writeStreamingAll(io, "new");
    f.close(io);
    const back = try tmp.dir.readFileAlloc(io, "save.wav", testing.allocator, .unlimited);
    defer testing.allocator.free(back);
    try testing.expectEqualSlices(u8, "new", back);
}
