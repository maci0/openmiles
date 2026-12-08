//! Integration harness for real dynamic-plugin discovery (the RIB dlopen path
//! the `zig build test` binary cannot exercise: it links musl statically, where
//! dlopen is a stub that always fails). Mirrors tests/rib_test.c's contract:
//! after scanning ./plugins at least one provider must load and register an
//! interface -- specifically the mock plugin's "ASI digital audio engine" with
//! its "Input data type" token (tests/mock_asi.c) -- otherwise this
//! exits non-zero. Run from zig-out/bin after `zig build install-harness`
//! (a plain `zig build` installs only the library, header and import
//! library, so the plugin next to a stale executable is stale too until
//! that step re-runs).
//!
//! Invoked as a program (see tests/test_utils.h for the C harnesses): -h/--help
//! prints the usage on stdout and exits 0, --version prints the version on
//! stdout and exits 0, an unknown option or surplus argument prints the usage
//! on stderr and exits 2, the run's report goes to stdout and diagnostics that
//! stop the run go to stderr. Exit status: 0 the run completed, 1 a check
//! failed, 2 bad invocation.

const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const openmiles = @import("openmiles");

fn printTo(file: std.Io.File, comptime fmt: []const u8, args: anytype) void {
    var buf: [1024]u8 = undefined;
    var wb = std.Io.File.writerStreaming(file, openmiles.io, &buf);
    wb.interface.print(fmt, args) catch {};
    wb.interface.flush() catch {};
}

// argv[0] in the Usage line, as on the C harnesses (test_usage in
// test_utils.h): invoked by path it names the path, invoked via PATH the
// bare name, so a piped run never disagrees with the invocation.
fn usage(file: std.Io.File, prog: []const u8) void {
    printTo(file, "Usage: {s}\n\nScans ./plugins for ASI providers through the RIB and fails when it\nfinds none, so it has to run from zig-out/bin next to the plugins the\nbuild installed. It takes no arguments.\n\nOptions:\n  -h, --help  show this help\n  --version   show this harness's version\n\nExit status: 0 the run completed, 1 a check failed, 2 bad invocation.\n", .{prog});
}

fn fail(comptime fmt: []const u8, args: anytype) u8 {
    printTo(std.Io.File.stderr(), fmt, args);
    return 1;
}

pub fn main(init: std.process.Init) !u8 {
    // Zig ignores SIGPIPE and printTo swallows write errors, so a reader
    // closing the pipe (`| head`) would lose the report yet exit 0. Restore
    // the default disposition (as the C harnesses get from libc startup) so
    // a closed pipe kills the run with SIGPIPE -- 141 in a shell -- instead.
    // Windows has no SIGPIPE; its writes fail without a signal and stay as-is.
    if (builtin.os.tag != .windows) {
        var act: std.posix.Sigaction = undefined;
        act.handler = .{ .handler = std.posix.SIG.DFL };
        act.mask = std.posix.sigemptyset();
        act.flags = 0;
        std.posix.sigaction(std.posix.SIG.PIPE, &act, null);
    }
    const args = init.minimal.args.toSlice(init.arena.allocator()) catch |err| {
        return fail("error: cannot read arguments ({t})\n", .{err});
    };
    // -h/--help wins from any position, as on the C harnesses in
    // test_utils.h: the positional check below must not reject the token
    // after it before this runs. `--version` answers only as the sole
    // argument, so a stray beside it is a bad invocation, not a version line.
    for (args[1..]) |arg| {
        if (std.mem.eql(u8, arg, "--")) break;
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            usage(std.Io.File.stdout(), args[0]);
            return 0;
        }
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--version")) {
        // The project's version, from build.zig.zon's .version via the
        // build_options module build.zig fills in, as on the
        // scripts/*.py gates: one literal in the tree, not one per harness.
        printTo(std.Io.File.stdout(), "{s} {s}\n", .{ args[0], build_options.version });
        return 0;
    }
    var seen_dashdash = false;
    for (args[1..]) |arg| {
        if (!seen_dashdash and std.mem.eql(u8, arg, "--")) {
            seen_dashdash = true;
            continue;
        }
        if (!seen_dashdash and std.mem.eql(u8, arg, "--version")) {
            printTo(std.Io.File.stderr(), "error: --version takes no other arguments\n", .{});
        } else {
            printTo(std.Io.File.stderr(), "error: unexpected argument: {s}\n", .{arg});
        }
        usage(std.Io.File.stderr(), args[0]);
        return 2;
    }

    const allocator = init.gpa;

    const driver = try openmiles.DigitalDriver.init(allocator, 44100, 16, 2);
    defer driver.deinit();

    // Fixture check: the directory must exist and hold at least one *.asi/*.m3d/
    // *.flt candidate. Without this, a stale/missing install silently scanned
    // nothing while the harness still exited 0.
    var candidates: usize = 0;
    plugins: {
        var d = std.Io.Dir.cwd().openDir(openmiles.io, "plugins", .{ .iterate = true }) catch |err| {
            printTo(std.Io.File.stderr(), "FAIL: cannot open ./plugins ({t}); run `zig build install-harness` (or `make harnesses`) so bin/plugins/mock.asi is installed next to this executable\n", .{err});
            break :plugins;
        };
        defer d.close(openmiles.io);
        var it = d.iterate();
        while (it.next(openmiles.io) catch null) |entry| {
            if (entry.kind != .file) continue;
            if (openmiles.isPluginExtension(entry.name)) candidates += 1;
        }
    }
    if (candidates == 0) {
        _ = fail("FAIL: no plugin candidates in ./plugins\n", .{});
        return 1;
    }

    printTo(std.Io.File.stdout(), "Scanning './plugins' for ASI providers (Native)...\n", .{});
    driver.loadAllAsi("./plugins");

    printTo(std.Io.File.stdout(), "Total providers found: {d}\n", .{driver.providers.items.len});
    for (driver.providers.items) |p| {
        printTo(std.Io.File.stdout(), "Provider: {s}\n", .{p.name});
        for (p.interfaces.items) |iface| {
            printTo(std.Io.File.stdout(), "  Interface: {s}\n", .{iface.name});
            var i: usize = 0;
            while (iface.entryAt(i)) |e| : (i += 1) {
                printTo(std.Io.File.stdout(), "    Entry: {s} (token 0x{x})\n", .{ e.name, e.token });
            }
        }
    }

    // Pass criteria: a provider loaded AND the mock's RIB_Main registration
    // landed end to end (interface name + entry token from mock_asi.c).
    for (driver.providers.items) |p| {
        for (p.interfaces.items) |iface| {
            if (!std.mem.eql(u8, iface.name, "ASI digital audio engine")) continue;
            const token = iface.tokenFor("Input data type") orelse continue;
            if (token != 0x1234) {
                _ = fail("FAIL: 'Input data type' token is 0x{x}, expected 0x1234\n", .{token});
                return 1;
            }
            printTo(std.Io.File.stdout(), "PASSED: mock provider registered its interface\n", .{});
            return 0;
        }
    }
    if (driver.providers.items.len == 0) {
        _ = fail("FAIL: no provider loaded from {d} candidate(s). If the error above is 'Function not implemented', this executable is statically linked against musl, which cannot dlopen; run the Windows harness instead. If the candidates include a PE image (a `make cross` run left one at bin/plugins/mock.asi), `zig build install-harness` re-places the native copy.\n", .{candidates});
    } else {
        _ = fail("FAIL: providers loaded but none registered 'ASI digital audio engine'\n", .{});
    }
    return 1;
}
