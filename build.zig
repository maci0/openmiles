const std = @import("std");
const builtin = @import("builtin");

/// Every -Dmss-version value, in help-text and rejection-message order. The
/// encoded column is the packed major*10+minor form passed to src/mss.h as
/// OPENMILES_MSS_VERSION; spelled out, not computed, because a computed
/// message is a build failure to reproduce and the short list reads as a table.
const mss_version_map = [_]struct { k: []const u8, v: u16 }{
    .{ .k = "3", .v = 30 },   .{ .k = "4", .v = 40 },
    .{ .k = "5", .v = 50 },   .{ .k = "6", .v = 66 },
    .{ .k = "6.0", .v = 60 }, .{ .k = "6.1", .v = 61 },
    .{ .k = "6.5", .v = 65 }, .{ .k = "6.6", .v = 66 },
    .{ .k = "7", .v = 70 },   .{ .k = "8", .v = 80 },
    .{ .k = "9", .v = 90 },
};

/// Join the map's accepted values with commas for help and rejection messages.
/// Use a global const because container scope forbids slices into comptime vars.
const mss_version_help_buf: [mss_version_map.len * 8]u8 = blk: {
    var buf: [mss_version_map.len * 8]u8 = @splat(0);
    var n: usize = 0;
    for (mss_version_map, 0..) |m, i| {
        if (i != 0) {
            buf[n] = ',';
            n += 1;
        }
        @memcpy(buf[n..][0..m.k.len], m.k);
        n += m.k.len;
    }
    break :blk buf;
};
const mss_version_help: []const u8 = std.mem.trimEnd(u8, mss_version_help_buf[0..], "\x00");

/// Map an MSS version string to the packed major*10+minor encoding.
fn parseMssVersion(s: []const u8) ?u16 {
    for (mss_version_map) |m| {
        if (std.mem.eql(u8, s, m.k)) return m.v;
    }
    return null;
}

/// Read a quoted build.zig.zon field at configure time. On read failure,
/// return empty; callers that require the field fail fast on empty rather
/// than silently building with a wrong value.
fn zonField(b: *std.Build, marker: []const u8) []const u8 {
    const io = b.graph.io;
    // Use b.root's Cache.Path (build root or fetched dependency tree).
    // Path.openFile joins its handle and sub_path. A dependency's cwd is the
    // consumer's root, which would supply its Zig pin (or skip enforcement)
    // and set build_options.version to its release. Track zon changes to
    // invalidate cached configuration.
    b.dependOnFileContents(b.path("build.zig.zon"));
    var sub: []const u8 = "build.zig.zon";
    if (b.root.sub_path.len != 0) {
        sub = std.fs.path.join(b.allocator, &.{ b.root.sub_path, "build.zig.zon" }) catch return "";
    }
    defer if (sub.ptr != "build.zig.zon".ptr) b.allocator.free(sub);
    const zon = b.root.root_dir.handle.readFileAlloc(io, sub, b.allocator, .limited(64 * 1024)) catch return "";
    const at = std.mem.indexOf(u8, zon, marker) orelse return "";
    const rest = zon[at + marker.len ..];
    const open = std.mem.indexOfScalar(u8, rest, '"') orelse return "";
    const close = std.mem.indexOfScalarPos(u8, rest, open + 1, '"') orelse return "";
    return rest[open + 1 .. close];
}

/// Read the sole project version declaration, build.zig.zon's `.version`
/// (see scripts/check_release_version.py). The tests/ harnesses use
/// build_options and -DTEST_VERSION for --version so they stay current.
/// An unreadable or absent field fails the configure: an empty version baked
/// into TEST_VERSION and the config line would silently misidentify the
/// build instead of failing at startup, unlike the Zig pin beside it.
fn projectVersion(b: *std.Build) []const u8 {
    const v = zonField(b, ".version");
    if (v.len == 0) {
        std.debug.print("error: no .version in build.zig.zon\n", .{});
        std.process.exit(1);
    }
    return v;
}

/// The pinned Zig version from build.zig.zon's `.minimum_zig_version`, in
/// `zig version` format, so build.zig refuses any other compiler on the raw
/// `zig build` path too. Zig enforces that field only as a floor; without
/// this check a newer zig silently ships output no gate compared against the
/// references. `builtin.zig_version` is the compiler running this script.
fn pinnedZigVersion(b: *std.Build) []const u8 {
    return zonField(b, ".minimum_zig_version");
}

/// Format builtin.zig_version as `zig version` does.
fn runningZigVersion(b: *std.Build) []const u8 {
    const v = builtin.zig_version;
    var aw: std.Io.Writer.Allocating = .init(b.allocator);
    defer aw.deinit();
    v.format(&aw.writer) catch return "";
    return aw.writer.buffered();
}

/// Size cap for one source file read while looking for test names, a multiple
/// of the largest file in src/; a bigger file is skipped rather than failing
/// configure over a read limit.
const max_test_scan_bytes: usize = 16 * 1024 * 1024;

/// The number of `test "name"` declarations under src/ whose name contains
/// `filter`, and whether any name matched. Walks the whole tree.
/// Matches as the runner does, but from sources rather than
/// the compiled list, so a rejected filter never costs a build.
fn testNameMatch(b: *std.Build, filter: []const u8) struct { count: usize, want_matched: bool } {
    const io = b.graph.io;
    // Package-root rule as in zonField: under a consumer the cwd's src/ is
    // the wrong tree. Tracked so a cached configuration cannot carry a
    // verdict over a since-changed tree.
    b.dependOnDirectoryContents(b.path("src"));
    var sub: []const u8 = "src";
    if (b.root.sub_path.len != 0) {
        sub = std.fs.path.join(b.allocator, &.{ b.root.sub_path, "src" }) catch return .{ .count = 0, .want_matched = false };
    }
    defer if (sub.ptr != "src".ptr) b.allocator.free(sub);
    var dir = b.root.root_dir.handle.openDir(io, sub, .{ .iterate = true }) catch return .{ .count = 0, .want_matched = false };
    defer dir.close(io);
    var walker = dir.walk(b.allocator) catch |err| {
        std.debug.print("error: cannot walk src/ to check -Dtest-filter: {t}\n", .{err});
        return .{ .count = 0, .want_matched = false };
    };
    defer walker.deinit();
    var unreadable = false;
    var count: usize = 0;
    var want_matched = false;
    while (walker.next(io) catch |err| {
        std.debug.print("error: cannot walk src/ to check -Dtest-filter: {t}\n", .{err});
        return .{ .count = 0, .want_matched = false };
    }) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.basename, ".zig")) continue;
        // Read via the entry's own directory handle: entry.path is relative
        // to the walked directory, not the cwd.
        const src = entry.dir.readFileAlloc(io, entry.basename, b.allocator, .limited(max_test_scan_bytes)) catch |err| {
            switch (err) {
                error.StreamTooLong => continue,
                else => {
                    std.debug.print("error: cannot read '{s}' while checking -Dtest-filter: {t}\n", .{ entry.path, err });
                    unreadable = true;
                    continue;
                },
            }
        };
        defer b.allocator.free(src);
        countTestNames(src, filter, &count, &want_matched);
    }
    if (unreadable) {
        std.debug.print("error: -Dtest-filter scan left a source unread: refusing to report no match over an incomplete scan\n", .{});
        std.process.exit(2);
    }
    return .{ .count = count, .want_matched = want_matched };
}

fn isTestIdentStart(c: u8) bool {
    return (c >= 'A' and c <= 'Z') or (c >= 'a' and c <= 'z') or c == '_';
}

/// True when `rest` (just after `test `) opens an anonymous or decl-ref
/// test: `{` at once, or `<ident> {`. Prose like `test foo` (no brace)
/// does not trip.
fn isAnonTest(rest: []const u8) bool {
    if (rest.len == 0) return false;
    if (rest[0] == '{') return true;
    if (!isTestIdentStart(rest[0])) return false;
    var i: usize = 0;
    while (i < rest.len and (isTestIdentStart(rest[i]) or (rest[i] >= '0' and rest[i] <= '9') or rest[i] == '.')) : (i += 1) {}
    return i < rest.len and rest[i] == ' ' and i + 1 < rest.len and rest[i + 1] == '{';
}

/// Whether a test root collects a test whose name contains `filter`.
/// Reads the root's own import list (plus the hub a listed file names
/// by path, and one list-file follow level, as
/// scripts/filter_roots.py does), then counts names in those files. A
/// root whose list or a listed file cannot be read reports a match:
/// selecting wrong would drop a test a filter named, while compiling
/// both only costs time.
fn rootMatchesFilter(b: *std.Build, root_rel: []const u8, filter: []const u8) bool {
    const io = b.graph.io;
    const src_dir = blk: {
        var sub: []const u8 = "src";
        if (b.root.sub_path.len != 0) {
            sub = std.fs.path.join(b.allocator, &.{ b.root.sub_path, "src" }) catch break :blk null;
        }
        break :blk b.root.root_dir.handle.openDir(io, sub, .{ .iterate = false }) catch break :blk null;
    } orelse return true;
    defer src_dir.close(io);
    const root_src = src_dir.readFileAlloc(io, root_rel, b.allocator, .limited(max_test_scan_bytes)) catch return true;
    defer b.allocator.free(root_src);
    var count: usize = 0;
    var matched = false;
    countTestNames(root_src, filter, &count, &matched);
    if (matched) return true;
    var files: std.ArrayListUnmanaged([]const u8) = .empty;
    defer files.deinit(b.allocator);
    var scan: usize = 0;
    const marker = "@import(\"";
    while (std.mem.indexOfPos(u8, root_src, scan, marker)) |at| {
        const start = at + marker.len;
        const end = std.mem.indexOfScalarPos(u8, root_src, start, '"') orelse break;
        const rel = root_src[start..end];
        scan = end + 1;
        if (!std.mem.endsWith(u8, rel, ".zig")) continue;
        files.append(b.allocator, rel) catch return true;
    }
    var i: usize = 0;
    while (i < files.items.len) : (i += 1) {
        const rel = files.items[i];
        const text = src_dir.readFileAlloc(io, rel, b.allocator, .limited(max_test_scan_bytes)) catch return true;
        defer b.allocator.free(text);
        var inner_matched = false;
        countTestNames(text, filter, &count, &inner_matched);
        if (inner_matched) return true;
        var j: usize = 0;
        while (std.mem.indexOfPos(u8, text, j, marker)) |at| {
            const start = at + marker.len;
            const end = std.mem.indexOfScalarPos(u8, text, start, '"') orelse break;
            const nxt = text[start..end];
            j = end + 1;
            if (!std.mem.endsWith(u8, nxt, ".zig")) continue;
            const resolved = resolveImportPath(b.allocator, rel, nxt) orelse return true;
            defer b.allocator.free(resolved);
            var seen = false;
            for (files.items) |have| {
                if (std.mem.eql(u8, have, resolved)) seen = true;
            }
            if (!seen) {
                const owned = b.allocator.dupe(u8, resolved) catch return true;
                files.append(b.allocator, owned) catch return true;
            }
        }
    }
    return false;
}

fn resolveImportPath(allocator: std.mem.Allocator, from_rel: []const u8, rel: []const u8) ?[]u8 {
    const dir = std.fs.path.dirname(from_rel) orelse return allocator.dupe(u8, rel) catch null;
    return std.fs.path.resolve(allocator, &.{ dir, rel }) catch null;
}

/// Count the `test "name"` declarations in one source whose name contains
/// `filter`, setting `want_matched` on any match. Only the literal form is
/// read. An anonymous (`test {`) or decl-ref (`test name {`) block has no
/// string for a filter to match, so it would read as unmatched while still
/// running unfiltered; refuse it at configure instead. The gates
/// (check_test_collection.py, check_test_skips.py) fail the same shape.
fn countTestNames(src: []const u8, filter: []const u8, count: *usize, want_matched: *bool) void {
    // Anonymous/decl-ref shapes, line-anchored like the gates' regexes:
    // `test {` at once, or `test <ident> {` (a dotted decl path included).
    // Offset 0 has no preceding newline, so seed the scan there too.
    if (std.mem.startsWith(u8, src, "test ") and isAnonTest(src[5..])) {
        std.debug.print("error: anonymous/decl-ref test in src/ has no string name for -Dtest-filter to match; declare it as test \"...\" (see scripts/check_test_collection.py)\n", .{});
        std.process.exit(2);
    }
    var scan: usize = 0;
    while (std.mem.indexOfPos(u8, src[scan..], 0, "\ntest ")) |rel| {
        const at = scan + rel + 1;
        if (isAnonTest(src[at + 5 ..])) {
            std.debug.print("error: anonymous/decl-ref test in src/ has no string name for -Dtest-filter to match; declare it as test \"...\" (see scripts/check_test_collection.py)\n", .{});
            std.process.exit(2);
        }
        scan = at + 5;
    }
    // Leading whitespace before `test` (indented blocks) is not scanned:
    // every declaration in this tree sits at column 0.
    const decl = "test \"";
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, src, pos, decl)) |at| {
        const start = at + decl.len;
        // The closing quote is the first unescaped `"`: a name carrying
        // `\"` must not desync the scan for every later declaration.
        var end: usize = start;
        while (end < src.len and src[end] != '"') : (end += 1) {
            if (src[end] == '\\' and end + 1 < src.len) end += 1;
        }
        if (end >= src.len) return;
        const name = src[start..end];
        // Match the unescaped name, as the test runner and
        // scripts/filter_roots.py do: `\\` in source is one backslash in
        // the printed name a FILTER is matched against.
        if (std.mem.indexOf(u8, name, filter) != null or containsUnescaped(name, filter)) {
            count.* += 1;
            want_matched.* = true;
        }
        pos = end + 1;
    }
}

/// Whether `needle` occurs in `raw` once Zig string escapes fold as
/// scripts/gate_common.py's zig_unescape folds them for the runner's
/// printed names (`\n` is a newline, `\xHH`/`\u{...}` decode; an unknown
/// escape keeps the escaped character). A trailing lone backslash folds
/// to itself.
fn containsUnescaped(raw: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    var buf: [4096]u8 = undefined;
    const folded = foldEscapes(raw, buf[0..]) orelse return std.mem.indexOf(u8, raw, needle) != null;
    return std.mem.indexOf(u8, folded, needle) != null;
}

fn foldEscapes(raw: []const u8, buf: []u8) ?[]const u8 {
    if (raw.len > buf.len) return null;
    var n: usize = 0;
    var i: usize = 0;
    while (i < raw.len) {
        if (raw[i] == '\\' and i + 1 < raw.len) {
            const esc = raw[i + 1];
            switch (esc) {
                'n' => {
                    if (n >= buf.len) return null;
                    buf[n] = '\n';
                    n += 1;
                    i += 2;
                },
                'r' => {
                    if (n >= buf.len) return null;
                    buf[n] = '\r';
                    n += 1;
                    i += 2;
                },
                't' => {
                    if (n >= buf.len) return null;
                    buf[n] = '\t';
                    n += 1;
                    i += 2;
                },
                'x' => {
                    const hex = if (i + 3 < raw.len) hexByte(raw[i + 2 .. i + 4]) else null;
                    if (hex) |b| {
                        if (n >= buf.len) return null;
                        buf[n] = b;
                        n += 1;
                        i += 4;
                    } else {
                        if (n >= buf.len) return null;
                        buf[n] = esc;
                        n += 1;
                        i += 2;
                    }
                },
                'u' => {
                    const decoded = if (i + 2 < raw.len and raw[i + 2] == '{') decodeUnicodeEscape(raw[i + 3 ..]) else null;
                    if (decoded) |d| {
                        if (n + d.len > buf.len) return null;
                        @memcpy(buf[n..][0..d.len], d.bytes[0..d.len]);
                        n += d.len;
                        i += 3 + d.consumed;
                    } else {
                        if (n >= buf.len) return null;
                        buf[n] = esc;
                        n += 1;
                        i += 2;
                    }
                },
                else => {
                    if (n >= buf.len) return null;
                    buf[n] = esc;
                    n += 1;
                    i += 2;
                },
            }
        } else {
            if (n >= buf.len) return null;
            buf[n] = raw[i];
            n += 1;
            i += 1;
        }
    }
    return buf[0..n];
}

fn hexDigit(c: u8) ?u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => null,
    };
}

fn hexByte(two: []const u8) ?u8 {
    const hi = hexDigit(two[0]) orelse return null;
    const lo = hexDigit(two[1]) orelse return null;
    return (hi << 4) | lo;
}

const UnicodeEscape = struct { bytes: [4]u8, len: usize, consumed: usize };

/// Decode the inside of a `\u{...}` escape (text after `{`): hex digits to
/// the closing `}`. Null when malformed, out of range, or a surrogate,
/// matching zig_unescape's keep-as-is fallback.
fn decodeUnicodeEscape(rest: []const u8) ?UnicodeEscape {
    var cp: u32 = 0;
    var digits: usize = 0;
    while (digits < rest.len and rest[digits] != '}') : (digits += 1) {
        const d = hexDigit(rest[digits]) orelse return null;
        cp = (cp << 4) | d;
        if (cp > 0x10FFFF) return null;
    }
    if (digits == 0 or digits >= rest.len) return null;
    if (cp >= 0xD800 and cp <= 0xDFFF) return null;
    var out: UnicodeEscape = .{ .bytes = undefined, .len = 0, .consumed = digits + 1 };
    const cp21: u21 = @intCast(cp);
    out.len = std.unicode.utf8Encode(cp21, &out.bytes) catch return null;
    return out;
}

const OpenmilesModule = struct {
    mod: *std.Build.Module,
    c_impl: *std.Build.Step.Compile,
    ma: *std.Build.Module,
    tsf: *std.Build.Module,
};

// C sources compile with warnings as errors. Beyond -Wall -Wextra, the
// correctness and portability groups the tree passes: -Wpedantic (outside
// c99), -Wshadow (a variable hiding another), the two prototype groups
// (declarations not matching a header), -Wvla (stack arrays of unknown size),
// -Wformat=2 (format string not matching its arguments), -Wwrite-strings
// (string literal written through a mutable pointer), -Wenum-conversion (enum
// changing width under a value), -Winit-self (initializer reading its own
// storage), -Wredundant-decls (declaration repeated in one scope),
// -Wnested-externs (function defined inside an extern block), -Wpointer-arith
// (arithmetic on void* or a function pointer), -Wjump-misses-init (jump over
// an initialization), -Wtautological-compare (always true or false
// comparison), -Wnull-dereference (load through a known-null pointer),
// -Wmisleading-indentation (statement indented as if guarded, the goto-fail
// shape), -Wstrict-aliasing=2 (access through an incompatible type),
// -Wshadow-all (a local hiding any outer name; stricter than -Wshadow, which
// clang only applies above), -Wunused and its but-set-variable/parameter
// siblings (dead stores), -Wmissing-declarations (definition with no header
// declaration), -Wdate-time (__DATE__/__TIME__ expanding into an image),
// -Wtautological-bitwise-compare and -Wself-assign (comparison or assignment
// that changes nothing), -Wassign-enum (enum value assigned through the wrong
// type), -Wconstant-conversion, -Widiomatic-parentheses and -Wbool-conversion
// (value silently changed by folding or grouping), -Wnonnull (null where an
// attribute forbids it), -Wstack-protector (function lacking the canary the
// caller assumes), -Wconditional-uninitialized (maybe-uninitialized reads),
// -Wnarrowing, -Wint-conversion and -Wfloat-overflow-conversion (not
// -Wconversion/-Wsign-conversion: vendored miniaudio.h trips those wholesale,
// so enabling them would silence the signal in the vendored headers too),
// -Wenum-compare-switch, -Winfinite-recursion, -Wover-aligned, -Wextra-semi
// (empty declaration after a qualifier macro), -Wshift-sign-overflow (signed
// shift into the sign bit), -Wformat-security (non-literal format string),
// -Wint-to-pointer-cast/-Wpointer-to-int-cast (int/pointer cast that
// truncates or fabricates), -Wshadow-field (a local hiding a struct field),
// -Wsizeof-pointer-memaccess (sizeof a pointer where the pointee was meant),
// -Wzero-as-null-pointer-constant (0 where NULL was meant), -Warray-bounds
// (index provably outside its array), -Walloca (alloca's unbounded stack
// allocation, which -Wvla does not cover), and -Wstrict-overflow at 5, the
// strictest level: at 2 a signed overflow is flagged only where the
// optimizer already assumes it cannot happen, at 5 wherever the type range
// shows it may. All three pass c_impl.c (vendored headers included) and
// every harness TU as shipped.
//
// The tests/*.c harnesses compile under the wider c_flags_harness: they
// include no vendored implementation header, so the groups miniaudio.h/tsf.h
// trip wholesale (float equality, float-to-int conversion, alignment-raising
// casts, implicit narrowing, double promotion, const-dropping casts,
// unannotated fall-through, missing format attribute, comma misuse, undef
// macros, bad-function casts, incompatible function-type casts, switch-enum
// coverage) are errors there, not noise from code this tree does not
// maintain. The public header gate (check_header.py) and the documentation
// snippets (check_examples.py) compile mss.h alone with the same wider set,
// so a construct a consumer copying the header would hit fails here. c_impl.c
// defines the vendored headers and stays on the narrower set: widening it
// would fail on their lines, not ours.
//
// -Wstrict-overflow concerns the build, not the source: a signed overflow
// that is undefined only once the optimizer assumes it cannot happen. At -O0
// it is a plain overflow. Level 5 flags every overflow the type range shows
// may happen, not only the optimizer-proven ones level 2 catches.
//
// -D_FORTIFY_SOURCE=2 enables libc's checked variants (a bounds-known
// memcpy/strcpy traps instead of overrunning). It needs optimization, so only
// non-Debug compiles get it (cFlagsFor below): at -O0 it does nothing on musl
// or Windows, but glibc's features.h emits `#warning _FORTIFY_SOURCE requires
// compiling with optimization`, which -Werror turns into failure of every C
// translation unit on a glibc target (an explicit `-Dtarget=x86_64-linux-gnu`
// Debug build broke while the musl test target masked it). `zig build test`'s
// C compiles get it on non-Debug builds too, so the error set is otherwise
// the same in Debug.
//
// Counter-flags, each for vendored code or the host, never our source:
// -Wno-c11-extensions (tml.h declares an anonymous union),
// -Wno-format-nonliteral (miniaudio.h passes a format string through a
// parameter), -Wno-gcc-install-dir-libstdcxx, and on c_impl.c only
// -Wno-null-pointer-subtraction (vendored tsf.h computes struct member
// offsets via ((struct tsf_region*)0)->FIELD pointer math).
//
// -Wno-gcc-install-dir-libstdcxx concerns the host: the bundled clang warns
// when two GCC installations share a prefix, because a future clang would
// pick the libstdc++-bearing one over today's, and with -Werror that fails
// every C translation unit on a multi-GCC host. Nothing here includes a C++
// header, so the pick cannot change a compile. Drop it when the pinned clang
// stops warning, or when a C++ translation unit joins the build.
const c_flags = [_][]const u8{
    "-std=c99",                    "-Wall",                       "-Wextra",                         "-Werror",
    "-Wpedantic",                  "-Wno-c11-extensions",         "-Wshadow",                        "-Wstrict-prototypes",
    "-Wold-style-definition",      "-Wvla",                       "-Wformat=2",                      "-Wno-format-nonliteral",
    "-Wwrite-strings",             "-Wenum-conversion",           "-Winit-self",                     "-Wredundant-decls",
    "-Wnested-externs",            "-Wpointer-arith",             "-Wstrict-overflow=5",             "-Wno-gcc-install-dir-libstdcxx",
    "-Wjump-misses-init",          "-Wtautological-compare",      "-Wnull-dereference",              "-Wmisleading-indentation",
    "-Wstrict-aliasing=2",         "-Wshadow-all",                "-Wunused",                        "-Wunused-but-set-variable",
    "-Wunused-but-set-parameter",  "-Wmissing-declarations",      "-Wdate-time",                     "-Wtautological-bitwise-compare",
    "-Wself-assign",               "-Wassign-enum",               "-Wconstant-conversion",           "-Widiomatic-parentheses",
    "-Wbool-conversion",           "-Wdocumentation",             "-Wparentheses",                   "-Wsign-compare",
    "-Wunreachable-code",          "-Wthread-safety",             "-Wnarrowing",                     "-Wint-conversion",
    "-Wfloat-overflow-conversion", "-Wconditional-uninitialized", "-Wenum-compare-switch",           "-Winfinite-recursion",
    "-Wover-aligned",              "-Wextra-semi",                "-Wshift-sign-overflow",           "-Wnonnull",
    "-Wstack-protector",           "-Wformat-security",           "-Wint-to-pointer-cast",           "-Wpointer-to-int-cast",
    "-Wshadow-field",              "-Wsizeof-pointer-memaccess",  "-Wzero-as-null-pointer-constant", "-Warray-bounds",
    "-Walloca",
};
// The wider set for translation units with no vendored implementation
// header: every tests/*.c harness and, by copy (held to this list by
// check_toolchain_pins.py), the mss.h and documentation-snippet gates. Each
// group below trips vendored miniaudio.h when c_impl.c defines it, so
// c_impl.c does not carry them; see c_flags above.
const c_flags_harness = c_flags ++ [_][]const u8{
    "-Wcast-align",              "-Wcast-qual",                          "-Wdouble-promotion",
    "-Wfloat-equal",             "-Wfloat-conversion",                   "-Wimplicit-fallthrough",
    "-Wimplicit-int-conversion", "-Wint-in-bool-context",                "-Wmissing-format-attribute",
    "-Wshorten-64-to-32",        "-Wtautological-unsigned-zero-compare", "-Wuninitialized",
    "-Wcomma",                   "-Wundef",                              "-Wbad-function-cast",
    "-Wcast-function-type",      "-Wswitch-enum",                        "-Wsign-conversion",
};
const c_flags_harness_fortify = c_flags_harness ++ [_][]const u8{"-D_FORTIFY_SOURCE=2"};
const c_flags_tsf = c_flags ++ [_][]const u8{"-Wno-null-pointer-subtraction"};
const c_flags_fortify = c_flags ++ [_][]const u8{"-D_FORTIFY_SOURCE=2"};
const c_flags_tsf_fortify = c_flags_fortify ++ [_][]const u8{"-Wno-null-pointer-subtraction"};

/// The C flag set for one compile: fortified outside Debug, plain in Debug
/// (see the _FORTIFY_SOURCE note above).
fn cFlagsFor(optimize: std.lang.Optimize, tsf: bool) []const []const u8 {
    if (optimize == .debug) return if (tsf) &c_flags_tsf else &c_flags;
    return if (tsf) &c_flags_tsf_fortify else &c_flags_fortify;
}

/// c_flags_harness, fortified outside Debug as cFlagsFor does. The fortified
/// form is a separate const because a `++` result cannot outlive this frame
/// as a slice of a temporary.
fn harnessCFlagsFor(optimize: std.lang.Optimize) []const []const u8 {
    if (optimize == .debug) return &c_flags_harness;
    return &c_flags_harness_fortify;
}

/// The tests/*.c harness flags: the harness set plus the build.zig.zon
/// project version, so a harness's --version names the project
/// (tests/test_utils.h) without a second literal to drift. The version is
/// quoted for the C preprocessor; the shell-free argv keeps the quotes, so
/// no further escaping is needed.
fn harnessFlagsFor(b: *std.Build, optimize: std.lang.Optimize) []const []const u8 {
    const base = harnessCFlagsFor(optimize);
    const ver = b.fmt("-DTEST_VERSION=\"{s}\"", .{projectVersion(b)});
    const out = b.allocator.alloc([]const u8, base.len + 1) catch @panic("oom");
    for (base, 0..) |f, i| out[i] = f;
    out[base.len] = ver;
    return out;
}

/// Whether an artifact built at `optimize` gets stack canaries.
///
/// Zig 0.17.1 emits the canary itself, not a call to __security_check_cookie,
/// so searching the shipped image for that symbol finds nothing; with this
/// on, the x86-windows ReleaseFast DLL carries about 78 KiB more .text.
///
/// Gated on optimize mode, not target: `zig -fstack-protector` matters only
/// in an unsafe build, and a Debug compile fails with "the selected target
/// does not support stack protection" on every target (gnu and musl), where
/// Zig's own bounds and integer checks already do the job.
fn stackCanariesFor(optimize: std.lang.Optimize) bool {
    return optimize != .debug;
}

/// Build an anonymous openmiles module plus its c_impl object for a resolved
/// target; produces the musl copy for the native test executables on a glibc
/// host (see `test_target`).
fn addOpenmilesModule(
    b: *std.Build,
    rtarget: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    build_opts_mod: *std.Build.Module,
    sanitize_c: ?std.zig.SanitizeC,
) OpenmilesModule {
    const tma = b.addTranslateC(.{ .root_source_file = b.path("deps/miniaudio.h"), .target = rtarget, .optimize = optimize });
    // Same unused-surface defines as c_impl.c, the only TU compiling the
    // miniaudio implementation; without them this declaration view keeps
    // ma_encoder/ma_waveform/ma_resource_manager symbols it no longer provides.
    // MA_NO_AVX2 mirrors c_impl.c too: without it the view declares the
    // AVX2 forms and probe the implementation TU no longer provides.
    for ([_][]const u8{ "MA_NO_ENCODING", "MA_NO_GENERATION", "MA_NO_RESOURCE_MANAGER", "MA_NO_AVX2" }) |def| tma.defineCMacro(def, "");
    tma.addIncludePath(b.path("deps"));
    const ma = tma.createModule();

    const ttsf = b.addTranslateC(.{ .root_source_file = b.path("deps/tsf_tml.h"), .target = rtarget, .optimize = optimize });
    // Memory loads only (see the matching defines in c_impl.c): the
    // filename loaders are never called, so their stdio path is not
    // compiled into the declaration view either.
    ttsf.defineCMacro("TSF_NO_STDIO", "");
    ttsf.defineCMacro("TML_NO_STDIO", "");
    ttsf.addIncludePath(b.path("deps"));
    const tsf = ttsf.createModule();

    const m = b.createModule(.{ .root_source_file = b.path("src/root.zig"), .target = rtarget, .optimize = optimize });
    m.addIncludePath(b.path("deps"));
    m.addImport("ma_c", ma);
    m.addImport("tsf_c", tsf);
    m.addImport("build_options", build_opts_mod);

    const ci = b.addObject(.{
        .name = "c_impl_test",
        .root_module = b.createModule(.{
            .target = rtarget,
            .optimize = optimize,
            .link_libc = true,
            // PIC for the same reason as the shipped c_impl below: a
            // non-PIC object fails the ELF link outright.
            .pic = true,
            .sanitize_c = sanitize_c,
            .stack_protector = stackCanariesFor(optimize),
        }),
    });
    ci.root_module.addIncludePath(b.path("deps"));
    ci.root_module.addCSourceFile(.{ .file = b.path("src/bindings/c_impl.c"), .flags = cFlagsFor(optimize, true) });

    return .{ .mod = m, .c_impl = ci, .ma = ma, .tsf = tsf };
}

pub fn build(b: *std.Build) void {
    // Exact toolchain pin (see pinnedZigVersion). Makefile's check-toolchain
    // refuses earlier; this covers callers who never run make (README's raw
    // commands, CI's direct `zig build` steps, a consumer's `zig build`).
    {
        const want = pinnedZigVersion(b);
        if (want.len == 0) {
            std.debug.print("error: no .minimum_zig_version in build.zig.zon\n", .{});
            std.process.exit(1);
        }
        const have = runningZigVersion(b);
        if (!std.mem.eql(u8, have, want)) {
            std.debug.print("error: zig {s} required, found {s} (see .minimum_zig_version in build.zig.zon)\n", .{ want, have });
            std.process.exit(1);
        }
    }
    // Baseline CPU by default: `determined_by_arch_os` resolves a native
    // target to the build host's CPU model, so two hosts produce different
    // native artifacts from one source (verified: a plain ReleaseFast .so
    // differs from its -Dcpu=baseline build, while the x86-windows cross
    // build already defaults to baseline). An explicit -Dcpu still wins:
    // standardTargetOptionsQueryOnly ignores default_target when any of
    // -Dtarget/-Dcpu/-Dofmt/-Ddynamic-linker is present.
    const target = b.standardTargetOptions(.{ .default_target = .{ .cpu_model = .baseline } });
    // Native macOS is untested and needs the macOS SDK for CoreAudio
    // (`CoreAudio/CoreAudio.h` via miniaudio): refuse every Darwin target
    // by name here, on any host, rather than failing deep in vendored
    // headers. The sibling Darwin OSes (ios, tvos, watchos, visionos)
    // take the same CoreAudio path, so the macos-only check let them
    // through to a misleading off-target header error.
    if (target.result.os.tag.isDarwin()) {
        std.debug.print("error: native Darwin builds are untested and need the macOS SDK (CoreAudio/miniaudio); build for x86-windows or Linux, or run under Wine on macOS (see README.md)\n", .{});
        std.process.exit(1);
    }
    const optimize = b.standardOptimizeOption(.{});
    // Refuse ambient zig cache/stdlib overrides on this raw path: the
    // Makefile unexports them for its recipes and gate_common drops them
    // for gate subprocesses, but a direct
    // `zig build` honored them (verified: ZIG_GLOBAL_CACHE_DIR redirected
    // the object cache and ZIG_LIB_DIR selected a substituted stdlib) and
    // `zig version` still reports the pin under either, so neither check
    // above can see them. Refusing names the variable instead of building
    // under a cache or stdlib nobody verified; the compiler already read
    // ZIG_LIB_DIR to load this script, so refusal is defense in depth for
    // the objects this build links, not a sandbox.
    for ([_][]const u8{
        "ZIG_GLOBAL_CACHE_DIR",         "ZIG_LOCAL_CACHE_DIR", "ZIG_LOCAL_PKG_DIR",              "ZIG_LIB_DIR",                    "ZIG_LIBC",
        // C-steering: CPATH injects a directory ahead of the target headers
        // in the bundled clang (verified: an ambient stdio.h hijacks the
        // compile), and the *_INCLUDE_PATH/LIBRARY_PATH/Nix family names
        // the same surface for the host cc/libc the test target resolves.
        // CFLAGS is currently ignored by zig cc, but refused here so a Zig
        // bump that starts honoring it cannot silently change the build.
        // The list matches gate_common.deterministic_env and the Makefile.
        "CFLAGS",                       "CPPFLAGS",            "LDFLAGS",                        "CC",                             "CXX",
        "CPATH",                        "C_INCLUDE_PATH",      "CPLUS_INCLUDE_PATH",             "OBJC_INCLUDE_PATH",              "LIBRARY_PATH",
        "NIX_CFLAGS_COMPILE",           "NIX_CFLAGS_LINK",     "NIX_LDFLAGS",                    "SOURCE_DATE_EPOCH_LOCAL",
        // pkg-config steering: the first name below names the executable
        // Zig runs for a `linkSystemLibrary` lookup
        // (`std.zig.PkgConfig.exe`), and the PATH/LIBDIR family steers
        // which .pc files it reads, so an ambient host pkg-config could
        // substitute includes/libs while `zig version` still reports the
        // pin. No module here calls linkSystemLibrary today (verified:
        // only link_libc), but it is the same ambient-steering surface as
        // CPATH above, so a bump that adds one cannot silently change
        // the build.
               "PKG_CONFIG",
        "PKG_CONFIG_PATH",              "PKG_CONFIG_LIBDIR",   "PKG_CONFIG_SYSTEM_LIBRARY_PATH", "PKG_CONFIG_SYSTEM_INCLUDE_PATH", "PKG_CONFIG_ALLOW_SYSTEM_CFLAGS",
        "PKG_CONFIG_ALLOW_SYSTEM_LIBS",
        // Python steering: PYTHONPATH/PYTHONHOME redirect the gate
        // interpreter's module and prefix search (PYTHONHOME=/tmp/evil
        // breaks the pinned interpreter outright), while `zig version`
        // still reports the pin, so a gate run under `make` must not
        // silently import a different stdlib than a direct run.
        "PYTHONPATH",          "PYTHONHOME",                     "PYTHONSTARTUP",                  "PYTHONEXECUTABLE",
        // Path/date remapping: BUILD_PATH_PREFIX_MAP rewrites paths clang
        // records in debug info and __FILE__, and ZERO_AR_DATE zeroes ar
        // member timestamps. Parts of the bundled clang/LLD surface honor
        // them, so an ambient value must not silently change a build the
        // pins verified; verified inert on zig 0.17.1 (both leave the
        // shipped images byte-identical), refused as CFLAGS above is.
        "BUILD_PATH_PREFIX_MAP",        "ZERO_AR_DATE",
        // Ambient tar steering: GNU tar parses TAR_OPTIONS before the
        // command line (e.g. --absolute-names) and its gzip/xz children
        // read GZIP/XZ_DEFAULTS/XZ_OPT, so a raw `zig build` must not
        // inherit them for any extraction it stages; the Makefile
        // unexports and gate_common drops the same set. Refused here
        // (not dropped) as every name above: naming it fails the build
        // instead of silently changing it.
               "TAR_OPTIONS",                    "GZIP",                           "XZ_DEFAULTS",
        "XZ_OPT",
        // Analyzer steering: SHELLCHECK_OPTS reaches every shellcheck the
        // gates run (the Makefile unexports it and gate_common drops it,
        // and both invocations pass --norc for the rc-file half), so an
        // ambient value must not silently loosen a verdict a raw
        // `zig build` path would then disagree with.
                              "SHELLCHECK_OPTS",
        // Zip steering: Info-ZIP reads ZIPOPT (flags; e.g. -0 changes
        // compression, verified) and ZIP (the archive path) on every
        // run, so a raw `zig build` must not inherit them for any
        // packaging it stages; the Makefile unexports and gate_common
        // drops the same set.
            "ZIPOPT",                         "ZIP",
    }) |name| {
        if (b.graph.environ_map.get(name) != null) {
            std.debug.print("error: {s} is set in the environment; unset it so the pinned toolchain builds without redirected caches, a substituted stdlib/libc, or ambient C-steering (the Makefile and gates drop the same set for the same reason)\n", .{name});
            std.process.exit(1);
        }
    }
    // Refuse a set-but-invalid SOURCE_DATE_EPOCH on this raw path, as the
    // Makefile, gate_common and both shell rebuild paths do: the bundled
    // clang honours a valid epoch for C __DATE__/__TIME__, and an invalid
    // one is silently ignored (verified: empty and non-integer values
    // build green), so a misconfigured stamp would fall back to the host
    // clock with no refusal naming it. A valid epoch stays untouched for
    // clang; unset stays unset (zig stamps no host time today).
    if (b.graph.environ_map.get("SOURCE_DATE_EPOCH")) |epoch| {
        var valid = epoch.len > 0;
        for (epoch) |ch| {
            if (!std.ascii.isDigit(ch)) valid = false;
        }
        if (!valid) {
            std.debug.print("error: SOURCE_DATE_EPOCH='{s}' is not a non-negative integer; set it to seconds since the Unix epoch, e.g. SOURCE_DATE_EPOCH=1750000000, or unset it to use the HEAD commit time (the Makefile refuses the same values)\n", .{epoch});
            std.process.exit(1);
        }
    }
    // Pin locale/timezone/hash seed for this process and children on the raw
    // `zig build` path, as the Makefile and CI export them: an ambient host
    // value must not reach a gate subprocess or codegen sort and make a local
    // artifact differ from CI's.
    for ([_][2][]const u8{ .{ "LC_ALL", "C" }, .{ "TZ", "UTC" }, .{ "PYTHONHASHSEED", "0" }, .{ "PYTHONUTF8", "1" }, .{ "PYTHONDONTWRITEBYTECODE", "1" } }) |kv| {
        b.graph.environ_map.put(kv[0], kv[1]) catch |err| {
            std.debug.print("error: cannot pin {s} for build subprocesses: {t}\n", .{ kv[0], err });
            std.process.exit(1);
        };
    }

    // -Dsanitize builds every C translation unit with the undefined-behaviour
    // sanitizer (.full: ASan+UBSan, Zig's only mode; .trap aborts on first
    // finding without a report, so it is not a gate), the only gate for UB
    // Zig's safety checks cannot see:
    // c_impl.c, the tests/*.c harnesses, the mock plugin, and the vendored
    // tsf.h/miniaudio.h code translate-C pulls into the Zig modules. Nothing
    // else looks for it, and the source carries fixes from a hand-run (the
    // aligned decode scratch buffer in src/api/rib.zig), so it is a build
    // option and a Makefile target rather than an ad-hoc invocation.
    //
    // Debug is forced: the sanitizer needs the safety checks and debug info
    // it reports against, which an explicit -Doptimize=ReleaseFast would
    // silently strip.
    const sanitize = b.option(bool, "sanitize", "Instrument the C sources with the undefined-behaviour sanitizer (forces Debug)") orelse false;
    const sanitize_c: ?std.zig.SanitizeC = if (sanitize) .full else null;
    const build_optimize: std.lang.Optimize = if (sanitize) .debug else optimize;
    // Sanitizer steering must not soften the verdict: an ambient
    // UBSAN_OPTIONS/ASAN_OPTIONS (e.g. halt_on_error=0, detect_leaks=0)
    // could let findings print and the run still pass. Refused here (not
    // dropped) when -Dsanitize instruments C, as every name in the loop
    // above is refused: naming it fails the build instead of silently
    // changing it. The Makefile exports exactly the halt_on_error=1 pins
    // below for the same reason; that exact spelling is let through (so
    // `make sanitize` agrees with a raw `zig build`), any other value is
    // refused. The pins put the same values into this process's children
    // when sanitizing (a non-sanitize build carries no instrumented
    // binary). gate_common drops nothing here: gate subprocesses compile
    // throwaway objects they never run, so the pair is inert there.
    if (sanitize) {
        for ([_][2][]const u8{ .{ "UBSAN_OPTIONS", "halt_on_error=1:print_stacktrace=1" }, .{ "ASAN_OPTIONS", "halt_on_error=1:detect_leaks=1" } }) |kv| {
            if (b.graph.environ_map.get(kv[0])) |have| {
                if (!std.mem.eql(u8, have, kv[1])) {
                    std.debug.print("error: {s} is set in the environment; unset it so the sanitizer build cannot be steered to continue past a finding (the Makefile pins halt_on_error=1 for the same reason)\n", .{kv[0]});
                    std.process.exit(1);
                }
            }
            b.graph.environ_map.put(kv[0], kv[1]) catch |err| {
                std.debug.print("error: cannot pin {s} for build subprocesses: {t}\n", .{ kv[0], err });
                std.process.exit(1);
            };
        }
    }
    // -Doptimize and -Dsanitize contradict each other: refuse, as an invalid
    // -Dmss-version or -Dtest-filter is refused, rather than silently
    // downgrading a ReleaseFast request to Debug and reporting success.
    if (sanitize and optimize != .debug) {
        std.debug.print("error: -Dsanitize forces -Doptimize=Debug (requested {s})\n", .{@tagName(optimize)});
        std.debug.print("       drop -Doptimize, or drop -Dsanitize to run at {s}\n", .{@tagName(optimize)});
        std.process.exit(2);
    }

    // The native test executables (C harnesses, native_rib_test) pull the
    // host's C-runtime startup object. On a modern glibc host crt1.o carries a
    // .sframe section whose R_X86_64_PC64 relocations neither Zig's
    // self-hosted ELF linker nor its bundled LLD can process, so they build
    // against Zig's self-contained musl crt instead. Cross targets and the
    // shipped library keep the user-selected target.
    const host_is_glibc_linux = target.result.os.tag == .linux and target.result.abi == .gnu;
    const test_target = if (host_is_glibc_linux)
        // The resolved target's model and features, not the arch alone:
        // resolveTargetQuery with only an arch would re-default the model.
        blk: {
            var q = std.Target.Query.fromTarget(&target.result);
            q.abi = .musl;
            q.glibc_version = null;
            q.dynamic_linker = null;
            break :blk b.resolveTargetQuery(q);
        } else target;

    // Shipped-level test target: same arch/OS/ABI as the test target at the
    // baseline CPU level the shipped x86-windows DLL is built at (no -Dcpu
    // or -mcpu anywhere in the release recipes, so Zig's default for
    // x86-windows governs; verified SSE/SSE2 only, no AVX/FMA, via the
    // preprocessor defines a baseline compile emits). The native test
    // target above resolves the host CPU, so on an AVX/FMA host the
    // vendored SSE2 conversions compile under a wider ISA than the DLL
    // ships: FMA contraction or auto-vectorization there proves nothing
    // about the shipped bits. `zig build test-baseline` runs the same test
    // binaries at this level (see the step below the test artifacts).
    const baseline_test_target = b.resolveTargetQuery(.{
        .cpu_arch = test_target.result.cpu.arch,
        .os_tag = test_target.result.os.tag,
        .abi = test_target.result.abi,
        .cpu_model = .baseline,
    });

    // Test-step preflight: the test and harness roots declare
    // `callconv(.winapi)` callbacks, which std.lang maps by architecture. Only
    // x86 and x86_64 get a convention stage2 implements here: aarch64 maps to
    // `aarch64_aapcs_win`, unimplemented in stage2 (dozens of "calling
    // convention ... not supported" errors), thumb maps to one whose function
    // pointers fail to cast, and every other arch hits `unreachable` in
    // std.lang; none names cause or remedy. The library builds on those
    // targets (no stdcall export off x86-Windows), so this gates only the
    // steps compiling test code, attached below once they exist, never the
    // default install step.
    const test_arch_blocked = switch (test_target.result.cpu.arch) {
        .x86, .x86_64 => false,
        else => true,
    };
    const test_arch_name = @tagName(test_target.result.cpu.arch);

    // The shipped DLL is stripped in every mode (see lib below). The other
    // installed artifacts (C test executables, native_rib_test, mock plugin)
    // are stripped only outside Debug: an unstripped PE carries a CodeView
    // directory pointing at a PDB whose GUID derives from the compile
    // directory, so builds from two paths differ and the build path lands in
    // the CI artifact. Debug keeps symbols so a test panic names a function.
    const strip_installed = build_optimize != .debug;

    // Target MSS version: gates which API groups are compiled/exported so the
    // DLL is ABI-shaped like a specific Miles release. Encoded major*10+minor:
    // 30=3.x, 40=4.x, 50=5.x, 60=6.0, 61=6.1, 65=6.5, 66=6.6, 70=7.x, 80=8.x,
    // 90=9.x (default 9, the newest). Accepted values are listed once, in
    // mss_version_map, which renders both the --help text and the rejection
    // message, so neither can name a stale list.
    // Two spellings: docs and workflows use `-Dmss-version=5`, but a
    // consumer's `b.dependency("openmiles", .{.mss_version = 5})` becomes
    // `-Dmss_version=5` (a field name cannot hold a hyphen). Without that
    // spelling the call fails on an unknown option and a dependent project
    // cannot pick the version at all.
    const mss_version_help_text = b.fmt("Target MSS version ({s})", .{mss_version_help});
    const mss_version_hyphen = b.option([]const u8, "mss-version", mss_version_help_text);
    const mss_version_underscore = b.option([]const u8, "mss_version", mss_version_help_text);
    // Both spellings at once contradict each other unless they name the same
    // version: silently preferring one (and ignoring a bogus other) builds a
    // DLL the caller did not ask for, as -Dsanitize with -Doptimize would.
    // Refuse, naming both spellings.
    if (mss_version_hyphen) |h| {
        if (mss_version_underscore) |u| {
            if (!std.mem.eql(u8, h, u)) {
                std.debug.print("error: -Dmss-version='{s}' and -Dmss_version='{s}' disagree\n", .{ h, u });
                std.debug.print("       set only one spelling (valid values: {s})\n", .{mss_version_help});
                std.process.exit(2);
            }
        }
    }
    const mss_version_str = mss_version_hyphen orelse mss_version_underscore orelse "9";
    const mss_version: u16 = parseMssVersion(mss_version_str) orelse {
        std.debug.print("error: invalid -Dmss-version='{s}'\n", .{mss_version_str});
        std.debug.print("       valid values: {s}\n", .{mss_version_help});
        std.process.exit(2);
    };
    // Run only tests whose name contains this substring: the edit-test loop
    // for one test (the full suite takes minutes). A filter naming no test is
    // rejected: zig exits 0 on a zero-test run, so a typo would read as a pass.
    const test_filter = b.option([]const u8, "test-filter", "Only run tests whose name contains this substring");
    if (test_filter) |f| {
        // An empty filter matches every test name, so it would pass the
        // match check and run the whole suite behind a narrowed-looking
        // spelling (`make test FILTER=` is refused in the Makefile the same
        // way): refuse it, with the same exit 2 as the no-match refusal.
        if (f.len == 0) {
            std.debug.print("error: -Dtest-filter must not be empty\n", .{});
            std.debug.print("       run without -Dtest-filter to run the whole suite\n", .{});
            std.process.exit(2);
        }
        const match = testNameMatch(b, f);
        if (match.count == 0) {
            std.debug.print("error: no test name in src/ contains '{s}'\n", .{f});
            std.debug.print("       run without -Dtest-filter to run the whole suite\n", .{});
            std.process.exit(2);
        }
    }
    const test_filters: []const []const u8 = if (test_filter) |f| &.{f} else &.{};

    const build_opts = b.addOptions();
    build_opts.addOption(u16, "mss_version", mss_version);
    build_opts.addOption(bool, "log_by_default", true);
    build_opts.addOption([]const u8, "version", projectVersion(b));
    const build_opts_mod = build_opts.createModule();

    // The test bundle's own options module keeps Debug test runs from logging
    // by default: the suite runs from the repository root, where the appending
    // debug log would hit its 64 MiB cap every run and bury test output in
    // engine trace. OPENMILES_DEBUG=1 still turns it on.
    const test_opts = b.addOptions();
    test_opts.addOption(u16, "mss_version", mss_version);
    test_opts.addOption(bool, "log_by_default", false);
    test_opts.addOption([]const u8, "version", projectVersion(b));
    const test_opts_mod = test_opts.createModule();

    // Translate C headers into Zig modules (replaces inline @cImport).
    const translate_ma = b.addTranslateC(.{
        .root_source_file = b.path("deps/miniaudio.h"),
        .target = target,
        .optimize = build_optimize,
    });
    translate_ma.addIncludePath(b.path("deps"));
    // Same unused-surface defines as c_impl.c (see addOpenmilesModule).
    for ([_][]const u8{ "MA_NO_ENCODING", "MA_NO_GENERATION", "MA_NO_RESOURCE_MANAGER", "MA_NO_AVX2" }) |def| translate_ma.defineCMacro(def, "");
    const ma_mod = translate_ma.createModule();

    const translate_tsf = b.addTranslateC(.{
        .root_source_file = b.path("deps/tsf_tml.h"),
        .target = target,
        .optimize = build_optimize,
    });
    // Same unused-surface defines as c_impl.c (see addOpenmilesModule):
    // the filename loaders stay out of the declaration view.
    translate_tsf.defineCMacro("TSF_NO_STDIO", "");
    translate_tsf.defineCMacro("TML_NO_STDIO", "");
    translate_tsf.addIncludePath(b.path("deps"));
    const tsf_mod = translate_tsf.createModule();

    // Main OpenMiles module
    const mod = b.addModule("openmiles", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = build_optimize,
    });
    mod.addIncludePath(b.path("deps"));
    mod.addImport("ma_c", ma_mod);
    mod.addImport("tsf_c", tsf_mod);
    mod.addImport("build_options", build_opts_mod);

    // Shared library: drop-in replacement for mss32.dll (Miles Sound System).
    //
    // PE hardening: the canary from stack_canaries plus what LLD sets itself,
    // DYNAMIC_BASE and NX_COMPAT, which release.yml asserts on the built DLL
    // before publishing. Zig 0.17.1 has no option for Control Flow Guard, the
    // third PE bit (no guard_cf/control-flow field in std.Build.Module or the
    // linker target), so the DLL ships without it and release.yml asserts
    // GUARD_CF is clear. Re-check all three on a Zig bump.
    //
    // Reproducibility, verified by building twice from different paths and
    // under different TZ/LC_ALL: the PE Time/Date field is an image-content
    // hash, not a clock ("This is a reproducible build file hash, not a
    // timestamp" per objdump), so it is identical across builds; zig ignores
    // SOURCE_DATE_EPOCH for it. The remaining path carrier was the
    // CodeView/PDB directory: .strip drops the CodeView record (the Debug
    // Directory entry remains, pointing at an all-zero .buildid record), and
    // release.yml and package_release.sh assert no CodeView/debug section
    // survives in the shipped bytes rather than trusting the flag. This holds
    // for the stripped release modes (ReleaseFast; ReleaseSafe verified the
    // same way). Debug is not byte-reproducible: zig 0.17.1 numbers anonymous
    // comptime declarations in parallel-codegen order, so two Debug builds
    // differ in __anon_N symbol names even from one path, and the CodeView
    // GUID derives from the compile directory. No build option controls
    // either; nothing shipped or compared is Debug. The COFF import
    // library emitted beside the DLL (lib/mss32.lib on Windows) is built
    // from the same stripped link and verified byte-identical across
    // paths in `make check-repro`; its members carry no path or clock.
    //
    // Stack canaries: .stack_protector is set on this library's root module
    // and on c_impl. The imported openmiles/ma/tsf modules' flag has no effect
    // (verified: setting it on them alone leaves the ReleaseFast DLL
    // byte-identical), so the root module's setting is what reaches the
    // linked image; it is left off the imports rather than duplicated.
    const lib = b.addLibrary(.{
        .name = "mss32",
        .linkage = .dynamic,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = build_optimize,
            .imports = &.{
                .{ .name = "openmiles", .module = mod },
                .{ .name = "build_options", .module = build_opts_mod },
            },
            .link_libc = true,
            .sanitize_c = sanitize_c,
            .stack_protector = stackCanariesFor(build_optimize),
            // Even in ReleaseFast, the CodeView directory's PDB GUID derives
            // from the compile directory; stripping makes the bytes
            // path-independent.
            .strip = true,
        }),
    });

    lib.root_module.addIncludePath(b.path("deps"));
    lib.root_module.addIncludePath(b.path("src"));

    const c_impl = b.addObject(.{
        .name = "c_impl",
        .root_module = b.createModule(.{
            .target = target,
            .optimize = build_optimize,
            .link_libc = true,
            // c_impl links into the shared libmss32/mss32.dll: on ELF a
            // non-PIC object fails the link (`R_X86_64_64 cannot be used
            // against local symbol; recompile with -fPIC`), breaking every
            // explicit musl/glibc .so build while the PE link tolerated it.
            // PIC is a no-op for the PE image, so set it unconditionally.
            .pic = true,
            .sanitize_c = sanitize_c,
            .stack_protector = stackCanariesFor(build_optimize),
        }),
    });
    c_impl.root_module.addIncludePath(b.path("deps"));
    c_impl.root_module.addCSourceFile(.{
        .file = b.path("src/bindings/c_impl.c"),
        .flags = cFlagsFor(build_optimize, true),
    });

    lib.root_module.addObject(c_impl);

    // Full RELRO on ELF, stated rather than left to the linker default.
    // Compile.link_z_relro defaults true, yet Debug ELF builds ship no
    // GNU_RELRO segment even with it set (verified on zig 0.17.1: a default
    // Debug .so and test binaries have BIND_NOW but no RELRO, and the link
    // line carries no -z relro at all), so it guarantees nothing in Debug.
    // ReleaseFast is verified to carry GNU_RELRO + BIND_NOW (readelf on the
    // shipped .so and native_rib_test); stating the flag keeps the shipped
    // mode from depending on an optimize-mode default a Zig bump could
    // flip. No-op on PE (see above on PE hardening).
    //
    // Non-executable stack: Zig 0.17.1's Compile step has no noexecstack
    // field; GNU_STACK comes from the assembler/linker default. Verified on
    // the ReleaseFast ELF image: GNU_STACK is RW, not RWE. Stated so a Zig
    // bump changing the default fails review of this comment instead of
    // silently shipping an RWE stack.
    lib.link_z_relro = true;
    // Full RELRO also needs BIND_NOW (-z now): link_z_lazy=false is the
    // stated form of that half (Zig default false; stating it keeps a bump
    // that flipped the default from shipping partial RELRO, as above).
    lib.link_z_lazy = false;
    // PE ASLR likewise stated, not left to LLD: linker_dynamicbase defaults
    // true in Zig 0.17.1 (the other PE bit, NX_COMPAT, has no Compile field
    // and stays asserted in release.yml).
    lib.linker_dynamicbase = true;
    // TEXTREL likewise refused by state, not only by the install gate:
    // link_z_notext=false (Zig default) keeps text read-only.
    lib.link_z_notext = false;
    // (No lib.pie: Zig 0.17.1 refuses -fPIE on a dynamic library outright:
    // "dynamic libraries cannot be position independent executables". The
    // DYN type plus module pic=true on c_impl carries the guarantee.)
    b.installArtifact(lib);
    // The header is all a consumer compiles against, so it ships with the
    // build instead of being copied out of the source tree by hand.
    b.installFile("src/mss.h", "include/mss.h");

    // Tests. The Zig test runners link libc, so on a glibc host they would
    // pull the host crt1.o whose .sframe relocations the linker can't
    // process; they build against the musl test_target (as the C test exes
    // and native_rib_test do), which needs an openmiles module, translate-C
    // and c_impl for that target. The module is built on every host, not only
    // glibc: it gives the tests their own build_options (log_by_default off),
    // which reusing the library module would silently skip.
    const tb = addOpenmilesModule(b, test_target, build_optimize, test_opts_mod, sanitize_c);

    const mod_tests = b.addTest(.{
        .filters = test_filters,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/test_root.zig"),
            .target = test_target,
            .optimize = build_optimize,
            .link_libc = true,
            .pic = true,
            .stack_protector = stackCanariesFor(build_optimize),
            .imports = &.{
                .{ .name = "ma_c", .module = tb.ma },
                .{ .name = "tsf_c", .module = tb.tsf },
                // Share the same openmiles module the api wrappers import, so
                // test code and AIL_* exports exchange identical types.
                .{ .name = "openmiles", .module = tb.mod },
                .{ .name = "build_options", .module = test_opts_mod },
            },
        }),
    });
    // PIE + full RELRO on every ELF executable this build installs or runs:
    // a non-PIE EXEC loads at a fixed address (no ASLR) and a partial-RELRO
    // GOT stays writable. The shipped PE library is unaffected: its
    // DYNAMIC_BASE/NX_COMPAT come from LLD (see PE hardening above), and
    // pie/link_z_relro are no-ops there. In Debug Zig emits no GNU_RELRO
    // segment despite link_z_relro (see `lib` above); PIE and BIND_NOW
    // still apply.
    mod_tests.pie = true;
    mod_tests.link_z_relro = true;
    mod_tests.link_z_lazy = false;
    mod_tests.link_z_notext = false;
    mod_tests.linker_dynamicbase = true;
    mod_tests.root_module.addIncludePath(b.path("deps"));
    mod_tests.root_module.addIncludePath(b.path("src"));
    mod_tests.root_module.addObject(tb.c_impl);

    const run_mod_tests = b.addRunArtifact(mod_tests);
    const test_step = b.step("test", "Run tests");
    if (test_arch_blocked) {
        test_step.dependOn(&b.addFail(
            b.fmt("error: zig build test is not supported for the {s} target: Zig maps callconv(.winapi) by architecture and only x86/x86_64 map to a convention the test binaries compile with (aarch64_win is unimplemented in stage2, thumb fails its pointer casts, and other arches hit unreachable in std.lang), so the test binaries cannot compile. A plain `zig build` of the library on {s} succeeds; run the tests on an x86 host (see the aarch64 note in README.md).", .{ test_arch_name, test_arch_name }),
        ).step);
    } else if (test_filter == null or rootMatchesFilter(b, "test_root.zig", test_filter.?)) {
        // A filtered run compiles and runs only the root(s) whose declared
        // names contain the filter: the other binary would compile the
        // same bundle again to run zero tests (16s at ReleaseFast here).
        // Unfiltered, both run; an unreadable root reads as a match.
        test_step.dependOn(&run_mod_tests.step);
    }

    // Engine-internal unit tests: the `test` blocks inside the openmiles
    // module (e.g. callback-ABI regression tests beside the private bridges
    // they exercise). A file belongs to only one module, so these cannot join
    // test_root and get their own artifact rooted at the openmiles module's
    // source. They link the module tests' c_impl object (both are test_target
    // + build_optimize + sanitize_c): a second addObject would repeat a full
    // miniaudio+tsf compile (3s cold) for byte-identical work, while one
    // Compile step linked into two binaries is built once (shown as (reused)
    // in the --summary all trace).
    const engine_tests = b.addTest(.{
        .filters = test_filters,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/engine_test_root.zig"),
            .target = test_target,
            .optimize = build_optimize,
            .link_libc = true,
            .pic = true,
            .stack_protector = stackCanariesFor(build_optimize),
            .imports = &.{
                .{ .name = "ma_c", .module = tb.ma },
                .{ .name = "tsf_c", .module = tb.tsf },
                .{ .name = "build_options", .module = test_opts_mod },
            },
        }),
    });
    engine_tests.pie = true;
    engine_tests.link_z_relro = true;
    engine_tests.link_z_lazy = false;
    engine_tests.link_z_notext = false;
    engine_tests.linker_dynamicbase = true;
    engine_tests.root_module.addIncludePath(b.path("deps"));
    engine_tests.root_module.addIncludePath(b.path("src"));
    engine_tests.root_module.addObject(tb.c_impl);
    const run_engine_tests = b.addRunArtifact(engine_tests);
    if (!test_arch_blocked and (test_filter == null or rootMatchesFilter(b, "engine_test_root.zig", test_filter.?))) {
        test_step.dependOn(&run_engine_tests.step);
    }

    // Per-root run steps: a filtered run compiles only the binary whose
    // root collects a match, instead of both (the second binary's compile
    // is the same ReleaseFast cost the filter was avoiding). The Makefile
    // filtered recipes pick the step(s) from scripts/filter_roots.py
    // --targets; unfiltered `test` still runs both. These steps never
    // join `test`, and install nothing, so the default install and the
    // test-binaries collection gate are unchanged.
    const test_main_step = b.step("test-main", "Run the src/test_root.zig test binary only (FILTER picks this one)");
    if (test_arch_blocked) {
        test_main_step.dependOn(&b.addFail(
            b.fmt("error: zig build test-main is not supported for the {s} target: the test binaries cannot compile there (see the test step above); run the tests on an x86 host", .{test_arch_name}),
        ).step);
    } else {
        test_main_step.dependOn(&run_mod_tests.step);
    }
    const test_engine_step = b.step("test-engine", "Run the src/engine_test_root.zig test binary only (FILTER picks this one)");
    if (test_arch_blocked) {
        test_engine_step.dependOn(&b.addFail(
            b.fmt("error: zig build test-engine is not supported for the {s} target: the test binaries cannot compile there (see the test step above); run the tests on an x86 host", .{test_arch_name}),
        ).step);
    } else {
        test_engine_step.dependOn(&run_engine_tests.step);
    }

    // Same two test binaries at the shipped baseline level (see
    // baseline_test_target), with their own baseline openmiles bundle: the
    // vendored conversions and the Zig float code take the shipped ISA's
    // code generation here, so a bit or contraction difference between the
    // native and shipped levels fails instead of passing unseen. This step
    // deliberately does not join `test`: the native run stays the fast
    // loop, and full-suite duplication belongs to the shipped-mode gate
    // (Makefile `test-baseline`), which filters to the conversion tests.
    const tb_baseline = addOpenmilesModule(b, baseline_test_target, build_optimize, test_opts_mod, sanitize_c);
    const mod_tests_baseline = b.addTest(.{
        .filters = test_filters,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/test_root.zig"),
            .target = baseline_test_target,
            .optimize = build_optimize,
            .link_libc = true,
            .pic = true,
            .stack_protector = stackCanariesFor(build_optimize),
            .imports = &.{
                .{ .name = "ma_c", .module = tb_baseline.ma },
                .{ .name = "tsf_c", .module = tb_baseline.tsf },
                .{ .name = "openmiles", .module = tb_baseline.mod },
                .{ .name = "build_options", .module = test_opts_mod },
            },
        }),
    });
    mod_tests_baseline.pie = true;
    mod_tests_baseline.link_z_relro = true;
    mod_tests_baseline.link_z_lazy = false;
    mod_tests_baseline.link_z_notext = false;
    mod_tests_baseline.linker_dynamicbase = true;
    mod_tests_baseline.root_module.addIncludePath(b.path("deps"));
    mod_tests_baseline.root_module.addIncludePath(b.path("src"));
    mod_tests_baseline.root_module.addObject(tb_baseline.c_impl);
    const engine_tests_baseline = b.addTest(.{
        .filters = test_filters,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/engine_test_root.zig"),
            .target = baseline_test_target,
            .optimize = build_optimize,
            .link_libc = true,
            .pic = true,
            .stack_protector = stackCanariesFor(build_optimize),
            .imports = &.{
                .{ .name = "ma_c", .module = tb_baseline.ma },
                .{ .name = "tsf_c", .module = tb_baseline.tsf },
                .{ .name = "build_options", .module = test_opts_mod },
            },
        }),
    });
    engine_tests_baseline.pie = true;
    engine_tests_baseline.link_z_relro = true;
    engine_tests_baseline.link_z_lazy = false;
    engine_tests_baseline.link_z_notext = false;
    engine_tests_baseline.linker_dynamicbase = true;
    engine_tests_baseline.root_module.addIncludePath(b.path("deps"));
    engine_tests_baseline.root_module.addIncludePath(b.path("src"));
    engine_tests_baseline.root_module.addObject(tb_baseline.c_impl);
    const test_baseline_step = b.step("test-baseline", "Run tests at the shipped baseline CPU level");
    const run_mod_tests_baseline = b.addRunArtifact(mod_tests_baseline);
    const run_engine_tests_baseline = b.addRunArtifact(engine_tests_baseline);
    if (test_arch_blocked) {
        test_baseline_step.dependOn(&b.addFail(
            b.fmt("error: zig build test-baseline is not supported for the {s} target: the test binaries cannot compile there (see the test step above); run the tests on an x86 host", .{test_arch_name}),
        ).step);
    } else {
        // Filtered runs compile only the matching root, as `test` does:
        // the baseline engine binary otherwise recompiles the bundle to
        // run zero conversion tests.
        if (test_filter == null or rootMatchesFilter(b, "test_root.zig", test_filter.?)) {
            test_baseline_step.dependOn(&run_mod_tests_baseline.step);
        }
        if (test_filter == null or rootMatchesFilter(b, "engine_test_root.zig", test_filter.?)) {
            test_baseline_step.dependOn(&run_engine_tests_baseline.step);
        }
    }
    // Per-root baseline steps, for the same filtered-run reason as
    // test-main/test-engine above: the shipped-baseline gate filters to
    // the conversion tests, which live only in the main root, so the
    // engine baseline binary (a full ReleaseFast compile) ran zero tests.
    const test_baseline_main_step = b.step("test-baseline-main", "Run the baseline main test binary only");
    if (test_arch_blocked) {
        test_baseline_main_step.dependOn(&b.addFail(
            b.fmt("error: zig build test-baseline-main is not supported for the {s} target: the test binaries cannot compile there (see the test step above); run the tests on an x86 host", .{test_arch_name}),
        ).step);
    } else {
        test_baseline_main_step.dependOn(&run_mod_tests_baseline.step);
    }
    const test_baseline_engine_step = b.step("test-baseline-engine", "Run the baseline engine test binary only");
    if (test_arch_blocked) {
        test_baseline_engine_step.dependOn(&b.addFail(
            b.fmt("error: zig build test-baseline-engine is not supported for the {s} target: the test binaries cannot compile there (see the test step above); run the tests on an x86 host", .{test_arch_name}),
        ).step);
    } else {
        test_baseline_engine_step.dependOn(&run_engine_tests_baseline.step);
    }

    // Build-only step: installs both test binaries under
    // zig-out/test-binaries/ without running them, so
    // scripts/check_test_collection.py reads each root's collected names from
    // the current tree's exact artifacts. A cache hit still copies them there
    // (the verbose trace names no artifact on a hit), and the copy is this
    // build's own output, so no stale cached binary passes as current. A
    // -Dtest-filter narrows both binaries, so the gate never pairs this step
    // with a filter.
    const install_test_binaries = b.step("test-binaries", "Build the two test binaries into zig-out/test-binaries/ without running them");
    const install_mod_tests = b.addInstallArtifact(mod_tests, .{
        .dest_dir = .{ .override = .{ .custom = "test-binaries" } },
        .dest_sub_path = "test_main",
    });
    if (!test_arch_blocked) install_test_binaries.dependOn(&install_mod_tests.step);
    const install_engine_tests = b.addInstallArtifact(engine_tests, .{
        .dest_dir = .{ .override = .{ .custom = "test-binaries" } },
        .dest_sub_path = "test_engine",
    });
    if (!test_arch_blocked) install_test_binaries.dependOn(&install_engine_tests.step);
    if (test_arch_blocked) {
        const fail = b.addFail(b.fmt("error: zig build test is not supported for the {s} target: Zig maps callconv(.winapi) by architecture and only x86/x86_64 map to a convention the test binaries compile with (aarch64_win is unimplemented in stage2, thumb fails its pointer casts, and other arches hit unreachable in std.lang), so the test binaries cannot compile. A plain `zig build` of the library on {s} succeeds; run the tests on an x86 host (see the aarch64 note in README.md).", .{ test_arch_name, test_arch_name }));
        install_test_binaries.dependOn(&fail.step);
    }

    // C test executables. Compiled by the `harnesses` step below, never
    // installed by the default step: a plain `zig build` ships only mss32
    // and mss.h, since the ~90 MiB of harnesses (four C-linked copies of the
    // library plus native_rib_test, mostly Debug info) would cost every build
    // and cross-compile a link nobody runs. The `test` step compiles mock.asi
    // and `zig build harnesses` every harness, so none breaks unnoticed;
    // `make harnesses` installs what it runs (native_rib_test + mock.asi,
    // plus test_media/ when present).
    const harness_step = b.step("harnesses", "Compile the C test harnesses and native_rib_test (installs nothing)");
    const c_tests = [_]struct { name: []const u8, source: []const u8 }{
        .{ .name = "play_test", .source = "tests/play_test.c" },
        .{ .name = "midi_test", .source = "tests/midi_test.c" },
        .{ .name = "full_suite", .source = "tests/full_suite.c" },
        .{ .name = "rib_test", .source = "tests/rib_test.c" },
    };
    for (c_tests) |t| {
        const obj = b.addObject(.{
            .name = b.fmt("{s}_obj", .{t.name}),
            .root_module = b.createModule(.{
                .target = test_target,
                .optimize = build_optimize,
                .link_libc = true,
                .pic = true,
                .stack_protector = stackCanariesFor(build_optimize),
                .sanitize_c = sanitize_c,
            }),
        });
        obj.root_module.addCSourceFile(.{
            .file = b.path(t.source),
            .flags = harnessFlagsFor(b, build_optimize),
        });
        obj.root_module.addIncludePath(b.path("src"));

        const exe = b.addExecutable(.{
            .name = b.fmt("{s}", .{t.name}),
            .root_module = b.createModule(.{
                .root_source_file = b.path("tests/c_harness_root.zig"),
                .target = test_target,
                .optimize = build_optimize,
                .link_libc = true,
                .pic = true,
                .sanitize_c = sanitize_c,
                .stack_protector = stackCanariesFor(build_optimize),
                .strip = strip_installed,
            }),
        });
        exe.pie = true;
        exe.link_z_relro = true;
        exe.link_z_lazy = false;
        exe.link_z_notext = false;
        exe.linker_dynamicbase = true;
        exe.root_module.addObject(obj);
        if (!test_arch_blocked) harness_step.dependOn(&exe.step);
    }

    // Mock ASI (Audio Stream Interface) plugin for testing plugin
    // discovery/loading. Built for test_target, not the user-selected target:
    // its only consumers are the musl-resolved test executables, and a libc
    // mismatch shows up as unrelocated data pointers crashing inside RIB_Main
    // callbacks.
    const mock_root_step = b.addWriteFile("mock_root.zig", "");
    const mock_asi = b.addLibrary(.{
        .name = "mock",
        .linkage = .dynamic,
        .root_module = b.createModule(.{
            .root_source_file = mock_root_step.add("mock_root.zig", ""),
            .target = test_target,
            .optimize = build_optimize,
            .link_libc = true,
            // As on the shipped library's c_impl: mock.asi is a shared
            // object, and its C source is this module's own TU.
            .pic = true,
            .stack_protector = stackCanariesFor(build_optimize),
            .sanitize_c = sanitize_c,
            .strip = strip_installed,
        }),
    });
    mock_asi.root_module.addCSourceFile(.{
        .file = b.path("tests/mock_asi.c"),
        .flags = harnessCFlagsFor(build_optimize),
    });
    // Full RELRO, stated as on `lib`: otherwise this installed library relies
    // on the optimize-mode linker default, and a default change ships it
    // partial-RELRO unnoticed.
    mock_asi.link_z_relro = true;
    mock_asi.link_z_lazy = false;
    // Same PE assertions as `lib` and test executables: ASLR (dynamicbase)
    // and text relocations refused by state, rather than relying on an
    // LLD/compile-step default a Zig bump could flip for this one
    // installed library. No-op on ELF (see `lib` above).
    mock_asi.linker_dynamicbase = true;
    mock_asi.link_z_notext = false;
    // Installed as mock.asi (dest_sub_path): plugin discovery only probes
    // *.asi/*.m3d/*.flt names (isPluginExtension), never the platform default
    // libmock.so / mock.dll.
    const install_mock = b.addInstallArtifact(mock_asi, .{
        .dest_dir = .{ .override = .{ .custom = "bin/plugins" } },
        .dest_sub_path = "mock.asi",
    });
    // Not on the install step: mock.asi is test-only (the plugin-loading test
    // and native_rib_test), installed by the `test` step below and the
    // install_harness step `make harnesses` runs, never by a plain build.
    // The harnesses step only compiles it (mock_asi.step, not install_mock):
    // that step is documented and used as compile-only, and install_mock
    // would write bin/plugins/mock.asi into the caller's --prefix, where a
    // later `make harnesses` or test run could read a stale copy.
    if (!test_arch_blocked) harness_step.dependOn(&mock_asi.step);
    if (test_arch_blocked) {
        const fail = b.addFail(b.fmt("error: zig build harnesses is not supported for the {s} target: Zig maps callconv(.winapi) by architecture and only x86/x86_64 map to a convention the harness binaries compile with (aarch64_win is unimplemented in stage2, thumb fails its pointer casts, and other arches hit unreachable in std.lang), so the harness binaries cannot compile. A plain `zig build` of the library on {s} succeeds; run the harnesses on an x86 host (see the aarch64 note in README.md).", .{ test_arch_name, test_arch_name }));
        harness_step.dependOn(&fail.step);
    }
    // The plugin-loading test reads zig-out/bin/plugins/mock.asi. A
    // cross-compile (-Dtarget=x86-windows) installs a PE image at that path,
    // so the test step re-installs its own-target copy first, else dlopen
    // fails with NotElfFile after any Windows build. The per-root steps
    // (every per-root step) run that same plugin-loading test
    // through `make test FILTER=...`, so they depend on the install too:
    // without it a clean tree fails with MissingMockPlugin and names no
    // step to run first. (A baseline step's conversion tests read no
    // fixture, but sharing the dep keeps every root step self-sufficient.)
    if (!test_arch_blocked) test_step.dependOn(&install_mock.step);
    if (!test_arch_blocked) test_main_step.dependOn(&install_mock.step);
    if (!test_arch_blocked) test_engine_step.dependOn(&install_mock.step);
    if (!test_arch_blocked) test_baseline_step.dependOn(&install_mock.step);
    if (!test_arch_blocked) test_baseline_main_step.dependOn(&install_mock.step);
    if (!test_arch_blocked) test_baseline_engine_step.dependOn(&install_mock.step);

    // Native RIB test. Reuses the musl-resolved test bundle (tb) to avoid the
    // glibc host crt1.o .sframe relocation the linker can't handle.
    // `harnesses` compiles it; only the `install-harness` step below installs
    // it (with mock.asi), never a plain `zig build`.
    const native_rib_test = b.addExecutable(.{
        .name = "native_rib_test",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/native_rib_test.zig"),
            .target = test_target,
            .optimize = build_optimize,
            .link_libc = true,
            .pic = true,
            .stack_protector = stackCanariesFor(build_optimize),
            .strip = strip_installed,
            .imports = &.{
                .{ .name = "openmiles", .module = tb.mod },
                .{ .name = "build_options", .module = test_opts_mod },
            },
        }),
    });
    native_rib_test.pie = true;
    native_rib_test.link_z_relro = true;
    native_rib_test.link_z_lazy = false;
    native_rib_test.link_z_notext = false;
    native_rib_test.linker_dynamicbase = true;
    native_rib_test.root_module.addIncludePath(b.path("deps"));
    native_rib_test.root_module.addIncludePath(b.path("src"));
    native_rib_test.root_module.addObject(tb.c_impl);
    if (!test_arch_blocked) harness_step.dependOn(&native_rib_test.step);
    const install_harness_step = b.step("install-harness", "Install native_rib_test and plugins/mock.asi (what `make harnesses` runs)");
    if (test_arch_blocked) {
        const fail = b.addFail(b.fmt("error: zig build install-harness is not supported for the {s} target: Zig maps callconv(.winapi) by architecture and only x86/x86_64 map to a convention the harness binaries compile with (aarch64_win is unimplemented in stage2, thumb fails its pointer casts, and other arches hit unreachable in std.lang), so the harness binaries cannot compile. A plain `zig build` of the library on {s} succeeds; run the harnesses on an x86 host (see the aarch64 note in README.md).", .{ test_arch_name, test_arch_name }));
        install_harness_step.dependOn(&fail.step);
    }
    if (!test_arch_blocked) install_harness_step.dependOn(&install_mock.step);
    if (!test_arch_blocked) install_harness_step.dependOn(&b.addInstallArtifact(native_rib_test, .{}).step);
    // Install the test media (WAV/MIDI/SoundFont) beside the test exes, which
    // look up test_media/test.{wav,mid,sf2} relative to their own directory.
    // The directory is gitignored ("provide your own"), so skip the install
    // when absent (e.g. CI) instead of failing, and say which happened: the
    // install tree differs, and a silently fixture-less build reads as
    // passing. Track the package root contents so a cached configuration
    // cannot keep the fixture-less shape after test_media/ appears, or keep
    // installing it after removal.
    //
    // The absent-fixtures note is a step, not a configure-time print: zig
    // runs build.zig to collect --help options, so a print reached stderr of
    // `zig build --help` and every uncached plain build. As an
    // install-harness step it prints only when that step runs.
    b.dependOnDirectoryContents(b.path("."));
    if (b.root.access(b.graph.io, "test_media", .{})) |_| {
        const install_media = b.addInstallDirectory(.{
            .source_dir = b.path("test_media"),
            .install_dir = .bin,
            .install_subdir = "test_media",
        });
        if (!test_arch_blocked) install_harness_step.dependOn(&install_media.step);
    } else |_| {
        if (!test_arch_blocked) {
            // Not `"sh" -c`: a native Windows host has no POSIX shell on
            // PATH, and the note needs no shell. The build runner itself
            // (`zig run` on a literal) prints it on every host, in the
            // same caches the outer build uses.
            const note_src = b.addWriteFiles().add("note_test_media.zig", "pub fn main() !void { @import(\"std\").debug.print(\"note: test_media/ not found, test fixtures are not installed\\n\", .{}); }\n");
            const note = b.addSystemCommand(&.{ "zig", "run" });
            note.stdio = .inherit;
            note.addFileArg(note_src);
            install_harness_step.dependOn(&note.step);
        }
    }

    // Compile-only, install-nothing: every artifact the graph defines, at
    // the requested mode, so a Debug-only error (or a compiler crash only
    // that mode hits) fails here instead of in the next person's edit loop.
    // Depends on compile steps, never install steps, so it leaves the
    // output directory untouched. Baseline binaries join only when no
    // filter selects a root: a filter matching one root has no tests for
    // the other root's baseline binary to run.
    const compile_all_step = b.step("compile-all", "Compile every artifact without installing or running anything");
    compile_all_step.dependOn(&lib.step);
    if (test_arch_blocked) {
        const fail = b.addFail(b.fmt("error: zig build compile-all is not supported for the {s} target: the test and harness binaries cannot compile there (see the test step above); run it on an x86 host", .{test_arch_name}));
        compile_all_step.dependOn(&fail.step);
    } else {
        compile_all_step.dependOn(&mod_tests.step);
        compile_all_step.dependOn(&engine_tests.step);
        compile_all_step.dependOn(harness_step);
        if (test_filter == null or rootMatchesFilter(b, "test_root.zig", test_filter.?)) {
            compile_all_step.dependOn(&mod_tests_baseline.step);
        }
        if (test_filter == null or rootMatchesFilter(b, "engine_test_root.zig", test_filter.?)) {
            compile_all_step.dependOn(&engine_tests_baseline.step);
        }
    }
}
