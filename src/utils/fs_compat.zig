//! Portable std.Io file and directory opens, file creation, and whole-file
//! read/write lengths. Native Windows calls cover path handling std.Io lacks.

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

    const WIN32_FIND_DATAW = extern struct {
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

    const invalid_handle_value: HANDLE = @ptrFromInt(std.math.maxInt(usize));

    /// MAX_PATH, the bound on cFileName; its UTF-8 form can need up to three
    /// bytes per unit.
    pub const MAX_PATH: usize = 260;

    // W entry point: a component with characters outside the process ANSI
    // code page is queried as written, not mangled.
    extern "kernel32" fn FindFirstFileW(lpFileName: [*:0]const u16, lpFindFileData: *WIN32_FIND_DATAW) callconv(.winapi) HANDLE;
    extern "kernel32" fn FindClose(hFindFile: HANDLE) callconv(.winapi) i32;
} else struct {};

/// The name as spelled on disk, component by component, or null for a
/// non-Windows target, an empty or oversized name, a wildcard, or a component
/// the directory walk cannot find.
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

/// Whether two caller-recorded paths name the same file on this host. Windows
/// accepts both separators and folds case, so `Plugins\Mock.asi` and
/// `plugins/mock.asi`, or `C:\Games\mock.asi` and `c:/games/MOCK.ASI`, are one
/// file there. The case resolver above rewrites only paths it can stat per
/// component; one through an unresolvable directory keeps the caller's
/// spelling, and an exact compare would treat one module as two. So Windows
/// compares separator- and case-insensitively; elsewhere a path is its bytes
/// (`A.asi` and `a.asi` differ).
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

/// The name to retry `path` under after a failed open, or null when the
/// resolver found nothing (non-Windows target, wildcard, name longer than the
/// buffer) or resolved to the name already tried. `buf` holds the result and
/// must outlive the call.
fn retryPath(path: []const u8, buf: []u8) ?[]const u8 {
    const resolved = maybeResolveCaseInsensitivePath(path, buf) orelse return null;
    if (std.mem.eql(u8, resolved, path)) return null;
    logResolvedPath(path, resolved);
    return resolved;
}

/// Fault injection at the library's file-I/O seam. The engine's opens,
/// creates, deletes, and whole-file reads and writes go through `openFile`,
/// `openDir`, `createFile`, `createFileAbsolute`, `deleteFile`, `readLength`,
/// and `writeAll`, so a simulation replays a schedule installed here to
/// produce a failing open, a short read, or a delete that cannot land. Null in
/// production: one global load per call.
pub const Fault = struct {
    /// Fails the open of `path` with the error returned. Null lets it pass.
    open: ?*const fn (path: []const u8) ?anyerror = null,
    /// Bytes a whole-file read of `path` delivers, fewer than the file holds.
    /// Models an unfinished write, which a real disk cannot produce on demand.
    /// Null for no truncation.
    truncate_read: ?*const fn (path: []const u8) ?usize = null,
    /// Bytes a whole-file write of `path` stores, fewer than offered. The
    /// complement of `truncate_read`: the unwritten tail makes a later read
    /// short too. Null writes the whole buffer.
    truncate_write: ?*const fn (path: []const u8) ?usize = null,
    /// Fails the removal of `path` with the error returned. Models a delete
    /// failing because the image is still mapped or the directory is not
    /// writable, otherwise only seen under load the simulation cannot
    /// reproduce. Null lets the removal pass.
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
fn writeLength(path: []const u8, len: usize) usize {
    const f = fault orelse return len;
    const hook = f.truncate_write orelse return len;
    const want = hook(path) orelse return len;
    return @min(want, len);
}

/// Write `bytes` to `file` in full, or to the length an installed schedule
/// names for `path`. `file` must be positioned at the write offset. Returns
/// the bytes stored, so the caller tells a short write from a complete one as
/// it would from the real call.
pub fn writeAll(io: std.Io, file: std.Io.File, path: []const u8, bytes: []const u8) !usize {
    const len = writeLength(path, bytes.len);
    try file.writeStreamingAll(io, bytes[0..len]);
    // Sync before reporting: `close` is void in Zig 0.17, so a failed flush at
    // close would read as success. The whole-file writers (AIL_file_write, WAV,
    // temp ASI image) report through this return; a sync failure is their
    // durability signal.
    try file.sync(io);
    return len;
}

/// Close `file` and remove `path`, naming the caller in a failed removal so
/// the partial file a whole-file writer leaves behind is traceable. Used by
/// both whole-file write exports after a failed or short write.
pub fn discardPartial(io: std.Io, file: std.Io.File, path: []const u8, caller: []const u8) void {
    file.close(io);
    deleteFile(io, path) catch |del_err| {
        log("{s}: cannot remove partial '{s}' ({any}); it stays on disk\n", .{ caller, path, del_err });
    };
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

/// Name both failures when a case-insensitive retry also fails. Only the
/// retry's error is returned, so otherwise a path that failed AccessDenied and
/// a resolved spelling the OS rejects read as plain absence, and the caller
/// writes "File not found" for a file whose only problem was permission.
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
    // Same case-insensitive retry as the opens: MSS resolves names
    // case-insensitively on Windows, so a game writing "C:\Juegos\x.wav" into a
    // directory spelled "juegos" creates the file, and AIL_file_read of that
    // name must find it. Without this the read succeeds and the identical
    // write fails.
    return std.Io.Dir.cwd().createFile(io, path, flags) catch |err| {
        var resolved_buf: [std.fs.max_path_bytes]u8 = undefined;
        const resolved = retryPath(path, &resolved_buf) orelse return err;
        return std.Io.Dir.cwd().createFile(io, resolved, flags) catch |retry_err| {
            reportRetryFailure(path, err, resolved, retry_err);
            return retry_err;
        };
    };
}

/// Create or truncate `path` for a whole-file write, refusing (instead of
/// following) a final component that is a symlink or any non-regular file.
/// The two whole-file write exports name their file from level/save strings,
/// so a planted link would redirect the truncating create onto its target with
/// the game user's authority: the confused-deputy write `isSafeWritePath`
/// refuses for `..`, via the filesystem instead of the spelling. An existing
/// regular file is truncated (the overwrite-the-save contract); a missing name
/// is created. Refusal is `PathAlreadyExists`, which no caller here
/// distinguishes from other create failures.
///
/// Atomicity: the exclusive create refuses a link and a regular file alike, so
/// an overwrite exclusive-creates a temp, checks the target is regular without
/// following it, then renames over it. The rename replaces the link itself,
/// not its target, so a link swapped in after the check cannot redirect the
/// bytes; replacing it needs only the directory-write authority the caller
/// already has. The reopen must not undo that: it opens without truncating
/// and checks the opened inode against the temp's, truncating only through
/// the verified handle, so a link swapped in between the rename and the
/// reopen is refused before any byte of its target is touched. On Windows
/// the rename also replaces the link, and the no-follow stat reports a
/// reparse point as `sym_link`.
pub fn createFileTruncating(io: std.Io, path: []const u8) !std.Io.File {
    if (fault) |f| if (f.open) |hook| if (hook(path)) |err| return err;
    return createFile(io, path, .{ .exclusive = true }) catch |first_err| createRegularOverwrite(io, path, first_err);
}

/// Whether a stat `kind` proves a regular file. `.unknown` (a filesystem
/// that does not classify its entries) proves nothing, so it is accepted
/// only on Windows, where std.Io reports every entry in an unclassified
/// directory as `.unknown`; on POSIX a plain file stats as `.file`, and an
/// `.unknown` here is a directory, FIFO, or device the check must refuse.
fn isRegularKind(kind: std.Io.File.Kind) bool {
    if (kind == .file) return true;
    if (kind != .unknown) return false;
    return builtin.os.tag == .windows or builtin.os.tag == .uefi;
}

/// The overwrite half of `createFileTruncating`: `path` exists, so only a
/// no-follow stat showing a regular file may be replaced, by renaming an
/// empty exclusive-created neighbour over it (replacing the name, never a
/// link target). Any other create failure (missing directory, permission
/// refusal) is returned unchanged, not masked as an existing file.
fn createRegularOverwrite(io: std.Io, path: []const u8, first_err: anyerror) !std.Io.File {
    if (first_err != error.PathAlreadyExists) return first_err;
    // A symlink, directory, or missing name never reaches the rename.
    const st = std.Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch |e| return e;
    if (!isRegularKind(st.kind)) return error.PathAlreadyExists;
    var tmp_buf: [std.fs.max_path_bytes]u8 = undefined;
    const tmp = std.fmt.bufPrint(&tmp_buf, "{s}.omtmp{d}", .{ path, @intFromPtr(&tmp_buf) }) catch return error.NameTooLong;
    // Close, rename the empty neighbour over path, then open it truncating.
    // The neighbour must exist at rename: deleting it first (to close the
    // handle) would fail every regular-file overwrite at rename (ENOENT on
    // POSIX) after the create reported PathAlreadyExists.
    // Owner-only like every other file this library creates with content:
    // the neighbour is renamed onto `path` and then written, so the
    // destination must not briefly carry the permissive umask default.
    const overwrite_tmp_permissions: std.Io.File.Permissions = if (builtin.os.tag == .windows)
        .default_file
    else
        .fromMode(0o600);
    const tmpf = createFile(io, tmp, .{ .exclusive = true, .permissions = overwrite_tmp_permissions }) catch |e| return e;
    // The temp's inode, to verify the reopened path still names the file the
    // rename put there (same directory, so no device split is possible) and
    // not a link swapped in afterwards. A stat failure refuses the overwrite
    // rather than reopening unverified.
    const tmp_stat = tmpf.stat(io) catch |e| {
        tmpf.close(io);
        return e;
    };
    tmpf.close(io);
    // Delete the neighbour only on error paths after its creation; a
    // successful rename moves it onto `path` and the flag disarms cleanup.
    var renamed = false;
    errdefer if (!renamed) {
        std.Io.Dir.cwd().deleteFile(io, tmp) catch |del_err| {
            log("fs_compat: cannot remove temp neighbour '{s}' after a failed overwrite of '{s}' ({any}); it stays on disk\n", .{ tmp, path, del_err });
        };
    };
    try std.Io.Dir.cwd().rename(tmp, std.Io.Dir.cwd(), path, io);
    renamed = true;
    // Reopen without truncating and verify the inode before truncating
    // through the handle: a truncating open here would follow a link swapped
    // in after the rename onto its target before any check could run.
    const reopened = try createFile(io, path, .{ .truncate = false });
    errdefer reopened.close(io);
    const opened_stat = try reopened.stat(io);
    if (opened_stat.inode != tmp_stat.inode or !isRegularKind(opened_stat.kind)) {
        return error.PathAlreadyExists;
    }
    try reopened.setLength(io, 0);
    return reopened;
}

/// Create `path` by absolute route only. AIL_open_ASI_provider tries the temp
/// directory, then the process directory, so it cannot use `createFile`,
/// whose `isAbsolute` dispatch would silently turn the first attempt into the
/// second. Carries the same `open` fault, so a schedule failing this path
/// fails the attempt that would have created the file.
pub fn createFileAbsolute(io: std.Io, path: []const u8, flags: std.Io.Dir.CreateFileOptions) !std.Io.File {
    if (fault) |f| if (f.open) |hook| if (hook(path)) |err| return err;
    // Same case-insensitive retry as createFile: an exclusive create against a
    // differently-cased spelling of an existing file still reports
    // PathAlreadyExists, so the retry cannot invent a name the caller did not
    // ask for.
    return std.Io.Dir.createFileAbsolute(io, path, flags) catch |err| {
        var resolved_buf: [std.fs.max_path_bytes]u8 = undefined;
        const resolved = retryPath(path, &resolved_buf) orelse return err;
        return std.Io.Dir.createFileAbsolute(io, resolved, flags) catch |retry_err| {
            reportRetryFailure(path, err, resolved, retry_err);
            return retry_err;
        };
    };
}

/// Delete `path` by absolute route if absolute, else by process-directory
/// route, so a temp image written under either root is found. A failing
/// schedule fails both forms, as a real locked image does: the file stays and
/// the caller reports it. Absent a fault, a miss retries under the on-disk
/// spelling like every verb here: names resolve case-insensitively on Windows,
/// so deleting the spelling a game wrote ("C:\\Juegos\\x.wav") must find the
/// file a create under that name made (the write side `createFile`'s retry
/// guarantees).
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
    // A short write must return short, not succeed: both whole-file writers
    // (AIL_file_write, WAV) compare the return to the offered length and
    // refuse a prefix; reporting `bytes.len` would pass a truncated file.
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

    // Hook overshoots: clamped to len, so a schedule cannot promise more bytes
    // than asked for (an over-read).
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

test "isRegularKind accepts only a proven regular file" {
    try testing.expect(isRegularKind(.file));
    try testing.expect(!isRegularKind(.directory));
    try testing.expect(!isRegularKind(.sym_link));
    try testing.expect(!isRegularKind(.block_device));
    // `.unknown` proves nothing: on POSIX it must not pass a regular-file
    // gate (a FIFO or device), while Windows std.Io reports unclassified
    // entries as `.unknown` and the gate cannot do better there.
    if (builtin.os.tag == .windows or builtin.os.tag == .uefi) {
        try testing.expect(isRegularKind(.unknown));
    } else {
        try testing.expect(!isRegularKind(.unknown));
    }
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
    // The whole-file write exports create/truncate a name built from level or
    // save strings. A symlink planted there (by whatever wrote the level) must
    // not redirect the truncating create onto its target (the '..' refusal's
    // confused-deputy write, via the filesystem). A plain new file still works.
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

test "createFileTruncating refuses a link swapped in after the rename" {
    // The overwrite renames its temp over the target, then reopens the name.
    // A link swapped in between must be refused by the inode check before
    // any truncation: the fault hook performs the swap at the reopen, when
    // the rename has already landed.
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.Io.Threaded.global_single_threaded.io();
    const victim = try tmp.dir.createFile(io, "victim.txt", .{});
    try victim.writeStreamingAll(io, "precious");
    victim.close(io);
    const seed = try tmp.dir.createFile(io, "save.wav", .{});
    try seed.writeStreamingAll(io, "old-bytes");
    seed.close(io);
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &dir_buf);
    const dir_path = dir_buf[0..dir_len];
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "{s}{c}save.wav", .{ dir_path, std.fs.path.sep });
    var victim_buf: [std.fs.max_path_bytes]u8 = undefined;
    const victim_path = try std.fmt.bufPrint(&victim_buf, "{s}{c}victim.txt", .{ dir_path, std.fs.path.sep });
    // The hook runs inside createFile before each open. Attempts on path:
    // 1 is the exclusive create (fails: the file exists), 2 is the reopen
    // after the rename, which swaps in a link to the victim first.
    const state = struct {
        var calls: usize = 0;
        var target: []const u8 = "";
        var link_target: []const u8 = "";
        fn hook(p: []const u8) ?anyerror {
            if (!std.mem.eql(u8, p, target)) return null;
            calls += 1;
            if (calls < 2) return null;
            const t_io = std.Io.Threaded.global_single_threaded.io();
            std.Io.Dir.cwd().deleteFile(t_io, target) catch return null;
            std.Io.Dir.cwd().symLink(t_io, link_target, target, .{}) catch return null;
            return null;
        }
    };
    state.target = path;
    state.link_target = victim_path;
    state.calls = 0;
    defer fault = null;
    fault = &.{ .open = state.hook };
    try testing.expectError(error.PathAlreadyExists, createFileTruncating(io, path));
    fault = null;
    const back = try tmp.dir.readFileAlloc(io, "victim.txt", testing.allocator, .unlimited);
    defer testing.allocator.free(back);
    try testing.expectEqualSlices(u8, "precious", back);
}

test "createFileTruncating truncates an existing regular file" {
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
