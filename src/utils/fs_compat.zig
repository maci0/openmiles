//! Portable std.Io file and directory opens, file creation, and whole-file
//! read/write lengths. Native Windows calls cover path handling std.Io lacks.

const std = @import("std");
const builtin = @import("builtin");
const logger = @import("logger.zig");
const textkey = @import("textkey.zig");
const wide = @import("wide.zig");
const name_random = @import("name_random.zig");
const limits = @import("limits.zig");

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
/// compares separator- and case-insensitively. macOS folds case too, though
/// only in its default APFS configuration: this library cannot probe the
/// volume's case sensitivity (no such std.Io query), and a case-sensitive
/// APFS volume would then read two distinct files as one identity here.
/// That errs toward refusing a second load of a same-spelled bank, the
/// direction the identity key already chooses on Windows; a game on a
/// case-sensitive volume that keeps two banks differing only by case
/// loses the second load (it resolves to the first record). A native
/// macOS build is refused in build.zig today, so this shapes the Wine
/// host path and any future native build.
/// Elsewhere a path is its bytes (`A.asi` and `a.asi` differ).
///
/// The case fold is the identity key fold (textkey.zig: full case folding
/// plus NFC), not ASCII bytes: a non-ASCII directory letter folds the same
/// way bank and event names fold, and the NFD and NFC spellings of one
/// directory agree. Separators are unified before folding, on copies, so
/// neither input is mutated. Off Windows and macOS the filesystem is
/// case-sensitive, so case still distinguishes files there, but macOS
/// still spells one filename in NFD while a bank or config may carry NFC:
/// byte equality would load one file twice, so non-folding targets compare
/// after NFC only.
pub fn pathEql(a: []const u8, b: []const u8) bool {
    if (!is_windows and builtin.os.tag != .macos) return textkey.eqlNormalized(a, b);
    // Separators unify in stack scratch: registered providers and banks
    // are path-compared per load call, and the heap pair paid two page
    // allocations per compare. A path past the scratch keeps the owned
    // fold, with the same result.
    const stack_cap: usize = 512;
    if (a.len <= stack_cap and b.len <= stack_cap) {
        var buf_a: [stack_cap]u8 = undefined;
        var buf_b: [stack_cap]u8 = undefined;
        const na = unifiedSeparators(&buf_a, a);
        const nb = unifiedSeparators(&buf_b, b);
        return textkey.eqlFolded(na, nb);
    }
    const alloc = std.heap.page_allocator;
    const na = unifiedSeparatorsAlloc(alloc, a) catch return asciiPathEql(a, b);
    defer alloc.free(na);
    const nb = unifiedSeparatorsAlloc(alloc, b) catch return asciiPathEql(a, b);
    defer alloc.free(nb);
    return textkey.eqlFolded(na, nb);
}

fn unifiedSeparators(dest: []u8, path: []const u8) []const u8 {
    for (path, 0..) |c, i| dest[i] = if (c == '\\') '/' else c;
    return dest[0..path.len];
}

fn unifiedSeparatorsAlloc(alloc: std.mem.Allocator, path: []const u8) ![]u8 {
    const out = try alloc.dupe(u8, path);
    for (out) |*c| {
        if (c.* == '\\') c.* = '/';
    }
    return out;
}

fn asciiPathEql(a: []const u8, b: []const u8) bool {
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

fn stagedName(path: []const u8, buf: []u8) ![]const u8 {
    // The neighbour carries the library's name entropy, like the ASI temp
    // image's: an address-derived suffix was predictable to any local
    // attacker who can pre-create (or symlink) the neighbour and so refuse
    // or redirect the overwrite. Under a simulation the draw is the seeded
    // PRNG, so a replayed run invents the same neighbour.
    var suffix: [8]u8 = undefined;
    try name_random.fillRandomNameBytes(&suffix);
    const hex = std.fmt.bytesToHex(suffix, .lower);
    return std.fmt.bufPrint(buf, "{s}.omstg{s}", .{ path, &hex }) catch error.NameTooLong;
}

const staged_permissions: std.Io.File.Permissions = if (builtin.os.tag == .windows) .default_file else .fromMode(0o600);

/// Write `bytes` whole to `path` through an exclusive staging neighbour in
/// the same directory, renaming over `path` only once every byte is stored
/// and synced. A short or failed write removes the neighbour and leaves any
/// existing `path` untouched, replacing the truncating create the write
/// exports used, which destroyed the previous save before its replacement
/// was known to fit. A symlink final component at `path` is refused before
/// the rename (the rename would replace the link itself, never its target,
/// but a link there is not the file the caller named). The fault seam on
/// writes keys on `path`, not the staging name, so a schedule naming the
/// destination still produces the short write it models. Returns the bytes
/// stored (`bytes.len` on success).
pub fn writeWholeFile(io: std.Io, path: []const u8, bytes: []const u8) !usize {
    if (fault) |f| if (f.open) |hook| if (hook(path)) |err| return err;
    // Refuse a non-regular final component without following it, as the
    // truncating create did. A missing name is fine (the rename creates it).
    if (std.Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false })) |st| {
        if (!limits.isRegularKind(st.kind)) return error.PathAlreadyExists;
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    }
    var tmp_buf: [std.fs.max_path_bytes]u8 = undefined;
    const tmp = try stagedName(path, &tmp_buf);
    const tmpf = try createFile(io, tmp, .{ .exclusive = true, .permissions = staged_permissions });
    const len = writeLength(path, bytes.len);
    tmpf.writeStreamingAll(io, bytes[0..len]) catch |err| {
        tmpf.close(io);
        deleteFile(io, tmp) catch |del_err| {
            log("fs_compat: cannot remove staged neighbour '{s}' after a failed write onto '{s}' ({any}: {any}); it stays on disk\n", .{ tmp, path, err, del_err });
        };
        return err;
    };
    tmpf.sync(io) catch |err| {
        tmpf.close(io);
        deleteFile(io, tmp) catch |del_err| {
            log("fs_compat: cannot remove staged neighbour '{s}' after a failed sync onto '{s}' ({any}: {any}); it stays on disk\n", .{ tmp, path, err, del_err });
        };
        return err;
    };
    tmpf.close(io);
    if (len != bytes.len) {
        deleteFile(io, tmp) catch |del_err| {
            log("fs_compat: cannot remove staged neighbour '{s}' after a short write onto '{s}' ({any}); it stays on disk\n", .{ tmp, path, del_err });
        };
        return error.ShortWrite;
    }
    // Re-check the final component just before the rename: a symlink
    // swapped in while the staging neighbour was written would otherwise
    // be replaced by the rename, defeating the refuse-a-link check above.
    // The window shrinks to the rename itself; rename replaces a link
    // itself, never its target, so the residual is a replaced link entry.
    if (std.Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false })) |st| {
        if (!limits.isRegularKind(st.kind)) {
            deleteFile(io, tmp) catch |del_err| {
                log("fs_compat: cannot remove staged neighbour '{s}' after refusing a link at '{s}' ({any}); it stays on disk\n", .{ tmp, path, del_err });
            };
            return error.PathAlreadyExists;
        }
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => {
            deleteFile(io, tmp) catch |del_err| {
                log("fs_compat: cannot remove staged neighbour '{s}' after a failed stat of '{s}' ({any}); it stays on disk\n", .{ tmp, path, del_err });
            };
            return err;
        },
    }
    // Route an absolute destination through renameAbsolute: joining an
    // absolute sub-path onto the cwd handle is what every other verb here
    // avoids with its Absolute twin, and a rooted Windows spelling under
    // a cwd-relative rename is the case those twins exist for. The
    // staging neighbour shares the destination's directory, so both
    // paths are absolute together or relative together.
    (if (std.fs.path.isAbsolute(path)) std.Io.Dir.renameAbsolute(tmp, path, io) else std.Io.Dir.cwd().rename(tmp, std.Io.Dir.cwd(), path, io)) catch |err| {
        deleteFile(io, tmp) catch |del_err| {
            log("fs_compat: cannot remove staged neighbour '{s}' after a failed rename onto '{s}' ({any}); it stays on disk\n", .{ tmp, path, del_err });
        };
        return err;
    };
    return len;
}

pub fn openFile(io: std.Io, path: []const u8, options: std.Io.Dir.OpenFileOptions) !std.Io.File {
    if (fault) |f| if (f.open) |hook| if (hook(path)) |err| return err;
    const absolute = std.fs.path.isAbsolute(path);
    // Pre-open stat: refuse a FIFO/device/directory by path so opening one
    // cannot block the caller thread (a FIFO open waits for a writer). The
    // post-open stat on the handle still proves the opened object; a
    // stat that fails falls through to the open, whose error reports it.
    if (std.Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = true })) |st| {
        if (!limits.isRegularKind(st.kind)) return error.NotRegularFile;
    } else |_| {}
    const file = (if (absolute) std.Io.Dir.openFileAbsolute(io, path, options) else std.Io.Dir.cwd().openFile(io, path, options)) catch |err| {
        var resolved_buf: [std.fs.max_path_bytes]u8 = undefined;
        const resolved = retryPath(path, &resolved_buf) orelse return err;
        const retry = (if (absolute) std.Io.Dir.openFileAbsolute(io, resolved, options) else std.Io.Dir.cwd().openFile(io, resolved, options)) catch |retry_err| {
            reportRetryFailure(path, err, resolved, retry_err);
            return retry_err;
        };
        if (!limits.isRegularKind((retry.stat(io) catch {
            retry.close(io);
            return error.FileOpenFailed;
        }).kind)) {
            retry.close(io);
            return error.NotRegularFile;
        }
        return retry;
    };
    if (!limits.isRegularKind((file.stat(io) catch {
        file.close(io);
        return error.FileOpenFailed;
    }).kind)) {
        file.close(io);
        return error.NotRegularFile;
    }
    return file;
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
    const absolute = std.fs.path.isAbsolute(path);
    // Same case-insensitive retry as the opens, on either route: MSS
    // resolves names case-insensitively on Windows, so a game writing
    // "C:\Juegos\x.wav" into a directory spelled "juegos" creates the
    // file, and AIL_file_read of that name must find it. Without this the
    // read succeeds and the identical write fails. The absolute route
    // skipped the retry while its relative sibling and createFileAbsolute
    // carried it, so an absolute game path written through this seam
    // failed where the same relative spelling succeeded.
    return (if (absolute) std.Io.Dir.createFileAbsolute(io, path, flags) else std.Io.Dir.cwd().createFile(io, path, flags)) catch |err| {
        var resolved_buf: [std.fs.max_path_bytes]u8 = undefined;
        const resolved = retryPath(path, &resolved_buf) orelse return err;
        return (if (absolute) std.Io.Dir.createFileAbsolute(io, resolved, flags) else std.Io.Dir.cwd().createFile(io, resolved, flags)) catch |retry_err| {
            reportRetryFailure(path, err, resolved, retry_err);
            return retry_err;
        };
    };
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

test "pathEql folds separator and case on Windows only" {
    try testing.expect(pathEql("zig-out/bin/mock.asi", "zig-out/bin/mock.asi"));
    if (is_windows or builtin.os.tag == .macos) {
        // macOS default APFS folds case like Windows (see pathEql); the
        // backslash spellings stay Windows-only (POSIX has one separator),
        // which is why the macOS arm uses forward slashes.
        try testing.expect(pathEql("Plugins/Mock.ASI", "plugins/mock.asi"));
        if (is_windows) {
            try testing.expect(pathEql("Plugins\\Mock.ASI", "plugins/mock.asi"));
            try testing.expect(pathEql("C:\\Games\\mock.asi", "c:/games/MOCK.ASI"));
        }
        try testing.expect(!pathEql("plugins/mock.asi", "plugins/other.asi"));
    } else {
        try testing.expect(!pathEql("Plugins/Mock.asi", "plugins/mock.asi"));
        // Case still distinguishes files here; only the spelling form is
        // folded, so the NFD name macOS stores and the NFC name a bank or
        // config carries are one path, while "CAF\u{c9}" and
        // "caf\u{e9}" stay two.
        try testing.expect(pathEql("cafe\u{301}/mock.asi", "caf\u{e9}/mock.asi"));
        try testing.expect(!pathEql("CAF\u{c9}/mock.asi", "caf\u{e9}/mock.asi"));
        try testing.expect(!pathEql("B\xf6se/mock.asi", "b\xf6se/mock.asi"));
    }
}

test "writeWholeFile refuses a pre-planted symlink and leaves its target intact" {
    // Runs on Windows too: std.Io creates the link there, and the
    // pre-rename stat (follow_symlinks=false) classifies it `.sym_link`,
    // so the refusal portability the symlink gate promises is exercised
    // on the platform where the rename would replace the link entry.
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
    try testing.expectError(error.PathAlreadyExists, writeWholeFile(io, planted, "x"));
    const back = try tmp.dir.readFileAlloc(io, "victim.txt", testing.allocator, .unlimited);
    defer testing.allocator.free(back);
    try testing.expectEqualSlices(u8, "precious", back);
    var plain_buf: [std.fs.max_path_bytes]u8 = undefined;
    const plain = try std.fmt.bufPrint(&plain_buf, "{s}{c}plain.wav", .{ dir_path, std.fs.path.sep });
    try testing.expectEqual(@as(usize, 1), try writeWholeFile(io, plain, "x"));
}

test "writeWholeFile replaces an existing regular file" {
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
    try testing.expectEqual(@as(usize, 3), try writeWholeFile(io, path, "new"));
    const back = try tmp.dir.readFileAlloc(io, "save.wav", testing.allocator, .unlimited);
    defer testing.allocator.free(back);
    try testing.expectEqualSlices(u8, "new", back);
}

test "writeWholeFile leaves the previous file intact on a short write" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.Io.Threaded.global_single_threaded.io();
    const seed = try tmp.dir.createFile(io, "save.bin", .{});
    try seed.writeStreamingAll(io, "old-bytes");
    seed.close(io);
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &dir_buf);
    const dir_path = dir_buf[0..dir_len];
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "{s}{c}save.bin", .{ dir_path, std.fs.path.sep });
    const Hooks = struct {
        fn truncate(p: []const u8) ?usize {
            if (!std.mem.endsWith(u8, p, "save.bin")) return null;
            return 3;
        }
    };
    const f: Fault = .{ .truncate_write = Hooks.truncate };
    fault = &f;
    defer fault = null;
    try testing.expectError(error.ShortWrite, writeWholeFile(io, path, "replacement-bytes"));
    fault = null;
    const back = try tmp.dir.readFileAlloc(io, "save.bin", testing.allocator, .unlimited);
    defer testing.allocator.free(back);
    try testing.expectEqualSlices(u8, "old-bytes", back);
    try testing.expectEqual(@as(usize, 3), try writeWholeFile(io, path, "new"));
    const after = try tmp.dir.readFileAlloc(io, "save.bin", testing.allocator, .unlimited);
    defer testing.allocator.free(after);
    try testing.expectEqualSlices(u8, "new", after);
}

test "openFile refuses a directory and accepts a regular file through a symlink" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.Io.Threaded.global_single_threaded.io();
    const seed = try tmp.dir.createFile(io, "real.wav", .{});
    try seed.writeStreamingAll(io, "RIFFxxxxWAVEfmt ");
    seed.close(io);
    try tmp.dir.createDir(io, "subdir", .default_dir);
    try tmp.dir.symLink(io, "real.wav", "link.wav", .{});
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &dir_buf);
    const dir_path = dir_buf[0..dir_len];
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dirp = try std.fmt.bufPrint(&path_buf, "{s}{c}subdir", .{ dir_path, std.fs.path.sep });
    try testing.expectError(error.NotRegularFile, openFile(io, dirp, .{}));
    var link_buf: [std.fs.max_path_bytes]u8 = undefined;
    const linkp = try std.fmt.bufPrint(&link_buf, "{s}{c}link.wav", .{ dir_path, std.fs.path.sep });
    const f = try openFile(io, linkp, .{});
    defer f.close(io);
    try testing.expectEqual(@as(u64, 16), try f.length(io));
}
