//! Debug log: capped on-disk file plus console, driven by OPENMILES_DEBUG/LOG_PATH.

const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const wide = @import("wide.zig");

const io: std.Io = std.Io.Threaded.global_single_threaded.io();

// Bound the on-disk debug log. The file is opened append-only (truncate = false),
// so a long-running or repeatedly-loaded host process would otherwise grow
// openmiles.log without limit (multi-GB files observed in the field). Once the
// log reaches this size, console / OutputDebugString output continues but no
// further bytes are written to disk. Enabling logging is controlled separately
// by OPENMILES_DEBUG; this only caps how large the file may become.
const max_log_bytes: u64 = 64 * 1024 * 1024; // 64 MiB

/// Where the log goes when OPENMILES_LOG_PATH is unset. Relative, so it lands
/// in the current directory.
const default_log_name = "openmiles.log";
/// Size of the buffer that holds the path for the life of the process. A path
/// is accepted only while strictly shorter, so the longest one is one byte less.
const max_log_path_bytes = 1024;

// Width of the prefix every record carries: "2026-09-28T08:27:37.123Z ". Fixed
// so the timestamp occupies the same columns in every line, which is what lets
// a reader sort records and cut a window out of a 64 MiB log.
const stamp_bytes = 25;

// One formatted record. A record that does not fit is not written silently: see
// the overflow marker in log(). Sized to hold a long path plus its context.
const max_log_message_bytes = 1024;

// The whole record: the stamp, the message, and the slack the overflow marker
// needs for the format string that overflowed. It is also the wide sink buffer,
// sized for the marker as well as a normal record, so a dropped record still
// reaches OutputDebugString instead of failing the conversion and vanishing.
const max_log_record_bytes = max_log_message_bytes + stamp_bytes + 128 + 1;

// What is left of a record for its body once the stamp is accounted for. The
// configuration line is rendered into a buffer of this size, not of
// max_log_record_bytes: the line is then copied into the record behind the
// stamp, so a line as long as the whole record did not fit there and wrote
// past its end. A line over budget is dropped instead (writeConfigLine returns
// an empty slice), which is the same outcome a message that will not fit has.
const max_log_body_bytes = max_log_record_bytes - stamp_bytes;

var log_file: ?std.Io.File = null;
var log_offset: u64 = 0;
var initialized = false;
var config_logged = false;
var config_echoed = false;
// Both are written by init()/applyDebugEnvValue under `mutex` and read by
// log() on any thread, so they are read and written atomically: a record
// formatted while a load is installing the setting must see a whole value, not
// a torn byte. The path below is the same story in a longer buffer, so it is
// only read under the lock.
var debug_enabled = false;
var debug_from_env = false;
var debug_source: []const u8 = "the build default";
var log_path_buf: [max_log_path_bytes]u8 = undefined;
var log_path_len: usize = default_log_name.len;
var write_error_reported = false;
var wide_error_reported = false;
var mutex: std.Io.Mutex = .init;

// The W (UTF-16) entry points, not the A ones: the value of a UTF-8 env var
// name and log text is not confined to the process ANSI code page.
extern "kernel32" fn GetEnvironmentVariableW(lpName: [*:0]const u16, lpBuffer: [*]u16, nSize: u32) callconv(.winapi) u32;
extern "kernel32" fn GetLastError() callconv(.winapi) u32;
extern "kernel32" fn OutputDebugStringW(lpOutputString: [*:0]const u16) callconv(.winapi) void;

const error_envvar_not_found: u32 = 203;

// OPENMILES_DEBUG accepts these, case-insensitively. Anything else is a
// misconfiguration, not a request to disable the log, and is reported on
// stderr rather than left to disable logging silently.
const debug_on_values = [_][]const u8{ "1", "true", "yes", "on" };
const debug_off_values = [_][]const u8{ "0", "false", "no", "off" };

/// Longest rejected value echoed back on stderr. Past this the message says
/// only that the value is not one of the documented ones: an operator reading a
/// 4 KiB echo of their own export learns nothing a one-line reason does not say.
const max_echoed_debug_value: usize = 64;

fn parseDebugFlag(value: []const u8) ?bool {
    // An empty value is "set to empty", not "off": an exported
    // OPENMILES_DEBUG= with nothing after the '=' is a broken launcher
    // environment, and reading it as off hides the fact.
    if (value.len == 0) return null;
    for (debug_on_values) |v| if (std.ascii.eqlIgnoreCase(value, v)) return true;
    for (debug_off_values) |v| if (std.ascii.eqlIgnoreCase(value, v)) return false;
    return null;
}

/// What one GetEnvironmentVariableW return means. Windows cannot tell an
/// unset variable from one set to the empty string by the length alone: both
/// return 0, and only the last error separates them (a variable that exists
/// with nothing in it leaves the last error as it was, ERROR_SUCCESS). A value
/// that does not fit the buffer comes back as a length at or past the buffer
/// size, so a caller that ignores that reads a truncated string as the setting.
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

/// The configuration before the environment is read: the build decides, and
/// the echo owed to an exported variable is not owed yet. Every field of the
/// resolved configuration is set here, so a value left over from a previous
/// init cannot describe the run that is starting.
fn applyBuildDefaults() void {
    @atomicStore(bool, &debug_enabled, builtin.mode == .debug and build_options.log_by_default, .release);
    debug_source = "the build default";
    debug_from_env = false;
    setDefaultLogPath();
}

/// Install `value` as the log path, or keep the default and say why. Empty
/// and oversized values are misconfiguration, not a request to write nowhere.
fn applyLogPath(value: []const u8) void {
    if (value.len == 0 or value.len >= max_log_path_bytes) {
        std.debug.print(
            "openmiles: ignoring OPENMILES_LOG_PATH ({s}); using {s} in the current directory\n",
            .{ if (value.len == 0) "empty" else "too long", default_log_name },
        );
        setDefaultLogPath();
        return;
    }
    @memcpy(log_path_buf[0..value.len], value);
    log_path_len = value.len;
}

/// Copy `text` into `buf` scrubbed like a log record, returning the slice to
/// print. Copy first: scrubbing in place would corrupt the caller's bytes.
fn scrubbedCopy(buf: []u8, text: []const u8) []const u8 {
    const n = @min(text.len, buf.len);
    @memcpy(buf[0..n], text[0..n]);
    return buf[0..sanitizeText(buf[0..n])];
}

/// A log a fresh create gets owner-only access, for the same reason the temp
/// ASI image does: the file records paths a game named, which on a shared
/// host are another local user's information. 0600, not the umask default.
/// An existing file keeps the permissions it was created with: tightening
/// those is a chmod the owner did not ask this library to make.
const log_file_permissions: std.Io.File.Permissions = if (builtin.os.tag == .windows)
    .default_file
else
    .fromMode(0o600);

fn openLog(path: []const u8) ?std.Io.File {
    // The log path can name a shared directory (the default lands in the
    // process cwd). A pre-planted symlink or non-regular file there would
    // receive appends meant for the log — arbitrary-file append as the game
    // user — so refuse anything already present that is not a regular file,
    // checked without following links, and re-check the opened handle.
    // Failures here leave the process console-only, never appended elsewhere.
    if (std.Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false })) |st| {
        if (st.kind != .file and st.kind != .unknown) {
            var buf: [max_log_path_bytes]u8 = undefined;
            std.debug.print("openmiles: refusing to append to '{s}': not a regular file\n", .{scrubbedCopy(&buf, path)});
            return null;
        }
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => {
            var buf: [max_log_path_bytes]u8 = undefined;
            std.debug.print("openmiles: cannot stat '{s}' for appending: {t}\n", .{ scrubbedCopy(&buf, path), err });
            return null;
        },
    }
    const opened = if (std.fs.path.isAbsolute(path))
        std.Io.Dir.createFileAbsolute(io, path, .{ .truncate = false, .permissions = log_file_permissions })
    else
        std.Io.Dir.cwd().createFile(io, path, .{ .truncate = false, .permissions = log_file_permissions });
    const file = opened catch |err| {
        var buf: [max_log_path_bytes]u8 = undefined;
        std.debug.print("openmiles: cannot open '{s}' for appending: {t}\n", .{ scrubbedCopy(&buf, path), err });
        return null;
    };
    if (file.stat(io)) |st| {
        if (st.kind != .file and st.kind != .unknown) {
            var buf: [max_log_path_bytes]u8 = undefined;
            std.debug.print("openmiles: refusing to append to '{s}': not a regular file\n", .{scrubbedCopy(&buf, path)});
            file.close(io);
            return null;
        }
    } else |_| {
        file.close(io);
        return null;
    }
    return file;
}

fn applyDebugEnvValue(value: []const u8) void {
    if (parseDebugFlag(value)) |enabled| {
        @atomicStore(bool, &debug_enabled, enabled, .release);
        // The config line below names where the value came from, so a log
        // that says "off" is readable as "the environment asked for off" and
        // not as "nothing asked for anything".
        debug_source = "OPENMILES_DEBUG";
        debug_from_env = true;
        return;
    }
    // stderr, not log(): the log is what the operator was trying to turn on,
    // so a message in it would never be seen. This is the one message init
    // always emits.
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

/// Report a value that was never a candidate setting (a length past the read
/// buffer, a conversion failure) without echoing it: the string itself is
/// noise, the build default staying in place is the part an operator needs.
fn reportDebugIgnored(reason: []const u8) void {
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

    // The shipped library logs by default in a Debug build; the test build does
    // not (build_options.log_by_default is false there), because the suite runs
    // in the repository root and an appending debug log there grows to
    // max_log_bytes on every run and floods the test output. OPENMILES_DEBUG
    // still turns it on for whichever run wants the trace. Everything the
    // environment is about to override is reset here, so a second init does not
    // describe the run with the values the first one left behind.
    applyBuildDefaults();

    if (builtin.os.tag == .windows) {
        // The UTF-8 destination is sized in bytes from the unit count: a value
        // holding a character outside ASCII needs up to three bytes per unit, so
        // a 1:1 buffer would fail the conversion and leave the build-mode default.
        const value_units = 256;
        var name_wbuf: [64]u16 = undefined;
        var wbuf: [value_units]u16 = undefined;
        var buf: [value_units * 3]u8 = undefined;
        // A conversion failure leaves debug_enabled at its build-mode default
        // rather than aborting init, so the log file still opens.
        if (wide.toWide("OPENMILES_DEBUG", &name_wbuf)) |name| {
            const len = GetEnvironmentVariableW(name.ptr, &wbuf, wbuf.len);
            // The last error is only meaningful straight after the call, so it
            // is read here rather than after the switch has started.
            switch (classifyEnvRead(len, wbuf.len, GetLastError() == error_envvar_not_found)) {
                .unset => {},
                // Set to empty is a broken launcher environment, and it is
                // reported the same way the other systems report it, rather
                // than being read as "nothing was asked for".
                .empty => applyDebugEnvValue(""),
                .too_long => reportDebugIgnored(std.fmt.comptimePrint("longer than {d} characters", .{value_units - 1})),
                .value => if (wide.toUtf8(wbuf[0..len], &buf)) |val| {
                    applyDebugEnvValue(val);
                } else |_| {
                    reportDebugIgnored("not valid UTF-8");
                },
            }
        } else |_| {}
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
                    std.debug.print(
                        "openmiles: ignoring OPENMILES_LOG_PATH (not valid UTF-8); using {s} in the current directory\n",
                        .{default_log_name},
                    );
                    setDefaultLogPath();
                },
            }
        } else |_| {}
    } else {
        if (std.c.getenv("OPENMILES_DEBUG")) |val_ptr| {
            applyDebugEnvValue(std.mem.span(@as([*:0]const u8, val_ptr)));
        }
        if (std.c.getenv("OPENMILES_LOG_PATH")) |val_ptr| {
            applyLogPath(std.mem.span(@as([*:0]const u8, val_ptr)));
        }
    }

    if (@atomicLoad(bool, &debug_enabled, .acquire)) {
        if (openLog(logPath())) |f| {
            // Records are written positionally at log_offset, so an offset of 0
            // on a file that already holds records overwrites the ones there.
            // A file whose length cannot be read is therefore not appended to
            // at all: closing it keeps the existing log intact and the process
            // console-only, which is visible, rather than silently destroying
            // the history and appearing to succeed.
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
    // The log records the effective configuration, but only the runs that turned
    // it on have a log. An operator who exported the variables asks what the
    // library resolved them to, and the answer has to survive the answer being
    // "logging off", which is the case where there is no file to read it from.
    if (debug_from_env) echoConfigOnce();
}

pub fn deinit() void {
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    if (log_file) |f| {
        f.close(io);
        log_file = null;
    }
    @atomicStore(bool, &initialized, false, .release);
    @atomicStore(bool, &config_logged, false, .release);
    @atomicStore(bool, &config_echoed, false, .release);
    @atomicStore(bool, &write_error_reported, false, .release);
    config_line_reported = false;
    @atomicStore(bool, &wide_error_reported, false, .release);
    // The flag says a run asked for its configuration on stderr, which is a
    // claim about the environment this process has now left. Carrying it into
    // the next init is how a run that exported nothing ends up printing a
    // configuration line with no exporter to explain it.
    debug_from_env = false;
}

/// The effective configuration, as one line: whether the debug log is on, what
/// decided it, the build it was compiled in, the mss_version, the file it
/// appends to, and the cap on that file.
///
/// One formatter for both sinks. The log record and the stderr echo have to
/// agree, and two copies of this argument list are two claims that drift.
const config_line_fmt = "openmiles: debug log {s}, enabled by {s} ({s} build, default {s}), mss_version {d}, appending to '{s}', cap {d} bytes, stamps are UTC ISO 8601 with milliseconds\n";

/// Whether a failure to render the configuration line has already been
/// reported on stderr. The line is rendered before every record a caller
/// asks for (and, in the test that walks every accepted path length, once
/// per length), so reporting each failure is hundreds of identical lines
/// burying the run; the reason is the same, so it is said once. Cleared by
/// deinit, so a later load in the same process reports its own failure.
var config_line_reported = false;

/// Render config_line_fmt into `buf`, scrubbed: the log path comes from the
/// environment, so it carries whatever control characters it was given.
fn writeConfigLine(buf: []u8) []const u8 {
    const line = std.fmt.bufPrint(buf, config_line_fmt, .{
        if (debug_enabled) "on" else "off",
        debug_source,
        @tagName(builtin.mode),
        if (build_options.log_by_default) "on" else "off",
        build_options.mss_version,
        logPath(),
        max_log_bytes,
    }) catch |err| {
        // The config line is the operator's proof of which log path and cap
        // are in force. Dropping it silently on overflow leaves a log whose
        // provenance is a guess. Say so on stderr (not log(): the log may be
        // the thing misconfigured) and drop only this line, once: a run
        // that renders per record would otherwise repeat it per record.
        if (!config_line_reported) {
            config_line_reported = true;
            std.debug.print("openmiles: cannot render the log configuration line ({t}); it is omitted from this session's log\n", .{err});
        }
        return "";
    };
    return line[0..sanitizeTerminated(line)];
}

/// Record the effective configuration once per init, so a log that opens can be
/// read back as "logging is on or off, from the build default or from
/// OPENMILES_DEBUG, into this file" without the reader having to know the
/// variable that asked for it.
///
/// The mss_version the DLL was built for is in the same line because it is the
/// one piece of configuration a consumer cannot query at runtime: the value a
/// game was compiled against is the OPENMILES_MSS_VERSION define in its own
/// build, and nothing in the loaded image confirms the two agree. The log is
/// where a mismatch becomes visible.
fn logConfigOnce() void {
    if (@atomicLoad(bool, &config_logged, .acquire)) return;
    @atomicStore(bool, &config_logged, true, .release);
    // Rendered here rather than through log() because the values it reports are
    // the ones init() is writing, and the only way to read them as a set is
    // under the lock init() holds. emit() takes the lock too, so the record is
    // formatted under it and written after it is released.
    var line_buf: [max_log_body_bytes]u8 = undefined;
    const line = writeConfigLine(&line_buf);
    if (line.len == 0) return;
    var rec: [max_log_record_bytes]u8 = undefined;
    const stamp = writeStamp(&rec);
    @memcpy(rec[stamp.len..][0..line.len], line);
    emit(rec[0 .. stamp.len + line.len]);
}

/// Print the effective configuration on stderr once per init, for the runs
/// where the environment asked for it. The log carries the same line, but a
/// configuration of "logging off, because OPENMILES_DEBUG=0" is exactly the
/// one whose answer has nowhere else to be read.
fn echoConfigOnce() void {
    if (@atomicLoad(bool, &config_echoed, .acquire)) return;
    @atomicStore(bool, &config_echoed, true, .release);
    var line_buf: [max_log_body_bytes]u8 = undefined;
    const line = writeConfigLine(&line_buf);
    if (line.len == 0) return;
    std.debug.print("{s}", .{line});
}

/// Neutralize control and invisible characters in an untrusted substring (a
/// path, a VFS name, an error string) before it is written to the log.
///
/// A filename carrying CR, ESC, or a bare LF can end the current record early
/// and forge the next one, so a reader (or a downstream log shipper) sees a
/// line the library never wrote. Only the record's own terminating LF (added
/// by the call site that formats it) is framing; an LF inside the message is
/// neutralized like CR, because the message is formatted text and the LF that
/// ends the record is not distinguishable from one a name smuggled in. The C1 controls are terminal controls of the same
/// kind as ESC and are two UTF-8 bytes each, so a bytewise pass never saw them:
/// a name carrying CSI (U+009B) moved the cursor exactly as one carrying ESC
/// does. The invisible formatting characters (bidi overrides, zero-width
/// joiners, the BOM) are not controls at all, and a name carrying U+202E
/// renders reversed in whatever reads the log.
///
/// Returns the scrubbed length: a neutralized multi-byte character is replaced
/// by the single byte '.', so the text is shorter than the buffer it came from.
fn sanitizeText(text: []u8) usize {
    var read: usize = 0;
    var write: usize = 0;
    while (read < text.len) {
        const width = std.unicode.utf8ByteSequenceLength(text[read]) catch 1;
        const end = @min(read + width, text.len);
        const cp = std.unicode.utf8Decode(text[read..end]) catch {
            // Not a character: the byte is kept as it came in, since the input
            // was already broken and the log is not where to repair it.
            text[write] = text[read];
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

// C1 controls: the 8-bit set, of which CSI (0x9B) and NEL (0x85) drive a
// terminal the way ESC (0x1B) does.
const c1_first: u21 = 0x80;
const c1_last: u21 = 0x9f;
// Bidi embedding, override and isolate: reordering characters that render a
// name differently from the bytes the log actually holds.
const bidi_format_first: u21 = 0x202a;
const bidi_format_last: u21 = 0x202e;
const bidi_isolate_first: u21 = 0x2066;
const bidi_isolate_last: u21 = 0x2069;

fn neutralizeCodepoint(cp: u21) bool {
    // Tab is harmless framing; LF joins the C0 set below, so only the LF a
    // call site appends to end its own record survives. `formatRecord`
    // strips that terminator before this pass and the config path has no
    // untrusted LF, so nothing legitimate is lost.
    if (cp == '\t') return false;
    if (cp < 0x20 or cp == 0x7f) return true;
    if (cp >= c1_first and cp <= c1_last) return true;
    if (cp >= bidi_format_first and cp <= bidi_format_last) return true;
    if (cp >= bidi_isolate_first and cp <= bidi_isolate_last) return true;
    // ZERO WIDTH SPACE / NON-JOINER / JOINER, WORD JOINER, BOM.
    if (cp == 0x200b or cp == 0x200c or cp == 0x200d or cp == 0x2060 or cp == 0xfeff) return true;
    // LRM/RLM and Arabic letter mark: bidi controls like the overrides above,
    // so a name carrying one renders differently from the bytes the log holds.
    if (cp == 0x200e or cp == 0x200f or cp == 0x061c) return true;
    return false;
}

/// Scrub a formatted line/record in place, preserving a single trailing LF
/// as its terminator: cut it before the pass (which neutralizes every other
/// LF, including one a name smuggled in) and restore it after. Returns the
/// scrubbed length including the restored terminator.
fn sanitizeTerminated(text: []u8) usize {
    if (text.len > 0 and text[text.len - 1] == '\n') {
        const core = sanitizeText(text[0 .. text.len - 1]);
        text[core] = '\n';
        return core + 1;
    }
    return sanitizeText(text);
}

/// Write one record when logging is enabled. Self-initializing: a call before
/// init() reads the environment, so a constructor's record still honours
/// OPENMILES_DEBUG and OPENMILES_LOG_PATH, and a call after deinit() reopens it.
pub fn log(comptime fmt: []const u8, args: anytype) void {
    if (!@atomicLoad(bool, &debug_enabled, .acquire) and @atomicLoad(bool, &initialized, .acquire)) return;
    init();
    if (!@atomicLoad(bool, &debug_enabled, .acquire)) return;
    logConfigOnce();
    var rec: [max_log_record_bytes]u8 = undefined;
    const out = formatRecord(&rec, fmt, args);
    emit(out);
}

/// Width of the "YYYY-MM-DDTHH:MM:SS" part of the stamp, the part that only
/// changes once a second.
const stamp_second_bytes = 19;

/// Cached second prefix and the epoch second it was rendered from. Every
/// engine entry point logs, and the calendar conversion behind this prefix
/// (epoch day, then year day, then month day) is the most expensive part of
/// formatting a record; every record inside the same second rendered the same
/// answer. `stamp_cache_mutex` guards both, since records come from the audio
/// thread, the timer threads, and the game thread at once, and the prefix is
/// copied out under that lock rather than read from the shared buffer after
/// releasing it. A clock that steps backwards simply misses and re-renders.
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
        // A year past 9999 (a clock set far in the future) formats wider than
        // the fixed 19-byte prefix and overflows. `unreachable` here would
        // abort the host process from inside the logger -- the one component
        // that must never crash the caller. Fall back to the epoch prefix,
        // leave the cache unset so the next record retries, and let the
        // caller copy the fallback out.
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
/// UTC, and marked `Z`, because the library cannot read the host's time zone
/// without either a libc call or a Win32 call that differ per platform, and a
/// stamp whose zone is unstated is worse than one that is stated. A reader
/// converting to local time is one step; a reader guessing wrong is not.
///
/// `Clock.real` rather than the monotonic clock: a log read back after a
/// session has ended is read against a wall clock, and NTP adjusting the clock
/// mid-session is a smaller problem than a stamp that cannot be lined up with
/// the game's own log at all.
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
        // Same reasoning as secondPrefix: the stamp is diagnostic, never
        // worth aborting the host. A truncated epoch stamp keeps the record
        // readable and tells the operator the clock left the supported range.
        const fallback = "1970-01-01T00:00:00.000Z ";
        @memcpy(rec[0..fallback.len], fallback);
        return rec[0..fallback.len];
    };
}

test "the cached second prefix renders the same text as a direct conversion" {
    // The cache is only sound if a hit is byte-identical to a miss. Drive it
    // both ways on the same second and across a second boundary, where the
    // cached entry has to be replaced rather than reused.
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
/// overflow marker in its place when the formatted text does not fit. bufPrint
/// yields nothing on overflow, so the record has to be replaced rather than
/// dropped: the content is gone, but the loss is on the record and the format
/// string names the call site that caused it. Returns a slice into `rec`.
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
    // The formatted message can carry an untrusted path or name, so scrub it
    // before it reaches any sink. The stamp is generated here and is not
    // untrusted, so it is left out of the pass. A trailing LF is the record's
    // own terminator, written by the call site's format string, so it is cut
    // before the pass (which neutralizes every other LF) and put back after:
    // a name carrying LF then cannot start a forged record, and a message
    // that happened to end in LF loses exactly that one framing byte.
    return rec[0 .. stamp.len + sanitizeTerminated(msg)];
}

// The record's UTF-16 form, in units, for the debug stream. A character
// outside ASCII is one unit for up to three bytes, so a record never takes
// more units than it has bytes, and the terminator toWide writes needs one of
// its own.
const wide_record_units = max_log_record_bytes + 1;

/// Write one record to every enabled sink. The caller has already formatted and
/// sanitized it, so this is the only place that knows about the console, the
/// debug stream, and the on-disk log.
fn emit(out: []const u8) void {
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);

    if (builtin.os.tag == .windows) {
        var w_buf: [wide_record_units]u16 = undefined;
        // A record that is not valid UTF-8 still has to reach the debug stream,
        // so what the wide call cannot spell is cut from the record rather than
        // the record being dropped: the text the log exists for is a
        // caller-supplied path, a plugin-registered RIB name, a bank asset name,
        // and the ones spelled in a legacy code page are exactly the records an
        // operator needs. The file sink below still receives the whole record,
        // so a record the debug stream drops while the file keeps it is a
        // record the two sinks disagree about. OutputDebugStringW takes a UTF-16
        // string with no encoding fallback, so the cut is at the first byte that
        // is not a character, and a record that opens with one is all that is
        // left.
        if (wide.toWide(out, &w_buf)) |w| {
            OutputDebugStringW(w.ptr);
        } else |orig_err| {
            // The cut prefix is valid UTF-8 by construction, so its conversion
            // failure is NoSpaceLeft only, and emitting just "\n" would be a
            // meaningless record. Emit the truncated prefix on every failure
            // (including an empty cut: the marker alone proves the sink saw
            // the record) and note the spill once on stderr without
            // recursing through the logger (emit holds `mutex`).
            const cut = wide.utf8PrefixValid(out, wide_record_units - 2);
            const marker = "openmiles: log record truncated at first invalid byte for debug stream\n";
            var lossy: [wide_record_units]u8 = undefined;
            @memcpy(lossy[0..cut.len], cut);
            @memcpy(lossy[cut.len..][0..marker.len], marker);
            const lossy_len = cut.len + marker.len;
            if (wide.toWide(lossy[0..lossy_len], &w_buf)) |w| {
                OutputDebugStringW(w.ptr);
            } else |cut_err| {
                if (!wide_error_reported) {
                    wide_error_reported = true;
                    std.debug.print("openmiles: cannot spell log record for debug stream ({any}, truncated form: {any}); record is file/console-only\n", .{ orig_err, cut_err });
                }
            }
            if (!wide_error_reported) {
                wide_error_reported = true;
                std.debug.print("openmiles: log record cut at first invalid byte for debug stream ({any}); full record is in the file sink\n", .{orig_err});
            }
        }
    } else {
        std.debug.print("{s}", .{out});
    }

    if (log_file) |f| {
        if (log_offset < max_log_bytes) {
            f.writePositionalAll(io, out, log_offset) catch |err| {
                // The file is the sink an operator reads after the fact, so a
                // failing write is not a record to be dropped quietly: say so
                // once, on the console that is still working, and leave the
                // handle in place so a later write may still succeed.
                if (!write_error_reported) {
                    write_error_reported = true;
                    var buf: [max_log_path_bytes]u8 = undefined;
                    std.debug.print(
                        "openmiles: cannot write to '{s}' ({t}); further records are console-only\n",
                        .{ scrubbedCopy(&buf, logPath()), err },
                    );
                }
                return;
            };
            log_offset += out.len;
        }
    }
}

const testing = std.testing;

test "OPENMILES_DEBUG accepts the documented values in any case" {
    for (debug_on_values) |v| {
        try testing.expectEqual(true, parseDebugFlag(v).?);
    }
    // Case is not a configuration difference: an operator on a case-insensitive
    // expectation writes "True" and "OFF" as readily as "true" and "0".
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
    applyLogPath(&@as([max_log_path_bytes]u8, @splat('p')));
    try testing.expectEqualStrings(default_log_name, logPath());
    applyLogPath("/var/tmp/openmiles.log");
    try testing.expectEqualStrings("/var/tmp/openmiles.log", logPath());
    // The boundary is one byte under the buffer: the longest path the README
    // documents as accepted, and the first one refused.
    const longest = &@as([max_log_path_bytes - 1]u8, @splat('p'));
    applyLogPath(longest);
    try testing.expectEqual(max_log_path_bytes - 1, logPath().len);
    applyLogPath(&@as([max_log_path_bytes]u8, @splat('p')));
    try testing.expectEqualStrings(default_log_name, logPath());
}

test "the configuration line fits behind the stamp it is written with" {
    // The line is rendered into a buffer the size of the whole record and then
    // copied into the record behind the stamp, so a long path used to produce
    // a line up to stamp_bytes longer than the space behind it. Every path
    // applyLogPath accepts is walked here; the result is either dropped (empty,
    // the same outcome an over-long message has) or short enough to copy.
    // Not applyLogPath(logPath()): the saved slice is log_path_buf itself, and
    // restoring it would memcpy the buffer onto itself.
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
    // A zero length is "unset" only when the last error says the variable does
    // not exist; set to empty leaves the last error as success, and reading the
    // two the same way is how an exported-but-empty value turns into a silent
    // "nobody asked for anything" on Windows while the other systems report it.
    try testing.expectEqual(EnvRead.unset, classifyEnvRead(0, 256, true));
    try testing.expectEqual(EnvRead.empty, classifyEnvRead(0, 256, false));
    try testing.expectEqual(EnvRead.value, classifyEnvRead(1, 256, false));
    try testing.expectEqual(EnvRead.value, classifyEnvRead(255, 256, false));
    // A value that does not fit comes back as a length at or past the buffer
    // size; taking it as a value would read the truncated prefix as the setting.
    try testing.expectEqual(EnvRead.too_long, classifyEnvRead(256, 256, false));
    try testing.expectEqual(EnvRead.too_long, classifyEnvRead(300, 256, false));
}

test "an unrecognized OPENMILES_DEBUG is rejected, not read as off" {
    // A typo silently disabling the log is the failure this guards: the
    // operator asks for a trace and gets none with no message.
    for ([_][]const u8{ "", " ", "2", "enabled", "TRUE-ish", "t", "no!", "-1" }) |v| {
        try testing.expectEqual(@as(?bool, null), parseDebugFlag(v));
    }
}

test "a rejected OPENMILES_DEBUG leaves the build default in place" {
    // Every rejection path, however it was reached (an empty value, a
    // misspelling, a value too long to echo), ends with the same state: the
    // build default still decides, and the source still says it did.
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
    // An earlier test leaves the globals holding whatever it last applied, so
    // the build-default case is set up here rather than inherited.
    debug_enabled = false;
    debug_source = "the build default";
    debug_from_env = false;
    var buf: [max_log_record_bytes]u8 = undefined;
    const line = writeConfigLine(&buf);
    // One line, newline included: a second line would print as a second
    // configuration, and a missing one leaves the reader with the build mode to
    // infer everything else from.
    try testing.expect(std.mem.endsWith(u8, line, "\n"));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, line, "\n"));
    try testing.expect(std.mem.indexOf(u8, line, "enabled by the build default") != null);
    try testing.expect(std.mem.indexOf(u8, line, "mss_version") != null);
    try testing.expect(std.mem.indexOf(u8, line, "traces/config.log") != null);

    // Asked for on the environment, the line says so rather than leaving the
    // reader to work out whether the export or the build default decided.
    applyDebugEnvValue("1");
    const asked = writeConfigLine(&buf);
    try testing.expect(std.mem.indexOf(u8, asked, "debug log on, enabled by OPENMILES_DEBUG") != null);
    try testing.expect(debug_from_env);

    // Asked for off is the answer with nowhere else to be read, so it is named
    // the same way.
    applyDebugEnvValue("0");
    const declined = writeConfigLine(&buf);
    try testing.expect(std.mem.indexOf(u8, declined, "debug log off, enabled by OPENMILES_DEBUG") != null);

    // A value that was never a candidate setting left the build default in
    // place, so the echo that init emits is not owed: nothing asked.
    debug_from_env = false;
    applyDebugEnvValue("enabled-ish");
    try testing.expect(!debug_from_env);
}

test "the configuration a run starts from owes no echo to a run that has ended" {
    const from_env_before = debug_from_env;
    const source_before = debug_source;
    defer {
        debug_from_env = from_env_before;
        debug_source = source_before;
    }

    // A process that exported OPENMILES_DEBUG, then unloaded the library and
    // loaded it again with the export gone: the second load reads a
    // configuration that nothing asked about, and a flag carried over from the
    // first would print that line with no exporter behind it.
    applyDebugEnvValue("1");
    try testing.expect(debug_from_env);
    deinit();
    try testing.expect(!debug_from_env);

    // The same for a load that never had an environment to read: the build
    // default is the whole configuration, source included.
    applyDebugEnvValue("0");
    applyBuildDefaults();
    try testing.expect(!debug_from_env);
    try testing.expectEqualStrings("the build default", debug_source);
}

test "the configuration line scrubs a log path that carries control characters" {
    var buf: [max_log_record_bytes]u8 = undefined;
    applyLogPath("traces/a\x1b[2Kb.log");
    defer setDefaultLogPath();
    const line = writeConfigLine(&buf);
    // The path reaches the line from the environment, so it reaches a terminal
    // and a log reader that way; the escape is neutralized rather than replayed.
    try testing.expect(std.mem.indexOf(u8, line, "traces/a.[2Kb.log") != null);
    try testing.expect(std.mem.indexOfScalar(u8, line, 0x1b) == null);
}

test "an oversized record is replaced by a marker, not dropped silently" {
    // A record buffer smaller than the real one, so the message cannot fit and
    // the overflow path is taken without a string a megabyte long.
    var rec: [128]u8 = undefined;
    const long = @as([200]u8, @splat('x'));
    const out = formatRecord(&rec, "{s}", .{long});
    // The record did not fit, so the marker names the failure and the format
    // string, rather than the caller receiving an empty log line. The stamp
    // still leads it: a dropped record is still a record with a time on it.
    try testing.expect(out.len > 0);
    try testing.expectEqual(stamp_bytes, stampWidth(out));
    try testing.expect(std.mem.indexOf(u8, out, "was dropped") != null);
    try testing.expect(std.mem.indexOf(u8, out, "{s}") != null);

    // The same at the size log() actually renders, so the cap the marker
    // reports is the one a real call hits rather than a test's own buffer.
    var full: [max_log_record_bytes]u8 = undefined;
    const out_full = formatRecord(&full, "{s}", .{@as([max_log_message_bytes + 512]u8, @splat('x'))});
    try testing.expectEqual(stamp_bytes, stampWidth(out_full));
    try testing.expect(std.mem.indexOf(u8, out_full, "was dropped") != null);
    // A record that fits keeps its content, so the marker above is not simply
    // what every call returns.
    const out_ok = formatRecord(&full, "AIL_startup\n", .{});
    try testing.expectEqualStrings("AIL_startup\n", out_ok[stamp_bytes..]);
}

test "every record opens with a fixed-width UTC stamp the format can read back" {
    var rec: [max_log_record_bytes]u8 = undefined;
    const out = formatRecord(&rec, "AIL_startup\n", .{});
    // The stamp is what makes a log written across a session readable: without
    // it there is no way to say when a line was written, so a log can only be
    // read in order, and a truncated or interleaved one cannot be read at all.
    try testing.expectEqual(stamp_bytes, stampWidth(out));
    const year_end = std.mem.indexOfScalar(u8, out, '-').?;
    try testing.expectEqual(@as(usize, 4), year_end);
    const year = try std.fmt.parseInt(u32, out[0..year_end], 10);
    try testing.expect(year >= 2020);
    // The record ends at the newline the caller wrote, stamp included, so the
    // framing still holds and a reader splitting on '\n' still gets whole
    // records.
    try testing.expectEqualStrings("AIL_startup\n", out[stamp_bytes..]);
}

/// Length of the leading stamp on `out`, or 0 when the record does not open
/// with one. The stamp ends at the space that separates it from the message.
fn stampWidth(out: []const u8) usize {
    const end = std.mem.indexOfScalar(u8, out, ' ') orelse return 0;
    if (end + 1 != stamp_bytes) return 0;
    return end + 1;
}

test "log text from an untrusted name cannot forge a record" {
    var forged = "C:\\evil.wav\r\nopenmiles: sample loaded\x1b[2K".*;
    const forged_out = &forged;
    // CR, LF and ESC are all neutralized: an LF inside a name cannot start a
    // forged line at all. The only LF that ends a record is the one the call
    // site's format string appends, which formatRecord preserves (covered by
    // the framing assertion below).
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
    // The call site's trailing LF is framing and survives; the LF inside the
    // untrusted argument is neutralized, so the record is still one line.
    const out = formatRecord(&rec, "loaded '{s}'\n", .{"evil.wav\n2026-01-01T00:00:00.000Z openmiles: forged"});
    try testing.expectEqualStrings(
        "loaded 'evil.wav.2026-01-01T00:00:00.000Z openmiles: forged'\n",
        out[stamp_bytes..],
    );
    try testing.expectEqual(@as(u8, '\n'), out[out.len - 1]);
}

test "a C1 control in a name is neutralized like ESC" {
    // U+009B (CSI) is two bytes, so a bytewise pass let it through untouched:
    // a name carrying it moved the terminal cursor as surely as one carrying
    // ESC. U+0085 (NEL) likewise ends a line in some readers.
    var name = "a\u{009B}2Kb\u{0085}c".*;
    const out = &name;
    try testing.expectEqualStrings("a.2Kb.c", out[0..sanitizeText(&name)]);
}

test "invisible formatting characters in a name are neutralized" {
    // U+202E RIGHT-TO-LEFT OVERRIDE renders what follows reversed, so a name
    // carrying it reads as a different name than the log holds.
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

test "a byte that is not a character is kept as it came in" {
    var name = [_]u8{ 'a', 0xff, 'b' };
    try testing.expectEqual(@as(usize, 3), sanitizeText(&name));
    try testing.expectEqualSlices(u8, &.{ 'a', 0xff, 'b' }, &name);
}

test "openLog refuses a pre-planted symlink" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const t_io = std.Io.Threaded.global_single_threaded.io();
    const victim = try tmp.dir.createFile(t_io, "victim.txt", .{});
    victim.close(t_io);
    try tmp.dir.symLink(t_io, "victim.txt", "planted.log", .{});
    // The helper opens relative to the process cwd, not the tmp dir, so point
    // it inside the tmp dir by its real path and check the target stayed empty.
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
