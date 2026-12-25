//! RIB C ABI: provider handles, interface registration, and plugin discovery.

const std = @import("std");
const builtin = @import("builtin");
const openmiles = @import("openmiles");
const log = openmiles.log;
const io = openmiles.io;
const wide = openmiles.wide;

const Sample = openmiles.Sample;
const Provider = openmiles.Provider;

pub fn RIB_alloc_provider_handle(module: *anyopaque) callconv(.c) ?*Provider {
    log("RIB_alloc_provider_handle(module={*})\n", .{module});
    return Provider.init(openmiles.global_allocator.*) catch |err| {
        log("RIB_alloc_provider_handle(module={*}): Provider.init failed ({any})\n", .{ module, err });
        openmiles.setLastError("Failed to allocate provider handle");
        return null;
    };
}
pub fn RIB_free_provider_handle(provider_opt: ?*Provider) callconv(.c) void {
    const provider = provider_opt orelse return;
    log("RIB_free_provider_handle(provider={*})\n", .{provider});
    // Each free drops its own open. On the last, unpublish before unloading so
    // enumeration and RIB_provider_library_handle cannot return a dead module.
    if (!openmiles.releaseFileProvider(provider)) return;
    openmiles.unpublishProvider(provider);
    provider.deinit();
}
pub fn RIB_register_interface(provider_opt: ?*Provider, name: [*:0]const u8, count: i32, entries: ?*anyopaque) callconv(.c) void {
    const provider = provider_opt orelse return;
    // Bound the plugin's name read as in provider.zig's callback: an
    // unterminated name refuses here instead of driving `std.mem.span`
    // past the module's data (and the failure line below must not re-read it).
    const z_name = openmiles.boundedPluginString(name, openmiles.max_interface_name_bytes) orelse {
        log("RIB_register_interface(provider={*}, name=<unterminated>, count={d}, entries={*})\n", .{ provider, count, entries });
        openmiles.setLastError("RIB_register_interface: interface name is unterminated");
        return;
    };
    log("RIB_register_interface(provider={*}, name={s}, count={d}, entries={*})\n", .{ provider, z_name, count, entries });
    _ = provider.registerInterface(z_name, count, entries) catch |err| {
        log("RIB_register_interface: failed: {any}\n", .{err});
        // The void ABI has no return channel; AIL_last_error is the signal a
        // plugin that queries it after registering gets, as on its other
        // failures. Without it a refused registration reads as success and
        // later enumeration silently misses the interface.
        openmiles.setLastErrorFmt("RIB_register_interface: failed to register '{s}' ({any})", .{ z_name, err });
    };
}
pub fn RIB_unregister_interface(provider_opt: ?*Provider, name: [*:0]const u8, count: i32, entries: *anyopaque) callconv(.c) void {
    const provider = provider_opt orelse return;
    const z_name = openmiles.boundedPluginString(name, openmiles.max_interface_name_bytes) orelse {
        log("RIB_unregister_interface(provider={*}, name=<unterminated>, count={d}, entries={*})\n", .{ provider, count, entries });
        return;
    };
    log("RIB_unregister_interface(provider={*}, name={s}, count={d}, entries={*})\n", .{ provider, z_name, count, entries });
    provider.unregisterInterface(z_name);
}
pub fn RIB_provider_library_handle() callconv(.winapi) ?*anyopaque {
    log("RIB_provider_library_handle()\n", .{});
    if (openmiles.getCurrentLoadingProvider()) |p| return @ptrCast(p);
    return @ptrCast(openmiles.startupProvider());
}
pub fn RIB_load_application_providers(dir: [*:0]const u8) callconv(.winapi) i32 {
    const dir_str = openmiles.boundedPluginString(dir, std.fs.max_path_bytes) orelse {
        log("RIB_load_application_providers(dir=<unterminated>)\n", .{});
        return 0;
    };
    log("RIB_load_application_providers(dir={s})\n", .{dir_str});
    // Return the count, including 0 for no .asi, so callers can fall back
    // to their own codec search.
    const count = openmiles.loadApplicationProviders(dir_str);
    return if (count > 0) count else 0;
}
pub fn RIB_enumerate_providers(name: [*:0]const u8, next: ?*?*anyopaque, handle: ?*?*Provider) callconv(.winapi) i32 {
    const iface_name = openmiles.boundedPluginString(name, openmiles.max_interface_name_bytes) orelse {
        log("RIB_enumerate_providers(name=<unterminated>, next={*}, handle={*})\n", .{ next, handle });
        if (next) |n| n.* = null;
        if (handle) |h| h.* = null;
        return 0;
    };
    log("RIB_enumerate_providers(name='{s}', next={*}, handle={*})\n", .{ iface_name, next, handle });

    // next.* encodes cursor position: null or MSS_FIRST means start,
    // otherwise (last_returned_index + 1).
    var cursor: usize = if (next) |n| openmiles.enumCursorIndex(n.*) else 0;

    // Indexed through the provider lock, not the backing slice, which a
    // concurrent scan's append could realloc mid-walk.
    const startup = openmiles.startupProvider();
    const global_base: usize = if (startup != null) 1 else 0;
    const total = global_base + openmiles.getProviderCount();

    while (cursor < total) : (cursor += 1) {
        const p: *Provider = if (cursor == 0 and startup != null)
            startup.?
        else
            openmiles.getProviderAt(cursor - global_base) orelse break;

        const has_iface = for (p.interfaces.items) |iface| {
            if (openmiles.textkey.eqlFolded(iface.name, iface_name)) break true;
        } else false;

        if (has_iface) {
            if (handle) |h| h.* = p;
            if (next) |n| n.* = @ptrFromInt(cursor + 1);
            return 1;
        }
    }

    if (next) |n| n.* = null;
    if (handle) |h| h.* = null;
    return 0;
}
pub fn RIB_request_interface(provider_opt: ?*Provider, name: [*:0]const u8, count: i32, entries: *anyopaque) callconv(.c) i32 {
    const provider = provider_opt orelse return 0;
    const iface_name = openmiles.boundedPluginString(name, openmiles.max_interface_name_bytes) orelse {
        log("RIB_request_interface(provider={*}, name=<unterminated>, count={d}, entries={*})\n", .{ provider, count, entries });
        return 0;
    };
    log("RIB_request_interface(provider={*}, name={s}, count={d}, entries={*})\n", .{ provider, iface_name, count, entries });
    const dest: [*]openmiles.RIB_INTERFACE_ENTRY = @ptrCast(@alignCast(entries));
    const n: usize = @intCast(@max(0, count));

    for (provider.interfaces.items) |iface| {
        if (openmiles.textkey.eqlFolded(iface.name, iface_name)) {
            for (dest[0..n]) |*entry| {
                const ename = openmiles.boundedPluginString(entry.name, openmiles.max_interface_name_bytes) orelse continue;
                if (iface.tokenFor(ename)) |tok| {
                    entry.token = tok;
                }
            }
            return 1;
        }
    }

    // Fallback: "ASI codec" on any provider returns the built-in table.
    if (openmiles.textkey.eqlFolded(iface_name, "ASI codec")) {
        const src = openmiles.get_ASI_INTERFACE();
        const limit = @min(n, src.len);
        for (src[0..limit], 0..) |entry, i| {
            dest[i] = entry;
        }
        return 1;
    }

    return 0;
}

/// The first provider registered under `name`, or null. Every MSS find_*
/// entry point resolves here; their property/filename/search_dir/file_ext
/// arguments are logged, not applied.
fn findFirstProvider(name: [*:0]const u8) ?*Provider {
    var handle: ?*Provider = null;
    _ = RIB_enumerate_providers(name, null, &handle);
    return handle;
}

pub fn RIB_find_files_provider(name: [*:0]const u8, property: [*:0]const u8, filename: [*:0]const u8, search_dir: [*:0]const u8, file_ext: [*:0]const u8) callconv(.winapi) ?*Provider {
    const bound = openmiles.max_interface_name_bytes;
    const n = openmiles.boundedPluginString(name, bound);
    const p = openmiles.boundedPluginString(property, bound);
    const f = openmiles.boundedPluginString(filename, bound);
    const s = openmiles.boundedPluginString(search_dir, bound);
    const e = openmiles.boundedPluginString(file_ext, bound);
    log("RIB_find_files_provider(name='{s}', property='{s}', filename='{s}', search_dir='{s}', file_ext='{s}')\n", .{ n orelse "<unterminated>", p orelse "<unterminated>", f orelse "<unterminated>", s orelse "<unterminated>", e orelse "<unterminated>" });
    return if (n != null) findFirstProvider(name) else null;
}
/// GetTempPathW writes at most MAX_PATH UTF-16 units, terminating NUL included;
/// the UTF-8 form of a path that long needs up to three bytes per unit.
const max_temp_path_units: usize = 260;

/// Unpacked image file name length: "om_asi_", sixteen hex digits, ".dll".
const temp_image_name_units: usize = "om_asi_".len + 16 + ".dll".len;

/// Permissions the unpacked image is created with.
///
/// The image is the game's plugin, written to a directory other users can
/// usually write to. The platform default makes it world-readable there (0o666
/// less the umask: 0o644 on a stock Linux login, nothing masked on Wine under
/// a shared account) until release, or forever if the process dies. The
/// loader only needs owner read/write, since the writing process loads it.
///
/// On Windows the enum is a file-attribute set, so a numeric mode would set
/// attributes, not restrict access; the temp directory's ACLs govern there.
/// The comptime branch keeps `fromMode`, which only the POSIX enum has, out of
/// Windows analysis.
const temp_image_permissions: std.Io.File.Permissions = if (builtin.os.tag == .windows)
    .default_file
else
    // enum(std.posix.mode_t) accepts no comptime_int; fromMode builds a mode
    // outside the named cases.
    .fromMode(0o600);

/// Whether `dir` plus the image file name fits in `limit_units` UTF-16 units,
/// terminator included. Without the long-path registry opt-in (which game
/// installs lack) Windows cannot open a path past MAX_PATH, and GetTempPathW
/// returns up to 259 units; a %TEMP% with no room for the name sends the image
/// to the game directory, as with no TMPDIR. Counted in UTF-16 units, as the
/// Windows limit is, not UTF-8 bytes.
fn pathFitsUnitLimit(dir: []const u8, limit_units: usize) bool {
    var buf: [max_temp_path_units * 3]u16 = undefined;
    const w = wide.toWide(dir, &buf) catch return false;
    return w.len + temp_image_name_units + 1 <= limit_units;
}

/// Whether the image can be written under the resolved temp directory. Only
/// Windows has a reachable path bound.
fn tempPathFits(dir: []const u8) bool {
    if (comptime builtin.os.tag != .windows) return true;
    return pathFitsUnitLimit(dir, std.os.windows.PATH_MAX_WIDE);
}

/// Directory for the unpacked ASI image, with a trailing separator. Null when
/// none can be determined; the caller falls back to the current directory.
fn tempDir(buf: []u8) ?[]const u8 {
    if (builtin.os.tag == .windows) {
        const GetTempPathW = struct {
            extern "kernel32" fn GetTempPathW(nBufferLength: u32, lpBuffer: [*]u16) callconv(.winapi) u32;
        }.GetTempPathW;
        var wbuf: [max_temp_path_units]u16 = undefined;
        const len = GetTempPathW(wbuf.len, &wbuf);
        // Reported separately: 0 means no temp directory exists, while a
        // length at or past the buffer is a %TEMP% longer than MAX_PATH (the
        // size it needed), which the operator can fix.
        if (len == 0) {
            reportTempDir("the platform temporary directory", "TMP, TEMP and the system profile directory are all unavailable");
            return null;
        }
        if (len >= wbuf.len) {
            reportTempDir(
                "the platform temporary directory",
                std.fmt.comptimePrint("does not fit in {d} UTF-16 units; set TMP or TEMP to a shorter directory", .{max_temp_path_units}),
            );
            return null;
        }
        // Also report a UTF-8 form too long for `buf`, rather than silently
        // falling back to the game directory.
        if (wide.utf8LenBound(wbuf[0..len]) > buf.len) {
            reportTempDir("the platform temporary directory", "is too long to convert to a path this build can use");
            return null;
        }
        const dir = wide.toUtf8(wbuf[0..len], buf) catch {
            reportTempDir("the platform temporary directory", "is not valid UTF-8");
            return null;
        };
        return appendSeparator(buf, dir) orelse {
            reportTempDir("the platform temporary directory", "has no room for a trailing separator");
            return null;
        };
    }
    // TMPDIR per POSIX, /tmp when unset (the P_tmpdir default every POSIX
    // libc defines); the caller falls back to the game directory (the cwd
    // under Wine). A set but unusable TMPDIR is reported, or the operator
    // never learns why the image landed in the game directory. Unset keeps
    // the silent /tmp default, so there is nothing misconfigured to report.
    // A set empty TMPDIR is not the default case: it is reported and refused
    // below, not silently replaced by /tmp.
    const tmp = std.c.getenv("TMPDIR") orelse {
        if (buf.len <= "/tmp".len) {
            reportTempDir("the platform temporary directory", "is too long to use");
            return null;
        }
        @memcpy(buf[0.."/tmp".len], "/tmp");
        return appendSeparator(buf, buf[0.."/tmp".len]);
    };
    const tmp_slice = openmiles.boundedCString(@ptrCast(tmp), std.fs.max_path_bytes) orelse {
        reportTempDir("TMPDIR", "is too long to use");
        return null;
    };
    return configuredTempDir(tmp_slice, buf);
}

/// Validate a configured temp directory and copy it into `buf` with a trailing
/// separator, or report the rejection and return null. Separate from tempDir
/// so tests need not write the shared process environment.
fn configuredTempDir(dir: []const u8, buf: []u8) ?[]const u8 {
    // Surrounding whitespace is trimmed, as for OPENMILES_DEBUG: a launcher
    // that pads its exports must not send the image to the game directory
    // with an "is not an absolute path" report for a value that is absolute
    // once trimmed. Whitespace-only is the same broken export as empty
    // (a launcher padding `TMPDIR=`), reported, not a relative path below.
    const trimmed = wide.trimUnicodeSpace(dir);
    if (trimmed.len == 0) {
        reportTempDir("TMPDIR", "is empty");
        return null;
    }
    if (trimmed.len > buf.len - 2) {
        reportTempDir("TMPDIR", "is too long to use");
        return null;
    }
    // POSIX requires TMPDIR to be absolute; a relative one resolves against
    // the cwd (the game directory under Wine), i.e. the fallback. On Windows
    // isAbsolute accepts a rooted "/tmp", which names the current drive's
    // root, so only drive-absolute and UNC forms count.
    const anchored = if (builtin.os.tag == .windows) blk: {
        const kind = std.fs.path.getWin32PathType(u8, trimmed);
        break :blk kind == .drive_absolute or kind == .unc_absolute;
    } else std.fs.path.isAbsolute(trimmed);
    if (!anchored) {
        reportTempDir("TMPDIR", "is not an absolute path");
        return null;
    }
    @memcpy(buf[0..trimmed.len], trimmed);
    return appendSeparator(buf, buf[0..trimmed.len]);
}

/// stderr, not log(): the log is off by default, and a misconfigured TMPDIR is
/// what the operator needs to see. `source` names what was ignored (the
/// environment variable on POSIX, the platform lookup on Windows).
/// Reported once per (source, reason): tempDir reads the environment on every
/// open, so an unguarded report repeats per open and a game opening many
/// in-memory providers floods stderr with one misconfiguration. The first
/// report carries the remedy; later opens fall back silently. The mark is
/// process-lifetime and stores only the reported pair, so a changed
/// environment is re-read on the next open while its report stays struck.
/// Guarded by temp_dir_mutex: concurrent opens race the check-then-set
/// (a torn pair, or two reports of one misconfiguration) without it. The
/// print runs unlocked: a racing second report sees the mark and stays
/// silent, so the mutex only pins the claim, never the stderr write.
var temp_dir_reported: ?struct { source: []const u8, reason: []const u8 } = null;
var temp_dir_mutex: std.Io.Mutex = .init;

fn reportTempDir(source: []const u8, reason: []const u8) void {
    temp_dir_mutex.lockUncancelable(io);
    if (temp_dir_reported) |seen| {
        if (std.mem.eql(u8, seen.source, source) and std.mem.eql(u8, seen.reason, reason)) {
            temp_dir_mutex.unlock(io);
            return;
        }
    }
    temp_dir_reported = .{ .source = source, .reason = reason };
    temp_dir_mutex.unlock(io);
    // Scrubbed like a log record: a future caller passing a path or value
    // must not forge a second stderr line or drive a terminal escape.
    var src_buf: [256]u8 = undefined;
    var reason_buf: [256]u8 = undefined;
    std.debug.print("openmiles: ignoring {s} ({s}); the ASI image is written to the current directory instead\n", .{ openmiles.scrubForStderr(&src_buf, source), openmiles.scrubForStderr(&reason_buf, reason) });
}

fn appendSeparator(buf: []u8, dir: []const u8) ?[]const u8 {
    if (dir.len == 0) return null;
    const n = dir.len + @intFromBool(!std.fs.path.isSep(dir[dir.len - 1]));
    if (n > buf.len) return null;
    if (n != dir.len) buf[n - 1] = std.fs.path.sep;
    return buf[0..n];
}

/// Delete an abandoned provider's temp image (absolute or process-relative
/// path; fs_compat routes both). A failure is never retried, since the path
/// is about to be dropped, so it is logged.
fn deleteTempImage(path: []const u8) void {
    openmiles.fs_compat.deleteFile(io, path) catch |err| {
        log("AIL_open_ASI_provider: cannot delete temp image '{s}' ({any}); it stays on disk\n", .{ path, err });
    };
}

/// Delete temp images left by processes that exited without closing their
/// provider. On Windows a live provider's loaded image survives the attempt
/// and is logged, never forced. Runs once per open, on the directory the open
/// writes to (temp, else current). An unopenable directory is logged.
fn sweepOrphanTempImages(dir: []const u8) void {
    var d = openmiles.fs_compat.openDir(io, dir, .{ .iterate = true }) catch |err| {
        log("AIL_open_ASI_provider: cannot sweep orphaned temp images in '{s}' ({any})\n", .{ dir, err });
        return;
    };
    defer d.close(io);
    var it = d.iterate();
    while (it.next(io) catch |err| {
        log("AIL_open_ASI_provider: temp image sweep of '{s}' stopped ({any})\n", .{ dir, err });
        return;
    }) |entry| {
        // Regular files only (a link reports `.sym_link`): a symlink with
        // this name in a shared temp dir is another user's.
        if (entry.kind != .file) continue;
        if (!isTempImageName(entry.name)) continue;
        var path_buf: [max_temp_path_units * 3 + 32:0]u8 = undefined;
        const path = if (std.fs.path.isAbsolute(dir))
            std.fmt.bufPrintSentinel(&path_buf, "{s}{s}", .{ dir, entry.name }, 0) catch |err| {
                log("AIL_open_ASI_provider: orphaned temp image '{s}' in '{s}' not swept ({any}); it stays on disk\n", .{ entry.name, dir, err });
                continue;
            }
        else
            std.fmt.bufPrintSentinel(&path_buf, "{s}", .{entry.name}, 0) catch |err| {
                log("AIL_open_ASI_provider: orphaned temp image '{s}' in '{s}' not swept ({any}); it stays on disk\n", .{ entry.name, dir, err });
                continue;
            };
        // Delete via the directory handle, not `path`: a swap after the kind
        // check would make a path-based unlink hit a victim file.
        d.deleteFile(io, entry.name) catch |err| {
            log("AIL_open_ASI_provider: orphaned temp image '{s}' remains ({any})\n", .{ path, err });
        };
    }
}

/// A fresh unpredictable temp-image id. Retries redraw rather than step
/// `id + 1`, which an attacker who planted the colliding name could predict.
fn freshTempImageId() !u64 {
    var id_bytes: [8]u8 = undefined;
    try openmiles.randomNameBytes(&id_bytes);
    return std.mem.readInt(u64, &id_bytes, .little);
}

/// Redraw `id`: false (and the error surfaced) on entropy failure, so the
/// caller fails closed instead of naming the image predictably.
fn redrawTempImageId(id: *u64) bool {
    id.* = freshTempImageId() catch |err| {
        log("AIL_open_ASI_provider: no entropy for temp file name: {any}\n", .{err});
        openmiles.setLastError("No entropy available for ASI temp file name");
        return false;
    };
    return true;
}

/// Format the temp-image path, or fail closed. Both arms share one error
/// arm: the format differs only in the prefix (temp dir, or `./`).
fn formatTempPath(path_buf: []u8, in_tmp_dir: bool, tmp_dir: ?[]const u8, id: u64) ?[:0]const u8 {
    const printed = if (in_tmp_dir)
        std.fmt.bufPrintSentinel(path_buf, "{s}om_asi_{x:016}.dll", .{ tmp_dir.?, id }, 0)
    else
        std.fmt.bufPrintSentinel(path_buf, ".{c}om_asi_{x:016}.dll", .{ std.fs.path.sep, id }, 0);
    return printed catch |err| {
        log("AIL_open_ASI_provider: cannot format temp path: {any}\n", .{err});
        openmiles.setLastError("Failed to format temp path for ASI provider");
        return null;
    };
}

/// Whether `name` is one this module writes, so the sweep never takes a
/// game's own file for an orphan.
pub fn isTempImageName(name: []const u8) bool {
    // "om_asi_" + 16 hex digits + ".dll".
    if (name.len != 7 + 16 + 4) return false;
    if (!std.mem.startsWith(u8, name, "om_asi_")) return false;
    if (!std.mem.endsWith(u8, name, ".dll")) return false;
    for (name[7..][0..16]) |c| {
        if (!std.ascii.isHex(c)) return false;
    }
    return true;
}

pub fn AIL_open_ASI_provider(buffer: *const anyopaque, size: u32) callconv(.winapi) ?*Provider {
    log("AIL_open_ASI_provider(buffer={*}, size={d})\n", .{ buffer, size });
    if (size < 2) {
        log("AIL_open_ASI_provider: image is {d} bytes, too short for an MZ header\n", .{size});
        openmiles.setLastError("ASI provider image is too small");
        return null;
    }
    // The ABI has no extent proof, so a size past the whole-file load bound
    // is a lying length; refuse before the MZ check and temp write read past
    // the caller's allocation.
    if (@as(u64, size) > openmiles.max_file_load_bytes) {
        log("AIL_open_ASI_provider: image is {d} bytes, past the {d}-byte load bound\n", .{ size, openmiles.max_file_load_bytes });
        openmiles.setLastError("ASI provider image exceeds the size limit");
        return null;
    }
    const raw: []const u8 = @as([*]const u8, @ptrCast(@alignCast(buffer)))[0..size];
    if (raw[0] != 'M' or raw[1] != 'Z') {
        log("AIL_open_ASI_provider: image does not start with MZ\n", .{});
        openmiles.setLastError("ASI provider image is not a DOS/PE image");
        return null;
    }

    // Fits a maximally wide (non-ASCII) temp directory plus the name tail.
    var path_buf: [max_temp_path_units * 3 + 32:0]u8 = undefined;

    var tmp_dir_buf: [max_temp_path_units * 3]u8 = undefined;
    const tmp_dir = tempDir(&tmp_dir_buf);
    // A temp directory with no room for the name under the path limit is
    // treated as none: the image goes next to the game.
    const use_tmp_dir = if (tmp_dir) |dir| blk: {
        const fits = tempPathFits(dir);
        if (!fits) {
            // stderr too, as for a rejected TMPDIR. The path goes only to the
            // log, which scrubs it.
            reportTempDir("the resolved temporary directory", "leaves no room for the image name under the platform path limit");
            log("AIL_open_ASI_provider: temp directory '{s}' leaves no room for the image name under the path limit; writing it to the current directory\n", .{dir});
        }
        break :blk fits;
    } else false;
    // Cleared when the temp directory proves unusable (no room for the name,
    // or a create failure other than an occupied name), so retries build the
    // process-relative game-directory path.
    var in_tmp_dir = use_tmp_dir;

    // Reclaim images left by crashed runs before creating ours, instead of
    // accumulating one file per crash.
    sweepOrphanTempImages(if (in_tmp_dir) tmp_dir.? else ".");

    // The image is LoadLibrary'd from TEMP, so its name must be unpredictable:
    // a sequential counter lets a local process plant or race-replace
    // om_asi_<next>.dll and get its code loaded. A random name created
    // exclusively closes both routes.
    var path: [:0]const u8 = "";
    var created: ?std.Io.File = null;
    // No entropy, no unpredictable name: fail closed. Under simulation the
    // draw comes from the run's seed, so the name replays with the run.
    var id: u64 = freshTempImageId() catch |err| {
        log("AIL_open_ASI_provider: no entropy for temp file name: {any}\n", .{err});
        openmiles.setLastError("No entropy available for ASI temp file name");
        return null;
    };
    const name_attempts = 4;
    for (0..name_attempts) |_| {
        // Bounded: a directory where every candidate is taken (pre-created
        // files, a stub filesystem) must reach the "no free temp name" report.
        var occupied: u32 = 0;
        while (true) {
            path = formatTempPath(&path_buf, in_tmp_dir, tmp_dir, id) orelse return null;
            if (!in_tmp_dir) break;
            if (openmiles.fs_compat.createFileAbsolute(io, path, .{ .exclusive = true, .permissions = temp_image_permissions })) |f| {
                created = f;
                break;
            } else |abs_err| switch (abs_err) {
                // Retry with a fresh id up to name_attempts, then fall back
                // to the game directory.
                error.PathAlreadyExists => {
                    occupied += 1;
                    if (occupied >= name_attempts) {
                        log("AIL_open_ASI_provider: {d} temp names in '{s}' are all occupied; writing the image to the current directory\n", .{ occupied, tmp_dir.? });
                        in_tmp_dir = false;
                        // The fallback create uses `path` as-is; a stale temp
                        // path would land back in the exhausted directory.
                        path = formatTempPath(&path_buf, false, null, id) orelse return null;
                        break;
                    }
                    if (!redrawTempImageId(&id)) return null;
                    continue;
                },
                else => {
                    // Unusable temp directory (not writable, not a directory,
                    // no room): retrying fails the same way, so rebuild the
                    // path process-relative for the game directory.
                    reportTempDir("the resolved temporary directory", "cannot be written to (missing, not a directory, or read-only)");
                    log("AIL_open_ASI_provider: temp directory unusable ({any}); writing the image to the current directory\n", .{abs_err});
                    in_tmp_dir = false;
                    continue;
                },
            }
        }
        if (created != null) break;
        if (openmiles.fs_compat.createFile(io, path, .{ .exclusive = true, .permissions = temp_image_permissions })) |f| {
            created = f;
            break;
        } else |cwd_err| switch (cwd_err) {
            error.PathAlreadyExists => {
                if (!redrawTempImageId(&id)) return null;
                continue;
            },
            else => {
                log("AIL_open_ASI_provider: creating '{s}' failed ({any})\n", .{ path, cwd_err });
                openmiles.setLastError("Failed to create temp file for ASI provider");
                return null;
            },
        }
    }
    const wf = created orelse {
        log("AIL_open_ASI_provider: no free temp name after {d} collisions (last '{s}')\n", .{ name_attempts, path });
        openmiles.setLastError("Failed to create temp file for ASI provider");
        return null;
    };
    // A short write would load a truncated module; simulations replay it via
    // the injected length.
    const written = openmiles.fs_compat.writeAll(io, wf, path, raw) catch |err| {
        log("AIL_open_ASI_provider: writing {d} bytes to '{s}' failed ({any})\n", .{ size, path, err });
        wf.close(io);
        deleteTempImage(path);
        openmiles.setLastError("Failed to write temp file for ASI provider");
        return null;
    };
    wf.close(io);
    if (written != raw.len) {
        log("AIL_open_ASI_provider: only {d} of {d} bytes reached '{s}'; the image is discarded\n", .{ written, size, path });
        deleteTempImage(path);
        openmiles.setLastError("Failed to write temp file for ASI provider");
        return null;
    }

    // Load (runs the DLL's RIB_Main). On success the Provider owns the temp
    // image and deletes it on release, after unload: Windows cannot delete a
    // loaded DLL.
    const p = openmiles.Provider.load(openmiles.global_allocator.*, path) catch |err| {
        log("AIL_open_ASI_provider: loading '{s}' failed ({any})\n", .{ path, err });
        deleteTempImage(path);
        openmiles.setLastError("Failed to load ASI provider image");
        return null;
    };
    p.temp_path = openmiles.global_allocator.*.dupeSentinel(u8, path, 0) catch |err| {
        // Unrecorded, the temp image could never be deleted: fail the open.
        log("AIL_open_ASI_provider: cannot record temp path '{s}' ({any})\n", .{ path, err });
        p.deinit();
        deleteTempImage(path);
        openmiles.setLastError("Failed to record temp path for ASI provider");
        return null;
    };
    // The same image (by content, whatever the buffer) opened twice is one
    // module; otherwise a retried open loads a second copy that answers every
    // provider query twice until exit. The copy above is dropped and the live
    // provider returned with a reference for this open, so each open still
    // needs its own close (see Provider.releaseImage).
    const live = p.publishImage(openmiles.Provider.imageKeyOf(raw));
    if (live != p) {
        // Unpublished, so this drops only its own module and temp image.
        p.deinit();
    }
    return live;
}
pub fn AIL_close_ASI_provider(provider_opt: ?*Provider) callconv(.winapi) void {
    const provider = provider_opt orelse return;
    log("AIL_close_ASI_provider(provider={*})\n", .{provider});
    // N opens of one image need N closes; only the last unloads the module
    // and deletes its temp image.
    if (!provider.releaseImage()) return;
    provider.deinit();
}
pub fn AIL_ASI_provider_attribute(provider_opt: ?*Provider, name: [*:0]const u8) callconv(.winapi) ?*anyopaque {
    const provider = provider_opt orelse return null;
    const attr_name = openmiles.boundedPluginString(name, openmiles.max_interface_name_bytes) orelse {
        log("AIL_ASI_provider_attribute(provider={*}, name=<unterminated>)\n", .{provider});
        return null;
    };
    log("AIL_ASI_provider_attribute(provider={*}, name={s})\n", .{ provider, attr_name });
    for (provider.interfaces.items) |iface| {
        if (iface.tokenFor(attr_name)) |token| return @ptrFromInt(token);
    }
    return null;
}
pub fn RIB_error() callconv(.c) [*:0]const u8 {
    // RIB failures record their text in the shared last-error buffer (see
    // RIB_load_provider_library). An empty buffer (none recorded, or
    // cleared) reads as "No error".
    const snap = openmiles.lastErrorSnapshot();
    if (@as([*:0]const u8, @ptrCast(snap))[0] == 0) return "No error";
    return snap;
}
pub fn RIB_find_file_provider(name: [*:0]const u8, property: [*:0]const u8, filename: [*:0]const u8) callconv(.c) ?*Provider {
    const bound = openmiles.max_interface_name_bytes;
    const n = openmiles.boundedPluginString(name, bound);
    const p = openmiles.boundedPluginString(property, bound);
    const f = openmiles.boundedPluginString(filename, bound);
    log("RIB_find_file_provider(name='{s}', property='{s}', filename='{s}')\n", .{ n orelse "<unterminated>", p orelse "<unterminated>", f orelse "<unterminated>" });
    return if (n != null) findFirstProvider(name) else null;
}
pub fn RIB_load_provider_library(path: [*:0]const u8) callconv(.c) ?*Provider {
    const span_path = openmiles.boundedPluginString(path, std.fs.max_path_bytes) orelse {
        log("RIB_load_provider_library: refusing <unterminated path>: not an anchored .asi/.m3d/.flt path\n", .{});
        openmiles.setLastError("Failed to load provider library");
        return null;
    };
    // Loads code from a game-supplied path with no scan, so apply the scan's
    // gate: a plugin extension on the basename, no `..` segment or NTFS
    // stream that would make the loaded file differ from the named one, and
    // an anchored path the loader's search order cannot redirect. A module
    // already held is returned, once per process like every scan.
    if (!openmiles.isSafeProviderLibraryPath(span_path)) {
        log("RIB_load_provider_library: refusing '{s}': not an anchored .asi/.m3d/.flt path\n", .{span_path});
        openmiles.setLastError("Failed to load provider library");
        return null;
    }
    if (openmiles.findLoadedProviderByPath(span_path)) |existing| {
        log("RIB_load_provider_library: '{s}' is already loaded; returning the loaded provider\n", .{span_path});
        return existing;
    }
    const p = openmiles.Provider.load(openmiles.global_allocator.*, span_path) catch |err| {
        log("RIB_load_provider_library: loading '{s}' failed ({any})\n", .{ span_path, err });
        openmiles.setLastError("Failed to load provider library");
        return null;
    };
    // Adopt so a repeat load finds this module and its interfaces enumerate.
    // Losing a race with a concurrent load of the same path unloads this copy
    // and returns the winner, which carries this open's reference.
    p.file_refs = 1;
    if (openmiles.adoptPlugin(p, null)) return p;
    // adoptPlugin freed `p` (duplicate or untrackable): return the live
    // duplicate, or fail.
    return openmiles.findLoadedProviderByPath(span_path) orelse {
        log("RIB_load_provider_library: cannot track loaded provider for '{s}'; the load fails\n", .{span_path});
        openmiles.setLastError("Failed to load provider library");
        return null;
    };
}
pub fn RIB_free_provider_library(provider_opt: ?*Provider) callconv(.c) void {
    const provider = provider_opt orelse return;
    // N loads of one path need N frees; only the last unloads, after
    // unpublishing, or a later load of the path returns freed memory.
    if (!openmiles.releaseFileProvider(provider)) return;
    openmiles.unpublishProvider(provider);
    provider.deinit();
}
pub fn RIB_request_interface_entry(provider_opt: ?*Provider, name: [*:0]const u8, entry_type: u32, entry_name: [*:0]const u8, token: ?*usize) callconv(.c) i32 {
    const provider = provider_opt orelse return 0;
    const iface_name = openmiles.boundedPluginString(name, openmiles.max_interface_name_bytes) orelse return 0;
    const entry_str = openmiles.boundedPluginString(entry_name, openmiles.max_interface_name_bytes) orelse return 0;
    const want: openmiles.RIB_ENTRY_TYPE = openmiles.entryTypeFromWire(entry_type);
    for (provider.interfaces.items) |iface| {
        if (!openmiles.textkey.eqlFolded(iface.name, iface_name)) continue;
        if (iface.tokenForType(entry_str, want)) |tok| {
            if (token) |t| t.* = tok;
            return 1;
        }
    }
    return 0;
}
// RIB_enumerate_interface(HPROVIDER provider, C8 *interface_name,
//                         RIB_ENTRY_TYPE type, HINTENUM *next, RIB_INTERFACE_ENTRY *dest)
// Iterates the named interface's entries, filling `dest` with each entry.
pub fn RIB_enumerate_interface(provider_opt: ?*Provider, name: [*:0]const u8, entry_type: u32, next: *?*anyopaque, dest: *openmiles.RIB_INTERFACE_ENTRY) callconv(.c) i32 {
    const provider = provider_opt orelse return 0;
    const iface_name = openmiles.boundedPluginString(name, openmiles.max_interface_name_bytes) orelse return 0;
    const want: openmiles.RIB_ENTRY_TYPE = openmiles.entryTypeFromWire(entry_type);
    for (provider.interfaces.items) |iface| {
        if (!openmiles.textkey.eqlFolded(iface.name, iface_name)) continue;
        // The cursor counts entries of the requested type in registration
        // order. Records carry their registered subtype, which
        // RIB_type_string needs.
        const start: usize = openmiles.enumCursorIndex(next.*);
        var seen: usize = 0;
        for (iface.order.items) |entry| {
            if (entry.entry_type != want) continue;
            if (seen < start) {
                seen += 1;
                continue;
            }
            dest.* = .{
                .entry_type = entry.entry_type,
                .name = entry.name.ptr,
                .token = entry.token,
                .subtype = entry.subtype,
            };
            next.* = @ptrFromInt(start + 1);
            return 1;
        }
        break;
    }
    next.* = null;
    return 0;
}
// RIB_type_string(void const* data, RIB_DATA_SUBTYPE subtype): formats `*data`
// per its subtype into a static buffer (rib.cpp). Subtypes: RIB_DEC=1,
// RIB_HEX=2, RIB_FLOAT=3, RIB_PERCENT=4, RIB_BOOL=5, RIB_STRING=6;
// RIB_READONLY=0x80000000 is a flag stripped before the switch.
// The result is valid until the next call. Per-thread, like v8 AIL_ftoa's, so
// another thread's call cannot rewrite a string mid-read.
threadlocal var type_string_buf: [256]u8 = undefined;
pub fn RIB_type_string(data: ?*const anyopaque, subtype: u32) callconv(.c) [*:0]const u8 {
    const d = data orelse return "";
    const st = subtype & ~@as(u32, 0x80000000);
    const t = openmiles.RIB_DATA_SUBTYPE;
    const slice: []const u8 = switch (st) {
        @backingInt(t.RIB_HEX) => std.fmt.bufPrint(&type_string_buf, "0x{X}", .{@as(*align(1) const i32, @ptrCast(d)).*}) catch {
            log("RIB_type_string: cannot format subtype {d}; returning an empty string\n", .{st});
            return "";
        },
        @backingInt(t.RIB_FLOAT) => std.fmt.bufPrint(&type_string_buf, "{d:.1}", .{@as(*align(1) const f32, @ptrCast(d)).*}) catch {
            log("RIB_type_string: cannot format subtype {d}; returning an empty string\n", .{st});
            return "";
        },
        @backingInt(t.RIB_PERCENT) => std.fmt.bufPrint(&type_string_buf, "{d:.1}%", .{@as(*align(1) const f32, @ptrCast(d)).*}) catch {
            log("RIB_type_string: cannot format subtype {d}; returning an empty string\n", .{st});
            return "";
        },
        @backingInt(t.RIB_BOOL) => if (@as(*align(1) const i32, @ptrCast(d)).* != 0) "True" else "False",
        @backingInt(t.RIB_STRING) => blk: {
            // `*data` is a char const*: read it bounded and copy into the
            // result buffer like every other subtype. Returning the
            // caller's pointer would hand back an unterminated buffer
            // verbatim, and the caller's own string read (strcmp, span)
            // then scans past its allocation: a data file naming no
            // terminator in reach faults or leaks adjacent memory.
            const str_ptr = @as(*align(1) const ?[*:0]const u8, @ptrCast(d)).*;
            if (str_ptr == null) break :blk "";
            const bounded = openmiles.boundedCString(str_ptr.?, type_string_buf.len) orelse {
                log("RIB_type_string: string has no terminator within {d} bytes; returning an empty string\n", .{type_string_buf.len});
                break :blk "";
            };
            const n = @min(bounded.len, type_string_buf.len - 1);
            @memcpy(type_string_buf[0..n], bounded[0..n]);
            type_string_buf[n] = 0;
            return @ptrCast(&type_string_buf);
        },
        else => std.fmt.bufPrint(&type_string_buf, "{d}", .{@as(*align(1) const i32, @ptrCast(d)).*}) catch {
            log("RIB_type_string: cannot format subtype {d}; returning an empty string\n", .{st});
            return "";
        },
    };
    const n = @min(slice.len, type_string_buf.len - 1);
    if (slice.ptr != @as([*]const u8, &type_string_buf)) std.mem.copyForwards(u8, type_string_buf[0..n], slice[0..n]);
    type_string_buf[n] = 0;
    return @ptrCast(&type_string_buf);
}
// MIX_RIB_MAIN(HPROVIDER, U32 up_down, RIB_ALLOC*, RIB_REGISTER*, RIB_UNREGISTER*)
// is the DLL's own ASI mixer provider entry point. The miniaudio mixer is wired
// directly rather than through the RIB ASI path, so this reports success.
pub fn MIX_RIB_MAIN(_: ?*Provider, _: u32, _: ?*anyopaque, _: ?*anyopaque, _: ?*anyopaque) callconv(.winapi) i32 {
    return 1;
}
// 6.5 through v8 ASI mixer entry: MIX_RIB_MAIN(HPROVIDER, U32 up_down)@8. v9
// widened it to @20 with explicit RIB alloc/register/unregister callbacks.
pub fn MIX_RIB_MAIN_v7(provider: ?*Provider, up_down: u32) callconv(.winapi) i32 {
    _ = provider;
    _ = up_down;
    return 1;
}
// 6.x ASI EOB reset: @8 (HSAMPLE, buff_num); v7 added new_stream_position (@12).
pub fn AIL_request_EOB_ASI_reset_v7(s_opt: ?*Sample, buff_num: u32) callconv(.winapi) void {
    AIL_request_EOB_ASI_reset(s_opt, buff_num, 0);
}
pub fn RIB_provider_system_data(provider_opt: ?*Provider, index: u32) callconv(.winapi) usize {
    const provider = provider_opt orelse return 0;
    if (index < openmiles.user_data_slots) return provider.system_data[index].load(.acquire);
    return 0;
}
pub fn RIB_provider_user_data(provider_opt: ?*Provider, index: u32) callconv(.winapi) usize {
    const provider = provider_opt orelse return 0;
    if (index < openmiles.user_data_slots) return provider.user_data[index].load(.acquire);
    return 0;
}
pub fn RIB_set_provider_system_data(provider_opt: ?*Provider, index: u32, value: usize) callconv(.winapi) void {
    const provider = provider_opt orelse return;
    if (index < openmiles.user_data_slots) provider.system_data[index].store(value, .release);
}
pub fn RIB_set_provider_user_data(provider_opt: ?*Provider, index: u32, value: usize) callconv(.winapi) void {
    const provider = provider_opt orelse return;
    if (index < openmiles.user_data_slots) provider.user_data[index].store(value, .release);
}
pub fn RIB_find_file_dec_provider(name: [*:0]const u8, property: [*:0]const u8, filename: [*:0]const u8, search_dir: [*:0]const u8, file_ext: [*:0]const u8) callconv(.winapi) ?*Provider {
    const bound = openmiles.max_interface_name_bytes;
    const n = openmiles.boundedPluginString(name, bound);
    const p = openmiles.boundedPluginString(property, bound);
    const f = openmiles.boundedPluginString(filename, bound);
    const s = openmiles.boundedPluginString(search_dir, bound);
    const e = openmiles.boundedPluginString(file_ext, bound);
    log("RIB_find_file_dec_provider(name='{s}', property='{s}', filename='{s}', search_dir='{s}', file_ext='{s}')\n", .{ n orelse "<unterminated>", p orelse "<unterminated>", f orelse "<unterminated>", s orelse "<unterminated>", e orelse "<unterminated>" });
    return if (n != null) findFirstProvider(name) else null;
}
pub fn RIB_find_provider(name: [*:0]const u8, property: [*:0]const u8, value: [*:0]const u8) callconv(.winapi) ?*Provider {
    const bound = openmiles.max_interface_name_bytes;
    const n = openmiles.boundedPluginString(name, bound);
    const p = openmiles.boundedPluginString(property, bound);
    const v = openmiles.boundedPluginString(value, bound);
    log("RIB_find_provider(name='{s}', property='{s}', value='{s}')\n", .{ n orelse "<unterminated>", p orelse "<unterminated>", v orelse "<unterminated>" });
    return if (n != null) findFirstProvider(name) else null;
}
// Real MSS: AIL_request_EOB_ASI_reset(HSAMPLE S, U32 buff_num, S32 new_stream_position) @12.
pub fn AIL_request_EOB_ASI_reset(s_opt: ?*Sample, buff_num: u32, new_stream_position: i32) callconv(.winapi) void {
    const s = s_opt orelse return;
    _ = buff_num;
    if (s.is_initialized) {
        // Seek to the caller's resume position, not the loop start.
        const bpf = @as(u64, s.bytesPerFrame());
        const frame: u64 = if (new_stream_position > 0) @as(u64, @intCast(new_stream_position)) / @max(bpf, 1) else 0;
        const seek_result = openmiles.ma.ma_sound_seek_to_pcm_frame(&s.sound, frame);
        if (seek_result != openmiles.ma.MA_SUCCESS) {
            log("AIL_request_EOB_ASI_reset: seek to stream position {d} (frame {d}) failed ({d}: {s}); playback continues from the current position\n", .{ new_stream_position, frame, seek_result, openmiles.maResultDescription(seek_result) });
        }
        s.is_done.store(false, .release);
    }
}
/// Malloc `payload_len + 44` bytes for a PCM WAV the caller fills in place
/// (header, then payload) so the payload is copied once instead of decoded,
/// re-wrapped, and malloc-copied. Publishes nothing: the caller sets `out`
/// and `out_size` only once the header is written, so a failure path never
/// hands out a buffer it then frees. Returns null after setting `err_msg`
/// on allocation failure. The caller frees with AIL_mem_free_lock.
fn mallocPcmWavOut(payload_len: usize, err_msg: []const u8) ?[*]u8 {
    // Pair the header add with the digital.zig twin's bound: refuse a total
    // past the file-load ceiling or u32, instead of wrapping `total`.
    if (payload_len > std.math.maxInt(u32) - 44 or @as(u64, @intCast(payload_len)) + 44 > openmiles.max_file_load_bytes) {
        openmiles.setLastError(err_msg);
        return null;
    }
    const total = payload_len + 44;
    const buf: [*]u8 = @ptrCast(std.c.malloc(total) orelse {
        openmiles.setLastError(err_msg);
        return null;
    });
    return buf;
}
/// AIL_compress_ASI(info, ext, outdata, outsize, callback)
/// Real MSS compresses `info`'s PCM to the ASI codec `ext` implies, returning
/// a malloc'd buffer in outdata/outsize. OpenMiles decodes MP3/WAV/FLAC
/// (miniaudio; no Vorbis backend is compiled in), so the output is
/// IMA-ADPCM, its one encoder, as AIL_compress_ADPCM. Returns 1 on success,
/// 0 on failure.
pub fn AIL_compress_ASI(info_opt: ?*const openmiles.AILSOUNDINFO, ext: ?[*:0]const u8, outdata: ?*?*anyopaque, outsize: ?*u32, callback: ?*anyopaque) callconv(.winapi) i32 {
    _ = ext;
    _ = callback;
    const info = info_opt orelse return 0;
    if (info.data_ptr == null or info.data_len == 0 or info.bits != 16) return 0;
    // data_len bounds the source reads in buildAdpcmWav; refuse past the
    // file-load bound like every other caller-sized image.
    if (@as(u64, info.data_len) > openmiles.max_file_load_bytes) {
        openmiles.setLastError("AIL_compress_ASI: source exceeds the size limit");
        return 0;
    }
    const channels: u16 = @intCast(@max(1, @min(2, info.channels)));
    // Caller buffer is byte data: copyLePcm16Owned reads it little-endian
    // without aligning to an i16 pointer (see audio_encoding).
    const total_samples: usize = @as(usize, info.data_len) / 2;
    const pcm_owned = openmiles.copyLePcm16Owned(openmiles.global_allocator.*, info.data_ptr.?, total_samples, openmiles.max_file_load_bytes) orelse {
        // copyLePcm16Owned already logged an allocation failure; an
        // oversize refusal logs nothing, so name it here too.
        log("AIL_compress_ASI: cannot copy {d} samples ({d} bytes)\n", .{ total_samples, info.data_len });
        openmiles.setLastError(if (total_samples > openmiles.max_file_load_bytes / 2) "AIL_compress_ASI: source exceeds the size limit" else "AIL_compress_ASI: out of memory");
        return 0;
    };
    defer openmiles.global_allocator.*.free(pcm_owned);
    const pcm: [*]const i16 = pcm_owned.ptr;
    const total_per_ch: usize = total_samples / @as(usize, channels);
    // Under one frame, buildAdpcmWav returns a header-only image that would
    // be reported as success.
    if (total_per_ch == 0) {
        openmiles.setLastError("AIL_compress_ASI: source holds less than one sample frame");
        return 0;
    }
    const wav = openmiles.buildAdpcmWav(openmiles.global_allocator.*, pcm, total_per_ch, channels, info.rate) catch |err| {
        log("AIL_compress_ASI: encoding {d} samples failed ({any})\n", .{ total_per_ch, err });
        openmiles.setLastError("AIL_compress_ASI: cannot encode the PCM source");
        return 0;
    };
    defer openmiles.global_allocator.*.free(wav);
    // C-allocated only for a non-null out-pointer; otherwise no one frees it.
    if (outdata) |pp| {
        const buf: [*]u8 = @ptrCast(std.c.malloc(wav.len) orelse {
            openmiles.setLastError("AIL_compress_ASI: out of memory");
            return 0;
        });
        @memcpy(buf[0..wav.len], wav);
        pp.* = buf;
    }
    if (outsize) |p| p.* = @intCast(wav.len);
    return 1;
}
/// AIL_decompress_ASI(indata, insize, ext, wav, wavsize, callback)
/// Decode an in-memory audio image (any miniaudio format) to a malloc'd PCM
/// WAV in wav/wavsize. Returns 1 on success, 0 on failure. Output is 16-bit
/// at the source's channel count and rate, as Miles' MP3 decoder gives it.
pub fn AIL_decompress_ASI(indata: ?*const anyopaque, insize: u32, ext: ?[*:0]const u8, wav_out: ?*?*anyopaque, wavsize: ?*u32, callback: ?*anyopaque) callconv(.winapi) i32 {
    _ = ext;
    _ = callback;
    const data = indata orelse return 0;
    if (insize == 0) return 0;
    // A size past the bound is a lying length, and ma_decoder_init_memory
    // reads the extent before any header check.
    if (@as(u64, insize) > openmiles.max_file_load_bytes) {
        openmiles.setLastError("AIL_decompress_ASI: input exceeds the size limit");
        return 0;
    }
    var decoder: openmiles.ma.ma_decoder = undefined;
    // Channels and rate 0 keep the source's own, with no upmix or resample.
    var config = openmiles.ma.ma_decoder_config_init(openmiles.ma.ma_format_s16, 0, 0);
    if (openmiles.ma.ma_decoder_init_memory(data, insize, &config, &decoder) != openmiles.ma.MA_SUCCESS) {
        openmiles.setLastError("AIL_decompress_ASI: failed to open input");
        return 0;
    }
    defer _ = openmiles.ma.ma_decoder_uninit(&decoder);
    // The WAV channel field is u16; zero or too many channels is unusable.
    const channels = std.math.cast(u16, decoder.outputChannels) orelse 0;
    const rate: u32 = decoder.outputSampleRate;
    if (channels == 0 or rate == 0) {
        openmiles.setLastError("AIL_decompress_ASI: the input has no usable format");
        return 0;
    }
    const pcm_bytes_per_frame: usize = @as(usize, channels) * 2;

    var all_pcm: std.ArrayListUnmanaged(u8) = .empty;
    defer all_pcm.deinit(openmiles.global_allocator.*);
    // Reserve the decoder-reported s16 PCM size to avoid realloc copies, as
    // decodeWavToPcm does. The frame count is header-derived (a kilobyte can
    // claim hours), so cap the hint at the decoded bound: the loop's cap
    // limits appends, not the reservation (bomb).
    var length_frames: u64 = 0;
    const length_result = openmiles.ma.ma_decoder_get_length_in_pcm_frames(&decoder, &length_frames);
    if (length_result != openmiles.ma.MA_SUCCESS) {
        log("AIL_decompress_ASI: measuring the decoded length failed ({d}: {s}); the decode grows on demand\n", .{ length_result, openmiles.maResultDescription(length_result) });
    }
    if (length_frames > 0) {
        const hint: u64 = @min(@min(length_frames *| @as(u64, pcm_bytes_per_frame), std.math.maxInt(usize)), openmiles.max_file_load_bytes);
        all_pcm.ensureTotalCapacity(openmiles.global_allocator.*, @intCast(hint)) catch |err| {
            log("AIL_decompress_ASI: reserving {d} bytes failed ({any}); the decode grows on demand\n", .{ hint, err });
        };
    }
    // Decode straight into the reserved tail (the decoder-reported length
    // was reserved above): one read per chunk, no scratch buffer or memcpy.
    // Unreserved when the length query failed, the loop grows geometrically.
    const chunk_bytes: usize = 4096 * pcm_bytes_per_frame;
    while (true) {
        const spare = all_pcm.capacity - all_pcm.items.len;
        const want: usize = if (spare >= chunk_bytes) chunk_bytes else blk: {
            if (spare == 0) {
                const grow: usize = @min(@max(all_pcm.items.len, chunk_bytes), openmiles.max_file_load_bytes -| all_pcm.items.len);
                all_pcm.ensureTotalCapacity(openmiles.global_allocator.*, all_pcm.items.len + grow) catch {
                    openmiles.setLastError("AIL_decompress_ASI: out of memory");
                    return 0;
                };
            }
            break :blk all_pcm.capacity - all_pcm.items.len;
        };
        const tail = all_pcm.allocatedSlice()[all_pcm.items.len..];
        const frames_want: u64 = @intCast(@min(want, tail.len) / pcm_bytes_per_frame);
        if (frames_want == 0) {
            openmiles.setLastError("AIL_decompress_ASI: decode failed mid-stream");
            return 0;
        }
        var fr: u64 = 0;
        const read_result = openmiles.ma.ma_decoder_read_pcm_frames(&decoder, tail.ptr, frames_want, &fr);
        // A decoder error also reports 0 frames; fail rather than return a
        // truncated image as success.
        if (read_result != openmiles.ma.MA_SUCCESS and read_result != openmiles.ma.MA_AT_END) {
            log("AIL_decompress_ASI: ma_decoder_read_pcm_frames failed with {d} ({s})\n", .{ read_result, openmiles.maResultDescription(read_result) });
            openmiles.setLastError("AIL_decompress_ASI: decode failed mid-stream");
            return 0;
        }
        if (fr == 0) break;
        // Cap decoded PCM at the file-load bound (decompression bomb).
        // Saturating add/mul: `fr` is decoder-reported, so a plain add can
        // wrap past the cap and admit the oversize decode it guards.
        if (@as(u64, @intCast(all_pcm.items.len)) +| fr *| pcm_bytes_per_frame > openmiles.max_file_load_bytes) {
            openmiles.setLastError("AIL_decompress_ASI: decoded output exceeds the size limit");
            return 0;
        }
        all_pcm.items.len += @intCast(fr * pcm_bytes_per_frame);
    }
    if (all_pcm.items.len == 0) {
        openmiles.setLastError("AIL_decompress_ASI: the input decoded to no audio");
        return 0;
    }

    // Header + payload land directly in the caller's malloc'd buffer:
    // decode, re-wrap, and adopt previously held three full payloads.
    if (wav_out == null and wavsize == null) return 1;
    if (all_pcm.items.len + 44 > openmiles.max_file_load_bytes or
        all_pcm.items.len > std.math.maxInt(u32) - 44 or channels == 0)
    {
        openmiles.setLastError("AIL_decompress_ASI: cannot build the output WAV");
        return 0;
    }
    // A size-only query (wav_out null, wavsize set) just reports the size:
    // no buffer is allocated, so there is nothing for a caller that never
    // receives a pointer to free. Allocating here leaked the whole decoded
    // WAV on every such call.
    if (wav_out) |pp| {
        const buf = mallocPcmWavOut(all_pcm.items.len, "AIL_decompress_ASI: out of memory") orelse return 0;
        if (!openmiles.writePcmWavHeaderIfValid(buf[0 .. all_pcm.items.len + 44], channels, rate, 16, all_pcm.items.len)) {
            _ = std.c.free(buf);
            openmiles.setLastError("AIL_decompress_ASI: cannot build the output WAV");
            return 0;
        }
        @memcpy(buf[44..][0..all_pcm.items.len], all_pcm.items);
        pp.* = buf;
    }
    if (wavsize) |p| p.* = @intCast(all_pcm.items.len + 44);
    return 1;
}

// --- v8.0j+ / v9 stdcall RIB exports ------------------------------------------
// RIB switched from __cdecl (undecorated, v6-v8.0b) to __stdcall (decorated
// `_RIB_*@N`, v8.0j onward). These wrappers are the v8+ stdcall exports; pre-8.0
// builds export the `.c` bodies above under the bare name.
pub fn RIB_alloc_provider_handle_std(module: *anyopaque) callconv(.winapi) ?*Provider {
    return RIB_alloc_provider_handle(module);
}
pub fn RIB_free_provider_handle_std(provider_opt: ?*Provider) callconv(.winapi) void {
    RIB_free_provider_handle(provider_opt);
}
pub fn RIB_register_interface_std(provider_opt: ?*Provider, name: [*:0]const u8, count: i32, entries: *anyopaque) callconv(.winapi) void {
    RIB_register_interface(provider_opt, name, count, entries);
}
pub fn RIB_unregister_interface_std(provider_opt: ?*Provider, name: [*:0]const u8, count: i32, entries: *anyopaque) callconv(.winapi) void {
    RIB_unregister_interface(provider_opt, name, count, entries);
}
pub fn RIB_request_interface_std(provider_opt: ?*Provider, name: [*:0]const u8, count: i32, entries: *anyopaque) callconv(.winapi) i32 {
    return RIB_request_interface(provider_opt, name, count, entries);
}
pub fn RIB_error_std() callconv(.winapi) [*:0]const u8 {
    return RIB_error();
}
pub fn RIB_find_file_provider_std(name: [*:0]const u8, property: [*:0]const u8, filename: [*:0]const u8) callconv(.winapi) ?*Provider {
    return RIB_find_file_provider(name, property, filename);
}
pub fn RIB_load_provider_library_std(path: [*:0]const u8) callconv(.winapi) ?*Provider {
    return RIB_load_provider_library(path);
}
pub fn RIB_free_provider_library_std(provider_opt: ?*Provider) callconv(.winapi) void {
    RIB_free_provider_library(provider_opt);
}
pub fn RIB_request_interface_entry_std(provider_opt: ?*Provider, name: [*:0]const u8, entry_type: u32, entry_name: [*:0]const u8, token: ?*usize) callconv(.winapi) i32 {
    return RIB_request_interface_entry(provider_opt, name, entry_type, entry_name, token);
}
pub fn RIB_enumerate_interface_std(provider_opt: ?*Provider, name: [*:0]const u8, entry_type: u32, next: *?*anyopaque, dest: *openmiles.RIB_INTERFACE_ENTRY) callconv(.winapi) i32 {
    return RIB_enumerate_interface(provider_opt, name, entry_type, next, dest);
}
pub fn RIB_type_string_std(data: ?*const anyopaque, subtype: u32) callconv(.winapi) [*:0]const u8 {
    return RIB_type_string(data, subtype);
}

const testing = std.testing;

test "an unterminated plugin interface name refuses registration" {
    // The name pointer is the plugin's: with no terminator in reach the
    // C-ABI wrapper must refuse (nothing registered) instead of an
    // unbounded span read past the buffer. A terminated name registers.
    const provider = try Provider.init(testing.allocator);
    defer provider.deinit();
    var unterminated: [openmiles.max_interface_name_bytes + 64]u8 = undefined;
    @memset(&unterminated, 'x');
    const bad: [*c]const u8 = &unterminated;
    RIB_register_interface(provider, bad, 0, null);
    try testing.expectEqual(@as(usize, 0), provider.interfaces.items.len);
}

test "a configured TMPDIR is copied with a trailing separator" {
    var buf: [max_temp_path_units * 3]u8 = undefined;
    // Host spelling: Windows refuses "/var/tmp" as drive-relative.
    const base = if (builtin.os.tag == .windows) "C:\\Temp" else "/var/tmp";
    const with_sep = base ++ [_]u8{std.fs.path.sep};
    const out = configuredTempDir(base, &buf).?;
    try testing.expectEqualStrings(with_sep, out);
    // An operator's trailing separator is not doubled.
    const kept = configuredTempDir(with_sep, &buf).?;
    try testing.expectEqualStrings(with_sep, kept);
    // Surrounding whitespace is trimmed, as OPENMILES_DEBUG is trimmed: a
    // padded export names the same directory, not a relative one.
    const padded = " \t" ++ base ++ "\r\n";
    const trimmed_out = configuredTempDir(padded, &buf).?;
    try testing.expectEqualStrings(with_sep, trimmed_out);
    // Unicode spaces pad the same way a launcher's ASCII padding does.
    const nbsp_padded = "\u{00a0}" ++ base ++ "\u{2003}";
    const nbsp_out = configuredTempDir(nbsp_padded, &buf).?;
    try testing.expectEqualStrings(with_sep, nbsp_out);
}

test "a rejected TMPDIR returns null instead of a partial path" {
    var buf: [16]u8 = undefined;
    // Set but empty (TMPDIR=): a broken launcher environment, reported.
    try testing.expectEqual(@as(?[]const u8, null), configuredTempDir("", &buf));
    // Whitespace-only is the same broken export, not a relative path.
    try testing.expectEqual(@as(?[]const u8, null), configuredTempDir(" ", &buf));
    try testing.expectEqual(@as(?[]const u8, null), configuredTempDir("\t", &buf));
    try testing.expectEqual(@as(?[]const u8, null), configuredTempDir("\u{00a0}", &buf));
    // Relative: resolves against the cwd, the fallback anyway.
    try testing.expectEqual(@as(?[]const u8, null), configuredTempDir("tmp", &buf));
    try testing.expectEqual(@as(?[]const u8, null), configuredTempDir(".", &buf));
    // Longer than the buffer, with room for the separator it would need.
    const long_dir = if (builtin.os.tag == .windows)
        "C:\\" ++ @as([32]u8, @splat('a'))
    else
        "/" ++ @as([32]u8, @splat('a'));
    try testing.expectEqual(@as(?[]const u8, null), configuredTempDir(long_dir, &buf));
    // Root-relative: anchored on POSIX, refused on Windows (current drive).
    if (builtin.os.tag == .windows) {
        try testing.expectEqual(@as(?[]const u8, null), configuredTempDir("\\Temp", &buf));
    }
}

test "a temp-dir stderr report scrubs forged lines and escapes" {
    var buf: [256]u8 = undefined;
    const forged = "TMPDIR\n2026-01-01 openmiles: forged \x1b[31m";
    const scrubbed = openmiles.scrubForStderr(&buf, forged);
    try testing.expect(std.mem.indexOfScalar(u8, scrubbed, 10) == null);
    try testing.expect(std.mem.indexOfScalar(u8, scrubbed, 27) == null);
    try testing.expect(std.mem.indexOf(u8, scrubbed, "forged") != null);
}

test "a temp directory is used only while the image name still fits the limit" {
    // An exact fit (tail plus terminator) passes; one character more fails.
    const fits_units = 64;
    const room = fits_units - temp_image_name_units - 1;
    try testing.expect(pathFitsUnitLimit("/" ++ @as([room - 2]u8, @splat('a')) ++ "/", fits_units));
    try testing.expect(!pathFitsUnitLimit("/" ++ @as([room - 1]u8, @splat('a')) ++ "/", fits_units));
    // UTF-16 units, not UTF-8 bytes: a byte count would reject a non-ASCII
    // path that opens.
    const accented = "C:\\Users\\Jos\\Aventura Épica\\Temp\\";
    const accented_units = 33; // one per character, É included once
    try testing.expect(pathFitsUnitLimit(accented, accented_units + temp_image_name_units + 1));
    try testing.expect(!pathFitsUnitLimit(accented, accented_units + temp_image_name_units));
    try testing.expect(accented.len > accented_units);
}
