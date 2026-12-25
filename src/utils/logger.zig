//! Debug log: capped on-disk file plus console, driven by OPENMILES_DEBUG/LOG_PATH.

const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const wide = @import("wide.zig");
const limits = @import("limits.zig");

const io: std.Io = std.Io.Threaded.global_single_threaded.io();

// Cap on the on-disk debug log. The file opens append-only (truncate = false),
// so a long-running or repeatedly-loaded host would otherwise grow
// openmiles.log without limit (multi-GB files seen in the field). At the cap
// (and at max_debug_stream_units for the debug stream) console output
// continues but nothing more reaches disk or the debug stream.
// OPENMILES_DEBUG controls enabling; this only caps the file size.
const max_log_bytes: u64 = 64 * 1024 * 1024; // 64 MiB

// Cap on the Windows OutputDebugString sink, in wide units. The file sink
// stops at max_log_bytes, but the debug stream previously ran uncapped:
// a hostile asset name logged per record could grow every attached
// debugger's buffer without limit. At the cap the stream goes silent;
// file/console continue.
const max_debug_stream_units: u64 = max_log_bytes;

/// Log file when OPENMILES_LOG_PATH is unset; relative, so it lands in the
/// current directory.
const default_log_name = "openmiles.log";
/// Process-lifetime path buffer size. Accepted paths are strictly shorter.
const max_log_path_bytes = 1024;

// Fixed prefix width ("2026-09-28T08:27:37.123Z ") keeps timestamps aligned
// for sorting records and extracting time windows from a 64 MiB log.
const stamp_bytes = 25;

// One formatted record, sized for a long path plus context. An oversized
// record is not dropped silently: see the overflow marker in log().
const max_log_message_bytes = 1024;

// The whole record: stamp, message, and slack for the overflow marker's
// format string. Also the wide sink buffer, sized for the marker too, so a
// dropped record still reaches OutputDebugString instead of failing the
// conversion and vanishing.
const max_log_record_bytes = max_log_message_bytes + stamp_bytes + 128 + 1;

// A record's body budget after the stamp. The configuration line renders into
// a buffer of this size, not max_log_record_bytes: it is copied behind the
// stamp, so a whole-record-length line would write past the record's end. A line
// over budget is dropped (writeConfigLine returns an empty slice), as an
// oversized message is.
const max_log_body_bytes = max_log_record_bytes - stamp_bytes;

var log_file: ?std.Io.File = null;
var log_offset: u64 = 0;
/// Wide units sent to the Windows debug stream so far this init; emit()
/// advances it under `mutex` and stops the stream at
/// max_debug_stream_units. Reset by deinit.
var debug_stream_offset: u64 = 0;
// Staged file writes, flushed when full or at deinit. emit() runs on game
// and audio threads (hundreds of call sites, diagnostics from the render path
// included); a synchronous writePositionalAll per record put a disk wait
// on those threads. Records are still formatted and sanitized on the
// caller, so only the write moves off the per-record path; the flush the
// operator reads afterwards goes through deinit, which drains the stage.
// The stage is bounded and held under `mutex`, so a full stage writes
// exactly as before.
const log_stage_bytes = 8192;
var log_stage: [log_stage_bytes]u8 = undefined;
var log_stage_len: usize = 0;
// The spill holds records emit() stages past a full stage, so no emit
// caller (audio thread included) writes to disk: the stage fills twice,
// the spill (bounded, counted once) takes the rest, and a full spill
// drops. Flushed in order at deinit. Sizing: two records near the
// 1 KiB message cap plus a stageful of small records.
const log_spill_bytes = 4 * log_stage_bytes + 4 * max_log_record_bytes;
var log_spill: [log_spill_bytes]u8 = undefined;
var log_spill_len: usize = 0;
var log_spill_dropped_reported: std.atomic.Value(bool) = .init(false);
var initialized = false;
var config_logged = false;
var config_echoed = false;
// Both are written by init()/applyDebugEnvValue under `mutex` and read by
// log() on any thread, so access is atomic: a record formatted while a load
// installs the setting must see a whole value, not a torn byte. The path below
// has the same issue in a longer buffer, so it is read only under the lock.
var debug_enabled = false;
var debug_from_env = false;
// The environment asked for a log path (valid or rejected with a report), so
// the resolved configuration is owed on stderr even with OPENMILES_DEBUG unset.
var log_path_from_env = false;
var debug_source: []const u8 = "the build default";

/// Whether logging is on before the environment is read. The build flag alone
/// is not the default: only a Debug build logs without an export, so a
/// ReleaseFast build naming the flag would claim a default it never applies.
const build_default_debug: bool = builtin.mode == .debug and build_options.log_by_default;
var log_path_buf: [max_log_path_bytes]u8 = undefined;
var log_path_len: usize = default_log_name.len;
var write_error_reported: std.atomic.Value(bool) = .init(false);
var emit_dropped_reported: std.atomic.Value(bool) = .init(false);
var wide_error_reported: std.atomic.Value(bool) = .init(false);
var mutex: std.Io.Mutex = .init;

// W (UTF-16) entry points, not A: env var values and log text are not
// confined to the process ANSI code page.
extern "kernel32" fn GetEnvironmentVariableW(lpName: [*:0]const u16, lpBuffer: [*]u16, nSize: u32) callconv(.winapi) u32;
extern "kernel32" fn GetLastError() callconv(.winapi) u32;
extern "kernel32" fn OutputDebugStringW(lpOutputString: [*:0]const u16) callconv(.winapi) void;

const error_envvar_not_found: u32 = 203;

// OPENMILES_DEBUG values, case-insensitive. Anything else is a
// misconfiguration reported on stderr, not a silent request to disable.
const debug_on_values = [_][]const u8{ "1", "true", "yes", "on" };
const debug_off_values = [_][]const u8{ "0", "false", "no", "off" };

/// Longest rejected value echoed on stderr. Longer ones get only "not one of
/// the documented values": a 4 KiB echo of the operator's own export says
/// nothing a one-line reason does not.
const max_echoed_debug_value: usize = 64;

fn parseDebugFlag(value: []const u8) ?bool {
    // Empty is "set to empty", not "off": `OPENMILES_DEBUG=` is a broken
    // launcher environment, and reading it as off hides that. Surrounding
    // whitespace is trimmed: `OPENMILES_DEBUG=" 1 "` from a launcher that
    // quotes or pads its exports is the documented value, not a typo.
    const trimmed = wide.trimUnicodeSpace(value);
    if (trimmed.len == 0) return null;
    for (debug_on_values) |v| if (std.ascii.eqlIgnoreCase(trimmed, v)) return true;
    for (debug_off_values) |v| if (std.ascii.eqlIgnoreCase(trimmed, v)) return false;
    return null;
}

/// What one GetEnvironmentVariableW return means. Unset and set-to-empty both
/// return 0; only the last error separates them (an existing empty variable
/// leaves it as it was, ERROR_SUCCESS). A value too big for the buffer returns
/// a length at or past the buffer size; ignoring that reads a truncated string
/// as the setting.
const EnvRead = enum { unset, empty, value, too_long };

fn classifyEnvRead(len: u32, buf_len: u32, not_found: bool) EnvRead {
    if (len == 0) return if (not_found) .unset else .empty;
    if (len >= buf_len) return .too_long;
    return .value;
}

fn logPath() []const u8 {
    return log_path_buf[0..log_path_len];
}

fn setDefaultLogPath() void {
    @memcpy(log_path_buf[0..default_log_name.len], default_log_name);
    log_path_len = default_log_name.len;
}

/// The configuration before the environment is read: the build decides, and no
/// echo is owed yet. Sets every resolved field, so nothing left from a previous
/// init describes the starting run.
fn applyBuildDefaults() void {
    @atomicStore(bool, &debug_enabled, build_default_debug, .release);
    debug_source = "the build default";
    debug_from_env = false;
    log_path_from_env = false;
    setDefaultLogPath();
}

/// Whether `value` names a DOS/Windows device or a POSIX device node the log
/// must not open: the final component's stem is CON/PRN/AUX/NUL/CLOCK$/
/// COM1-9/LPT1-9 (case-insensitive, trailing dot/space stripped as Windows
/// strips them, stem ending at the first '.' or ':' so an NTFS stream
/// spelling "CON:stream" is the device, not a file), or the path is exactly
/// a well-known device node
/// (/dev/null, /dev/zero, /dev/full, /dev/stdout, /dev/stderr, /dev/stdin,
/// /dev/tty, /dev/console, /dev/ptmx, /dev/random, /dev/urandom, a
/// /dev/ttyN terminal, or under /dev/pts/ or /dev/fd/). Checked lexically,
/// before any stat: `openLog` re-verifies a regular file by inode, but a
/// device node stats as its kind and a FIFO as a pipe, both refused there
/// only after an open that can block. A bare `null.log` is a regular file
/// name, not the device, so only the exact node and stem forms refuse.
fn isDeviceLogPath(value: []const u8) bool {
    if (std.mem.startsWith(u8, value, "/dev/")) {
        const node = value[5..];
        if (std.mem.startsWith(u8, node, "pts/") or std.mem.startsWith(u8, node, "fd/")) return true;
        if (node.len == 0 or std.mem.indexOfAny(u8, node, "/\\") != null) {
            if (std.mem.eql(u8, node, "pts") or std.mem.eql(u8, node, "fd")) return true;
        } else {
            const named = [_][]const u8{ "null", "zero", "full", "stdout", "stderr", "stdin", "tty", "console", "ptmx", "random", "urandom" };
            for (named) |n| {
                if (std.mem.eql(u8, node, n)) return true;
            }
            if (node.len > 3 and std.ascii.startsWithIgnoreCase(node, "tty")) {
                var all_digits = true;
                for (node[3..]) |c| {
                    if (c < '0' or c > '9') all_digits = false;
                }
                if (all_digits) return true;
            }
        }
    }
    const base = if (std.mem.lastIndexOfAny(u8, value, "/\\")) |sep| value[sep + 1 ..] else value;
    if (base.len == 0) return false;
    var stem_end = std.mem.indexOfAny(u8, base, ".:") orelse base.len;
    while (stem_end > 0 and (base[stem_end - 1] == ' ' or base[stem_end - 1] == '.')) stem_end -= 1;
    const stem = base[0..stem_end];
    const fixed = [_][]const u8{ "CON", "PRN", "AUX", "NUL", "CLOCK$" };
    for (fixed) |d| {
        if (std.ascii.eqlIgnoreCase(stem, d)) return true;
    }
    if (stem.len != 4) return false;
    if (!std.ascii.startsWithIgnoreCase(stem, "COM") and !std.ascii.startsWithIgnoreCase(stem, "LPT")) return false;
    return stem[3] >= '1' and stem[3] <= '9';
}

/// Install `value` as the log path, or keep the default and say why. Empty
/// and oversized values are misconfiguration, not a request to write nowhere.
/// A value resolving to a device or pipe (CON, NUL, /dev/null, a FIFO) is
/// refused too: logging appends to it without following a link check that
/// cannot tell a device sink from its node, silently discarding the only
/// trace a failure leaves and, for a FIFO, blocking the caller thread on the
/// open. The path still names where the operator asked to log, so a device
/// refusal, unlike empty/oversized, is reported with the scrubbed path.
fn applyLogPath(value: []const u8) void {
    log_path_from_env = true;
    // Whitespace-only is the same broken export as empty (a launcher padding
    // `OPENMILES_LOG_PATH=`), not a file named " ": the DEBUG sibling trims
    // and refuses it, and a spaces-only name would create that file instead
    // of reporting the misconfiguration. Surrounding padding is trimmed
    // before use, as for OPENMILES_DEBUG and TMPDIR: a padded
    // `OPENMILES_LOG_PATH=" /tmp/om.log "` from a launcher that quotes or
    // pads its exports names `/tmp/om.log`, not a file with those spaces,
    // and must not slip past the device check trimmed-only.
    const trimmed = wide.trimUnicodeSpace(value);
    if (trimmed.len == 0) {
        std.debug.print(
            "openmiles: ignoring OPENMILES_LOG_PATH (empty); using {s} in the current directory\n",
            .{default_log_name},
        );
        setDefaultLogPath();
        return;
    }
    if (trimmed.len < max_log_path_bytes and isDeviceLogPath(trimmed)) {
        var buf: [max_log_path_bytes]u8 = undefined;
        std.debug.print(
            "openmiles: ignoring OPENMILES_LOG_PATH='{s}': names a device, not a regular file; using {s} in the current directory\n",
            .{ scrubbedCopy(&buf, value), default_log_name },
        );
        setDefaultLogPath();
        return;
    }
    if (trimmed.len >= max_log_path_bytes) {
        std.debug.print(
            "openmiles: ignoring OPENMILES_LOG_PATH (too long); using {s} in the current directory\n",
            .{default_log_name},
        );
        setDefaultLogPath();
        return;
    }
    @memcpy(log_path_buf[0..trimmed.len], trimmed);
    log_path_len = trimmed.len;
}

/// Copy `text` into `dest` scrubbed like a log record (control, bidi, and
/// zero-width characters neutralized to '.'), returning the bytes written.
/// For `AIL_last_error`/`AIL_file_error` strings, which name paths a caller
/// (or a level string) supplied and a log or UI may render verbatim. The
/// cut backs off a split multi-byte sequence: a lead byte at the end names
/// no character and would print as invalid UTF-8.
pub fn scrubErrorCopy(dest: []u8, text: []const u8) []const u8 {
    const n = @min(text.len, dest.len);
    @memcpy(dest[0..n], text[0..n]);
    var cut = dest[0..sanitizeText(dest[0..n])];
    if (cut.len > 0) {
        var start = cut.len - 1;
        while (start > 0 and (cut[start] & 0xC0) == 0x80) : (start -= 1) {}
        if (std.unicode.utf8ByteSequenceLength(cut[start]) catch 1 > cut.len - start) {
            cut = cut[0..start];
        }
    }
    return cut;
}

/// Copy `text` into `buf` scrubbed like a log record, returning the slice to
/// print. Copy first: scrubbing in place would corrupt the caller's bytes.
const scrubbedCopy = scrubErrorCopy;

/// A log is owner-only (0600, not the umask default), like the temp ASI
/// image: it records paths a game named, another local user's information
/// on a shared host. An existing file is tightened to the same mode on its
/// opened handle (never by path, so a swapped link cannot retarget the
/// chmod): a pre-existing 0644 log must not stay world-readable just
/// because it predates this build.
const log_file_permissions: std.Io.File.Permissions = if (builtin.os.tag == .windows)
    .default_file
else
    .fromMode(0o600);

/// Open `path` for appending. `exclusive` is the missing-name create that
/// refuses a link planted after the caller's stat; non-exclusive opens the
/// already-checked regular file (openLog re-verifies its inode).
fn openLogFile(path: []const u8, exclusive: bool) !std.Io.File {
    const opts: std.Io.Dir.CreateFileOptions = .{ .truncate = false, .exclusive = exclusive, .permissions = log_file_permissions };
    if (std.fs.path.isAbsolute(path)) return std.Io.Dir.createFileAbsolute(io, path, opts);
    return std.Io.Dir.cwd().createFile(io, path, opts);
}

fn openLog(path: []const u8) ?std.Io.File {
    // The log path can name a shared directory (the default is the process
    // cwd). A pre-planted symlink or non-regular file there would receive the
    // log's appends (arbitrary-file append as the game user), so refuse any
    // existing non-regular file, checked without following links, and
    // re-check the opened handle. The re-check compares inodes, not only
    // kinds: a link swapped in between the stat and the open still reports
    // its target's kind (regular), so only the inode tells the handle apart
    // from the file that was checked. Failure leaves the process
    // console-only, never appending elsewhere.
    var checked_inode: ?std.Io.File.INode = null;
    if (std.Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false })) |st| {
        if (!limits.isRegularKind(st.kind)) {
            var buf: [max_log_path_bytes]u8 = undefined;
            std.debug.print("openmiles: refusing to append to '{s}': not a regular file\n", .{scrubbedCopy(&buf, path)});
            return null;
        }
        checked_inode = st.inode;
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => {
            var buf: [max_log_path_bytes]u8 = undefined;
            std.debug.print("openmiles: cannot stat '{s}' for appending: {t}\n", .{ scrubbedCopy(&buf, path), err });
            return null;
        },
    }
    // A missing name is exclusive-created (a link planted since the stat
    // refuses instead of being followed); an existing regular file is
    // opened without truncating and kept only when its inode is the checked
    // one. openLogFile owns the absolute/relative dispatch for both opens.
    const opened = openLogFile(path, checked_inode == null);
    const file = opened catch |err| {
        var buf: [max_log_path_bytes]u8 = undefined;
        std.debug.print("openmiles: cannot open '{s}' for appending: {t}\n", .{ scrubbedCopy(&buf, path), err });
        return null;
    };
    if (file.stat(io)) |st| {
        if (!limits.isRegularKind(st.kind) or
            (checked_inode != null and st.inode != checked_inode.?))
        {
            var buf: [max_log_path_bytes]u8 = undefined;
            std.debug.print("openmiles: refusing to append to '{s}': not a regular file\n", .{scrubbedCopy(&buf, path)});
            file.close(io);
            return null;
        }
    } else |err| {
        var buf: [max_log_path_bytes]u8 = undefined;
        std.debug.print("openmiles: cannot stat opened '{s}' for appending ({t}); console only\n", .{ scrubbedCopy(&buf, path), err });
        file.close(io);
        return null;
    }
    // Tighten a pre-existing file on the verified handle (POSIX only; the
    // Windows ACL default is already owner-scoped). A failure leaves the
    // append open: refusing to log would hide the diagnostic it protects,
    // and the created-file path already applied 0600.
    if (builtin.os.tag != .windows and builtin.os.tag != .uefi) {
        file.setPermissions(io, log_file_permissions) catch |err| {
            var buf: [max_log_path_bytes]u8 = undefined;
            std.debug.print("openmiles: cannot tighten permissions on '{s}' ({t}); appending anyway\n", .{ scrubbedCopy(&buf, path), err });
        };
    }
    return file;
}

fn applyDebugEnvValue(value: []const u8) void {
    // Any exported value owes the resolved-configuration echo, valid or
    // refused: the operator asked, and on a refused value the echo is where
    // "the build default stayed" becomes visible beside the refusal line.
    debug_from_env = true;
    if (parseDebugFlag(value)) |enabled| {
        @atomicStore(bool, &debug_enabled, enabled, .release);
        // The config line names the source, so "off" reads as "the
        // environment asked for off", not "nothing asked for anything".
        debug_source = "OPENMILES_DEBUG";
        return;
    }
    // stderr, not log(): the operator was trying to turn the log on, so a
    // message in it would never be seen. The one message init always emits.
    if (value.len > max_echoed_debug_value) {
        reportDebugIgnored("not one of the documented values");
        return;
    }
    var buf: [max_echoed_debug_value]u8 = undefined;
    std.debug.print(
        "openmiles: ignoring OPENMILES_DEBUG='{s}': expected 1/0, true/false, yes/no, or on/off\n",
        .{scrubbedCopy(&buf, value)},
    );
}

/// Report a value that was never a candidate setting (longer than the read
/// buffer, a conversion failure) without echoing it: the operator needs to
/// know the build default stays, not the string.
fn reportDebugIgnored(reason: []const u8) void {
    debug_from_env = true;
    std.debug.print(
        "openmiles: ignoring OPENMILES_DEBUG ({s}); the build default stays in place\n",
        .{reason},
    );
}

pub fn init() void {
    if (@atomicLoad(bool, &initialized, .acquire)) return;
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    if (@atomicLoad(bool, &initialized, .acquire)) return;

    // A Debug build of the shipped library logs by default; the test build
    // does not (build_options.log_by_default is false), since the suite runs
    // in the repository root, where an appending log grows to max_log_bytes
    // every run and floods test output. OPENMILES_DEBUG still turns it on.
    // Resetting everything the environment may override keeps a second init
    // from describing the run with the first one's leftovers.
    applyBuildDefaults();

    if (builtin.os.tag == .windows) {
        // UTF-8 destination sized at three bytes per unit: a 1:1 buffer fails
        // on non-ASCII and leaves the build-mode default.
        const value_units = 256;
        var name_wbuf: [64]u16 = undefined;
        var wbuf: [value_units]u16 = undefined;
        var buf: [value_units * 3]u8 = undefined;
        // A conversion failure leaves debug_enabled at its build-mode default
        // rather than aborting init, so the log file still opens.
        if (wide.toWide("OPENMILES_DEBUG", &name_wbuf)) |name| {
            const len = GetEnvironmentVariableW(name.ptr, &wbuf, wbuf.len);
            // The last error is meaningful only straight after the call.
            switch (classifyEnvRead(len, wbuf.len, GetLastError() == error_envvar_not_found)) {
                .unset => {},
                // Set-to-empty is a broken launcher environment, reported as
                // on other systems, not read as "nothing was asked for".
                .empty => applyDebugEnvValue(""),
                .too_long => reportDebugIgnored(std.fmt.comptimePrint("longer than {d} characters", .{value_units - 1})),
                .value => if (wide.toUtf8(wbuf[0..len], &buf)) |val| {
                    applyDebugEnvValue(val);
                } else |_| {
                    reportDebugIgnored("not valid UTF-8");
                },
            }
        } else |_| {
            // The name is ASCII and fits name_wbuf, so a failure here is a
            // conversion bug, not a bad environment: say the build default
            // stayed rather than reading a set OPENMILES_DEBUG as unset.
            reportDebugIgnored("OPENMILES_DEBUG could not be read");
        }
        if (wide.toWide("OPENMILES_LOG_PATH", &name_wbuf)) |name| {
            var path_w: [max_log_path_bytes]u16 = undefined;
            var path_utf8: [max_log_path_bytes * 3]u8 = undefined;
            const len = GetEnvironmentVariableW(name.ptr, &path_w, path_w.len);
            switch (classifyEnvRead(len, path_w.len, GetLastError() == error_envvar_not_found)) {
                .unset => {},
                .empty => applyLogPath(""),
                .too_long => applyLogPath(&@as([max_log_path_bytes]u8, @splat('x'))),
                .value => if (wide.toUtf8(path_w[0..len], &path_utf8)) |val| {
                    applyLogPath(val);
                } else |_| {
                    log_path_from_env = true;
                    std.debug.print(
                        "openmiles: ignoring OPENMILES_LOG_PATH (not valid UTF-8); using {s} in the current directory\n",
                        .{default_log_name},
                    );
                    setDefaultLogPath();
                },
            }
        } else |_| {
            log_path_from_env = true;
            std.debug.print(
                "openmiles: ignoring OPENMILES_LOG_PATH (could not be read); using {s} in the current directory\n",
                .{default_log_name},
            );
            setDefaultLogPath();
        }
    } else {
        // Bounded like TMPDIR and the Windows reads above: an unterminated
        // or oversized export must not drive `std.mem.span` past the
        // environment block. OPENMILES_DEBUG refuses without echoing (the
        // Windows too-long arm); OPENMILES_LOG_PATH refuses via the
        // >= max_log_path_bytes arm, so both report the same way.
        if (std.c.getenv("OPENMILES_DEBUG")) |val_ptr| {
            if (limits.boundedCString(@ptrCast(val_ptr), max_echoed_debug_value + 2)) |val| {
                applyDebugEnvValue(val);
            } else {
                reportDebugIgnored(std.fmt.comptimePrint("longer than {d} characters", .{max_echoed_debug_value + 1}));
            }
        }
        if (std.c.getenv("OPENMILES_LOG_PATH")) |val_ptr| {
            if (limits.boundedCString(@ptrCast(val_ptr), max_log_path_bytes)) |val| {
                applyLogPath(val);
            } else {
                applyLogPath(&@as([max_log_path_bytes]u8, @splat('x')));
            }
        }
    }

    if (@atomicLoad(bool, &debug_enabled, .acquire)) {
        if (openLog(logPath())) |f| {
            // Records are written positionally at log_offset, so offset 0 on a
            // non-empty file overwrites its records. A file whose length cannot
            // be read is closed untouched, leaving the process visibly
            // console-only instead of silently destroying the history.
            if (f.length(io)) |start| {
                log_offset = start;
                log_file = f;
            } else |_| {
                var buf: [max_log_path_bytes]u8 = undefined;
                std.debug.print(
                    "openmiles: cannot size '{s}'; leaving it untouched and logging to the console only\n",
                    .{scrubbedCopy(&buf, logPath())},
                );
                f.close(io);
            }
        }
    }
    @atomicStore(bool, &initialized, true, .release);
    // Only runs with logging on have a log to record the configuration in. An
    // operator who exported either variable needs the resolved answer even
    // when it is "logging off", where no file exists to read it from.
    if (debug_from_env or log_path_from_env) echoConfigOnce();
}

pub fn deinit() void {
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    flushAllLocked();
    if (log_file) |f| {
        f.close(io);
        log_file = null;
    }
    log_stage_len = 0;
    log_spill_len = 0;
    _ = log_spill_dropped_reported.swap(false, .acq_rel);
    @atomicStore(bool, &initialized, false, .release);
    @atomicStore(bool, &config_logged, false, .release);
    @atomicStore(bool, &config_echoed, false, .release);
    write_error_reported.store(false, .release);
    emit_dropped_reported.store(false, .release);
    config_line_reported = false;
    wide_error_reported.store(false, .release);
    debug_stream_offset = 0;
    // The flag describes the environment of the run just ended. Carried into
    // the next init, it would make a run that exported nothing print a
    // configuration line with no exporter to explain it.
    debug_from_env = false;
    log_path_from_env = false;
}

/// The effective configuration in one line: debug log on/off, what decided it,
/// the build mode, the build version and mss_version, whether the resolved
/// file is actually appended to, and its cap. The version joins mss_version
/// because two builds at the same -Dmss-version are otherwise indistinguishable
/// in the log: a support report naming only the ABI version still leaves which
/// build ran to guesswork.
///
/// One formatter for both sinks, so the log record and stderr echo cannot drift.
const config_line_fmt = "openmiles: debug log {s}, enabled by {s} ({s} build, default {s}), version {s}, mss_version {d}, {s} '{s}', cap {d} bytes, stamps are UTC ISO 8601 with milliseconds\n";

/// Buffer for the stderr echo of the configuration line. The echo is not a
/// log record, so it is not bound by max_log_body_bytes: the longest accepted
/// log path renders past that budget, and the echo is the only place the
/// resolved configuration of a logging-off run can be read. Sized for the
/// longest path plus the line's fixed text, source, mode, and version.
const max_config_echo_bytes = max_log_path_bytes + 512;

/// Whether a configuration-line render failure was already reported on
/// stderr. The line renders before every requested record (and once per
/// length in the test walking every accepted path length), so per-failure
/// reports would bury the run in identical lines. Cleared by deinit, so a
/// later load in the same process reports its own failure.
var config_line_reported = false;

/// Render config_line_fmt into `buf`, scrubbed: the log path comes from the
/// environment with whatever control characters it was given. Caller holds
/// `mutex`: init() writes `debug_source` and the path buffer under it while
/// log() on another thread reaches here through logConfigOnce, so an unlocked
/// render could read a torn slice or a half-copied path.
fn writeConfigLine(buf: []u8) []const u8 {
    const line = std.fmt.bufPrint(buf, config_line_fmt, .{
        if (@atomicLoad(bool, &debug_enabled, .acquire)) "on" else "off",
        debug_source,
        @tagName(builtin.mode),
        if (build_default_debug) "on" else "off",
        build_options.version,
        build_options.mss_version,
        // Name the resolved file only when this run appends to it (logging on
        // and openLog left a handle): logging off appends nowhere, and a
        // failed open is console-only (its refusal already named the path).
        if (@atomicLoad(bool, &debug_enabled, .acquire) and log_file != null) "appending to" else "would append to",
        logPath(),
        max_log_bytes,
    }) catch |err| {
        // The config line proves which log path and cap are in force; a
        // silent drop leaves the log's provenance a guess. Say so once on
        // stderr (not log(): the log may be what is misconfigured) and drop
        // only this line.
        if (!config_line_reported) {
            config_line_reported = true;
            std.debug.print("openmiles: cannot render the log configuration line ({t}); it is omitted from this session's log\n", .{err});
        }
        return "";
    };
    return line[0..sanitizeTerminated(line)];
}

/// Record the effective configuration once per init, so the log reads as
/// "logging on or off, from the build default or OPENMILES_DEBUG, into this
/// file" without the reader knowing which variable asked.
///
/// The DLL's mss_version is included because a consumer cannot query it at
/// runtime: a game compiled against the OPENMILES_MSS_VERSION define in its own
/// build, and nothing in the loaded image confirms the two agree. The log is
/// where a mismatch becomes visible.
fn logConfigOnce() void {
    // Fast path: once claimed, every later record skips the lock. The claim
    // is stored before the render starts, so a reader that sees it true
    // needs nothing the render produces; the lock below still serializes
    // the one claiming render. Without this, every log() call (161 sites,
    // audio thread included) blocks on `mutex` behind an emit() flush.
    if (@atomicLoad(bool, &config_logged, .acquire)) return;
    // Claim under `mutex`: the claim check, the render (which reads the path
    // buffer and debug_source init() writes under the same lock), and the
    // flag store must be one step, or two racing log() calls both render
    // (duplicate line) and a reader can see the flag set before the values
    // it describes are stable. emit() takes the lock again (std.Io.Mutex is
    // not reentrant), so the record is copied out under the lock and written
    // after release.
    mutex.lockUncancelable(io);
    if (@atomicLoad(bool, &config_logged, .acquire)) {
        mutex.unlock(io);
        return;
    }
    @atomicStore(bool, &config_logged, true, .release);
    var line_buf: [max_log_body_bytes]u8 = undefined;
    const line = writeConfigLine(&line_buf);
    var rec: [max_log_record_bytes]u8 = undefined;
    var rec_len: usize = 0;
    if (line.len != 0) {
        const stamp = writeStamp(&rec);
        @memcpy(rec[stamp.len..][0..line.len], line);
        rec_len = stamp.len + line.len;
    }
    mutex.unlock(io);
    if (rec_len != 0) emit(rec[0..rec_len]);
}

/// Print the effective configuration on stderr once per init when the
/// environment asked for it. The log carries the same line, but "logging off,
/// because OPENMILES_DEBUG=0" has nowhere else to be read.
fn echoConfigOnce() void {
    // Caller (init) holds `mutex`; logConfigOnce claims under the same lock,
    // so the flag check and the render cannot interleave with init's writes.
    if (@atomicLoad(bool, &config_echoed, .acquire)) return;
    @atomicStore(bool, &config_echoed, true, .release);
    // The echo is outside the record budget (see max_config_echo_bytes): a
    // logging-off run has no log to read this from, so the longest accepted
    // path must still render here rather than drop to the render-failure line.
    var line_buf: [max_config_echo_bytes]u8 = undefined;
    const line = writeConfigLine(&line_buf);
    if (line.len == 0) return;
    std.debug.print("{s}", .{line});
}

/// Neutralize control and invisible characters in an untrusted substring (a
/// path, a VFS name, an error string) before it is written to the log.
///
/// A filename carrying CR, ESC, or a bare LF can end the record early and
/// forge the next, so a reader (or downstream log shipper) sees a line the
/// library never wrote. Only the record's terminating LF (added by the
/// formatting call site) is framing; an LF inside the message is neutralized
/// like CR, since it is indistinguishable from one a name smuggled in. C1
/// controls are terminal controls like ESC, two UTF-8 bytes each, so a
/// bytewise pass missed them: CSI (U+009B) moves the cursor as ESC does.
/// Invisible formatting characters (bidi overrides, zero-width joiners, the
/// BOM) are not controls, but a name carrying U+202E renders reversed in
/// whatever reads the log.
///
/// Returns the scrubbed length: a neutralized character (or a byte that is
/// not valid UTF-8) becomes '.', so every sink reports valid UTF-8.
fn sanitizeText(text: []u8) usize {
    var read: usize = 0;
    var write: usize = 0;
    while (read < text.len) {
        // ASCII fast path: the byte is its own codepoint, so the decode
        // below would only re-derive it. Neutralization for ASCII is
        // exactly tab-and-printable passes, C0/DEL becomes '.', matching
        // neutralizeCodepoint (its C1/bidi sets start at 0x80).
        const b = text[read];
        if (b < 0x80) {
            if (b == '\t' or (b >= 0x20 and b != 0x7f)) {
                text[write] = b;
            } else {
                text[write] = '.';
            }
            read += 1;
            write += 1;
            continue;
        }
        const width = std.unicode.utf8ByteSequenceLength(text[read]) catch {
            text[write] = '.';
            read += 1;
            write += 1;
            continue;
        };
        if (width > text.len - read) {
            text[write] = '.';
            read += 1;
            write += 1;
            continue;
        }
        const end = read + width;
        const cp = std.unicode.utf8Decode(text[read..end]) catch {
            text[write] = '.';
            read += 1;
            write += 1;
            continue;
        };
        if (neutralizeCodepoint(cp)) {
            text[write] = '.';
            write += 1;
        } else {
            std.mem.copyForwards(u8, text[write..][0 .. end - read], text[read..end]);
            write += end - read;
        }
        read = end;
    }
    return write;
}

// C1 controls: the 8-bit set; CSI (0x9B) and NEL (0x85) drive a terminal as
// ESC (0x1B) does.
const c1_first: u21 = 0x80;
const c1_last: u21 = 0x9f;
// Bidi embedding, override and isolate: render a name differently from the
// bytes the log holds.
const bidi_format_first: u21 = 0x202a;
const bidi_format_last: u21 = 0x202e;
const bidi_isolate_first: u21 = 0x2066;
const bidi_isolate_last: u21 = 0x2069;
// Deprecated symmetric-swap / Arabic-shaping / digit-shape controls: same
// rendering-spoof class, never legitimate in a name or record.
const bidi_deprecated_first: u21 = 0x206a;
const bidi_deprecated_last: u21 = 0x206f;
// Line/paragraph separators break records in readers that split on them.
const line_separator: u21 = 0x2028;
const paragraph_separator: u21 = 0x2029;

fn neutralizeCodepoint(cp: u21) bool {
    // Tab is harmless; LF is in the C0 set below. Only a call site's
    // record-ending LF survives: `formatRecord` strips it before this pass and
    // the config path has no untrusted LF, so nothing legitimate is lost.
    if (cp == '\t') return false;
    if (cp < 0x20 or cp == 0x7f) return true;
    if (cp >= c1_first and cp <= c1_last) return true;
    if (cp >= bidi_format_first and cp <= bidi_format_last) return true;
    if (cp >= bidi_isolate_first and cp <= bidi_isolate_last) return true;
    if (cp >= bidi_deprecated_first and cp <= bidi_deprecated_last) return true;
    if (cp == line_separator or cp == paragraph_separator) return true;
    // ZERO WIDTH SPACE / NON-JOINER / JOINER, WORD JOINER, BOM.
    if (cp == 0x200b or cp == 0x200c or cp == 0x200d or cp == 0x2060 or cp == 0xfeff) return true;
    // LRM/RLM and Arabic letter mark: bidi controls like the overrides above.
    if (cp == 0x200e or cp == 0x200f or cp == 0x061c) return true;
    return false;
}

/// Scrub a formatted line/record in place, keeping one trailing LF as its
/// terminator: cut before the pass (which neutralizes every other LF,
/// smuggled ones included), restored after. Returns the scrubbed length
/// including the terminator.
fn sanitizeTerminated(text: []u8) usize {
    if (text.len > 0 and text[text.len - 1] == '\n') {
        const core = sanitizeText(text[0 .. text.len - 1]);
        text[core] = '\n';
        return core + 1;
    }
    return sanitizeText(text);
}

/// Write one record when logging is enabled. Self-initializing: a call before
/// init() reads the environment (a constructor's record honours
/// OPENMILES_DEBUG and OPENMILES_LOG_PATH); a call after deinit() reopens.
pub fn log(comptime fmt: []const u8, args: anytype) void {
    if (!@atomicLoad(bool, &debug_enabled, .acquire) and @atomicLoad(bool, &initialized, .acquire)) return;
    init();
    if (!@atomicLoad(bool, &debug_enabled, .acquire)) return;
    logConfigOnce();
    var rec: [max_log_record_bytes]u8 = undefined;
    const out = formatRecord(&rec, fmt, args);
    emit(out);
}

/// Width of the stamp's "YYYY-MM-DDTHH:MM:SS" part, which changes once a second.
const stamp_second_bytes = 19;

/// Cached second prefix and its epoch second. Every engine entry point logs,
/// and the calendar conversion (epoch day, year day, month day) is the most
/// expensive part of a record, identical within a second.
/// `stamp_cache_mutex` guards both (records come from the audio, timer, and
/// game threads at once); the prefix is copied out under the lock, not read
/// from the shared buffer after. A clock stepping backwards misses and
/// re-renders.
var stamp_cache_mutex: std.Io.Mutex = .init;
var stamp_cache_secs: u64 = 0;
var stamp_cache_set: bool = false;
var stamp_cache_buf: [stamp_second_bytes]u8 = undefined;

/// Write the "YYYY-MM-DDTHH:MM:SS" prefix for `epoch_secs` into `out`, from
/// the cache when the previous record of this second already rendered it.
fn secondPrefix(epoch_secs: u64, out: *[stamp_second_bytes]u8) void {
    stamp_cache_mutex.lockUncancelable(io);
    defer stamp_cache_mutex.unlock(io);
    if (stamp_cache_set and stamp_cache_secs == epoch_secs) {
        @memcpy(out, &stamp_cache_buf);
        return;
    }
    const secs = std.time.epoch.EpochSeconds{ .secs = epoch_secs };
    const year_day = secs.getEpochDay().calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const day_secs = secs.getDaySeconds();
    const rendered = std.fmt.bufPrint(
        &stamp_cache_buf,
        "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}",
        .{
            year_day.year,
            @backingInt(month_day.month),
            @as(u16, month_day.day_index) + 1,
            day_secs.getHoursIntoDay(),
            day_secs.getMinutesIntoHour(),
            day_secs.getSecondsIntoMinute(),
        },
    ) catch {
        // A year past 9999 (clock set far ahead) overflows the fixed 19-byte
        // prefix. `unreachable` would abort the host from the logger, which
        // must never crash the caller. Fall back to the epoch prefix, leave the
        // cache unset so the next record retries, and copy the fallback out.
        @memcpy(&stamp_cache_buf, "1970-01-01T00:00:00");
        @memcpy(out, &stamp_cache_buf);
        return;
    };
    std.debug.assert(rendered.len == stamp_second_bytes);
    stamp_cache_secs = epoch_secs;
    stamp_cache_set = true;
    @memcpy(out, &stamp_cache_buf);
}

/// Render the current time as the fixed-width stamp that opens every record.
///
/// UTC, marked `Z`: reading the host time zone needs per-platform libc or
/// Win32 calls, and an unstated zone is worse than a stated one.
///
/// `Clock.real`, not monotonic: logs are read afterwards against a wall clock,
/// and a mid-session NTP adjustment is a smaller problem than stamps that
/// cannot be lined up with the game's own log.
fn writeStamp(rec: []u8) []const u8 {
    const now = std.Io.Clock.real.now(io);
    var prefix: [stamp_second_bytes]u8 = undefined;
    secondPrefix(@intCast(now.toSeconds()), &prefix);
    const millis: u16 = @intCast(@mod(now.toMilliseconds(), std.time.ms_per_s));
    return std.fmt.bufPrint(
        rec[0..stamp_bytes],
        "{s}.{d:0>3}Z ",
        .{ &prefix, millis },
    ) catch {
        // As in secondPrefix: a diagnostic stamp never aborts the host. The
        // epoch stamp keeps the record readable and shows the clock left the
        // supported range.
        const fallback = "1970-01-01T00:00:00.000Z ";
        @memcpy(rec[0..fallback.len], fallback);
        return rec[0..fallback.len];
    };
}

test "the cached second prefix renders the same text as a direct conversion" {
    // The cache is sound only if a hit is byte-identical to a miss. Drive both
    // on one second and across a boundary, where the entry must be replaced.
    const probe_seconds = [_]u64{ 1_700_000_000, 1_700_000_001, 1_700_000_000, 0, 946_684_800 };
    var cached: [stamp_second_bytes]u8 = undefined;
    for (probe_seconds) |secs| {
        secondPrefix(secs, &cached);
        const direct = std.time.epoch.EpochSeconds{ .secs = secs };
        const year_day = direct.getEpochDay().calculateYearDay();
        const month_day = year_day.calculateMonthDay();
        const day_secs = direct.getDaySeconds();
        var want: [stamp_second_bytes]u8 = undefined;
        _ = try std.fmt.bufPrint(&want, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}", .{
            year_day.year,
            @backingInt(month_day.month),
            @as(u16, month_day.day_index) + 1,
            day_secs.getHoursIntoDay(),
            day_secs.getMinutesIntoHour(),
            day_secs.getSecondsIntoMinute(),
        });
        try testing.expectEqualStrings(&want, &cached);
    }
}

/// Render one record into `rec`: the stamp, then the formatted message, or an
/// overflow marker when it does not fit. bufPrint yields nothing on overflow,
/// so the record is replaced, not dropped: the content is lost, but the loss
/// is recorded and the format string names the call site. Returns a slice
/// into `rec`.
fn formatRecord(rec: []u8, comptime fmt: []const u8, args: anytype) []const u8 {
    const stamp = writeStamp(rec);
    const body = rec[stamp.len..];
    const msg = std.fmt.bufPrint(body, fmt, args) catch {
        const marker = std.fmt.bufPrint(
            body,
            "openmiles: log record exceeded {d} bytes and was dropped: {s}\n",
            .{ body.len, fmt },
        ) catch "";
        return rec[0 .. stamp.len + marker.len];
    };
    // Scrub the message (it can carry an untrusted path or name) before any
    // sink; the stamp is generated here and skipped. The trailing LF from the
    // call site's format string is the terminator, so sanitizeTerminated keeps
    // it: a name carrying LF cannot start a forged record.
    return rec[0 .. stamp.len + sanitizeTerminated(msg)];
}

// The record's UTF-16 size in units, for the debug stream: never more units
// than bytes (non-ASCII is one unit per up to three bytes), plus one for
// toWide's terminator.
const wide_record_units = max_log_record_bytes + 1;

/// Write one already formatted and sanitized record to every enabled sink;
/// the only place that knows the console, debug stream, and on-disk log.
fn writeFileLocked(f: std.Io.File, bytes: []const u8) !void {
    f.writePositionalAll(io, bytes, log_offset) catch |err| {
        if (!write_error_reported.load(.acquire)) {
            write_error_reported.store(true, .release);
            var buf: [max_log_path_bytes]u8 = undefined;
            std.debug.print(
                "openmiles: cannot write to '{s}' ({t}); further records are console-only\n",
                .{ scrubbedCopy(&buf, logPath()), err },
            );
        }
        return err;
    };
}

fn flushStageLocked() void {
    if (log_file) |f| {
        if (log_stage_len == 0) return;
        // The cap is checked at emit, but staged bytes drain here after
        // log_offset may have advanced to the cap: writing them whole
        // would grow the file past max_log_bytes. Over-cap bytes drop
        // whole (no split record), as a spill overflow does.
        if (log_offset >= max_log_bytes or @as(u64, log_stage_len) > max_log_bytes - log_offset) {
            log_stage_len = 0;
            return;
        }
        writeFileLocked(f, log_stage[0..log_stage_len]) catch return;
        log_offset += log_stage_len;
        log_stage_len = 0;
    }
}

/// Append `bytes` to the spill, the emit-only overflow. A record the spill
/// cannot hold whole drops (counted once on stderr): a split record is
/// worth less than a missing one, and the stage still flushes before it.
fn spillLocked(bytes: []const u8) void {
    if (bytes.len > log_spill.len - log_spill_len) {
        if (!log_spill_dropped_reported.swap(true, .acq_rel)) {
            std.debug.print("openmiles: log spill full; further overflow records are dropped until the next flush\n", .{});
        }
        return;
    }
    @memcpy(log_spill[log_spill_len..][0..bytes.len], bytes);
    log_spill_len += bytes.len;
}

/// Drain stage then spill, in order. deinit only: emit() never writes
/// through here, so no caller thread waits on disk for a journal record.
fn flushAllLocked() void {
    const f = log_file orelse return;
    if (log_stage_len > 0) flushStageLocked();
    if (log_spill_len > 0) {
        // Same cap as flushStageLocked: spill bytes staged while under
        // the cap must not write past it when drained.
        if (log_offset >= max_log_bytes or @as(u64, log_spill_len) > max_log_bytes - log_offset) {
            log_spill_len = 0;
            return;
        }
        writeFileLocked(f, log_spill[0..log_spill_len]) catch return;
        log_offset += log_spill_len;
        log_spill_len = 0;
    }
}

fn emit(out: []const u8) void {
    // Render path and audio callbacks log through here (hundreds of call sites).
    // Blocking on the mutex behind a flushStageLocked disk write waits the
    // audio thread for a journal record, so a contended emit drops: the
    // record is diagnostics, the deadline is not. Counted once on stderr
    // (outside the lock, impossible to recurse through emit) so a dropping
    // run is visible instead of silently thinner.
    if (!mutex.tryLock()) {
        if (!emit_dropped_reported.swap(true, .acq_rel)) {
            std.debug.print("openmiles: log record dropped (logger busy); further contended records drop silently\n", .{});
        }
        return;
    }
    defer mutex.unlock(io);

    if (builtin.os.tag == .windows) {
        var w_buf: [wide_record_units]u16 = undefined;
        // Invalid UTF-8 must still reach the debug stream, so the unspellable
        // part is cut, not the record dropped: the log exists for caller
        // paths, plugin-registered RIB names, and bank asset names, and those
        // in a legacy code page are the records an operator needs. The file
        // sink still gets the whole record; dropping it here would make the
        // sinks disagree. OutputDebugStringW has no encoding fallback, so the
        // cut is at the first non-character byte (a record opening with one
        // keeps only the marker).
        if (debug_stream_offset >= max_debug_stream_units) {
            // Silent past the cap: per-record notices would themselves be
            // unbounded output. File/console sinks continue.
        } else if (wide.toWide(out, &w_buf)) |w| {
            OutputDebugStringW(w.ptr);
            debug_stream_offset += w.len;
        } else |orig_err| {
            // The cut prefix is valid UTF-8, so its conversion can fail only
            // with NoSpaceLeft; emitting just "\n" would be meaningless. Emit
            // the prefix plus marker on every failure (an empty cut too: the
            // marker proves the sink saw the record) and note the spill once
            // on stderr, not via the logger (emit holds `mutex`).
            const cut = wide.utf8PrefixValid(out, wide_record_units - 2);
            const marker = "openmiles: log record truncated at first invalid byte for debug stream\n";
            var lossy: [wide_record_units]u8 = undefined;
            @memcpy(lossy[0..cut.len], cut);
            @memcpy(lossy[cut.len..][0..marker.len], marker);
            const lossy_len = cut.len + marker.len;
            if (wide.toWide(lossy[0..lossy_len], &w_buf)) |w| {
                OutputDebugStringW(w.ptr);
                debug_stream_offset += w.len;
            } else |cut_err| {
                if (!wide_error_reported.load(.acquire)) {
                    wide_error_reported.store(true, .release);
                    std.debug.print("openmiles: cannot spell log record for debug stream ({any}, truncated form: {any}); record is file/console-only\n", .{ orig_err, cut_err });
                }
            }
            if (!wide_error_reported.load(.acquire)) {
                wide_error_reported.store(true, .release);
                std.debug.print("openmiles: log record cut at first invalid byte for debug stream ({any}); full record is in the file sink\n", .{orig_err});
            }
        }
    } else if (@atomicLoad(bool, &debug_enabled, .acquire) or log_file == null) {
        // log() gates on debug_enabled, so records reach emit only when
        // logging is on (or via logConfigOnce). Direct emit callers in
        // tests stage into log_file with logging off, where the console
        // copy would flood stderr and make Zig print a spurious
        // "failed command" line on an otherwise passing run. Gate the
        // console sink on debug_enabled, except when no file sink exists
        // and logging was never initialized (initialized false, the
        // pre-init direct-emit case): there the record has nowhere else
        // to go, matching the log()-before-init path that init()s first.
        // Tests that set log_file explicitly get file staging only.
        std.debug.print("{s}", .{out});
    }

    if (log_file != null) {
        if (log_offset < max_log_bytes) {
            // Stage instead of writing per record (see log_stage). emit()
            // never writes to disk: a full stage flushes into the spill
            // (in order), and an oversize record goes to the spill whole
            // after the stage drains into it, so records are never split
            // across a flush boundary differently than before.
            if (out.len > log_stage_bytes - log_stage_len and log_stage_len > 0) {
                spillLocked(log_stage[0..log_stage_len]);
                log_stage_len = 0;
            }
            if (out.len > log_stage_bytes - log_stage_len) {
                spillLocked(out);
            } else {
                @memcpy(log_stage[log_stage_len..][0..out.len], out);
                log_stage_len += out.len;
                if (log_stage_len == log_stage_bytes) {
                    spillLocked(log_stage[0..log_stage_len]);
                    log_stage_len = 0;
                }
            }
        }
    }
}

const testing = std.testing;

test "OPENMILES_DEBUG accepts the documented values in any case" {
    for (debug_on_values) |v| {
        try testing.expectEqual(true, parseDebugFlag(v).?);
    }
    // Case is no configuration difference: operators write "True" and "OFF" as
    // readily as "true" and "0".
    for ([_][]const u8{ "TRUE", "True", "YES", "On" }) |v| {
        try testing.expectEqual(true, parseDebugFlag(v).?);
    }
    for ([_][]const u8{ "FALSE", "False", "NO", "Off" }) |v| {
        try testing.expectEqual(false, parseDebugFlag(v).?);
    }
    for (debug_off_values) |v| {
        try testing.expectEqual(false, parseDebugFlag(v).?);
    }
}

test "OPENMILES_LOG_PATH selects the file and rejects an empty or oversized value" {
    setDefaultLogPath();
    applyLogPath("traces/om.log");
    try testing.expectEqualStrings("traces/om.log", logPath());
    applyLogPath("");
    try testing.expectEqualStrings(default_log_name, logPath());
    // Whitespace-only reads as the same broken export as empty, as for
    // OPENMILES_DEBUG: a file named " " is not what a padded empty export meant.
    for ([_][]const u8{ " ", "  ", "\t", " \r\n" }) |blank| {
        applyLogPath(blank);
        try testing.expectEqualStrings(default_log_name, logPath());
    }
    applyLogPath(&@as([max_log_path_bytes]u8, @splat('p')));
    try testing.expectEqualStrings(default_log_name, logPath());
    // Surrounding padding is trimmed before use, as for OPENMILES_DEBUG and
    // TMPDIR: a padded export names the trimmed path, not a file whose name
    // carries the launcher's spaces.
    applyLogPath(" \t/var/tmp/openmiles.log\r\n");
    try testing.expectEqualStrings("/var/tmp/openmiles.log", logPath());
    applyLogPath("/var/tmp/openmiles.log");
    try testing.expectEqualStrings("/var/tmp/openmiles.log", logPath());
    // Boundary: one byte under the buffer is the longest path the README
    // documents as accepted; the buffer size is the first refused.
    const longest = &@as([max_log_path_bytes - 1]u8, @splat('p'));
    applyLogPath(longest);
    try testing.expectEqual(max_log_path_bytes - 1, logPath().len);
    applyLogPath(&@as([max_log_path_bytes]u8, @splat('p')));
    try testing.expectEqualStrings(default_log_name, logPath());
}

test "OPENMILES_LOG_PATH naming a device keeps the default log path" {
    setDefaultLogPath();
    for ([_][]const u8{ "NUL", "nul", "CON", "aux.log", "nul.log", "COM1", "lpt9.txt", "/dev/null", "/dev/zero", "/dev/stdout", "/dev/tty1", "/dev/pts/3", "con .log", "nul." }) |v| {
        applyLogPath(v);
        try testing.expectEqualStrings(default_log_name, logPath());
    }
    // A regular file whose stem merely begins a device name is not a device.
    for ([_][]const u8{ "console.log", "/dev/null.log", "null.log", "/var/tmp/openmiles.log", "traces/om.log" }) |v| {
        applyLogPath(v);
        try testing.expectEqualStrings(v, logPath());
    }
    // Padding does not disguise a device: a launcher-padded " NUL" (or the
    // trailing-space form the sibling DEBUG check trims) is still the
    // device, not a file named with a leading space on Windows.
    for ([_][]const u8{ " NUL", "NUL ", " nul ", "\t/dev/null" }) |v| {
        applyLogPath(v);
        try testing.expectEqualStrings(default_log_name, logPath());
    }
    // An NTFS stream spelling of a device is still the device: Windows
    // resolves "CON:stream" (and "NUL:stream", "COM1:x") to the device,
    // so the stem ends at ':' as it does at '.'. A colon in an ordinary
    // file name is not a stream on POSIX and its stem is not a device,
    // so it stays accepted there.
    for ([_][]const u8{ "CON:stream", "NUL:stream", "COM1:x", "con :stream", "\\\\server\\share\\NUL:stream" }) |v| {
        applyLogPath(v);
        try testing.expectEqualStrings(default_log_name, logPath());
    }
    for ([_][]const u8{"trace:2026.log"}) |v| {
        applyLogPath(v);
        try testing.expectEqualStrings(v, logPath());
    }
    setDefaultLogPath();
}

test "the configuration line fits behind the stamp it is written with" {
    // A whole-record-size render buffer lets a long path yield a line up to
    // stamp_bytes longer than the space behind the stamp. Walk every path
    // applyLogPath accepts: each result is dropped (empty, as an over-long
    // message) or short enough to copy. Not applyLogPath(logPath()) to
    // restore: that slice is log_path_buf itself, a memcpy onto itself.
    defer setDefaultLogPath();
    var line_buf: [max_log_body_bytes]u8 = undefined;
    const candidate = @as([max_log_path_bytes]u8, @splat('p'));
    var path_len: usize = 0;
    while (path_len <= max_log_path_bytes - 1) : (path_len += 1) {
        applyLogPath(candidate[0..path_len]);
        const line = writeConfigLine(&line_buf);
        if (line.len == 0) continue;
        try testing.expect(line.len <= max_log_record_bytes - stamp_bytes);
    }
}

test "an environment read that Windows cannot decode by length alone is classified" {
    // Zero length is "unset" only when the last error says the variable does
    // not exist; set-to-empty leaves it at success. Conflating them turns an
    // exported-but-empty value into a silent "nobody asked" on Windows while
    // other systems report it.
    try testing.expectEqual(EnvRead.unset, classifyEnvRead(0, 256, true));
    try testing.expectEqual(EnvRead.empty, classifyEnvRead(0, 256, false));
    try testing.expectEqual(EnvRead.value, classifyEnvRead(1, 256, false));
    try testing.expectEqual(EnvRead.value, classifyEnvRead(255, 256, false));
    // A value too big returns a length at or past the buffer size; taking it
    // as a value would read the truncated prefix as the setting.
    try testing.expectEqual(EnvRead.too_long, classifyEnvRead(256, 256, false));
    try testing.expectEqual(EnvRead.too_long, classifyEnvRead(300, 256, false));
}

test "an unrecognized OPENMILES_DEBUG is rejected, not read as off" {
    // Guards a typo silently disabling the log: no trace and no message.
    for ([_][]const u8{ "", " ", "  ", "2", "enabled", "TRUE-ish", "t", "no!", "-1" }) |v| {
        try testing.expectEqual(@as(?bool, null), parseDebugFlag(v));
    }
    // Surrounding whitespace is not a typo: a launcher that pads or quotes
    // its exports must not silently leave the build default in place.
    try testing.expectEqual(true, parseDebugFlag(" 1 ").?);
    try testing.expectEqual(true, parseDebugFlag("\tTRUE\n").?);
    try testing.expectEqual(false, parseDebugFlag(" off ").?);
    // NBSP and other Unicode spaces pad exports the same way (a launcher
    // or .bat file carrying a no-break space must not read as a typo).
    try testing.expectEqual(true, parseDebugFlag("\u{00a0}1\u{2003}").?);
    try testing.expectEqual(false, parseDebugFlag("\u{202f}off\u{3000}").?);
}

test "a rejected OPENMILES_DEBUG leaves the build default in place" {
    // Every rejection (empty, misspelled, too long to echo) ends in the same
    // state: the build default still decides, and the source says so.
    const before = debug_enabled;
    const source_before = debug_source;
    applyDebugEnvValue("");
    try testing.expectEqual(before, debug_enabled);
    try testing.expectEqualStrings(source_before, debug_source);
    applyDebugEnvValue(&@as([max_echoed_debug_value + 1]u8, @splat('x')));
    try testing.expectEqual(before, debug_enabled);
    try testing.expectEqualStrings(source_before, debug_source);
    applyDebugEnvValue("1");
    try testing.expectEqual(true, debug_enabled);
    try testing.expectEqualStrings("OPENMILES_DEBUG", debug_source);
    applyDebugEnvValue("0");
    try testing.expectEqual(false, debug_enabled);
}

test "the effective configuration names the source, the version and the file" {
    const enabled_before = debug_enabled;
    const source_before = debug_source;
    const from_env_before = debug_from_env;
    defer {
        debug_enabled = enabled_before;
        debug_source = source_before;
        debug_from_env = from_env_before;
    }

    applyLogPath("traces/config.log");
    defer setDefaultLogPath();
    // Earlier tests leave the globals dirty; set up the build-default case.
    debug_enabled = false;
    debug_source = "the build default";
    debug_from_env = false;
    var buf: [max_log_record_bytes]u8 = undefined;
    const line = writeConfigLine(&buf);
    // Exactly one line with its newline: a second line prints as a second
    // configuration; a missing one leaves the reader inferring everything
    // from the build mode.
    try testing.expect(std.mem.endsWith(u8, line, "\n"));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, line, "\n"));
    try testing.expect(std.mem.indexOf(u8, line, "enabled by the build default") != null);
    // The mode is named so a figure or log read from this run cannot be
    // mistaken for the shipped ReleaseFast build.
    try testing.expect(std.mem.indexOf(u8, line, @tagName(builtin.mode)) != null);
    // The build version is named beside mss_version: it is the only field
    // that separates two builds at the same -Dmss-version, so dropping it
    // would leave a log unable to say which build produced it.
    try testing.expect(std.mem.indexOf(u8, line, build_options.version) != null);
    try testing.expect(std.mem.indexOf(u8, line, "mss_version") != null);
    try testing.expect(std.mem.indexOf(u8, line, "traces/config.log") != null);
    // Logging off appends nowhere: the line must not claim it does, or an
    // operator diffing runs reads a file this run never wrote.
    try testing.expect(std.mem.indexOf(u8, line, "would append to 'traces/config.log'") != null);

    // Set by the environment, the line says so instead of leaving the reader
    // to guess whether the export or the build default decided.
    applyDebugEnvValue("1");
    const asked = writeConfigLine(&buf);
    try testing.expect(std.mem.indexOf(u8, asked, "debug log on, enabled by OPENMILES_DEBUG") != null);
    try testing.expect(debug_from_env);

    // Asked-for off has nowhere else to be read, so it is named the same way.
    applyDebugEnvValue("0");
    const declined = writeConfigLine(&buf);
    try testing.expect(std.mem.indexOf(u8, declined, "debug log off, enabled by OPENMILES_DEBUG") != null);

    // A refused value also leaves the build default, but the export still
    // owes the resolved-configuration echo: the operator asked, and the echo
    // is where "the default stayed" is visible beside the refusal line.
    debug_from_env = false;
    debug_source = "the build default";
    applyDebugEnvValue("enabled-ish");
    try testing.expect(debug_from_env);
    try testing.expectEqualStrings("the build default", debug_source);
}

test "the configuration a run starts from owes no echo to a run that has ended" {
    const from_env_before = debug_from_env;
    const log_path_before = log_path_from_env;
    const source_before = debug_source;
    defer {
        debug_from_env = from_env_before;
        log_path_from_env = log_path_before;
        debug_source = source_before;
    }

    // Exported OPENMILES_DEBUG, unloaded, reloaded with the export gone: a
    // flag carried over would print the line with no exporter behind it.
    applyDebugEnvValue("1");
    try testing.expect(debug_from_env);
    deinit();
    try testing.expect(!debug_from_env);

    // Likewise with no environment: the build default is the whole
    // configuration, source included.
    applyDebugEnvValue("0");
    applyBuildDefaults();
    try testing.expect(!debug_from_env);
    try testing.expect(!log_path_from_env);
    try testing.expectEqualStrings("the build default", debug_source);
}

test "a log path from the environment owes a configuration echo" {
    const from_env_before = debug_from_env;
    const log_path_before = log_path_from_env;
    defer {
        debug_from_env = from_env_before;
        log_path_from_env = log_path_before;
        setDefaultLogPath();
    }
    // OPENMILES_LOG_PATH alone: no debug export, but an operator chose where
    // the log goes, so init must echo the resolved file (an empty or
    // oversized value counts too: it was exported and refused).
    applyBuildDefaults();
    try testing.expect(!log_path_from_env);
    applyLogPath("traces/echo.log");
    try testing.expect(log_path_from_env);
    try testing.expectEqualStrings("traces/echo.log", logPath());
    applyLogPath("");
    try testing.expect(log_path_from_env);
    try testing.expectEqualStrings(default_log_name, logPath());
}

test "the longest accepted log path still renders on the stderr echo" {
    // The echo is the only resolved-configuration record a logging-off run
    // gets. Rendering it into the per-record budget drops the longest paths
    // applyLogPath accepts, leaving that run with no echo at all.
    defer setDefaultLogPath();
    const longest = &@as([max_log_path_bytes - 1]u8, @splat('p'));
    applyLogPath(longest);
    try testing.expectEqual(max_log_path_bytes - 1, logPath().len);
    var echo_buf: [max_config_echo_bytes]u8 = undefined;
    const line = writeConfigLine(&echo_buf);
    try testing.expect(line.len != 0);
    try testing.expect(std.mem.indexOf(u8, line, longest) != null);
}

test "the stated build default is the default init applies" {
    // The config line names this default. A shipped ReleaseFast build carries
    // log_by_default true yet defaults off (only Debug logs unasked), so the
    // line must not claim "default on" for a mode that never applies it.
    if (builtin.mode == .debug) {
        try testing.expectEqual(build_options.log_by_default, build_default_debug);
    } else {
        try testing.expect(!build_default_debug);
    }
    const enabled_before = debug_enabled;
    defer @atomicStore(bool, &debug_enabled, enabled_before, .release);
    applyBuildDefaults();
    try testing.expectEqual(build_default_debug, @atomicLoad(bool, &debug_enabled, .acquire));
}

test "the configuration line scrubs a log path that carries control characters" {
    var buf: [max_log_record_bytes]u8 = undefined;
    applyLogPath("traces/a\x1b[2Kb.log");
    defer setDefaultLogPath();
    const line = writeConfigLine(&buf);
    // The environment's path reaches terminals and log readers through this
    // line; the escape is neutralized, not replayed.
    try testing.expect(std.mem.indexOf(u8, line, "traces/a.[2Kb.log") != null);
    try testing.expect(std.mem.indexOfScalar(u8, line, 0x1b) == null);
}

test "an oversized record is replaced by a marker, not dropped silently" {
    // A small record buffer takes the overflow path without a megabyte string.
    var rec: [128]u8 = undefined;
    const long = @as([200]u8, @splat('x'));
    const out = formatRecord(&rec, "{s}", .{long});
    // The marker names the failure and format string instead of an empty
    // line, still led by the stamp: a dropped record keeps its time.
    try testing.expect(out.len > 0);
    try testing.expectEqual(stamp_bytes, stampWidth(out));
    try testing.expect(std.mem.indexOf(u8, out, "was dropped") != null);
    try testing.expect(std.mem.indexOf(u8, out, "{s}") != null);

    // Again at log()'s real size, so the reported cap is the one real calls hit.
    var full: [max_log_record_bytes]u8 = undefined;
    const out_full = formatRecord(&full, "{s}", .{@as([max_log_message_bytes + 512]u8, @splat('x'))});
    try testing.expectEqual(stamp_bytes, stampWidth(out_full));
    try testing.expect(std.mem.indexOf(u8, out_full, "was dropped") != null);
    // A fitting record keeps its content: the marker is not returned always.
    const out_ok = formatRecord(&full, "AIL_startup\n", .{});
    try testing.expectEqualStrings("AIL_startup\n", out_ok[stamp_bytes..]);
}

test "every record opens with a fixed-width UTC stamp the format can read back" {
    var rec: [max_log_record_bytes]u8 = undefined;
    const out = formatRecord(&rec, "AIL_startup\n", .{});
    // Without the stamp a log reads only in order, and a truncated or
    // interleaved one not at all.
    try testing.expectEqual(stamp_bytes, stampWidth(out));
    const year_end = std.mem.indexOfScalar(u8, out, '-').?;
    try testing.expectEqual(@as(usize, 4), year_end);
    const year = try std.fmt.parseInt(u32, out[0..year_end], 10);
    try testing.expect(year >= 2020);
    // The record ends at the caller's newline, so splitting on '\n' still
    // yields whole records.
    try testing.expectEqualStrings("AIL_startup\n", out[stamp_bytes..]);
}

/// Length of `out`'s leading stamp (ending at the space before the message),
/// or 0 when it has none.
fn stampWidth(out: []const u8) usize {
    const end = std.mem.indexOfScalar(u8, out, ' ') orelse return 0;
    if (end + 1 != stamp_bytes) return 0;
    return end + 1;
}

test "log text from an untrusted name cannot forge a record" {
    var forged = "C:\\evil.wav\r\nopenmiles: sample loaded\x1b[2K".*;
    const forged_out = &forged;
    // CR, LF and ESC are all neutralized, so a name cannot start a forged
    // line. Only the call site's format-string LF ends a record; formatRecord
    // preserves it (see the next test).
    try testing.expectEqualStrings(
        "C:\\evil.wav..openmiles: sample loaded.[2K",
        forged_out[0..sanitizeText(&forged)],
    );

    var framing = "line one\nline two\ttabbed".*;
    const framing_out = &framing;
    try testing.expectEqualStrings("line one.line two\ttabbed", framing_out[0..sanitizeText(&framing)]);
}

test "a formatted record keeps its own terminator but not a smuggled line" {
    var rec: [max_log_record_bytes]u8 = undefined;
    // The call site's trailing LF survives; an argument LF is neutralized.
    // Line/paragraph separators and deprecated bidi controls (U+206A..U+206F)
    // carry the same record-splitting/spoofing class as LF and U+202E.
    var sepname = "a\u{2028}b\u{2029}c\u{206E}d\u{206A}e".*;
    const sepout = &sepname;
    try testing.expectEqualStrings("a.b.c.d.e", sepout[0..sanitizeText(&sepname)]);
    const out = formatRecord(&rec, "loaded '{s}'\n", .{"evil.wav\n2026-01-01T00:00:00.000Z openmiles: forged"});
    try testing.expectEqualStrings(
        "loaded 'evil.wav.2026-01-01T00:00:00.000Z openmiles: forged'\n",
        out[stamp_bytes..],
    );
    try testing.expectEqual(@as(u8, '\n'), out[out.len - 1]);
}

test "a C1 control in a name is neutralized like ESC" {
    // U+009B (CSI) is two bytes, so a bytewise pass let it through to move the
    // cursor as ESC does. U+0085 (NEL) ends a line in some readers.
    var name = "a\u{009B}2Kb\u{0085}c".*;
    const out = &name;
    try testing.expectEqualStrings("a.2Kb.c", out[0..sanitizeText(&name)]);
}

test "invisible formatting characters in a name are neutralized" {
    // U+202E RIGHT-TO-LEFT OVERRIDE reverses what follows, so the name reads
    // differently from what the log holds.
    var name = "invoice\u{202E}fdp.exe\u{200B}ini".*;
    const out = &name;
    try testing.expectEqualStrings("invoice.fdp.exe.ini", out[0..sanitizeText(&name)]);
    // LRM/RLM and the Arabic letter mark are bidi controls of the same kind.
    var marks = "a\u{200E}b\u{200F}c\u{061C}d".*;
    const marks_out = &marks;
    try testing.expectEqualStrings("a.b.c.d", marks_out[0..sanitizeText(&marks)]);
}

test "non-ascii text in a name survives the scrub" {
    var name = "Juegos/Aventura Épica 🎮.asi".*;
    const out = &name;
    try testing.expectEqualStrings("Juegos/Aventura Épica 🎮.asi", out[0..sanitizeText(&name)]);
}

test "scrubErrorCopy cuts on a character boundary" {
    // 15 ASCII bytes then U+00E9 (2 bytes): a 16-byte dest keeps only the
    // lead, neutralized to '.', still a boundary and valid UTF-8.
    var buf: [16]u8 = undefined;
    const out = scrubErrorCopy(&buf, "0123456789abcde\u{00E9}XYZ");
    try testing.expectEqualStrings("0123456789abcde.", out);
    try testing.expect(std.unicode.Utf8View.init(out) catch null != null);
    // A complete sequence at the cut stays whole.
    var buf2: [17]u8 = undefined;
    try testing.expectEqualStrings("0123456789abcde\u{00E9}", scrubErrorCopy(&buf2, "0123456789abcde\u{00E9}XYZ"));
}

test "stderr diagnostics scrub control characters like log records" {
    var buf: [128]u8 = undefined;
    const scrubbed = scrubbedCopy(&buf, "bad\nopenmiles: forged\x1b[2K");
    try testing.expectEqualStrings("bad.openmiles: forged.[2K", scrubbed);
    try testing.expect(std.mem.indexOfScalar(u8, scrubbed, '\n') == null);
    try testing.expect(std.mem.indexOfScalar(u8, scrubbed, 0x1b) == null);
    const src = "a\nb";
    _ = scrubbedCopy(&buf, src);
    try testing.expectEqualStrings("a\nb", src);
}

test "a byte that is not a character is neutralized like a control" {
    // 0xFF names no character: '.' like a control, never invalid UTF-8 out.
    var name = [_]u8{ 'a', 0xff, 'b' };
    try testing.expectEqual(@as(usize, 3), sanitizeText(&name));
    try testing.expectEqualSlices(u8, "a.b", &name);
    try testing.expect(std.unicode.utf8ValidateSlice(&name));
}

test "a truncated multi-byte sequence does not abort the scrub" {
    // Missing continuations tripped utf8Decode's assert (abort in Debug,
    // UB shipped); every high byte neutralizes instead, in place or at end.
    for (0x80..0x100) |bi| {
        var mid = [_]u8{ 'a', @intCast(bi), 'b' };
        try testing.expectEqual(@as(usize, 3), sanitizeText(&mid));
        try testing.expectEqualSlices(u8, "a.b", &mid);
        try testing.expect(std.unicode.utf8ValidateSlice(&mid));
        var tail = [_]u8{ 'a', @intCast(bi) };
        try testing.expectEqual(@as(usize, 2), sanitizeText(&tail));
        try testing.expectEqualSlices(u8, "a.", &tail);
    }
    var partial = [_]u8{ 'a', 0xf0, 0x9f };
    try testing.expectEqualSlices(u8, &.{ 'a', '.', '.' }, partial[0..sanitizeText(&partial)]);
    // Scrubbed-copy and formatted-record paths reach the same pass.
    var buf: [64]u8 = undefined;
    const out = scrubErrorCopy(&buf, "a\xe9b");
    try testing.expectEqualStrings("a.b", out);
    try testing.expect(std.unicode.utf8ValidateSlice(out));
    var rec: [max_log_record_bytes]u8 = undefined;
    const line = formatRecord(&rec, "loaded '{s}'\n", .{"a\xf0\x9f"});
    try testing.expect(std.mem.indexOf(u8, line, "loaded 'a") != null);
    try testing.expect(std.unicode.utf8ValidateSlice(line));
}

test "openLog refuses a pre-planted symlink" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const t_io = std.Io.Threaded.global_single_threaded.io();
    const victim = try tmp.dir.createFile(t_io, "victim.txt", .{});
    victim.close(t_io);
    try tmp.dir.symLink(t_io, "victim.txt", "planted.log", .{});
    // openLog resolves against the process cwd, so use the tmp dir's real
    // path, then check the target stayed empty.
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(t_io, &dir_buf);
    const dir_path = dir_buf[0..dir_len];
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const planted = try std.fmt.bufPrint(&path_buf, "{s}{c}planted.log", .{ dir_path, std.fs.path.sep });
    try testing.expect(openLog(planted) == null);
    try testing.expectEqual(@as(u64, 0), (try tmp.dir.statFile(t_io, "victim.txt", .{})).size);
    var plain_buf: [std.fs.max_path_bytes]u8 = undefined;
    const plain_path = try std.fmt.bufPrint(&plain_buf, "{s}{c}plain.log", .{ dir_path, std.fs.path.sep });
    const plain = openLog(plain_path) orelse return error.Unexpected;
    plain.close(t_io);
}

test "openLogFile exclusive refuses a link where the log name was absent" {
    // openLog stats the name, then opens it. Between the stat (absent) and
    // the open, a planted symlink must refuse, not be followed into its
    // target: the exclusive create is the only open that cannot be raced
    // into following a link the stat never saw. The non-exclusive open of
    // an already-checked regular file keeps its inode re-check in openLog.
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const t_io = std.Io.Threaded.global_single_threaded.io();
    const victim = try tmp.dir.createFile(t_io, "victim.txt", .{});
    try victim.writeStreamingAll(t_io, "precious");
    victim.close(t_io);
    try tmp.dir.symLink(t_io, "victim.txt", "raced.log", .{});
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(t_io, &dir_buf);
    const dir_path = dir_buf[0..dir_len];
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const raced = try std.fmt.bufPrint(&path_buf, "{s}{c}raced.log", .{ dir_path, std.fs.path.sep });
    try testing.expectError(error.PathAlreadyExists, openLogFile(raced, true));
    const back = try tmp.dir.readFileAlloc(t_io, "victim.txt", testing.allocator, .unlimited);
    defer testing.allocator.free(back);
    try testing.expectEqualSlices(u8, "precious", back);
}

test "a contended emit drops instead of blocking the audio thread" {
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    // Reset the once-flag active: only a drop by this contended emit can
    // set it, so a blocking emit (or one that drops without reporting)
    // fails here instead of passing on a sibling test's earlier drop.
    _ = emit_dropped_reported.swap(false, .acq_rel);
    emit("openmiles: must not block\n");
    try testing.expect(emit_dropped_reported.load(.acquire));
}

test "emit stages past a full stage without touching the file" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const f = try tmp.dir.createFile(io, "emit.log", .{});
    defer f.close(io);
    // emit() tryLocks internally, so the mutex is only held to set up
    // and to flush/inspect, never across the emits under test.
    mutex.lockUncancelable(io);
    log_file = f;
    log_offset = 0;
    log_stage_len = 0;
    log_spill_len = 0;
    _ = log_spill_dropped_reported.swap(false, .acq_rel);
    mutex.unlock(io);
    defer {
        mutex.lockUncancelable(io);
        defer mutex.unlock(io);
        log_file = null;
        log_stage_len = 0;
        log_spill_len = 0;
        log_offset = 0;
        _ = log_spill_dropped_reported.swap(false, .acq_rel);
    }
    const rec = "openmiles: emitted record\n";
    var total: usize = 0;
    while (total < log_stage_bytes + rec.len) : (total += rec.len) emit(rec);
    try testing.expectEqual(@as(u64, 0), (try tmp.dir.statFile(io, "emit.log", .{})).size);
    mutex.lockUncancelable(io);
    try testing.expectEqual(@as(u64, 0), log_offset);
    flushAllLocked();
    try testing.expectEqual(@as(u64, total), log_offset);
    mutex.unlock(io);
    const got = try tmp.dir.readFileAlloc(io, "emit.log", testing.allocator, .unlimited);
    defer testing.allocator.free(got);
    try testing.expectEqual(total, got.len);
    var i: usize = 0;
    while (i < total) : (i += rec.len) try testing.expectEqualStrings(rec, got[i..][0..rec.len]);
}

test "staged log bytes reach the file on flush and in order" {
    // Drive the stage directly: fill past the stage size so it flushes,
    // then deinit-flush the tail. The file must equal the staged bytes in
    // order, and the offset must have advanced exactly by their length.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const f = try tmp.dir.createFile(io, "staged.log", .{});
    defer f.close(io);
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    log_file = f;
    log_offset = 0;
    log_stage_len = 0;
    defer {
        log_file = null;
        log_stage_len = 0;
        log_offset = 0;
    }
    // Two records via the emit file path logic: stage a record, force a
    // flush by filling, stage a tail, flush it.
    const rec = "openmiles: staged record\n";
    var total: usize = 0;
    while (total < log_stage_bytes + rec.len) : (total += rec.len) {
        if (rec.len > log_stage_bytes - log_stage_len and log_stage_len > 0) flushStageLocked();
        @memcpy(log_stage[log_stage_len..][0..rec.len], rec);
        log_stage_len += rec.len;
        if (log_stage_len == log_stage_bytes) flushStageLocked();
    }
    flushStageLocked();
    try testing.expectEqual(@as(u64, total), log_offset);
    try testing.expectEqual(@as(usize, 0), log_stage_len);
    const got = try tmp.dir.readFileAlloc(io, "staged.log", testing.allocator, .unlimited);
    defer testing.allocator.free(got);
    try testing.expectEqual(total, got.len);
    var i: usize = 0;
    while (i < total) : (i += rec.len) {
        try testing.expectEqualStrings(rec, got[i..][0..rec.len]);
    }
}

test "openLog tightens a pre-existing world-readable log to owner-only" {
    if (builtin.os.tag == .windows or builtin.os.tag == .uefi) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const t_io = std.Io.Threaded.global_single_threaded.io();
    const existing = try tmp.dir.createFile(t_io, "old.log", .{ .permissions = .fromMode(0o644) });
    existing.close(t_io);
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(t_io, &dir_buf);
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "{s}{c}old.log", .{ dir_buf[0..dir_len], std.fs.path.sep });
    const f = openLog(path) orelse return error.Unexpected;
    defer f.close(t_io);
    const st = try f.stat(t_io);
    try testing.expectEqual(@as(u32, 0o600), st.permissions.toMode() & 0o777);
}

test "the debug-stream cap bounds wide units and deinit resets it" {
    try testing.expect(max_debug_stream_units > 0);
    try testing.expect(max_debug_stream_units <= max_log_bytes);
    debug_stream_offset = max_debug_stream_units;
    deinit();
    try testing.expectEqual(@as(u64, 0), debug_stream_offset);
}
