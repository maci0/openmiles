const std = @import("std");
const builtin = @import("builtin");

/// Every -Dmss-version value, in the order the help text and the rejection
/// message list them. The encoded column is the packed major*10+minor form a
/// caller passes to src/mss.h as OPENMILES_MSS_VERSION; it is spelled out
/// rather than computed because a computed message is a build failure to
/// reproduce, and the list is short enough to read as a table.
const mss_version_map = [_]struct { k: []const u8, v: u16 }{
    .{ .k = "3", .v = 30 },   .{ .k = "4", .v = 40 },
    .{ .k = "5", .v = 50 },   .{ .k = "6", .v = 66 },
    .{ .k = "6.0", .v = 60 }, .{ .k = "6.1", .v = 61 },
    .{ .k = "6.5", .v = 65 }, .{ .k = "6.6", .v = 66 },
    .{ .k = "7", .v = 70 },   .{ .k = "8", .v = 80 },
    .{ .k = "9", .v = 90 },
};

/// The accepted values as one comma-separated string, derived from the map so
/// the help text and the rejection message cannot name a different set. The
/// buffer is a global const rather than a comptime var because a slice that
/// points into a comptime var is not allowed at container scope.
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

/// A quoted build.zig.zon field read at configure time. Best-effort: a tree
/// whose zon cannot be read reports an empty value instead of failing the
/// configure step over a display string; the caller decides whether that is
/// fatal (the pinned-Zig gate does, projectVersion does not).
fn zonField(b: *std.Build, marker: []const u8) []const u8 {
    const io = b.graph.io;
    // Read this package's zon via b.root, not the cwd: as a dependency the
    // cwd is the consumer's root, whose .version/.minimum_zig_version are
    // the consumer's, so the pin gate would enforce the consumer's pin
    // (or pass vacuously) and build_options.version would name the
    // consumer's release. b.root is this package's Cache.Path (build root
    // for a direct build, the fetched tree for a dependency); its handle
    // plus sub_path is exactly what Path.openFile joins. Track the file
    // so a cached configuration cannot go stale when the zon changes.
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

/// The project version, read from build.zig.zon's `.version` at configure
/// time. build.zig.zon is the one place the version is declared (see
/// scripts/check_release_version.py); the harnesses under tests/ name it on
/// --version through the build_options module and -DTEST_VERSION below,
/// rather than restating a literal that drifts one release behind.
fn projectVersion(b: *std.Build) []const u8 {
    return zonField(b, ".version");
}

/// The pinned Zig version read from build.zig.zon's `.minimum_zig_version`,
/// formatted the same way `zig version` prints it, so build.zig can refuse
/// any other compiler on the raw `zig build` path too. Zig itself only
/// enforces that field as a floor, so without this check a newer zig builds
/// silently and output no gate compared against the references ships.
/// `builtin.zig_version` is the compiler running this build script.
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

/// Size cap for one source file read while looking for test names. The
/// largest file in src/ is a fraction of this; a bigger one is skipped rather
/// than failing the configure step over a read limit.
const max_test_scan_bytes: usize = 16 * 1024 * 1024;

/// The number of `test "name"` declarations under src/ whose name contains
/// `filter`, and whether the one named `want` (may be null) is among them.
/// The scan walks the whole tree instead of stopping at the first hit,
/// because whether the filter names only `want` is a question about every
/// name it matches. Same shape the runner matches, read from sources
/// rather than the compiled list, so a rejected filter never costs a build.
fn testNameMatch(b: *std.Build, filter: []const u8, want: ?[]const u8) struct { count: usize, want_matched: bool } {
    const io = b.graph.io;
    // Same package-root rule as zonField: under a consumer the cwd is the
    // consumer's root, and a walk of its src/ would answer the filter
    // question about the wrong tree. Track it so a cached configuration
    // cannot carry a verdict computed over a tree that has since changed.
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
        // Read through the entry's own directory handle: entry.path is
        // relative to the directory being walked, not to the cwd.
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
        countTestNames(src, filter, want, &count, &want_matched);
    }
    if (unreadable) {
        std.debug.print("error: -Dtest-filter scan left a source unread: refusing to report no match over an incomplete scan\n", .{});
        std.process.exit(2);
    }
    return .{ .count = count, .want_matched = want_matched };
}

/// Count the `test "name"` declarations in one source whose name contains
/// `filter`, noting whether the one named `want` is among them. Only the
/// literal form is read, which is the only one the tree uses; a name built
/// at comptime from pieces is invisible here, and a filter naming it is
/// reported as unmatched.
fn countTestNames(src: []const u8, filter: []const u8, want: ?[]const u8, count: *usize, want_matched: *bool) void {
    const decl = "test \"";
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, src, pos, decl)) |at| {
        const start = at + decl.len;
        const end = std.mem.indexOfScalarPos(u8, src, start, '"') orelse return;
        const name = src[start..end];
        if (std.mem.indexOf(u8, name, filter) != null) {
            count.* += 1;
            if (want) |w| {
                if (std.mem.eql(u8, name, w)) want_matched.* = true;
            }
        }
        pos = end + 1;
    }
}

const OpenmilesModule = struct {
    mod: *std.Build.Module,
    c_impl: *std.Build.Step.Compile,
    ma: *std.Build.Module,
    tsf: *std.Build.Module,
};

// C sources compile with warnings as errors. The set beyond -Wall -Wextra is
// the correctness and portability groups the tree already passes: -Wpedantic
// for anything outside c99, -Wshadow for a variable that hides another, the
// two prototype groups for declarations that do not match a header, -Wvla for
// stack arrays of unknown size, -Wformat=2 for a format string that does not
// match its arguments, -Wwrite-strings for a string literal written through a
// mutable pointer, -Wenum-conversion for an enum that changed width under a
// value, -Winit-self for an initializer that reads its own storage,
// -Wredundant-decls for a declaration repeated in the same scope,
// -Wnested-externs for a function defined inside an extern block,
// -Wpointer-arith for arithmetic on void* or a function pointer,
// -Wjump-misses-init for a jump over an initialization,
// -Wtautological-compare for a comparison that is always true or false,
// -Wnull-dereference for a load through a known-null pointer,
// -Wmisleading-indentation for a statement indented as if guarded when it
// is not (the goto-fail shape), -Wstrict-aliasing=2 for an access through an
// incompatible type, -Wshadow-all for a local hiding any outer name
// (stricter than -Wshadow, which clang only applies above), -Wunused and
// its but-set-variable/parameter siblings for dead stores, -Wmissing-declarations
// for a definition with no header declaration, -Wdate-time for __DATE__/
// __TIME__ expanding into an image, -Wtautological-bitwise-compare and
// -Wself-assign for a comparison or assignment that cannot change anything,
// -Wassign-enum for an enum value assigned through the wrong type,
// -Wconstant-conversion and -Widiomatic-parentheses and -Wbool-conversion
// for a value folded or grouped in a way that changes it silently,
// -Wnonnull for passing null where an attribute forbids it and
// -Wstack-protector for a function with no canary the caller assumes gets one,
// -Wconditional-uninitialized for maybe-uninitialized reads, -Wnarrowing and
// -Wint-conversion and -Wfloat-overflow-conversion (not -Wconversion/-
// Wsign-conversion: vendored miniaudio.h trips those wholesale, so enabling
// them here would silence the signal in the vendored headers too),
// -Wenum-compare-switch, -Winfinite-recursion, and -Wover-aligned.
// -Wextra-semi and -Wshift-sign-overflow join them: an empty declaration
// after a qualifier macro, and a shift of a signed value into its sign bit,
// both pass silently today and fail a reader who trusts the set.
// -Wformat-security, -Wint-to-pointer-cast and -Wpointer-to-int-cast join
// them too: a format string that is not a literal, and an int/pointer cast
// that truncates or fabricates, both pass silently today.
//
// The tests/*.c harnesses compile under a wider set (c_flags_harness):
// they include no vendored implementation header, so the groups vendored
// miniaudio.h trips wholesale — float equality, alignment-raising casts,
// implicit narrowing conversions, double promotion, const-dropping casts,
// unannotated fall-through, and a missing format attribute — are errors
// there rather than noise from code this tree does not maintain. The
// public header gate (check_header.py) and the documentation snippets
// (check_examples.py) compile mss.h alone and carry the same wider set,
// so a construct a consumer copying the header would hit fails here.
// c_impl.c stays on the narrower set: it defines the vendored headers,
// and widening it would fail on their lines, not ours.
//
// -Wstrict-overflow=2 is the last group, and the one that is about the build
// rather than the source: a signed overflow that is only undefined once the
// optimizer assumes it cannot happen. At -O0 it is a plain overflow.
//
// -D_FORTIFY_SOURCE=2 turns the libc headers' checked variants on
// (a bounds-known memcpy/strcpy becomes a call that traps instead of
// overrunning). It needs optimization to do anything, so it is only
// passed to non-Debug compiles (cFlagsFor below): at -O0 it does
// nothing on musl or Windows, but glibc's features.h emits a
// `#warning _FORTIFY_SOURCE requires compiling with optimization`,
// which -Werror turns into a total failure of every C translation
// unit on a glibc target — so an explicit `-Dtarget=x86_64-linux-gnu`
// Debug build broke while the musl test target masked it.
// `zig build test`'s C compiles pass it too on non-Debug builds, which
// is why the error set is otherwise the same in Debug.
//
// Four of them need a counter-flag, each for vendored code, never ours:
// -Wno-c11-extensions because tml.h declares an anonymous union, and
// -Wno-format-nonliteral because miniaudio.h passes a format string through a
// parameter, and -Wno-gcc-install-dir-libstdcxx because clang warns when
// several GCC installs are present and -Werror would fail every C compile on
// a multi-GCC host (these files use no C++ headers, so the choice is moot).
// c_impl.c additionally silences -Wnull-pointer-subtraction because
// vendored tsf.h computes struct member offsets via
// ((struct tsf_region*)0)->FIELD pointer math.
//
// -Wno-gcc-install-dir-libstdcxx is about the host, not the source: the
// bundled clang warns when two GCC installations share a prefix, because a
// future clang would pick the libstdc++-bearing one over the one it picked
// today. Nothing here includes a C++ header, so which GCC clang would pick
// cannot change a compile; on a host with two GCCs the warning plus -Werror
// fails every C translation unit before it is read. Drop it when the pinned
// clang stops warning, or when a C++ translation unit joins the build.
const c_flags = [_][]const u8{
    "-std=c99",                    "-Wall",                       "-Wextra",               "-Werror",
    "-Wpedantic",                  "-Wno-c11-extensions",         "-Wshadow",              "-Wstrict-prototypes",
    "-Wold-style-definition",      "-Wvla",                       "-Wformat=2",            "-Wno-format-nonliteral",
    "-Wwrite-strings",             "-Wenum-conversion",           "-Winit-self",           "-Wredundant-decls",
    "-Wnested-externs",            "-Wpointer-arith",             "-Wstrict-overflow=2",   "-Wno-gcc-install-dir-libstdcxx",
    "-Wjump-misses-init",          "-Wtautological-compare",      "-Wnull-dereference",    "-Wmisleading-indentation",
    "-Wstrict-aliasing=2",         "-Wshadow-all",                "-Wunused",              "-Wunused-but-set-variable",
    "-Wunused-but-set-parameter",  "-Wmissing-declarations",      "-Wdate-time",           "-Wtautological-bitwise-compare",
    "-Wself-assign",               "-Wassign-enum",               "-Wconstant-conversion", "-Widiomatic-parentheses",
    "-Wbool-conversion",           "-Wdocumentation",             "-Wparentheses",         "-Wsign-compare",
    "-Wunreachable-code",          "-Wthread-safety",             "-Wnarrowing",           "-Wint-conversion",
    "-Wfloat-overflow-conversion", "-Wconditional-uninitialized", "-Wenum-compare-switch", "-Winfinite-recursion",
    "-Wover-aligned",              "-Wextra-semi",                "-Wshift-sign-overflow", "-Wnonnull",
    "-Wstack-protector",           "-Wformat-security",           "-Wint-to-pointer-cast", "-Wpointer-to-int-cast",
};
// The wider set for translation units with no vendored implementation
// header: every tests/*.c harness, and (by copy, held to this list by
// check_toolchain_pins.py) the mss.h and documentation-snippet gates.
// Each group below trips vendored miniaudio.h when c_impl.c defines it,
// which is why c_impl.c does not carry them; see c_flags above.
const c_flags_harness = c_flags ++ [_][]const u8{
    "-Wcast-align",                         "-Wcast-qual",                "-Wdouble-promotion",
    "-Wfloat-equal",                        "-Wimplicit-fallthrough",     "-Wimplicit-int-conversion",
    "-Wint-in-bool-context",                "-Wmissing-format-attribute", "-Wshorten-64-to-32",
    "-Wtautological-unsigned-zero-compare", "-Wuninitialized",
};
const c_flags_harness_fortify = c_flags_harness ++ [_][]const u8{"-D_FORTIFY_SOURCE=2"};
const c_flags_tsf = c_flags ++ [_][]const u8{"-Wno-null-pointer-subtraction"};
const c_flags_fortify = c_flags ++ [_][]const u8{"-D_FORTIFY_SOURCE=2"};
const c_flags_tsf_fortify = c_flags_fortify ++ [_][]const u8{"-Wno-null-pointer-subtraction"};

/// The C flag set for one compile: the fortified variant outside
/// Debug, the plain set in Debug (see the _FORTIFY_SOURCE note above).
fn cFlagsFor(optimize: std.lang.Optimize, tsf: bool) []const []const u8 {
    if (optimize == .debug) return if (tsf) &c_flags_tsf else &c_flags;
    return if (tsf) &c_flags_tsf_fortify else &c_flags_fortify;
}

/// The harness flag set for one compile: c_flags_harness, fortified
/// outside Debug exactly as cFlagsFor fortifies the plain set. The
/// fortified form is a separate const because the `++` result cannot
/// outlive this frame as a slice of a temporary.
fn harnessCFlagsFor(optimize: std.lang.Optimize) []const []const u8 {
    if (optimize == .debug) return &c_flags_harness;
    return &c_flags_harness_fortify;
}

/// The flag set for a tests/*.c harness compile: the harness set above plus
/// the project version from build.zig.zon, so --version on a harness names
/// the project (tests/test_utils.h) without a second literal to drift. The
/// version is quoted for the C preprocessor; the shell-free argv keeps the
/// quotes, so no further escaping is needed.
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
/// Zig 0.17.1 emits the canary itself, so the check is not a call to
/// __security_check_cookie and a search for that symbol in the shipped image
/// finds nothing: with this on, the x86-windows ReleaseFast DLL carries about
/// 78 KiB more .text than without it.
///
/// The gate is the optimize mode, not the target. `zig -fstack-protector` only
/// means anything in an unsafe build, and a Debug compile fails outright with
/// "the selected target does not support stack protection" on every target,
/// gnu and musl alike, where a safe build already has Zig's own bounds and
/// integer checks doing the same job.
fn stackCanariesFor(optimize: std.lang.Optimize) bool {
    return optimize != .debug;
}

/// Build an (anonymous) openmiles module plus its c_impl object for a given
/// resolved target. Used to produce a musl-targeted copy for the native test
/// executables on a glibc host (see `test_target`).
fn addOpenmilesModule(
    b: *std.Build,
    rtarget: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    build_opts_mod: *std.Build.Module,
    sanitize_c: ?std.zig.SanitizeC,
) OpenmilesModule {
    const tma = b.addTranslateC(.{ .root_source_file = b.path("deps/miniaudio.h"), .target = rtarget, .optimize = optimize });
    // Same unused-surface defines as c_impl.c, which is the only TU that
    // compiles the miniaudio implementation: without them this declaration
    // view keeps ma_encoder/ma_waveform/ma_resource_manager symbols the
    // implementation no longer provides.
    for ([_][]const u8{ "MA_NO_ENCODING", "MA_NO_GENERATION", "MA_NO_RESOURCE_MANAGER" }) |def| tma.defineCMacro(def, "");
    tma.addIncludePath(b.path("deps"));
    const ma = tma.createModule();

    const ttsf = b.addTranslateC(.{ .root_source_file = b.path("deps/tsf_tml.h"), .target = rtarget, .optimize = optimize });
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
    // Exact toolchain pin on every path, including raw `zig build`: Zig
    // enforces `.minimum_zig_version` only as a floor, so a newer zig
    // would otherwise build silently with output no gate compared
    // against the references. Makefile's check-toolchain refuses the
    // same mismatch earlier and with a shorter message; this is the
    // refusal for callers who never run make (README's raw commands,
    // CI's direct `zig build` steps, a consumer's `zig build`).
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
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    // Pin locale/timezone/hash seed for this process and children on the
    // raw `zig build` path, matching the Makefile and CI exports: an
    // ambient host value must not reach a gate subprocess or a codegen
    // sort and make a local artifact differ from CI's.
    for ([_][2][]const u8{ .{ "LC_ALL", "C" }, .{ "TZ", "UTC" }, .{ "PYTHONHASHSEED", "0" } }) |kv| {
        b.graph.environ_map.put(kv[0], kv[1]) catch |err| {
            std.debug.print("error: cannot pin {s} for build subprocesses: {t}\n", .{ kv[0], err });
            std.process.exit(1);
        };
    }

    // -Dsanitize builds every C translation unit with the undefined-behaviour
    // sanitizer, which is the only gate that sees the UB Zig's own safety
    // checks cannot: c_impl.c, the tests/*.c harnesses, the mock plugin, and
    // the vendored tsf.h/miniaudio.h code that translate-C pulls into the Zig
    // modules. Nothing else in the tree looks for it, and the source carries
    // the scars of a run that was done by hand (see the aligned decode scratch
    // buffer in src/api/rib.zig), so the mode is a first-class build option and
    // a Makefile target rather than an ad-hoc invocation.
    //
    // Debug is forced: the sanitizer needs the safety checks and the debug
    // info it reports against, and an explicit -Doptimize=ReleaseFast would
    // silently strip both out from under it.
    const sanitize = b.option(bool, "sanitize", "Instrument the C sources with the undefined-behaviour sanitizer (forces Debug)") orelse false;
    const sanitize_c: ?std.zig.SanitizeC = if (sanitize) .full else null;
    const build_optimize: std.lang.Optimize = if (sanitize) .debug else optimize;
    // -Doptimize is ignored under -Dsanitize, so a build that asked for both
    // says so rather than producing an uninstrumented release and reporting it
    // as a sanitizer run.
    if (sanitize and optimize != .debug) {
        std.debug.print("note: -Dsanitize forces -Doptimize=Debug (requested {s})\n", .{@tagName(optimize)});
    }

    // The native test executables (the C harnesses + native_rib_test) are real
    // executables that pull the host's C-runtime startup object. On a modern
    // glibc host, crt1.o now carries a .sframe section whose R_X86_64_PC64
    // relocations neither Zig's self-hosted ELF linker nor its bundled LLD can
    // process. Build those test exes against musl instead (Zig ships its own
    // self-contained musl crt), which sidesteps the host crt1.o entirely. Cross
    // targets and the shipped library keep the user-selected target unchanged.
    const host_is_glibc_linux = target.result.os.tag == .linux and target.result.abi == .gnu;
    const test_target = if (host_is_glibc_linux)
        b.resolveTargetQuery(.{ .cpu_arch = target.result.cpu.arch, .os_tag = .linux, .abi = .musl })
    else
        target;

    // Preflight for the test steps only: the test and harness roots declare
    // `callconv(.winapi)` callbacks, and std.lang maps that convention by
    // architecture. Only x86 and x86_64 get a convention the stage2 backend
    // implements here: aarch64 maps to `aarch64_aapcs_win`, which stage2 does
    // not implement (dozens of "calling convention ... not supported" errors),
    // thumb maps to a convention whose function pointers then fail to cast,
    // and every other arch hits `unreachable` in std.lang. All three name
    // neither the cause nor the remedy. `zig build` of the library succeeds
    // on those targets (no stdcall export is emitted off x86-Windows), so
    // this must gate only the steps that compile test code -- attached after
    // those steps exist below, never to the default install step.
    const test_arch_blocked = switch (test_target.result.cpu.arch) {
        .x86, .x86_64 => false,
        else => true,
    };
    const test_arch_name = @tagName(test_target.result.cpu.arch);

    // The shipped DLL is stripped in every mode (see the lib module below).
    // The other installed artifacts, the C test executables, native_rib_test
    // and the mock plugin, are stripped only outside Debug: an unstripped PE
    // carries a CodeView directory pointing at a PDB whose GUID is derived from
    // the compile directory, so the same source built from two different paths
    // yields different bytes and the build path lands in the CI artifact. A
    // Debug build keeps its symbols so a test panic still names a function.
    const strip_installed = build_optimize != .debug;

    // Target MSS version: gates which API groups are compiled/exported so the
    // DLL is ABI-shaped like a specific Miles release. Encoded major*10+minor:
    // 30=3.x, 40=4.x, 50=5.x, 60=6.0, 61=6.1, 65=6.5, 66=6.6, 70=7.x, 80=8.x,
    // 90=9.x (default 9, the newest).
    // The accepted values are listed once, in mss_version_map, and rendered
    // from it for both the --help text and the rejection message. A version
    // that could be added to the map without either of those naming it is a
    // typo reported against a stale list.
    // Two spellings of one option. `zig build -Dmss-version=5` reads better at
    // a prompt and is what the docs and the workflows use, but a consuming
    // project's `b.dependency("openmiles", .{.mss_version = 5})` turns the
    // struct field into `-Dmss_version=5`, and a field name cannot hold a
    // hyphen. Without the second spelling that call fails on an unknown
    // option, and a project depending on the module cannot pick the version
    // the module was written against at all.
    const mss_version_help_text = b.fmt("Target MSS version ({s})", .{mss_version_help});
    const mss_version_str = b.option([]const u8, "mss-version", mss_version_help_text) orelse
        b.option([]const u8, "mss_version", mss_version_help_text) orelse
        "9";
    const mss_version: u16 = parseMssVersion(mss_version_str) orelse {
        std.debug.print("error: invalid -Dmss-version='{s}'\n", .{mss_version_str});
        std.debug.print("       valid values: {s}\n", .{mss_version_help});
        std.process.exit(2);
    };
    // Run only the tests whose name contains this substring. The full suite
    // takes minutes; this is the edit-test loop for one test. A filter that
    // names no test is rejected here rather than left to run: zig exits 0 on a
    // zero-test run, so a typo would read as a pass.
    const test_filter = b.option([]const u8, "test-filter", "Only run tests whose name contains this substring");
    if (test_filter) |f| {
        // An empty filter is a substring of every test name, so it would
        // pass the match check below and run the whole suite behind a
        // spelling that looks narrowed (`make test FILTER=` reaches zig
        // the same way): refuse it as the typo it is, on the same exit 2
        // as the no-match refusal below.
        if (f.len == 0) {
            std.debug.print("error: -Dtest-filter must not be empty\n", .{});
            std.debug.print("       run without -Dtest-filter to run the whole suite\n", .{});
            std.process.exit(2);
        }
        // One scan answers both filter questions: no match at all, and
        // whether the filter names only the shipped-mode wall-clock test.
        const swap_test = "a swap whose bank is still rendering returns instead of waiting forever";
        const match = testNameMatch(b, f, swap_test);
        if (match.count == 0) {
            std.debug.print("error: no test name in src/ contains '{s}'\n", .{f});
            std.debug.print("       run without -Dtest-filter to run the whole suite\n", .{});
            std.process.exit(2);
        }
        // "a swap whose bank ..." asserts a wall-clock bound that only holds
        // in ReleaseFast (src/engine/midi.zig) and skips in every other mode.
        // Asked for by name through the single-test loop it must not pass
        // with nothing run: refuse here, on the raw zig path every caller
        // shares, and name the shipped route. An unfiltered run leaves it
        // out and prints the skip note (scripts/print_test_skips.sh).
        // Refuse when this filter's only match is that test: a substring
        // shorter than the old needle ("swap whose bank", "waiting
        // forever") names it alone just as surely, while a broad filter
        // ("bank") also runs real tests and keeps its skip note; the
        // superstring spelling (the whole name plus more) matches it
        // alone too, unless it also contains another declared name.
        if (match.want_matched and match.count == 1 and build_optimize != .fast) {
            std.debug.print("error: 'a swap whose bank...' asserts its wall-clock bound only in the shipped ReleaseFast mode and skips in {s}; run: zig build test -Doptimize=ReleaseFast -Dtest-filter=\"{s}\"\n", .{ @tagName(build_optimize), f });
            std.process.exit(2);
        }
    }
    const test_filters: []const []const u8 = if (test_filter) |f| &.{f} else &.{};

    const build_opts = b.addOptions();
    build_opts.addOption(u16, "mss_version", mss_version);
    build_opts.addOption(bool, "log_by_default", true);
    build_opts.addOption([]const u8, "version", projectVersion(b));
    const build_opts_mod = build_opts.createModule();

    // The test bundle gets its own options module so a Debug test run does not
    // log by default: the suite runs from the repository root, where the
    // appending debug log would reach its 64 MiB cap on every run and bury the
    // test output in engine trace. OPENMILES_DEBUG=1 still turns it on.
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
    for ([_][]const u8{ "MA_NO_ENCODING", "MA_NO_GENERATION", "MA_NO_RESOURCE_MANAGER" }) |def| translate_ma.defineCMacro(def, "");
    const ma_mod = translate_ma.createModule();

    const translate_tsf = b.addTranslateC(.{
        .root_source_file = b.path("deps/tsf_tml.h"),
        .target = target,
        .optimize = build_optimize,
    });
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

    // Shared Library: drop-in replacement for mss32.dll (Miles Sound System)
    //
    // The PE hardening this image gets is the canary from stack_canaries plus
    // what the linker sets on its own: LLD marks the image DYNAMIC_BASE and
    // NX_COMPAT, and release.yml asserts both on the built DLL before it is
    // published. Control Flow Guard is the third PE bit and Zig 0.17.1 exposes
    // no build option to turn it on (no guard_cf/control-flow field exists in
    // std.Build.Module or the linker target), so the DLL ships without it;
    // release.yml asserts GUARD_CF is clear. Re-check all three on a Zig bump
    // rather than assuming a newer toolchain adds them.
    //
    // Reproducibility, verified by building twice from different paths (and
    // under different TZ/LC_ALL): the PE Time/Date field is a hash of the
    // image content, not a clock timestamp ("This is a reproducible build
    // file hash, not a timestamp" in objdump's reading), so it is identical
    // across builds and unaffected by SOURCE_DATE_EPOCH, which zig ignores
    // for this field. The remaining path carrier was the CodeView/PDB
    // directory below; .strip drops the CodeView record (the Debug
    // Directory entry itself remains, pointing at an all-zero .buildid
    // record), and both release.yml and package_release.sh now assert no
    // CodeView/debug section survives in the shipped bytes rather than
    // trusting the flag. Scope: this holds for the stripped release modes
    // (ReleaseFast, and ReleaseSafe verified the same way). A Debug image
    // is not byte-reproducible: zig 0.17.1 numbers anonymous comptime
    // declarations in parallel-codegen order, so two Debug builds differ
    // in __anon_N symbol names even from the same path, and the PE
    // CodeView record's GUID is derived from the compile directory. No
    // build option controls either; nothing shipped or compared is Debug.
    //
    // Stack canaries: .stack_protector is set on this library's root module
    // and on c_impl. The imported openmiles/ma/tsf modules carry no
    // per-module flag (verified: flipping it on them alone leaves the
    // ReleaseFast DLL byte-identical), so the root module's setting is the
    // one that reaches the linked image; enabling it on the imports as well
    // would be a no-op today and is left off rather than duplicated.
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
            .stack_protector = stackCanariesFor(build_optimize),
            // ReleaseFast optimizes, but the linked image still carries a
            // CodeView directory pointing at a PDB whose GUID is derived from
            // the compile directory, so two builds of one commit at different
            // paths produce different DLL bytes. Stripping drops the directory,
            // which is what makes the shipped artifact path independent.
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
            // c_impl is linked into the shared libmss32/mss32.dll: on ELF
            // targets a non-PIC object fails the link outright
            // (`R_X86_64_64 cannot be used against local symbol; recompile
            // with -fPIC`), which broke every explicit musl/glibc .so
            // build while the Windows PE link tolerated it. PIC is a
            // no-op for the PE image, so set it unconditionally.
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

    // Full RELRO on ELF targets, stated rather than left to the linker
    // default: Compile.link_z_relro defaults true, but Debug ELF builds
    // ship no GNU_RELRO segment (verified: default zig build .so has
    // BIND_NOW yet no RELRO), so the shipped mode must not depend on the
    // optimize-mode default staying as it is. No-op on PE (see above).
    //
    // Non-executable stack: Zig 0.17.1's Compile step has no noexecstack
    // knob (no such field exists; the GNU_STACK segment comes from the
    // assembler/linker default). Verified on the ReleaseFast ELF image:
    // GNU_STACK is RW, not RWE, so the stack is non-executable without
    // asking. Stated here so a Zig bump that changes the default fails
    // review of this comment rather than silently shipping an RWE stack.
    lib.link_z_relro = true;
    b.installArtifact(lib);
    // The header is the only thing a consumer compiles against, so it ships
    // with the build rather than being copied out of the source tree by hand.
    b.installFile("src/mss.h", "include/mss.h");

    // Tests. The Zig test runners are real executables that link libc, so on a
    // glibc host they would pull the host crt1.o whose .sframe relocations the
    // linker can't process. Build them against the musl test_target instead
    // (same rationale as the C test exes / native_rib_test above), which needs
    // an openmiles module + translate-C + c_impl resolved for that target.
    // The module is built for the test bundle on every host, not just a glibc
    // one: it is what gives the tests their own build_options (log_by_default
    // off), which reusing the library module would silently skip.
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
    // a non-PIE EXEC loads at a fixed address and a partial-RELRO GOT stays
    // writable, so neither gets ASLR or a read-only GOT. The shipped PE
    // library is unaffected (Compile.pie/link_z_relro are ELF linker
    // options; the PE gets DYNAMIC_BASE/NX_COMPAT from LLD as above).
    mod_tests.pie = true;
    mod_tests.link_z_relro = true;
    mod_tests.root_module.addIncludePath(b.path("deps"));
    mod_tests.root_module.addIncludePath(b.path("src"));
    mod_tests.root_module.addObject(tb.c_impl);

    const run_mod_tests = b.addRunArtifact(mod_tests);
    const test_step = b.step("test", "Run tests");
    if (test_arch_blocked) {
        test_step.dependOn(&b.addFail(
            b.fmt("error: zig build test is not supported on a {s} target: Zig maps callconv(.winapi) by architecture and only x86/x86_64 map to a convention the test binaries compile with (aarch64_win is unimplemented in stage2, thumb fails its pointer casts, and other arches hit unreachable in std.lang), so the test binaries cannot compile. A plain `zig build` of the library on {s} succeeds; run the tests on an x86 host (see the aarch64 note in README.md).", .{ test_arch_name, test_arch_name }),
        ).step);
    } else {
        test_step.dependOn(&run_mod_tests.step);
    }

    // Engine-internal unit tests: run the `test` blocks that live inside the
    // openmiles module itself (e.g. callback-ABI regression tests sitting next
    // to the private bridges they exercise). A file may belong to only one
    // module, so these cannot be pulled into test_root — they get their own
    // test artifact rooted at the same source as the openmiles module.
    // The engine tests link the same c_impl object as the module tests:
    // both are test_target + build_optimize + sanitize_c, so a second
    // addObject for engine_c_impl paid a second full miniaudio+tsf
    // compile (3s cold, shown twice in the --summary all trace) for
    // byte-identical work. One Compile step linked into two binaries is
    // built once and reused, which the trace now shows as (reused).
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
    engine_tests.root_module.addIncludePath(b.path("deps"));
    engine_tests.root_module.addIncludePath(b.path("src"));
    engine_tests.root_module.addObject(tb.c_impl);
    const run_engine_tests = b.addRunArtifact(engine_tests);
    if (!test_arch_blocked) test_step.dependOn(&run_engine_tests.step);

    // Build-only step: installs the two test binaries under
    // zig-out/test-binaries/ without running them, so
    // scripts/check_test_collection.py can read each root's collected
    // names from the exact artifacts of the current tree. A cache hit
    // still copies them there, unlike the verbose trace, which names
    // no artifact at all on a hit; and no stale cached binary can be
    // mistaken for a current one, because the copy is this build's own
    // output. A -Dtest-filter narrows both binaries too, so the gate
    // never pairs this step with a filter.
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
        const fail = b.addFail(b.fmt("error: zig build test is not supported on a {s} target: Zig maps callconv(.winapi) by architecture and only x86/x86_64 map to a convention the test binaries compile with (aarch64_win is unimplemented in stage2, thumb fails its pointer casts, and other arches hit unreachable in std.lang), so the test binaries cannot compile. A plain `zig build` of the library on {s} succeeds; run the tests on an x86 host (see the aarch64 note in README.md).", .{ test_arch_name, test_arch_name }));
        install_test_binaries.dependOn(&fail.step);
    }

    // C test executables. Compiled by the `harnesses` step below, never
    // installed by the default step: a plain `zig build` ships mss32 plus
    // mss.h only, so the ~90 MiB of harnesses (four C-linked copies of the
    // library plus native_rib_test, mostly Debug info) cost every build
    // and every cross-compile a link nobody runs from that install. The
    // `test` step compiles mock.asi and `zig build harnesses` compiles
    // every harness, so they cannot break unnoticed, and `make harnesses`
    // installs the one it
    // runs (native_rib_test + mock.asi) instead of the whole set.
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
                .stack_protector = stackCanariesFor(build_optimize),
                .strip = strip_installed,
            }),
        });
        exe.pie = true;
        exe.link_z_relro = true;
        exe.root_module.addObject(obj);
        if (!test_arch_blocked) harness_step.dependOn(&exe.step);
    }

    // Mock ASI (Audio Stream Interface) plugin for testing plugin discovery/loading.
    // Built for test_target (not the user-selected target): its only consumers
    // are the musl-resolved test executables below, and a libc mismatch shows
    // up as unrelocated data pointers crashing inside RIB_Main callbacks.
    const mock_root_step = b.addWriteFile("mock_root.zig", "");
    const mock_asi = b.addLibrary(.{
        .name = "mock",
        .linkage = .dynamic,
        .root_module = b.createModule(.{
            .root_source_file = mock_root_step.add("mock_root.zig", ""),
            .target = test_target,
            .optimize = build_optimize,
            .link_libc = true,
            .stack_protector = stackCanariesFor(build_optimize),
            .sanitize_c = sanitize_c,
            .strip = strip_installed,
        }),
    });
    mock_asi.root_module.addCSourceFile(.{
        .file = b.path("tests/mock_asi.c"),
        .flags = harnessCFlagsFor(build_optimize),
    });
    // Full RELRO, stated as on `lib` above: this is the one installed
    // library that relied on the optimize-mode linker default instead,
    // so a default change ships it partial-RELRO with no build to name it.
    mock_asi.link_z_relro = true;
    // Install as mock.asi (renamed via dest_sub_path): plugin discovery only
    // considers *.asi/*.m3d/*.flt names (isPluginExtension), so the platform
    // default output name (libmock.so / mock.dll) would never even be probed.
    const install_mock = b.addInstallArtifact(mock_asi, .{
        .dest_dir = .{ .override = .{ .custom = "bin/plugins" } },
        .dest_sub_path = "mock.asi",
    });
    // Not on the install step: mock.asi is test-only (the plugin-loading
    // test and native_rib_test). It comes from the `test` step below and
    // from the install_harness step `make harnesses` runs. Compiling it
    // here still happens through those steps, never on a plain build.
    // The harnesses step only compiles it (mock_asi.step, not the install
    // step): this step is documented and used as compile-only, so depending
    // on install_mock here would write bin/plugins/mock.asi into whatever
    // --prefix the caller named, where a later `make harnesses` or test run
    // could read a stale copy this step was never asked to place.
    if (!test_arch_blocked) harness_step.dependOn(&mock_asi.step);
    if (test_arch_blocked) {
        const fail = b.addFail(b.fmt("error: zig build harnesses is not supported on a {s} target: Zig maps callconv(.winapi) by architecture and only x86/x86_64 map to a convention the harness binaries compile with (aarch64_win is unimplemented in stage2, thumb fails its pointer casts, and other arches hit unreachable in std.lang), so the harness binaries cannot compile. A plain `zig build` of the library on {s} succeeds; run the harnesses on an x86 host (see the aarch64 note in README.md).", .{ test_arch_name, test_arch_name }));
        harness_step.dependOn(&fail.step);
    }
    // The plugin-loading test reads zig-out/bin/plugins/mock.asi from disk. A
    // cross-compile (-Dtarget=x86-windows) installs a PE image under that same
    // path, so the test step must re-install its own-target copy first or the
    // dlopen fails with NotElfFile after any Windows build.
    if (!test_arch_blocked) test_step.dependOn(&install_mock.step);

    // Native RIB test. Reuses the musl-resolved test bundle (tb) so on a glibc
    // host it avoids the crt1.o .sframe relocation the linker can't handle.
    // Installing it (plus mock.asi) is the `install-harness` step below, so
    // neither lands on a plain `zig build`; `harnesses` compiles it instead.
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
    native_rib_test.root_module.addIncludePath(b.path("deps"));
    native_rib_test.root_module.addIncludePath(b.path("src"));
    native_rib_test.root_module.addObject(tb.c_impl);
    if (!test_arch_blocked) harness_step.dependOn(&native_rib_test.step);
    const install_harness_step = b.step("install-harness", "Install native_rib_test and plugins/mock.asi (what `make harnesses` runs)");
    if (test_arch_blocked) {
        const fail = b.addFail(b.fmt("error: zig build install-harness is not supported on a {s} target: Zig maps callconv(.winapi) by architecture and only x86/x86_64 map to a convention the harness binaries compile with (aarch64_win is unimplemented in stage2, thumb fails its pointer casts, and other arches hit unreachable in std.lang), so the harness binaries cannot compile. A plain `zig build` of the library on {s} succeeds; run the harnesses on an x86 host (see the aarch64 note in README.md).", .{ test_arch_name, test_arch_name }));
        install_harness_step.dependOn(&fail.step);
    }
    if (!test_arch_blocked) install_harness_step.dependOn(&install_mock.step);
    if (!test_arch_blocked) install_harness_step.dependOn(&b.addInstallArtifact(native_rib_test, .{}).step);
    // Install the test media (WAV/MIDI/SoundFont) next to the test exes so the
    // harnesses find them relative to their own directory (they look up
    // test_media/test.{wav,mid,sf2}). The directory is gitignored ("provide
    // your own"), so skip the install when it is absent instead of failing the
    // build on machines without the fixtures (e.g. CI). Say which of the two
    // happened: the install tree differs, and a silently fixture-less build
    // reads as a passing one. Track the package root contents so a cached
    // configuration cannot keep the fixture-less shape after test_media/
    // appears (or keep installing it after it is removed).
    //
    // The absent-fixtures note is a step, not a configure-time print: zig
    // runs build.zig to collect the --help option list, so printing here
    // put the note on stderr of `zig build --help` (and of every fresh
    // plain build) whenever the configuration was not cached. As a step on
    // install-harness it prints only when that step runs.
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
            const note = b.addSystemCommand(&.{ "sh", "-c", "echo 'note: test_media/ not found, test fixtures are not installed' >&2" });
            note.stdio = .inherit;
            install_harness_step.dependOn(&note.step);
        }
    }
}
