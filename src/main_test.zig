//! Unit and behavior tests for the engine and the C-ABI wrappers.
//!
//! A test drives a real exported entry point and asserts the value the SDK
//! documents it returns, or a documented state transition (a status word, a
//! write-then-read-back, a buffer parsed byte by byte). "Did not crash"
//! belongs in fuzz_test.zig / api_coverage_test.zig, which reach every symbol
//! and every shape of bad input; that is not the standard here.
//!
//! Conventions:
//!   * `testing.allocator` everywhere, so a leak fails the test that leaked.
//!     Exceptions are named in place (fixtures handing a pointer to
//!     process-global state, platform paths that only resolve off-device).
//!   * No sleeps in place of a poll. A value that advances with the clock is
//!     polled to a bound, then asserted, so a swallowed sleep error cannot
//!     pass a stalled clock and a slow machine cannot fail.
//!   * A global the API promises to outlive the test (preferences, the redist
//!     directory, the file callbacks) is restored through `defer`: every test
//!     in the binary shares it.
//!   * Fixtures are built from known bytes, so the expected value is written
//!     out, not recomputed by the code under test.
//!
//! Related: fuzz_test.zig and fuzz_native_test.zig (random/adversarial input,
//! crash-only), api_coverage_test.zig (every export reached once),
//! rib_test.zig (registry ordering), engine_test_root.zig (test blocks inside
//! the engine modules).

const std = @import("std");
const testing = std.testing;
const openmiles = @import("openmiles");

// Every C-ABI module the tests drive, imported once here, as
// fuzz_all_test.zig does.
const api_3d = @import("api/3d.zig");
const api_digital = @import("api/digital.zig");
const api_dls = @import("api/dls.zig");
const api_file = @import("api/file.zig");
const api_filter = @import("api/filter.zig");
const api_midi = @import("api/midi.zig");
const api_miles = @import("api/miles.zig");
const api_quick = @import("api/quick.zig");
const api_redbook = @import("api/redbook.zig");
const api_stream = @import("api/stream.zig");
const api_timer = @import("api/timer.zig");
const api_v7 = @import("api/v7.zig");
const api_v8 = @import("api/v8.zig");
const api_v9 = @import("api/v9.zig");

/// Where the build installs the mock plugin for the plugin-loading tests,
/// spelled with the host separator: on Windows a `/` literal and the
/// `\`-joined path a scan builds are different strings for one file.
const mock_plugin_dir = "zig-out" ++ [_]u8{std.fs.path.sep} ++ "bin" ++ [_]u8{std.fs.path.sep} ++ "plugins";
const mock_plugin_path = mock_plugin_dir ++ [_]u8{std.fs.path.sep} ++ "mock.asi";

// Fixture: a Sample on a 44100 Hz stereo driver, preloaded with pcm_len zero
// bytes as a mono/stereo 16-bit WAV. The caller owns the driver (s.driver)
// and the sample; deinit the driver after the sample.
fn loadedSample(allocator: std.mem.Allocator, pcm_len: usize, channels: u16, rate: u32) !*openmiles.Sample {
    const drv = try openmiles.DigitalDriver.init(allocator, 44100, 16, 2);
    errdefer drv.deinit();
    const s = try openmiles.Sample.init(drv);
    errdefer s.deinit();
    const pcm = try allocator.alloc(u8, pcm_len);
    defer allocator.free(pcm);
    @memset(pcm, 0);
    const wav = try openmiles.buildWavFromPcm(allocator, pcm, channels, rate, 16);
    defer allocator.free(wav);
    try s.loadFromMemory(wav, true);
    return s;
}

// 100 ms of silence as a mono 8-bit 44100 Hz WAV; the caller owns the buffer.
fn zeroWav(allocator: std.mem.Allocator) ![]u8 {
    const pcm: [4410]u8 = @splat(0);
    return openmiles.buildWavFromPcm(allocator, &pcm, 1, 44100, 8);
}

// 8 bytes of zero PCM as a mono 16-bit 44100 Hz WAV; the caller owns it.
fn zeroWav16(allocator: std.mem.Allocator) ![]u8 {
    const pcm: [8]u8 = @splat(0);
    return openmiles.buildWavFromPcm(allocator, &pcm, 1, 44100, 16);
}

// Per-test copy of the mock plugin under its own path, so no other test in
// this process registered its identity. The copy needs a directory
// component: the loader resolves a bare file name as a system library.
// Per-test tmp dir: a killed run's leftover under a fixed cwd name would be
// reused, and its stale module copy could change the identity under test.
// The caller owns the tmp dir (cleanup deferred by the caller) and buffers.
fn mockPluginCopy(tmp: *testing.TmpDir, dir_buf: *[256]u8, copy_buf: *[512]u8) !struct { dir_name: []const u8, copy_path: []const u8 } {
    tmp.* = testing.tmpDir(.{});
    errdefer tmp.cleanup();
    const dir_name = try std.fmt.bufPrint(dir_buf, ".zig-cache{c}tmp{c}{s}", .{ std.fs.path.sep, std.fs.path.sep, &tmp.sub_path });
    const copy_path = try std.fmt.bufPrint(copy_buf, "{s}{c}mock.asi", .{ dir_name, std.fs.path.sep });
    try std.Io.Dir.cwd().copyFile(mock_plugin_path, std.Io.Dir.cwd(), copy_path, openmiles.io, .{});
    return .{ .dir_name = dir_name, .copy_path = copy_path };
}

// Poll-step sleep: a swallowed refusal must not fail a poll, only a stalled
// clock may (see the header conventions).
fn pollSleep() void {
    openmiles.io.sleep(std.Io.Duration.fromNanoseconds(10 * std.time.ns_per_ms), .awake) catch {};
}

// The plugin tests fail, not skip, on a missing fixture: build.zig makes
// the test step depend on installing mock.asi, so absence is broken wiring.
fn requireMockPlugin() !void {
    std.Io.Dir.cwd().access(openmiles.io, mock_plugin_path, .{}) catch return error.MissingMockPlugin;
}

test "DigitalDriver init and deinit" {
    const allocator = testing.allocator;
    const driver = try openmiles.DigitalDriver.init(allocator, 44100, 16, 2);
    defer driver.deinit();

    try testing.expectEqual(@as(usize, 0), driver.samples.items.len);
    try testing.expectEqual(@as(usize, 0), driver.samples_3d.items.len);
    try testing.expectEqual(@as(f32, 1.0), driver.distanceFactor());
}

test "Sample allocation and basic properties" {
    const allocator = testing.allocator;
    const driver = try openmiles.DigitalDriver.init(allocator, 44100, 16, 2);
    defer driver.deinit();

    const sample = try openmiles.Sample.init(driver);
    defer sample.deinit();
    try testing.expectEqual(sample.driver, driver);
    try testing.expect(!sample.is_initialized);

    sample.setVolume(64);
    if (openmiles.mss_version < 65) {
        // Miles 6: linear, in integers over 128 -> 64 is half.
        try testing.expectApproxEqAbs(@as(f32, 0.5), sample.volume, 1e-6);
    } else {
        // MSS curve: gain = (64/127)^(10/6) ≈ 0.319 (0.5 vol -> -10 dB).
        try testing.expect(sample.volume > 0.30 and sample.volume < 0.33);
    }
    try testing.expectEqual(@as(i32, 64), sample.original_volume);

    sample.setPan(32);
    if (openmiles.mss_version < 65) {
        // Miles 6: the right side's gain is 32 * 2 / 129
        try testing.expectApproxEqAbs(@as(f32, 64.0 / 129.0 - 1.0), sample.pan, 1e-6);
    } else {
        // pan is (32 - 64) / 64.0 = -0.5
        try testing.expectEqual(@as(f32, -0.5), sample.pan);
    }
}

test "Sample frees unlink by index, so a hole does not strand a later handle" {
    const allocator = testing.allocator;
    const driver = try openmiles.DigitalDriver.init(allocator, 44100, 16, 2);
    defer driver.deinit();

    // Free out of order and from the middle, which is where a swapRemove moves
    // a different handle into the hole. Every survivor must still be reachable
    // through the driver's own list, and every one freed must be gone from it.
    const a = try openmiles.Sample.init(driver);
    const b = try openmiles.Sample.init(driver);
    const c = try openmiles.Sample.init(driver);
    const d = try openmiles.Sample.init(driver);
    try testing.expectEqual(@as(usize, 4), driver.samples.items.len);

    b.deinit();
    try testing.expectEqual(@as(usize, 3), driver.samples.items.len);
    d.deinit();
    a.deinit();
    try testing.expectEqual(@as(usize, 1), driver.samples.items.len);
    try testing.expectEqual(@as(*openmiles.Sample, c), driver.samples.items[0]);
    c.deinit();
    try testing.expectEqual(@as(usize, 0), driver.samples.items.len);

    const p = try openmiles.Sample3D.init(driver);
    const q = try openmiles.Sample3D.init(driver);
    const r = try openmiles.Sample3D.init(driver);
    q.deinit();
    p.deinit();
    try testing.expectEqual(@as(usize, 1), driver.samples_3d.items.len);
    try testing.expectEqual(@as(*openmiles.Sample3D, r), driver.samples_3d.items[0]);
    r.deinit();
    try testing.expectEqual(@as(usize, 0), driver.samples_3d.items.len);
}

test "sample registries refuse handles past their ceilings" {
    // Per-driver handle lists grow on every allocate; an unbounded leak of
    // handles (or a hostile loop) must stop at the advertised ceiling, and a
    // freed slot admits a new handle again. Mirrors the mixer-bus cap.
    const allocator = testing.allocator;
    const driver = try openmiles.DigitalDriver.init(allocator, 44100, 16, 2);
    defer driver.deinit();

    var samples: std.ArrayListUnmanaged(*openmiles.Sample) = .empty;
    defer {
        for (samples.items) |s| s.deinit();
        samples.deinit(allocator);
    }
    while (samples.items.len < openmiles.max_digital_samples) {
        try samples.append(allocator, try openmiles.Sample.init(driver));
    }
    try testing.expectError(error.TooManySamples, openmiles.Sample.init(driver));
    try testing.expectEqual(openmiles.max_digital_samples, driver.samples.items.len);
    samples.items[0].deinit();
    _ = samples.swapRemove(0);
    const again = try openmiles.Sample.init(driver);
    try samples.append(allocator, again);

    var samples_3d: std.ArrayListUnmanaged(*openmiles.Sample3D) = .empty;
    defer {
        for (samples_3d.items) |s| s.deinit();
        samples_3d.deinit(allocator);
    }
    while (samples_3d.items.len < openmiles.max_3d_samples) {
        try samples_3d.append(allocator, try openmiles.Sample3D.init(driver));
    }
    try testing.expectError(error.TooManySamples, openmiles.Sample3D.init(driver));
    try testing.expectEqual(openmiles.max_3d_samples, driver.samples_3d.items.len);
    samples_3d.items[0].deinit();
    _ = samples_3d.swapRemove(0);
    const again_3d = try openmiles.Sample3D.init(driver);
    try samples_3d.append(allocator, again_3d);
}

test "racing sample inits past the last slot free the loser once" {
    // Two inits that both pass the pre-check race for the final slot: the
    // loser must take its cleanup exactly once. A double destroy (explicit
    // free plus the errdefer) trips testing.allocator, and a double node
    // uninit in the filter twin crashes outright.
    const allocator = testing.allocator;
    const driver = try openmiles.DigitalDriver.init(allocator, 44100, 16, 2);
    defer driver.deinit();
    const provider = try openmiles.Provider.init(allocator);
    defer provider.deinit();

    const Racer = struct {
        fn runSample(drv: *openmiles.DigitalDriver, out: *?*openmiles.Sample) void {
            out.* = openmiles.Sample.init(drv) catch null;
        }
        fn runSample3D(drv: *openmiles.DigitalDriver, out: *?*openmiles.Sample3D) void {
            out.* = openmiles.Sample3D.init(drv) catch null;
        }
        fn runFilter(prov: *openmiles.Provider, drv: *openmiles.DigitalDriver, out: *?*openmiles.Filter) void {
            out.* = openmiles.Filter.init(prov, drv) catch null;
        }
    };

    // Sample and Sample3D: at cap-1, two racers contend for one slot. 16
    // rounds keep a lucky scheduling of the old double-free (which needs
    // the loser to reach the re-check) from passing by timing.
    inline for (.{ "sample", "sample3d" }) |kind| {
        var held: std.ArrayListUnmanaged(*anyopaque) = .empty;
        defer {
            for (held.items) |p| {
                if (std.mem.eql(u8, kind, "sample")) {
                    const s: *openmiles.Sample = @ptrCast(@alignCast(p));
                    s.deinit();
                } else {
                    const s: *openmiles.Sample3D = @ptrCast(@alignCast(p));
                    s.deinit();
                }
            }
            held.deinit(allocator);
        }
        const cap: usize = if (std.mem.eql(u8, kind, "sample")) openmiles.max_digital_samples else openmiles.max_3d_samples;
        while (held.items.len < cap) {
            if (std.mem.eql(u8, kind, "sample")) {
                try held.append(allocator, @ptrCast(try openmiles.Sample.init(driver)));
            } else {
                try held.append(allocator, @ptrCast(try openmiles.Sample3D.init(driver)));
            }
        }
        for (0..16) |_| {
            // Free the last slot, then race for it.
            const last = held.pop().?;
            if (std.mem.eql(u8, kind, "sample")) {
                const s: *openmiles.Sample = @ptrCast(@alignCast(last));
                s.deinit();
            } else {
                const s: *openmiles.Sample3D = @ptrCast(@alignCast(last));
                s.deinit();
            }
            var got_a: ?*anyopaque = null;
            var got_b: ?*anyopaque = null;
            if (std.mem.eql(u8, kind, "sample")) {
                var a: ?*openmiles.Sample = null;
                var b: ?*openmiles.Sample = null;
                const ta = try std.Thread.spawn(.{}, Racer.runSample, .{ driver, &a });
                const tb = try std.Thread.spawn(.{}, Racer.runSample, .{ driver, &b });
                ta.join();
                tb.join();
                got_a = if (a) |s| @ptrCast(@as(*anyopaque, @ptrCast(s))) else null;
                got_b = if (b) |s| @ptrCast(@as(*anyopaque, @ptrCast(s))) else null;
            } else {
                var a: ?*openmiles.Sample3D = null;
                var b: ?*openmiles.Sample3D = null;
                const ta = try std.Thread.spawn(.{}, Racer.runSample3D, .{ driver, &a });
                const tb = try std.Thread.spawn(.{}, Racer.runSample3D, .{ driver, &b });
                ta.join();
                tb.join();
                got_a = if (a) |s| @ptrCast(@as(*anyopaque, @ptrCast(s))) else null;
                got_b = if (b) |s| @ptrCast(@as(*anyopaque, @ptrCast(s))) else null;
            }
            const winners = @intFromBool(got_a != null) + @intFromBool(got_b != null);
            try testing.expectEqual(@as(usize, 1), winners);
            if (got_a) |p| try held.append(allocator, p);
            if (got_b) |p| try held.append(allocator, p);
        }
    }

    // Filter: same race, smaller cap, and the loser also uninitializes its
    // LPF node, so a double cleanup there is a second destroy-class fault.
    var filters: std.ArrayListUnmanaged(*openmiles.Filter) = .empty;
    defer {
        for (filters.items) |f| f.deinit();
        filters.deinit(allocator);
    }
    while (filters.items.len < openmiles.max_open_filters) {
        try filters.append(allocator, try openmiles.Filter.init(provider, driver));
    }
    for (0..16) |_| {
        const last = filters.pop().?;
        last.deinit();
        var a: ?*openmiles.Filter = null;
        var b: ?*openmiles.Filter = null;
        const ta = try std.Thread.spawn(.{}, Racer.runFilter, .{ provider, driver, &a });
        const tb = try std.Thread.spawn(.{}, Racer.runFilter, .{ provider, driver, &b });
        ta.join();
        tb.join();
        const winners = @intFromBool(a != null) + @intFromBool(b != null);
        try testing.expectEqual(@as(usize, 1), winners);
        if (a) |f| try filters.append(allocator, f);
        if (b) |f| try filters.append(allocator, f);
    }
}

test "sequence registry refuses handles past its ceiling" {
    // Orphaned sequences stay tracked until released, so a driver-close /
    // reopen loop that never releases them must still stop at the ceiling
    // instead of growing the table (and each sequence's data source)
    // without bound.
    const allocator = testing.allocator;
    const driver = try openmiles.MidiDriver.init(allocator);
    defer driver.deinit();
    try testing.expectEqual(@as(usize, 0), openmiles.trackedSequenceCount());
    var seqs: std.ArrayListUnmanaged(*openmiles.Sequence) = .empty;
    defer {
        for (seqs.items) |s| s.deinit();
        seqs.deinit(allocator);
    }
    while (seqs.items.len < openmiles.max_tracked_sequences) {
        try seqs.append(allocator, try openmiles.Sequence.init(driver));
    }
    try testing.expectError(error.TooManySequences, openmiles.Sequence.init(driver));
    try testing.expectEqual(openmiles.max_tracked_sequences, openmiles.trackedSequenceCount());
}

test "filter registry refuses handles past its ceiling" {
    const allocator = testing.allocator;
    const driver = try openmiles.DigitalDriver.init(allocator, 44100, 16, 2);
    defer driver.deinit();
    const provider = try openmiles.Provider.init(allocator);
    defer provider.deinit();
    var filters: std.ArrayListUnmanaged(*openmiles.Filter) = .empty;
    defer {
        for (filters.items) |f| f.deinit();
        filters.deinit(allocator);
    }
    while (filters.items.len < openmiles.max_open_filters) {
        try filters.append(allocator, try openmiles.Filter.init(provider, driver));
    }
    try testing.expectError(error.TooManyFilters, openmiles.Filter.init(provider, driver));
    try testing.expectEqual(openmiles.max_open_filters, driver.filters.items.len);
}

test "driver registries refuse handles past their ceiling" {
    // Each live driver holds an engine (and, for MIDI, a soundfont), freed
    // only by its close, so an open-without-close loop must stop at the
    // ceiling instead of growing the tables without bound.
    const allocator = testing.allocator;
    var midi_drivers: std.ArrayListUnmanaged(*openmiles.MidiDriver) = .empty;
    defer {
        for (midi_drivers.items) |d| d.deinit();
        midi_drivers.deinit(allocator);
    }
    while (midi_drivers.items.len < openmiles.max_tracked_midi_drivers) {
        try midi_drivers.append(allocator, try openmiles.MidiDriver.init(allocator));
    }
    try testing.expectError(error.MidiDriverUntrackable, openmiles.MidiDriver.init(allocator));
    try testing.expectEqual(openmiles.max_tracked_midi_drivers, openmiles.liveMidiDriverCount());

    var drivers: std.ArrayListUnmanaged(*openmiles.DigitalDriver) = .empty;
    defer {
        for (drivers.items) |d| d.deinit();
        drivers.deinit(allocator);
    }
    while (drivers.items.len < openmiles.max_tracked_drivers) {
        try drivers.append(allocator, try openmiles.DigitalDriver.init(allocator, 44100, 16, 2));
    }
    try testing.expectError(error.DriverHandleUntrackable, openmiles.DigitalDriver.init(allocator, 44100, 16, 2));
}

test "redbook and input registries refuse handles past their ceiling" {
    // Each handle is freed only by its close, so an open-without-close loop
    // must stop at the ceiling (an input also holds an OS capture device).
    const allocator = testing.allocator;
    var redbooks: std.ArrayListUnmanaged(*openmiles.Redbook) = .empty;
    defer {
        for (redbooks.items) |r| r.deinit();
        redbooks.deinit(allocator);
    }
    while (redbooks.items.len < openmiles.max_open_redbooks) {
        try redbooks.append(allocator, try openmiles.Redbook.init(allocator));
    }
    try testing.expectError(error.TooManyRedbooks, openmiles.Redbook.init(allocator));

    var inputs: std.ArrayListUnmanaged(*openmiles.Input) = .empty;
    defer {
        for (inputs.items) |i| i.deinit();
        inputs.deinit(allocator);
    }
    while (inputs.items.len < openmiles.max_open_inputs) {
        try inputs.append(allocator, try openmiles.Input.init(allocator));
    }
    try testing.expectError(error.TooManyInputs, openmiles.Input.init(allocator));
}

test "MidiDriver init and deinit" {
    const allocator = testing.allocator;
    const driver = try openmiles.MidiDriver.init(allocator);
    defer driver.deinit();

    try testing.expectEqual(@as(f32, 1.0), driver.master_volume);
    try testing.expectEqual(@as(?*openmiles.tsf.tsf, null), driver.soundfont);
}

// A failed soundfont load keeps the already-loaded bank. Releasing it before
// the replacement was known good made a retried load (a level change
// re-reading the bank, a retry after a transient read error) silence every
// sequence.
test "MidiDriver a failed soundfont load keeps the loaded bank" {
    const allocator = testing.allocator;
    const driver = try openmiles.MidiDriver.init(allocator);
    defer driver.deinit();

    // Stand in for an already-loaded bank: owns_soundfont is false so the
    // driver does not try to tsf_close the sentinel on deinit.
    const sentinel: *openmiles.tsf.tsf = @ptrFromInt(0x1000);
    driver.soundfont = sentinel;
    driver.owns_soundfont = false;

    try testing.expectError(error.SoundFontLoadFailed, driver.loadSoundfont("no-such-bank.sf2"));
    try testing.expectEqual(sentinel, driver.soundfont.?);
}

// A bank handle stays valid until unloaded, so loading a file the driver
// already has must return that bank. Reloading closed the bank the game still
// held and returned a copy, so every repeated load (a retry after a read
// error, a scene reload, an "is it loaded?" check) left another dangling
// handle.
test "MidiDriver loading the same soundfont file twice keeps one bank" {
    const allocator = testing.allocator;
    const driver = try openmiles.MidiDriver.init(allocator);
    defer driver.deinit();

    // Stand in for the bank a first load left behind: the sentinel stands in
    // for the tsf it returned, and owns_soundfont is false so deinit does not
    // close it. The recorded path is the resolved form loadSoundfont records.
    const sentinel: *openmiles.tsf.tsf = @ptrFromInt(0x1000);
    const resolved = try openmiles.fs_compat.dupeResolvedPathZ(allocator, "level1.sf2");
    defer allocator.free(resolved);
    driver.soundfont = sentinel;
    driver.owns_soundfont = false;
    driver.soundfont_path = try allocator.dupeSentinel(u8, resolved, 0);
    driver.soundfont_refs = 1;

    try driver.loadSoundfont("level1.sf2");
    try testing.expectEqual(sentinel, driver.soundfont.?);
    // Two loads of one bank, so the first unload only answers one of them.
    driver.unloadDLS(sentinel);
    try testing.expectEqual(sentinel, driver.soundfont.?);

    // The last unload drops the bank and its record, so a later load of the
    // same file is a real load.
    driver.unloadDLS(sentinel);
    try testing.expectEqual(@as(?*openmiles.tsf.tsf, null), driver.soundfont);
    try testing.expectEqual(@as(?[:0]u8, null), driver.soundfont_path);
    try testing.expectError(error.SoundFontLoadFailed, driver.loadSoundfont("level1.sf2"));
}

test "MidiDriver repeat soundfont load matches the path a case-insensitive filesystem folds" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    const allocator = testing.allocator;
    const driver = try openmiles.MidiDriver.init(allocator);
    defer driver.deinit();
    // Recorded resolved form in another case: the repeat load resolves to
    // the same file, so byte equality missed it and reloaded the bank.
    const sentinel: *openmiles.tsf.tsf = @ptrFromInt(0x1000);
    driver.soundfont = sentinel;
    driver.owns_soundfont = false;
    driver.soundfont_path = try allocator.dupeSentinel(u8, "LEVEL1.SF2", 0);
    driver.soundfont_refs = 1;
    try driver.loadSoundfont("level1.sf2");
    try testing.expectEqual(sentinel, driver.soundfont.?);
}

// The same for an image load, keyed on the buffer: a retry passing the same
// image back is still the same bank.
test "MidiDriver loading the same soundfont image twice keeps one bank" {
    const allocator = testing.allocator;
    const driver = try openmiles.MidiDriver.init(allocator);
    defer driver.deinit();

    const sentinel: *openmiles.tsf.tsf = @ptrFromInt(0x2000);
    const image = "RIFF\x24\x00\x00\x00sfbkLIST";
    driver.soundfont = sentinel;
    driver.owns_soundfont = false;
    driver.adoptSoundfontImage(image.ptr, @intCast(image.len));
    driver.soundfont_refs = 1;

    const first = try driver.loadSoundfontImage(image.ptr, @intCast(image.len));
    try testing.expectEqual(sentinel, first);
    try testing.expectEqual(sentinel, driver.soundfont.?);
    // The same buffer, so the second load is the bank already in place.
    try testing.expectEqual(sentinel, try driver.loadSoundfontImage(image.ptr, @intCast(image.len)));
}

fn sf2Chunk(out: []u8, at: *usize, id: *const [4]u8, payload: []const u8) void {
    @memcpy(out[at.*..][0..4], id);
    std.mem.writeInt(u32, out[at.* + 4 ..][0..4], @intCast(payload.len), .little);
    @memcpy(out[at.* + 8 ..][0..payload.len], payload);
    at.* += 8 + payload.len + (payload.len & 1);
    if (payload.len & 1 != 0) out[at.* - 1] = 0;
}

/// A one-preset SF2 image naming `sample_id` from its only sample generator.
/// Every hydra table carries its terminal record, so the operand is the only
/// thing that can be wrong with the result.
fn minimalSf2(image: *[4096]u8, sample_id: u16) usize {
    @memset(image, 0);
    var at: usize = 12;
    const info_start = at;
    at += 12;
    sf2Chunk(image, &at, "ifil", &.{ 2, 0, 1, 0 });
    sf2Chunk(image, &at, "isng", "EMU8000\x00");
    @memcpy(image[info_start..][0..4], "LIST");
    std.mem.writeInt(u32, image[info_start + 4 ..][0..4], @intCast(at - info_start - 8), .little);
    @memcpy(image[info_start + 8 ..][0..4], "INFO");
    const sdta_start = at;
    at += 12;
    sf2Chunk(image, &at, "smpl", &.{ 0, 0, 0, 0, 0, 0, 0, 0 });
    @memcpy(image[sdta_start..][0..4], "LIST");
    std.mem.writeInt(u32, image[sdta_start + 4 ..][0..4], @intCast(at - sdta_start - 8), .little);
    @memcpy(image[sdta_start + 8 ..][0..4], "sdta");
    const pdta_start = at;
    at += 12;
    // phdr: one preset at bag 0, then the EOP terminal at bag 1.
    var phdr: [76]u8 = @splat(0);
    @memcpy(phdr[0..8], "Preset1\x00");
    @memcpy(phdr[38..42], "EOP\x00");
    std.mem.writeInt(u16, phdr[38 + 24 ..][0..2], 1, .little);
    sf2Chunk(image, &at, "phdr", &phdr);
    sf2Chunk(image, &at, "pbag", &.{ 0, 0, 0, 0, 1, 0, 0, 0 });
    sf2Chunk(image, &at, "pmod", &[_]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
    sf2Chunk(image, &at, "pgen", &.{ 41, 0, 0, 0 });
    var inst: [44]u8 = @splat(0);
    @memcpy(inst[0..6], "Inst1\x00");
    @memcpy(inst[22..26], "EOS\x00");
    std.mem.writeInt(u16, inst[22 + 20 ..][0..2], 1, .little);
    sf2Chunk(image, &at, "inst", &inst);
    sf2Chunk(image, &at, "ibag", &.{ 0, 0, 0, 0, 2, 0, 0, 0 });
    sf2Chunk(image, &at, "imod", &[_]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
    var igen = [_]u8{ 53, 0, 0, 0, 0, 0, 0, 0 };
    std.mem.writeInt(u16, igen[2..4], sample_id, .little);
    sf2Chunk(image, &at, "igen", &igen);
    var shdr: [92]u8 = @splat(0);
    @memcpy(shdr[0..7], "sample\x00");
    // End 2 of the fixture's four samples: tsf's render interpolation
    // reads one sample past the declared end, so an end at the buffer
    // length is refused by validateSf2Hydra.
    std.mem.writeInt(u32, shdr[24..28], 2, .little);
    std.mem.writeInt(u32, shdr[36..40], 44100, .little);
    std.mem.writeInt(u16, shdr[44..46], 4, .little);
    @memcpy(shdr[46..50], "EOS\x00");
    sf2Chunk(image, &at, "shdr", &shdr);
    @memcpy(image[pdta_start..][0..4], "LIST");
    std.mem.writeInt(u32, image[pdta_start + 4 ..][0..4], @intCast(at - pdta_start - 8), .little);
    @memcpy(image[pdta_start + 8 ..][0..4], "pdta");
    @memcpy(image[0..4], "RIFF");
    std.mem.writeInt(u32, image[4..8], @intCast(at - 8), .little);
    @memcpy(image[8..12], "sfbk");
    return at;
}

// A GenSampleID naming a sample past the shdr table is an out-of-bounds read
// inside the vendored tsf, which indexes hydra->shdrs with the generator
// amount unchecked: the load refuses the bank up front and keeps the bank in
// place. The same image naming sample 0 loads.
test "MidiDriver refuses a soundfont naming a sample past the shdr table" {
    const allocator = testing.allocator;
    const driver = try openmiles.MidiDriver.init(allocator);
    defer driver.deinit();

    var image: [4096]u8 = undefined;
    const good_len = minimalSf2(&image, 0);
    const good = try driver.loadSoundfontImage(image[0..good_len].ptr, @intCast(good_len));
    const good_ptr: usize = @intFromPtr(good);

    var evil: [4096]u8 = undefined;
    const evil_len = minimalSf2(&evil, 9999);
    try testing.expectError(error.SoundFontLoadFailed, driver.loadSoundfontImage(evil[0..evil_len].ptr, @intCast(evil_len)));
    try testing.expectEqual(good_ptr, @intFromPtr(driver.soundfont.?));
}

test "MidiDriver refuses a soundfont whose pdta LIST size underflows tsf" {
    // A pdta LIST declaring size 2 (< its 4-byte type): tsf subtracts the
    // type and walks the tables on an underflowed size, while a validator
    // that skips size<4 LISTs would approve a different image than tsf
    // parses. The bank (here naming sample 9999) is refused up front.
    const allocator = testing.allocator;
    const driver = try openmiles.MidiDriver.init(allocator);
    defer driver.deinit();

    var image: [4096]u8 = undefined;
    const len = minimalSf2(&image, 9999);
    const pdta_at = std.mem.indexOf(u8, image[0..len], "pdta") orelse unreachable;
    std.mem.writeInt(u32, image[pdta_at - 4 ..][0..4], 2, .little);
    try testing.expectError(error.SoundFontLoadFailed, driver.loadSoundfontImage(image[0..len].ptr, @intCast(len)));
    try testing.expect(driver.soundfont == null);
}

/// Patch the one sample header of a `minimalSf2` image: start/end and the
/// loop points, in 16-bit sample units. The fixture's `smpl` chunk carries
/// four samples, so an end of 2 leaves the headroom the render step needs.
fn patchSampleExtent(image: []u8, start: u32, end: u32, start_loop: u32, end_loop: u32) void {
    const shdr_at = std.mem.indexOf(u8, image, "shdr") orelse unreachable;
    const rec = shdr_at + 8;
    std.mem.writeInt(u32, image[rec + 20 ..][0..4], start, .little);
    std.mem.writeInt(u32, image[rec + 24 ..][0..4], end, .little);
    std.mem.writeInt(u32, image[rec + 28 ..][0..4], start_loop, .little);
    std.mem.writeInt(u32, image[rec + 32 ..][0..4], end_loop, .little);
}

/// Patch the single zone's generators of a `minimalSf2` image to one
/// address-offset generator (oper `oper`, signed `amount`) before the sample
/// generator. The fixture's igen table is two records (sample generator,
/// terminal), so the terminal repeats the new generator to keep its shape.
fn patchZoneOffset(image: []u8, oper: u16, amount: i16) void {
    const igen_at = std.mem.indexOf(u8, image, "igen") orelse unreachable;
    const rec = igen_at + 8;
    std.mem.writeInt(u16, image[rec..][0..2], oper, .little);
    std.mem.writeInt(u16, image[rec + 2 ..][0..2], @bitCast(amount), .little);
    std.mem.writeInt(u16, image[rec + 4 ..][0..2], 53, .little);
    std.mem.writeInt(u16, image[rec + 6 ..][0..2], 0, .little);
}

/// Insert one preset-zone generator record (`oper`, `amount`) before the
/// fixture's single Instrument generator, growing the pgen chunk (and the
/// RIFF and pdta sizes covering it) by one record and pointing the terminal
/// pbag's gen index past both records. Returns the grown image length.
fn insertPresetGenerator(image: []u8, len: usize, oper: u16, amount: i16) usize {
    const pgen_at = std.mem.indexOf(u8, image[0..len], "pgen") orelse unreachable;
    const rec = pgen_at + 8;
    var i: usize = len;
    while (i > rec) : (i -= 1) image[i + 3] = image[i - 1];
    std.mem.writeInt(u16, image[rec..][0..2], oper, .little);
    std.mem.writeInt(u16, image[rec + 2 ..][0..2], @bitCast(amount), .little);
    std.mem.writeInt(u16, image[rec + 4 ..][0..2], 41, .little);
    std.mem.writeInt(u16, image[rec + 6 ..][0..2], 0, .little);
    const pgen_size = std.mem.readInt(u32, image[pgen_at + 4 ..][0..4], .little);
    std.mem.writeInt(u32, image[pgen_at + 4 ..][0..4], pgen_size + 4, .little);
    const riff_size = std.mem.readInt(u32, image[4..8], .little);
    std.mem.writeInt(u32, image[4..8], riff_size + 4, .little);
    const pdta_at = std.mem.indexOf(u8, image[0..len], "pdta") orelse unreachable;
    const pdta_size = std.mem.readInt(u32, image[pdta_at - 4 ..][0..4], .little);
    std.mem.writeInt(u32, image[pdta_at - 4 ..][0..4], pdta_size + 4, .little);
    const pbag_at = std.mem.indexOf(u8, image[0..len], "pbag") orelse unreachable;
    std.mem.writeInt(u16, image[pbag_at + 8 + 4 ..][0..2], 2, .little);
    return len + 4;
}

// tsf applies every address generator, at preset and instrument level and
// coarse (<<15) forms included, to the zoneRegion sample extent unchecked:
// a coarse start offset of one unit is 32768 samples, past the whole
// fixture buffer, and a preset-level start offset merges into every zone
// the same way. Each offset alone can stay inside the smpl data while
// preset and instrument offsets together leave it, because tsf sums them.
// The load refuses extents the sums leave the samples; sums landing
// inside load.
test "MidiDriver refuses a soundfont whose coarse or preset address offsets leave the samples" {
    const allocator = testing.allocator;
    const driver = try openmiles.MidiDriver.init(allocator);
    defer driver.deinit();

    var image: [4096]u8 = undefined;
    const good_len = minimalSf2(&image, 0);
    patchSampleExtent(image[0..good_len], 1, 2, 0, 0);
    patchZoneOffset(image[0..good_len], 45, 0);
    const good = try driver.loadSoundfontImage(image[0..good_len].ptr, @intCast(good_len));
    const good_ptr: usize = @intFromPtr(good);

    // Coarse start offset (oper 4, <<15): +32768 lands past the buffer.
    var evil: [4096]u8 = undefined;
    const evil_len = minimalSf2(&evil, 0);
    patchSampleExtent(evil[0..evil_len], 1, 2, 0, 0);
    patchZoneOffset(evil[0..evil_len], 4, 1);
    try testing.expectError(error.SoundFontLoadFailed, driver.loadSoundfontImage(evil[0..evil_len].ptr, @intCast(evil_len)));
    try testing.expectEqual(good_ptr, @intFromPtr(driver.soundfont.?));

    // Preset-level fine start offset (oper 0 in pgen) -2 on a start of 1
    // wraps below zero at render.
    var evil2: [4096]u8 = undefined;
    const evil2_len = minimalSf2(&evil2, 0);
    patchSampleExtent(evil2[0..evil2_len], 1, 2, 0, 0);
    const evil2_grown = insertPresetGenerator(&evil2, evil2_len, 0, -2);
    try testing.expectError(error.SoundFontLoadFailed, driver.loadSoundfontImage(evil2[0..evil2_grown].ptr, @intCast(evil2_grown)));
    try testing.expectEqual(good_ptr, @intFromPtr(driver.soundfont.?));

    // Preset -1 and instrument -1 each leave a start of 1 inside the
    // samples alone; summed they wrap it below zero.
    var evil3: [4096]u8 = undefined;
    const evil3_len = minimalSf2(&evil3, 0);
    patchSampleExtent(evil3[0..evil3_len], 1, 2, 0, 0);
    patchZoneOffset(evil3[0..evil3_len], 0, -1);
    const evil3_grown = insertPresetGenerator(&evil3, evil3_len, 0, -1);
    try testing.expectError(error.SoundFontLoadFailed, driver.loadSoundfontImage(evil3[0..evil3_grown].ptr, @intCast(evil3_grown)));
    try testing.expectEqual(good_ptr, @intFromPtr(driver.soundfont.?));
}

// A sample header with start and end both zero gives a region extent of
// zero, which tsf's fixup turns into the whole converted buffer
// (`end = fontSampleCount`), so the interpolation step reads one float
// past it at render. The load refuses the empty extent with the samples.
test "MidiDriver refuses a soundfont whose sample extent is empty" {
    const allocator = testing.allocator;
    const driver = try openmiles.MidiDriver.init(allocator);
    defer driver.deinit();
    var evil: [4096]u8 = undefined;
    const evil_len = minimalSf2(&evil, 0);
    patchSampleExtent(evil[0..evil_len], 0, 0, 0, 0);
    try testing.expectError(error.SoundFontLoadFailed, driver.loadSoundfontImage(evil[0..evil_len].ptr, @intCast(evil_len)));
}

// An Instrument generator naming the terminal inst record makes tsf read
// `pinst[1].instBagNdx` one record past its inst table. The load refuses
// terminal-record operands; naming a real instrument loads above.
test "MidiDriver refuses a soundfont naming the terminal instrument" {
    const allocator = testing.allocator;
    const driver = try openmiles.MidiDriver.init(allocator);
    defer driver.deinit();
    var evil: [4096]u8 = undefined;
    const evil_len = minimalSf2(&evil, 0);
    const pgen_at = std.mem.indexOf(u8, evil[0..evil_len], "pgen") orelse unreachable;
    std.mem.writeInt(u16, evil[pgen_at + 8 + 2 ..][0..2], 1, .little);
    try testing.expectError(error.SoundFontLoadFailed, driver.loadSoundfontImage(evil[0..evil_len].ptr, @intCast(evil_len)));
}

// An empty pbag chunk (zero records) would make tsf walk its preset bags
// from a zero-size allocation. The load refuses it and keeps any bank in
// place. Zeroing the pbag chunk size in an otherwise valid image reaches
// that path.
test "MidiDriver refuses a soundfont with an empty pbag table" {
    const allocator = testing.allocator;
    const driver = try openmiles.MidiDriver.init(allocator);
    defer driver.deinit();
    var image: [4096]u8 = undefined;
    const len = minimalSf2(&image, 0);
    const pbag_at = std.mem.indexOf(u8, image[0..len], "pbag") orelse unreachable;
    std.mem.writeInt(u32, image[pbag_at + 4 ..][0..4], 0, .little);
    try testing.expectError(error.SoundFontLoadFailed, driver.loadSoundfontImage(image[0..len].ptr, @intCast(len)));
}

// An empty phdr chunk (zero records) would make the vendored tsf compute a
// preset count of -1 and malloc that as a huge size_t; the load refuses it
// and keeps any bank in place. Zeroing the phdr chunk size in an otherwise
// valid image reaches that path.
test "MidiDriver refuses a soundfont with an empty phdr table" {
    const allocator = testing.allocator;
    const driver = try openmiles.MidiDriver.init(allocator);
    defer driver.deinit();
    var image: [4096]u8 = undefined;
    const len = minimalSf2(&image, 0);
    const phdr_at = std.mem.indexOf(u8, image[0..len], "phdr") orelse unreachable;
    std.mem.writeInt(u32, image[phdr_at + 4 ..][0..4], 0, .little);
    try testing.expectError(error.SoundFontLoadFailed, driver.loadSoundfontImage(image[0..len].ptr, @intCast(len)));
}

test "MidiDriver refuses a soundfont whose sample ends past the smpl data" {
    const allocator = testing.allocator;
    const driver = try openmiles.MidiDriver.init(allocator);
    defer driver.deinit();

    var image: [4096]u8 = undefined;
    const good_len = minimalSf2(&image, 0);
    patchSampleExtent(image[0..good_len], 0, 2, 0, 0);
    const good = try driver.loadSoundfontImage(image[0..good_len].ptr, @intCast(good_len));
    const good_ptr: usize = @intFromPtr(good);

    var evil: [4096]u8 = undefined;
    const evil_len = minimalSf2(&evil, 0);
    patchSampleExtent(evil[0..evil_len], 0, 3, 0, 0);
    try testing.expectError(error.SoundFontLoadFailed, driver.loadSoundfontImage(evil[0..evil_len].ptr, @intCast(evil_len)));
    try testing.expectEqual(good_ptr, @intFromPtr(driver.soundfont.?));
}

// A loop point past the sample end is read the same way at render time when
// the region loops, so it refuses the bank the same way.
test "MidiDriver refuses a soundfont whose loop points pass the sample end" {
    const allocator = testing.allocator;
    const driver = try openmiles.MidiDriver.init(allocator);
    defer driver.deinit();

    var image: [4096]u8 = undefined;
    const len = minimalSf2(&image, 0);
    patchSampleExtent(image[0..len], 0, 2, 0, 5);
    try testing.expectError(error.SoundFontLoadFailed, driver.loadSoundfontImage(image[0..len].ptr, @intCast(len)));
}

// A negative start-address offset wraps the unsigned sample start below
// zero in tsf's region fixup, into a wild read at render time: the load
// refuses above the buffer length and keeps the bank in place. An offset
// that still lands inside the buffer loads.
test "MidiDriver refuses a soundfont whose start offset wraps below zero" {
    const allocator = testing.allocator;
    const driver = try openmiles.MidiDriver.init(allocator);
    defer driver.deinit();

    var image: [4096]u8 = undefined;
    const good_len = minimalSf2(&image, 0);
    patchSampleExtent(image[0..good_len], 1, 2, 0, 0);
    patchZoneOffset(image[0..good_len], 0, -1);
    const good = try driver.loadSoundfontImage(image[0..good_len].ptr, @intCast(good_len));
    const good_ptr: usize = @intFromPtr(good);

    var evil: [4096]u8 = undefined;
    const evil_len = minimalSf2(&evil, 0);
    patchSampleExtent(evil[0..evil_len], 1, 2, 0, 0);
    patchZoneOffset(evil[0..evil_len], 0, -100);
    try testing.expectError(error.SoundFontLoadFailed, driver.loadSoundfontImage(evil[0..evil_len].ptr, @intCast(evil_len)));
    try testing.expectEqual(good_ptr, @intFromPtr(driver.soundfont.?));
}

// An address is not an identity: the caller owns an image loaded from memory
// and may free it, so the next image allocated at the same address with a
// same-size header is a different soundfont and must be loaded, not answered
// with the first one's bank.
test "MidiDriver a different image at the same address and size is a real load" {
    const allocator = testing.allocator;
    const driver = try openmiles.MidiDriver.init(allocator);
    defer driver.deinit();

    const sentinel: *openmiles.tsf.tsf = @ptrFromInt(0x2800);
    var image = try allocator.alloc(u8, 16);
    defer allocator.free(image);
    @memset(image, 'A');
    driver.soundfont = sentinel;
    driver.owns_soundfont = false;
    driver.adoptSoundfontImage(image.ptr, @intCast(image.len));
    driver.soundfont_refs = 1;

    // The first image is the bank in place, so it is matched.
    try testing.expectEqual(sentinel, driver.soundfontFromImage(image.ptr, @intCast(image.len)));

    // In-place mutation of the caller's own buffer is not a different image:
    // same pointer and length, so the bank in place answers. (The freed-buffer
    // alias case is forgetSoundfontImage's, tested below; the hash re-check
    // only made a repeat load pay a full-image SHA-256.)
    image[0] = 'B';
    try testing.expectEqual(sentinel, driver.soundfontFromImage(image.ptr, @intCast(image.len)));
    // A real load attempt therefore goes through the miss path only when the
    // identity was forgotten; forget, then the load fails on the bad bytes.
    driver.forgetSoundfontImage(image.ptr, @intCast(image.len));
    try testing.expectError(error.SoundFontLoadFailed, driver.loadSoundfontImage(image.ptr, @intCast(image.len)));
    try testing.expectEqual(sentinel, driver.soundfont.?);
}

// AIL_DLS_load_file reads through the file callbacks into a buffer it frees
// on return, so the record of which buffer the bank came from goes with it:
// the next image allocated at that address is a different one, and answering
// it with this bank gives the game a soundfont it never asked for.
test "MidiDriver forgets the image identity of a buffer the caller frees" {
    const allocator = testing.allocator;
    const driver = try openmiles.MidiDriver.init(allocator);
    defer driver.deinit();

    const sentinel: *openmiles.tsf.tsf = @ptrFromInt(0x3000);
    const image = "RIFF\x24\x00\x00\x00sfbkLIST";
    driver.soundfont = sentinel;
    driver.owns_soundfont = false;
    driver.adoptSoundfontImage(image.ptr, @intCast(image.len));
    driver.soundfont_refs = 1;

    driver.forgetSoundfontImage(image.ptr, @intCast(image.len));
    try testing.expectEqual(@as(?*openmiles.tsf.tsf, null), driver.soundfontFromImage(image.ptr, @intCast(image.len)));
    // The bank and the reference its load took both stay: releasing the source
    // image is not an unload.
    try testing.expectEqual(sentinel, driver.soundfont.?);
    try testing.expectEqual(@as(u32, 1), driver.soundfont_refs);
    // A different size at the same address is a different image too.
    driver.adoptSoundfontImage(image.ptr, @intCast(image.len));
    try testing.expectEqual(@as(?*openmiles.tsf.tsf, null), driver.soundfontFromImage(image.ptr, @intCast(image.len - 1)));
}

// The callback route holds no image identity (the buffer is gone with the
// call), so a repeated load is matched on the file name. Without it a second
// AIL_DLS_load_file of one file re-read the bytes, closed the bank the game
// still held, and returned a second copy.
test "MidiDriver a bank loaded over the file callbacks is found by its name" {
    const allocator = testing.allocator;
    const driver = try openmiles.MidiDriver.init(allocator);
    defer driver.deinit();

    const sentinel: *openmiles.tsf.tsf = @ptrFromInt(0x4000);
    driver.soundfont = sentinel;
    driver.owns_soundfont = false;
    driver.soundfont_refs = 1;
    try driver.adoptSoundfontFilename("level2.sf2");

    // The repeat hands back the bank in place, not a load of its own.
    try testing.expectEqual(@as(?*anyopaque, @ptrCast(sentinel)), driver.retainSoundfontForFile("level2.sf2"));
    try testing.expectEqual(sentinel, driver.soundfont.?);
    try testing.expectEqual(@as(u32, 2), driver.soundfont_refs);
    // A different file is not that bank, so it is loaded rather than matched.
    try testing.expectEqual(@as(?*anyopaque, null), driver.retainSoundfontForFile("other.sf2"));

    // Two loads of one bank, so the first unload only answers one of them and
    // the second drops the bank and the record with it.
    driver.unloadDLS(sentinel);
    try testing.expectEqual(sentinel, driver.soundfont.?);
    driver.unloadDLS(sentinel);
    try testing.expectEqual(@as(?*openmiles.tsf.tsf, null), driver.soundfont);
    try testing.expectEqual(@as(?[:0]u8, null), driver.soundfont_path);
}

test "MidiDriver ms-per-frame stays finite for any output rate" {
    const allocator = testing.allocator;
    const driver = try openmiles.MidiDriver.init(allocator);
    defer driver.deinit();

    driver.setSampleRate(44100);
    try testing.expectApproxEqAbs(@as(f64, 1000.0 / 44100.0), driver.msPerFrame(), 1e-12);

    // An engine with no playback device reports a rate of 0. The unguarded
    // 1000/rate is +inf, and one added to the playback clock on the audio thread
    // turns every later position read into INF and every diff into NaN.
    driver.setSampleRate(0);
    try testing.expectEqual(@as(f64, 0), driver.msPerFrame());
}

test "Provider registry and finding" {
    const allocator = testing.allocator;
    const provider = try openmiles.Provider.init(allocator);
    defer provider.deinit();

    try testing.expectEqualStrings("unknown", provider.name);

    var entry = openmiles.RIB_INTERFACE_ENTRY{
        .entry_type = .RIB_FUNCTION,
        .name = "TestFunction",
        .token = 0x1234,
        .subtype = 0,
    };
    _ = try provider.registerInterface("TestInterface", 1, &entry);

    var found = false;
    for (provider.interfaces.items) |iface| {
        if (std.mem.eql(u8, iface.name, "TestInterface")) {
            if (iface.tokenFor("TestFunction")) |token| {
                try testing.expectEqual(@as(usize, 0x1234), token);
                found = true;
            }
        }
    }
    try testing.expect(found);
}

test "Sequence basic properties" {
    const allocator = testing.allocator;
    const driver = try openmiles.MidiDriver.init(allocator);
    defer driver.deinit();

    const seq = try openmiles.Sequence.init(driver);
    defer seq.deinit();

    try testing.expectEqual(seq.driver, driver);
    try testing.expectEqual(@as(i32, 1), seq.loop_count);

    seq.setLoopCount(5);
    try testing.expectEqual(@as(i32, 5), seq.loop_count);
}

test "Sequence ms position saturates instead of panicking beyond i32" {
    const allocator = testing.allocator;
    const driver = try openmiles.MidiDriver.init(allocator);
    defer driver.deinit();

    const seq = try openmiles.Sequence.init(driver);
    defer seq.deinit();

    // TML event times are u32 milliseconds, so total_ms can exceed maxInt(i32)
    // on a long/crafted sequence; time_ms accumulates unbounded in playback.
    seq.setTotalMs(4294967295.0); // u32 max
    seq.setTimeMs(4e12); // ~46 days of playback
    const pos = seq.getMsPosition();
    try testing.expectEqual(std.math.maxInt(i32), pos.total);
    try testing.expectEqual(std.math.maxInt(i32), pos.current);

    // In-range values keep the plain truncating conversion.
    seq.setTimeMs(1234.0);
    try testing.expectEqual(@as(i32, 1234), seq.getMsPosition().current);
}

test "Sequence setMsPosition clamps beat math for tiny ms_per_beat" {
    const allocator = testing.allocator;
    const driver = try openmiles.MidiDriver.init(allocator);
    defer driver.deinit();

    const seq = try openmiles.Sequence.init(driver);
    defer seq.deinit();

    // A crafted tempo event (1 us/beat) yields ms_per_beat = 0.001; seeking near
    // i32-max ms then divides to ~2.1e12 beats, far past i32 range.
    seq.ms_per_beat = 0.001;
    seq.setMsPosition(2000000000);
    try testing.expectEqual(@as(f64, 2000000000.0), seq.timeMs());
    // beats_elapsed saturates at maxInt-1 so the +1 bookkeeping cannot overflow.
    const beats: i32 = std.math.maxInt(i32) - 1;
    try testing.expectEqual(@mod(beats, seq.beats_per_measure) + 1, seq.current_beat_in_measure.load(.acquire));
    try testing.expectEqual(@divTrunc(beats, seq.beats_per_measure) + 1, seq.current_measure.load(.acquire));

    // Extreme negative seeks clamp symmetrically: the ms field takes the
    // requested value, the beat count saturates at minInt instead of wrapping,
    // and both counters floor the beat count, so the seek lands on beat 1 of a
    // negative measure and they agree on the bar.
    seq.setMsPosition(std.math.minInt(i32));
    try testing.expectEqual(@as(f64, @floatFromInt(std.math.minInt(i32))), seq.timeMs());
    const per_measure: i64 = @max(seq.beats_per_measure, 1);
    const neg_beats: i64 = std.math.minInt(i32);
    try testing.expectEqual(@as(i32, @intCast(@mod(neg_beats, per_measure) + 1)), seq.current_beat_in_measure.load(.acquire));
    try testing.expectEqual(@as(i32, @intCast(@divFloor(neg_beats, per_measure) + 1)), seq.current_measure.load(.acquire));
    // A wrapped beat count would show up here as a near-maxInt ms for the next
    // downbeat rather than one just past the seek target.
    try testing.expectEqual(@as(f64, @floatFromInt(neg_beats + 1)) * seq.ms_per_beat, seq.next_beat_ms);
}

test "Provider registry allows duplicate interface names" {
    const allocator = testing.allocator;
    const provider = try openmiles.Provider.init(allocator);
    defer provider.deinit();

    var entry = openmiles.RIB_INTERFACE_ENTRY{
        .entry_type = .RIB_FUNCTION,
        .name = "DupFunction",
        .token = 0x9999,
        .subtype = 0,
    };
    var other = openmiles.RIB_INTERFACE_ENTRY{
        .entry_type = .RIB_FUNCTION,
        .name = "DupFunction",
        .token = 0x8888,
        .subtype = 0,
    };
    _ = try provider.registerInterface("TestIface", 1, &entry);
    const count_before = provider.interfaces.items.len;
    // The identical registration again is a repeat: no second copy, no crash.
    _ = try provider.registerInterface("TestIface", 1, &entry);
    try testing.expectEqual(count_before, provider.interfaces.items.len);
    // Same name, different token: a second interface, as before.
    _ = try provider.registerInterface("TestIface", 1, &other);
    try testing.expectEqual(count_before + 1, provider.interfaces.items.len);
}

test "detectAudioSize RIFF/WAVE" {
    // RIFF header: "RIFF" + 4-byte LE body size. Total = body + 8.
    const header = [_]u8{ 'R', 'I', 'F', 'F', 0x10, 0x00, 0x00, 0x00 } ++ @as([8]u8, @splat(0));
    try testing.expectEqual(@as(usize, 0x10 + 8), openmiles.detectAudioSize(&header));
}

test "detectAudioSize IFF/FORM" {
    // FORM header: "FORM" + 4-byte BE body size. Total = body + 8.
    const header = [_]u8{ 'F', 'O', 'R', 'M', 0x00, 0x00, 0x00, 0x20 } ++ @as([8]u8, @splat(0));
    try testing.expectEqual(@as(usize, 0x20 + 8), openmiles.detectAudioSize(&header));
}

test "detectAudioSize unknown format returns 0" {
    const header = [_]u8{ 0xDE, 0xAD, 0xBE, 0xEF, 0x00, 0x00, 0x00, 0x00 } ++ @as([8]u8, @splat(0));
    try testing.expectEqual(@as(usize, 0), openmiles.detectAudioSize(&header));
}

test "detectAudioSize OGG returns sentinel" {
    const header = [_]u8{ 'O', 'g', 'g', 'S', 0x00, 0x00, 0x00, 0x00 } ++ @as([8]u8, @splat(0));
    try testing.expectEqual(openmiles.streaming_sentinel_size, openmiles.detectAudioSize(&header));
}

test "detectAudioSize MP3 sync word returns sentinel" {
    const header = [_]u8{ 0xFF, 0xFB, 0x90, 0x00, 0x00, 0x00, 0x00, 0x00 } ++ @as([8]u8, @splat(0));
    try testing.expectEqual(openmiles.streaming_sentinel_size, openmiles.detectAudioSize(&header));
}

test "detectAudioSize MP3 ID3 tag returns sentinel" {
    const header = [_]u8{ 'I', 'D', '3', 0x04, 0x00, 0x00, 0x00, 0x00 } ++ @as([8]u8, @splat(0));
    try testing.expectEqual(openmiles.streaming_sentinel_size, openmiles.detectAudioSize(&header));
}

test "detectAudioSize FLAC returns sentinel" {
    const header = [_]u8{ 'f', 'L', 'a', 'C', 0x00, 0x00, 0x00, 0x00 } ++ @as([8]u8, @splat(0));
    try testing.expectEqual(openmiles.streaming_sentinel_size, openmiles.detectAudioSize(&header));
}

test "a lying RIFF/FORM body size clamps to max_declared_image_size" {
    // These sniffers take a bare pointer with no length, so the returned extent
    // is the only thing standing between a crafted header and a read up to
    // ~4 GiB past the caller's buffer. Every declared-size path must clamp:
    // 0xFFFFFFFF is the worst a u32 field can carry, and a size just under the
    // cap is the boundary the clamp must not clip.
    const lying_le = [_]u8{ 'R', 'I', 'F', 'F', 0xFF, 0xFF, 0xFF, 0xFF } ++ @as([8]u8, @splat(0));
    try testing.expectEqual(openmiles.max_declared_image_size, openmiles.detectAudioSize(&lying_le));

    // detectMidiSize has no RIFF branch: an unrecognized tag is unmeasurable.
    try testing.expectEqual(openmiles.MidiSize.unmeasurable, openmiles.detectMidiSize(&lying_le));

    // FORM reads the field big-endian. A small BE body (0x10) read
    // little-endian is 0x10000000, which the clamp would hide, so the exact 24
    // proves the byte order is honored.
    const form_be = [_]u8{ 'F', 'O', 'R', 'M', 0x00, 0x00, 0x00, 0x10 } ++ @as([8]u8, @splat(0));
    try testing.expectEqual(@as(usize, 0x10 + 8), openmiles.detectAudioSize(&form_be));

    // The clamp boundary. max_declared_image_size is 0x10000000, so a body of
    // 0x0FFFFFF8 lands body + 8 exactly on the cap; one byte either side shows
    // which side of the clamp a given header falls on. LE bytes of 0x0FFFFFF8.
    const at_cap = [_]u8{ 'R', 'I', 'F', 'F', 0xF8, 0xFF, 0xFF, 0x0F } ++ @as([8]u8, @splat(0));
    try testing.expectEqual(openmiles.max_declared_image_size, openmiles.detectAudioSize(&at_cap));
    // One byte over the cap clips to the same value rather than growing.
    const over_cap = [_]u8{ 'R', 'I', 'F', 'F', 0xF9, 0xFF, 0xFF, 0x0F } ++ @as([8]u8, @splat(0));
    try testing.expectEqual(openmiles.max_declared_image_size, openmiles.detectAudioSize(&over_cap));
    // One byte under the cap is the true declared extent, not the cap.
    const under_cap = [_]u8{ 'R', 'I', 'F', 'F', 0xF7, 0xFF, 0xFF, 0x0F } ++ @as([8]u8, @splat(0));
    try testing.expectEqual(openmiles.max_declared_image_size - 1, openmiles.detectAudioSize(&under_cap));
}

test "detectMidiSize is unmeasurable for a MIDI track walk that leaves the image" {
    // Two ways an MThd header can push the track cursor past what a pointer of
    // unknown length can safely be walked: a huge header length puts the first
    // track beyond the streaming sentinel, and a huge track length walks one
    // track too far. Both must be unmeasurable instead of
    // summing header-declared sizes into a plausible-looking extent.
    // hdr_size = 0xFFFFFFFF, 1 track: 8 + hdr_size is already past the sentinel.
    const huge_hdr = [_]u8{
        'M',  'T',  'h',  'd',  0xFF, 0xFF, 0xFF, 0xFF,
        0x00, 0x01, 0x00, 0x01, 0x00, 0x78,
    } ++ @as([16]u8, @splat(0));
    try testing.expectEqual(openmiles.MidiSize.unmeasurable, openmiles.detectMidiSize(&huge_hdr));

    // hdr_size = 6 (first track at 14), track length 0xFFFFFFFF: the walk
    // consumes the 8-byte chunk header and then a length past the sentinel.
    const huge_track = [_]u8{
        'M',  'T',  'h',  'd',  0x00, 0x00, 0x00, 0x06,
        0x00, 0x01, 0x00, 0x01, 0x00, 0x78, 'M',  'T',
        'r',  'k',  0xFF, 0xFF, 0xFF, 0xFF,
    } ++ @as([16]u8, @splat(0));
    try testing.expectEqual(openmiles.MidiSize.unmeasurable, openmiles.detectMidiSize(&huge_track));

    // One byte under the walk limit is still walked: the result is that exact
    // extent, not the sentinel. The bound is `trk_len > sentinel - pos - 8`
    // with pos = 14, so the largest walkable length is sentinel - 23; one more
    // short-circuits (the huge_track case above).
    const just_under = [_]u8{
        'M',  'T',  'h',  'd',  0x00, 0x00, 0x00, 0x06,
        0x00, 0x01, 0x00, 0x01, 0x00, 0x78,
        'M', 'T', 'r', 'k', 0x00, 0xFF, 0xFF, 0xE9, // BE 0x00FFFFE9 = sentinel - 23
    } ++ @as([16]u8, @splat(0));
    try testing.expectEqual(
        openmiles.MidiSize{ .sized = openmiles.streaming_sentinel_size - 1 },
        openmiles.detectMidiSize(&just_under),
    );

    // A first chunk that is not MTrk measured nothing: unmeasurable, not
    // the 14-byte header offset, so callers refuse it as unrecognized.
    const bad_first_track = [_]u8{
        'M',  'T',  'h',  'd',  0x00, 0x00, 0x00, 0x06,
        0x00, 0x01, 0x00, 0x01, 0x00, 0x78, 'X',  'X',
        'X',  'X',  0x00, 0x00, 0x00, 0x04,
    } ++ @as([8]u8, @splat(0));
    try testing.expectEqual(openmiles.MidiSize.unmeasurable, openmiles.detectMidiSize(&bad_first_track));

    // Zero tracks declared: the loop never runs, so a huge header length
    // must still be unmeasurable, not 8 + hdr_size past the sentinel (which
    // a caller would slice as a 4 GiB length).
    const huge_hdr_no_tracks = [_]u8{
        'M',  'T',  'h',  'd',  0xFF, 0xFF, 0xFF, 0xFF,
        0x00, 0x01, 0x00, 0x00, 0x00, 0x78,
    } ++ @as([16]u8, @splat(0));
    try testing.expectEqual(openmiles.MidiSize.unmeasurable, openmiles.detectMidiSize(&huge_hdr_no_tracks));
}

test "Sequence volume set and get roundtrip" {
    const allocator = testing.allocator;
    const driver = try openmiles.MidiDriver.init(allocator);
    defer driver.deinit();

    const seq = try openmiles.Sequence.init(driver);
    defer seq.deinit();

    seq.setVolume(100, 0);
    try testing.expectEqual(@as(i32, 100), seq.getVolume());

    seq.setVolume(0, 0);
    try testing.expectEqual(@as(i32, 0), seq.getVolume());
}

test "Sample setType sets PCM format" {
    const allocator = testing.allocator;
    const driver = try openmiles.DigitalDriver.init(allocator, 44100, 16, 2);
    defer driver.deinit();

    const sample = try openmiles.Sample.init(driver);
    defer sample.deinit();

    // DIG_F_MONO_8 = 0
    sample.setType(0, 0);
    try testing.expectEqual(@as(u16, 1), sample.pcm_format.?.channels);
    try testing.expectEqual(@as(u16, 8), sample.pcm_format.?.bits);

    // DIG_F_STEREO_16 = 3
    sample.setType(3, 0);
    try testing.expectEqual(@as(u16, 2), sample.pcm_format.?.channels);
    try testing.expectEqual(@as(u16, 16), sample.pcm_format.?.bits);
}

test "fresh 3D sample starts at DIG_DEFAULT_VOLUME" {
    // Sample seeds from DIG_DEFAULT_VOLUME at creation; a fresh 3D handle
    // read 127 via its field default even after the game set the preference,
    // so AIL_3D_sample_volume disagreed with the 2D sample it would become.
    if (openmiles.mss_version >= 90) return error.SkipZigTest;
    const slot = @backingInt(openmiles.Pref.DIG_DEFAULT_VOLUME);
    const old = openmiles.setPreference(slot, 42);
    defer _ = openmiles.setPreference(slot, old);
    const driver = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer driver.deinit();
    const s3 = try openmiles.Sample3D.init(driver);
    defer s3.deinit();
    try testing.expectEqual(@as(i32, 42), s3.original_volume);
    try testing.expectEqual(openmiles.mssVolumeToGain(42), s3.volume);
}

test "Sample reset clears all state" {
    const allocator = testing.allocator;
    const driver = try openmiles.DigitalDriver.init(allocator, 44100, 16, 2);
    defer driver.deinit();

    const sample = try openmiles.Sample.init(driver);
    defer sample.deinit();

    sample.setVolume(50);
    sample.setPan(100);
    sample.setType(3, 0);

    sample.reset();

    try testing.expectEqual(@as(f32, 1.0), sample.volume);
    try testing.expectEqual(@as(i32, 127), sample.original_volume);
    try testing.expectEqual(@as(f32, 0.0), sample.pan);
    try testing.expectEqual(@as(f32, 1.0), sample.pitch);
    try testing.expectEqual(@as(i32, 1), sample.loop_count);
    try testing.expectEqual(@as(?openmiles.SamplePcmFormat, null), sample.pcm_format);
}

test "Preference get and set" {
    const pref = @backingInt(openmiles.Pref.DIG_MIXER_CHANNELS);
    const old = openmiles.setPreference(pref, 42);
    defer _ = openmiles.setPreference(pref, old);
    try testing.expectEqual(@as(i32, 42), openmiles.getPreference(pref));
}

test "Preference out of bounds returns 0" {
    try testing.expectEqual(@as(i32, 0), openmiles.getPreference(999));
    try testing.expectEqual(@as(i32, 0), openmiles.setPreference(999, 1));

    // The table is that era's N_PREFS slots (46 pre-9.0, 40 at 9.x): the last
    // slot must store and read back, the next must be dropped. Probing only
    // 999 would not catch an off-by-one that reserved the last slot.
    const last: u32 = @intCast(openmiles.preference_slot_count - 1);
    const old_last = openmiles.setPreference(last, 0x5A5A);
    defer _ = openmiles.setPreference(last, old_last);
    try testing.expectEqual(@as(i32, 0x5A5A), openmiles.getPreference(last));
    try testing.expectEqual(@as(i32, 0), openmiles.setPreference(last + 1, 7));
    try testing.expectEqual(@as(i32, 0), openmiles.getPreference(last + 1));
}

test "buildWavFromPcm produces valid RIFF header" {
    const allocator = testing.allocator;
    const pcm = [_]u8{ 0x00, 0x01, 0x02, 0x03 };
    const wav = try openmiles.buildWavFromPcm(allocator, &pcm, 1, 22050, 8);
    defer allocator.free(wav);

    try testing.expectEqualStrings("RIFF", wav[0..4]);
    try testing.expectEqualStrings("WAVE", wav[8..12]);
    try testing.expectEqualStrings("fmt ", wav[12..16]);
    try testing.expectEqualStrings("data", wav[36..40]);

    // data chunk size should equal pcm length
    const data_size = std.mem.readInt(u32, wav[40..44], .little);
    try testing.expectEqual(@as(u32, 4), data_size);

    // PCM data should be at offset 44
    try testing.expectEqualSlices(u8, &pcm, wav[44..48]);
}

test "buildWavFromPcm rejects parameters no PCM header can represent exactly" {
    // Non-whole-byte depths floored bits/8 (20 bits -> 2 bytes), zero
    // channels wrote block_align 0, and a channel count whose frame size
    // overflows the u16 block_align field saturated that field while
    // byte_rate saturated at u32, so the header disagreed with itself.
    const allocator = testing.allocator;
    const pcm = [_]u8{ 0, 0, 0, 0 };
    try testing.expectError(error.InvalidParam, openmiles.buildWavFromPcm(allocator, &pcm, 1, 22050, 20));
    try testing.expectError(error.InvalidParam, openmiles.buildWavFromPcm(allocator, &pcm, 1, 22050, 12));
    try testing.expectError(error.InvalidParam, openmiles.buildWavFromPcm(allocator, &pcm, 1, 22050, 0));
    try testing.expectError(error.InvalidParam, openmiles.buildWavFromPcm(allocator, &pcm, 0, 22050, 16));
    // 32768 channels * 2 bytes = 65536, one past the u16 block_align.
    try testing.expectError(error.InvalidParam, openmiles.buildWavFromPcm(allocator, &pcm, 32768, 22050, 16));
    // 2e9 Hz stereo 16-bit: byte_rate 8e9 B/s is past the u32 field;
    // saturating it wrote a header disagreeing with rate*channels*2.
    try testing.expectError(error.InvalidParam, openmiles.buildWavFromPcm(allocator, &pcm, 2, 2_000_000_000, 16));
    // The largest representable byte_rate still builds (u32max exactly).
    const max_rate_wav = try openmiles.buildWavFromPcm(allocator, &pcm, 1, std.math.maxInt(u32), 8);
    defer allocator.free(max_rate_wav);
    try testing.expectEqual(std.math.maxInt(u32), std.mem.readInt(u32, max_rate_wav[28..32], .little));
    // The largest representable frame still builds: 32767 * 2 = 65534.
    const wav = try openmiles.buildWavFromPcm(allocator, &pcm, 32767, 22050, 16);
    defer allocator.free(wav);
    try testing.expectEqual(@as(u16, 65534), std.mem.readInt(u16, wav[32..34], .little));
}

test "xmidiBareToSmf produces valid SMF with note-on and synthetic note-off" {
    const allocator = testing.allocator;
    // Minimal bare FORM/XMID with one Note-On (ch0, note 60, vel 100, dur 120 ticks)
    // EVNT data: delta=0, 0x90, note=0x3C, vel=0x64, VLQ(120)=0x78
    const evnt_data = [_]u8{ 0x00, 0x90, 0x3C, 0x64, 0x78 };
    const xmidi = [_]u8{
        'F', 'O', 'R', 'M',
        0x00, 0x00, 0x00, 0x11, // body size = 17 (4 + 8 + 5)
        'X',  'M',  'I',  'D',
        'E',  'V',  'N',  'T',
        0x00, 0x00, 0x00, 0x05,
    } ++ evnt_data;

    const smf = try openmiles.xmidiBareToSmf(allocator, &xmidi);
    defer allocator.free(smf);

    // Valid SMF header
    try testing.expectEqualStrings("MThd", smf[0..4]);
    try testing.expectEqual(@as(u16, 0), std.mem.readInt(u16, smf[8..10], .big)); // format 0
    try testing.expectEqual(@as(u16, 1), std.mem.readInt(u16, smf[10..12], .big)); // 1 track
    try testing.expectEqual(@as(u16, 120), std.mem.readInt(u16, smf[12..14], .big)); // PPQ=120
    try testing.expectEqualStrings("MTrk", smf[14..18]);

    // SMF must contain note-on (0x90 0x3C 0x64) and synthetic note-off (0x80 0x3C)
    var found_note_on = false;
    var found_note_off = false;
    for (0..smf.len -| 2) |i| {
        if (smf[i] == 0x90 and smf[i + 1] == 0x3C and smf[i + 2] == 0x64) found_note_on = true;
        if (smf[i] == 0x80 and smf[i + 1] == 0x3C) found_note_off = true;
    }
    try testing.expect(found_note_on);
    try testing.expect(found_note_off);

    // Must end with End-of-Track meta event (0xFF 0x2F 0x00)
    try testing.expectEqualSlices(u8, &[_]u8{ 0xFF, 0x2F, 0x00 }, smf[smf.len - 3 ..]);
}

test "xmidiBareToSmf survives an over-long VLQ delta without losing the track" {
    const allocator = testing.allocator;
    // Delta encoded as a five-byte VLQ (FF FF FF FF 7F): readVlq caps the
    // VALUE at four bytes, but stopping there leaves the fifth byte to be
    // read as a status (0x7F), which ends the conversion and drops every
    // event after it. The note-on must still convert.
    const evnt_data = [_]u8{ 0xFF, 0xFF, 0xFF, 0xFF, 0x7F, 0x90, 0x3C, 0x64, 0x78 };
    const xmidi = [_]u8{
        'F', 'O', 'R', 'M',
        0x00, 0x00, 0x00, 0x15, // body size = 4 (XMID) + 8 (EVNT hdr) + 9 data
        'X',  'M',  'I',  'D',
        'E',  'V',  'N',  'T',
        0x00, 0x00, 0x00, 0x09,
    } ++ evnt_data;

    const smf = try openmiles.xmidiBareToSmf(allocator, &xmidi);
    defer allocator.free(smf);

    var found_note_on = false;
    for (0..smf.len -| 2) |i| {
        if (smf[i] == 0x90 and smf[i + 1] == 0x3C and smf[i + 2] == 0x64) found_note_on = true;
    }
    try testing.expect(found_note_on);
}

test "xmidiToSmf with XDIR wrapper produces valid SMF" {
    const allocator = testing.allocator;
    // XDIR-wrapped XMIDI: FORM/XDIR → CAT /XMID → FORM/XMID → EVNT
    const evnt_data = [_]u8{ 0x00, 0x90, 0x3C, 0x64, 0x78 };
    const xmidi = [_]u8{
        'F', 'O', 'R', 'M',
        0x00, 0x00, 0x00, 0x29, // outer body = 41 (4 + 37)
        'X',  'D',  'I',  'R',
        'C',  'A',  'T',  ' ',
        0x00, 0x00, 0x00, 0x1D, // cat body = 29 (4 + 25)
        'X',  'M',  'I',  'D',
        'F',  'O',  'R',  'M',
        0x00, 0x00, 0x00, 0x11, // inner body = 17 (4 + 8 + 5)
        'X',  'M',  'I',  'D',
        'E',  'V',  'N',  'T',
        0x00, 0x00, 0x00, 0x05,
    } ++ evnt_data;

    const smf = try openmiles.xmidiToSmf(allocator, &xmidi, 0);
    defer allocator.free(smf);

    try testing.expectEqualStrings("MThd", smf[0..4]);
    try testing.expectEqualStrings("MTrk", smf[14..18]);
    try testing.expectEqualSlices(u8, &[_]u8{ 0xFF, 0x2F, 0x00 }, smf[smf.len - 3 ..]);
}

test "xmidiBareToSmf preserves tempo meta event" {
    const allocator = testing.allocator;
    // EVNT with tempo (120 BPM = 500000 µs = 0x07A120) then a note
    const evnt_data = [_]u8{
        0x00, 0xFF, 0x51, 0x03, 0x07, 0xA1, 0x20, // tempo meta
        0x00, 0x90, 0x3C, 0x64, 0x78, // note-on
    };
    const xmidi = [_]u8{
        'F', 'O', 'R', 'M',
        0x00, 0x00, 0x00, 0x18, // body = 24 (4 + 8 + 12)
        'X',  'M',  'I',  'D',
        'E',  'V',  'N',  'T',
        0x00, 0x00, 0x00, 0x0C, // 12 bytes
    } ++ evnt_data;

    const smf = try openmiles.xmidiBareToSmf(allocator, &xmidi);
    defer allocator.free(smf);

    // The converter emits its own default tempo (1 000 000 us) first, then
    // the preserved 500 000 us tempo at delta 0, then the note. A bare byte
    // search passed even if the tempo landed after the note or with a
    // wrong delta, so pin the track bytes exactly.
    try testing.expect(std.mem.indexOf(u8, smf, &[_]u8{ 0xFF, 0x51, 0x03, 0x0F, 0x42, 0x40 }) != null);
    try testing.expect(std.mem.indexOf(u8, smf, &[_]u8{ 0x00, 0xFF, 0x51, 0x03, 0x07, 0xA1, 0x20 }) != null);
    // Order: default tempo, preserved tempo, note-on, synthetic note-off, EOT.
    const dflt = std.mem.indexOf(u8, smf, &[_]u8{ 0xFF, 0x51, 0x03, 0x0F, 0x42, 0x40 }).?;
    const kept = std.mem.indexOf(u8, smf, &[_]u8{ 0xFF, 0x51, 0x03, 0x07, 0xA1, 0x20 }).?;
    const note_on = std.mem.indexOf(u8, smf, &[_]u8{ 0x90, 0x3C, 0x64 }).?;
    const note_off = std.mem.indexOf(u8, smf, &[_]u8{ 0x80, 0x3C, 0x40 }).?;
    try testing.expect(dflt < kept and kept < note_on and note_on < note_off);
    try testing.expectEqualSlices(u8, &[_]u8{ 0xFF, 0x2F, 0x00 }, smf[smf.len - 3 ..]);
}

test "xmidiBareToSmf returns error on invalid data" {
    const allocator = testing.allocator;
    // 4 bytes is too short (needs >= 12)
    const too_short = [_]u8{ 0xDE, 0xAD, 0xBE, 0xEF };
    try testing.expectError(error.TooShort, openmiles.xmidiBareToSmf(allocator, &too_short));

    // 12 bytes with wrong magic → NotForm
    const bad_magic = [_]u8{ 'N', 'O', 'P', 'E', 0x00, 0x00, 0x00, 0x04, 'X', 'M', 'I', 'D' };
    try testing.expectError(error.NotForm, openmiles.xmidiBareToSmf(allocator, &bad_magic));
}

test "xmidiBareToSmf refuses an EVNT that expands past the converted-image cap" {
    const allocator = testing.allocator;
    // A maximal packed EVNT: least-input note-on (delta, status, note,
    // velocity, one-byte duration) repeated. Each 5 input bytes become two
    // 16-byte events, so a cap-sized EVNT expands far past the whole-file
    // load bound. Refusal is the point: an OutOfMemory-shaped failure, never
    // a complete SMF of unbounded size.
    const target: usize = 48 * 1024 * 1024;
    var evnt = try std.ArrayList(u8).initCapacity(allocator, target + 5);
    defer evnt.deinit(allocator);
    while (evnt.items.len < target) try evnt.appendSlice(allocator, &[_]u8{ 0, 0x90, 0x40, 0x40, 1 });
    var file = try std.ArrayList(u8).initCapacity(allocator, evnt.items.len + 24);
    defer file.deinit(allocator);
    try file.appendSlice(allocator, "FORM");
    var b4: [4]u8 = undefined;
    std.mem.writeInt(u32, &b4, @intCast(4 + 8 + evnt.items.len), .big);
    try file.appendSlice(allocator, &b4);
    try file.appendSlice(allocator, "XMID");
    try file.appendSlice(allocator, "EVNT");
    std.mem.writeInt(u32, &b4, @intCast(evnt.items.len), .big);
    try file.appendSlice(allocator, &b4);
    try file.appendSlice(allocator, evnt.items);
    try testing.expectError(error.OutOfMemory, openmiles.xmidiBareToSmf(allocator, file.items));
}

test "parseSmfBeatsPerMeasure extracts time signature" {
    // SMF with time sig 3/4: FF 58 04 03 02 18 08
    const smf = [_]u8{
        'M', 'T', 'h', 'd', 0x00, 0x00, 0x00, 0x06, // MThd, size=6
        0x00, 0x00, 0x00, 0x01, 0x00, 0x78, // format 0, 1 track, PPQ=120
        'M', 'T', 'r', 'k', 0x00, 0x00, 0x00, 0x0C, // MTrk, size=12
        0x00, 0xFF, 0x58, 0x04, 0x03, 0x02, 0x18, 0x08, // delta=0, time sig 3/4
        0x00, 0xFF, 0x2F, 0x00, // end of track
    };
    try testing.expectEqual(@as(i32, 3), openmiles.parseSmfBeatsPerMeasure(&smf));
}

test "parseSmfBeatsPerMeasure scales the signature by its denominator" {
    // A signature is numerator over 2^dd and the beat clock counts quarter
    // notes: 6/8 is three quarter notes to the bar, not six. A 6/8 file with
    // bar lines every three beats reported a bar every six, twice the music's.
    const with_sig = struct {
        fn f(numerator: u8, dd: u8) [34]u8 {
            var smf = [_]u8{
                'M',  'T',  'h',  'd',  0x00, 0x00, 0x00, 0x06,
                0x00, 0x00, 0x00, 0x01, 0x00, 0x78, 'M',  'T',
                'r',  'k',  0x00, 0x00, 0x00, 0x0C, 0x00, 0xFF,
                0x58, 0x04, 0,    0,    0x18, 0x08, 0x00, 0xFF,
                0x2F, 0x00,
            };
            smf[26] = numerator;
            smf[27] = dd;
            return smf;
        }
    }.f;
    try testing.expectEqual(@as(i32, 3), openmiles.parseSmfBeatsPerMeasure(&with_sig(6, 3))); // 6/8
    try testing.expectEqual(@as(i32, 4), openmiles.parseSmfBeatsPerMeasure(&with_sig(2, 1))); // 2/2
    try testing.expectEqual(@as(i32, 4), openmiles.parseSmfBeatsPerMeasure(&with_sig(4, 2))); // 4/4
    try testing.expectEqual(@as(i32, 4), openmiles.parseSmfBeatsPerMeasure(&with_sig(1, 0))); // 1/1
    // 7/8 is three and a half quarter notes: the nearest whole answer, so the
    // bar keeps one length instead of alternating between two.
    try testing.expectEqual(@as(i32, 4), openmiles.parseSmfBeatsPerMeasure(&with_sig(7, 3)));
    // A zero numerator and a denominator below a 64th note both keep the 4/4
    // default instead of collapsing the measure or dividing by a shift no
    // file means.
    try testing.expectEqual(@as(i32, 4), openmiles.parseSmfBeatsPerMeasure(&with_sig(0, 2)));
    try testing.expectEqual(@as(i32, 4), openmiles.parseSmfBeatsPerMeasure(&with_sig(2, 40)));
}

test "parseSmfBeatsPerMeasure returns 4 when no time sig present" {
    // SMF with only end-of-track, no time signature
    const smf = [_]u8{
        'M',  'T',  'h',  'd',  0x00, 0x00, 0x00, 0x06,
        0x00, 0x00, 0x00, 0x01, 0x00, 0x78, 'M',  'T',
        'r',  'k',  0x00, 0x00, 0x00, 0x04, 0x00, 0xFF,
        0x2F, 0x00,
    };
    try testing.expectEqual(@as(i32, 4), openmiles.parseSmfBeatsPerMeasure(&smf));
}

test "detectAudioSize for MThd MIDI format" {
    // MThd with 1 track, track data = 4 bytes → total = 14 + 8 + 4 = 26
    const midi = [_]u8{
        'M', 'T', 'h', 'd', 0x00, 0x00, 0x00, 0x06,
        0x00, 0x00, 0x00, 0x01, 0x00, 0x78, // 1 track
        'M',  'T',  'r',  'k',  0x00, 0x00,
        0x00, 0x04, 0x00, 0xFF, 0x2F, 0x00,
    };
    try testing.expectEqual(@as(usize, 26), openmiles.detectAudioSize(&midi));
}

test "detectImageClass separates sized extents from the streaming sentinel" {
    // A streaming header reports only the bound; a sized header its extent.
    // Call sites that copy/slice a bare pointer must take the sized arm only:
    // the sentinel arm sliced to 16 MiB reads past a short caller's buffer.
    const ogg = [_]u8{ 'O', 'g', 'g', 'S', 0, 0, 0, 0 } ++ @as([8]u8, @splat(0));
    try testing.expectEqual(openmiles.DetectedImage.streaming, openmiles.detectImageClass(&ogg).?);

    const riff = [_]u8{ 'R', 'I', 'F', 'F', 0x10, 0, 0, 0 } ++ @as([8]u8, @splat(0));
    try testing.expectEqual(openmiles.DetectedImage{ .sized = 0x10 + 8 }, openmiles.detectImageClass(&riff).?);

    // A RIFF body claiming exactly the sentinel total is still a sized extent,
    // not a streaming image: value equality must not reroute it. Explicit
    // little-endian, never `std.mem.toBytes` (native order): on a
    // big-endian host the native bytes would name a different body size.
    var sentinel_body: [4]u8 = undefined;
    std.mem.writeInt(u32, &sentinel_body, @intCast(openmiles.streaming_sentinel_size - 8), .little);
    const at_sentinel = [_]u8{ 'R', 'I', 'F', 'F' } ++ sentinel_body ++ @as([8]u8, @splat(0));
    try testing.expectEqual(openmiles.DetectedImage{ .sized = openmiles.streaming_sentinel_size }, openmiles.detectImageClass(&at_sentinel).?);

    const unknown = [_]u8{ 0xDE, 0xAD, 0xBE, 0xEF, 0, 0, 0, 0 } ++ @as([8]u8, @splat(0));
    try testing.expect(openmiles.detectImageClass(&unknown) == null);
}

test "AIL_filter_DLS_with_XMI and merge refuse a streaming-format source" {
    // An OggS header is streaming: its "size" is the sentinel bound, not a
    // length, so copying would read 16 MiB past this short buffer. Both
    // copy-out entry points must refuse it, not cmemdup/merge it.
    var ogg: [16]u8 = undefined;
    @memset(&ogg, 0);
    @memcpy(ogg[0..4], "OggS");

    var out: ?*anyopaque = null;
    var out_len: u32 = 0xFFFF;
    try testing.expectEqual(@as(i32, 0), api_dls.AIL_filter_DLS_with_XMI(null, &ogg, &out, &out_len, 0, null));
    try testing.expect(out == null);

    var merged: ?*anyopaque = null;
    var merged_len: u32 = 0xFFFF;
    try testing.expectEqual(@as(i32, 0), api_dls.AIL_merge_DLS_with_XMI(&test_xmi, &ogg, &merged, &merged_len));
    try testing.expect(merged == null);
}

test "Sample initial status is done (SMP_DONE), not stopped" {
    const allocator = testing.allocator;
    const driver = try openmiles.DigitalDriver.init(allocator, 44100, 16, 2);
    defer driver.deinit();

    const sample = try openmiles.Sample.init(driver);
    defer sample.deinit();
    // SDK inits a sample to SMP_DONE; SMP_STOPPED is only after an explicit stop.
    try testing.expectEqual(openmiles.SampleStatus.done, sample.status());
}

test "Sequence initial status is done when uninitialized" {
    const allocator = testing.allocator;
    const driver = try openmiles.MidiDriver.init(allocator);
    defer driver.deinit();

    const seq = try openmiles.Sequence.init(driver);
    defer seq.deinit();

    // Per MSS spec: uninitialized sequence reports SEQ_DONE
    try testing.expectEqual(openmiles.MidiStatus.done, seq.status());

    // An initialized, never-played sequence is SEQ_DONE (finished or not yet
    // played); SEQ_STOPPED only follows an explicit AIL_stop_sequence. Drive
    // status() via the flags directly.
    seq.is_initialized = true;
    seq.was_stopped.store(false, .release);
    try testing.expectEqual(openmiles.MidiStatus.done, seq.status());
    seq.was_stopped.store(true, .release);
    try testing.expectEqual(openmiles.MidiStatus.stopped, seq.status());
    seq.is_initialized = false; // restore so deinit doesn't touch the undefined sound
}

test "setLastError and clearLastError" {
    openmiles.setLastError("test error message");
    defer openmiles.clearLastError();
    try testing.expectEqualStrings("test error message", std.mem.sliceTo(openmiles.last_error_buf, 0));

    openmiles.clearLastError();
    try testing.expectEqual(@as(u8, 0), openmiles.last_error_buf[0]);
}

test "AIL_set_error bounds an unterminated caller string" {
    // The byte after the 64 must be 0, or the bounded copy reads stack
    // padding past the array: on x86_64 that padding happened to hold a
    // zero at 64, on x86 the copy found text 69-73 bytes in and the
    // stored length outgrew the caller's string. Anchor the terminator
    // adjacent, as a caller whose buffer abuts a NUL would spell it.
    {
        var storage: [65]u8 = @splat(120);
        storage[64] = 0;
        api_digital.AIL_set_error(@ptrCast(&storage));
        try testing.expectEqual(@as(usize, 64), std.mem.sliceTo(openmiles.last_error_buf, 0).len);
    }
    // The terminator at byte 64 ends at a no-access page: a copy that
    // reads in chunks past the terminator faults, and one that resumes
    // after it stores whatever follows. A plain stack array made the
    // stored length depend on the adjacent byte (65 in ReleaseFast).
    {
        const page = std.heap.pageSize();
        const region = try std.heap.page_allocator.alignedAlloc(u8, .fromByteUnits(std.heap.page_size_min), page * 2);
        defer std.heap.page_allocator.free(region);
        const guard: []align(std.heap.page_size_min) u8 = @alignCast(region[page..]);
        try std.process.protectMemory(guard, .{});
        defer std.process.protectMemory(guard, .{ .read = true, .write = true }) catch unreachable;
        const storage = region[page - 65 .. page];
        @memset(storage, 120);
        storage[64] = 0;
        api_digital.AIL_set_error(@ptrCast(storage.ptr));
        try testing.expectEqual(@as(usize, 64), std.mem.sliceTo(openmiles.last_error_buf, 0).len);
    }
    defer openmiles.clearLastError();
    api_digital.AIL_set_error("terminated message");
    try testing.expectEqualStrings("terminated message", std.mem.sliceTo(openmiles.last_error_buf, 0));
    api_digital.AIL_set_error(null);
    try testing.expectEqual(@as(u8, 0), openmiles.last_error_buf[0]);
}

test "setFileError and clearFileError" {
    openmiles.setFileError("file not found");
    defer openmiles.clearFileError();
    try testing.expectEqualStrings("file not found", std.mem.sliceTo(openmiles.last_file_error_buf, 0));

    openmiles.clearFileError();
    try testing.expectEqual(@as(u8, 0), openmiles.last_file_error_buf[0]);
}

test "setLastError truncates long messages" {
    const long_msg = @as([300]u8, @splat('A'));
    openmiles.setLastError(&long_msg);
    defer openmiles.clearLastError();
    const stored = std.mem.sliceTo(openmiles.last_error_buf, 0);
    try testing.expectEqual(@as(usize, 255), stored.len);
}

test "a shorter error message zeroes the previous tail" {
    // The buffers are process-wide and handed out as raw pointers: a fixed
    // 256-byte copy by a caller past the NUL must not read the previous,
    // longer message's tail.
    const long_msg = @as([200]u8, @splat('B'));
    openmiles.setLastError(&long_msg);
    openmiles.setLastError("short");
    defer openmiles.clearLastError();
    const buf = openmiles.last_error_buf;
    try testing.expectEqual(@as(u8, 0), buf[5]);
    for (buf[6..]) |b| try testing.expectEqual(@as(u8, 0), b);
}

test "error buffers neutralize controls and bidi like log records" {
    // A path with CR/LF or a bidi override reaching AIL_file_error would
    // forge a second line (or render reversed) in whatever logs or shows
    // the message, so both setters scrub before storing.
    openmiles.setFileErrorFmt("Cannot create '{s}'", .{"evil\r\nfake error \u{202e}exe.wav"});
    defer openmiles.clearFileError();
    const filed = std.mem.sliceTo(openmiles.last_file_error_buf, 0);
    try testing.expect(std.mem.indexOfScalar(u8, filed, '\n') == null);
    try testing.expect(std.mem.indexOfScalar(u8, filed, '\r') == null);
    try testing.expect(std.mem.indexOf(u8, filed, "\u{202e}") == null);
    try testing.expect(std.unicode.utf8ValidateSlice(filed));

    openmiles.setLastErrorFmt("bad {s}", .{"a\nb\u{202e}"});
    defer openmiles.clearLastError();
    const last = std.mem.sliceTo(openmiles.last_error_buf, 0);
    try testing.expect(std.mem.indexOfScalar(u8, last, '\n') == null);
    try testing.expect(std.mem.indexOf(u8, last, "\u{202e}") == null);
    try testing.expect(std.unicode.utf8ValidateSlice(last));
}

test "isPluginExtension identifies valid extensions" {
    try testing.expect(openmiles.isPluginExtension("decoder.asi"));
    try testing.expect(openmiles.isPluginExtension("reverb.m3d"));
    try testing.expect(openmiles.isPluginExtension("filter.flt"));
    try testing.expect(openmiles.isPluginExtension("DECODER.ASI"));
    try testing.expect(openmiles.isPluginExtension("reverb.M3D"));
}

test "isPluginExtension rejects invalid extensions" {
    try testing.expect(!openmiles.isPluginExtension("file.dll"));
    try testing.expect(!openmiles.isPluginExtension("file.wav"));
    try testing.expect(!openmiles.isPluginExtension("asi")); // too short
    try testing.expect(!openmiles.isPluginExtension(""));
}

test "isSafePluginFilename rejects names that do not name a file" {
    // Escaping the scan directory.
    try testing.expect(!openmiles.isSafePluginFilename("../decoder.asi"));
    try testing.expect(!openmiles.isSafePluginFilename("sub/decoder.asi"));
    try testing.expect(!openmiles.isSafePluginFilename("sub\\decoder.asi"));
    // A trailing dot or space is dropped before the name is stored, so the
    // entry read back is not the name that was scanned.
    try testing.expect(!openmiles.isSafePluginFilename("decoder.asi "));
    try testing.expect(!openmiles.isSafePluginFilename("decoder.asi."));
    // ':' opens an NTFS named stream rather than the file the entry names.
    try testing.expect(!openmiles.isSafePluginFilename("decoder.asi:payload"));
    // Bidi/format controls spoof the displayed extension.
    try testing.expect(!openmiles.isSafePluginFilename("invoice\u{202E}fdp.exe.asi"));
    try testing.expect(!openmiles.isSafePluginFilename("dec\u{200D}oder.asi"));
    try testing.expect(!openmiles.isSafePluginFilename("dec\x01oder.asi"));
    // DOS device names resolve to a device, and under Wine such an entry is a
    // real file in a POSIX game directory.
    for ([_][]const u8{
        "NUL.asi",
        "nul.asi",
        "CON.asi",
        "prn.asi",
        "aux.m3d",
        "CLOCK$.flt",
        "COM1.asi",
        "lpt9.flt",
        "NUL",
        // A space before the extension is stripped by the path parser before
        // the name is resolved, so these are the same devices, not files.
        "NUL .asi",
        "con .asi",
        "COM1 .m3d",
        "CLOCK$ .flt",
    }) |name| {
        testing.expect(!openmiles.isSafePluginFilename(name)) catch |err| {
            std.debug.print("expected '{s}' to be rejected\n", .{name});
            return err;
        };
    }
}

test "isSafePluginFilename accepts ordinary plugin names" {
    for ([_][]const u8{
        "decoder.asi",
        "Miles Sound Decoder.asi",
        "reverb_v2.m3d",
        "COM0.asi",
        "NULL.asi",
        "CONSOLE.asi",
    }) |name| {
        testing.expect(openmiles.isSafePluginFilename(name)) catch |err| {
            std.debug.print("expected '{s}' to be accepted\n", .{name});
            return err;
        };
    }
}

test "registerDriver and isKnownDriver" {
    const allocator = testing.allocator;
    const driver = try openmiles.DigitalDriver.init(allocator, 44100, 16, 2);

    // Driver should be known after init (init calls registerDriver)
    try testing.expect(openmiles.isKnownDriver(@ptrCast(driver)));

    // After deinit (which calls unregisterDriver), it should no longer be known
    driver.deinit();
    try testing.expect(!openmiles.isKnownDriver(@ptrCast(driver)));
}

test "Sample3D init deinit and default properties" {
    const allocator = testing.allocator;
    const driver = try openmiles.DigitalDriver.init(allocator, 44100, 16, 2);
    defer driver.deinit();

    const s = try openmiles.Sample3D.init(driver);
    try testing.expectEqual(@as(usize, 1), driver.samples_3d.items.len);
    try testing.expectEqual(@as(f32, 1.0), s.volume);
    try testing.expectEqual(@as(f32, 1.0), s.min_distance);
    try testing.expectEqual(@as(f32, 200.0), s.max_distance); // MSS default (wavefile.cpp)
    // MSS default orientation: face = +X, up = +Y.
    try testing.expectEqual(@as(f32, 1.0), s.orient_fx);
    try testing.expectEqual(@as(f32, 0.0), s.orient_fz);
    try testing.expectEqual(@as(f32, 1.0), s.orient_uy);
    try testing.expect(!s.is_initialized);

    // A fresh, unloaded 3D sample reports the 11025 init default
    // (original_playback_rate) like the 2D getter, not the 44100 device rate.
    const sp: ?*anyopaque = @ptrCast(s);
    try testing.expectEqual(@as(i32, 11025), api_3d.AIL_3D_sample_playback_rate(sp));
    api_3d.AIL_set_3D_sample_playback_rate(sp, 32000);
    try testing.expectEqual(@as(i32, 32000), api_3d.AIL_3D_sample_playback_rate(sp));

    s.deinit();
    try testing.expectEqual(@as(usize, 0), driver.samples_3d.items.len);
}

test "3D loop count getter reports the remaining count like the 2D one" {
    const driver = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer driver.deinit();
    const s = try openmiles.Sample3D.init(driver);
    defer s.deinit();
    const sp: ?*anyopaque = @ptrCast(s);
    // MSS S->loop_count decrements during playback, so the getter mirrors
    // AIL_sample_loop_count, not the app-set original.
    try testing.expectEqual(@as(i32, 1), api_3d.AIL_3D_sample_loop_count(sp));
    api_3d.AIL_set_3D_sample_loop_count(sp, 3);
    try testing.expectEqual(@as(i32, 3), api_3d.AIL_3D_sample_loop_count(sp));
    try testing.expectEqual(@as(i32, 3), s.loops_remaining.load(.acquire));
}

test "buildWavFromPcm stereo 16-bit" {
    const allocator = testing.allocator;
    // 4 bytes = 1 stereo frame at 16-bit (2 channels * 2 bytes)
    const pcm = [_]u8{ 0x00, 0x01, 0x80, 0xFF };
    const wav = try openmiles.buildWavFromPcm(allocator, &pcm, 2, 44100, 16);
    defer allocator.free(wav);

    try testing.expectEqualStrings("RIFF", wav[0..4]);
    try testing.expectEqualStrings("WAVE", wav[8..12]);

    // fmt chunk: channels
    const channels = std.mem.readInt(u16, wav[22..24], .little);
    try testing.expectEqual(@as(u16, 2), channels);

    // fmt chunk: sample rate
    const rate = std.mem.readInt(u32, wav[24..28], .little);
    try testing.expectEqual(@as(u32, 44100), rate);

    // fmt chunk: bits per sample
    const bits = std.mem.readInt(u16, wav[34..36], .little);
    try testing.expectEqual(@as(u16, 16), bits);

    // data chunk size
    const data_size = std.mem.readInt(u32, wav[40..44], .little);
    try testing.expectEqual(@as(u32, 4), data_size);
}

test "buildWavFromPcm zero-length PCM" {
    const allocator = testing.allocator;
    const pcm = [_]u8{};
    const wav = try openmiles.buildWavFromPcm(allocator, &pcm, 1, 22050, 8);
    defer allocator.free(wav);

    try testing.expectEqualStrings("RIFF", wav[0..4]);
    const data_size = std.mem.readInt(u32, wav[40..44], .little);
    try testing.expectEqual(@as(u32, 0), data_size);
    // Total WAV = 44 bytes header + 0 data
    try testing.expectEqual(@as(usize, 44), wav.len);
}

test "detectMidiSize for FORM/XMID header" {
    const data = [_]u8{
        'F', 'O', 'R', 'M',
        0x00, 0x00, 0x00, 0x10, // body = 16
    } ++ @as([16]u8, @splat(0));
    try testing.expectEqual(openmiles.MidiSize{ .sized = 24 }, openmiles.detectMidiSize(&data)); // 16 + 8
}

test "detectMidiSize unknown format is unmeasurable" {
    const data = [_]u8{ 0xDE, 0xAD, 0xBE, 0xEF, 0x00, 0x00, 0x00, 0x00 } ++ @as([8]u8, @splat(0));
    try testing.expectEqual(openmiles.MidiSize.unmeasurable, openmiles.detectMidiSize(&data));
}

test "detectMidiSize measures an image ending exactly at the sentinel" {
    // A track walk landing on the sentinel byte count measured that many
    // bytes; the flat usize this replaced compared equal to the sentinel, so
    // AIL_init_sequence refused the image as streaming. pos = 14 + 8 +
    // (sentinel - 22) = sentinel.
    const trk_len: u32 = @intCast(openmiles.streaming_sentinel_size - 22);
    var be: [4]u8 = undefined;
    std.mem.writeInt(u32, &be, trk_len, .big);
    const at_sentinel = [_]u8{
        'M',  'T',  'h',   'd',   0x00,  0x00,  0x00, 0x06,
        0x00, 0x01, 0x00,  0x01,  0x00,  0x78,  'M',  'T',
        'r',  'k',  be[0], be[1], be[2], be[3],
    } ++ @as([16]u8, @splat(0));
    try testing.expectEqual(
        openmiles.MidiSize{ .sized = openmiles.streaming_sentinel_size },
        openmiles.detectMidiSize(&at_sentinel),
    );
    try testing.expectEqual(
        openmiles.DetectedImage{ .sized = openmiles.streaming_sentinel_size },
        openmiles.detectImageClass(&at_sentinel).?,
    );
}

test "getMsCount and getUsCount are exact under a virtual clock" {
    // Virtual clock, not a real-clock poll: asserting only "> t1" passes a
    // counter that jumps by a second, wraps, or counts the wrong unit, and can
    // stall on a loaded CI machine. The virtual clock re-bases the counters,
    // so expected values are exact regardless of wall time and test order.
    openmiles.useVirtualClock(0);
    defer openmiles.useRealClock();
    try testing.expectEqual(@as(u32, 0), openmiles.getMsCount());
    try testing.expectEqual(@as(u32, 0), openmiles.getUsCount());
    try testing.expectEqual(@as(u64, 0), openmiles.getMsCount64());
    try testing.expectEqual(@as(u64, 0), openmiles.getUsCount64());

    openmiles.clock.advance(1_500_000); // 1.5 ms
    try testing.expectEqual(@as(u32, 1), openmiles.getMsCount());
    try testing.expectEqual(@as(u32, 1500), openmiles.getUsCount());
    try testing.expectEqual(@as(u64, 1), openmiles.getMsCount64());
    try testing.expectEqual(@as(u64, 1500), openmiles.getUsCount64());

    // A negative advance never moves time backwards (Clock.advance clamps
    // at 0): a rewound counter would read as a stalled run.
    openmiles.clock.advance(-1_000_000);
    try testing.expectEqual(@as(u32, 1), openmiles.getMsCount());
    try testing.expectEqual(@as(u32, 1500), openmiles.getUsCount());

    openmiles.clock.advance(250 * std.time.ns_per_ms);
    try testing.expectEqual(@as(u32, 251), openmiles.getMsCount());
    try testing.expectEqual(@as(u32, 251_500), openmiles.getUsCount());
    try testing.expectEqual(@as(u64, 251), openmiles.getMsCount64());
    try testing.expectEqual(@as(u64, 251_500), openmiles.getUsCount64());
}

test "virtual clock advance saturates at the top of the range" {
    // A step past maxInt used to wrap the clock negative (a stalled,
    // pre-epoch run); it now pins at maxInt and stays there.
    openmiles.useVirtualClock(std.math.maxInt(i64) - 500);
    defer openmiles.useRealClock();
    openmiles.clock.advance(1_000);
    try testing.expectEqual(@as(i64, std.math.maxInt(i64)), openmiles.nowNs());
    openmiles.clock.advance(1_000);
    try testing.expectEqual(@as(i64, std.math.maxInt(i64)), openmiles.nowNs());
    // 500 ns elapsed from the base at install: still zero whole units.
    try testing.expectEqual(@as(u64, 0), openmiles.getMsCount64());
    try testing.expectEqual(@as(u64, 0), openmiles.getUsCount64());
}

test "elapsed counters read zero across an opposite-end clock rebase" {
    // Base near maxInt, now near minInt: the i64 subtraction overflows, so
    // the elapsed read clamps to 0 instead of panicking (debug) or wrapping.
    openmiles.useVirtualClock(std.math.maxInt(i64));
    defer openmiles.useRealClock();
    openmiles.clock.virtual_mutex.lockUncancelable(openmiles.io);
    openmiles.clock.virtual_ns = std.math.minInt(i64) + 1_000;
    openmiles.clock.virtual_mutex.unlock(openmiles.io);
    try testing.expectEqual(@as(u64, 0), openmiles.getMsCount64());
    try testing.expectEqual(@as(u64, 0), openmiles.getUsCount64());
}

test "AIL_serve survives an opposite-end clock rebase" {
    const drv = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer drv.deinit();
    openmiles.useVirtualClock(std.math.maxInt(i64));
    defer openmiles.useRealClock();
    drv.serve_started.store(true, .release);
    drv.last_serve_ns.store(std.math.maxInt(i64), .release);
    openmiles.clock.virtual_mutex.lockUncancelable(openmiles.io);
    openmiles.clock.virtual_ns = std.math.minInt(i64) + 1_000;
    openmiles.clock.virtual_mutex.unlock(openmiles.io);
    drv.serve(); // must not panic/wrap in the i64 gap subtraction
    try testing.expectEqual(@as(i64, std.math.minInt(i64) + 1_000), drv.last_serve_ns.load(.acquire));
}

test "playback delay start survives a virtual-clock span past the i64 range" {
    // Base near minInt, now near maxInt: the elapsed span exceeds every
    // i64, so the i128 -> i64 narrowing in the engine-clock read used to
    // panic (debug) or wrap to a negative frame count (release). The
    // driver is created under the low virtual reading so its captured
    // base sits at the bottom end.
    openmiles.useVirtualClock(std.math.minInt(i64) + 1_000);
    defer openmiles.useRealClock();
    const drv = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer drv.deinit();
    const s = try openmiles.Sample.init(drv);
    defer s.deinit();
    const wav = try zeroWav(testing.allocator);
    defer testing.allocator.free(wav);
    try s.loadFromMemory(wav, true);
    api_v8.AIL_set_sample_playback_delay(s, 250);
    // Prime the captured base at the low end by starting once here.
    api_digital.AIL_start_sample(s);
    openmiles.clock.virtual_mutex.lockUncancelable(openmiles.io);
    openmiles.clock.virtual_ns = std.math.maxInt(i64);
    openmiles.clock.virtual_mutex.unlock(openmiles.io);
    // A changed delay is a new start (the setter clears is_started); a
    // repeat start while playing would be a no-op and never read the clock.
    api_v8.AIL_set_sample_playback_delay(s, 251);
    api_digital.AIL_start_sample(s); // reads the engine clock across the full span
    // Elapsed saturates at maxInt(i64) ns, so the start is the saturated
    // span at 44100 Hz plus the 251 ms delay (11069 frames). A wrapped
    // (negative) span would clamp to a small frame count and pass a
    // bare > 0; a saturating-but-wrong rate or delay would too.
    const saturated_span: u64 = std.math.maxInt(i64) * 44100 / std.time.ns_per_s;
    try testing.expectEqual(saturated_span + 251 * 44100 / 1000, s.scheduled_start_frames);
}

test "getRedistDirectory is empty when none is set" {
    // The redist directory is a process global, so "starts empty" holds only
    // while no earlier test set it. Pin what the API promises: a cleared
    // directory reads back empty.
    openmiles.setRedistDirectory("./om_redist_probe");
    openmiles.setRedistDirectory("");
    defer openmiles.setRedistDirectory("");
    try testing.expectEqual(@as(usize, 0), openmiles.getRedistDirectory().len);
}

test "setRedistDirectory and getRedistDirectory roundtrip" {
    openmiles.setRedistDirectory("./test_plugins");
    defer openmiles.setRedistDirectory("");
    try testing.expectEqualStrings("./test_plugins", openmiles.getRedistDirectory());
}

test "getRedistDirectoryCopy hands back an owned copy that outlives a rewrite" {
    // getRedistDirectory borrows the shared buffer, so a caller holding the
    // bytes across a set reads whatever the set left. The copy is taken under
    // the lock and owned by the caller; openDigitalDriver's plugin scan walks
    // it for its whole run.
    openmiles.setRedistDirectory("./om_copy_first");
    const copy = try openmiles.getRedistDirectoryCopy(testing.allocator);
    defer testing.allocator.free(copy);
    openmiles.setRedistDirectory("./om_copy_second");
    try testing.expectEqualStrings("./om_copy_first", copy);
    // The borrowed read follows the rewrite, so a caller holding the path must
    // use the copy.
    try testing.expectEqualStrings("./om_copy_second", openmiles.getRedistDirectory());

    openmiles.setRedistDirectory("");
    const empty = try openmiles.getRedistDirectoryCopy(testing.allocator);
    defer testing.allocator.free(empty);
    try testing.expectEqual(@as(usize, 0), empty.len);
    openmiles.setRedistDirectory("");
}

test "AIL_set_redist_directory returns the stored directory pointer (SDK char*)" {
    defer openmiles.setRedistDirectory("");
    const ret = api_digital.AIL_set_redist_directory("/opt/miles");
    try testing.expectEqualStrings("/opt/miles", std.mem.span(ret));
    // AIL_MIDI_handle_release returns S32 (1 = released).
    const mh = @import("api/midi.zig");
    var scratch: u8 = 0;
    try testing.expectEqual(@as(i32, 1), mh.AIL_MIDI_handle_release(@ptrCast(&scratch)));
}

test "setRedistDirectory refuses a path longer than MAX_PATH" {
    // A long path is refused, not cut. A byte prefix of it is usually a real
    // directory (a parent of the intended one), and the stored value is the
    // directory .asi/.m3d/.flt images are loaded and executed from, so cutting
    // would move the plugin search somewhere the caller never named. The
    // previous directory survives the refusal. The bound is MAX_PATH, which
    // Windows states in UTF-16 units, so the path below is over it in bytes and
    // the buffer holds the byte form of that many units.
    openmiles.setRedistDirectory("./test_plugins");
    defer openmiles.setRedistDirectory("");
    const long_path = "/" ++ @as([800]u8, @splat('a'));
    openmiles.setRedistDirectory(long_path);
    try testing.expectEqualStrings("./test_plugins", openmiles.getRedistDirectory());
    openmiles.setRedistDirectory("");
    openmiles.setRedistDirectory(long_path);
    try testing.expectEqual(@as(usize, 0), openmiles.getRedistDirectory().len);
}

test "setRedistDirectory counts astral characters as surrogate pairs" {
    // MAX_PATH is 260 UTF-16 units. An astral character (U+1F600) is
    // 4 UTF-8 bytes but 2 units, so 130 of them fill the limit exactly
    // (no room for the terminator) and refuse, where a byte-derived
    // count would refuse far earlier and a codepoint count later.
    defer openmiles.setRedistDirectory("");
    openmiles.setRedistDirectory("./test_plugins");
    var path_buf: [600]u8 = undefined;
    var n: usize = 0;
    for (0..130) |_| {
        @memcpy(path_buf[n..][0..4], "\u{1F600}");
        n += 4;
    }
    const full = path_buf[0..n];
    openmiles.setRedistDirectory(full);
    try testing.expectEqualStrings("./test_plugins", openmiles.getRedistDirectory());
    // One fewer astral character (258 units) fits.
    openmiles.setRedistDirectory(full[0 .. n - 4]);
    try testing.expectEqualStrings(full[0 .. n - 4], openmiles.getRedistDirectory());
}

test "a WAV declaring a 4 GiB RIFF body is inspected, not trapped" {
    // The RIFF body size is a file-controlled u32. On the 32-bit target
    // (mss32.dll) usize is u32, so an unchecked `body + 8` is a checked
    // overflow and a 12-byte file traps the host process. The header walk must
    // clamp to the known length instead, which leaves no data chunk here.
    var hdr = [_]u8{ 'R', 'I', 'F', 'F', 0xFF, 0xFF, 0xFF, 0xFF, 'W', 'A', 'V', 'E' };
    var info: openmiles.AILSOUNDINFO = undefined;
    try testing.expectEqual(@as(i32, 0), openmiles.wavInfoBounded(&hdr, hdr.len, &info));
    // With a data chunk inside the declared body, the parse still succeeds and
    // reports only the bytes present.
    const full = [_]u8{
        'R', 'I', 'F', 'F', 0xFF, 0xFF, 0xFF, 0xFF, 'W', 'A', 'V', 'E', //
        'f', 'm', 't', ' ', 16, 0, 0, 0, //
        1, 0, 1, 0, 0x44, 0xAC, 0, 0, //
        0x88, 0x58, 0x01, 0,   2, 0, 16, 0, //
        'd',  'a',  't',  'a', 4, 0, 0,  0,
        1,    2,    3,    4,
    };
    try testing.expectEqual(@as(i32, 1), openmiles.wavInfoBounded(&full, full.len, &info));
    try testing.expectEqual(@as(u32, 4), info.data_len);
}

test "AIL_WAV_info walks past a zero-size chunk to reach data" {
    // A zero-size unknown chunk advances the cursor by its 8-byte header
    // alone; the walk must not treat that as a stall and stop before `data`.
    const wav = [_]u8{
        'R', 'I', 'F', 'F', 0xFF, 0xFF, 0xFF, 0xFF, 'W', 'A', 'V', 'E', //
        'J', 'U', 'N', 'K', 0, 0, 0, 0, //
        'f', 'm', 't', ' ', 16, 0, 0, 0, //
        1, 0, 1, 0, 0x44, 0xAC, 0, 0, //
        0x88, 0x58, 0x01, 0,   2, 0, 16, 0, //
        'd',  'a',  't',  'a', 4, 0, 0,  0,
        1,    2,    3,    4,
    };
    var info: openmiles.AILSOUNDINFO = undefined;
    try testing.expectEqual(@as(i32, 1), openmiles.wavInfoBounded(&wav, wav.len, &info));
    try testing.expectEqual(@as(u32, 4), info.data_len);
    try testing.expectEqual(@as(u32, 44100), info.rate);
}

test "wavSourceFormat finds fmt after a zero-size chunk" {
    // Same walk contract as wavInfoBounded: a zero-size chunk before `fmt `
    // advances by its header alone; stopping there reports no source
    // format, so AIL_sample_granularity falls back instead of the file's
    // bytes-per-frame (stereo 16-bit = 4).
    const drv = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer drv.deinit();
    const s = try openmiles.Sample.init(drv);
    defer s.deinit();
    const pcm: [128]u8 align(2) = @splat(0);
    const wav_st = try openmiles.buildWavFromPcm(testing.allocator, &pcm, 2, 44100, 16);
    defer testing.allocator.free(wav_st);
    // Insert a zero-size JUNK chunk after the RIFF/WAVE header (offset 12),
    // shifting fmt/data right by its 8-byte header; fix the RIFF body size.
    var buf: [512]u8 = undefined;
    @memcpy(buf[0..12], wav_st[0..12]);
    @memcpy(buf[12..20], "JUNK\x00\x00\x00\x00");
    @memcpy(buf[20 .. 20 + (wav_st.len - 12)], wav_st[12..]);
    const total = 20 + (wav_st.len - 12);
    const body: u32 = @intCast(total - 8);
    std.mem.writeInt(u32, buf[4..8][0..4], body, .little);
    try s.loadFromMemory(buf[0..total], false);
    // Assert src_bpf directly: AIL_sample_granularity falls back to the
    // decoded frame size (also 4 for stereo-16), which would mask a walk
    // that stopped at the zero-size chunk.
    try testing.expectEqual(@as(u32, 4), s.src_bpf);
    try testing.expectEqual(@as(u32, 4), api_digital.AIL_sample_granularity(s));
}

test "mssVolumeToGain boundary values" {
    try testing.expectEqual(@as(f32, 0.0), openmiles.mssVolumeToGain(0));
    try testing.expectEqual(@as(f32, 0.0), openmiles.mssVolumeToGain(-5));
    try testing.expectEqual(@as(f32, 1.0), openmiles.mssVolumeToGain(127));
    try testing.expectEqual(@as(f32, 1.0), openmiles.mssVolumeToGain(200));

    // The 0..127 -> gain table is the SDK's volume_pan curve gain=(v/127)^(10/6)
    // (wavefile.cpp AIL_API_set_sample_volume_pan), not the v^3 it replaced.
    // Three interior points catch a regression to v^3 (0.016/0.128/0.43 here),
    // which the 0.30..0.33 mid band alone misses.
    // Before 6.5 the table is linear, as Miles 6.0i measures.
    if (openmiles.mss_version < 65) {
        inline for (.{ .{ 32, 32.0 / 127.0 }, .{ 64, 64.0 / 127.0 }, .{ 96, 96.0 / 127.0 } }) |c| {
            try testing.expect(@abs(openmiles.mssVolumeToGain(c[0]) - c[1]) < 0.001);
        }
    } else {
        inline for (.{ .{ 32, 0.1005 }, .{ 64, 0.3191 }, .{ 96, 0.6273 } }) |c| {
            try testing.expect(@abs(openmiles.mssVolumeToGain(c[0]) - c[1]) < 0.001);
        }
    }
}

test "gainToMssVolume boundary values" {
    try testing.expectEqual(@as(i32, 0), openmiles.gainToMssVolume(0.0));
    try testing.expectEqual(@as(i32, 0), openmiles.gainToMssVolume(-1.0));
    try testing.expectEqual(@as(i32, 127), openmiles.gainToMssVolume(1.0));
    try testing.expectEqual(@as(i32, 127), openmiles.gainToMssVolume(2.0));
    // A gain below the table's first entry is nearer to 0 than to 1.
    try testing.expectEqual(@as(i32, 0), openmiles.gainToMssVolume(1e-6));
    try testing.expectEqual(@as(i32, 1), openmiles.gainToMssVolume(openmiles.mssVolumeToGain(1) * 0.9));
    // Non-finite inputs have pinned outcomes, not whatever the binary
    // search converges on: NaN is silent (0, the documented guard --
    // without it the search walks to 127, full volume from a NaN save
    // level), +Inf saturates to 127, -Inf to 0. A NaN/inf volume arriving
    // from a save game or a float attribute is the valid-to-invalid
    // transition these pin.
    try testing.expectEqual(@as(i32, 0), openmiles.gainToMssVolume(std.math.nan(f32)));
    try testing.expectEqual(@as(i32, 127), openmiles.gainToMssVolume(std.math.inf(f32)));
    try testing.expectEqual(@as(i32, 0), openmiles.gainToMssVolume(-std.math.inf(f32)));
}

test "clampUnit maps non-finite to 0, clampUnitOr maps NaN to its fallback" {
    // The documented contract in mss_math.zig: std.math.clamp maps NaN to
    // hi, so without the isFinite guard a NaN volume/pan becomes 1.0 (full
    // volume / hard right) instead of silence/centre. Pin finite clamping
    // and every non-finite spelling for both spellings so dropping either
    // guard fails here, where the indirect volume/pan tests would not
    // notice (they never pass NaN).
    const nan = std.math.nan(f32);
    const inf = std.math.inf(f32);
    try testing.expectEqual(@as(f32, 0.0), openmiles.clampUnit(nan));
    try testing.expectEqual(@as(f32, 0.0), openmiles.clampUnit(inf));
    try testing.expectEqual(@as(f32, 0.0), openmiles.clampUnit(-inf));
    try testing.expectEqual(@as(f32, 0.0), openmiles.clampUnit(-0.5));
    try testing.expectEqual(@as(f32, 0.25), openmiles.clampUnit(0.25));
    try testing.expectEqual(@as(f32, 1.0), openmiles.clampUnit(1.5));
    try testing.expectEqual(@as(f32, 0.0), openmiles.clampUnit(0.0));
    try testing.expectEqual(@as(f32, 1.0), openmiles.clampUnit(1.0));
    // clampUnitOr: NaN takes the caller's fallback (0 volume, 0.5 pan);
    // infinities clamp to the nearer bound, never the fallback.
    try testing.expectEqual(@as(f32, 0.0), openmiles.clampUnitOr(nan, 0.0));
    try testing.expectEqual(@as(f32, 0.5), openmiles.clampUnitOr(nan, 0.5));
    try testing.expectEqual(@as(f32, 1.0), openmiles.clampUnitOr(inf, 0.0));
    try testing.expectEqual(@as(f32, 1.0), openmiles.clampUnitOr(inf, 0.5));
    try testing.expectEqual(@as(f32, 0.0), openmiles.clampUnitOr(-inf, 0.5));
    try testing.expectEqual(@as(f32, 0.0), openmiles.clampUnitOr(-0.5, 0.5));
    try testing.expectEqual(@as(f32, 0.75), openmiles.clampUnitOr(0.75, 0.5));
    try testing.expectEqual(@as(f32, 1.0), openmiles.clampUnitOr(2.0, 0.5));
}

test "userDataIndex clamps slot indices at both ends of the array" {
    // Every AIL_/RIB_*_user_data entry point indexes an 8-slot array with
    // this clamp; an unclamped negative or >=8 index is an out-of-bounds
    // write into the neighbouring slot/field. Pin both ends and the
    // extremes of the i32 range the C ABI can deliver.
    try testing.expectEqual(@as(usize, 0), openmiles.userDataIndex(0));
    try testing.expectEqual(@as(usize, 7), openmiles.userDataIndex(7));
    try testing.expectEqual(@as(usize, 3), openmiles.userDataIndex(3));
    try testing.expectEqual(@as(usize, 0), openmiles.userDataIndex(-1));
    try testing.expectEqual(@as(usize, 0), openmiles.userDataIndex(-100));
    try testing.expectEqual(@as(usize, 0), openmiles.userDataIndex(std.math.minInt(i32)));
    try testing.expectEqual(@as(usize, 7), openmiles.userDataIndex(8));
    try testing.expectEqual(@as(usize, 7), openmiles.userDataIndex(100));
    try testing.expectEqual(@as(usize, 7), openmiles.userDataIndex(std.math.maxInt(i32)));
    try testing.expectEqual(@as(usize, 8), openmiles.user_data_slots);
}

test "v6Scale128 scales 0..127 onto 0..128 and clamps outside it" {
    // Miles 6.0/6.1 integer volumes: v*128/127 truncated, clamped to the
    // 0..127 input range. 127 maps to 128 (<< 7 level math runs over 128);
    // 64 maps to 64 (64*128/127 = 64.5 truncated), not 65 -- a rounding
    // change here shifts every 6.x sample level by up to 1/128 and the
    // documented silent case (master 88, sample 1) with it.
    try testing.expectEqual(@as(i32, 0), openmiles.v6Scale128(0));
    try testing.expectEqual(@as(i32, 128), openmiles.v6Scale128(127));
    try testing.expectEqual(@as(i32, 64), openmiles.v6Scale128(64));
    try testing.expectEqual(@as(i32, 1), openmiles.v6Scale128(1));
    try testing.expectEqual(@as(i32, 2), openmiles.v6Scale128(2));
    try testing.expectEqual(@as(i32, 0), openmiles.v6Scale128(-1));
    try testing.expectEqual(@as(i32, 0), openmiles.v6Scale128(-100));
    try testing.expectEqual(@as(i32, 128), openmiles.v6Scale128(128));
    try testing.expectEqual(@as(i32, 128), openmiles.v6Scale128(10000));
}

test "mssVolumeToGain and gainToMssVolume roundtrip" {
    const test_values = [_]i32{ 0, 1, 32, 64, 100, 126, 127 };
    for (test_values) |v| {
        const gain = openmiles.mssVolumeToGain(v);
        const back = openmiles.gainToMssVolume(gain);
        try testing.expectEqual(v, back);
    }
}

test "lockChannel and releaseChannel" {
    const allocator = testing.allocator;
    const driver = try openmiles.MidiDriver.init(allocator);
    defer driver.deinit();

    for (&openmiles.locked_channels.*) |*slot| slot.* = null;

    const seq = try openmiles.Sequence.init(driver);
    defer seq.deinit();

    const ch = openmiles.lockChannel(seq);
    // Exact, not in-range: every slot was cleared above, so first-free
    // allocation returns channel 0 (skipping 9); an in-range assert also
    // passes a scan starting at the wrong slot.
    try testing.expectEqual(@as(i32, 0), ch);
    try testing.expect(ch != 9);
    // A repeat lock (retry/double init) returns the held channel and
    // allocates no second slot; otherwise one owner could claim all 15
    // lockable channels and every later lock would answer -1.
    try testing.expectEqual(ch, openmiles.lockChannel(seq));
    // Exactly one slot is held after the repeat lock.
    var held_count: usize = 0;
    for (openmiles.locked_channels.*) |slot| {
        if (slot != null) held_count += 1;
    }
    try testing.expectEqual(@as(usize, 1), held_count);

    openmiles.releaseChannel(seq, ch);
    try testing.expectEqual(@as(?*anyopaque, null), openmiles.locked_channels[@intCast(ch)]);
}

test "lockChannel skips percussion channel 9" {
    const allocator = testing.allocator;
    const driver = try openmiles.MidiDriver.init(allocator);
    defer driver.deinit();

    // Clear channel locks leaked by prior tests.
    for (&openmiles.locked_channels.*) |*slot| slot.* = null;

    var seqs: [15]*openmiles.Sequence = undefined;
    var channels: [15]i32 = undefined;
    var count: usize = 0;
    defer {
        for (0..count) |i| {
            openmiles.releaseChannel(seqs[i], channels[i]);
            seqs[i].deinit();
        }
    }

    for (0..15) |_| {
        const seq = try openmiles.Sequence.init(driver);
        const ch = openmiles.lockChannel(seq);
        if (ch < 0) {
            seq.deinit();
            break;
        }
        try testing.expect(ch != 9);
        seqs[count] = seq;
        channels[count] = ch;
        count += 1;
    }

    // All 15 non-percussion channels (0-8, 10-15) must be locked
    try testing.expectEqual(@as(usize, 15), count);

    // 16th lock attempt must fail (all channels taken)
    const extra_seq = try openmiles.Sequence.init(driver);
    defer extra_seq.deinit();
    try testing.expectEqual(@as(i32, -1), openmiles.lockChannel(extra_seq));
}

test "closing a MIDI driver releases the channels it locked" {
    const allocator = testing.allocator;
    for (&openmiles.locked_channels.*) |*slot| slot.* = null;
    defer {
        for (&openmiles.locked_channels.*) |*slot| slot.* = null;
    }

    const first = try openmiles.MidiDriver.init(allocator);
    // One owner holds at most one lockable channel: the repeat-lock guard
    // returns the held channel, so this loop would never terminate counting
    // distinct claims. Claim once, then fill the table from other owners.
    const first_ch = openmiles.lockChannel(@ptrCast(first));
    // Table cleared above, so the first lock is exactly channel 0: `>= 0`
    // passed a scan that claimed slot 9 or any later slot first.
    try testing.expectEqual(@as(i32, 0), first_ch);
    try testing.expectEqual(first_ch, openmiles.lockChannel(@ptrCast(first)));
    var filler: [14]*openmiles.MidiDriver = undefined;
    var filled: usize = 0;
    defer {
        for (filler[0..filled]) |d| d.deinit();
    }
    while (filled < filler.len) : (filled += 1) {
        filler[filled] = try openmiles.MidiDriver.init(allocator);
        const c = openmiles.lockChannel(@ptrCast(filler[filled]));
        // Sequential scan from the cleared table: filler i takes channel
        // i+1 (slot 9 is percussion, skipped, so i>=8 lands on i+2).
        const want: i32 = if (filled < 8) @intCast(filled + 1) else @intCast(filled + 2);
        try testing.expectEqual(want, c);
    }
    // Exhausted table: a new owner gets -1, but the holder's repeat lock
    // still answers its own channel instead of -1.
    try testing.expectEqual(first_ch, openmiles.lockChannel(@ptrCast(first)));
    first.deinit();
    for (filler[0..filled]) |d| d.deinit();
    filled = 0;

    // Every slot the dead driver held is free again; otherwise each open/close
    // cycle leaks lockable channels and AIL_lock_channel answers -1 for the
    // rest of the run.
    for (openmiles.locked_channels.*) |slot| {
        try testing.expectEqual(@as(?*anyopaque, null), slot);
    }
    const second = try openmiles.MidiDriver.init(allocator);
    defer second.deinit();
    try testing.expectEqual(@as(i32, 0), openmiles.lockChannel(@ptrCast(second)));
}

test "freeing a sequence releases the channels it locked" {
    const allocator = testing.allocator;
    const driver = try openmiles.MidiDriver.init(allocator);
    defer driver.deinit();
    for (&openmiles.locked_channels.*) |*slot| slot.* = null;

    const seq = try openmiles.Sequence.init(driver);
    const ch = openmiles.lockChannel(@ptrCast(seq));
    // Cleared above, so the first lock is exactly channel 0 (see the
    // lockChannel test); `ch >= 0` also passed a wrong-slot scan and indexed
    // the table below with the unchecked value.
    try testing.expectEqual(@as(i32, 0), ch);
    seq.deinit();
    try testing.expectEqual(@as(?*anyopaque, null), openmiles.locked_channels[@intCast(ch)]);
}

test "preference defaults match MSS spec at version-correct indices" {
    // The preference *numbers* are ABI: a game passes the mss.h constant for its
    // target version. MSS 9.0 renumbered the table (verified by disassembling
    // init_preferences), so the defaults must land at the version-correct slots.
    const get = openmiles.getPreference;
    if (openmiles.mss_version >= 90) {
        // 9.x numbering (include/mss.h) + 9.x DEFAULT_* values.
        try testing.expectEqual(@as(i32, 1), get(0)); // AIL_MM_PERIOD (DEFAULT_AMP=1)
        try testing.expectEqual(@as(i32, 16), get(1)); // AIL_TIMERS
        try testing.expectEqual(@as(i32, 64), get(3)); // DIG_MIXER_CHANNELS
        try testing.expectEqual(@as(i32, 131), get(5)); // DIG_RESAMPLING_TOLERANCE
        try testing.expectEqual(@as(i32, 49152), get(18)); // DIG_OUTPUT_BUFFER_SIZE
        try testing.expectEqual(@as(i32, 120), get(22)); // MDI_SERVICE_RATE
        try testing.expectEqual(@as(i32, 127), get(23)); // MDI_DEFAULT_VOLUME
        try testing.expectEqual(@as(i32, 2), get(26)); // MDI_DEFAULT_BEND_RANGE
        // A slot the 3.x..8.x layout numbered differently must not keep that
        // layout's default, so a half-migrated table fails. Each row is the old
        // index and the value the old layout stored there.
        const old_layout = [_]struct { number: u32, old_default: i32 }{
            .{ .number = @backingInt(openmiles.Pref.DIG_MIXER_CHANNELS), .old_default = 64 },
            .{ .number = @backingInt(openmiles.Pref.MDI_SERVICE_RATE), .old_default = 120 },
            .{ .number = @backingInt(openmiles.Pref.MDI_SEQUENCES), .old_default = 8 },
            .{ .number = @backingInt(openmiles.Pref.MDI_DEFAULT_VOLUME), .old_default = 127 },
            .{ .number = @backingInt(openmiles.Pref.DIG_OUTPUT_BUFFER_SIZE), .old_default = 49152 },
            .{ .number = @backingInt(openmiles.Pref.AIL_MM_PERIOD), .old_default = 5 },
        };
        for (old_layout) |row| {
            testing.expect(get(row.number) != row.old_default) catch |err| {
                std.debug.print("preference {d} still reads the 3.x..8.x default {d}\n", .{ row.number, row.old_default });
                return err;
            };
        }
    } else {
        // 3.x..8.x numbering (Pref enum) + that era's DEFAULT_* values.
        const P = openmiles.Pref;
        try testing.expectEqual(@as(i32, 131), get(@backingInt(P.DIG_RESAMPLING_TOLERANCE)));
        try testing.expectEqual(@as(i32, 64), get(@backingInt(P.DIG_MIXER_CHANNELS)));
        try testing.expectEqual(@as(i32, 127), get(@backingInt(P.DIG_DEFAULT_VOLUME)));
        try testing.expectEqual(@as(i32, 120), get(@backingInt(P.MDI_SERVICE_RATE)));
        try testing.expectEqual(@as(i32, 8), get(@backingInt(P.MDI_SEQUENCES)));
        try testing.expectEqual(@as(i32, 127), get(@backingInt(P.MDI_DEFAULT_VOLUME)));
        try testing.expectEqual(@as(i32, 5), get(@backingInt(P.AIL_MM_PERIOD)));
    }
}

test "detectMidiSize MThd with multiple tracks" {
    const midi = [_]u8{
        'M', 'T', 'h', 'd', 0x00, 0x00, 0x00, 0x06,
        0x00, 0x01, 0x00, 0x02, 0x00, 0x78, // format 1, 2 tracks
        'M',  'T',  'r',  'k',  0x00, 0x00,
        0x00, 0x04,
        0x00, 0xFF, 0x2F, 0x00, // track 1: 4 bytes
        'M',  'T',  'r',  'k',
        0x00, 0x00, 0x00, 0x04,
        0x00, 0xFF, 0x2F, 0x00, // track 2: 4 bytes
    };
    // 14 (header) + 8+4 (track 1) + 8+4 (track 2) = 38
    try testing.expectEqual(openmiles.MidiSize{ .sized = 38 }, openmiles.detectMidiSize(&midi));
}

test "setFileError truncates long messages" {
    const long_msg = @as([300]u8, @splat('B'));
    openmiles.setFileError(&long_msg);
    defer openmiles.clearFileError();
    const stored = std.mem.sliceTo(openmiles.last_file_error_buf, 0);
    try testing.expectEqual(@as(usize, 255), stored.len);
}

test "error and path buffers cut on a character boundary" {
    // These buffers' messages name files the library did not author, and a
    // non-ASCII game directory is ordinary. The 255-byte cut lands inside a
    // character of a long one, so the stored text drops that character whole:
    // a leftover lead byte is a broken sequence to a UTF-8 reader.
    openmiles.setLastError("cannot open \u{1F600}" ++ @as([300]u8, @splat('x')));
    defer openmiles.clearLastError();
    try testing.expect(std.unicode.utf8ValidateSlice(std.mem.sliceTo(openmiles.last_error_buf, 0)));

    openmiles.setFileError("cannot read \u{00e9}" ++ @as([300]u8, @splat('y')));
    defer openmiles.clearFileError();
    try testing.expect(std.unicode.utf8ValidateSlice(std.mem.sliceTo(openmiles.last_file_error_buf, 0)));

    // The redist bound is MAX_PATH in UTF-16 units, so 200 CJK characters (200
    // units, 600 UTF-8 bytes) are inside it though far past a byte reading of
    // the limit. Refusing it dropped every plugin with a report nothing reads.
    const cjk = "/" ++ comptimeRepeat("\u{00e9}", 199);
    openmiles.setRedistDirectory(cjk);
    defer openmiles.setRedistDirectory("");
    try testing.expectEqualStrings(cjk, openmiles.getRedistDirectory());

    // Past MAX_PATH units a path is refused, not cut, so the previous
    // directory stands: 300 ASCII characters (300 units, 300 bytes) are over
    // it while the 600-byte CJK path above is not. The two error buffers
    // above are the ones that cut, and each drops a partial character whole.
    openmiles.setRedistDirectory("/" ++ @as([299]u8, @splat('a')));
    try testing.expectEqualStrings(cjk, openmiles.getRedistDirectory());
    openmiles.setRedistDirectory("/games/" ++ comptimeRepeat("\u{1F600}", 200));
    try testing.expectEqualStrings(cjk, openmiles.getRedistDirectory());
    openmiles.setRedistDirectory("");
    try testing.expectEqual(@as(usize, 0), openmiles.getRedistDirectory().len);
}

fn comptimeRepeat(comptime s: []const u8, comptime n: usize) [s.len * n]u8 {
    var out: [s.len * n]u8 = undefined;
    for (0..n) |i| {
        @memcpy(out[i * s.len ..][0..s.len], s);
    }
    return out;
}

test "xmidiToSmf returns error on invalid data" {
    const allocator = testing.allocator;
    const too_short = [_]u8{ 0xDE, 0xAD, 0xBE, 0xEF };
    try testing.expectError(error.TooShort, openmiles.xmidiToSmf(allocator, &too_short, 0));

    // Valid FORM but not XDIR
    const not_xdir = [_]u8{
        'F', 'O', 'R', 'M', 0x00, 0x00, 0x00, 0x04,
        'X', 'M', 'I', 'D',
    };
    try testing.expectError(error.NotXdir, openmiles.xmidiToSmf(allocator, &not_xdir, 0));
}

test "Sample3D setMinMaxDistance" {
    const allocator = testing.allocator;
    const driver = try openmiles.DigitalDriver.init(allocator, 44100, 16, 2);
    defer driver.deinit();

    const s = try openmiles.Sample3D.init(driver);
    defer s.deinit();

    s.setMinMaxDistance(5.0, 200.0);
    try testing.expectEqual(@as(f32, 5.0), s.min_distance);
    try testing.expectEqual(@as(f32, 200.0), s.max_distance);

    // SDK swaps when min > max so the stored pair is always ordered.
    s.setMinMaxDistance(300.0, 10.0);
    try testing.expectEqual(@as(f32, 10.0), s.min_distance);
    try testing.expectEqual(@as(f32, 300.0), s.max_distance);
}

test "Sample3D setVolume uses cubic curve" {
    const allocator = testing.allocator;
    const driver = try openmiles.DigitalDriver.init(allocator, 44100, 16, 2);
    defer driver.deinit();

    const s = try openmiles.Sample3D.init(driver);
    defer s.deinit();

    s.setVolume(127);
    try testing.expectEqual(@as(f32, 1.0), s.volume);
    try testing.expectEqual(@as(i32, 127), s.original_volume);

    s.setVolume(0);
    try testing.expectEqual(@as(f32, 0.0), s.volume);
    try testing.expectEqual(@as(i32, 0), s.original_volume);

    // Endpoints pass under any monotonic curve (linear, cubic, ^(10/6) all
    // give 0 at 0 and 1 at 127). Interior points pinned to the SDK table fail
    // a regression to linear (64/127=0.504) or cubic (0.016/0.128/0.430 at
    // 32/64/96); ^(10/6) gives the constants below. mssVolumeToGain is pinned
    // byte-for-byte elsewhere; this asserts Sample3D.setVolume routes through
    // that table (and clamps original_volume for the 0..127 getter).
    if (openmiles.mss_version < 65) {
        inline for (.{ .{ 32, 32.0 / 127.0 }, .{ 64, 64.0 / 127.0 }, .{ 96, 96.0 / 127.0 } }) |c| {
            s.setVolume(c[0]);
            try testing.expectApproxEqAbs(@as(f32, c[1]), s.volume, 0.001);
            try testing.expectEqual(@as(i32, c[0]), s.original_volume);
        }
    } else {
        inline for (.{ .{ 32, 0.1005 }, .{ 64, 0.3191 }, .{ 96, 0.6273 } }) |c| {
            s.setVolume(c[0]);
            try testing.expectApproxEqAbs(@as(f32, c[1]), s.volume, 0.001);
            try testing.expectEqual(@as(i32, c[0]), s.original_volume);
        }
    }

    // Out-of-range input clamps in both stored fields: gain saturates via
    // mssVolumeToGain, original_volume via clamp(0..127) for the getter.
    s.setVolume(200);
    try testing.expectEqual(@as(f32, 1.0), s.volume);
    try testing.expectEqual(@as(i32, 127), s.original_volume);
    s.setVolume(-5);
    try testing.expectEqual(@as(f32, 0.0), s.volume);
    try testing.expectEqual(@as(i32, 0), s.original_volume);
}

test "Sample3D setPosition updates coordinates" {
    const allocator = testing.allocator;
    const driver = try openmiles.DigitalDriver.init(allocator, 44100, 16, 2);
    defer driver.deinit();

    const s = try openmiles.Sample3D.init(driver);
    defer s.deinit();

    s.setPosition(1.0, 2.0, 3.0);
    try testing.expectEqual(@as(f32, 1.0), s.pos_x);
    try testing.expectEqual(@as(f32, 2.0), s.pos_y);
    try testing.expectEqual(@as(f32, 3.0), s.pos_z);
}

test "Sample3D initial status is done (SMP_DONE), not stopped" {
    const allocator = testing.allocator;
    const driver = try openmiles.DigitalDriver.init(allocator, 44100, 16, 2);
    defer driver.deinit();

    const s = try openmiles.Sample3D.init(driver);
    defer s.deinit();

    try testing.expectEqual(openmiles.SampleStatus.done, s.status());
}

test "Sequence setChannelMap and getPhysicalChannel" {
    const allocator = testing.allocator;
    const driver = try openmiles.MidiDriver.init(allocator);
    defer driver.deinit();

    const seq = try openmiles.Sequence.init(driver);
    defer seq.deinit();

    // Default: identity mapping
    try testing.expectEqual(@as(i32, 5), seq.getPhysicalChannel(5));

    seq.setChannelMap(5, 10);
    try testing.expectEqual(@as(i32, 10), seq.getPhysicalChannel(5));

    // Clamping: out-of-range logical/physical
    seq.setChannelMap(-1, 20);
    try testing.expectEqual(@as(i32, 15), seq.getPhysicalChannel(-1));
}

test "DigitalDriver getActiveSampleCount" {
    const allocator = testing.allocator;
    const driver = try openmiles.DigitalDriver.init(allocator, 44100, 16, 2);
    defer driver.deinit();

    try testing.expectEqual(@as(u32, 0), driver.getActiveSampleCount(std.math.maxInt(u32)));

    const s1 = try openmiles.Sample.init(driver);
    defer s1.deinit();
    const s2 = try openmiles.Sample.init(driver);
    defer s2.deinit();
    // Uninitialized samples are stopped, not playing
    try testing.expectEqual(@as(u32, 0), driver.getActiveSampleCount(std.math.maxInt(u32)));

    // AIL_digital_CPU_percent scales by this counter, so playing a sample must
    // raise it and stopping it must lower it; zero cases alone pass a loop
    // that counts nothing.
    const wav = try zeroWav(allocator);
    defer allocator.free(wav);
    try s1.loadFromMemory(wav, true);
    try s2.loadFromMemory(wav, true);
    s1.start();
    try testing.expectEqual(openmiles.SampleStatus.playing, s1.status());
    try testing.expectEqual(@as(u32, 1), driver.getActiveSampleCount(std.math.maxInt(u32)));
    s2.start();
    try testing.expectEqual(@as(u32, 2), driver.getActiveSampleCount(std.math.maxInt(u32)));
    s1.stop();
    try testing.expectEqual(@as(u32, 1), driver.getActiveSampleCount(std.math.maxInt(u32)));
    s2.end(); // done, not stopped: still not playing
    try testing.expectEqual(@as(u32, 0), driver.getActiveSampleCount(std.math.maxInt(u32)));
}

test "releaseChannel ignores out-of-range channel" {
    const allocator = testing.allocator;
    const driver = try openmiles.MidiDriver.init(allocator);
    defer driver.deinit();

    const seq = try openmiles.Sequence.init(driver);
    defer seq.deinit();

    // Lock one channel so a buggy out-of-range release has visible state to
    // corrupt: it must neither clear the valid slot nor touch any other slot.
    for (&openmiles.locked_channels.*) |*slot| slot.* = null;
    const ch = openmiles.lockChannel(seq);
    try testing.expectEqual(@as(i32, 0), ch); // cleared above: first free slot

    openmiles.releaseChannel(seq, -1);
    openmiles.releaseChannel(seq, 16);
    openmiles.releaseChannel(seq, 100);

    for (&openmiles.locked_channels.*, 0..) |*slot, i| {
        if (i == @as(usize, @intCast(ch))) {
            try testing.expectEqual(@as(?*anyopaque, @ptrCast(seq)), slot.*);
        } else {
            try testing.expectEqual(@as(?*anyopaque, null), slot.*);
        }
    }

    // The in-range release still works afterwards.
    openmiles.releaseChannel(seq, ch);
    try testing.expectEqual(@as(?*anyopaque, null), openmiles.locked_channels[@intCast(ch)]);
}

test "Sample setLoopCount" {
    const allocator = testing.allocator;
    const driver = try openmiles.DigitalDriver.init(allocator, 44100, 16, 2);
    defer driver.deinit();

    const sample = try openmiles.Sample.init(driver);
    defer sample.deinit();

    try testing.expectEqual(@as(i32, 1), sample.loop_count);

    sample.setLoopCount(0);
    try testing.expectEqual(@as(i32, 0), sample.loop_count);

    sample.setLoopCount(5);
    try testing.expectEqual(@as(i32, 5), sample.loop_count);
}

test "Sample setPlaybackRate" {
    const allocator = testing.allocator;
    const driver = try openmiles.DigitalDriver.init(allocator, 44100, 16, 2);
    defer driver.deinit();

    const sample = try openmiles.Sample.init(driver);
    defer sample.deinit();

    sample.setPlaybackRate(22050);
    try testing.expectEqual(@as(?i32, 22050), sample.target_rate);
}

test "Sequence startTempoFade instant" {
    const allocator = testing.allocator;
    const driver = try openmiles.MidiDriver.init(allocator);
    defer driver.deinit();

    const seq = try openmiles.Sequence.init(driver);
    defer seq.deinit();

    // Instant change (duration <= 0)
    seq.startTempoFade(240, 0);
    try testing.expectEqual(@as(i32, 240), seq.user_bpm);
    try testing.expect(!seq.tempo_fade_active);
}

test "Sequence startTempoFade gradual" {
    const allocator = testing.allocator;
    const driver = try openmiles.MidiDriver.init(allocator);
    defer driver.deinit();

    const seq = try openmiles.Sequence.init(driver);
    defer seq.deinit();

    seq.startTempoFade(240, 1000);
    try testing.expectEqual(@as(i32, 240), seq.user_bpm);
    try testing.expect(seq.tempo_fade_active);
    try testing.expectEqual(@as(f64, 1000.0), seq.tempo_fade_duration_ms);
}

test "Sequence repeated startTempoFade does not rebase the fade" {
    const allocator = testing.allocator;
    const driver = try openmiles.MidiDriver.init(allocator);
    defer driver.deinit();

    const seq = try openmiles.Sequence.init(driver);
    defer seq.deinit();

    seq.startTempoFade(240, 1000);
    // Halfway through, a duplicate delivery of the same request (retry,
    // double-click, replayed call) must leave the fade it already runs
    // untouched: rebasing from the current ratio with elapsed reset would
    // stretch the transition past its requested duration.
    seq.tempo_fade_elapsed_ms = 500;
    seq.tempo_ratio = 1.5;
    seq.startTempoFade(240, 1000);
    try testing.expectEqual(@as(i32, 240), seq.user_bpm);
    try testing.expect(seq.tempo_fade_active);
    try testing.expectEqual(@as(f64, 1.0), seq.tempo_fade_start_ratio);
    try testing.expectEqual(@as(f64, 2.0), seq.tempo_fade_target_ratio);
    try testing.expectEqual(@as(f64, 500.0), seq.tempo_fade_elapsed_ms);
    try testing.expectEqual(@as(f64, 1000.0), seq.tempo_fade_duration_ms);
    try testing.expectEqual(@as(f64, 1.5), seq.tempo_ratio);

    // A different target is a new request: it rebases from the current
    // ratio as before.
    seq.startTempoFade(180, 1000);
    try testing.expectEqual(@as(i32, 180), seq.user_bpm);
    try testing.expectEqual(@as(f64, 1.5), seq.tempo_fade_start_ratio);
    try testing.expectEqual(@as(f64, 1.5), seq.tempo_fade_target_ratio);
    try testing.expectEqual(@as(f64, 0.0), seq.tempo_fade_elapsed_ms);
}

test "Sample3D setObstruction and setOcclusion" {
    const allocator = testing.allocator;
    const driver = try openmiles.DigitalDriver.init(allocator, 44100, 16, 2);
    defer driver.deinit();

    const s = try openmiles.Sample3D.init(driver);
    defer s.deinit();

    s.setObstruction(0.75);
    try testing.expectEqual(@as(f32, 0.75), s.obstruction);

    s.setOcclusion(0.5);
    try testing.expectEqual(@as(f32, 0.5), s.occlusion);
}

test "Sample3D obstruction has no volume effect; occlusion attenuates (m3d model)" {
    const driver = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer driver.deinit();
    const pcm: [64]u8 align(2) = @splat(0);
    const wav = try openmiles.buildWavFromPcm(testing.allocator, &pcm, 1, 8000, 16);
    defer testing.allocator.free(wav);
    const s = try openmiles.Sample3D.init(driver);
    defer s.deinit();
    try s.loadFromMemory(wav, false);
    s.setVolume(127); // gain ~1.0
    const base = openmiles.ma.ma_sound_get_volume(&s.sound);
    // Obstruction: stored, but no change to the mixed volume.
    s.setObstruction(0.9);
    try testing.expect(@abs(openmiles.ma.ma_sound_get_volume(&s.sound) - base) < 0.001);
    // Occlusion 0.5: volume scaled by (1 - 0.5).
    s.setOcclusion(0.5);
    try testing.expect(@abs(openmiles.ma.ma_sound_get_volume(&s.sound) - base * 0.5) < 0.01);
    // A NaN occlusion stores verbatim (SDK) but must not silence the voice:
    // the mix-side clamp maps it to 0, as the 2D low-pass path does.
    s.setOcclusion(std.math.nan(f32));
    try testing.expect(std.math.isNan(s.occlusion));
    try testing.expect(@abs(openmiles.ma.ma_sound_get_volume(&s.sound) - base) < 0.01);
}

test "Sample3D setVelocity" {
    const allocator = testing.allocator;
    const driver = try openmiles.DigitalDriver.init(allocator, 44100, 16, 2);
    defer driver.deinit();

    const s = try openmiles.Sample3D.init(driver);
    defer s.deinit();

    s.setVelocity(10.0, 20.0, 30.0);
    try testing.expectEqual(@as(f32, 10.0), s.velocity_x);
    try testing.expectEqual(@as(f32, 20.0), s.velocity_y);
    try testing.expectEqual(@as(f32, 30.0), s.velocity_z);
}

test "Sample3D setLoopCount" {
    const allocator = testing.allocator;
    const driver = try openmiles.DigitalDriver.init(allocator, 44100, 16, 2);
    defer driver.deinit();

    const s = try openmiles.Sample3D.init(driver);
    defer s.deinit();

    try testing.expectEqual(@as(i32, 1), s.loop_count);

    s.setLoopCount(0);
    try testing.expectEqual(@as(i32, 0), s.loop_count);

    s.setLoopCount(3);
    try testing.expectEqual(@as(i32, 3), s.loop_count);
}

test "isSafePluginFilename rejects path traversal" {
    try testing.expect(!openmiles.isSafePluginFilename("../evil.asi"));
    try testing.expect(!openmiles.isSafePluginFilename("foo/../bar.asi"));
    try testing.expect(!openmiles.isSafePluginFilename("sub/plugin.asi"));
    try testing.expect(!openmiles.isSafePluginFilename("sub\\plugin.asi"));
    try testing.expect(!openmiles.isSafePluginFilename("..\\evil.asi"));
}

test "isSafePluginFilename accepts safe names" {
    try testing.expect(openmiles.isSafePluginFilename("decoder.asi"));
    try testing.expect(openmiles.isSafePluginFilename("my_plugin.m3d"));
    try testing.expect(openmiles.isSafePluginFilename("reverb.flt"));
    try testing.expect(openmiles.isSafePluginFilename(""));
    try testing.expect(openmiles.isSafePluginFilename("a"));
}

test "isSafeProviderLibraryPath gates a direct load the way a scan does" {
    // Anchored plugin paths load; everything a data-controlled string could
    // turn into a different file does not.
    for ([_][]const u8{
        "C:\\Games\\Miles\\decoder.asi",
        "plugins/decoder.asi",
        "plugins\\reverb.flt",
        "C:/Games/DECODER.ASI",
    }) |p| {
        testing.expect(openmiles.isSafeProviderLibraryPath(p)) catch |err| {
            std.debug.print("expected '{s}' to be accepted\n", .{p});
            return err;
        };
    }
    // POSIX-absolute on a POSIX host; on Windows the same spelling is
    // root-relative, its drive picked by the working directory.
    try testing.expectEqual(@import("builtin").os.tag != .windows, openmiles.isSafeProviderLibraryPath("/games/miles/filter.m3d"));
    for ([_][]const u8{
        "decoder.asi", // bare name: OS search order decides
        ".\\decoder.asi", // dot-relative: working directory decides
        "./decoder.asi",
        "../decoder.asi", // traversal
        "plugins/../decoder.asi",
        "plugins/decoder.dll", // not a plugin extension
        "plugins/decoder.asi:payload", // NTFS named stream
        "plugins/NUL.asi", // DOS device
        "plugins/con .asi", // device under the parser's space strip
        "C:decoder.asi", // drive-relative
        "\\decoder.asi", // root-relative: drive by working directory
        "plugins/decoder.asi ", // trailing space stripped by the filesystem
        "plugins/decoder.asi:evil/m.m3d", // NTFS stream in a directory component
        "C:\\Games\\sub:stream\\decoder.asi",
        "plugins/./decoder.asi", // dot component past the anchored head
        "plugins//decoder.asi", // doubled separator
        "plugins /decoder.asi", // trailing space on a directory component
        "plugins./decoder.asi", // trailing dot on a directory component
        "\\\\server\\share\\decoder.asi", // UNC: anchored to an unnamed host
        "//server/share/decoder.asi", // UNC spelling with forward slashes
        "plugins\u{202e}/decoder.asi", // bidi control in a directory component
        "~/plugins/decoder.asi", // tilde expansion names a home this gate never named
        "~root/plugins/decoder.asi",
        "",
    }) |p| {
        testing.expect(!openmiles.isSafeProviderLibraryPath(p)) catch |err| {
            std.debug.print("expected '{s}' to be rejected\n", .{p});
            return err;
        };
    }
}

test "loadApplicationProviders skips corrupt plugins and missing directories" {
    // Games ship broken third-party .asi files; discovery must filter by
    // extension, skip unloadable candidates, and keep running (count 0, no
    // provider registered, no crash), the contract native_rib_test exercises
    // manually against real plugins.
    const io = openmiles.io;
    // A per-test tmp dir, not a fixed cwd name: a killed run's leftover under
    // a fixed name would be silently reused (PathAlreadyExists was accepted),
    // so stale plugin files could change the scan's result.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [256]u8 = undefined;
    const dirname = try std.fmt.bufPrint(&dir_buf, ".zig-cache{c}tmp{c}{s}", .{ std.fs.path.sep, std.fs.path.sep, &tmp.sub_path });
    try tmp.dir.writeFile(io, .{ .sub_path = "readme.txt", .data = "not a plugin" });
    try tmp.dir.writeFile(io, .{ .sub_path = "broken.asi", .data = "\xDE\xAD\xBE\xEF\xDE\xAD\xBE\xEF\xDE\xAD\xBE\xEF\xDE\xAD\xBE\xEF" });

    const before = openmiles.getProviderCount();
    try testing.expectEqual(@as(i32, 0), openmiles.loadApplicationProviders(dirname));
    try testing.expectEqual(before, openmiles.getProviderCount());

    // A nonexistent directory is reported and returns 0 rather than crashing.
    var missing_buf: [256]u8 = undefined;
    const missing = try std.fmt.bufPrint(&missing_buf, "{s}{c}missing", .{ dirname, std.fs.path.sep });
    try testing.expectEqual(@as(i32, 0), openmiles.loadApplicationProviders(missing));
}

test "sortedPluginNames returns the directory's plugins in name order" {
    // The scan feeds provider registration and RIB_enumerate_providers, so
    // its list must depend only on the directory's contents. A directory read
    // returns filesystem order, so names are created in reverse and the
    // result is asserted sorted.
    const io = openmiles.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [256]u8 = undefined;
    const dirname = try std.fmt.bufPrint(&dir_buf, ".zig-cache{c}tmp{c}{s}", .{ std.fs.path.sep, std.fs.path.sep, &tmp.sub_path });
    for ([_][]const u8{ "zulu.asi", "mike.m3d", "alpha.flt", "readme.txt", "nested" }) |name| {
        try tmp.dir.writeFile(io, .{ .sub_path = name, .data = "x" });
    }

    const names = try openmiles.sortedPluginNames(testing.allocator, dirname);
    defer openmiles.freePluginNames(testing.allocator, &names);
    // Only plugins, ascending: the .txt is filtered by extension and the
    // traversal order of the filesystem is not observable here.
    const expected = [_][]const u8{ "alpha.flt", "mike.m3d", "zulu.asi" };
    try testing.expectEqual(expected.len, names.items.len);
    for (expected, names.items) |want, got| try testing.expectEqualStrings(want, got);
}

test "sortedPluginNames stops at the scan ceiling" {
    // A directory with more plugin-named files than providers can ever be
    // adopted must not allocate without bound before adoptPlugin refuses:
    // the scan stops (logged) at max_scanned_plugin_names.
    const io = openmiles.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [256]u8 = undefined;
    const dirname = try std.fmt.bufPrint(&dir_buf, ".zig-cache{c}tmp{c}{s}", .{ std.fs.path.sep, std.fs.path.sep, &tmp.sub_path });
    var name_buf: [64]u8 = undefined;
    var n: usize = 0;
    while (n <= openmiles.max_scanned_plugin_names) : (n += 1) {
        const name = try std.fmt.bufPrint(&name_buf, "p{d:0>4}.asi", .{n});
        try tmp.dir.writeFile(io, .{ .sub_path = name, .data = "x" });
    }
    const names = try openmiles.sortedPluginNames(testing.allocator, dirname);
    defer openmiles.freePluginNames(testing.allocator, &names);
    try testing.expectEqual(openmiles.max_scanned_plugin_names, names.items.len);
}

test "re-registering the same interface is a repeat, not a second copy" {
    // A retried plugin load (or RIB_Main running its registration chunk
    // twice) re-registers the identical interface. The repeat keeps the
    // first copy and its handle, so enumeration answers the interface once,
    // as one run does. A different entry set under the same name is a
    // genuinely second registration and still appends.
    const p = try openmiles.Provider.init(testing.allocator);
    defer p.deinit();

    var cut = [_]openmiles.RIB_INTERFACE_ENTRY{.{
        .entry_type = .RIB_ATTRIBUTE,
        .name = "cutoff",
        .token = 1,
        .subtype = 0,
    }};
    var other = [_]openmiles.RIB_INTERFACE_ENTRY{.{
        .entry_type = .RIB_ATTRIBUTE,
        .name = "cutoff",
        .token = 99,
        .subtype = 0,
    }};
    const first = try p.registerInterface("filter", 1, &cut);
    const repeat = try p.registerInterface("filter", 1, &cut);
    try testing.expectEqual(first, repeat);
    try testing.expectEqual(first.handle, repeat.handle);
    try testing.expectEqual(@as(usize, 1), p.interfaces.items.len);

    _ = try p.registerInterface("filter", 1, &other);
    try testing.expectEqual(@as(usize, 2), p.interfaces.items.len);
}

test "unregistering an interface name removes every registration of it" {
    // A provider can hold two registrations under one name (RIB_Main may
    // register more than once). Unregistering takes both: dropping only the
    // first leaves a copy answering entry lookups, and a second unregister
    // would still change state.
    const p = try openmiles.Provider.init(testing.allocator);
    defer p.deinit();

    var cut = [_]openmiles.RIB_INTERFACE_ENTRY{.{
        .entry_type = .RIB_ATTRIBUTE,
        .name = "cutoff",
        .token = 1,
        .subtype = 0,
    }};
    var keep = [_]openmiles.RIB_INTERFACE_ENTRY{.{
        .entry_type = .RIB_ATTRIBUTE,
        .name = "master",
        .token = 2,
        .subtype = 0,
    }};
    _ = try p.registerInterface("filter", 1, &cut);
    _ = try p.registerInterface("other", 1, &keep);
    _ = try p.registerInterface("filter", 1, &cut);
    try testing.expectEqual(@as(usize, 2), p.interfaces.items.len);

    p.unregisterInterface("filter");
    try testing.expectEqual(@as(usize, 1), p.interfaces.items.len);
    try testing.expectEqualStrings("other", p.interfaces.items[0].name);
    try testing.expectEqual(@as(?usize, null), p.interfaces.items[0].tokenFor("cutoff"));

    // A second unregister of the same name is a no-op, not another change.
    p.unregisterInterface("filter");
    try testing.expectEqual(@as(usize, 1), p.interfaces.items.len);
}

test "registering an interface rejects a count that is negative or over the ceiling" {
    // Both counts come from the loaded module. A negative one would index
    // backwards; an absurd one drives a name dupe and a hash insert per
    // declared entry, growing the interface by a number the module chose. The
    // rejection must be loud: silently registering nothing hands the plugin an
    // empty interface it believes it filled.
    const p = try openmiles.Provider.init(testing.allocator);
    defer p.deinit();

    var entry = [_]openmiles.RIB_INTERFACE_ENTRY{.{
        .entry_type = .RIB_ATTRIBUTE,
        .name = "cutoff",
        .token = 1,
        .subtype = 0,
    }};
    try testing.expectError(error.NegativeEntryCount, p.registerInterface("neg", -1, &entry));
    try testing.expectError(error.TooManyEntries, p.registerInterface("huge", 65537, &entry));
    try testing.expectError(error.MissingEntryArray, p.registerInterface("empty", 1, null));
    try testing.expectEqual(@as(usize, 0), p.interfaces.items.len);
}

test "unregistering by handle drops only the interface it names" {
    // A plugin unregisters through the handle RIB_register_interface gave it,
    // so it cannot reach a name-keyed drop. The handle names one registration:
    // the dropped interface stops answering entry lookups; the kept one stays.
    const p = try openmiles.Provider.init(testing.allocator);
    defer p.deinit();

    var cut = [_]openmiles.RIB_INTERFACE_ENTRY{.{
        .entry_type = .RIB_ATTRIBUTE,
        .name = "cutoff",
        .token = 1,
        .subtype = 0,
    }};
    var keep = [_]openmiles.RIB_INTERFACE_ENTRY{.{
        .entry_type = .RIB_ATTRIBUTE,
        .name = "master",
        .token = 2,
        .subtype = 0,
    }};
    const cut_iface = try p.registerInterface("filter", 1, &cut);
    const keep_iface = try p.registerInterface("other", 1, &keep);
    // Handles are not reused, so unregistering one can never name the other.
    try testing.expect(cut_iface.handle != 0);
    try testing.expect(cut_iface.handle != keep_iface.handle);
    try testing.expectEqual(@as(?usize, 2), keep_iface.tokenFor("master"));

    p.unregisterInterfaceHandle(cut_iface.handle);
    try testing.expectEqual(@as(usize, 1), p.interfaces.items.len);
    try testing.expectEqualStrings("other", p.interfaces.items[0].name);
    try testing.expectEqual(@as(?usize, null), p.interfaces.items[0].tokenFor("cutoff"));
    try testing.expectEqual(@as(?usize, 2), p.interfaces.items[0].tokenFor("master"));

    // A handle already dropped, and one no registration ever issued, change
    // nothing: a plugin that unregisters twice (or unregisters a handle from a
    // provider it is not loading into) must not corrupt the list.
    p.unregisterInterfaceHandle(cut_iface.handle);
    p.unregisterInterfaceHandle(0);
    try testing.expectEqual(@as(usize, 1), p.interfaces.items.len);
    p.unregisterInterfaceHandle(keep_iface.handle);
    try testing.expectEqual(@as(usize, 0), p.interfaces.items.len);
}

test "an interface handle counter that has run out refuses to reuse a handle" {
    const allocator = testing.allocator;
    const p = try openmiles.Provider.init(allocator);
    defer p.deinit();

    var entry = openmiles.RIB_INTERFACE_ENTRY{
        .entry_type = .RIB_ATTRIBUTE,
        .name = "gain",
        .token = 7,
        .subtype = 0,
    };
    // The counter is pointer-sized: the handle reaches a plugin as a
    // pointer-sized integer, so on the 32-bit build that ships it cannot run
    // past what that integer holds.
    p.next_handle = std.math.maxInt(usize);
    try testing.expectError(
        error.InterfaceHandlesExhausted,
        p.registerInterface("exhausted", 1, &entry),
    );
    try testing.expectEqual(@as(usize, 0), p.interfaces.items.len);
}

test "loading the same plugin path twice is recognised as one provider" {
    // A rescan must not load a second copy of a module already up; the
    // resolved path is the identity, so the same file reached by a second path
    // is skipped too.
    //
    // build.zig makes the test step depend on installing mock.asi, so under
    // `zig build test` a missing fixture is broken wiring and must not report
    // a green run with the dlopen path untested.
    try requireMockPlugin();

    const p = try openmiles.Provider.load(testing.allocator, mock_plugin_path);
    defer p.deinit();

    const loaded = [_]*openmiles.Provider{p};
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const resolved = openmiles.fs_compat.maybeResolveCaseInsensitivePath(mock_plugin_path, &path_buf) orelse mock_plugin_path;
    try testing.expect(openmiles.isPluginAlreadyLoaded(&loaded, resolved));
    try testing.expect(!openmiles.isPluginAlreadyLoaded(&loaded, mock_plugin_dir ++ [_]u8{std.fs.path.sep} ++ "other.asi"));
    // A provider that was never loaded from a file matches nothing.
    const bare = try openmiles.Provider.init(testing.allocator);
    defer bare.deinit();
    try testing.expect(!openmiles.isPluginAlreadyLoaded(&.{bare}, resolved));
}

test "opening the same in-memory plugin image twice keeps one module" {
    // AIL_open_ASI_provider was the one load path with no identity to dedup
    // on: a second open of the same bytes wrote a second temp image and loaded
    // a second module copy, both up until the process ended. The key is the
    // image content: the same bytes through another buffer are the same
    // module; a different image is a different one.
    const image = "MZ\x90\x00 the same plugin, opened twice";
    const key = openmiles.Provider.imageKeyOf(image);
    const copy = try testing.allocator.dupe(u8, image);
    defer testing.allocator.free(copy);
    try testing.expectEqual(key, openmiles.Provider.imageKeyOf(copy));
    const other_key = openmiles.Provider.imageKeyOf("MZ\x90\x00 a different plugin");
    try testing.expect(!std.meta.eql(key, other_key));

    const first = try openmiles.Provider.init(testing.allocator);
    try testing.expectEqual(first, first.publishImage(key));
    try testing.expectEqual(@as(usize, 1), openmiles.Provider.openImageCount());

    // The second open is answered from the registry: one module, and one more
    // close owed for the open that took the reference.
    const second = try openmiles.Provider.init(testing.allocator);
    try testing.expectEqual(first, second.publishImage(key));
    try testing.expectEqual(@as(usize, 1), openmiles.Provider.openImageCount());
    // The copy the second open built is not published, and dropping it leaves
    // the live one and its registry entry alone.
    second.deinit();
    try testing.expectEqual(@as(usize, 1), openmiles.Provider.openImageCount());

    // Different bytes are a different module, tracked alongside.
    const other = try openmiles.Provider.init(testing.allocator);
    try testing.expectEqual(other, other.publishImage(other_key));
    try testing.expectEqual(@as(usize, 2), openmiles.Provider.openImageCount());

    // Two opens, two closes: the first leaves the module loaded, the second
    // unloads it and empties the registry, so repeated opens cannot grow the
    // count or the modules.
    try testing.expect(!first.releaseImage());
    try testing.expectEqual(@as(usize, 2), openmiles.Provider.openImageCount());
    try testing.expect(first.releaseImage());
    first.deinit();
    try testing.expectEqual(@as(usize, 1), openmiles.Provider.openImageCount());
    try testing.expect(other.releaseImage());
    other.deinit();
    try testing.expectEqual(@as(usize, 0), openmiles.Provider.openImageCount());
}

test "adoptPlugin stops at the tracked-provider ceiling" {
    // Each adoption pins a loaded module in its list until release or
    // shutdown, so a load loop over distinct paths must stop at the ceiling
    // in the owned list, unloading the copy it refuses rather than tracking
    // it. The application list shares the ceiling through the same check;
    // filling it here would disturb later tests in this binary, so the
    // owned list carries the assertion.
    var owned: std.ArrayList(*openmiles.Provider) = .empty;
    defer {
        for (owned.items) |prov| prov.deinit();
        owned.deinit(testing.allocator);
    }
    var n: usize = 0;
    while (n < openmiles.max_tracked_providers) : (n += 1) {
        const prov = try openmiles.Provider.init(testing.allocator);
        try testing.expect(openmiles.adoptPlugin(prov, &owned));
    }
    try testing.expectEqual(openmiles.max_tracked_providers, owned.items.len);
    const refused = try openmiles.Provider.init(testing.allocator);
    try testing.expect(!openmiles.adoptPlugin(refused, &owned));
    try testing.expectEqual(openmiles.max_tracked_providers, owned.items.len);
}

test "AIL_open_digital_driver twice returns the driver already open" {
    // The second open must be the first driver: a second miniaudio engine would
    // keep playing past the close the caller makes on the handle it holds.
    // Opens are counted, so the second one owes a close of its own.
    defer {
        if (openmiles.lastDigitalDriver()) |d| openmiles.closeDigitalDriver(d);
    }
    openmiles.setLastDigitalDriver(null);
    const first = openmiles.openDigitalDriver(44100, 16, 2) orelse return error.NoDriver;
    const second = openmiles.openDigitalDriver(22050, 8, 1) orelse return error.NoDriver;
    try testing.expectEqual(first, second);
    try testing.expectEqual(first, openmiles.lastDigitalDriver().?);
    openmiles.closeDigitalDriver(second);
    // Still published after the first of the two closes: a driver the other
    // open still owns must not leave the pool, or the next open builds a
    // second engine and the game has two devices on one output.
    try testing.expectEqual(first, openmiles.lastDigitalDriver().?);
    openmiles.closeDigitalDriver(first);
    try testing.expectEqual(@as(?*openmiles.DigitalDriver, null), openmiles.lastDigitalDriver());
}

test "AIL_waveOutOpen takes a counted open of the same digital driver" {
    // waveOutOpen and open_digital_driver name the process's one device:
    // opening through both must return the same handle, and closing one must
    // leave the device the other holds.
    defer {
        if (openmiles.lastDigitalDriver()) |d| openmiles.closeDigitalDriver(d);
    }
    openmiles.setLastDigitalDriver(null);
    const drv = openmiles.openDigitalDriver(44100, 16, 2) orelse return error.NoDriver;
    var wdrv: ?*openmiles.DigitalDriver = null;
    try testing.expectEqual(@as(u32, 0), api_digital.AIL_waveOutOpen(&wdrv, null, 0, null));
    try testing.expectEqual(drv, wdrv.?);
    api_digital.AIL_waveOutClose(wdrv);
    try testing.expectEqual(drv, openmiles.lastDigitalDriver().?);
    openmiles.closeDigitalDriver(drv);
    try testing.expectEqual(@as(?*openmiles.DigitalDriver, null), openmiles.lastDigitalDriver());
}

// One digital open backs both AIL_open_digital_driver and AIL_waveOutOpen
// (refs == 2). Two closes answer the two opens and free the driver once;
// repeats find no table entry and touch nothing. The last close must leave
// a clean state: a fresh open reads refs == 1, so no close past an open can
// have wrapped the count to maxInt (fetchSub's old behavior), which would
// strand the device open forever.
test "a redundant digital driver close cannot spend opens it does not hold" {
    defer openmiles.closeAllDrivers();
    openmiles.setLastDigitalDriver(null);
    const drv = openmiles.openDigitalDriver(44100, 16, 2) orelse return error.NoDriver;
    var wdrv: ?*openmiles.DigitalDriver = null;
    try testing.expectEqual(@as(u32, 0), api_digital.AIL_waveOutOpen(&wdrv, null, 0, null));
    try testing.expectEqual(drv, wdrv.?);
    try testing.expectEqual(@as(usize, 2), drv.refs.load(.acquire));
    // Two closes, one per open, free the driver once.
    openmiles.closeDigitalDriver(drv);
    try testing.expectEqual(@as(usize, 1), drv.refs.load(.acquire));
    try testing.expectEqual(drv, openmiles.lastDigitalDriver().?);
    openmiles.closeDigitalDriver(drv);
    try testing.expectEqual(@as(?*openmiles.DigitalDriver, null), openmiles.lastDigitalDriver());
    // A repeat close finds no live handle: it must not touch the freed
    // driver or the fresh one a reopen builds at (possibly) its address.
    openmiles.closeDigitalDriver(drv);
    const fresh = openmiles.openDigitalDriver(44100, 16, 2) orelse return error.NoDriver;
    try testing.expectEqual(@as(usize, 1), fresh.refs.load(.acquire));
    openmiles.closeDigitalDriver(fresh);
}

// Idempotency: refs has a ceiling, so a long open-without-close loop
// cannot wrap it to 0 (where the next close would free a device still
// logically open) or grow it without bound. Seeding refs at the ceiling
// and at maxInt stands in for that many opens; both re-opens refuse and
// leave the count unchanged, and a close answers the one real open.
test "a digital re-open at the refs ceiling is refused without wrapping" {
    defer openmiles.closeAllDrivers();
    openmiles.setLastDigitalDriver(null);
    const drv = openmiles.openDigitalDriver(44100, 16, 2) orelse return error.NoDriver;
    drv.refs.store(openmiles.max_digital_driver_refs, .release);
    try testing.expectEqual(@as(?*openmiles.DigitalDriver, null), openmiles.openDigitalDriver(44100, 16, 2));
    try testing.expectEqual(openmiles.max_digital_driver_refs, drv.refs.load(.acquire));
    drv.refs.store(std.math.maxInt(usize), .release);
    try testing.expectEqual(@as(?*openmiles.DigitalDriver, null), openmiles.openDigitalDriver(44100, 16, 2));
    try testing.expectEqual(std.math.maxInt(usize), drv.refs.load(.acquire));
    drv.refs.store(1, .release);
    openmiles.closeDigitalDriver(drv);
    try testing.expectEqual(@as(?*openmiles.DigitalDriver, null), openmiles.lastDigitalDriver());
}

test "AIL_open_midi_driver twice returns the driver already open" {
    defer {
        if (openmiles.lastMidiDriver()) |m| openmiles.closeMidiDriver(m);
    }
    openmiles.setLastMidiDriver(null);
    const first = openmiles.openMidiDriver() orelse return error.NoDriver;
    const second = openmiles.openMidiDriver() orelse return error.NoDriver;
    try testing.expectEqual(first, second);
    try testing.expectEqual(first, openmiles.lastMidiDriver().?);
}

test "teardown closes every MIDI device, not only the current one" {
    // AIL_DLS_open and AIL_create_wave_synthesizer each build a device and take
    // the "current driver" slot, so a game holding two left the first
    // unreachable from shutdown: its allocation, soundfont and sequences lived
    // as long as the process.
    defer openmiles.closeAllDrivers();
    openmiles.setLastMidiDriver(null);
    const first = openmiles.openMidiDriver() orelse return error.NoDriver;
    const second = openmiles.MidiDriver.init(openmiles.global_allocator.*) catch return error.NoDriver;
    try testing.expectEqual(second, openmiles.lastMidiDriver().?);
    try testing.expect(first != second);
    try testing.expectEqual(2, openmiles.liveMidiDriverCount());

    openmiles.closeAllDrivers();
    try testing.expectEqual(0, openmiles.liveMidiDriverCount());
    try testing.expect(openmiles.lastMidiDriver() == null);
}

// A driver close frees the driver, its engine and its soundfont. A game that
// reaches its close from two paths (a DLS close and a MIDI close on one
// device, a shutdown path that also runs the game's teardown) closes the same
// handle twice; the second uninitializes an engine over freed memory and
// frees the allocation again. The test allocator is the leak checker, so that
// second free fails the test.
test "closing a driver twice closes it once" {
    const allocator = testing.allocator;

    const dig = try openmiles.DigitalDriver.init(allocator, 44100, 16, 2);
    openmiles.closeDigitalDriver(dig);
    try testing.expect(openmiles.lastDigitalDriver() == null);
    // The repeat finds no live handle to claim and changes nothing.
    openmiles.closeDigitalDriver(dig);

    const midi = try openmiles.MidiDriver.init(allocator);
    openmiles.closeMidiDriver(midi);
    try testing.expectEqual(@as(usize, 0), openmiles.liveMidiDriverCount());
    try testing.expect(openmiles.lastMidiDriver() == null);
    openmiles.closeMidiDriver(midi);
    try testing.expectEqual(@as(usize, 0), openmiles.liveMidiDriverCount());
    try testing.expect(openmiles.lastMidiDriver() == null);
}

test "closing a DLS device twice closes it once and restores the displaced driver once" {
    const allocator = testing.allocator;
    const app = try openmiles.MidiDriver.init(allocator);
    // No libname: the open needs no soundfont fixture, so this body runs in
    // every configuration. (It used to pass the gitignored test.sf2 name and
    // skip on every CI checkout, so close-once/restore-once never ran.)
    const dls = api_dls.AIL_DLS_open(null, null, null, 0, 0, 0, 0) orelse return error.NoDlsDevice;
    // The DLS device displaced the app driver as current.
    try testing.expectEqual(@as(?*openmiles.MidiDriver, dls), openmiles.lastMidiDriver());
    api_dls.AIL_DLS_close(dls, 0);
    // The first close restores the displaced driver.
    try testing.expectEqual(@as(?*openmiles.MidiDriver, app), openmiles.lastMidiDriver());
    // A new current driver, then the repeat close: it names freed memory, so
    // it must not restore the displaced driver over the new current one.
    const other = try openmiles.MidiDriver.init(allocator);
    api_dls.AIL_DLS_close(dls, 0);
    try testing.expectEqual(@as(?*openmiles.MidiDriver, other), openmiles.lastMidiDriver());
    openmiles.closeMidiDriver(app);
    openmiles.closeMidiDriver(other);
}

// A release handle names freed memory on the second call. The first
// release frees it; the repeat must end in the state one release left
// instead of freeing the address again (the test allocator is the leak
// checker, so a second free fails here).
test "releasing a sample handle twice releases it once" {
    const allocator = testing.allocator;
    const driver = try openmiles.DigitalDriver.init(allocator, 44100, 16, 2);
    defer driver.deinit();
    const s = try openmiles.Sample.init(driver);
    const s3d = try openmiles.Sample3D.init(driver);
    api_digital.AIL_release_sample_handle(s);
    try testing.expectEqual(@as(usize, 0), driver.samples.items.len);
    api_digital.AIL_release_sample_handle(s);
    try testing.expectEqual(@as(usize, 0), driver.samples.items.len);
    api_3d.AIL_release_3D_sample_handle(@ptrCast(s3d));
    try testing.expectEqual(@as(usize, 0), driver.samples_3d.items.len);
    api_3d.AIL_release_3D_sample_handle(@ptrCast(s3d));
    try testing.expectEqual(@as(usize, 0), driver.samples_3d.items.len);
}

test "closing a filter, timer, input, or redbook handle twice closes it once" {
    const allocator = testing.allocator;
    const driver = try openmiles.DigitalDriver.init(allocator, 44100, 16, 2);
    defer driver.deinit();
    const provider = try openmiles.Provider.init(allocator);
    defer provider.deinit();
    const filter = try openmiles.Filter.init(provider, driver);
    api_filter.AIL_close_filter(@ptrCast(filter));
    try testing.expectEqual(@as(usize, 0), driver.filters.items.len);
    api_filter.AIL_close_filter(@ptrCast(filter));
    try testing.expectEqual(@as(usize, 0), driver.filters.items.len);
    const timer = try openmiles.Timer.init(allocator, noopTimerCb);
    api_timer.AIL_release_timer_handle(timer);
    api_timer.AIL_release_timer_handle(timer);
    const input = try openmiles.Input.init(allocator);
    const inp_api = @import("api/input.zig");
    inp_api.AIL_close_input(input);
    inp_api.AIL_close_input(input);
    const rb = try openmiles.Redbook.init(allocator);
    api_redbook.AIL_redbook_close(rb);
    api_redbook.AIL_redbook_close(rb);
}

test "a repeated Filter.detachSample after the sample moved leaves the new attachment alone" {
    const allocator = testing.allocator;
    const driver = try openmiles.DigitalDriver.init(allocator, 44100, 16, 2);
    defer driver.deinit();
    const provider = try openmiles.Provider.init(allocator);
    defer provider.deinit();
    const first = try openmiles.Filter.init(provider, driver);
    defer first.deinit();
    const second = try openmiles.Filter.init(provider, driver);
    defer second.deinit();
    const s = try openmiles.Sample.init(driver);
    defer s.deinit();
    {
        const wav = try zeroWav16(allocator);
        defer allocator.free(wav);
        try s.loadFromMemory(wav, true);
    }
    first.attachSample(s);
    try testing.expect(s.attached_filter == first);
    // Moving the sample detaches it from the first filter; a repeat of
    // that detach (a retried teardown, a second cleanup path) must not
    // reroute the sample off the second filter or clear its back-reference
    // while the second filter still tracks it.
    second.attachSample(s);
    try testing.expect(s.attached_filter == second);
    try testing.expect(first.detachSample(s));
    try testing.expect(s.attached_filter == second);
    try testing.expectEqual(@as(usize, 1), second.attached_samples.items.len);
    try testing.expectEqual(@as(usize, 0), first.attached_samples.items.len);
    // A repeat detach from the current filter is likewise a no-op once done.
    try testing.expect(second.detachSample(s));
    try testing.expect(s.attached_filter == null);
    try testing.expect(second.detachSample(s));
    try testing.expect(s.attached_filter == null);
    try testing.expectEqual(@as(usize, 0), second.attached_samples.items.len);
}

test "closing a memory stream twice closes it once" {
    const mem = api_v8.AIL_mem_create() orelse return error.NoMem;
    const payload = "abc";
    // The write must land 3 bytes, or the close below reports a size from
    // stale/empty storage and the double-close asserts pass on nothing.
    try testing.expectEqual(@as(i32, 3), api_v8.AIL_mem_write(mem, @ptrCast(@constCast(payload.ptr)), 3));
    var buf: ?*anyopaque = null;
    var size: u32 = 0;
    try testing.expectEqual(@as(i32, 1), api_v8.AIL_mem_close(mem, &buf, &size));
    try testing.expectEqual(@as(u32, 3), size);
    var buf2: ?*anyopaque = null;
    var size2: u32 = 0;
    try testing.expectEqual(@as(i32, 1), api_v8.AIL_mem_close(mem, &buf2, &size2));
    try testing.expectEqual(@as(?*anyopaque, null), buf2);
    try testing.expectEqual(@as(u32, 0), size2);
    if (buf) |b| std.c.free(b);
}

test "setRedistDirectory with the same path does not rescan it" {
    // AIL_set_redist_directory is called more than once per session by several
    // games; an identical path must not push a second copy of every .asi into
    // the open driver.
    defer {
        if (openmiles.lastDigitalDriver()) |d| openmiles.closeDigitalDriver(d);
        openmiles.setRedistDirectory("");
    }
    openmiles.setLastDigitalDriver(null);
    const driver = openmiles.openDigitalDriver(44100, 16, 2) orelse return error.NoDriver;

    openmiles.setRedistDirectory(mock_plugin_dir);
    const after_first = driver.providers.items.len;
    openmiles.setRedistDirectory(mock_plugin_dir);
    try testing.expectEqual(after_first, driver.providers.items.len);
    try testing.expectEqualStrings(mock_plugin_dir, openmiles.getRedistDirectory());
}

test "a redist directory startup already scanned loads no second copy" {
    // Startup scans the application directory into the global provider list,
    // and a game's AIL_set_redist_directory then names that same directory. The
    // driver must not dlopen a second copy of a module the process already
    // holds: both copies stay loaded until AIL_shutdown.
    try requireMockPlugin();
    defer {
        if (openmiles.lastDigitalDriver()) |d| openmiles.closeDigitalDriver(d);
        openmiles.setRedistDirectory("");
    }
    openmiles.setLastDigitalDriver(null);
    const driver = openmiles.openDigitalDriver(44100, 16, 2) orelse return error.NoDriver;

    _ = openmiles.loadApplicationProviders(mock_plugin_dir);
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const resolved = openmiles.fs_compat.maybeResolveCaseInsensitivePath(mock_plugin_path, &path_buf) orelse mock_plugin_path;
    try testing.expect(openmiles.isPluginLoadedAnywhere(&.{}, resolved));
    const after_scan = driver.providers.items.len;
    openmiles.setRedistDirectory(mock_plugin_dir);
    try testing.expectEqual(after_scan, driver.providers.items.len);
}

test "an application scan of a directory the driver already scanned loads no second copy" {
    // The reverse order: a game calls AIL_set_redist_directory and
    // AIL_open_digital_driver before passing the directory to
    // RIB_load_application_providers, so the modules are in the driver's
    // provider list and the application list is empty. The application scan
    // must see the driver's list, or it dlopens a second copy of every module
    // the process holds, both loaded until AIL_shutdown. The module is copied
    // to its own path so no other test in this process registered its identity.
    try requireMockPlugin();
    var tmp: testing.TmpDir = undefined;
    defer tmp.cleanup();
    var dir_buf: [256]u8 = undefined;
    var copy_buf: [512]u8 = undefined;
    const copied = try mockPluginCopy(&tmp, &dir_buf, &copy_buf);

    defer {
        if (openmiles.lastDigitalDriver()) |d| openmiles.closeDigitalDriver(d);
        openmiles.setRedistDirectory("");
    }
    openmiles.setLastDigitalDriver(null);
    const driver = openmiles.openDigitalDriver(44100, 16, 2) orelse return error.NoDriver;

    // The driver's scan is what puts the module in the driver's list. Below
    // 5.0 (no RIB) the directory is never scanned, so nothing loads.
    openmiles.setRedistDirectory(copied.dir_name);
    if (openmiles.mss_version < openmiles.first_plugin_version) {
        try testing.expectEqual(@as(usize, 0), driver.providers.items.len);
        // Nor does opening a driver with the directory already set.
        openmiles.closeDigitalDriver(driver);
        const reopened = openmiles.openDigitalDriver(44100, 16, 2) orelse return error.NoDriver;
        try testing.expectEqual(@as(usize, 0), reopened.providers.items.len);
        return;
    }
    try testing.expectEqual(@as(usize, 1), driver.providers.items.len);
    const providers_before = openmiles.getProviderCount();

    // The application scan of the same directory finds the module already
    // loaded and registers nothing.
    try testing.expectEqual(@as(i32, 0), openmiles.loadApplicationProviders(copied.dir_name));
    try testing.expectEqual(providers_before, openmiles.getProviderCount());
    try testing.expectEqual(@as(usize, 1), driver.providers.items.len);
}

test "adopting a module already in the plugin list unloads the second copy" {
    // A scan checks a module's identity, then loads it (running the plugin's
    // RIB_Main, which takes as long as it likes), and only then tracks it. A
    // scan of the same directory running alongside it can register the module
    // in that window. adoptPlugin is where the identity is re-checked under the
    // lock both lists share, so the second copy is unloaded instead of tracked
    // and held for the life of the process.
    //
    // The test step depends on the fixture's install, so a missing file is
    // broken wiring; returning quietly would report adoptPlugin as tested.
    try requireMockPlugin();
    var tmp: testing.TmpDir = undefined;
    defer tmp.cleanup();
    var dir_buf: [256]u8 = undefined;
    var copy_buf: [512]u8 = undefined;
    const copied = try mockPluginCopy(&tmp, &dir_buf, &copy_buf);

    var owned: std.ArrayList(*openmiles.Provider) = .empty;
    defer {
        for (owned.items) |p| p.deinit();
        owned.deinit(testing.allocator);
    }
    const first = try openmiles.Provider.load(testing.allocator, copied.copy_path);
    try testing.expect(openmiles.adoptPlugin(first, &owned));

    // Same file, loaded again: this is the copy the racing scan produced.
    const second = try openmiles.Provider.load(testing.allocator, copied.copy_path);
    try testing.expect(!openmiles.adoptPlugin(second, &owned));
    try testing.expectEqual(@as(usize, 1), owned.items.len);
}

test "RIB plugin loading registers the mock provider's interface end to end" {
    // The only automated coverage of the dynamic-plugin path (dlopen/LoadLibrary
    // + RIB_Main + interface registration). The fixture is installed by
    // `zig build` into zig-out/bin/plugins/mock.asi, and build.zig makes the
    // test step depend on that install, so a missing file is broken wiring. A
    // quiet return here would report a green run with the dlopen path untested.
    try requireMockPlugin();

    const p = try openmiles.Provider.load(testing.allocator, mock_plugin_path);
    defer p.deinit();

    try testing.expectEqualStrings("mock.asi", p.name);
    var found_engine = false;
    for (p.interfaces.items) |iface| {
        if (!std.mem.eql(u8, iface.name, "ASI digital audio engine")) continue;
        found_engine = true;
        // mock_asi.c registers exactly one entry; its token must survive the
        // load intact (a broken segment copy or missing relocation pass
        // crashes or corrupts it before registration completes).
        const token = iface.tokenFor("Input data type") orelse return error.MissingEntry;
        try testing.expectEqual(@as(usize, 0x1234), token);
    }
    try testing.expect(found_engine);
}

test "a plugin loaded at a released provider's address still unloads" {
    // A heap hands a freed Provider's address to the next one; the release
    // record the first deinit left must not make the second deinit a no-op.
    // Resetting a fixed buffer forces that reuse here.
    try requireMockPlugin();
    var buf: [64 * 1024]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buf);
    var counting = std.testing.FailingAllocator.init(fba.allocator(), .{});
    const alloc = counting.allocator();

    const first = try openmiles.Provider.load(alloc, mock_plugin_path);
    first.deinit();
    fba.reset();
    const second = try openmiles.Provider.load(alloc, mock_plugin_path);
    try testing.expectEqual(@intFromPtr(first), @intFromPtr(second));
    second.deinit();
    try testing.expectEqual(counting.allocated_bytes, counting.freed_bytes);
}

test "a freed provider handle is not handed out again" {
    // A provider a game frees with RIB_free_provider_handle is unloaded, so
    // leaving it in the application list made the next enumeration (and
    // RIB_provider_library_handle) return a handle into freed memory.
    const api_rib = @import("api/rib.zig");
    try requireMockPlugin();
    // A copy under a path of its own, so this provider is one no other test in
    // the binary registered; adopting the shared one is refused as a duplicate.
    var tmp: testing.TmpDir = undefined;
    defer tmp.cleanup();
    var dir_buf: [256]u8 = undefined;
    var copy_buf: [512]u8 = undefined;
    const copied = try mockPluginCopy(&tmp, &dir_buf, &copy_buf);

    const p = try openmiles.Provider.load(testing.allocator, copied.copy_path);
    try testing.expect(openmiles.adoptPlugin(p, null));
    const before = openmiles.getProviderCount();

    api_rib.RIB_free_provider_handle(p);
    try testing.expectEqual(before - 1, openmiles.getProviderCount());
    var n: usize = 0;
    while (n < openmiles.getProviderCount()) : (n += 1) {
        try testing.expect(openmiles.getProviderAt(n) != p);
    }
}

test "a freed driver-listed provider handle is not handed out again" {
    // The driver scan tracks its modules in the driver's own list, so freeing
    // one through the generic free left the freed pointer there:
    // findLoadedProviderByPath answered a later load with freed memory, and
    // the driver's deinit freed the module again. The free must unlink from
    // the driver's list as from the application list.
    const api_rib = @import("api/rib.zig");
    try requireMockPlugin();
    var tmp: testing.TmpDir = undefined;
    defer tmp.cleanup();
    var dir_buf: [256]u8 = undefined;
    var copy_buf: [512]u8 = undefined;
    const copied = try mockPluginCopy(&tmp, &dir_buf, &copy_buf);

    const driver = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    // init publishes the driver as the last one, which the unlink reads.
    defer driver.deinit();

    const p = try openmiles.Provider.load(testing.allocator, copied.copy_path);
    try testing.expect(openmiles.adoptPlugin(p, &driver.providers));
    try testing.expectEqual(@as(usize, 1), driver.providers.items.len);

    api_rib.RIB_free_provider_handle(p);
    try testing.expectEqual(@as(usize, 0), driver.providers.items.len);
}

test "a freed provider handle is unlinked from a non-last driver's list" {
    // DigitalDriver.init publishes each new driver as the last one, so a
    // second init leaves the first unpublished yet tracked with its provider
    // list intact. The unlink walked only the published driver, so a free of
    // a first-driver module left the freed pointer in that driver's list:
    // its deinit freed the module a second time, and a rescan was answered
    // with freed memory. The free must unlink from every live driver's list.
    const api_rib = @import("api/rib.zig");
    try requireMockPlugin();
    var tmp: testing.TmpDir = undefined;
    defer tmp.cleanup();
    var dir_buf: [256]u8 = undefined;
    var copy_buf: [512]u8 = undefined;
    const copied = try mockPluginCopy(&tmp, &dir_buf, &copy_buf);

    const first_driver = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer first_driver.deinit();
    const second_driver = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer second_driver.deinit();
    // The second init took the published slot; the first driver is the
    // non-last one the narrowed unlink missed.
    try testing.expect(openmiles.lastDigitalDriver() == second_driver);

    const p = try openmiles.Provider.load(testing.allocator, copied.copy_path);
    try testing.expect(openmiles.adoptPlugin(p, &first_driver.providers));
    try testing.expectEqual(@as(usize, 1), first_driver.providers.items.len);

    api_rib.RIB_free_provider_handle(p);
    try testing.expectEqual(@as(usize, 0), first_driver.providers.items.len);
}

test "a freed provider handle is unlinked from every driver list with no allocation to fail" {
    const api_rib = @import("api/rib.zig");
    try requireMockPlugin();
    var tmp: testing.TmpDir = undefined;
    defer tmp.cleanup();
    var dir_buf: [256]u8 = undefined;
    var copy_buf: [512]u8 = undefined;
    const copied = try mockPluginCopy(&tmp, &dir_buf, &copy_buf);

    const first_driver = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer first_driver.deinit();
    const second_driver = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer second_driver.deinit();

    const p = try openmiles.Provider.load(testing.allocator, copied.copy_path);
    try testing.expect(openmiles.adoptPlugin(p, &first_driver.providers));

    // The old snapshot was a heap dupe; under allocation failure it fell
    // back to unlinking only the published (second) driver, leaving the
    // freed pointer in the first driver's list for its deinit to free
    // again. Swap in an allocator that fails every allocation: the free
    // must still unlink from every driver (the snapshot is a stack copy).
    var fba_buf: [4096]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&fba_buf);
    var failing = std.testing.FailingAllocator.init(fba.allocator(), .{ .fail_index = 0 });
    const saved = openmiles.global_allocator.*;
    openmiles.global_allocator.* = failing.allocator();
    api_rib.RIB_free_provider_handle(p);
    openmiles.global_allocator.* = saved;

    try testing.expectEqual(@as(usize, 0), first_driver.providers.items.len);
}

test "DigitalDriver setMasterVolume and getMasterVolume" {
    const allocator = testing.allocator;
    const driver = try openmiles.DigitalDriver.init(allocator, 44100, 16, 2);
    defer driver.deinit();

    driver.setMasterVolume(0.5);
    try testing.expectApproxEqAbs(@as(f32, 0.5), driver.getMasterVolume(), 0.01);
    driver.setMasterVolume(0.0);
    try testing.expectApproxEqAbs(@as(f32, 0.0), driver.getMasterVolume(), 0.01);
    driver.setMasterVolume(1.0);
    try testing.expectApproxEqAbs(@as(f32, 1.0), driver.getMasterVolume(), 0.01);
    // A non-finite volume is refused wholesale (documented guard above
    // setMasterVolume): NaN/inf must not silence or blast every voice.
    driver.setMasterVolume(0.5);
    driver.setMasterVolume(std.math.nan(f32));
    try testing.expectApproxEqAbs(@as(f32, 0.5), driver.getMasterVolume(), 0.01);
    driver.setMasterVolume(std.math.inf(f32));
    try testing.expectApproxEqAbs(@as(f32, 0.5), driver.getMasterVolume(), 0.01);
    driver.setMasterVolume(-std.math.inf(f32));
    try testing.expectApproxEqAbs(@as(f32, 0.5), driver.getMasterVolume(), 0.01);
}

test "DigitalDriver get3DActiveSampleCount" {
    const allocator = testing.allocator;
    const driver = try openmiles.DigitalDriver.init(allocator, 44100, 16, 2);
    defer driver.deinit();

    try testing.expectEqual(@as(u32, 0), driver.get3DActiveSampleCount(std.math.maxInt(u32)));

    // 3D voices live in their own list: a playing 3D sample must raise the 3D
    // count and leave the 2D count alone (AIL_digital_CPU_percent adds them).
    // Without the playing case this would pass on a counter that never counts.
    const wav = try zeroWav(allocator);
    defer allocator.free(wav);
    const s = try openmiles.Sample3D.init(driver);
    defer s.deinit();
    try s.loadFromMemory(wav, true);
    try testing.expectEqual(@as(u32, 0), driver.get3DActiveSampleCount(std.math.maxInt(u32)));
    s.start();
    try testing.expectEqual(openmiles.SampleStatus.playing, s.status());
    try testing.expectEqual(@as(u32, 1), driver.get3DActiveSampleCount(std.math.maxInt(u32)));
    try testing.expectEqual(@as(u32, 0), driver.getActiveSampleCount(std.math.maxInt(u32)));
    s.stop();
    try testing.expectEqual(@as(u32, 0), driver.get3DActiveSampleCount(std.math.maxInt(u32)));
}

test "combined active count saturates once across both lists" {
    const allocator = testing.allocator;
    const driver = try openmiles.DigitalDriver.init(allocator, 44100, 16, 2);
    defer driver.deinit();
    const wav = try zeroWav(allocator);
    defer allocator.free(wav);
    const s2d = try openmiles.Sample.init(driver);
    defer s2d.deinit();
    const s3d = try openmiles.Sample3D.init(driver);
    defer s3d.deinit();
    try s2d.loadFromMemory(wav, true);
    try s3d.loadFromMemory(wav, true);
    s2d.start();
    s3d.start();
    // Below the cap the combined count is the sum of both lists; at the cap it
    // saturates without resolving either tail. The CPU-percent polls scale
    // this sum by 32 and clamp at 100, so a saturated 32 reads exactly 100.
    try testing.expectEqual(@as(u32, 2), driver.getActiveSampleCountCombined(std.math.maxInt(u32)));
    try testing.expectEqual(@as(u32, 1), driver.getActiveSampleCountCombined(1));
    try testing.expectEqual(@as(u32, 0), driver.getActiveSampleCountCombined(0));
    s3d.stop();
    try testing.expectEqual(@as(u32, 1), driver.getActiveSampleCountCombined(std.math.maxInt(u32)));
}

test "Sample setVolume and setPan land on the engine fields" {
    const allocator = testing.allocator;
    const driver = try openmiles.DigitalDriver.init(allocator, 44100, 16, 2);
    defer driver.deinit();

    const sample = try openmiles.Sample.init(driver);
    defer sample.deinit();

    sample.setVolume(64);
    sample.setPan(32);
    if (openmiles.mss_version < 65) {
        // Miles 6: linear in integers over 128; far side 32 * 2 / 129
        try testing.expectApproxEqAbs(@as(f32, 0.5), sample.volume, 1e-6);
        try testing.expectApproxEqAbs(@as(f32, 64.0 / 129.0 - 1.0), sample.pan, 1e-6);
    } else {
        try testing.expect(sample.volume > 0.30 and sample.volume < 0.33); // MSS curve ^(10/6)
        try testing.expectEqual(@as(f32, -0.5), sample.pan);
    }
}

// The registry is global: AIL_active_sequence_count reports how many tracked
// sequences are playing, so register, play, stop and release must each move
// it. Asserting only the empty-registry zero passes a counter stuck at 0 or a
// register/unregister that does nothing.
test "getActiveSequenceCount follows register, play, stop and release" {
    const allocator = testing.allocator;
    const driver = try openmiles.MidiDriver.init(allocator);
    defer driver.deinit();

    const before = openmiles.getActiveSequenceCount();

    const s1 = try openmiles.Sequence.init(driver);
    // A registered but unplayed sequence is not active.
    try testing.expectEqual(before, openmiles.getActiveSequenceCount());
    s1.is_playing.store(true, .release);
    try testing.expectEqual(before + 1, openmiles.getActiveSequenceCount());

    const s2 = try openmiles.Sequence.init(driver);
    s2.is_playing.store(true, .release);
    try testing.expectEqual(before + 2, openmiles.getActiveSequenceCount());
    // Stopping one leaves the other counted.
    s1.is_playing.store(false, .release);
    try testing.expectEqual(before + 1, openmiles.getActiveSequenceCount());

    // deinit unregisters, so a released sequence stops being counted even
    // while its is_playing flag is still set.
    s2.deinit();
    try testing.expectEqual(before, openmiles.getActiveSequenceCount());
    s1.deinit();
    try testing.expectEqual(before, openmiles.getActiveSequenceCount());
}

// A sequence names its driver, and its tracking table is walked by pointer. A
// driver close marks its sequences orphaned instead of dropping them: a
// release is matched against the entry, and dropping it would leave the
// game's handle unclaimable. Every walk skips an orphan, so its freed driver
// address is never compared against a live one.
test "an orphaned playing sequence reports SEQ_PLAYINGBUTRELEASED" {
    // SMP_/SEQ_PLAYINGBUTRELEASED (16): a handle released mid-play by its
    // driver's close reports playing-but-released, not stopped. The close
    // stops the voice, so the playing state is recorded before the stop.
    const allocator = testing.allocator;
    const driver = try openmiles.MidiDriver.init(allocator);
    const seq = try openmiles.Sequence.init(driver);
    seq.start();
    try testing.expectEqual(openmiles.MidiStatus.playing, seq.status());
    openmiles.closeMidiDriver(driver);
    try testing.expectEqual(openmiles.MidiStatus.playing_but_released, seq.status());
    try testing.expectEqual(@as(u32, 16), @backingInt(seq.status())); // SEQ_PLAYINGBUTRELEASED
    seq.deinit();

    // Orphaned while stopped: no longer playing, so no released-playing code.
    const driver2 = try openmiles.MidiDriver.init(allocator);
    const seq2 = try openmiles.Sequence.init(driver2);
    openmiles.closeMidiDriver(driver2);
    try testing.expect(seq2.status() != .playing_but_released);
    seq2.deinit();
}

test "closing a MIDI driver orphans its sequences until they are released" {
    const allocator = testing.allocator;
    const before = openmiles.trackedSequenceCount();
    const live_before = openmiles.liveSequenceCount();

    const driver = try openmiles.MidiDriver.init(allocator);
    const seq = try openmiles.Sequence.init(driver);
    try testing.expectEqual(before + 1, openmiles.trackedSequenceCount());
    try testing.expectEqual(live_before + 1, openmiles.liveSequenceCount());

    openmiles.closeMidiDriver(driver);
    // Tracked, so the game's release is still claimable, but no longer live.
    try testing.expectEqual(before + 1, openmiles.trackedSequenceCount());
    try testing.expectEqual(live_before, openmiles.liveSequenceCount());

    // The handle the game holds is still its own: releasing it after the close
    // frees the sequence and takes it out of the table.
    seq.deinit();
    try testing.expectEqual(before, openmiles.trackedSequenceCount());
}

// The free behind a release is not idempotent: a second one uninitializes a
// sound and data source over freed memory and frees an address again. A game
// releasing a handle from two paths (its teardown and a sequence-closing
// driver) reaches it twice, and must end in the state one release left.
test "releasing a sequence handle twice releases it once" {
    const allocator = testing.allocator;
    const before = openmiles.trackedSequenceCount();
    const driver = try openmiles.MidiDriver.init(allocator);
    const seq = try openmiles.Sequence.init(driver);
    try testing.expectEqual(before + 1, openmiles.trackedSequenceCount());

    seq.deinit();
    try testing.expectEqual(before, openmiles.trackedSequenceCount());
    // The allocator is the leak checker, so a second free of the same handle
    // fails this test rather than passing quietly.
    seq.deinit();
    try testing.expectEqual(before, openmiles.trackedSequenceCount());

    driver.deinit();
}

test "Sample end sets done status" {
    const allocator = testing.allocator;
    const driver = try openmiles.DigitalDriver.init(allocator, 44100, 16, 2);
    defer driver.deinit();

    const sample = try openmiles.Sample.init(driver);
    defer sample.deinit();

    try testing.expectEqual(openmiles.SampleStatus.done, sample.status()); // SMP_DONE default

    sample.end();
    try testing.expectEqual(openmiles.SampleStatus.done, sample.status());
}

test "AIL_stop_sample is a no-op unless the sample is SMP_PLAYING (SDK)" {
    // SDK wavefile.cpp AIL_API_stop_sample early-outs unless status==SMP_PLAYING,
    // so stopping a never-played or finished sample must NOT report SMP_STOPPED.
    const s = try loadedSample(testing.allocator, 64, 1, 8000);
    const drv = s.driver;
    defer drv.deinit();
    defer s.deinit();

    // Never started -> SMP_DONE; stop must leave it DONE (not STOPPED).
    try testing.expectEqual(@as(u32, 2), api_digital.AIL_sample_status(s)); // SMP_DONE
    api_digital.AIL_stop_sample(s);
    try testing.expectEqual(@as(u32, 2), api_digital.AIL_sample_status(s)); // still SMP_DONE

    // Finished sample (end -> DONE): stop is likewise a no-op.
    s.end();
    api_digital.AIL_stop_sample(s);
    try testing.expectEqual(@as(u32, 2), api_digital.AIL_sample_status(s)); // still SMP_DONE
}

test "Sample start on uninitialized resets done flag" {
    const allocator = testing.allocator;
    const driver = try openmiles.DigitalDriver.init(allocator, 44100, 16, 2);
    defer driver.deinit();

    const sample = try openmiles.Sample.init(driver);
    defer sample.deinit();

    sample.end();
    try testing.expectEqual(openmiles.SampleStatus.done, sample.status());

    // start() on an uninitialized sample cannot play; status stays SMP_DONE
    // (not SMP_STOPPED: nothing was explicitly stopped).
    sample.start();
    try testing.expectEqual(openmiles.SampleStatus.done, sample.status());
}

test "Sequence start agrees with its reported status" {
    const allocator = testing.allocator;
    const driver = try openmiles.MidiDriver.init(allocator);
    defer driver.deinit();

    const seq = try openmiles.Sequence.init(driver);
    defer seq.deinit();

    // start() on a never-loaded sequence: ensureSoundInitialized succeeds (no
    // soundfont needed for the empty sound) and ma_sound_start succeeds on the
    // null-device engine, so the documented outcome is .playing with is_done
    // cleared. Pin it, so a start() that leaves the sequence stopped fails
    // (branching on is_playing only checked status() against its own flag).
    seq.start();
    try testing.expect(seq.is_playing.load(.acquire));
    try testing.expect(!seq.is_paused);
    try testing.expect(!seq.is_done.load(.acquire));
    try testing.expect(!seq.was_stopped.load(.acquire));
    try testing.expectEqual(openmiles.MidiStatus.playing, seq.status());
    try testing.expectEqual(@as(u32, 4), @backingInt(seq.status())); // SEQ_PLAYING
}

test "Sequence start twice does not rewind a playing sequence" {
    const allocator = testing.allocator;
    const driver = try openmiles.MidiDriver.init(allocator);
    defer driver.deinit();

    const seq = try openmiles.Sequence.init(driver);
    defer seq.deinit();

    seq.start();
    seq.setMsPosition(1234);
    try testing.expectEqual(@as(i32, 1234), seq.getMsPosition().current);
    seq.start();
    try testing.expect(seq.is_playing.load(.acquire));
    try testing.expectEqual(@as(i32, 1234), seq.getMsPosition().current);
}

test "AIL_set/stream_reverb + AIL_quick_set_reverb param roles (level, reflect, decay)" {
    const drv = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer drv.deinit();
    const s = try openmiles.Sample.init(drv);
    defer s.deinit();
    const sq = @import("api/stream.zig");
    const qk2 = @import("api/quick.zig");
    // Stream set/get round-trips with the SDK slot order.
    sq.AIL_set_stream_reverb(s, 0.5, 0.1, 0.8); // level, reflect, decay
    var level: f32 = 0;
    var reflect: f32 = 0;
    var decay: f32 = 0;
    sq.AIL_stream_reverb(s, &level, &reflect, &decay);
    try testing.expect(@abs(level - 0.5) < 0.001 and @abs(reflect - 0.1) < 0.001 and @abs(decay - 0.8) < 0.001);
    // quick_set_reverb uses the same order; verify via the sample-reverb getter.
    qk2.AIL_quick_set_reverb(s, 0.25, 0.2, 0.6);
    api_digital.AIL_sample_reverb(s, &level, &reflect, &decay);
    try testing.expect(@abs(level - 0.25) < 0.001 and @abs(reflect - 0.2) < 0.001 and @abs(decay - 0.6) < 0.001);
}

test "AIL_set/sample_reverb param roles: (level, reflect_time, decay_time) (SDK)" {
    const drv = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer drv.deinit();
    const s = try openmiles.Sample.init(drv);
    defer s.deinit();
    // SDK order: reverb_level, reverb_reflect_time, reverb_decay_time.
    api_digital.AIL_set_sample_reverb(s, 0.5, 0.1, 0.8);
    var level: f32 = 0;
    var reflect: f32 = 0;
    var decay: f32 = 0;
    api_digital.AIL_sample_reverb(s, &level, &reflect, &decay);
    try testing.expect(@abs(level - 0.5) < 0.001); // wet level round-trips in slot 1
    try testing.expect(@abs(reflect - 0.1) < 0.001); // reflect time in slot 2
    try testing.expect(@abs(decay - 0.8) < 0.001); // decay time in slot 3 (was misread as room_type)
}

test "Sample setReverb and getReverb roundtrip" {
    const allocator = testing.allocator;
    const driver = try openmiles.DigitalDriver.init(allocator, 44100, 16, 2);
    defer driver.deinit();

    const sample = try openmiles.Sample.init(driver);
    defer sample.deinit();

    sample.setReverb(2.5, 0.7, 0.3);
    const rev = sample.getReverb();
    try testing.expectEqual(@as(f32, 2.5), rev.room_type);
    try testing.expectEqual(@as(f32, 0.7), rev.level);
    try testing.expectEqual(@as(f32, 0.3), rev.reflect_time);
}

test "Sample setReverb NaN room type builds no feedback tail" {
    // std.math.clamp maps NaN to its upper bound, so a NaN room_type used to
    // become decay 0.95 (the longest tail) instead of no tail. The stored
    // fields still round-trip verbatim; only the node decay changes.
    const allocator = testing.allocator;
    const driver = try openmiles.DigitalDriver.init(allocator, 44100, 16, 2);
    defer driver.deinit();

    const sample = try openmiles.Sample.init(driver);
    defer sample.deinit();

    const wav = try zeroWav(allocator);
    defer allocator.free(wav);
    try sample.loadFromMemory(wav, true);
    sample.setReverb(std.math.nan(f32), 0.7, 0.3);
    try testing.expect(sample.reverb_node != null);
    try testing.expectEqual(@as(f32, 0.0), openmiles.ma.ma_delay_node_get_decay(sample.reverb_node.?));
}

test "reverb delay rounds to the nearest frame at the engine rate" {
    // 0.3 s at 44100 Hz is 13230 frames exactly; in f32 the product is
    // 13229.999... and truncation gave 13229.
    const allocator = testing.allocator;
    const driver = try openmiles.DigitalDriver.init(allocator, 44100, 16, 2);
    defer driver.deinit();
    const sample = try openmiles.Sample.init(driver);
    defer sample.deinit();
    const wav = try zeroWav(allocator);
    defer allocator.free(wav);
    try sample.loadFromMemory(wav, true);
    sample.setReverb(2.5, 0.7, 0.3);
    try testing.expectEqual(@as(u32, 13230), sample.reverb_delay_frames);
}

test "v9 loop samples count per-channel samples as frames on stereo samples" {
    // Per-channel samples are already frames (one per channel per frame):
    // 3 samples is frame 3, not frame 1.5 rounded or floored, so 3/4000 on
    // stereo 16-bit (4 bytes/frame) is frames 3/4000, bytes 12/16000.
    // Dividing by the channel count (ae00b23's predecessor, whose
    // expectation was 2/2000) halved a stereo loop; the per-channel test
    // below pins the same 100->400 semantics.
    const s = try loadedSample(testing.allocator, 4096, 2, 8000); // stereo 16-bit
    const drv = s.driver;
    defer drv.deinit();
    defer s.deinit();
    try testing.expectEqual(@as(i32, 1), api_v9.AIL_set_sample_loop_samples(s, 3, 4000));
    try testing.expectEqual(@as(u64, 3), s.loop_start_frame);
    try testing.expectEqual(@as(u64, 4000), s.loop_end_frame);
    try testing.expectEqual(@as(u32, 4), s.bytesPerFrame());
}

test "v9 loop samples on IMA ADPCM land at the requested frames" {
    // The samples form counts decoded frames; the byte setter it feeds counts
    // compressed-block bytes. frame*decoded-bpf there re-mapped through the
    // block ratio and looped blocks away from the request.
    const drv = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer drv.deinit();
    const wav = try imaAdpcmWav(testing.allocator, 20);
    defer testing.allocator.free(wav);
    const s = try openmiles.Sample.init(drv);
    defer s.deinit();
    try s.loadFromMemory(wav, false);
    try testing.expectEqual(@as(i32, 1), api_v9.AIL_set_sample_loop_samples(s, 7119, 18306));
    try testing.expectEqual(@as(u64, 7119), s.loop_start_frame);
    try testing.expectEqual(@as(u64, 18306), s.loop_end_frame);
}

test "huge finite cone angles saturate to a bounded value" {
    // f32max degrees * pi/180 stays finite (~5.9e36 rad), but an angle
    // that large is noise to the spatializer's cos(). Saturation keeps
    // both signs bounded (1.0e6 degrees) and audible-equivalent.
    const drv = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer drv.deinit();
    const s = try openmiles.Sample3D.init(drv);
    defer s.deinit();
    const wav = try zeroWav(testing.allocator);
    defer testing.allocator.free(wav);
    try s.loadFromMemory(wav, true);

    api_3d.AIL_set_3D_sample_cone(@ptrCast(s), std.math.floatMax(f32), -std.math.floatMax(f32), 127);
    // Exact saturated bound (1.0e6 deg in radians), not merely finite: an
    // unsaturating setter stores ~5.9e36 rad, finite but spatializer noise.
    try testing.expectApproxEqAbs(@as(f32, 1.0e6 * openmiles.deg2rad), s.cone_inner_rad, 1.0);
    try testing.expectApproxEqAbs(@as(f32, -1.0e6 * openmiles.deg2rad), s.cone_outer_rad, 1.0);
    var inner: f32 = 0;
    var outer: f32 = 0;
    var gain: i32 = 0;
    api_3d.AIL_3D_sample_cone(@ptrCast(s), &inner, &outer, &gain);
    try testing.expectApproxEqAbs(@as(f32, 1.0e6), inner, 1.0);
    try testing.expectApproxEqAbs(@as(f32, -1.0e6), outer, 1.0);
    try testing.expectEqual(@as(i32, 127), gain);

    // The v7 degree-native twin gets the same saturation at the ma boundary:
    // its stored degrees stay at the raw input, so the radian conversion
    // must clamp to exactly 1.0e6 degrees worth of radians.
    const s2 = try openmiles.Sample.init(drv);
    defer s2.deinit();
    api_v7.AIL_set_sample_3D_cone(s2, std.math.floatMax(f32), 90.0, 1.0);
    try testing.expectApproxEqAbs(@as(f32, 1.0e6 * openmiles.deg2rad), openmiles.coneRadFromDeg(s2.s3d_cone_inner_deg), 1.0);
}

test "AIL_controller_value inverts the tsf volume cube and rounds pan to nearest" {
    const allocator = testing.allocator;
    const driver = try openmiles.MidiDriver.init(allocator);
    defer driver.deinit();
    var image: [4096]u8 = undefined;
    const len = minimalSf2(&image, 0);
    _ = try driver.loadSoundfontImage(image[0..len].ptr, @intCast(len));
    const seq = try openmiles.Sequence.init(driver);
    defer seq.deinit();
    const mdi: ?*openmiles.MidiDriver = driver;

    // CC 7 = 64: tsf stores ((8192/16383) * 1)^3 through its dB round trip, so
    // the getter must cube-root before rescaling or it answers 16 for 64.
    api_midi.AIL_send_channel_voice_message(mdi, seq, 0xB0, 7, 64);
    try testing.expectEqual(@as(i32, 64), api_midi.AIL_controller_value(seq, 0, 7));
    // CC 7 = 0 is the dB floor (-100 dB), not exactly 0 gain; it still reads 0.
    api_midi.AIL_send_channel_voice_message(mdi, seq, 0xB0, 7, 0);
    try testing.expectEqual(@as(i32, 0), api_midi.AIL_controller_value(seq, 0, 7));
    // CC 10 = 64 (centre): 8192/16383 lands at scaled 63.50, which truncated
    // to 63; rounded it reads back the 64 it was set with.
    api_midi.AIL_send_channel_voice_message(mdi, seq, 0xB0, 10, 64);
    try testing.expectEqual(@as(i32, 64), api_midi.AIL_controller_value(seq, 0, 10));
    api_midi.AIL_send_channel_voice_message(mdi, seq, 0xB0, 10, 0);
    try testing.expectEqual(@as(i32, 0), api_midi.AIL_controller_value(seq, 0, 10));
    // Controllers tsf does not store (modulation wheel here) still read back
    // the value they were set with; an unset one reads its MIDI default 0.
    api_midi.AIL_send_channel_voice_message(mdi, seq, 0xB0, 1, 99);
    try testing.expectEqual(@as(i32, 99), api_midi.AIL_controller_value(seq, 0, 1));
    try testing.expectEqual(@as(i32, 0), api_midi.AIL_controller_value(seq, 0, 91));
    try testing.expectEqual(@as(i32, 0), api_midi.AIL_controller_value(seq, 0, 128));
}

test "MDI_DEFAULT_BEND_RANGE pref sets the tsf pitch range a sequence load starts from" {
    // The pref is seeded (see the preference tests) but tsf channels default
    // to a hard-coded 2 semitones: a game that raises the default range
    // before loading a sequence must get bends at that range, and a reload
    // must drop the predecessor file's range back to the pref.
    const allocator = testing.allocator;
    const driver = try openmiles.MidiDriver.init(allocator);
    defer driver.deinit();
    var image: [4096]u8 = undefined;
    const len = minimalSf2(&image, 0);
    _ = try driver.loadSoundfontImage(image[0..len].ptr, @intCast(len));
    const seq = try openmiles.Sequence.init(driver);
    defer seq.deinit();
    const sf = driver.soundfont.?;
    // A predecessor's RPN 0 range (12 semitones) on channel 0.
    _ = openmiles.tsf.tsf_channel_set_pitchrange(sf, 0, 12.0);
    // The game raises the default bend range, then loads a sequence.
    const slot: u32 = if (openmiles.mss_version >= 90) 26 else @backingInt(openmiles.Pref.MDI_DEFAULT_BEND_RANGE);
    const prev = openmiles.setPreference(slot, 7);
    defer _ = openmiles.setPreference(slot, prev);
    const smf = "MThd" ++ "\x00\x00\x00\x06" ++ "\x00\x00\x00\x01\x00\x78" ++ "MTrk" ++ "\x00\x00\x00\x08" ++ "\x00\x90\x3C\x40" ++ "\x00\xFF\x2F\x00";
    var smf_buf: [smf.len]u8 = undefined;
    @memcpy(&smf_buf, smf);
    try seq.load(&smf_buf, @intCast(smf_buf.len));
    try testing.expectEqual(@as(f32, 7.0), openmiles.tsf.tsf_channel_get_pitchrange(sf, 0));
    try testing.expectEqual(@as(f32, 7.0), openmiles.tsf.tsf_channel_get_pitchrange(sf, 15));
}

test "AIL_3D_sample_cone outer volume clamps to the 0..127 domain" {
    const drv = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer drv.deinit();
    const s = try openmiles.Sample3D.init(drv);
    defer s.deinit();
    // The attribute path stores any finite cone volume verbatim, so 3.0 and
    // -1.0 reach the getter: the 0..127 answer is the clamped endpoint, not
    // 381 / -126 from scaling the raw float.
    var cone_vol: i32 = -1;
    s.cone_outer_volume = 3.0;
    api_3d.AIL_3D_sample_cone(@ptrCast(s), null, null, &cone_vol);
    try testing.expectEqual(@as(i32, 127), cone_vol);
    s.cone_outer_volume = -1.0;
    api_3d.AIL_3D_sample_cone(@ptrCast(s), null, null, &cone_vol);
    try testing.expectEqual(@as(i32, 0), cone_vol);
    s.cone_outer_volume = std.math.nan(f32);
    api_3d.AIL_3D_sample_cone(@ptrCast(s), null, null, &cone_vol);
    try testing.expectEqual(@as(i32, 0), cone_vol);
}

test "DLS filter preference keeps the previous value on non-finite input" {
    const driver = try openmiles.MidiDriver.init(testing.allocator);
    defer driver.deinit();

    var cutoff: f32 = 0.5;
    api_dls.AIL_set_filter_DLS_preference(driver, "cutoff", @ptrCast(&cutoff));
    var back: f32 = 0;
    api_dls.AIL_filter_DLS_attribute(driver, "cutoff", @ptrCast(&back));
    try testing.expectEqual(@as(f32, 0.5), back);

    var nan_val: f32 = std.math.nan(f32);
    api_dls.AIL_set_filter_DLS_preference(driver, "cutoff", @ptrCast(&nan_val));
    var inf_val: f32 = std.math.inf(f32);
    api_dls.AIL_set_filter_DLS_preference(driver, "compression", @ptrCast(&inf_val));
    api_dls.AIL_filter_DLS_attribute(driver, "cutoff", @ptrCast(&back));
    try testing.expectEqual(@as(f32, 0.5), back);
    var comp: f32 = -1;
    api_dls.AIL_filter_DLS_attribute(driver, "compression", @ptrCast(&comp));
    try testing.expectEqual(@as(f32, 0.0), comp);
    // Attribute identity is textkey-folded (case plus NFC), as every other
    // name registry: a decomposed accent on a neighbouring spelling must
    // not alias "cutoff", and a folded case spelling still drives it.
    var folded: f32 = 0.25;
    api_dls.AIL_set_filter_DLS_preference(driver, "CUTOFF", @ptrCast(&folded));
    api_dls.AIL_filter_DLS_attribute(driver, "Cutoff", @ptrCast(&back));
    try testing.expectEqual(@as(f32, 0.25), back);
    api_dls.AIL_filter_DLS_attribute(driver, "cut\u{301}off", @ptrCast(&back));
    try testing.expectEqual(@as(f32, 0.0), back);
}

test "re-initing a reverbed sample clears the reflection time" {
    // AIL_init_sample on a recycled handle clears the dry/wet/room-type state;
    // the reflection time is the delay the dropped node was built with, and
    // leaving it behind made AIL_sample_reverb report the previous sample's
    // value and made setReverbLevels reuse it instead of the default.
    const allocator = testing.allocator;
    const driver = try openmiles.DigitalDriver.init(allocator, 44100, 16, 2);
    defer driver.deinit();

    const sample = try openmiles.Sample.init(driver);
    defer sample.deinit();

    sample.setReverb(2.5, 0.7, 0.3);
    sample.reset();
    const rev = sample.getReverb();
    try testing.expectEqual(@as(f32, 0.0), rev.room_type);
    try testing.expectEqual(@as(f32, 0.0), rev.level);
    try testing.expectEqual(@as(f32, 0.0), rev.reflect_time);
}

test "Sample setReverb with zero level clears reverb" {
    const allocator = testing.allocator;
    const driver = try openmiles.DigitalDriver.init(allocator, 44100, 16, 2);
    defer driver.deinit();

    const sample = try openmiles.Sample.init(driver);
    defer sample.deinit();

    sample.setReverb(2.5, 0.7, 0.3);
    sample.setReverb(0.0, 0.0, 0.0);
    const rev = sample.getReverb();
    try testing.expectEqual(@as(f32, 0.0), rev.room_type);
    try testing.expectEqual(@as(f32, 0.0), rev.level);
    try testing.expectEqual(@as(f32, 0.0), rev.reflect_time);
}

test "reloading a reverbed sample frees its delay node (no leaks)" {
    // A sample given reverb and then reloaded kept the delay node allocated and
    // wired to the engine: every load path tears playback state down and
    // remounts, so reloading a streaming sample with reverb set leaked one node
    // per reload.
    const allocator = testing.allocator;
    const driver = try openmiles.DigitalDriver.init(allocator, 44100, 16, 2);
    defer driver.deinit();

    const sample = try openmiles.Sample.init(driver);
    defer sample.deinit();

    var pcm: [512]u8 = undefined;
    const wav = try openmiles.buildWavFromPcm(allocator, &pcm, 1, 44100, 16);
    defer allocator.free(wav);

    try sample.loadFromOwnedMemory(try allocator.dupe(u8, wav));
    sample.setReverb(2.5, 0.7, 0.3);
    try testing.expect(sample.reverb_node != null);
    // Reload several times; each mount must release the previous node, so the
    // leak-checked allocator sees a steady state rather than one node per pass.
    for (0..4) |_| {
        const copy = try allocator.dupe(u8, wav);
        // loadFromOwnedMemory owns the copy on success and failure alike.
        try sample.loadFromOwnedMemory(copy);
        try testing.expect(sample.reverb_node == null);
        sample.setReverb(2.5, 0.7, 0.3);
        try testing.expect(sample.reverb_node != null);
    }
}

test "Sample3D setOrientation stores all components" {
    const allocator = testing.allocator;
    const driver = try openmiles.DigitalDriver.init(allocator, 44100, 16, 2);
    defer driver.deinit();

    const s = try openmiles.Sample3D.init(driver);
    defer s.deinit();

    s.setOrientation(1.0, 0.0, 0.0, 0.0, 1.0, 0.0);
    try testing.expectEqual(@as(f32, 1.0), s.orient_fx);
    try testing.expectEqual(@as(f32, 0.0), s.orient_fy);
    try testing.expectEqual(@as(f32, 0.0), s.orient_fz);
    try testing.expectEqual(@as(f32, 0.0), s.orient_ux);
    try testing.expectEqual(@as(f32, 1.0), s.orient_uy);
    try testing.expectEqual(@as(f32, 0.0), s.orient_uz);

    // SDK normalizes face & up: (0,0,5)->(0,0,1), (0,3,4)->(0,0.6,0.8).
    s.setOrientation(0.0, 0.0, 5.0, 0.0, 3.0, 4.0);
    try testing.expect(@abs(s.orient_fz - 1.0) < 0.001 and @abs(s.orient_fx) < 0.001);
    try testing.expect(@abs(s.orient_uy - 0.6) < 0.001 and @abs(s.orient_uz - 0.8) < 0.001);
}

test "AIL_set_sample_file loads a whole image and reports failure on garbage" {
    // The C entry point games call to hand a sample its audio: 1 on success, 0
    // on a failed load (with AIL_last_error naming it), so "always 1" or
    // "always 0" fails.
    const driver = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer driver.deinit();

    const s = try openmiles.Sample.init(driver);
    defer s.deinit();
    try testing.expect(!s.is_initialized);

    const wav = try zeroWav(testing.allocator);
    defer testing.allocator.free(wav);
    // A negative block means "the whole image"; the size is read from the header.
    try testing.expectEqual(@as(i32, 1), api_digital.AIL_set_sample_file(s, wav.ptr, -1));
    try testing.expect(s.is_initialized);
    try testing.expectEqual(openmiles.SampleStatus.done, s.status()); // loaded, never played

    // An explicit size takes the same path and must agree with the header read.
    const s2 = try openmiles.Sample.init(driver);
    defer s2.deinit();
    try testing.expectEqual(@as(i32, 1), api_digital.AIL_set_sample_file(s2, wav.ptr, @intCast(wav.len)));
    try testing.expect(s2.is_initialized);

    // Garbage is the negative case: the load fails, the return says so, and the
    // sample is not left half-initialized claiming a working sound.
    const s3 = try openmiles.Sample.init(driver);
    defer s3.deinit();
    var junk = "\xDE\xAD\xBE\xEF\xDE\xAD\xBE\xEF\xDE\xAD\xBE\xEF\xDE\xAD\xBE\xEF".*;
    try testing.expectEqual(@as(i32, 0), api_digital.AIL_set_sample_file(s3, @ptrCast(&junk), -1));
    try testing.expect(!s3.is_initialized);
    try testing.expect(!std.mem.eql(u8, "No error", std.mem.span(api_digital.AIL_last_error())));

    // A null handle is the SDK null guard, not a load.
    try testing.expectEqual(@as(i32, 0), api_digital.AIL_set_sample_file(null, wav.ptr, -1));
}

test "Sample loadFromMemory initializes sample" {
    const allocator = testing.allocator;
    const driver = try openmiles.DigitalDriver.init(allocator, 44100, 16, 2);
    defer driver.deinit();

    const sample = try openmiles.Sample.init(driver);
    defer sample.deinit();

    try testing.expect(!sample.is_initialized);

    const wav = try zeroWav(allocator);
    defer allocator.free(wav);

    try sample.loadFromMemory(wav, true);
    try testing.expect(sample.is_initialized);
    try testing.expectEqual(openmiles.SampleStatus.done, sample.status()); // loaded, never played -> SMP_DONE
}

test "Sample loadFromBoundedPointer mounts via bounded callbacks" {
    const allocator = testing.allocator;
    const driver = try openmiles.DigitalDriver.init(allocator, 44100, 16, 2);
    defer driver.deinit();

    const sample = try openmiles.Sample.init(driver);
    defer sample.deinit();

    const wav = try zeroWav(allocator);
    defer allocator.free(wav);

    // The size-less pointer path mounts through bounded read/seek callbacks
    // instead of fabricating a slice the caller's buffer may not back.
    try sample.loadFromBoundedPointer(wav.ptr, wav.len);
    try testing.expect(sample.is_initialized);
    try testing.expect(sample.bounded_mem_ctx != null);
    // The WAV hint is read from a bounded copy of the proven head, so a WAV
    // mounted here reports its mono 8-bit frame size like a sliced load.
    try testing.expectEqual(@as(u32, 1), sample.src_bpf);

    // A lying RIFF size declares far more than the allocation holds. The
    // sized branch must read through the bounded callbacks (EOF at the
    // declared bound is past the buffer, so the truncated head still
    // decodes the real frames) instead of slicing the declared extent.
    const lie = try openmiles.Sample.init(driver);
    defer lie.deinit();
    const lying = try zeroWav(allocator);
    defer allocator.free(lying);
    std.mem.writeInt(u32, lying[4..8], 0x01000000, .little);
    try lie.loadFromUnownedMemoryUnknownSize(lying.ptr);
    try testing.expect(lie.is_initialized);
    try testing.expect(lie.bounded_mem_ctx != null);
    try testing.expectEqual(@as(u32, 1), lie.src_bpf);

    // A streaming sentinel (OGG/MP3/FLAC) routes here too. Reads are bounded by
    // the 16 MB sentinel window, so the backing allocation must cover it for
    // failure to be deterministic; the all-zero payload makes every decoder
    // reject the stream once it hits the window's end.
    const s2 = try openmiles.Sample.init(driver);
    defer s2.deinit();
    const ogg = try allocator.alloc(u8, openmiles.streaming_sentinel_size + 1);
    defer allocator.free(ogg);
    @memcpy(ogg[0..4], "OggS");
    @memset(ogg[4..], 0);
    try testing.expectError(error.DecoderInitFailed, s2.loadFromUnownedMemoryUnknownSize(ogg.ptr));
    try testing.expect(!s2.is_initialized);
}

test "a lying RIFF size reads nothing past the caller's buffer" {
    // The WAV ends at a no-access page, so a read past its last byte faults
    // on every OS instead of landing in whatever heap follows it.
    const allocator = testing.allocator;
    const driver = try openmiles.DigitalDriver.init(allocator, 44100, 16, 2);
    defer driver.deinit();
    const wav = try zeroWav(allocator);
    defer allocator.free(wav);
    std.mem.writeInt(u32, wav[4..8], 0x01000000, .little);

    const page = std.heap.pageSize();
    const body_len = std.mem.alignForward(usize, wav.len, page);
    const region = try std.heap.page_allocator.alignedAlloc(u8, .fromByteUnits(std.heap.page_size_min), body_len + page);
    defer std.heap.page_allocator.free(region);
    const guard: []align(std.heap.page_size_min) u8 = @alignCast(region[body_len..]);
    try std.process.protectMemory(guard, .{});
    defer std.process.protectMemory(guard, .{ .read = true, .write = true }) catch unreachable;
    const placed = region[body_len - wav.len .. body_len];
    @memcpy(placed, wav);

    const s = try openmiles.Sample.init(driver);
    defer s.deinit();
    try s.loadFromUnownedMemoryUnknownSize(placed.ptr);
    try testing.expect(s.is_initialized);
    try testing.expectEqual(@as(u32, 1), s.src_bpf);
}

var sob_cb_fired: bool = false;
var sob_cb_count: u32 = 0;
fn testSobCallback(s: ?*anyopaque) callconv(.winapi) void {
    _ = s;
    sob_cb_fired = true;
    sob_cb_count += 1;
}

var eos_cb_count: u32 = 0;
fn testEosCallback(s: ?*anyopaque) callconv(.winapi) void {
    _ = s;
    eos_cb_count += 1;
}

test "AIL_stream_loop_count: -1 on null, remaining count otherwise (SDK preload path)" {
    // SDK mssstrm.cpp returns -1 for a null stream and, for a preloaded stream,
    // delegates to AIL_sample_loop_count (the remaining loop count).
    try testing.expectEqual(@as(i32, -1), api_stream.AIL_stream_loop_count(null));

    const driver = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer driver.deinit();
    const s = try openmiles.Sample.init(driver);
    defer s.deinit();
    const wav = try zeroWav(testing.allocator);
    defer testing.allocator.free(wav);
    try s.loadFromMemory(wav, false);

    api_stream.AIL_set_stream_loop_count(s, 3);
    try testing.expectEqual(@as(i32, 3), api_stream.AIL_stream_loop_count(s));
    // Consistent with the sample-handle view of the same loop count.
    try testing.expectEqual(@as(i32, 3), api_digital.AIL_sample_loop_count(s));

    // AIL_stream_position returns S32 -1 on a null stream (mssstrm.cpp), and the
    // byte position otherwise.
    try testing.expectEqual(@as(i32, -1), api_stream.AIL_stream_position(null));
    try testing.expectEqual(@as(i32, 0), api_stream.AIL_stream_position(s)); // fresh: pos 0
}

test "AIL_stream_status: paused/never-started -> SMP_STOPPED, playing -> PLAYING (SDK)" {
    // SDK mssstrm.cpp: a paused or not-yet-started stream is SMP_STOPPED,
    // unlike a plain sample (paused 2D: SMP_PLAYING; never started: SMP_DONE).
    const driver = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer driver.deinit();
    const s = try openmiles.Sample.init(driver);
    defer s.deinit();
    const pcm: [8820]u8 = @splat(0);
    const wav = try openmiles.buildWavFromPcm(testing.allocator, &pcm, 1, 44100, 8);
    defer testing.allocator.free(wav);
    try s.loadFromMemory(wav, false);

    // Null stream -> SMP error -1 (S32).
    try testing.expectEqual(@as(i32, -1), api_stream.AIL_stream_status(null));
    // Opened but never started -> SMP_STOPPED (8), not SMP_DONE.
    try testing.expectEqual(@as(i32, 8), api_stream.AIL_stream_status(s));
    // Started -> SMP_PLAYING (4).
    api_stream.AIL_start_stream(s);
    try testing.expectEqual(@as(i32, 4), api_stream.AIL_stream_status(s));
    // Paused -> SMP_STOPPED (8), unlike a paused 2D sample (which is SMP_PLAYING).
    api_stream.AIL_pause_stream(s, 1);
    try testing.expectEqual(@as(i32, 8), api_stream.AIL_stream_status(s));
    try testing.expectEqual(@as(u32, 4), api_digital.AIL_sample_status(s)); // 2D view still PLAYING
    // Unpaused -> SMP_PLAYING again.
    api_stream.AIL_pause_stream(s, 0);
    try testing.expectEqual(@as(i32, 4), api_stream.AIL_stream_status(s));
}

test "AIL_end_3D_sample fires the 3D EOS callback once (live->DONE only)" {
    const driver = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer driver.deinit();
    const s = try openmiles.Sample3D.init(driver);
    defer s.deinit();
    const wav = try zeroWav(testing.allocator);
    defer testing.allocator.free(wav);
    try s.loadFromMemory(wav, true);
    const sp: *anyopaque = @ptrCast(s);

    eos_cb_count = 0;
    _ = api_3d.AIL_register_3D_EOS_callback(sp, @ptrCast(@constCast(&testEosCallback)));

    // Fresh (already SMP_DONE) -> end fires nothing.
    api_3d.AIL_end_3D_sample(sp);
    try testing.expectEqual(@as(u32, 0), eos_cb_count);
    // Start -> playing, end -> one firing.
    api_3d.AIL_start_3D_sample(sp);
    api_3d.AIL_end_3D_sample(sp);
    try testing.expectEqual(@as(u32, 1), eos_cb_count);
    // Already done -> no re-fire.
    api_3d.AIL_end_3D_sample(sp);
    try testing.expectEqual(@as(u32, 1), eos_cb_count);
}

test "AIL_end_sample fires the EOS callback once (only on the live->DONE transition)" {
    // SDK wavefile.cpp AIL_API_end_sample sets SMP_DONE and fires EOB+EOS only
    // if the sample was not already done: ending a never-played (SMP_DONE)
    // sample fires nothing, and a second end() does not re-fire.
    const driver = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer driver.deinit();
    const s = try openmiles.Sample.init(driver);
    defer s.deinit();
    const wav = try zeroWav(testing.allocator);
    defer testing.allocator.free(wav);
    try s.loadFromMemory(wav, true);

    eos_cb_count = 0;
    _ = api_digital.AIL_register_EOS_callback(s, @ptrCast(@constCast(&testEosCallback)));

    // Fresh sample is already SMP_DONE -> end() fires nothing.
    api_digital.AIL_end_sample(s);
    try testing.expectEqual(@as(u32, 0), eos_cb_count);

    // Start (now SMP_PLAYING), then end -> one EOS firing.
    api_digital.AIL_start_sample(s);
    api_digital.AIL_end_sample(s);
    try testing.expectEqual(@as(u32, 1), eos_cb_count);

    // Already done again -> no re-fire.
    api_digital.AIL_end_sample(s);
    try testing.expectEqual(@as(u32, 1), eos_cb_count);
}

test "AIL_end_sample on a stopped sample fires nothing (repeat end is the same operation)" {
    // The SDK fires end callbacks only on the live->DONE transition; a
    // stopped sample never started this play, so end is already terminal
    // for it and a retried end must stay a no-op.
    const driver = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer driver.deinit();
    const s = try openmiles.Sample.init(driver);
    defer s.deinit();
    const wav = try zeroWav(testing.allocator);
    defer testing.allocator.free(wav);
    try s.loadFromMemory(wav, true);

    eos_cb_count = 0;
    _ = api_digital.AIL_register_EOS_callback(s, @ptrCast(@constCast(&testEosCallback)));

    api_digital.AIL_start_sample(s);
    api_digital.AIL_stop_sample(s);
    try testing.expectEqual(openmiles.SampleStatus.stopped, s.status());
    api_digital.AIL_end_sample(s);
    try testing.expectEqual(@as(u32, 0), eos_cb_count);
    try testing.expectEqual(openmiles.SampleStatus.stopped, s.status());
    api_digital.AIL_end_sample(s);
    try testing.expectEqual(@as(u32, 0), eos_cb_count);
}

test "double resume of a playing 2D sample is a no-op (retry safety)" {
    const driver = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer driver.deinit();
    const s = try openmiles.Sample.init(driver);
    defer s.deinit();
    const wav = try zeroWav(testing.allocator);
    defer testing.allocator.free(wav);
    try s.loadFromMemory(wav, true);
    s.start();
    s.setMsPosition(50);
    s.resumePlayback();
    const p1 = s.getMsPosition().current;
    s.resumePlayback();
    const p2 = s.getMsPosition().current;
    try testing.expect(p1 >= 40);
    try testing.expectEqual(p1, p2);
    try testing.expectEqual(openmiles.SampleStatus.playing, s.status());
}

test "AIL_register_SOB_callback: the callback actually fires on AIL_start_sample" {
    // Registration round-trips elsewhere; this checks that a registered
    // Start-Of-Buffer callback is invoked (AILSAMPLECB void(HSAMPLE)) when the
    // sample starts, not merely stored. Start fires SOB synchronously, so this
    // is deterministic.
    const allocator = testing.allocator;
    const driver = try openmiles.DigitalDriver.init(allocator, 44100, 16, 2);
    defer driver.deinit();
    const s = try openmiles.Sample.init(driver);
    defer s.deinit();
    const wav = try zeroWav(allocator);
    defer allocator.free(wav);
    try s.loadFromMemory(wav, true);

    sob_cb_fired = false;
    const prev = api_digital.AIL_register_SOB_callback(s, @ptrCast(@constCast(&testSobCallback)));
    try testing.expectEqual(@as(?*anyopaque, null), prev); // no prior callback
    api_digital.AIL_start_sample(s);
    try testing.expect(sob_cb_fired);
}

test "AIL_start_sample twice in a row does not restart or re-fire SOB" {
    // A double-click or a retried start must not rewind a playing sample
    // or notify SOB twice: the second start is the same logical operation.
    const allocator = testing.allocator;
    const s = try loadedSample(allocator, 44100 * 2 * 2, 1, 44100);
    const drv = s.driver;
    defer drv.deinit();
    defer s.deinit();

    sob_cb_count = 0;
    _ = api_digital.AIL_register_SOB_callback(s, @ptrCast(@constCast(&testSobCallback)));
    api_digital.AIL_start_sample(s);
    try testing.expectEqual(@as(u32, 1), sob_cb_count);

    s.setMsPosition(500);
    const before = s.getMsPosition().current;
    try testing.expect(before >= 500);

    api_digital.AIL_start_sample(s);
    try testing.expectEqual(@as(u32, 1), sob_cb_count);
    try testing.expectEqual(openmiles.SampleStatus.playing, s.status());
    // Position did not rewind to 0.
    try testing.expect(s.getMsPosition().current >= 500);
}

test "AIL_schedule_start_sample twice with the same time does not restart or re-fire SOB" {
    // A retried schedule (same mix time) is the same logical operation as a
    // retried start: it must not rewind or notify SOB a second time.
    const allocator = testing.allocator;
    const s = try loadedSample(allocator, 44100 * 2 * 2, 1, 44100);
    const drv = s.driver;
    defer drv.deinit();
    defer s.deinit();

    sob_cb_count = 0;
    _ = api_digital.AIL_register_SOB_callback(s, @ptrCast(@constCast(&testSobCallback)));
    api_v9.AIL_schedule_start_sample(s, 500);
    try testing.expectEqual(@as(u32, 1), sob_cb_count);
    try testing.expectEqual(@as(u64, 22050), s.scheduled_start_frames);
    try testing.expectEqual(@as(u64, 500), s.v9_schedule_time);

    api_v9.AIL_schedule_start_sample(s, 500);
    try testing.expectEqual(@as(u32, 1), sob_cb_count);
    try testing.expectEqual(@as(u64, 22050), s.scheduled_start_frames);
    try testing.expectEqual(@as(u64, 500), s.v9_schedule_time);

    // A different start time is a new logical start.
    api_v9.AIL_schedule_start_sample(s, 1000);
    try testing.expectEqual(@as(u32, 2), sob_cb_count);
    try testing.expectEqual(@as(u64, 44100), s.scheduled_start_frames);
    try testing.expectEqual(@as(u64, 1000), s.v9_schedule_time);
}

test "concurrent AIL_start_sample fires SOB once" {
    // Two threads racing the same start (a double-click split across the
    // game and audio threads) are one logical play: the loser of the
    // is_started claim must not rewind or re-fire SOB. The barrier makes
    // both threads enter start() together, where a load-then-store guard
    // lets both through.
    const allocator = testing.allocator;
    const s = try loadedSample(allocator, 44100 * 2 * 2, 1, 44100);
    const drv = s.driver;
    defer drv.deinit();
    defer s.deinit();

    const Cb = struct {
        var count: std.atomic.Value(u32) = .init(0);
        var gate: std.atomic.Value(u32) = .init(0);
        fn onSob(_: ?*anyopaque) callconv(.winapi) void {
            _ = count.fetchAdd(1, .monotonic);
        }
        fn starter(sample: *openmiles.Sample) void {
            while (gate.load(.acquire) == 0) std.atomic.spinLoopHint();
            sample.start();
        }
    };
    Cb.count.store(0, .release);
    Cb.gate.store(0, .release);
    _ = api_digital.AIL_register_SOB_callback(s, @ptrCast(@constCast(&Cb.onSob)));
    var threads: [8]std.Thread = undefined;
    for (&threads) |*t| t.* = try std.Thread.spawn(.{}, Cb.starter, .{s});
    Cb.gate.store(1, .release);
    for (threads) |t| t.join();
    try testing.expectEqual(@as(u32, 1), Cb.count.load(.monotonic));
    try testing.expect(s.is_started.load(.acquire));
}

test "Sample loadFromMemory then start and stop lifecycle" {
    const allocator = testing.allocator;
    const driver = try openmiles.DigitalDriver.init(allocator, 44100, 16, 2);
    defer driver.deinit();

    const sample = try openmiles.Sample.init(driver);
    defer sample.deinit();

    const wav = try zeroWav(allocator);
    defer allocator.free(wav);

    try sample.loadFromMemory(wav, true);

    sample.start();
    try testing.expectEqual(openmiles.SampleStatus.playing, sample.status());

    sample.stop();
    try testing.expectEqual(openmiles.SampleStatus.stopped, sample.status());

    sample.start();
    sample.end();
    try testing.expectEqual(openmiles.SampleStatus.done, sample.status());
}

test "concurrent AIL_resume_sample claims one start" {
    // Threads racing one resume (retried resume after pause) are one
    // logical operation: the loser of the claim must not call
    // ma_sound_start again on the running voice. The barrier starts all
    // threads together: a load-then-store guard on is_started (all read
    // false while paused) let every thread through.
    const allocator = testing.allocator;
    const s = try loadedSample(allocator, 44100 * 2 * 2, 1, 44100);
    const drv = s.driver;
    defer drv.deinit();
    defer s.deinit();
    s.start();
    s.pause();
    try testing.expect(s.is_paused.load(.acquire));

    const Cb = struct {
        var gate: std.atomic.Value(u32) = .init(0);
        fn resumer(sample: *openmiles.Sample) void {
            while (gate.load(.acquire) == 0) std.atomic.spinLoopHint();
            sample.resumePlayback();
        }
    };
    Cb.gate.store(0, .release);
    var threads: [8]std.Thread = undefined;
    for (&threads) |*t| t.* = try std.Thread.spawn(.{}, Cb.resumer, .{s});
    Cb.gate.store(1, .release);
    for (threads) |t| t.join();
    // One claim: started, no longer paused, and a further sequential
    // resume stays a no-op (same state as one resume).
    try testing.expectEqual(openmiles.SampleStatus.playing, s.status());
    try testing.expect(s.is_started.load(.acquire));
    try testing.expect(!s.is_paused.load(.acquire));
    const before = s.getMsPosition().current;
    s.resumePlayback();
    try testing.expectEqual(openmiles.SampleStatus.playing, s.status());
    try testing.expect(s.getMsPosition().current >= before);
}

test "Sample3D resume twice keeps one play" {
    // Sequential repeat, as the 2D case: resume after pause starts once;
    // a second resume must not restart the voice.
    const allocator = testing.allocator;
    const driver = try openmiles.DigitalDriver.init(allocator, 44100, 16, 2);
    defer driver.deinit();
    const wav = try zeroWav(allocator);
    defer allocator.free(wav);
    const s3 = try openmiles.Sample3D.init(driver);
    defer s3.deinit();
    try s3.loadFromMemory(wav, true);
    s3.start();
    s3.pause();
    try testing.expect(s3.is_paused.load(.acquire));
    s3.resumePlayback();
    try testing.expectEqual(openmiles.SampleStatus.playing, s3.status());
    try testing.expect(s3.is_started.load(.acquire));
    try testing.expect(!s3.is_paused.load(.acquire));
    s3.resumePlayback();
    try testing.expectEqual(openmiles.SampleStatus.playing, s3.status());
    try testing.expect(s3.is_started.load(.acquire));
}

test "paused 2D sample reports SMP_PLAYING, paused 3D reports SMP_STOPPED" {
    // MSS quirk: a paused 2D sample keeps reporting SMP_PLAYING (4), but a
    // paused 3D sample reports SMP_STOPPED (8). Games poll these to decide
    // whether to restart a voice, so the divergence must be preserved exactly.
    const allocator = testing.allocator;
    const driver = try openmiles.DigitalDriver.init(allocator, 44100, 16, 2);
    defer driver.deinit();
    const wav = try zeroWav(allocator);
    defer allocator.free(wav);

    const s2 = try openmiles.Sample.init(driver);
    defer s2.deinit();
    try s2.loadFromMemory(wav, true);
    s2.start();
    try testing.expectEqual(openmiles.SampleStatus.playing, s2.status());
    s2.pause();
    try testing.expectEqual(openmiles.SampleStatus.playing, s2.status()); // still PLAYING
    s2.resumePlayback();
    try testing.expectEqual(openmiles.SampleStatus.playing, s2.status());

    const s3 = try openmiles.Sample3D.init(driver);
    defer s3.deinit();
    try s3.loadFromMemory(wav, true);
    s3.start();
    try testing.expectEqual(openmiles.SampleStatus.playing, s3.status());
    s3.pause();
    try testing.expectEqual(openmiles.SampleStatus.stopped, s3.status()); // STOPPED, not PLAYING
}

test "AIL_quick_status returns QSTAT_* values, not the SMP_* bitmask" {
    // The Quick API has its own status enum: QSTAT_DONE=1, QSTAT_LOADED=2,
    // QSTAT_PLAYING=3, distinct from SMP_FREE=1/DONE=2/PLAYING=4/STOPPED=8.
    const allocator = testing.allocator;
    const driver = try openmiles.DigitalDriver.init(allocator, 44100, 16, 2);
    defer driver.deinit();
    const sample = try openmiles.Sample.init(driver);
    defer sample.deinit();
    const wav = try zeroWav(allocator);
    defer allocator.free(wav);
    try sample.loadFromMemory(wav, true);

    try testing.expectEqual(@as(i32, 2), api_quick.AIL_quick_status(sample)); // QSTAT_LOADED
    sample.start();
    try testing.expectEqual(@as(i32, 3), api_quick.AIL_quick_status(sample)); // QSTAT_PLAYING
    sample.end();
    try testing.expectEqual(@as(i32, 1), api_quick.AIL_quick_status(sample)); // QSTAT_DONE
}

test "AIL_quick_play returns S32 success (1) and 0 for a null handle" {
    const driver = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer driver.deinit();
    const sample = try openmiles.Sample.init(driver);
    defer sample.deinit();
    const pcm: [256]u8 = @splat(0);
    const wav = try openmiles.buildWavFromPcm(testing.allocator, &pcm, 1, 8000, 8);
    defer testing.allocator.free(wav);
    try sample.loadFromMemory(wav, true);
    try testing.expectEqual(@as(i32, 1), api_quick.AIL_quick_play(sample, 1)); // playing -> 1
    try testing.expectEqual(@as(i32, 0), api_quick.AIL_quick_play(null, 1)); // SDK null guard
}

test "a repeated AIL_quick_play does not reset the loop budget of a playing sample" {
    // Sample.start treats a repeat start of a playing voice as the same
    // logical play; quick_play must not undo that by re-seeding
    // loops_remaining, which would replay already-elapsed passes.
    const driver = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer driver.deinit();
    const sample = try openmiles.Sample.init(driver);
    defer sample.deinit();
    const wav = try zeroWav(testing.allocator);
    defer testing.allocator.free(wav);
    try sample.loadFromMemory(wav, true);
    try testing.expectEqual(@as(i32, 1), api_quick.AIL_quick_play(sample, 3));
    try testing.expectEqual(@as(i32, 3), sample.loops_remaining.load(.acquire));
    // Two passes elapse (the EOS bridge decrements), leaving one play.
    sample.loops_remaining.store(1, .release);
    try testing.expectEqual(@as(i32, 1), api_quick.AIL_quick_play(sample, 3));
    try testing.expectEqual(@as(i32, 1), sample.loops_remaining.load(.acquire));
    try testing.expectEqual(@as(i32, 3), sample.loop_count);
}

test "AIL_quick_load_mem owns its image, so AIL_quick_copy duplicates the audio" {
    const driver = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer driver.deinit();
    openmiles.setLastDigitalDriver(driver);
    defer openmiles.setLastDigitalDriver(null);

    const pcm: [256]u8 = @splat(0);
    const wav = try openmiles.buildWavFromPcm(testing.allocator, &pcm, 1, 8000, 8);
    defer testing.allocator.free(wav);

    const loaded = api_quick.AIL_quick_load_mem(wav.ptr, @intCast(wav.len)) orelse return error.QuickLoadFailed;
    defer api_quick.AIL_quick_unload(loaded);

    const copy = api_quick.AIL_quick_copy(loaded) orelse return error.QuickCopyFailed;
    defer api_quick.AIL_quick_unload(copy);

    // The copy plays the source's audio. Borrowing the caller's buffer left the
    // copy holding nothing: QSTAT_LOADED forever, and silence.
    try testing.expectEqual(loaded.getMsPosition().total, copy.getMsPosition().total);
    try testing.expectEqual(@as(i32, 2), api_quick.AIL_quick_status(copy)); // QSTAT_LOADED
    try testing.expectEqual(@as(i32, 1), api_quick.AIL_quick_play(copy, 1));
}

test "AIL_startup returns an incrementing use count (SDK refcount)" {
    // Order-independent: each call bumps the use count by 1 and returns the new
    // value. (startup() is idempotent, so repeating is safe.)
    const c1 = api_digital.AIL_startup();
    const c2 = api_digital.AIL_startup();
    try testing.expect(c1 >= 1);
    try testing.expectEqual(c1 + 1, c2);
}

test "concurrent startups leave exactly one startup provider" {
    // A game starting audio on a worker thread while its main thread does the
    // same runs startup() twice at once. Claiming the published provider is a
    // load then a store, so both threads could read null and build a
    // provider: the store's loser was unreachable, its interfaces and name
    // allocated for the life of the process while shutdown freed only the
    // winner. Each thread reading the provider back after its call exposes
    // that: on the racing build they disagree.
    // The count is process-global and earlier tests left uses outstanding, so
    // drain it to take the engine down, then restore one startup at the end:
    // the state the suite expects to inherit.
    while (api_digital.startupUseCount() > 0) api_digital.AIL_shutdown();
    try testing.expectEqual(@as(?*openmiles.Provider, null), openmiles.startupProvider());

    const thread_count = 8;
    const CB = struct {
        var gate: std.atomic.Value(u32) = .init(0);
        var seen: [thread_count]?*openmiles.Provider = @splat(null);

        fn worker(slot: usize) void {
            // All threads leave the gate together, so the calls overlap the
            // window the claim is made in rather than running one after another.
            // Bounded: an unbounded spin hangs the whole suite (no failure
            // line) if a peer thread never arrives; on timeout the worker
            // proceeds and the asserts below still judge the outcome.
            _ = gate.fetchAdd(1, .release);
            var spins: u32 = 0;
            while (gate.load(.acquire) < thread_count and spins < 100_000_000) : (spins += 1) std.atomic.spinLoopHint();
            openmiles.startup();
            seen[slot] = openmiles.startupProvider();
        }
    };

    var handles: [thread_count]std.Thread = undefined;
    for (&handles, 0..) |*h, i| h.* = try std.Thread.spawn(.{}, CB.worker, .{i});
    for (handles) |h| h.join();

    const published = openmiles.startupProvider();
    try testing.expect(published != null);
    for (CB.seen) |p| try testing.expectEqual(published, p);

    // The teardown reaches every provider a startup built, so nothing of the
    // racing run is left holding memory.
    api_digital.AIL_shutdown();
    try testing.expectEqual(@as(?*openmiles.Provider, null), openmiles.startupProvider());
    try testing.expectEqual(@as(i32, 1), api_digital.AIL_startup());
    try testing.expect(openmiles.startupProvider() != null);
}

test "AIL_shutdown holds the engine up until the last use count is released" {
    // Two startups and two shutdowns, nested as by a game using the Quick API
    // inside the standard one, must leave what one pair leaves: the engine is
    // up after the first shutdown and torn down on the last. The count is
    // process-global, so this sets its own baseline: a filtered run of this
    // test alone must reach the same result as a full-suite run.
    const before = api_digital.startupUseCount();
    _ = api_digital.AIL_startup();
    const drained = api_digital.AIL_startup();
    try testing.expectEqual(before + 2, drained);
    api_digital.AIL_shutdown();
    // Still one use outstanding, so nothing may have been released.
    try testing.expect(openmiles.startupProvider() != null);

    // Release every remaining use. shutdown() past the count is a no-op, not a
    // second teardown, so a double shutdown equals a single one.
    while (api_digital.startupUseCount() > 0) {
        api_digital.AIL_shutdown();
    }
    try testing.expectEqual(@as(?*openmiles.Provider, null), openmiles.startupProvider());
    api_digital.AIL_shutdown();
    try testing.expectEqual(@as(?*openmiles.Provider, null), openmiles.startupProvider());

    // A startup after the teardown brings the engine back, and the next
    // shutdown takes it down again: the cycle is repeatable.
    try testing.expectEqual(@as(i32, 1), api_digital.AIL_startup());
    try testing.expect(openmiles.startupProvider() != null);
    api_digital.AIL_shutdown();
    try testing.expectEqual(@as(?*openmiles.Provider, null), openmiles.startupProvider());

    // Leave the engine up for the tests that follow.
    _ = api_digital.AIL_startup();
    try testing.expect(openmiles.startupProvider() != null);
}

test "AIL_set/listener_relative_receiver_array round-trips the spec list (SDK)" {
    const drv = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer drv.deinit();
    // Default: empty.
    var nr: i32 = -1;
    _ = api_v7.AIL_listener_relative_receiver_array(drv, &nr);
    try testing.expectEqual(@as(i32, 0), nr);
    // Store two receiver specs.
    var specs = [_]api_v7.MSS_RECEIVER_LIST{ .{}, .{} };
    specs[0].direction = .{ .x = 1, .y = 0, .z = 0 };
    specs[0].n_speakers_affected = 3;
    specs[1].direction = .{ .x = 0, .y = 0, .z = -1 };
    specs[1].speaker_level[0] = 0.75;
    api_v7.AIL_set_listener_relative_receiver_array(drv, &specs, 2);
    const got = api_v7.AIL_listener_relative_receiver_array(drv, &nr) orelse return error.NullArray;
    try testing.expectEqual(@as(i32, 2), nr);
    const arr: [*]api_v7.MSS_RECEIVER_LIST = @ptrCast(@alignCast(got));
    try testing.expectEqual(@as(f32, 1.0), arr[0].direction.x);
    try testing.expectEqual(@as(i32, 3), arr[0].n_speakers_affected);
    try testing.expectEqual(@as(f32, -1.0), arr[1].direction.z);
    try testing.expectEqual(@as(f32, 0.75), arr[1].speaker_level[0]);
    // n_receivers is clamped to MAX_RECEIVER_SPECS (32).
    api_v7.AIL_set_listener_relative_receiver_array(drv, &specs, 9999);
    _ = api_v7.AIL_listener_relative_receiver_array(drv, &nr);
    try testing.expectEqual(@as(i32, 32), nr);
    // Null driver: getter reports 0 / null.
    api_v7.AIL_set_listener_relative_receiver_array(drv, &specs, 2);
    try testing.expectEqual(@as(?*anyopaque, null), api_v7.AIL_listener_relative_receiver_array(null, &nr));
    try testing.expectEqual(@as(i32, 0), nr);
}

test "AIL_speaker_configuration returns the default stereo speaker array (SDK)" {
    const drv = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer drv.deinit();
    var n_phys: i32 = 0;
    var n_log: i32 = 0;
    var falloff: f32 = 0;
    const pos_one = api_v7.AIL_speaker_configuration(drv, &n_phys, &n_log, &falloff, null) orelse return error.NullArray;
    const pos: [*]api_v7.MSSVECTOR3D = @ptrCast(pos_one);
    try testing.expectEqual(@as(i32, 2), n_phys);
    try testing.expectEqual(@as(i32, 2), n_log);
    // Default stereo (genericdig.cpp MSS_MC_STEREO): ±45° in the horizontal
    // plane -> x=∓1/√2, y=0, z=1/√2.
    const r: f32 = 0.707106781;
    try testing.expect(@abs(pos[0].x + r) < 0.0001 and @abs(pos[0].y) < 0.0001 and @abs(pos[0].z - r) < 0.0001);
    try testing.expect(@abs(pos[1].x - r) < 0.0001 and @abs(pos[1].y) < 0.0001 and @abs(pos[1].z - r) < 0.0001);
    // Null driver returns NULL.
    try testing.expectEqual(@as(?*api_v7.MSSVECTOR3D, null), api_v7.AIL_speaker_configuration(null, &n_phys, &n_log, &falloff, null));

    // AIL_set_speaker_configuration round-trips falloff_power and the positions.
    var newpos = [_]api_v7.MSSVECTOR3D{ .{ .x = 1, .y = 2, .z = 3 }, .{ .x = -1, .y = -2, .z = -3 } };
    api_v7.AIL_set_speaker_configuration(drv, &newpos, 2, 0.65);
    const pos2: [*]api_v7.MSSVECTOR3D = @ptrCast(api_v7.AIL_speaker_configuration(drv, &n_phys, &n_log, &falloff, null).?);
    try testing.expect(@abs(falloff - 0.65) < 0.0001);
    try testing.expect(pos2[0].x == 1 and pos2[0].y == 2 and pos2[0].z == 3);
    try testing.expect(pos2[1].x == -1 and pos2[1].z == -3);
    // Null array / 0 channels changes only the falloff power (positions retained).
    api_v7.AIL_set_speaker_configuration(drv, null, 0, 0.9);
    _ = api_v7.AIL_speaker_configuration(drv, &n_phys, &n_log, &falloff, null);
    try testing.expect(@abs(falloff - 0.9) < 0.0001);
    try testing.expect(pos2[0].x == 1); // unchanged
    // Null driver is a no-op (doesn't touch state).
    api_v7.AIL_set_speaker_configuration(null, &newpos, 2, 0.1);
    _ = api_v7.AIL_speaker_configuration(drv, &n_phys, &n_log, &falloff, null);
    try testing.expect(@abs(falloff - 0.9) < 0.0001); // still 0.9, not 0.1
}

test "output_speaker_index matches the SDK MSS_SPEAKER->channel map" {
    // wavefile.cpp output_speaker_index[logical_channels][MSS_SPEAKER]: check
    // the distinctive (non-sequential) entries to catch an edit to the
    // multichannel routing table. MSS_SPEAKER: FL=0 FR=1 FC=2 LFE=3 BL=4 BR=5
    // FLC=6 FRC=7 BC=8 SL=9 SR=10.
    const T = openmiles.speaker.output_speaker_index;
    // Stereo: only FL/FR map; FC is absent.
    try testing.expectEqual(@as(i8, 0), T[2][0]); // FL
    try testing.expectEqual(@as(i8, 1), T[2][1]); // FR
    try testing.expectEqual(@as(i8, -1), T[2][2]); // FC -> none
    // Dolby ProLogic (3 ch): FL,FR, and BACK_CENTER (idx 8) -> channel 2; FC absent.
    try testing.expectEqual(@as(i8, -1), T[3][2]); // FC -> none
    try testing.expectEqual(@as(i8, 2), T[3][8]); // BC -> 2
    // 5.1: FL..BR are 0..5 with LFE=3, FC=2; BC absent.
    try testing.expectEqual(@as(i8, 2), T[6][2]); // FC
    try testing.expectEqual(@as(i8, 3), T[6][3]); // LFE
    try testing.expectEqual(@as(i8, 5), T[6][5]); // BR
    try testing.expectEqual(@as(i8, -1), T[6][8]); // BC -> none
    // 6.1: adds BACK_CENTER -> channel 6.
    try testing.expectEqual(@as(i8, 6), T[7][8]); // BC -> 6
    // 7.1: adds SIDE_LEFT/RIGHT (idx 9/10) -> 6/7; BC absent.
    try testing.expectEqual(@as(i8, -1), T[8][8]); // BC -> none
    try testing.expectEqual(@as(i8, 6), T[8][9]); // SL -> 6
    try testing.expectEqual(@as(i8, 7), T[8][10]); // SR -> 7
    // 8.1: BC=6, SL=7, SR=8.
    try testing.expectEqual(@as(i8, 6), T[9][8]); // BC -> 6
    try testing.expectEqual(@as(i8, 7), T[9][9]); // SL -> 7
    try testing.expectEqual(@as(i8, 8), T[9][10]); // SR -> 8
    // Invalid (0) row and mono are fully -1 / single.
    try testing.expectEqual(@as(i8, -1), T[0][0]);
    try testing.expectEqual(@as(i8, 0), T[1][0]);
    try testing.expectEqual(@as(i8, -1), T[1][1]);

    // output_speaker_order (channel -> MSS_SPEAKER) must be the exact inverse:
    // for every config m and output channel c carrying speaker s>=0, the forward
    // map sends s back to c; and unused channels are -1. This locks both tables
    // and their mutual consistency.
    const ORD = openmiles.speaker.output_speaker_order;
    for (0..10) |m| {
        for (0..18) |c| {
            const s = ORD[m][c];
            if (s < 0) continue;
            try testing.expectEqual(@as(i8, @intCast(c)), T[m][@intCast(s)]);
        }
        // And the forward map's non-(-1) entries are exactly covered by the order.
        for (0..18) |s| {
            const c = T[m][s];
            if (c < 0) continue;
            try testing.expectEqual(@as(i32, @intCast(s)), ORD[m][@intCast(c)]);
        }
    }
    // Spot-check distinctive order rows: 7.1 channels 6/7 are SIDE_LEFT/RIGHT(9/10),
    // 8.1 channel 6 is BACK_CENTER(8).
    try testing.expectEqual(@as(i32, 9), ORD[8][6]);
    try testing.expectEqual(@as(i32, 10), ORD[8][7]);
    try testing.expectEqual(@as(i32, 8), ORD[9][6]);
}

test "AIL_set/sample_channel_levels round-trip + default routing (SDK)" {
    const drv = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2); // stereo out
    defer drv.deinit();
    const s = try openmiles.Sample.init(drv);
    defer s.deinit();
    s.channel_mask = ~@as(u32, 0); // FL->src0, FR->src1
    s.pcm_format = .{ .channels = 2, .bits = 16 }; // stereo source

    // Default (unset): stereo identity. (FL->FL)=1, (FR->FR)=1, (FL->FR)=0.
    const src = [_]i32{ 0, 1, 0 }; // source speakers: FL, FR, FL
    const dst = [_]i32{ 0, 1, 1 }; // dest speakers:   FL, FR, FR
    var out = [_]f32{ -1, -1, -1 };
    api_v7.AIL_sample_channel_levels(s, &src, &dst, &out[0], 3);
    try testing.expectEqual(@as(f32, 1.0), out[0]); // FL->FL
    try testing.expectEqual(@as(f32, 1.0), out[1]); // FR->FR
    try testing.expectEqual(@as(f32, 0.0), out[2]); // FL->FR (off-diagonal)

    // Explicitly set FL->FR to 0.5; it round-trips, diagonal defaults retained.
    const sset = [_]i32{0};
    const dset = [_]i32{1};
    const lset = [_]f32{0.5};
    api_v7.AIL_set_sample_channel_levels(s, &sset, &dset, &lset[0], 1);
    api_v7.AIL_sample_channel_levels(s, &src, &dst, &out[0], 3);
    try testing.expectEqual(@as(f32, 1.0), out[0]); // FL->FL still 1 (default kept)
    try testing.expectEqual(@as(f32, 1.0), out[1]); // FR->FR still 1
    try testing.expectEqual(@as(f32, 0.5), out[2]); // FL->FR now 0.5

    // Null args reset to defaults: FL->FR back to 0.
    api_v7.AIL_set_sample_channel_levels(s, null, null, null, 0);
    api_v7.AIL_sample_channel_levels(s, &src, &dst, &out[0], 3);
    try testing.expectEqual(@as(f32, 0.0), out[2]);
}

test "AIL_set/sample_channel_levels_v7 round-trips through the identity matrix" {
    // The v7 entry points have no src/dst speaker arrays, so they synthesize
    // an identity matrix (logical output channel i carries source channel i).
    // It must be a real array: null src/dst is the v8 reset path, so passing
    // nulls through would report success and restore the defaults just set over.
    const drv = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2); // stereo out
    defer drv.deinit();
    const s = try openmiles.Sample.init(drv);
    defer s.deinit();
    s.channel_mask = ~@as(u32, 0); // FL->src0, FR->src1
    s.pcm_format = .{ .channels = 2, .bits = 16 }; // stereo source

    var out = [_]f32{ -1, -1 };
    api_v7.AIL_sample_channel_levels_v7(s, &out[0]);
    try testing.expectEqual(@as(f32, 1.0), out[0]); // FL->FL default
    try testing.expectEqual(@as(f32, 1.0), out[1]); // FR->FR default

    const set = [_]f32{ 0.25, 0.75 };
    api_v7.AIL_set_sample_channel_levels_v7(s, &set[0], 2);
    out = .{ -1, -1 };
    api_v7.AIL_sample_channel_levels_v7(s, &out[0]);
    try testing.expectEqual(@as(f32, 0.25), out[0]);
    try testing.expectEqual(@as(f32, 0.75), out[1]);

    // A count of zero with a real array is not the null-args reset: the levels
    // the caller just set survive it.
    api_v7.AIL_set_sample_channel_levels_v7(s, &set[0], 0);
    out = .{ -1, -1 };
    api_v7.AIL_sample_channel_levels_v7(s, &out[0]);
    try testing.expectEqual(@as(f32, 0.25), out[0]);
    try testing.expectEqual(@as(f32, 0.75), out[1]);

    // A null level array is the reset, the same as the v8 form.
    api_v7.AIL_set_sample_channel_levels_v7(s, null, 0);
    out = .{ -1, -1 };
    api_v7.AIL_sample_channel_levels_v7(s, &out[0]);
    try testing.expectEqual(@as(f32, 1.0), out[0]);
    try testing.expectEqual(@as(f32, 1.0), out[1]);

    // Null handles on either side are no-ops, not crashes.
    api_v7.AIL_sample_channel_levels_v7(null, &out[0]);
    api_v7.AIL_sample_channel_levels_v7(s, null);
    api_v7.AIL_set_sample_channel_levels_v7(null, &set[0], 2);
    out = .{ -1, -1 };
    api_v7.AIL_sample_channel_levels_v7(s, &out[0]);
    try testing.expectEqual(@as(f32, 1.0), out[0]);
    try testing.expectEqual(@as(f32, 1.0), out[1]);
}

test "AIL_set/sample_speaker_scale_factors round-trip via the channel map (SDK)" {
    const drv = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2); // stereo
    defer drv.deinit();
    const s = try openmiles.Sample.init(drv);
    defer s.deinit();
    // Stereo map: FRONT_LEFT(0)->ch0, FRONT_RIGHT(1)->ch1, others unmapped.
    const idx = [_]i32{ 0, 1, 4 }; // FL, FR, BACK_LEFT(unmapped in stereo)
    const set_lv = [_]f32{ 0.25, 0.75, 0.9 };
    api_v8.AIL_set_sample_speaker_scale_factors(s, &idx, &set_lv, 3);
    // The mapped channels store their levels; the unmapped one is dropped.
    try testing.expect(@abs(s.speaker_levels[0] - 0.25) < 0.0001);
    try testing.expect(@abs(s.speaker_levels[1] - 0.75) < 0.0001);
    // Read back via the inverse mapping.
    var out = [_]f32{ -1, -1, -1 };
    api_v8.AIL_sample_speaker_scale_factors(s, &idx, &out, 3);
    try testing.expect(@abs(out[0] - 0.25) < 0.0001 and @abs(out[1] - 0.75) < 0.0001);
    try testing.expectEqual(@as(f32, 0), out[2]); // BACK_LEFT unmapped -> 0, not caller's stale -1
    // Null/zero guards: no crash, and the getter still reports the levels the
    // last real call stored. A setter writing speaker_levels[] on a null sample
    // or zero count would change these 0.25/0.75 values.
    api_v8.AIL_set_sample_speaker_scale_factors(null, &idx, &set_lv, 3);
    api_v8.AIL_set_sample_speaker_scale_factors(s, null, &set_lv, 3);
    api_v8.AIL_set_sample_speaker_scale_factors(s, &idx, &set_lv, 0);
    out = .{ -1, -1, -1 };
    api_v8.AIL_sample_speaker_scale_factors(s, &idx, &out, 3);
    try testing.expect(@abs(out[0] - 0.25) < 0.0001 and @abs(out[1] - 0.75) < 0.0001);
}

test "AIL_set/speaker_reverb_levels round-trip; AIL_get_marker_list reports empty (SDK)" {
    const drv = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2); // stereo
    defer drv.deinit();
    var wet: ?*f32 = null;
    var dry: ?*f32 = null;
    var idx: ?*const anyopaque = null;
    // Reset to defaults (null arrays) -> all responses 1.0; returns channel count.
    api_v7.AIL_set_speaker_reverb_levels(drv, null, null, null, 0);
    try testing.expectEqual(@as(i32, 2), api_v7.AIL_speaker_reverb_levels(drv, &wet, &dry, &idx));
    try testing.expect(wet != null and dry != null and idx != null);
    try testing.expectEqual(@as(f32, 1.0), wet.?.*); // FRONT_LEFT default
    // The speaker order for stereo is FL(0), FR(1).
    const order: [*]const i32 = @ptrCast(@alignCast(idx.?));
    try testing.expectEqual(@as(i32, 0), order[0]);
    try testing.expectEqual(@as(i32, 1), order[1]);
    // Set FRONT_RIGHT(1) wet=0.3, dry=0.7; reads back at driver channel 1.
    const spk = [_]i32{1};
    const w = [_]f32{0.3};
    const d = [_]f32{0.7};
    api_v7.AIL_set_speaker_reverb_levels(drv, &w[0], &d[0], &spk[0], 1);
    _ = api_v7.AIL_speaker_reverb_levels(drv, &wet, &dry, &idx);
    const wa: [*]const f32 = @ptrCast(@alignCast(wet.?));
    const da: [*]const f32 = @ptrCast(@alignCast(dry.?));
    try testing.expectEqual(@as(f32, 0.3), wa[1]);
    try testing.expectEqual(@as(f32, 0.7), da[1]);
    try testing.expectEqual(@as(f32, 1.0), wa[0]); // FL untouched
    // Null driver -> 0.
    try testing.expectEqual(@as(i32, 0), api_v7.AIL_speaker_reverb_levels(null, &wet, &dry, &idx));
    // No marker list modelled: returns 0 (null handle).
    try testing.expectEqual(@as(isize, 0), api_v8.AIL_get_marker_list(null, null));
}

test "AIL_register_falloff_function_callback returns the sample's prior callback" {
    const drv = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer drv.deinit();
    const s = try openmiles.Sample.init(drv);
    defer s.deinit();
    const cb1: *anyopaque = @ptrFromInt(0xBEEF);
    const cb2: *anyopaque = @ptrFromInt(0xCAFE);
    // Fresh sample: no callback installed -> first call returns null.
    try testing.expectEqual(@as(?*anyopaque, null), api_v8.AIL_register_falloff_function_callback(s, cb1));
    try testing.expectEqual(@as(?*anyopaque, cb1), api_v8.AIL_register_falloff_function_callback(s, cb2));
    try testing.expectEqual(@as(?*anyopaque, cb2), api_v8.AIL_register_falloff_function_callback(s, null));
    // Null sample returns 0 (SDK guard).
    try testing.expectEqual(@as(?*anyopaque, null), api_v8.AIL_register_falloff_function_callback(null, cb1));
}

test "AIL_configure_logging returns the previous trace callback (SDK)" {
    const cb1: *anyopaque = @ptrFromInt(0x111);
    const cb2: *anyopaque = @ptrFromInt(0x222);
    // Establish a baseline, then each call returns the prior trace callback.
    _ = api_v9.AIL_configure_logging(null, cb1, 0);
    try testing.expectEqual(@as(?*anyopaque, cb1), api_v9.AIL_configure_logging(null, cb2, 1));
    try testing.expectEqual(@as(?*anyopaque, cb2), api_v9.AIL_configure_logging(null, null, 0));
}

test "AIL_mem_use_malloc/free return the previously installed callback (SDK)" {
    const mem = @import("api/memory.zig");
    const a: *anyopaque = @ptrFromInt(0x1000);
    const b: *anyopaque = @ptrFromInt(0x2000);
    // Establish a known baseline (A), then each set returns the prior callback.
    _ = mem.AIL_mem_use_malloc(a);
    try testing.expectEqual(@as(?*anyopaque, a), mem.AIL_mem_use_malloc(b));
    try testing.expectEqual(@as(?*anyopaque, b), mem.AIL_mem_use_malloc(null)); // null reverts to default
    _ = mem.AIL_mem_use_free(a);
    try testing.expectEqual(@as(?*anyopaque, a), mem.AIL_mem_use_free(b));
    try testing.expectEqual(@as(?*anyopaque, b), mem.AIL_mem_use_free(null));
}

test "AIL_set_timer_user stores new and returns the previous value (SDK)" {
    const t = api_timer.AIL_register_timer(noopTimerCb) orelse return error.NoTimer;
    const tt: *openmiles.Timer = @ptrCast(@alignCast(t));
    defer api_timer.AIL_release_timer_handle(tt);
    // Fresh timer's user value is 0; first set returns the old 0.
    try testing.expectEqual(@as(u32, 0), api_timer.AIL_set_timer_user(tt, 0x1234));
    // Next set returns the previously stored value.
    try testing.expectEqual(@as(u32, 0x1234), api_timer.AIL_set_timer_user(tt, 0xABCD));
    try testing.expectEqual(@as(u32, 0xABCD), tt.getUserData());
    // Null handle returns 0.
    try testing.expectEqual(@as(u32, 0), api_timer.AIL_set_timer_user(null, 5));
}

test "timer can stop itself from inside its callback without deadlocking" {
    const T = openmiles.Timer;
    var fired = std.atomic.Value(u32).init(0);
    const H = struct {
        var timer_ptr: ?*T = null;
        var counter: *std.atomic.Value(u32) = undefined;
        fn cb(_: u32) callconv(.winapi) void {
            _ = counter.fetchAdd(1, .monotonic);
            // One-shot pattern from MSS games: stop your own timer from the
            // callback. Must not join/deadlock on the calling thread.
            if (timer_ptr) |t| t.stop();
        }
    };
    H.counter = &fired;
    const t = try T.init(openmiles.global_allocator.*, H.cb);
    defer t.deinit();
    H.timer_ptr = t;
    t.setPeriodUs(1_000);
    t.start();
    // The callback stops the timer on its first fire; give it a generous
    // window, then require that the thread wound down.
    var waited: u32 = 0;
    while (fired.load(.monotonic) == 0 and waited < 5000) : (waited += 10) {
        pollSleep();
    }
    try testing.expect(fired.load(.monotonic) >= 1);
    try testing.expect(!@atomicLoad(bool, &t.is_running, .acquire));
}

test "AIL_file_type classifies WAV/MIDI/XMIDI/OGG/VOC/BINKA/DLS/MLS (SDK)" {
    // Complete PCM WAV: AIL_WAV_info (and so file_type) needs a data chunk.
    const pcm: [32]u8 = @splat(0);
    const wav = try openmiles.buildWavFromPcm(testing.allocator, &pcm, 1, 8000, 16);
    defer testing.allocator.free(wav);
    try testing.expectEqual(@as(i32, 1), api_file.AIL_file_type(wav.ptr, @intCast(wav.len))); // PCM_WAV

    // IMA ADPCM WAV (tag 0x11, bits 4, block_align 512) -> ADPCM_WAV(2).
    var adpcm = [_]u8{
        'R',  'I',  'F', 'F', 0,  0, 0, 0, 'W',  'A', 'V', 'E',
        'f',  'm',  't', ' ', 16, 0, 0, 0, 0x11, 0,   1,   0,
        0x40, 0x1f, 0,   0,   0,  0, 0, 0, 0,    2,   4,   0,
        'd',  'a',  't', 'a', 16, 0, 0, 0, 0,    0,   0,   0,
        0,    0,    0,   0,   0,  0, 0, 0, 0,    0,   0,   0,
    };
    adpcm[4] = @truncate(@as(u32, adpcm.len) - 8);
    try testing.expectEqual(@as(i32, 2), api_file.AIL_file_type(&adpcm, adpcm.len)); // ADPCM_WAV

    var midi = [_]u8{ 'M', 'T', 'h', 'd', 0, 0, 0, 6 };
    try testing.expectEqual(@as(i32, 5), api_file.AIL_file_type(&midi, midi.len)); // MIDI
    var xmidi = [_]u8{ 'F', 'O', 'R', 'M', 0, 0, 0, 0, 'X', 'D', 'I', 'R' };
    try testing.expectEqual(@as(i32, 6), api_file.AIL_file_type(&xmidi, xmidi.len)); // XMIDI

    var ogg = [_]u8{ 'O', 'g', 'g', 'S', 0, 0, 0, 0, 1, 2, 3, 4 };
    try testing.expectEqual(@as(i32, 16), api_file.AIL_file_type(&ogg, ogg.len)); // OGG_VORBIS
    var speex = [_]u8{ 'O', 'g', 'g', 'S', 0, 0, 0, 0, 0, 0, 0, 0, 'S', 'p', 'e', 'e', 'x', 0, 0, 0 };
    try testing.expectEqual(@as(i32, 20), api_file.AIL_file_type(&speex, speex.len)); // OGG_SPEEX

    var voc = [_]u8{ 'C', 'r', 'e', 'a', 't', 'i', 'v', 'e', ' ' };
    try testing.expectEqual(@as(i32, 4), api_file.AIL_file_type(&voc, voc.len)); // VOC
    var binka = [_]u8{ '1', 'F', 'C', 'B', 0, 0, 0, 0 }; // *(S32*)=='BCF1' on LE
    try testing.expectEqual(@as(i32, 24), api_file.AIL_file_type(&binka, binka.len)); // BINKA
    var dls = [_]u8{ 'R', 'I', 'F', 'F', 0, 0, 0, 0, 'D', 'L', 'S', ' ' };
    try testing.expectEqual(@as(i32, 9), api_file.AIL_file_type(&dls, dls.len)); // DLS
    var mls = [_]u8{ 'R', 'I', 'F', 'F', 0, 0, 0, 0, 'M', 'L', 'S', ' ' };
    try testing.expectEqual(@as(i32, 10), api_file.AIL_file_type(&mls, mls.len)); // MLS

    var junk = [_]u8{ 'J', 'U', 'N', 'K', 0, 0, 0, 0 };
    try testing.expectEqual(@as(i32, 0), api_file.AIL_file_type(&junk, junk.len)); // UNKNOWN
}

test "perf: file-type MThd scan is linear, not quadratic" {
    // Work-count verdict, not a wall clock: a whole-image scan dense in
    // 'M'/'m' candidates must sweep each case's tail once, not rescan it
    // per candidate. The counter charges bytes swept per probe plus one
    // fold unit per candidate, so any re-query shape (both cases
    // re-asked from each advance, or only the far case re-asked from the
    // nearer cursor) lands near candidates*tail and fails here on any
    // machine; the cached-candidate shape stays at most twice the image
    // length plus the fold units. The lower bound proves the scan ran:
    // a counter that never charges (or a classifier that exits before
    // step 4) stays at zero.
    const scan = openmiles.detect_file_type_mthd_scan_for_test;
    const trials = [_][2]u8{ .{ 'M', 'x' }, .{ 'm', 'x' }, .{ 'M', 'm' }, .{ 'm', 'M' } };
    for (trials) |trial| {
        const n: usize = 4000;
        const buf = try testing.allocator.alloc(u8, 8 + 2 * n + 4);
        defer testing.allocator.free(buf);
        @memset(buf, 0);
        // No RIFF/WAV/FORM/OggS head, no MPEG sync: the classifier must
        // reach step 4 and scan the whole image without finding "MThd".
        buf[0] = 'J';
        buf[1] = 'U';
        buf[2] = 'N';
        buf[3] = 'K';
        var i: usize = 0;
        while (i < n) : (i += 1) {
            buf[8 + 2 * i] = trial[0];
            buf[8 + 2 * i + 1] = trial[1];
        }
        @memcpy(buf[8 + 2 * n ..][0..4], "zzzz");
        scan.* = 0;
        try testing.expectEqual(@as(i32, 0), api_file.AIL_file_type(buf.ptr, @intCast(buf.len)));
        // Linear: at most two sweeps of the image (one per case) plus
        // one 4-byte fold per candidate (2n candidates). A tail-rescan
        // charges ~n**2 bytes for the one-case trials (one candidate
        // every 2 bytes over 2n bytes), failing the bound; charging
        // nothing lands at zero, failing the lower bound.
        const bound: usize = 2 * buf.len + 4 * 2 * n;
        try testing.expect(scan.* >= buf.len);
        try testing.expect(scan.* <= bound);
    }
}

test "AIL_file_type MPEG scan honors the version-dependent header-size cap" {
    // AIL_MAX_FILE_HEADER_SIZE bounds the MPEG frame-sync scan: 4096 before MSS
    // 7.0, 8192 from 7.0 (verified by disassembling AIL_file_type). An MPEG-1
    // Layer III frame sync (FF FB 90 00) at offset 5000, inside the 8192
    // window but past 4096, flips the classification on version.
    var buf: [5104]u8 = @splat(0);
    buf[5000] = 0xFF;
    buf[5001] = 0xFB;
    buf[5002] = 0x90;
    buf[5003] = 0x00;
    const got = api_file.AIL_file_type(&buf, buf.len);
    if (openmiles.mss_version >= 70) {
        try testing.expectEqual(@as(i32, 13), got); // MPEG_L3_AUDIO: scan reaches 5000
    } else {
        try testing.expectEqual(@as(i32, 0), got); // UNKNOWN: scan stops at 4096
    }
}

test "AIL_compress_ADPCM/decompress_ADPCM round-trip through raw-block AILSOUNDINFO" {
    // Original 16-bit mono PCM: a slow ramp (ADPCM tracks it well).
    var pcm: [2000]i16 = undefined;
    for (&pcm, 0..) |*s, i| s.* = @intCast(@as(i32, @intCast(i % 200)) * 50 - 5000);
    var in: openmiles.AILSOUNDINFO = .{};
    in.data_ptr = @ptrCast(&pcm);
    in.data_len = pcm.len * 2;
    in.format = 1;
    in.bits = 16;
    in.channels = 1;
    in.rate = 22050;

    var adpcm_ptr: *anyopaque = undefined;
    var adpcm_size: u32 = 0;
    try testing.expect(api_digital.AIL_compress_ADPCM(&in, &adpcm_ptr, &adpcm_size) != 0);
    defer std.c.free(adpcm_ptr);
    const adpcm_wav = @as([*]const u8, @ptrCast(adpcm_ptr))[0..adpcm_size];

    // AIL_WAV_info reports the raw ADPCM block data (format 0x11, bits 4), which
    // is exactly what AIL_decompress_ADPCM expects (SDK convention).
    var mid: openmiles.AILSOUNDINFO = .{};
    try testing.expect(api_digital.AIL_WAV_info(@ptrCast(@constCast(adpcm_wav.ptr)), &mid) != 0);
    try testing.expectEqual(@as(i32, 0x11), mid.format);
    try testing.expectEqual(@as(i32, 4), mid.bits);
    // SDK block alignment for mono @ 22050: 256<<0 * ((22050+5000)/11025=2) = 512.
    try testing.expectEqual(@as(u32, 512), mid.block_size);

    var out_ptr: *anyopaque = undefined;
    var out_size: u32 = 0;
    try testing.expect(api_digital.AIL_decompress_ADPCM(&mid, &out_ptr, &out_size) != 0);
    defer std.c.free(out_ptr);

    // The output is a valid 16-bit PCM WAV with the source's channels/rate.
    var outi: openmiles.AILSOUNDINFO = .{};
    try testing.expect(api_digital.AIL_WAV_info(out_ptr, &outi) != 0);
    try testing.expectEqual(@as(i32, 1), outi.format); // PCM
    try testing.expectEqual(@as(i32, 16), outi.bits);
    try testing.expectEqual(@as(i32, 1), outi.channels);
    try testing.expectEqual(@as(u32, 22050), outi.rate);
    // The SDK sizes decoded output to exactly info->samples frames
    // (samples*ch*16/8), trimming IMA block padding, so the frame count is the
    // declared sample count, not the block-rounded total.
    try testing.expectEqual(mid.samples, outi.samples);
    try testing.expectEqual(@as(u32, 2000), outi.samples);

    // Fidelity: the decoded PCM must track the source ramp; a decoder emitting
    // silence or garbage passes every structural check above. IMA ADPCM stores
    // each block's first sample verbatim and tracks a smooth slope tightly, so
    // compare the monotonic run before the first sawtooth wrap (i in 0..199)
    // within a lossy tolerance. Read via byte offsets to assume no alignment.
    const dec: [*]const u8 = @ptrCast(outi.data_ptr.?);
    try testing.expect(outi.data_len >= 190 * 2);
    var max_err: i32 = 0;
    for (0..190) |i| {
        const dv = std.mem.readInt(i16, dec[i * 2 ..][0..2], .little);
        const ad: i32 = @intCast(@abs(@as(i32, dv) - @as(i32, pcm[i])));
        max_err = @max(max_err, ad);
    }
    try testing.expect(max_err < 1500);

    // SDK validation guards: non-IMA format and zero samples both return 0.
    mid.format = 1;
    try testing.expectEqual(@as(i32, 0), api_digital.AIL_decompress_ADPCM(&mid, &out_ptr, &out_size));
    mid.format = 0x11;
    mid.samples = 0;
    try testing.expectEqual(@as(i32, 0), api_digital.AIL_decompress_ADPCM(&mid, &out_ptr, &out_size));
    // A header declaring samples past the output bound is refused before the
    // zero-extension allocation it would otherwise size: the real block data
    // above decodes to 2000 samples, so only the lying count can fail this.
    mid.samples = std.math.maxInt(u32);
    try testing.expectEqual(@as(i32, 0), api_digital.AIL_decompress_ADPCM(&mid, &out_ptr, &out_size));
}

test "IMA ADPCM step/index tables match the SDK (mssadpcm.cpp) byte-for-byte" {
    // Round-trip tests only prove encode/decode are self-consistent; a shared
    // corrupted table still round-trips while diverging from real MSS. Lock
    // the tables to the SDK's step[] and next_step[].
    const sdk_step = [89]i32{
        7,     8,     9,     10,    11,    12,    13,    14,    16,    17,    19,    21,    23,
        25,    28,    31,    34,    37,    41,    45,    50,    55,    60,    66,    73,    80,
        88,    97,    107,   118,   130,   143,   157,   173,   190,   209,   230,   253,   279,
        307,   337,   371,   408,   449,   494,   544,   598,   658,   724,   796,   876,   963,
        1060,  1166,  1282,  1411,  1552,  1707,  1878,  2066,  2272,  2499,  2749,  3024,  3327,
        3660,  4026,  4428,  4871,  5358,  5894,  6484,  7132,  7845,  8630,  9493,  10442, 11487,
        12635, 13899, 15289, 16818, 18500, 20350, 22385, 24623, 27086, 29794, 32767,
    };
    try testing.expectEqual(@as(usize, 89), openmiles.ima_step_table.len);
    for (sdk_step, 0..) |v, i| try testing.expectEqual(v, openmiles.ima_step_table[i]);
    const sdk_next = [16]i32{ -1, -1, -1, -1, 2, 4, 6, 8, -1, -1, -1, -1, 2, 4, 6, 8 };
    for (sdk_next, 0..) |v, i| try testing.expectEqual(v, openmiles.ima_index_table[i]);
}

test "vendored PCM conversion matches the scalar reference bit-for-bit" {
    // The shipped DLL runs the vendored SSE2 conversions (16-byte aligned
    // fast path, 8-wide batches) at the baseline x86-windows level; the
    // native test target compiles them on the host CPU. Compare every
    // output lane as integer bits against the scalar reference formulas
    // (miniaudio's __reference bodies, copied here so a vendored change
    // that diverges fails instead of drifting with it): the decoded bytes
    // are the product, and a tolerance or a final checksum would hide a
    // one-lane difference. NaN inputs are excluded from the f32 lanes:
    // the scalar cast is undefined there and the SSE2 convert saturates
    // to INT_MIN, so no scalar bits exist to match; NaN never reaches
    // these conversions from a decoded file (PCM samples are finite).
    const ma = openmiles.ma;
    const allocator = testing.allocator;

    // f32 -> s16, no dither: scalar clips to [-1, 1], scales by 32767,
    // truncates. The SSE2 path clips the same way (a bare saturating pack
    // would diverge below -1; the matrix test below covers those lanes);
    // the 8-wide batch and the short tail (3 lanes) both run.
    {
        const n: usize = 13;
        const src = try allocator.alignedAlloc(f32, .@"16", n);
        defer allocator.free(src);
        const dst = try allocator.alignedAlloc(i16, .@"16", n);
        defer allocator.free(dst);
        const edges = [_]f32{ 0, -0.0, 2, -2, 1.5, -1.5, 1.00003, -1.00003, 0.5, -0.5, 1, -1, 0.99999 };
        @memcpy(src, &edges);
        @memset(dst, 0x5A);
        ma.ma_convert_pcm_frames_format(dst.ptr, ma.ma_format_s16, src.ptr, ma.ma_format_f32, n, 1, ma.ma_dither_mode_none);
        for (edges, 0..) |x, i| {
            const clipped: f32 = if (x < -1) -1 else if (x > 1) 1 else x;
            const want: i32 = @intFromFloat(clipped * 32767.0);
            try testing.expectEqual(@as(i16, @intCast(want)), dst[i]);
        }
        // Random sweep over the same reference, in and out of range, plus a
        // count below the 8-wide batch (scalar tail only).
        var rng = std.Random.DefaultPrng.init(0xC0FFEE);
        const rand = rng.random();
        const rn: usize = 257;
        const rsrc = try allocator.alignedAlloc(f32, .@"16", rn);
        defer allocator.free(rsrc);
        const rdst = try allocator.alignedAlloc(i16, .@"16", rn);
        defer allocator.free(rdst);
        for (rsrc) |*x| x.* = rand.float(f32) * 4 - 2;
        @memset(rdst, 0x5A);
        ma.ma_convert_pcm_frames_format(rdst.ptr, ma.ma_format_s16, rsrc.ptr, ma.ma_format_f32, rn, 1, ma.ma_dither_mode_none);
        for (rsrc, 0..) |x, i| {
            const clipped: f32 = if (x < -1) -1 else if (x > 1) 1 else x;
            const want: i32 = @intFromFloat(clipped * 32767.0);
            try testing.expectEqual(@as(i16, @intCast(want)), rdst[i]);
        }
    }
    // s16 -> f32: division by 32768.
    {
        const n: usize = 9;
        const src = try allocator.alignedAlloc(i16, .@"16", n);
        defer allocator.free(src);
        const dst_f32 = try allocator.alignedAlloc(f32, .@"16", n);
        defer allocator.free(dst_f32);
        const edges = [_]i16{ 0, 1, -1, 32767, -32768, 16384, -16384, 12345, -22222 };
        @memcpy(src, &edges);
        @memset(@as([*]u8, @ptrCast(dst_f32.ptr))[0 .. n * 4], 0xA5);
        ma.ma_convert_pcm_frames_format(dst_f32.ptr, ma.ma_format_f32, src.ptr, ma.ma_format_s16, n, 1, ma.ma_dither_mode_none);
        for (edges, 0..) |s, i| {
            const want: f32 = @as(f32, @floatFromInt(s)) / 32768.0;
            try testing.expectEqual(@as(u32, @bitCast(want)), @as(u32, @bitCast(dst_f32[i])));
        }
    }
    // s16 -> s32: shift left 16.
    {
        const n: usize = 13;
        const src = try allocator.alignedAlloc(i16, .@"16", n);
        defer allocator.free(src);
        const dst_s32 = try allocator.alignedAlloc(i32, .@"16", n);
        defer allocator.free(dst_s32);
        const edges = [_]i16{ 0, 1, -1, 32767, -32768, 16384, -16384, 12345, -22222, 100, -100, 255, -256 };
        @memcpy(src, &edges);
        @memset(@as([*]u8, @ptrCast(dst_s32.ptr))[0 .. n * 4], 0xA5);
        ma.ma_convert_pcm_frames_format(dst_s32.ptr, ma.ma_format_s32, src.ptr, ma.ma_format_s16, n, 1, ma.ma_dither_mode_none);
        for (edges, 0..) |s, i| {
            try testing.expectEqual(@as(i32, s) << 16, dst_s32[i]);
        }
    }
    // s32 -> s16: arithmetic shift right 16.
    {
        const n: usize = 13;
        const src = try allocator.alignedAlloc(i32, .@"16", n);
        defer allocator.free(src);
        const dst = try allocator.alignedAlloc(i16, .@"16", n);
        defer allocator.free(dst);
        const edges = [_]i32{ 0, 1, -1, 65536, -65536, std.math.maxInt(i32), std.math.minInt(i32), 0x12345678, -0x12345678, 32767 << 16, -32768 << 16, 1 << 30, -(1 << 30) };
        @memcpy(src, &edges);
        @memset(dst, 0x5A);
        ma.ma_convert_pcm_frames_format(dst.ptr, ma.ma_format_s16, src.ptr, ma.ma_format_s32, n, 1, ma.ma_dither_mode_none);
        for (edges, 0..) |s, i| {
            try testing.expectEqual(@as(i16, @intCast(s >> 16)), dst[i]);
        }
    }
    // u8 -> s16, no dither: (x - 128) << 8.
    {
        const n: usize = 13;
        const src = try allocator.alignedAlloc(u8, .@"16", n);
        defer allocator.free(src);
        const dst = try allocator.alignedAlloc(i16, .@"16", n);
        defer allocator.free(dst);
        const edges = [_]u8{ 0, 1, 127, 128, 129, 255, 64, 192, 32, 224, 100, 200, 42 };
        @memcpy(src, &edges);
        @memset(dst, 0x5A);
        ma.ma_convert_pcm_frames_format(dst.ptr, ma.ma_format_s16, src.ptr, ma.ma_format_u8, n, 1, ma.ma_dither_mode_none);
        for (edges, 0..) |u, i| {
            try testing.expectEqual(@as(i16, @intCast((@as(i32, u) - 128) << 8)), dst[i]);
        }
    }
}

test "vendored PCM conversion matrix matches the scalar reference bit-for-bit" {
    // Every ordered format pair routed through ma_pcm_convert, against
    // the scalar (__reference) formulas, plus the identity copies.
    // Edge lanes cover both 8-wide SSE2 batches and the short tail;
    // exhaustive u8/s16 sources and random f32 lanes cover the rest.
    // Destinations are pre-filled and carry slack guards, so an
    // unwritten or overrun lane fails. NaN f32 inputs are excluded for
    // the reason given in the test above; finite out-of-range f32 lanes
    // are included, where the SSE2 pack saturation used to diverge
    // from the scalar clip below -1.
    const ma = openmiles.ma;
    const allocator = testing.allocator;
    const none = ma.ma_dither_mode_none;
    const expectFill = struct {
        fn expect(ptr: [*]u8, from: usize, byte: u8) !void {
            for (ptr[from..][0..16]) |b| try testing.expectEqual(byte, b);
        }
    };

    // Exhaustive u8 sources.
    {
        const n: usize = 256;
        var src: [n]u8 = undefined;
        const src_slice = src[0..];
        for (src_slice, 0..) |*s, i| s.* = @intCast(i);
        {
            const dst = try allocator.alignedAlloc(i16, .@"16", n + 8);
            defer allocator.free(dst);
            @memset(dst, @as(i16, 0x5A5A));
            ma.ma_convert_pcm_frames_format(dst.ptr, ma.ma_format_s16, &src, ma.ma_format_u8, n, 1, none);
            for (src, 0..) |u, i| try testing.expectEqual(@as(i16, @intCast((@as(i32, u) - 128) << 8)), dst[i]);
            try expectFill.expect(@ptrCast(dst.ptr), n * 2, 0x5A);
        }
        {
            const dst = try allocator.alloc(u8, n * 3 + 8);
            defer allocator.free(dst);
            @memset(dst, 0xA5);
            ma.ma_convert_pcm_frames_format(dst.ptr, ma.ma_format_s24, &src, ma.ma_format_u8, n, 1, none);
            for (src, 0..) |u, i| {
                try testing.expectEqual(@as(u8, 0), dst[i * 3]);
                try testing.expectEqual(@as(u8, 0), dst[i * 3 + 1]);
                try testing.expectEqual(@as(u8, @bitCast(@as(i8, @intCast(@as(i32, u) - 128)))), dst[i * 3 + 2]);
            }
        }
        {
            const dst = try allocator.alloc(i32, n);
            defer allocator.free(dst);
            @memset(dst, 0x5A5A5A5A);
            ma.ma_convert_pcm_frames_format(dst.ptr, ma.ma_format_s32, &src, ma.ma_format_u8, n, 1, none);
            for (src, 0..) |u, i| try testing.expectEqual((@as(i32, u) - 128) << 24, dst[i]);
        }
        {
            const dst = try allocator.alloc(f32, n);
            defer allocator.free(dst);
            @memset(@as([*]u8, @ptrCast(dst.ptr))[0 .. n * 4], 0xA5);
            ma.ma_convert_pcm_frames_format(dst.ptr, ma.ma_format_f32, &src, ma.ma_format_u8, n, 1, none);
            for (src, 0..) |u, i| {
                const scaled: f32 = @as(f32, @floatFromInt(u)) * 0.00784313725490196078;
                try testing.expectEqual(@as(u32, @bitCast(scaled - 1)), @as(u32, @bitCast(dst[i])));
            }
        }
        {
            const dst = try allocator.alloc(u8, n);
            defer allocator.free(dst);
            @memset(dst, 0xA5);
            ma.ma_convert_pcm_frames_format(dst.ptr, ma.ma_format_u8, &src, ma.ma_format_u8, n, 1, none);
            try testing.expectEqualSlices(u8, &src, dst);
        }
    }

    // Exhaustive s16 sources: every lane of every wider/narrower target.
    {
        const n: usize = 65536;
        const src = try allocator.alignedAlloc(i16, .@"16", n);
        defer allocator.free(src);
        for (src, 0..) |*s, i| s.* = @bitCast(@as(u16, @intCast(i)));
        {
            const dst = try allocator.alloc(u8, n);
            defer allocator.free(dst);
            ma.ma_convert_pcm_frames_format(dst.ptr, ma.ma_format_u8, src.ptr, ma.ma_format_s16, n, 1, none);
            for (src, 0..) |s, i| try testing.expectEqual(@as(u8, @intCast((@as(i32, s) >> 8) + 128)), dst[i]);
        }
        {
            const dst = try allocator.alloc(u8, n * 3);
            defer allocator.free(dst);
            ma.ma_convert_pcm_frames_format(dst.ptr, ma.ma_format_s24, src.ptr, ma.ma_format_s16, n, 1, none);
            for (src, 0..) |s, i| {
                const ub: u16 = @bitCast(s);
                try testing.expectEqual(@as(u8, 0), dst[i * 3]);
                try testing.expectEqual(@as(u8, @truncate(ub)), dst[i * 3 + 1]);
                try testing.expectEqual(@as(u8, @truncate(ub >> 8)), dst[i * 3 + 2]);
            }
        }
        {
            const dst = try allocator.alloc(i32, n);
            defer allocator.free(dst);
            ma.ma_convert_pcm_frames_format(dst.ptr, ma.ma_format_s32, src.ptr, ma.ma_format_s16, n, 1, none);
            for (src, 0..) |s, i| try testing.expectEqual(@as(i32, s) << 16, dst[i]);
        }
        {
            const dst = try allocator.alloc(f32, n);
            defer allocator.free(dst);
            ma.ma_convert_pcm_frames_format(dst.ptr, ma.ma_format_f32, src.ptr, ma.ma_format_s16, n, 1, none);
            for (src, 0..) |s, i| {
                const want: f32 = @as(f32, @floatFromInt(s)) * 0.000030517578125;
                try testing.expectEqual(@as(u32, @bitCast(want)), @as(u32, @bitCast(dst[i])));
            }
        }
        {
            const dst = try allocator.alloc(i16, n);
            defer allocator.free(dst);
            @memset(dst, 0x5A5A);
            ma.ma_convert_pcm_frames_format(dst.ptr, ma.ma_format_s16, src.ptr, ma.ma_format_s16, n, 1, none);
            try testing.expectEqualSlices(i16, src, dst);
        }
    }

    // s32 edge lanes (bit patterns) to every format.
    {
        const n: usize = 16;
        const edge_bits = [_]u32{ 0, 1, 0xFFFFFFFF, 0x00010000, 0xFFFF0000, 0x40000000, 0xC0000000, 0x7FFFFFFF, 0x80000000, 0x12345678, 0xEDCBA988, 0xFF000000, 0x00FFFFFF, 0x7FFF0000, 0x80010000, 42 };
        const src = try allocator.alignedAlloc(i32, .@"16", n);
        defer allocator.free(src);
        for (src, edge_bits) |*s, b| s.* = @bitCast(b);
        {
            const dst = try allocator.alloc(u8, n);
            defer allocator.free(dst);
            ma.ma_convert_pcm_frames_format(dst.ptr, ma.ma_format_u8, src.ptr, ma.ma_format_s32, n, 1, none);
            for (src, 0..) |s, i| try testing.expectEqual(@as(u8, @intCast((s >> 24) + 128)), dst[i]);
        }
        {
            const dst = try allocator.alloc(i16, n);
            defer allocator.free(dst);
            ma.ma_convert_pcm_frames_format(dst.ptr, ma.ma_format_s16, src.ptr, ma.ma_format_s32, n, 1, none);
            for (src, 0..) |s, i| try testing.expectEqual(@as(i16, @intCast(s >> 16)), dst[i]);
        }
        {
            const dst = try allocator.alloc(u8, n * 3);
            defer allocator.free(dst);
            ma.ma_convert_pcm_frames_format(dst.ptr, ma.ma_format_s24, src.ptr, ma.ma_format_s32, n, 1, none);
            for (src, 0..) |s, i| {
                const ub: u32 = @bitCast(s);
                try testing.expectEqual(@as(u8, @truncate(ub >> 8)), dst[i * 3]);
                try testing.expectEqual(@as(u8, @truncate(ub >> 16)), dst[i * 3 + 1]);
                try testing.expectEqual(@as(u8, @truncate(ub >> 24)), dst[i * 3 + 2]);
            }
        }
        {
            const dst = try allocator.alloc(f32, n);
            defer allocator.free(dst);
            ma.ma_convert_pcm_frames_format(dst.ptr, ma.ma_format_f32, src.ptr, ma.ma_format_s32, n, 1, none);
            for (src, 0..) |s, i| {
                const want: f32 = @floatCast(@as(f64, @floatFromInt(s)) / 2147483648.0);
                try testing.expectEqual(@as(u32, @bitCast(want)), @as(u32, @bitCast(dst[i])));
            }
        }
        {
            const dst = try allocator.alloc(i32, n);
            defer allocator.free(dst);
            @memset(dst, 0x5A5A5A5A);
            ma.ma_convert_pcm_frames_format(dst.ptr, ma.ma_format_s32, src.ptr, ma.ma_format_s32, n, 1, none);
            try testing.expectEqualSlices(i32, src, dst);
        }
    }

    // s24 edge lanes (packed sign-extended values) to every format.
    {
        const n: usize = 16;
        const vals = [_]i32{ 0, 1, -1, 255, -255, 256, -256, 32767, -32768, 8388607, -8388608, 1193046, -1193046, 65535, -65536, -1000000 };
        var src: [n * 3]u8 = undefined;
        for (vals, 0..) |v, i| {
            const ub: u32 = @bitCast(v << 8);
            src[i * 3] = @as(u8, @truncate(ub >> 8));
            src[i * 3 + 1] = @as(u8, @truncate(ub >> 16));
            src[i * 3 + 2] = @as(u8, @truncate(ub >> 24));
        }
        {
            const dst = try allocator.alloc(u8, n);
            defer allocator.free(dst);
            ma.ma_convert_pcm_frames_format(dst.ptr, ma.ma_format_u8, &src, ma.ma_format_s24, n, 1, none);
            for (vals, 0..) |v, i| try testing.expectEqual(@as(u8, @intCast(@as(i32, @as(i8, @intCast(v >> 16))) + 128)), dst[i]);
        }
        {
            const dst = try allocator.alloc(i16, n);
            defer allocator.free(dst);
            ma.ma_convert_pcm_frames_format(dst.ptr, ma.ma_format_s16, &src, ma.ma_format_s24, n, 1, none);
            for (vals, 0..) |v, i| try testing.expectEqual(@as(i16, @intCast(v >> 8)), dst[i]);
        }
        {
            const dst = try allocator.alloc(i32, n);
            defer allocator.free(dst);
            ma.ma_convert_pcm_frames_format(dst.ptr, ma.ma_format_s32, &src, ma.ma_format_s24, n, 1, none);
            for (vals, 0..) |v, i| try testing.expectEqual(v << 8, dst[i]);
        }
        {
            const dst = try allocator.alloc(f32, n);
            defer allocator.free(dst);
            ma.ma_convert_pcm_frames_format(dst.ptr, ma.ma_format_f32, &src, ma.ma_format_s24, n, 1, none);
            for (vals, 0..) |v, i| {
                const want: f32 = @as(f32, @floatFromInt(v)) * 0.00000011920928955078125;
                try testing.expectEqual(@as(u32, @bitCast(want)), @as(u32, @bitCast(dst[i])));
            }
        }
        {
            const dst = try allocator.alloc(u8, n * 3);
            defer allocator.free(dst);
            @memset(dst, 0xA5);
            ma.ma_convert_pcm_frames_format(dst.ptr, ma.ma_format_s24, &src, ma.ma_format_s24, n, 1, none);
            try testing.expectEqualSlices(u8, &src, dst);
        }
    }

    // f32 edge lanes (including out-of-range) to every format, plus
    // random lanes spanning the clip boundary.
    {
        const n: usize = 16;
        const edges = [_]f32{ -1e30, -100, -2, -1.5, -1, -0.5, -0.0, 0, 0.5, 1, 1.5, 2, 100, 1e30, 0.99999, -0.99999 };
        const src = try allocator.alignedAlloc(f32, .@"16", n + 8);
        defer allocator.free(src);
        @memcpy(src[0..n], &edges);
        const clipx = struct {
            fn f(x: f32) f32 {
                return if (x < -1) -1 else if (x > 1) 1 else x;
            }
        };
        {
            const dst = try allocator.alignedAlloc(i16, .@"16", n + 8);
            defer allocator.free(dst);
            @memset(dst, @as(i16, 0x5A5A));
            ma.ma_convert_pcm_frames_format(dst.ptr, ma.ma_format_s16, src.ptr, ma.ma_format_f32, n, 1, none);
            for (edges, 0..) |x, i| try testing.expectEqual(@as(i16, @intFromFloat(clipx.f(x) * 32767.0)), dst[i]);
            try expectFill.expect(@ptrCast(dst.ptr), n * 2, 0x5A);
        }
        {
            const dst = try allocator.alloc(u8, n);
            defer allocator.free(dst);
            ma.ma_convert_pcm_frames_format(dst.ptr, ma.ma_format_u8, src.ptr, ma.ma_format_f32, n, 1, none);
            for (edges, 0..) |x, i| {
                const v: f32 = (clipx.f(x) + 1) * 127.5;
                try testing.expectEqual(@as(u8, @intFromFloat(v)), dst[i]);
            }
        }
        {
            const dst = try allocator.alloc(u8, n * 3);
            defer allocator.free(dst);
            ma.ma_convert_pcm_frames_format(dst.ptr, ma.ma_format_s24, src.ptr, ma.ma_format_f32, n, 1, none);
            for (edges, 0..) |x, i| {
                const r: u32 = @bitCast(@as(i32, @intFromFloat(clipx.f(x) * 8388607.0)));
                try testing.expectEqual(@as(u8, @truncate(r)), dst[i * 3]);
                try testing.expectEqual(@as(u8, @truncate(r >> 8)), dst[i * 3 + 1]);
                try testing.expectEqual(@as(u8, @truncate(r >> 16)), dst[i * 3 + 2]);
            }
        }
        {
            const dst = try allocator.alloc(i32, n);
            defer allocator.free(dst);
            ma.ma_convert_pcm_frames_format(dst.ptr, ma.ma_format_s32, src.ptr, ma.ma_format_f32, n, 1, none);
            for (edges, 0..) |x, i| {
                const want: i32 = @intFromFloat(@as(f64, clipx.f(x)) * 2147483647.0);
                try testing.expectEqual(want, dst[i]);
            }
        }
        {
            const dst = try allocator.alloc(f32, n);
            defer allocator.free(dst);
            @memset(@as([*]u8, @ptrCast(dst.ptr))[0 .. n * 4], 0xA5);
            ma.ma_convert_pcm_frames_format(dst.ptr, ma.ma_format_f32, src.ptr, ma.ma_format_f32, n, 1, none);
            for (edges, 0..) |x, i| try testing.expectEqual(@as(u32, @bitCast(x)), @as(u32, @bitCast(dst[i])));
        }
        const rn: usize = 4096;
        const rsrc = try allocator.alloc(f32, rn);
        defer allocator.free(rsrc);
        var prng = std.Random.DefaultPrng.init(0xC0FFEE);
        const rnd = prng.random();
        for (rsrc) |*s| s.* = rnd.float(f32) * 6 - 3;
        {
            const dst = try allocator.alloc(i16, rn);
            defer allocator.free(dst);
            ma.ma_convert_pcm_frames_format(dst.ptr, ma.ma_format_s16, rsrc.ptr, ma.ma_format_f32, rn, 1, none);
            for (rsrc, 0..) |x, i| try testing.expectEqual(@as(i16, @intFromFloat(clipx.f(x) * 32767.0)), dst[i]);
        }
        {
            const dst = try allocator.alloc(i32, rn);
            defer allocator.free(dst);
            ma.ma_convert_pcm_frames_format(dst.ptr, ma.ma_format_s32, rsrc.ptr, ma.ma_format_f32, rn, 1, none);
            for (rsrc, 0..) |x, i| try testing.expectEqual(@as(i32, @intFromFloat(@as(f64, clipx.f(x)) * 2147483647.0)), dst[i]);
        }
        {
            const dst = try allocator.alloc(u8, rn);
            defer allocator.free(dst);
            ma.ma_convert_pcm_frames_format(dst.ptr, ma.ma_format_u8, rsrc.ptr, ma.ma_format_f32, rn, 1, none);
            for (rsrc, 0..) |x, i| try testing.expectEqual(@as(u8, @intFromFloat((clipx.f(x) + 1) * 127.5)), dst[i]);
        }
    }

    // Short tails and zero frames: fewer than one SSE2 batch, and no
    // frames at all, must leave every pre-filled byte past the output
    // untouched (no spare-lane stores).
    {
        const edges = [_]f32{ -2, -0.5, 0, 0.5, 2, -1, 1 };
        const src = try allocator.alignedAlloc(f32, .@"16", edges.len + 8);
        defer allocator.free(src);
        @memcpy(src[0..edges.len], &edges);
        const dst = try allocator.alignedAlloc(i16, .@"16", edges.len + 8);
        defer allocator.free(dst);
        @memset(dst, @as(i16, 0x5A5A));
        ma.ma_convert_pcm_frames_format(dst.ptr, ma.ma_format_s16, src.ptr, ma.ma_format_f32, edges.len, 1, none);
        for (edges, 0..) |x, i| {
            const clipped: f32 = if (x < -1) -1 else if (x > 1) 1 else x;
            try testing.expectEqual(@as(i16, @intFromFloat(clipped * 32767.0)), dst[i]);
        }
        try expectFill.expect(@ptrCast(dst.ptr), edges.len * 2, 0x5A);
        @memset(dst, @as(i16, 0x5A5A));
        ma.ma_convert_pcm_frames_format(dst.ptr, ma.ma_format_s16, src.ptr, ma.ma_format_f32, 0, 1, none);
        try testing.expectEqual(@as(i16, 0x5A5A), dst[0]);
    }

    // Unaligned buffers take the scalar fallback and must still match.
    {
        const n: usize = 9;
        const edges = [_]f32{ -2, -1.5, -1, -0.5, 0, 0.5, 1, 1.5, 2 };
        const src = try allocator.alignedAlloc(f32, .@"16", n + 8);
        defer allocator.free(src);
        @memcpy(src[1 .. n + 1], &edges);
        const dst = try allocator.alignedAlloc(i16, .@"16", n + 8);
        defer allocator.free(dst);
        @memset(dst, @as(i16, 0x5A5A));
        ma.ma_convert_pcm_frames_format(dst.ptr + 1, ma.ma_format_s16, src.ptr + 1, ma.ma_format_f32, n, 1, none);
        for (edges, 0..) |x, i| {
            const clipped: f32 = if (x < -1) -1 else if (x > 1) 1 else x;
            try testing.expectEqual(@as(i16, @intFromFloat(clipped * 32767.0)), dst[1 + i]);
        }
        try testing.expectEqual(@as(i16, 0x5A5A), dst[0]);
        try testing.expectEqual(@as(i16, 0x5A5A), dst[n + 1]);
        @memset(dst, @as(i16, 0x5A5A));
        ma.ma_convert_pcm_frames_format(dst.ptr + 4, ma.ma_format_s16, src.ptr + 1, ma.ma_format_f32, n, 1, none);
        for (edges, 0..) |x, i| {
            const clipped: f32 = if (x < -1) -1 else if (x > 1) 1 else x;
            try testing.expectEqual(@as(i16, @intFromFloat(clipped * 32767.0)), dst[4 + i]);
        }
    }

    // Multichannel frames: the sample count is frames*channels, so a
    // batch straddling the frame boundary must not drop or shift lanes.
    {
        const frames: usize = 11;
        const chans: usize = 2;
        const n = frames * chans;
        const src = try allocator.alignedAlloc(f32, .@"16", n);
        defer allocator.free(src);
        for (src, 0..) |*s, i| s.* = @as(f32, @floatFromInt(@as(i32, @intCast(i)) - 10)) * 0.2;
        const dst = try allocator.alignedAlloc(i16, .@"16", n);
        defer allocator.free(dst);
        @memset(dst, @as(i16, 0x5A5A));
        ma.ma_convert_pcm_frames_format(dst.ptr, ma.ma_format_s16, src.ptr, ma.ma_format_f32, frames, chans, none);
        for (src, 0..) |x, i| {
            const clipped: f32 = if (x < -1) -1 else if (x > 1) 1 else x;
            try testing.expectEqual(@as(i16, @intFromFloat(clipped * 32767.0)), dst[i]);
        }
        const ssrc = try allocator.alloc(i16, 15);
        defer allocator.free(ssrc);
        for (ssrc, 0..) |*s, i| s.* = @as(i16, @intCast(@as(i32, @intCast(i)) * 3000 - 20000));
        const sdst = try allocator.alloc(f32, 15);
        defer allocator.free(sdst);
        ma.ma_convert_pcm_frames_format(sdst.ptr, ma.ma_format_f32, ssrc.ptr, ma.ma_format_s16, 5, 3, none);
        for (ssrc, 0..) |s, i| try testing.expectEqual(@as(u32, @bitCast(@as(f32, @floatFromInt(s)) * 0.000030517578125)), @as(u32, @bitCast(sdst[i])));
    }

    // Dither changes lanes only within the dither amplitude; modes the
    // reference ignores must stay bit-identical to the no-dither result.
    {
        const n: usize = 64;
        const src = try allocator.alloc(f32, n);
        defer allocator.free(src);
        @memset(src, 0);
        for ([_]ma.ma_dither_mode{ ma.ma_dither_mode_rectangle, ma.ma_dither_mode_triangle }) |mode| {
            const dst = try allocator.alignedAlloc(i16, .@"16", n);
            defer allocator.free(dst);
            ma.ma_convert_pcm_frames_format(dst.ptr, ma.ma_format_s16, src.ptr, ma.ma_format_f32, n, 1, mode);
            for (dst) |v| try testing.expect(v >= -1 and v <= 1);
        }
        var usrc: [32]u8 = undefined;
        for (&usrc, 0..) |*s, i| s.* = @intCast(i * 7);
        const d1 = try allocator.alloc(i16, usrc.len);
        defer allocator.free(d1);
        const d2 = try allocator.alloc(i16, usrc.len);
        defer allocator.free(d2);
        ma.ma_convert_pcm_frames_format(d1.ptr, ma.ma_format_s16, &usrc, ma.ma_format_u8, usrc.len, 1, none);
        ma.ma_convert_pcm_frames_format(d2.ptr, ma.ma_format_s16, &usrc, ma.ma_format_u8, usrc.len, 1, ma.ma_dither_mode_triangle);
        try testing.expectEqualSlices(i16, d1, d2);
        const ssrc = try allocator.alloc(i16, 64);
        defer allocator.free(ssrc);
        @memset(ssrc, 0);
        const plain = try allocator.alloc(u8, 64);
        defer allocator.free(plain);
        const dithered = try allocator.alloc(u8, 64);
        defer allocator.free(dithered);
        ma.ma_convert_pcm_frames_format(plain.ptr, ma.ma_format_u8, ssrc.ptr, ma.ma_format_s16, 64, 1, none);
        ma.ma_convert_pcm_frames_format(dithered.ptr, ma.ma_format_u8, ssrc.ptr, ma.ma_format_s16, 64, 1, ma.ma_dither_mode_triangle);
        for (plain, dithered) |p, d| {
            const diff: i32 = @as(i32, d) - @as(i32, p);
            try testing.expect(diff >= -1 and diff <= 1);
        }
    }
}

test "vendored PCM conversion gainer interpolation stays in its smoothing window" {
    // The gainer lerps old->new gain over smoothTimeInFrames frames,
    // then applies the new gain flat. Across calls the timer must not
    // restart the window or run the interpolation past it: every lane
    // must stay between the old and new gains (bit-exact here, since
    // the gains are dyadic) and reach the new gain at the window end.
    // Covers the mono, stereo, 5.1 and 7.1 channel layouts the
    // vectorized arms specialize.
    const ma = openmiles.ma;
    const allocator = testing.allocator;
    const smooth: u32 = 4;
    for ([_]u32{ 1, 2, 3, 5, 6, 8 }) |ch| {
        {
            var cfg = ma.ma_gainer_config_init(ch, smooth);
            var g: ma.ma_gainer = undefined;
            try testing.expectEqual(@as(i32, 0), @as(i32, @intCast(ma.ma_gainer_init(&cfg, null, &g))));
            defer ma.ma_gainer_uninit(&g, null);
            try testing.expectEqual(@as(i32, 0), @as(i32, @intCast(ma.ma_gainer_set_gain(&g, 0))));
            const frames: usize = 8;
            const inp = try allocator.alloc(f32, frames * ch);
            defer allocator.free(inp);
            @memset(inp, 1);
            const out = try allocator.alloc(f32, frames * ch);
            defer allocator.free(out);
            @memset(out, -99);
            try testing.expectEqual(@as(i32, 0), @as(i32, @intCast(ma.ma_gainer_process_pcm_frames(&g, out.ptr, inp.ptr, frames))));
            for (out) |v| try testing.expectEqual(@as(u32, @bitCast(@as(f32, 0))), @as(u32, @bitCast(v)));
        }
        {
            var cfg = ma.ma_gainer_config_init(ch, smooth);
            var g: ma.ma_gainer = undefined;
            try testing.expectEqual(@as(i32, 0), @as(i32, @intCast(ma.ma_gainer_init(&cfg, null, &g))));
            defer ma.ma_gainer_uninit(&g, null);
            const one_in = try allocator.alloc(f32, ch);
            defer allocator.free(one_in);
            @memset(one_in, 1);
            const one_out = try allocator.alloc(f32, ch);
            defer allocator.free(one_out);
            @memset(one_out, -99);
            try testing.expectEqual(@as(i32, 0), @as(i32, @intCast(ma.ma_gainer_process_pcm_frames(&g, one_out.ptr, one_in.ptr, 1))));
            for (one_out) |v| try testing.expectEqual(@as(u32, @bitCast(@as(f32, 1))), @as(u32, @bitCast(v)));
            try testing.expectEqual(@as(i32, 0), @as(i32, @intCast(ma.ma_gainer_set_gain(&g, 0))));
            for (0..ch) |c| {
                try testing.expectEqual(@as(u32, @bitCast(@as(f32, 1))), @as(u32, @bitCast(g.pOldGains[c])));
                try testing.expectEqual(@as(u32, @bitCast(@as(f32, 0))), @as(u32, @bitCast(g.pNewGains[c])));
            }
            const want_gain = [_]f32{ 1, 0.75, 0.5, 0.25, 0, 0, 0, 0, 0 };
            const frames: usize = want_gain.len;
            const inp = try allocator.alloc(f32, frames * ch);
            defer allocator.free(inp);
            @memset(inp, 1);
            const out = try allocator.alloc(f32, frames * ch);
            defer allocator.free(out);
            @memset(out, -99);
            try testing.expectEqual(@as(i32, 0), @as(i32, @intCast(ma.ma_gainer_process_pcm_frames(&g, out.ptr, inp.ptr, 2))));
            try testing.expectEqual(@as(u32, 2), @as(u32, g.t));
            try testing.expectEqual(@as(i32, 0), @as(i32, @intCast(ma.ma_gainer_process_pcm_frames(&g, out.ptr + 2 * ch, inp.ptr + 2 * ch, frames - 2))));
            try testing.expectEqual(@as(u32, smooth), @as(u32, g.t));
            for (want_gain, 0..) |gain, f| {
                for (0..ch) |c| try testing.expectEqual(@as(u32, @bitCast(gain)), @as(u32, @bitCast(out[f * ch + c])));
            }
            try testing.expectEqual(@as(i32, 0), @as(i32, @intCast(ma.ma_gainer_set_gain(&g, 2))));
            try testing.expectEqual(@as(i32, 0), @as(i32, @intCast(ma.ma_gainer_set_master_volume(&g, 0.5))));
            const buf = try allocator.alloc(f32, 6 * ch);
            defer allocator.free(buf);
            @memset(buf, 1);
            const bufin = try allocator.alloc(f32, 6 * ch);
            defer allocator.free(bufin);
            @memset(bufin, 1);
            // Separate in/out buffers: the internal path marks both
            // MA_RESTRICT, so an in-place call is outside its contract.
            try testing.expectEqual(@as(i32, 0), @as(i32, @intCast(ma.ma_gainer_process_pcm_frames(&g, buf.ptr, bufin.ptr, 6))));
            const want2 = [_]f32{ 0, 0.25, 0.5, 0.75, 1, 1 };
            for (want2, 0..) |gain, f| {
                for (0..ch) |c| try testing.expectEqual(@as(u32, @bitCast(gain)), @as(u32, @bitCast(buf[f * ch + c])));
            }
        }
    }
}

test "buildAdpcmWav carries the IMA step index across block headers (MSS parity)" {
    // MSS (mssadpcm.cpp) carries the step index across blocks: each block
    // header stores the value carried from the prior block, not 0. A loud,
    // fast-adapting signal saturates the step index within the first block, so
    // the second block's header step-index byte must be non-zero; a per-block
    // reset writes 0 there, diverging from MSS from block 2 on.
    const allocator = testing.allocator;
    // mono @ 11025 Hz -> block_size 256, spb 505; >505 samples spans 2 blocks.
    var pcm: [1100]i16 = undefined;
    for (&pcm, 0..) |*s, i| s.* = if (i % 2 == 0) @as(i16, 12000) else @as(i16, -12000);
    const wav = try openmiles.buildAdpcmWav(allocator, &pcm, pcm.len, 1, 11025);
    defer allocator.free(wav);

    // Header is 60 bytes (RIFF/fmt(20)/fact/data); block_size 256. The second
    // block's header begins at 60 + 256; its byte +2 is the carried step index.
    const block_size: usize = 256;
    const second_block_stepidx = wav[60 + block_size + 2];
    // Exact carried value for this signal, not just non-zero: a carried
    // index of e.g. 1 (barely adapted) would pass != 0 while diverging
    // from MSS step tracking from block 2 on.
    try testing.expectEqual(@as(u8, 84), second_block_stepidx);
    try testing.expect(second_block_stepidx <= 88); // valid IMA step index range
    // First block always starts at step index 0 (MSS inits lstepi=0 once).
    try testing.expectEqual(@as(u8, 0), wav[60 + 2]);
}

test "AIL_compress_ADPCM: SDK block alignment, 8-bit input, and validation guards" {
    // Block alignment scales with rate: 256<<(ch/2), ×(rate+5000)/11025 above 11025.
    const cases = [_]struct { ch: i32, rate: u32, blk: u32 }{
        .{ .ch = 1, .rate = 8000, .blk = 256 }, // <= 11025 -> base 256 (mono)
        .{ .ch = 2, .rate = 8000, .blk = 512 }, // base 512 (stereo)
        .{ .ch = 1, .rate = 44100, .blk = 1024 }, // 256 * ((44100+5000)/11025=4)
        .{ .ch = 2, .rate = 44100, .blk = 2048 }, // 512 * 4
    };
    var pcm: [64]i16 = @splat(0);
    for (cases) |c| {
        var info: openmiles.AILSOUNDINFO = .{};
        info.data_ptr = @ptrCast(&pcm);
        info.data_len = pcm.len * 2;
        info.format = 1;
        info.bits = 16;
        info.channels = c.ch;
        info.rate = c.rate;
        var op: *anyopaque = undefined;
        var os: u32 = 0;
        try testing.expect(api_digital.AIL_compress_ADPCM(&info, &op, &os) != 0);
        defer std.c.free(op);
        var wi: openmiles.AILSOUNDINFO = .{};
        try testing.expect(api_digital.AIL_WAV_info(op, &wi) != 0);
        try testing.expectEqual(c.blk, wi.block_size);
    }
    // 8-bit unsigned PCM is accepted (promoted to 16-bit) and compresses.
    var u8pcm: [64]u8 = @splat(128);
    var info8: openmiles.AILSOUNDINFO = .{};
    info8.data_ptr = @ptrCast(&u8pcm);
    info8.data_len = u8pcm.len;
    info8.format = 1;
    info8.bits = 8;
    info8.channels = 1;
    info8.rate = 22050;
    var op8: *anyopaque = undefined;
    var os8: u32 = 0;
    try testing.expect(api_digital.AIL_compress_ADPCM(&info8, &op8, &os8) != 0);
    std.c.free(op8);
    // Validation: non-PCM format and unsupported bit depth are rejected.
    info8.format = 0x11; // already compressed
    try testing.expectEqual(@as(i32, 0), api_digital.AIL_compress_ADPCM(&info8, &op8, &os8));
    info8.format = 1;
    info8.bits = 24; // unsupported
    try testing.expectEqual(@as(i32, 0), api_digital.AIL_compress_ADPCM(&info8, &op8, &os8));
}

test "AIL_file_type detects MPEG audio by frame sync (MP3 = layer III)" {
    // ID3v2 header (10 bytes, size 0) then an MPEG-1 Layer III frame sync.
    var mp3 = [_]u8{ 'I', 'D', '3', 3, 0, 0, 0, 0, 0, 0, 0xFF, 0xFB, 0x90, 0x00, 0, 0, 0, 0 };
    try testing.expectEqual(@as(i32, 13), api_file.AIL_file_type(&mp3, mp3.len)); // MPEG_L3_AUDIO
}

test "AIL_redbook_status returns REDBOOK_* codes (STOPPED=0, ERROR=3)" {
    // Values are the REDBOOK_* defines in src/mss.h; the engine enum only holds
    // the three a live drive can be in.
    try testing.expectEqual(@as(u32, 0), @backingInt(openmiles.RedbookStatus.stopped));
    try testing.expectEqual(@as(u32, 1), @backingInt(openmiles.RedbookStatus.playing));
    try testing.expectEqual(@as(u32, 2), @backingInt(openmiles.RedbookStatus.paused));
    const allocator = testing.allocator;
    const rb = try openmiles.Redbook.init(allocator);
    defer rb.deinit();
    try testing.expectEqual(@as(u32, 0), api_redbook.AIL_redbook_status(rb)); // REDBOOK_STOPPED
    try testing.expectEqual(@as(u32, 3), api_redbook.AIL_redbook_status(null)); // REDBOOK_ERROR
}

test "AILSOUNDINFO layout: channel_mask present only for v8+" {
    // 3.x/6.1/6.5/7.0 have 9 fields (36 bytes); 8.0 added channel_mask between
    // `channels` and `samples` -> 10 fields (40 bytes), retained in 9.x. Verified
    // by disassembling AIL_API_set_sample_info: 8.0e/9.1d read channel_mask at
    // info+0x18 and block_size at +0x20; 7.0k reads block_size at +0x1c with no
    // channel_mask. A wrong layout shifts samples/block_size/initial_ptr and
    // corrupts what a game reads. Offsets in bytes depend on pointer size (4 on
    // the x86 DLL, 8 on the native test target), so assert pointer-size-
    // independent properties: field presence and ordering.
    const T = openmiles.AILSOUNDINFO;
    if (openmiles.mss_version >= 80) {
        try testing.expect(@hasField(T, "channel_mask"));
        try testing.expect(@offsetOf(T, "channels") < @offsetOf(T, "channel_mask"));
        try testing.expect(@offsetOf(T, "channel_mask") < @offsetOf(T, "samples"));
    } else {
        try testing.expect(!@hasField(T, "channel_mask"));
    }
    try testing.expect(@offsetOf(T, "channels") < @offsetOf(T, "samples"));
    try testing.expect(@offsetOf(T, "samples") < @offsetOf(T, "block_size"));
}

test "AIL_WAV_info reports the WAVE format tag and SDK fields" {
    const allocator = testing.allocator;
    // PCM stereo 16-bit -> format is the WAVE tag WAVE_FORMAT_PCM = 1 (NOT DIG_F_).
    const pcm: [64]u8 = @splat(0);
    const wav = try openmiles.buildWavFromPcm(allocator, &pcm, 2, 44100, 16);
    defer allocator.free(wav);
    var info: openmiles.AILSOUNDINFO = .{};
    try testing.expect(api_digital.AIL_WAV_info(@ptrCast(wav.ptr), &info) != 0);
    try testing.expectEqual(@as(i32, 1), info.format); // WAVE_FORMAT_PCM
    try testing.expectEqual(@as(i32, 16), info.bits);
    try testing.expectEqual(@as(i32, 2), info.channels);
    try testing.expectEqual(@as(u32, 44100), info.rate);
    // samples is the per-channel frame count ((data_len*8)/(bits*channels)):
    // 64 bytes of 16-bit stereo is 16 frames, and the SDK sizes decoded output
    // as samples*channels*16/8.
    try testing.expectEqual(@as(u32, 16), info.samples);
    try testing.expect(info.data_ptr != null);
    try testing.expect(info.initial_ptr != null); // SDK: always data_ptr, not null
    if (@hasField(openmiles.AILSOUNDINFO, "channel_mask")) {
        try testing.expectEqual(~@as(u32, 0), info.channel_mask);
    }

    // IMA ADPCM (wFormatTag=0x11) stereo -> format is the WAVE tag 0x11 (17).
    var adpcm = [_]u8{
        'R',  'I',  'F', 'F', 44, 0, 0, 0, 'W',  'A', 'V', 'E',
        'f',  'm',  't', ' ', 16, 0, 0, 0, 0x11, 0,   2,   0,
        0x44, 0xAC, 0,   0,   0,  0, 0, 0, 0,    0,   4,   0,
        'd',  'a',  't', 'a', 8,  0, 0, 0, 0,    0,   0,   0,
        0,    0,    0,   0,
    };
    var info2: openmiles.AILSOUNDINFO = .{};
    try testing.expect(api_digital.AIL_WAV_info(&adpcm, &info2) != 0);
    try testing.expectEqual(@as(i32, 0x11), info2.format); // WAVE_FORMAT_IMA_ADPCM
}

test "AIL_WAV_file_write interprets the DIG_F format code (not a bit depth)" {
    const data: [64]u8 = @splat(0);
    // Per-test tmp dir, not a fixed cwd name: a fixed name collides with a
    // parallel filtered run in the same tree and leaks into the checkout on
    // a killed run. The path is spelled relative to the cwd (where the test
    // binary runs) so the writers open it exactly as a game would.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [256]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buf, ".zig-cache{c}tmp{c}{s}{c}om_wavfmt_test.wav", .{ std.fs.path.sep, std.fs.path.sep, &tmp.sub_path, std.fs.path.sep }, 0);
    const H = struct {
        fn readWav(p: []const u8, buf: []u8) ![]u8 {
            const io = openmiles.io;
            const f = try openmiles.fs_compat.openFile(io, p, .{});
            defer f.close(io);
            const n: usize = @intCast(try f.length(io));
            _ = try f.readPositionalAll(io, buf[0..n], 0);
            return buf[0..n];
        }
    };
    var rb: [512]u8 = undefined;
    // DIG_F format 3 = DIG_F_16BITS_MASK|DIG_F_STEREO_MASK -> 16-bit stereo.
    try testing.expectEqual(@as(i32, 1), api_digital.AIL_WAV_file_write(path, @ptrCast(@constCast(&data)), data.len, 22050, 3));
    const b = try H.readWav(path, &rb);
    try testing.expectEqual(@as(u16, 2), std.mem.readInt(u16, b[22..][0..2], .little)); // channels
    try testing.expectEqual(@as(u16, 16), std.mem.readInt(u16, b[34..][0..2], .little)); // bits
    // DIG_F format 0 -> 8-bit mono.
    try testing.expectEqual(@as(i32, 1), api_digital.AIL_WAV_file_write(path, @ptrCast(@constCast(&data)), data.len, 22050, 0));
    const b2 = try H.readWav(path, &rb);
    try testing.expectEqual(@as(u16, 1), std.mem.readInt(u16, b2[22..][0..2], .little));
    try testing.expectEqual(@as(u16, 8), std.mem.readInt(u16, b2[34..][0..2], .little));

    // DIG_F_MULTICHANNEL_MASK (16) packs the channel count in the high 16 bits.
    // MSS 8.0+ writes that count; pre-8.0 has no multichannel path (bit 16 was
    // DIG_F_USING_ASI) and falls back to the stereo bit, here mono.
    const mc_format: i32 = (6 << 16) | 16 | 1; // 6ch, multichannel, 16-bit
    try testing.expectEqual(@as(i32, 1), api_digital.AIL_WAV_file_write(path, @ptrCast(@constCast(&data)), data.len, 22050, mc_format));
    const b3 = try H.readWav(path, &rb);
    const got_ch = std.mem.readInt(u16, b3[22..][0..2], .little);
    if (openmiles.mss_version >= 80) {
        try testing.expectEqual(@as(u16, 6), got_ch); // multichannel count honored
        // block_align = ch*bits/8 = 6*2 = 12; avg_bps = rate*block_align.
        try testing.expectEqual(@as(u16, 12), std.mem.readInt(u16, b3[32..][0..2], .little));
        try testing.expectEqual(@as(u32, 22050 * 12), std.mem.readInt(u32, b3[28..][0..4], .little));
    } else {
        try testing.expectEqual(@as(u16, 1), got_ch); // no multichannel: stereo bit unset -> mono
    }
}

test "AIL_WAV_file_write reports a short write instead of a truncated file" {
    const data: [64]u8 = @splat(0);
    // Per-test tmp dir (see the DIG_F test): unique per run, cleaned up by
    // the TmpDir, and the fault hooks still match on the leaf name.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [256]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buf, ".zig-cache{c}tmp{c}{s}{c}om_wavshort_test.wav", .{ std.fs.path.sep, std.fs.path.sep, &tmp.sub_path, std.fs.path.sep }, 0);
    const Faults = struct {
        fn truncate(p: []const u8) ?usize {
            if (!std.mem.endsWith(u8, p, "om_wavshort_test.wav")) return null;
            return 4;
        }
    };
    const fault: openmiles.fs_compat.Fault = .{ .truncate_write = Faults.truncate };
    defer openmiles.fs_compat.fault = null;
    openmiles.fs_compat.fault = &fault;
    // A partial WAV on disk must not read as success, or the caller reads the
    // truncated image back as a complete file.
    try testing.expectEqual(@as(i32, 0), api_digital.AIL_WAV_file_write(path, @ptrCast(@constCast(&data)), data.len, 22050, 3));
    try testing.expect(api_file.AIL_file_error()[0] != 0);
    // The partial file itself is removed, so a later read cannot take the
    // prefix for a complete WAV.
    std.Io.Dir.cwd().access(openmiles.io, path, .{}) catch |err| try testing.expectEqual(error.FileNotFound, err);
    // AIL_file_write cleans up the same way.
    var raw_buf: [256]u8 = undefined;
    const raw_path = try std.fmt.bufPrintSentinel(&raw_buf, ".zig-cache{c}tmp{c}{s}{c}om_fileshort_test.bin", .{ std.fs.path.sep, std.fs.path.sep, &tmp.sub_path, std.fs.path.sep }, 0);
    const RawFaults = struct {
        fn truncate(p: []const u8) ?usize {
            if (!std.mem.endsWith(u8, p, "om_fileshort_test.bin")) return null;
            return 4;
        }
    };
    const raw_fault: openmiles.fs_compat.Fault = .{ .truncate_write = RawFaults.truncate };
    openmiles.fs_compat.fault = &raw_fault;
    try testing.expectEqual(@as(i32, 0), api_file.AIL_file_write(raw_path, @ptrCast(@constCast(&data)), data.len));
    std.Io.Dir.cwd().access(openmiles.io, raw_path, .{}) catch |err| try testing.expectEqual(error.FileNotFound, err);
}

test "write exports refuse a lying length and a '..' name before touching the file" {
    // Both write exports slice (pointer, len) with no extent proof: a len
    // past the load bound reads past a shorter caller's buffer, and a `..`
    // name built from level/save strings walks the truncating create out of
    // the caller's tree. Refusal must precede any create, so no file appears.
    var data: [64]u8 = @splat(0);
    // Per-test tmp dir for the refusal-absence checks below: a fixed cwd
    // name could be left by a killed earlier run and read as a create.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var wav_buf: [256]u8 = undefined;
    const wav_path = try std.fmt.bufPrintSentinel(&wav_buf, ".zig-cache{c}tmp{c}{s}{c}om_wav_trav_test.wav", .{ std.fs.path.sep, std.fs.path.sep, &tmp.sub_path, std.fs.path.sep }, 0);
    var bin_buf: [256]u8 = undefined;
    const bin_path = try std.fmt.bufPrintSentinel(&bin_buf, ".zig-cache{c}tmp{c}{s}{c}om_file_trav_test.bin", .{ std.fs.path.sep, std.fs.path.sep, &tmp.sub_path, std.fs.path.sep }, 0);
    const lying: u32 = @intCast(openmiles.max_file_load_bytes + 1);
    try testing.expectEqual(@as(i32, 0), api_digital.AIL_WAV_file_write(wav_path, @ptrCast(&data), lying, 22050, 3));
    try testing.expectEqual(@as(i32, 0), api_file.AIL_file_write(bin_path, @ptrCast(&data), lying));

    const trav_wav = "../om_wav_trav_test.wav";
    try testing.expectEqual(@as(i32, 0), api_digital.AIL_WAV_file_write(trav_wav, @ptrCast(&data), data.len, 22050, 3));
    try testing.expect(std.mem.indexOf(u8, std.mem.span(api_file.AIL_file_error()), "'..'") != null);
    const trav_file = "../om_file_trav_test.bin";
    try testing.expectEqual(@as(i32, 0), api_file.AIL_file_write(trav_file, @ptrCast(&data), data.len));
    try testing.expect(std.mem.indexOf(u8, std.mem.span(api_file.AIL_file_error()), "'..'") != null);
    // Nothing was created: the lying-length names stay absent in the tmp
    // dir, and the traversal names stay absent outside the working dir.
    std.Io.Dir.cwd().access(openmiles.io, wav_path, .{}) catch |err| try testing.expectEqual(error.FileNotFound, err);
    std.Io.Dir.cwd().access(openmiles.io, bin_path, .{}) catch |err| try testing.expectEqual(error.FileNotFound, err);
    std.Io.Dir.cwd().access(openmiles.io, trav_wav, .{}) catch |err| try testing.expectEqual(error.FileNotFound, err);
    std.Io.Dir.cwd().access(openmiles.io, trav_file, .{}) catch |err| try testing.expectEqual(error.FileNotFound, err);
}

test "isSafeWritePath refuses device, stream, and stripped spellings the '..' check misses" {
    // A level/save-built name that is a DOS device, an NTFS stream, or a
    // trailing-dot/space spelling creates/truncates something other than the
    // file the name appears to name (or nothing at all), so the truncating
    // write refuses it before any create. Ordinary relative and absolute
    // names keep working: the game naming its own output is the SDK contract.
    for ([_][]const u8{
        "NUL",
        "con.wav",
        "aux.bin",
        "raw.wav:stream",
        "out.wav ",
        "out.wav.",
        "sub\u{202e}dir/out.wav",
        "sub\u{200e}dir/out.wav",
        "sub\u{061c}dir/out.wav",
        "sub:stream/out.wav",
        "dir /out.wav",
        "dir./out.wav",
        "../out.wav",
        "\\\\server\\share\\out.wav",
        "//server/share/out.wav",
        "~/out.wav",
        "",
        "sub/~/out.wav",
        "~root/out.wav",
        "C:out.wav",
        "./out.wav",
        "sub/./out.bin",
        "sub//out.bin",
        "a//b.bin",
        "/tmp//out.wav",
    }) |p| {
        try testing.expect(!openmiles.isSafeWritePath(p));
    }
    for ([_][]const u8{
        "out.wav",
        "sub/dir/out.wav",
        "C:\\Games\\out.wav",
        "C:/Games/out.wav",
        "/tmp/out.wav",
        "/out.wav",
    }) |p| {
        try testing.expect(openmiles.isSafeWritePath(p));
    }
    // Both write exports refuse before touching the file.
    var data: [64]u8 = @splat(0);
    try testing.expectEqual(@as(i32, 0), api_digital.AIL_WAV_file_write("NUL", @ptrCast(&data), data.len, 22050, 3));
    try testing.expectEqual(@as(i32, 0), api_file.AIL_file_write("raw.bin:stream", @ptrCast(&data), data.len));
}

test "Sequence.load refuses a length past the whole-file bound" {
    // (pointer, size) with no extent proof, like Sample.load: a size past the
    // bound is a lying length over a shorter buffer, and slicing it hands the
    // MIDI parser memory past the caller's allocation.
    const allocator = testing.allocator;
    const driver = try openmiles.MidiDriver.init(allocator);
    defer driver.deinit();
    const seq = try openmiles.Sequence.init(driver);
    defer seq.deinit();
    var data: [64]u8 = @splat(0);
    const lying: i32 = @intCast(openmiles.max_file_load_bytes + 1);
    try testing.expectError(error.InvalidParam, seq.load(@ptrCast(&data), lying));
}

test "AIL_open_ASI_provider refuses an image past the load bound" {
    // (buffer, size) with no extent proof: a size past the bound is a lying
    // length over a shorter buffer, and the MZ check plus the temp write
    // would read past the caller's allocation into the file the loader maps.
    const api_rib = @import("api/rib.zig");
    var image: [64]u8 = @splat(0);
    image[0] = 'M';
    image[1] = 'Z';
    const lying: u32 = @intCast(openmiles.max_file_load_bytes + 1);
    try testing.expect(api_rib.AIL_open_ASI_provider(&image, lying) == null);
    try testing.expect(std.mem.indexOf(u8, std.mem.sliceTo(openmiles.last_error_buf, 0), "size limit") != null);
}

test "AIL_WAV_info handles WAVEFORMATEXTENSIBLE PCM (format->1, channel_mask, reject non-PCM)" {
    // fmt chunk = 40 bytes (WAVEFORMATEXTENSIBLE), data = 16 bytes (stereo 16-bit).
    const mk = struct {
        fn build(buf: []u8, guid: [16]u8) void {
            @memset(buf, 0);
            @memcpy(buf[0..4], "RIFF");
            const riff: u32 = @intCast(buf.len - 8);
            buf[4] = @truncate(riff);
            buf[5] = @truncate(riff >> 8);
            @memcpy(buf[8..12], "WAVE");
            @memcpy(buf[12..16], "fmt ");
            buf[16] = 40; // fmt chunk size
            buf[20] = 0xFE;
            buf[21] = 0xFF; // format_tag = 0xFFFE (EXTENSIBLE)
            buf[22] = 2; // channels
            buf[24] = 0x44;
            buf[25] = 0xAC; // 44100
            buf[32] = 4; // block_align = 4 (= channels*2)
            buf[34] = 16; // bits
            buf[36] = 22; // cbSize
            buf[38] = 16; // validBitsPerSample
            buf[40] = 0x03; // dwChannelMask = FL|FR
            @memcpy(buf[44..60], &guid); // SubFormat GUID
            @memcpy(buf[60..64], "data");
            buf[64] = 16; // data_len
        }
    };
    const pcm_guid = [16]u8{ 0x01, 0, 0, 0, 0, 0, 0x10, 0, 0x80, 0, 0, 0xaa, 0, 0x38, 0x9b, 0x71 };
    var buf: [84]u8 = undefined; // 12 + 8 + 40 + 8 + 16
    mk.build(&buf, pcm_guid);
    var info: openmiles.AILSOUNDINFO = .{};
    try testing.expect(api_digital.AIL_WAV_info(&buf, &info) != 0);
    try testing.expectEqual(@as(i32, 1), info.format); // reported as plain PCM
    if (@hasField(openmiles.AILSOUNDINFO, "channel_mask"))
        try testing.expectEqual(@as(u32, 0x3), info.channel_mask); // from dwChannelMask
    try testing.expectEqual(@as(u32, 4), info.samples); // 16 bytes * 8 / (16 bits * 2 channels)
    // A non-PCM subformat (IEEE float GUID) is rejected.
    const float_guid = [16]u8{ 0x03, 0, 0, 0, 0, 0, 0x10, 0, 0x80, 0, 0, 0xaa, 0, 0x38, 0x9b, 0x71 };
    mk.build(&buf, float_guid);
    var info2: openmiles.AILSOUNDINFO = .{};
    try testing.expectEqual(@as(i32, 0), api_digital.AIL_WAV_info(&buf, &info2));
}

test "AIL_WAV_info computes IMA ADPCM sample count via the SDK block formula" {
    // Production-like block_align so the formula (not the degenerate <spb0 path)
    // runs: stereo, block_align=512, data_len=1024 (2 blocks). SDK (wavefile.cpp):
    //   spb0 = 4 << (channels/2) = 8
    //   samples_per_block = 1 + (512-8)*8/8 = 505
    //   samples = ceil(1024/512) * 505 = 2 * 505 = 1010
    const data_len: u32 = 1024;
    const buf = try testing.allocator.alloc(u8, 44 + data_len);
    defer testing.allocator.free(buf);
    @memset(buf, 0);
    @memcpy(buf[0..4], "RIFF");
    @memcpy(buf[8..12], "WAVE");
    @memcpy(buf[12..16], "fmt ");
    buf[16] = 16; // fmt chunk size
    buf[20] = 0x11; // IMA ADPCM
    buf[22] = 2; // channels
    buf[24] = 0x44;
    buf[25] = 0xAC; // 44100
    buf[32] = 0x00;
    buf[33] = 0x02; // block_align = 512
    buf[34] = 4; // bits
    @memcpy(buf[36..40], "data");
    buf[40] = 0x00;
    buf[41] = 0x04; // data_len = 1024
    const riff_size: u32 = @intCast(buf.len - 8);
    buf[4] = @truncate(riff_size);
    buf[5] = @truncate(riff_size >> 8);
    var info: openmiles.AILSOUNDINFO = .{};
    try testing.expect(api_digital.AIL_WAV_info(buf.ptr, &info) != 0);
    try testing.expectEqual(@as(i32, 0x11), info.format);
    try testing.expectEqual(@as(u32, 512), info.block_size);
    try testing.expectEqual(@as(u32, 1010), info.samples);
}

test "AIL_WAV_info clamps a data chunk longer than the image (no over-read)" {
    // A crafted WAV declares a 4 GiB data chunk but carries 4 bytes of audio.
    // info.data_len must be the bytes present, so a consumer that
    // decodes or copies data_len bytes stays inside the caller's buffer.
    var buf: [48]u8 = undefined;
    @memset(&buf, 0);
    @memcpy(buf[0..4], "RIFF");
    @memcpy(buf[8..12], "WAVE");
    @memcpy(buf[12..16], "fmt ");
    buf[16] = 16; // fmt chunk size
    buf[22] = 1; // channels
    buf[24] = 0x44;
    buf[25] = 0xAC; // 44100
    buf[32] = 2; // block_align
    buf[34] = 16; // bits
    @memcpy(buf[36..40], "data");
    @memcpy(buf[40..44], &[_]u8{ 0xFF, 0xFF, 0xFF, 0xFF }); // declares 0xFFFFFFFF
    const riff_size: u32 = @intCast(buf.len - 8);
    buf[4] = @truncate(riff_size);
    buf[5] = @truncate(riff_size >> 8);

    var info: openmiles.AILSOUNDINFO = .{};
    try testing.expect(api_digital.AIL_WAV_info(&buf, &info) != 0);
    try testing.expectEqual(@as(u32, 4), info.data_len); // 48 - 44
    try testing.expectEqual(@as(u32, 2), info.samples); // 4 bytes * 8 / (16 bits * 1 ch)
}

test "AIL_load_sample_buffer returns the resolved slot (-1 on bad input) (SDK)" {
    const drv = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer drv.deinit();
    const s = try openmiles.Sample.init(drv);
    defer s.deinit();
    var info: openmiles.AILSOUNDINFO = .{};
    info.channels = 1;
    info.bits = 16;
    try testing.expectEqual(@as(i32, 1), api_v7.AIL_set_sample_info(s, &info)); // give it a PCM format -> streaming path
    var buf: [64]u8 = @splat(0);
    const p: *anyopaque = @ptrCast(&buf);
    // n_buffers defaults to 2: slots 0 and 1 are valid and echoed back.
    try testing.expectEqual(@as(i32, 0), api_digital.AIL_load_sample_buffer(s, 0, p, 64));
    try testing.expectEqual(@as(i32, 1), api_digital.AIL_load_sample_buffer(s, 1, p, 64));
    // Slot >= n_buffers (2) is rejected with -1.
    try testing.expectEqual(@as(i32, -1), api_digital.AIL_load_sample_buffer(s, 2, p, 64));
    // MSS_BUFFER_HEAD (-1) resolves to the ring head and advances it (0,1,0,...).
    // A second sample, so the head walks free slots: on `s` both are taken by
    // the loads above, and a submission into a taken slot is refused.
    const s2 = try openmiles.Sample.init(drv);
    defer s2.deinit();
    try testing.expectEqual(@as(i32, 1), api_v7.AIL_set_sample_info(s2, &info));
    const h0 = api_digital.AIL_load_sample_buffer(s2, -1, p, 64);
    const h1 = api_digital.AIL_load_sample_buffer(s2, -1, p, 64);
    try testing.expect(h0 >= 0 and h1 >= 0 and h0 != h1);
    // The head came back around to a slot that still holds its buffer: the
    // repeat is reported, not taken.
    try testing.expectEqual(@as(i32, -1), api_digital.AIL_load_sample_buffer(s2, -1, p, 64));
    // Null sample -> -1.
    try testing.expectEqual(@as(i32, -1), api_digital.AIL_load_sample_buffer(null, 0, p, 64));
}

test "AIL_load_sample_buffer refuses a length past the load bound (no clamp)" {
    // Whole-image path (no PCM format): a length past the cap must refuse,
    // not clamp to maxInt(i32) and slice billions of bytes past the caller's
    // 64-byte buffer. The streaming path already refuses via loadStreamBuffer.
    const drv = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer drv.deinit();
    const s = try openmiles.Sample.init(drv);
    defer s.deinit();
    // A minimal valid WAV, so the in-bound load below reaches the decoder.
    var buf: [64]u8 = @splat(0);
    @memcpy(buf[0..4], "RIFF");
    std.mem.writeInt(u32, buf[4..8], 56, .little);
    @memcpy(buf[8..12], "WAVE");
    @memcpy(buf[12..16], "fmt ");
    std.mem.writeInt(u32, buf[16..20], 16, .little);
    std.mem.writeInt(u16, buf[20..22], 1, .little);
    std.mem.writeInt(u16, buf[22..24], 1, .little);
    std.mem.writeInt(u32, buf[24..28], 44100, .little);
    std.mem.writeInt(u32, buf[28..32], 88200, .little);
    std.mem.writeInt(u16, buf[32..34], 2, .little);
    std.mem.writeInt(u16, buf[34..36], 16, .little);
    @memcpy(buf[36..40], "data");
    std.mem.writeInt(u32, buf[40..44], 20, .little);
    const p: *anyopaque = @ptrCast(&buf);
    const lying: u32 = @intCast(openmiles.max_file_load_bytes + 1);
    try testing.expectEqual(@as(i32, -1), api_digital.AIL_load_sample_buffer(s, 0, p, lying));
    // The in-bound path still accepts an in-bound length afterwards.
    try testing.expectEqual(@as(i32, 0), api_digital.AIL_load_sample_buffer(s, 0, p, 64));
}

test "AIL_load_sample_buffer: a rejected repeat leaves the stream live (SDK)" {
    // A repeat submission into an occupied slot is refused with -1, but the
    // ring and the ma_sound it feeds are already built and live: the refusal
    // must not tear the stream source down underneath them, or the accepted
    // buffer in slot 0 never plays and its EOB never fires.
    const drv = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer drv.deinit();
    const s = try openmiles.Sample.init(drv);
    defer s.deinit();
    var info: openmiles.AILSOUNDINFO = .{};
    info.channels = 1;
    info.bits = 16;
    try testing.expectEqual(@as(i32, 1), api_v7.AIL_set_sample_info(s, &info));
    var buf: [64]u8 = @splat(0);
    const p: *anyopaque = @ptrCast(&buf);
    try testing.expectEqual(@as(i32, 0), api_digital.AIL_load_sample_buffer(s, 0, p, 64));
    // The same slot again: refused, and the sample stays on its live stream.
    try testing.expectEqual(@as(i32, -1), api_digital.AIL_load_sample_buffer(s, 0, p, 64));
    try testing.expect(s.stream_active);
    try testing.expect(s.is_initialized);
    try testing.expectEqual(@as(i32, 1), s.streamBufferReady());
    // The source the ma_sound reads is still initialized: frames can be
    // pulled through it, which a teardown on the rejection path would break.
    var out: [32]u8 = @splat(0xAA);
    var read_frames: u64 = 0;
    const rr = openmiles.ma.ma_data_source_read_pcm_frames(&s.stream_src.base, &out, 16, &read_frames);
    try testing.expectEqual(openmiles.ma.MA_SUCCESS, rr);
    try testing.expectEqual(@as(u64, 16), read_frames);
    // The other slot still takes a buffer, so the ring the refusal reported
    // against is the ring still serving.
    try testing.expectEqual(@as(i32, 1), api_digital.AIL_load_sample_buffer(s, 1, p, 64));
    try testing.expect(s.stream_active);
}

test "AIL_sample_buffer_info: null -> head/tail -1, return is starved not success (SDK)" {
    var pos: u32 = 99;
    var len: u32 = 99;
    var head: i32 = 99;
    var tail: i32 = 99;
    // Null sample: pos/len 0, head/tail -1, return 0.
    try testing.expectEqual(@as(i32, 0), api_digital.AIL_sample_buffer_info(null, 0, &pos, &len, &head, &tail));
    try testing.expectEqual(@as(u32, 0), pos);
    try testing.expectEqual(@as(u32, 0), len);
    try testing.expectEqual(@as(i32, -1), head);
    try testing.expectEqual(@as(i32, -1), tail);

    // A loaded (whole-buffer) sample isn't starved -> returns 0, reports len.
    const drv = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer drv.deinit();
    const s = try openmiles.Sample.init(drv);
    defer s.deinit();
    const pcm: [64]u8 = @splat(0);
    const wav = try openmiles.buildWavFromPcm(testing.allocator, &pcm, 1, 8000, 16);
    defer testing.allocator.free(wav);
    try s.loadFromMemory(wav, false);
    head = 99;
    tail = 99;
    // Not streaming and not starved -> return 0; head/tail report the ring pointer (0).
    try testing.expectEqual(@as(i32, 0), api_digital.AIL_sample_buffer_info(s, 0, &pos, &len, &head, &tail));
    try testing.expectEqual(@as(i32, 0), head);
    try testing.expectEqual(@as(i32, 0), tail);
}

test "AIL_sample_buffer_info: MSS_BUFFER_HEAD (-1) reports the ring head slot (SDK)" {
    // A load via MSS_BUFFER_HEAD advances the head; asking for -1 must
    // report that head slot (empty, so len 0), not slot 0's just-loaded
    // 64 bytes, and head/tail must name the same slot.
    const drv = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer drv.deinit();
    const s = try openmiles.Sample.init(drv);
    defer s.deinit();
    var info: openmiles.AILSOUNDINFO = .{};
    info.channels = 1;
    info.bits = 16;
    try testing.expectEqual(@as(i32, 1), api_v7.AIL_set_sample_info(s, &info));
    var buf: [64]u8 = @splat(0);
    const p: *anyopaque = @ptrCast(&buf);
    try testing.expectEqual(@as(i32, 0), api_digital.AIL_load_sample_buffer(s, -1, p, 64));
    var pos: u32 = 99;
    var len: u32 = 99;
    var head: i32 = 99;
    var tail: i32 = 99;
    try testing.expectEqual(@as(i32, 0), api_digital.AIL_sample_buffer_info(s, -1, &pos, &len, &head, &tail));
    try testing.expectEqual(@as(i32, 1), head);
    try testing.expectEqual(@as(i32, 1), tail);
    try testing.expectEqual(@as(u32, 0), len); // slot 1 holds nothing yet
    // An explicit slot still reports its own contents.
    try testing.expectEqual(@as(i32, 0), api_digital.AIL_sample_buffer_info(s, 0, &pos, &len, &head, &tail));
    try testing.expectEqual(@as(u32, 64), len);
}

test "AIL_init_sample return-class version split: void (<=7) vs S32 (8+)" {
    const drv = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer drv.deinit();
    const s = try openmiles.Sample.init(drv);
    defer s.deinit();
    // Pre-8.0 form is void (the table exports AIL_init_sample@4 through v6.6,
    // and AIL_init_sample_v7@12 at v7).
    api_digital.AIL_init_sample(s);
    // MSS 8.0 changed it to S32 init_sample(HSAMPLE, S32 format) -> 1 on success,
    // 0 on a null handle (the table exports AIL_init_sample_v8@8 from 8.0 on).
    try testing.expectEqual(@as(i32, 1), api_digital.AIL_init_sample_v8(s, 0));
    try testing.expectEqual(@as(i32, 0), api_digital.AIL_init_sample_v8(null, 0));
}

test "AIL_set/sample_buffer_count validates [2,8] and round-trips" {
    const drv = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer drv.deinit();
    const s = try openmiles.Sample.init(drv);
    defer s.deinit();
    // Default after init -> 2 (SDK AIL_init_sample calls set_sample_buffer_count(S,2)).
    try testing.expectEqual(@as(i32, 2), api_v8.AIL_sample_buffer_count(s));
    // Valid count -> stored, setter returns 1.
    try testing.expectEqual(@as(i32, 1), api_v8.AIL_set_sample_buffer_count(s, 4));
    try testing.expectEqual(@as(i32, 4), api_v8.AIL_sample_buffer_count(s));
    // Out-of-range -> rejected (0), count unchanged.
    try testing.expectEqual(@as(i32, 0), api_v8.AIL_set_sample_buffer_count(s, 1));
    try testing.expectEqual(@as(i32, 0), api_v8.AIL_set_sample_buffer_count(s, 9));
    try testing.expectEqual(@as(i32, 4), api_v8.AIL_sample_buffer_count(s));
}

test "AIL_stream_filled_percent is 1.0 for a loaded (preloaded) stream" {
    const drv = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer drv.deinit();
    const pcm: [64]u8 = @splat(0);
    const wav = try openmiles.buildWavFromPcm(testing.allocator, &pcm, 1, 8000, 16);
    defer testing.allocator.free(wav);
    const s = try openmiles.Sample.init(drv);
    defer s.deinit();
    try testing.expectEqual(@as(f32, 0.0), api_v9.AIL_stream_filled_percent(s)); // not loaded yet
    try s.loadFromMemory(wav, false);
    try testing.expectEqual(@as(f32, 1.0), api_v9.AIL_stream_filled_percent(s)); // preloaded
    try testing.expectEqual(@as(f32, 0.0), api_v9.AIL_stream_filled_percent(null));
}

test "v8 AIL_sample_buffer_available follows the ring, not just an active stream" {
    const drv = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer drv.deinit();
    const s = try openmiles.Sample.init(drv);
    defer s.deinit();

    // A sample with no stream behind it has no ring to offer, and a null
    // handle is the SDK's -1 sentinel.
    try testing.expectEqual(@as(i32, 0), api_v8.AIL_sample_buffer_available(s));

    // An active stream is not on its own the answer: mss.h says 1 only when a
    // slot is free to refill, so an active-but-full ring must read 0.
    try s.stream_src.init(16, 1, 22050, null, null);
    s.stream_active = true;
    defer {
        s.stream_src.deinit();
        s.stream_active = false;
    }
    try testing.expectEqual(@as(i32, 1), api_v8.AIL_sample_buffer_available(s));

    const chunk = [_]u8{ 0, 0 }; // 1 frame, 16-bit mono
    for (0..2) |_| {
        const slot = s.streamBufferReady();
        try testing.expect(slot >= 0);
        try testing.expect(s.stream_src.loadBuffer(@intCast(slot), &chunk, chunk.len));
    }
    try testing.expectEqual(@as(i32, 0), api_v8.AIL_sample_buffer_available(s));
}

test "AIL_file_type_named delegates to file_type, special-cases voice suffixes" {
    const allocator = testing.allocator;
    const pcm: [16]u8 = @splat(0);
    const wav = try openmiles.buildWavFromPcm(allocator, &pcm, 1, 8000, 16);
    defer allocator.free(wav);
    // No special suffix -> delegates to AIL_file_type(data) -> PCM_WAV (1).
    try testing.expectEqual(@as(i32, 1), api_v8.AIL_file_type_named(@ptrCast(wav.ptr), "sound.wav", @intCast(wav.len)));
    // All six voice suffixes (case-insensitive) short-circuit, ignoring the data.
    try testing.expectEqual(@as(i32, 17), api_v8.AIL_file_type_named(@ptrCast(wav.ptr), "voice.v12", @intCast(wav.len)));
    try testing.expectEqual(@as(i32, 18), api_v8.AIL_file_type_named(@ptrCast(wav.ptr), "voice.V24", @intCast(wav.len)));
    try testing.expectEqual(@as(i32, 19), api_v8.AIL_file_type_named(@ptrCast(wav.ptr), "voice.v29", @intCast(wav.len)));
    try testing.expectEqual(@as(i32, 21), api_v8.AIL_file_type_named(@ptrCast(wav.ptr), "v.Speex8", @intCast(wav.len)));
    try testing.expectEqual(@as(i32, 22), api_v8.AIL_file_type_named(@ptrCast(wav.ptr), "v.speex16", @intCast(wav.len)));
    try testing.expectEqual(@as(i32, 23), api_v8.AIL_file_type_named(@ptrCast(wav.ptr), "v.SPEEX32", @intCast(wav.len)));
    // .speex16 must not be shadowed by the .speex8/.speex32 checks (distinct suffixes).
    try testing.expectEqual(@as(i32, 22), api_v8.AIL_file_type_named(null, "track.speex16", 0));
    // Null data, no special suffix -> 0 (UNKNOWN).
    try testing.expectEqual(@as(i32, 0), api_v8.AIL_file_type_named(null, "x.bin", 0));
}

test "AIL_sample_loaded_len reports remaining unplayed bytes" {
    const s = try loadedSample(testing.allocator, 16000, 1, 8000); // mono16 -> 8000 frames
    const drv = s.driver;
    defer drv.deinit();
    defer s.deinit();
    // Whole sample loaded, cursor at 0 -> 8000 frames * 2 bytes = 16000.
    try testing.expectEqual(@as(i32, 16000), api_v9.AIL_sample_loaded_len(s));
    // Seek to the middle (byte 8000 -> frame 4000) -> 4000 frames remaining = 8000 bytes.
    api_digital.AIL_set_sample_position(s, 8000);
    try testing.expectEqual(@as(i32, 8000), api_v9.AIL_sample_loaded_len(s));
    // Null -> 0.
    try testing.expectEqual(@as(i32, 0), api_v9.AIL_sample_loaded_len(null));
}

test "AIL_sample_ms_lookup converts ms to a byte position (SDK)" {
    const s = try loadedSample(testing.allocator, 8000, 1, 8000); // 8000 Hz mono16, bpf=2
    const drv = s.driver;
    defer drv.deinit();
    defer s.deinit();
    // datarate = 8000 * 2 = 16000 bytes/sec; 1000 ms -> 16000 bytes.
    var actual: i32 = 0;
    try testing.expectEqual(@as(u32, 16000), api_v9.AIL_sample_ms_lookup(s, 1000, &actual));
    try testing.expectEqual(@as(i32, 1000), actual); // actualms = the input
    // 250 ms -> 4000 bytes.
    try testing.expectEqual(@as(u32, 4000), api_v9.AIL_sample_ms_lookup(s, 250, null));
    // Null sample -> ~0U.
    try testing.expectEqual(~@as(u32, 0), api_v9.AIL_sample_ms_lookup(null, 100, null));
}

test "AIL_sample_ms_lookup keeps full precision past f32 effective rate" {
    // Effective rate 44100 * 44100.5: in f32 the product rounds to a multiple
    // of 256 (about 1.9e9), dropping ~200 Hz; x2 bytes/frame at 1000 ms the
    // old path was hundreds of bytes off. f64 keeps the exact product.
    const s = try loadedSample(testing.allocator, 8000, 1, 44100);
    const drv = s.driver;
    defer drv.deinit();
    defer s.deinit();
    api_v8.AIL_set_sample_playback_rate_factor(s, 44100.5);
    const want: u32 = @intFromFloat(@as(f64, 44100.0) * 44100.5 * 2.0);
    try testing.expectEqual(want, api_v9.AIL_sample_ms_lookup(s, 1000, null));
    // A large finite factor overflowed the old f32 product to Inf; in f64
    // the 0 ms position is exactly 0 and a 1 s position saturates honestly.
    const s2 = try loadedSample(testing.allocator, 8000, 1, 8000);
    const drv2 = s2.driver;
    defer drv2.deinit();
    defer s2.deinit();
    api_v8.AIL_set_sample_playback_rate_factor(s2, 1e35);
    try testing.expectEqual(@as(u32, 0), api_v9.AIL_sample_ms_lookup(s2, 0, null));
    try testing.expectEqual(@as(u32, std.math.maxInt(u32)), api_v9.AIL_sample_ms_lookup(s2, 1000, null));
}

test "AIL_sample_ms_lookup keeps the effective rate in f64" {
    // 8000 * 1.1f32 is 8800.00019... in f64 but rounds to 8800.0 in f32;
    // at 60,000,000 ms the f32 effective rate put the byte position 22
    // bytes short of the engine's own ms-position conversion.
    const s = try loadedSample(testing.allocator, 4, 1, 8000);
    const drv = s.driver;
    defer drv.deinit();
    defer s.deinit();
    api_v8.AIL_set_sample_playback_rate_factor(s, 1.1);
    try testing.expectEqual(@as(u32, 1_056_000_022), api_v9.AIL_sample_ms_lookup(s, 60_000_000, null));
}

test "ms_position uses the effective playback rate (rate*factor) round-trip" {
    const s = try loadedSample(testing.allocator, 32000, 1, 8000); // 16000 mono-16 frames
    const drv = s.driver;
    defer drv.deinit();
    defer s.deinit();

    // Play at 2x native (16000 Hz). 500 ms of output -> 8000 source frames.
    api_digital.AIL_set_sample_playback_rate(s, 16000);
    s.setMsPosition(500);
    const p = s.getMsPosition();
    try testing.expect(@abs(p.current - 500) <= 2); // round-trips at the effective rate
    // total is the playback duration at the effective rate: 16000 frames /
    // 16000 Hz = 1000 ms (a 2-second native sample plays in 1 s at 2x), not
    // the 2000 ms at the native rate.
    try testing.expect(@abs(p.total - 1000) <= 2);
    var cursor: u64 = 0;
    _ = openmiles.ma.ma_sound_get_cursor_in_pcm_frames(&s.sound, &cursor);
    try testing.expect(cursor >= 7990 and cursor <= 8010); // ~8000 source frames
}

test "AIL_set_sample_position rounds to the granularity boundary (SDK)" {
    const s = try loadedSample(testing.allocator, 4096, 2, 44100); // stereo16, bpf=4
    const drv = s.driver;
    defer drv.deinit();
    defer s.deinit();
    // 102 rounds to the nearest 4-byte boundary -> 104 (frame 26), not 100.
    api_digital.AIL_set_sample_position(s, 102);
    try testing.expectEqual(@as(u32, 104), api_digital.AIL_sample_position(s));
    // An aligned offset is unchanged.
    api_digital.AIL_set_sample_position(s, 200);
    try testing.expectEqual(@as(u32, 200), api_digital.AIL_sample_position(s));
}

test "AIL_start_sample rewinds to the beginning (SDK buf[tail].pos = 0)" {
    // SDK AIL_API_start_sample resets position to 0 before playing; resuming
    // from where the sample was is AIL_resume_sample's job.
    const s = try loadedSample(testing.allocator, 4096, 2, 44100);
    const drv = s.driver;
    defer drv.deinit();
    defer s.deinit();

    api_digital.AIL_set_sample_position(s, 200); // seek partway in
    try testing.expectEqual(@as(u32, 200), api_digital.AIL_sample_position(s));
    api_digital.AIL_start_sample(s); // must rewind to 0
    try testing.expectEqual(@as(u32, 0), api_digital.AIL_sample_position(s));
}

test "AIL_sample_granularity returns bytes-per-frame (SDK SS_granularity)" {
    const drv = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer drv.deinit();
    const pcm: [128]u8 align(2) = @splat(0);
    // Stereo 16-bit -> granularity 4 (DIG_F_STEREO_16).
    const wav_st = try openmiles.buildWavFromPcm(testing.allocator, &pcm, 2, 44100, 16);
    defer testing.allocator.free(wav_st);
    const s = try openmiles.Sample.init(drv);
    defer s.deinit();
    try s.loadFromMemory(wav_st, false);
    try testing.expectEqual(@as(u32, 4), api_digital.AIL_sample_granularity(s));
    // Mono 16-bit -> granularity 2.
    const wav_mono = try openmiles.buildWavFromPcm(testing.allocator, &pcm, 1, 8000, 16);
    defer testing.allocator.free(wav_mono);
    const s2 = try openmiles.Sample.init(drv);
    defer s2.deinit();
    try s2.loadFromMemory(wav_mono, false);
    try testing.expectEqual(@as(u32, 2), api_digital.AIL_sample_granularity(s2));
    // Null handle -> 0.
    try testing.expectEqual(@as(u32, 0), api_digital.AIL_sample_granularity(null));
}

test "AIL_set_sample_info channel_mask round-trips via channel_count" {
    // SkipZigTest, not a plain return: pre-v8 reports skipped, not passed.
    if (!@hasField(openmiles.AILSOUNDINFO, "channel_mask")) return error.SkipZigTest; // v8+ field only
    const drv = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer drv.deinit();
    const s = try openmiles.Sample.init(drv);
    defer s.deinit();
    var info: openmiles.AILSOUNDINFO = .{};
    info.channels = 2;
    info.bits = 16;
    info.channel_mask = 0x3; // explicit FL|FR
    try testing.expectEqual(@as(i32, 1), api_v7.AIL_set_sample_info(s, &info)); // SDK: 1 on success
    var mask: u32 = 0;
    _ = api_v8.AIL_sample_channel_count(s, &mask);
    try testing.expectEqual(@as(u32, 0x3), mask);
    // Null sample returns 0 (SDK guard).
    try testing.expectEqual(@as(i32, 0), api_v7.AIL_set_sample_info(null, &info));
}

test "AIL_set_sample_info channel-count selection matches per-version SDK logic" {
    // Verified by disassembling AIL_API_set_sample_info: v8/v9 keep the true
    // channel count for >2 channels (multichannel path); v7 and earlier have
    // none and downgrade anything but exactly 2 to mono.
    const drv = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer drv.deinit();
    const s = try openmiles.Sample.init(drv);
    defer s.deinit();

    var info: openmiles.AILSOUNDINFO = .{};
    info.bits = 16;

    // 1 channel -> mono on every version. Assert the 1 return: a setter
    // that silently refused (0) while leaving stale format would still
    // pass the channel check below if a prior call had set the same count.
    info.channels = 1;
    try testing.expectEqual(@as(i32, 1), api_v7.AIL_set_sample_info(s, &info));
    try testing.expectEqual(@as(u16, 1), s.pcm_format.?.channels);
    try testing.expectEqual(@as(u16, 16), s.pcm_format.?.bits);

    // 2 channels -> stereo on every version.
    info.channels = 2;
    try testing.expectEqual(@as(i32, 1), api_v7.AIL_set_sample_info(s, &info));
    try testing.expectEqual(@as(u16, 2), s.pcm_format.?.channels);
    try testing.expectEqual(@as(u16, 16), s.pcm_format.?.bits);

    // 8-bit preserves the narrower depth (bits == 8 stays 8, else 16);
    // discarding the stored bits here let a hardcoded-16 regression pass
    // every channel check above.
    info.bits = 8;
    try testing.expectEqual(@as(i32, 1), api_v7.AIL_set_sample_info(s, &info));
    try testing.expectEqual(@as(u16, 8), s.pcm_format.?.bits);
    info.bits = 16;

    // 6 channels (5.1): v8+ preserves the count (multichannel); v7 falls back to
    // mono because only exactly-2 is treated as stereo there.
    info.channels = 6;
    try testing.expectEqual(@as(i32, 1), api_v7.AIL_set_sample_info(s, &info));
    if (@hasField(openmiles.AILSOUNDINFO, "channel_mask")) {
        try testing.expectEqual(@as(u16, 6), s.pcm_format.?.channels);
    } else {
        try testing.expectEqual(@as(u16, 1), s.pcm_format.?.channels);
    }
}

test "AIL_sample_playback_rate defaults to 11025 on a fresh, unloaded sample" {
    // SDK AIL_API_init_sample seeds S->original_playback_rate = 11025 and the
    // getter returns it verbatim, so an init'd sample with no file loaded and
    // no app-set rate reports 11025, not the device/mixer rate. Loading a file
    // overwrites it with the native rate.
    const drv = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer drv.deinit();
    const s = try openmiles.Sample.init(drv);
    defer s.deinit();
    try testing.expectEqual(@as(i32, 11025), api_digital.AIL_sample_playback_rate(s));
    // An explicit set still round-trips.
    api_digital.AIL_set_sample_playback_rate(s, 32000);
    try testing.expectEqual(@as(i32, 32000), api_digital.AIL_sample_playback_rate(s));
    // Null guard: SDK returns 0.
    try testing.expectEqual(@as(i32, 0), api_digital.AIL_sample_playback_rate(null));
}

test "AIL_sample_reverb_levels round-trips and zeroes out-params on null" {
    const drv = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer drv.deinit();
    const s = try openmiles.Sample.init(drv);
    defer s.deinit();

    // Fresh default: dry=1.0, wet=0.0 (SDK init).
    var dry: f32 = -1;
    var wet: f32 = -1;
    api_v7.AIL_sample_reverb_levels(s, &dry, &wet);
    try testing.expectEqual(@as(f32, 1.0), dry);
    try testing.expectEqual(@as(f32, 0.0), wet);

    // Round-trip an explicit set.
    api_v7.AIL_set_sample_reverb_levels(s, 0.7, 0.3);
    api_v7.AIL_sample_reverb_levels(s, &dry, &wet);
    try testing.expectEqual(@as(f32, 0.7), dry);
    try testing.expectEqual(@as(f32, 0.3), wet);

    // Null handle: SDK (AIL_API_sample_reverb_levels) writes 0.0 to both
    // out-params instead of leaving them untouched (unlike the volume getters).
    dry = 9;
    wet = 9;
    api_v7.AIL_sample_reverb_levels(null, &dry, &wet);
    try testing.expectEqual(@as(f32, 0.0), dry);
    try testing.expectEqual(@as(f32, 0.0), wet);
}

test "AIL_set_input_state returns 0 for a null handle (SDK guard)" {
    const api_input = @import("api/input.zig");
    // Null handle: no device needed, deterministic. SDK returns 0.
    try testing.expectEqual(@as(i32, 0), api_input.AIL_set_input_state(null, 1));
    try testing.expectEqual(@as(i32, 0), api_input.AIL_set_input_state(null, 0));
}

test "AIL_size_processed_digital_audio counts points from data_len (SDK)" {
    var info: openmiles.AILSOUNDINFO = .{};
    info.format = 1; // WAVE_FORMAT_PCM
    info.bits = 16;
    info.channels = 1;
    info.rate = 8000;
    info.data_len = 1600; // 800 16-bit mono points

    // Same rate/format (mono 16-bit) -> 800 points * 2 bytes + 256 slop = 1856.
    try testing.expectEqual(@as(i32, 1856), api_digital.AIL_size_processed_digital_audio(8000, 1, 1, &info));
    // Upsample 2x -> 1600 points * 2 + 256 = 3456.
    try testing.expectEqual(@as(i32, 3456), api_digital.AIL_size_processed_digital_audio(16000, 1, 1, &info));
    // Stereo 16-bit dest (format 3): point size = 4 -> 800 * 4 + 256 = 3456.
    try testing.expectEqual(@as(i32, 3456), api_digital.AIL_size_processed_digital_audio(8000, 3, 1, &info));

    // IMA ADPCM source: the SDK counts 2 samples per byte (points <<= 1),
    // unlike the 16-bit PCM path that halves the byte count. 400 ADPCM bytes
    // -> 800 mono points; dest mono 16-bit at the same rate -> 800*2 + 256 =
    // 1856 (as the 1600-byte PCM case above).
    var adpcm: openmiles.AILSOUNDINFO = .{};
    adpcm.format = 0x0011; // WAVE_FORMAT_IMA_ADPCM
    adpcm.bits = 4;
    adpcm.channels = 1;
    adpcm.rate = 8000;
    adpcm.data_len = 400;
    try testing.expectEqual(@as(i32, 1856), api_digital.AIL_size_processed_digital_audio(8000, 1, 1, &adpcm));
    // Stereo ADPCM: 800 bytes -> 1600 samples, halved for stereo pairs -> 800
    // points; dest stereo 16-bit (format 3, point size 4) -> 800*4 + 256 = 3456.
    adpcm.channels = 2;
    adpcm.data_len = 800;
    try testing.expectEqual(@as(i32, 3456), api_digital.AIL_size_processed_digital_audio(8000, 3, 1, &adpcm));
}

test "AIL_process_digital_audio mixes PCM sources into the dest buffer" {
    // Two mono 16-bit sources at 8000 Hz; dest mono 16-bit @ 8000 (no resample).
    var a = [_]i16{ 100, 200, 300, 400 };
    var b = [_]i16{ 10, 20, 30, 40 };
    var srcs = [_]openmiles.AILMIXINFO{ .{}, .{} };
    srcs[0].Info = .{ .format = 1, .bits = 16, .channels = 1, .rate = 8000, .data_len = a.len * 2, .data_ptr = @ptrCast(&a) };
    srcs[1].Info = .{ .format = 1, .bits = 16, .channels = 1, .rate = 8000, .data_len = b.len * 2, .data_ptr = @ptrCast(&b) };
    var dest: [4]i16 = .{ 0, 0, 0, 0 };
    const n = api_digital.AIL_process_digital_audio(@ptrCast(&dest), @intCast(dest.len * 2), 8000, 1, 2, @ptrCast(&srcs));
    // 4 mono 16-bit points -> 8 bytes.
    try testing.expectEqual(@as(i32, 8), n);
    // Each dest sample is the (clamped) sum of the two sources.
    try testing.expectEqual(@as(i16, 110), dest[0]);
    try testing.expectEqual(@as(i16, 220), dest[1]);
    try testing.expectEqual(@as(i16, 330), dest[2]);
    try testing.expectEqual(@as(i16, 440), dest[3]);

    // Output is bounded by dest_size: a 2-point dest takes only the first 2.
    var small: [2]i16 = .{ 0, 0 };
    const n2 = api_digital.AIL_process_digital_audio(@ptrCast(&small), 4, 8000, 1, 2, @ptrCast(&srcs));
    try testing.expectEqual(@as(i32, 4), n2);
    try testing.expectEqual(@as(i16, 110), small[0]);
    try testing.expectEqual(@as(i16, 220), small[1]);

    // Guards: null dest / null src / zero sources / zero rate all return 0.
    try testing.expectEqual(@as(i32, 0), api_digital.AIL_process_digital_audio(null, 8, 8000, 1, 2, @ptrCast(&srcs)));
    try testing.expectEqual(@as(i32, 0), api_digital.AIL_process_digital_audio(@ptrCast(&dest), 8, 8000, 1, 0, @ptrCast(&srcs)));
    try testing.expectEqual(@as(i32, 0), api_digital.AIL_process_digital_audio(@ptrCast(&dest), 8, 0, 1, 2, @ptrCast(&srcs)));
    // A dest_size past the load bound is a lying length: refuse, and leave
    // dest untouched (the mix would otherwise write toward gigabytes).
    const huge: i32 = @intCast(openmiles.max_file_load_bytes + 1);
    try testing.expectEqual(@as(i32, 0), api_digital.AIL_process_digital_audio(@ptrCast(&dest), huge, 8000, 1, 2, @ptrCast(&srcs)));
    try testing.expectEqual(@as(i16, 110), dest[0]);
}

test "16-bit caller PCM is read little-endian from an unaligned buffer" {
    // A caller data_ptr is byte data: it may sit at an odd address (unaligned
    // i16) and WAV PCM is little-endian. Casting it to an i16 slice traps on
    // strict-alignment targets (aarch64/riscv64/ARM/thumb) and swaps bytes
    // on a big-endian host. Drive all three entry points with a buffer at
    // offset 1 and byte patterns whose LE reading is unambiguous.
    var storage: [65]u8 = @splat(0);
    // samples 100, -200, 3000 as LE bytes at storage[1..]
    std.mem.writeInt(i16, storage[1..3], 100, .little);
    std.mem.writeInt(i16, storage[3..5], -200, .little);
    std.mem.writeInt(i16, storage[5..7], 3000, .little);
    const odd_ptr: *anyopaque = @ptrCast(&storage[1]);
    // Mixer: unaligned source must mix to the LE values.
    var srcs = [_]openmiles.AILMIXINFO{.{}};
    srcs[0].Info = .{ .format = 1, .bits = 16, .channels = 1, .rate = 8000, .data_len = 6, .data_ptr = odd_ptr };
    var dest: [3]i16 = .{ 0, 0, 0 };
    const n = api_digital.AIL_process_digital_audio(@ptrCast(&dest), 6, 8000, 1, 1, @ptrCast(&srcs));
    try testing.expectEqual(@as(i32, 6), n);
    try testing.expectEqual(@as(i16, 100), dest[0]);
    try testing.expectEqual(@as(i16, -200), dest[1]);
    try testing.expectEqual(@as(i16, 3000), dest[2]);
    // AIL_compress_ADPCM: same unaligned LE source must encode successfully.
    var info: openmiles.AILSOUNDINFO = .{};
    info.data_ptr = odd_ptr;
    info.data_len = 6;
    info.format = 1;
    info.bits = 16;
    info.channels = 1;
    info.rate = 11025;
    var op: *anyopaque = undefined;
    var os: u32 = 0;
    try testing.expect(api_digital.AIL_compress_ADPCM(&info, &op, &os) != 0);
    std.c.free(op);
    // AIL_compress_ASI: same again through the RIB entry point.
    var op2: ?*anyopaque = undefined;
    var os2: u32 = 0;
    const api_rib = @import("api/rib.zig");
    try testing.expect(api_rib.AIL_compress_ASI(&info, null, &op2, &os2, null) != 0);
    std.c.free(op2.?);
}

test "AIL_process_digital_audio reports a 16-bit source it cannot copy" {
    // copyLePcm16Owned failing (its allocation, under a failing allocator)
    // must not read as a successful mix of silence: the mix still returns
    // what its other sources produce (nothing, for this one source), and
    // AIL_last_error names the omitted source.
    const saved = openmiles.global_allocator.*;
    var failing = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    openmiles.global_allocator.* = failing.allocator();
    defer openmiles.global_allocator.* = saved;

    var pcm = [_]i16{ 100, 200, 300, 400 };
    var srcs = [_]openmiles.AILMIXINFO{.{}};
    srcs[0].Info = .{ .format = 1, .bits = 16, .channels = 1, .rate = 8000, .data_len = pcm.len * 2, .data_ptr = @ptrCast(&pcm) };
    var dest: [4]i16 = @splat(0);
    const n = api_digital.AIL_process_digital_audio(@ptrCast(&dest), @intCast(dest.len * 2), 8000, 1, 1, @ptrCast(&srcs));
    try testing.expectEqual(@as(i32, 0), n);
    try testing.expectEqualStrings("AIL_process_digital_audio: cannot copy source 0 (8 bytes)", std.mem.span(api_digital.AIL_last_error()));
}

test "AIL_process_digital_audio frees a decode buffer of a source that runs out mid-mix" {
    // An 8-bit source is promoted to an owned 16-bit buffer the mixer frees.
    // Sources leave the mix partitions the moment they exhaust, before the
    // sweep that frees the buffers runs, so without a free at the drop the
    // buffer leaks once per mix call, on the caller's most repeated path.
    const saved = openmiles.global_allocator.*;
    openmiles.global_allocator.* = testing.allocator;
    defer openmiles.global_allocator.* = saved;

    // Long 16-bit source sets the output length; the short 8-bit one exhausts
    // after 2 points and is dropped from the partition.
    var long_src = [_]i16{ 1, 1, 1, 1, 1, 1, 1, 1 };
    var short_u8 = [_]u8{ 128, 128, 128, 128 };
    var srcs = [_]openmiles.AILMIXINFO{ .{}, .{} };
    srcs[0].Info = .{ .format = 1, .bits = 16, .channels = 1, .rate = 8000, .data_len = long_src.len * 2, .data_ptr = @ptrCast(&long_src) };
    srcs[1].Info = .{ .format = 1, .bits = 8, .channels = 1, .rate = 8000, .data_len = short_u8.len, .data_ptr = @ptrCast(&short_u8) };
    var dest: [8]i16 = .{ 0, 0, 0, 0, 0, 0, 0, 0 };
    // Output runs to the long source's 8 points, so the 4-point 8-bit source
    // is dropped partway through.
    const n = api_digital.AIL_process_digital_audio(@ptrCast(&dest), @intCast(dest.len * 2), 8000, 1, 2, @ptrCast(&srcs));
    try testing.expectEqual(@as(i32, 16), n);
}

test "AIL_process_digital_audio widens 8-bit sources over the prefix it reaches" {
    // An 8-bit source is widened to (v - 128) << 8. Only the samples the mix
    // reaches are converted, so a source longer than the output must still
    // produce the same samples, and a resampled one must pick the same source
    // points the cursor names.
    const ramp = [_]u8{ 128, 129, 130, 200, 0, 255, 128, 128, 140, 150, 160, 170, 180, 190, 200, 210 };
    var srcs = [_]openmiles.AILMIXINFO{.{}};
    srcs[0].Info = .{ .format = 1, .bits = 8, .channels = 1, .rate = 8000, .data_len = ramp.len, .data_ptr = @ptrCast(&ramp) };

    // A dest shorter than the source reaches only the leading points.
    var short_dest: [4]i16 = undefined;
    const short_n = api_digital.AIL_process_digital_audio(@ptrCast(&short_dest), @intCast(short_dest.len * 2), 8000, 1, 1, @ptrCast(&srcs));
    try testing.expectEqual(@as(i32, 8), short_n);
    for (short_dest, 0..) |v, k| {
        try testing.expectEqual(@as(i16, (@as(i16, ramp[k]) - 128) << 8), v);
    }

    // The whole source, when the output reaches all of it.
    var full_dest: [ramp.len]i16 = undefined;
    const full_n = api_digital.AIL_process_digital_audio(@ptrCast(&full_dest), @intCast(full_dest.len * 2), 8000, 1, 1, @ptrCast(&srcs));
    try testing.expectEqual(@as(i32, @as(i32, @intCast(ramp.len * 2))), full_n);
    for (full_dest, 0..) |v, k| {
        try testing.expectEqual(@as(i16, (@as(i16, ramp[k]) - 128) << 8), v);
    }

    // Upsampled 2:1, so output frame j reads source point 2j and the reached
    // prefix runs past half the source.
    var up_srcs = [_]openmiles.AILMIXINFO{.{}};
    up_srcs[0].Info = .{ .format = 1, .bits = 8, .channels = 1, .rate = 16000, .data_len = ramp.len, .data_ptr = @ptrCast(&ramp) };
    var up: [8]i16 = undefined;
    const up_n = api_digital.AIL_process_digital_audio(@ptrCast(&up), @intCast(up.len * 2), 8000, 1, 1, @ptrCast(&up_srcs));
    try testing.expectEqual(@as(i32, 16), up_n);
    for (up, 0..) |v, j| {
        try testing.expectEqual(@as(i16, (@as(i16, ramp[j * 2]) - 128) << 8), v);
    }
}

test "AIL_process_digital_audio copies 16-bit sources only to the reached prefix" {
    // A 16-bit source longer than the output (and a 2:1 variant reaching past
    // half of it) mixes to the same samples as the closed form
    // floor(j*rate/dest_rate) the resample test pins, whether the copy stops
    // at the reached frame or runs to the source end.
    var src: [64]i16 = undefined;
    for (&src, 0..) |*v, k| v.* = @intCast(k * 100);
    var srcs = [_]openmiles.AILMIXINFO{.{}};
    srcs[0].Info = .{ .format = 1, .bits = 16, .channels = 1, .rate = 11025, .data_len = src.len * 2, .data_ptr = @ptrCast(&src) };
    var dest: [32]i16 = undefined;
    const n = api_digital.AIL_process_digital_audio(@ptrCast(&dest), @intCast(dest.len * 2), 8000, 1, 1, @ptrCast(&srcs));
    try testing.expectEqual(@as(i32, 64), n);
    for (dest, 0..) |v, j| {
        const want: i16 = @intCast((j * 11025 / 8000) * 100);
        try testing.expectEqual(want, v);
    }

    var up_srcs = [_]openmiles.AILMIXINFO{.{}};
    up_srcs[0].Info = .{ .format = 1, .bits = 16, .channels = 1, .rate = 16000, .data_len = src.len * 2, .data_ptr = @ptrCast(&src) };
    var up: [8]i16 = undefined;
    const up_n = api_digital.AIL_process_digital_audio(@ptrCast(&up), @intCast(up.len * 2), 8000, 1, 1, @ptrCast(&up_srcs));
    try testing.expectEqual(@as(i32, 16), up_n);
    for (up, 0..) |v, j| {
        try testing.expectEqual(@as(i16, @intCast(j * 2 * 100)), v);
    }
}

test "decodeWavToPcmFrameLimit returns the bounded prefix of the full decode" {
    // The mixer bounds its ADPCM decode to the reached frames; the bounded
    // result must be the exact prefix of the unbounded decode.
    const allocator = testing.allocator;
    var pcm: [600]i16 = undefined;
    for (&pcm, 0..) |*s, i| s.* = if (i % 2 == 0) @as(i16, 12000) else @as(i16, -12000);
    const wav = try openmiles.buildAdpcmWav(allocator, &pcm, pcm.len, 1, 11025);
    defer allocator.free(wav);
    const full = try openmiles.decodeWavToPcm(allocator, wav);
    defer allocator.free(full.samples);
    const wanted: u64 = 37;
    const part = try openmiles.decodeWavToPcmFrameLimit(allocator, wav, wanted);
    defer allocator.free(part.samples);
    try testing.expectEqual(full.channels, part.channels);
    try testing.expectEqual(@as(usize, @intCast(wanted)), part.samples.len / @as(usize, @intCast(part.channels)));
    try testing.expectEqualSlices(i16, part.samples, full.samples[0..part.samples.len]);
}

test "AIL_process_digital_audio resamples at floor(j*src_rate/dest_rate)" {
    // Mono 16-bit ramp source at 11025 Hz into an 8000 Hz mono dest. Output
    // frame j must take source point floor(j*11025/8000), the SDK mixer's
    // nearest-neighbour mapping. Pins the division-free cursor against the
    // closed form; the second source has no data (zero points) and must
    // contribute nothing.
    var src: [64]i16 = undefined;
    for (&src, 0..) |*v, k| v.* = @intCast(k);
    var srcs = [_]openmiles.AILMIXINFO{ .{}, .{} };
    srcs[0].Info = .{ .format = 1, .bits = 16, .channels = 1, .rate = 11025, .data_len = src.len * 2, .data_ptr = @ptrCast(&src) };
    var dest: [32]i16 = undefined;
    const n = api_digital.AIL_process_digital_audio(@ptrCast(&dest), @intCast(dest.len * 2), 8000, 1, 2, @ptrCast(&srcs));
    // 32 mono 16-bit points -> 64 bytes (bounded by dest_size, not the
    // source's 46-point resampled length).
    try testing.expectEqual(@as(i32, 64), n);
    for (dest, 0..) |v, j| {
        const want: i16 = @intCast(j * 11025 / 8000);
        try testing.expectEqual(want, v);
    }
}

test "AIL_size_processed_digital_audio takes the max over multiple sources (SDK)" {
    // Two AILMIXINFO sources; the function sizes for the largest after resampling.
    var srcs = [_]openmiles.AILMIXINFO{ .{}, .{} };
    srcs[0].Info = .{ .format = 1, .bits = 16, .channels = 1, .rate = 8000, .data_len = 1600 }; // 800 pts
    srcs[1].Info = .{ .format = 1, .bits = 16, .channels = 1, .rate = 8000, .data_len = 4000 }; // 2000 pts (max)
    // dest mono 16-bit @ 8000: 2000 * 2 + 256 = 4256.
    try testing.expectEqual(@as(i32, 4256), api_digital.AIL_size_processed_digital_audio(8000, 1, 2, &srcs));
    // Order independent: same result with the larger source first.
    const tmp = srcs[0];
    srcs[0] = srcs[1];
    srcs[1] = tmp;
    try testing.expectEqual(@as(i32, 4256), api_digital.AIL_size_processed_digital_audio(8000, 1, 2, &srcs));
}

test "AIL_size_processed_digital_audio ceilings a downsampled source (points*dest/rate)" {
    // 1 mono 16-bit point (2 bytes) at 48000 Hz into a 44100 Hz mono dest:
    // the mix still emits frame 0 (source position 0 exists), so the size
    // is 1 point * 2 + 256 slop, not 0 points. Truncating points*dest/rate
    // gave 0, under-reporting by a point on every downsample with remainder.
    var info: openmiles.AILSOUNDINFO = .{};
    info.format = 1;
    info.bits = 16;
    info.channels = 1;
    info.rate = 48000;
    info.data_len = 2;
    try testing.expectEqual(@as(i32, 258), api_digital.AIL_size_processed_digital_audio(44100, 1, 1, &info));
    // 3 points at 44100 -> 22050: frames at source 0 and 2 -> 2 points.
    info.rate = 44100;
    info.data_len = 6;
    try testing.expectEqual(@as(i32, 260), api_digital.AIL_size_processed_digital_audio(22050, 1, 1, &info));
    // The mixer agrees: a 1-point 48000 Hz source into a 44100 Hz dest
    // writes its single frame instead of sizing to zero points.
    var one = [_]i16{12345};
    var srcs = [_]openmiles.AILMIXINFO{.{}};
    srcs[0].Info = .{ .format = 1, .bits = 16, .channels = 1, .rate = 48000, .data_len = 2, .data_ptr = @ptrCast(&one) };
    var dest: [4]i16 = .{ 0, 0, 0, 0 };
    const n = api_digital.AIL_process_digital_audio(@ptrCast(&dest), 8, 44100, 1, 1, @ptrCast(&srcs));
    try testing.expectEqual(@as(i32, 2), n);
    try testing.expectEqual(@as(i16, 12345), dest[0]);
}

test "AIL_process_digital_audio 8-bit dest forms write floor-shifted codes" {
    // Stereo 8-bit dest (format 2): per frame L then R, each
    // divFloor(v,256)+128 (silence 0 -> 128, -32768 -> 0, 32767 -> 255).
    var stereo_src = [_]i16{ 0, 32767, -32768, 256 };
    var srcs = [_]openmiles.AILMIXINFO{.{}};
    srcs[0].Info = .{ .format = 1, .bits = 16, .channels = 2, .rate = 8000, .data_len = stereo_src.len * 2, .data_ptr = @ptrCast(&stereo_src) };
    var dest8: [4]u8 = .{ 9, 9, 9, 9 };
    const n8 = api_digital.AIL_process_digital_audio(@ptrCast(&dest8), @intCast(dest8.len), 8000, 2, 1, @ptrCast(&srcs));
    try testing.expectEqual(@as(i32, 4), n8);
    try testing.expectEqual([_]u8{ 128, 255, 0, 129 }, dest8);
    // Mono 8-bit dest (format 0): the averaged frame floor-shifted the same.
    var mono_src = [_]i16{ 512, -512 };
    var msrcs = [_]openmiles.AILMIXINFO{.{}};
    msrcs[0].Info = .{ .format = 1, .bits = 16, .channels = 1, .rate = 8000, .data_len = mono_src.len * 2, .data_ptr = @ptrCast(&mono_src) };
    var mdest8: [2]u8 = .{ 9, 9 };
    const mn8 = api_digital.AIL_process_digital_audio(@ptrCast(&mdest8), @intCast(mdest8.len), 8000, 0, 1, @ptrCast(&msrcs));
    try testing.expectEqual(@as(i32, 2), mn8);
    try testing.expectEqual([_]u8{ 130, 126 }, mdest8);
}

test "AIL_process_digital_audio mono downmix floors odd negative sums" {
    // (32767 + -32768) / 2 is -0.5: floor gives -1, truncation toward
    // zero gives 0. 16-bit mono dest (format 1) must floor.
    var stereo_src = [_]i16{ 32767, -32768, -1, 0 };
    var srcs = [_]openmiles.AILMIXINFO{.{}};
    srcs[0].Info = .{ .format = 1, .bits = 16, .channels = 2, .rate = 8000, .data_len = stereo_src.len * 2, .data_ptr = @ptrCast(&stereo_src) };
    var dest: [2]i16 = .{ 9, 9 };
    const n = api_digital.AIL_process_digital_audio(@ptrCast(&dest), @intCast(dest.len * 2), 8000, 1, 1, @ptrCast(&srcs));
    try testing.expectEqual(@as(i32, 4), n);
    try testing.expectEqual([_]i16{ -1, -1 }, dest);
}

test "Redbook init deinit and default state" {
    const allocator = testing.allocator;
    const rb = try openmiles.Redbook.init(allocator);
    defer rb.deinit();

    try testing.expectEqual(openmiles.RedbookStatus.stopped, rb.status);
    try testing.expectEqual(@as(u32, 0), rb.current_track);
    try testing.expectEqual(@as(u32, 127), rb.volume);
}

test "Redbook play sets playing state" {
    // Virtual clock: elapsed is exact, so position is pinned to the offset
    // plus elapsed (a >=1 check passes even if play drops the offset, as
    // long as a millisecond happens to elapse, and fails spuriously if none
    // does on a fast machine).
    openmiles.useVirtualClock(0);
    defer openmiles.useRealClock();
    const allocator = testing.allocator;
    const rb = try openmiles.Redbook.init(allocator);
    defer rb.deinit();

    rb.play(1, 5);
    try testing.expectEqual(openmiles.RedbookStatus.playing, rb.status);
    // AIL_redbook_play takes ms offsets, not a track number: the track stays 0
    // (the emulated drive has none) and the position starts at the offset.
    try testing.expectEqual(@as(u32, 0), rb.current_track);
    try testing.expectEqual(@as(u32, 5), rb.track_end);
    try testing.expectEqual(@as(u32, 1), rb.getPosition());
    openmiles.clock.advance(3 * std.time.ns_per_ms);
    try testing.expectEqual(@as(u32, 4), rb.getPosition());
    // Pause freezes the position; resume continues from it, not the offset.
    rb.pause();
    openmiles.clock.advance(100 * std.time.ns_per_ms);
    try testing.expectEqual(@as(u32, 4), rb.getPosition());
    rb.resumePlayback();
    try testing.expectEqual(@as(u32, 4), rb.getPosition());
    openmiles.clock.advance(2 * std.time.ns_per_ms);
    try testing.expectEqual(@as(u32, 6), rb.getPosition());
}

test "Redbook stop resets state" {
    const allocator = testing.allocator;
    const rb = try openmiles.Redbook.init(allocator);
    defer rb.deinit();

    rb.play(3, 10);
    rb.stop();
    try testing.expectEqual(openmiles.RedbookStatus.stopped, rb.status);
    try testing.expectEqual(@as(u32, 0), rb.current_track);
    try testing.expectEqual(@as(u32, 0), rb.getPosition());
}

test "Redbook double play with same range does not rewind (retry safety)" {
    // A retried AIL_redbook_play with the range already playing is the
    // same logical operation: the position must keep advancing from the
    // first start, not snap back to the offset a second time.
    openmiles.useVirtualClock(0);
    defer openmiles.useRealClock();
    const allocator = testing.allocator;
    const rb = try openmiles.Redbook.init(allocator);
    defer rb.deinit();

    rb.play(1_000, 5_000);
    openmiles.clock.advance(500 * std.time.ns_per_ms);
    try testing.expectEqual(@as(u32, 1_500), rb.getPosition());
    rb.play(1_000, 5_000);
    try testing.expectEqual(@as(u32, 1_500), rb.getPosition());
    openmiles.clock.advance(100 * std.time.ns_per_ms);
    try testing.expectEqual(@as(u32, 1_600), rb.getPosition());
    // A different range is a new play and does restart.
    rb.play(2_000, 5_000);
    try testing.expectEqual(@as(u32, 2_000), rb.getPosition());
}

test "Redbook pause and resume lifecycle" {
    const allocator = testing.allocator;
    const rb = try openmiles.Redbook.init(allocator);
    defer rb.deinit();

    rb.pause();
    try testing.expectEqual(openmiles.RedbookStatus.stopped, rb.status);

    rb.play(1, 5);
    rb.pause();
    try testing.expectEqual(openmiles.RedbookStatus.paused, rb.status);

    rb.resumePlayback();
    try testing.expectEqual(openmiles.RedbookStatus.playing, rb.status);

    rb.resumePlayback();
    try testing.expectEqual(openmiles.RedbookStatus.playing, rb.status);
}

test "Redbook getPosition returns 0 when stopped" {
    const allocator = testing.allocator;
    const rb = try openmiles.Redbook.init(allocator);
    defer rb.deinit();

    try testing.expectEqual(@as(u32, 0), rb.getPosition());
}

test "Redbook getPosition advances during playback" {
    // Virtual clock: the offset is exact. A positive poll after a sleep passed
    // a position stuck at the start offset and could stall on a loaded machine.
    const allocator = testing.allocator;
    openmiles.useVirtualClock(100 * std.time.ns_per_ms);
    defer openmiles.useRealClock();
    const rb = try openmiles.Redbook.init(allocator);
    defer rb.deinit();

    // Position counts from the offset AIL_redbook_play was given.
    rb.play(30_000, 5);
    try testing.expectEqual(@as(u32, 30_000), rb.getPosition());
    openmiles.clock.advance(250 * std.time.ns_per_ms);
    try testing.expectEqual(@as(u32, 30_250), rb.getPosition());
    openmiles.clock.advance(1 * std.time.ns_per_ms);
    try testing.expectEqual(@as(u32, 30_251), rb.getPosition());
}

test "Redbook paused position is stable and resume continues from it" {
    const allocator = testing.allocator;
    openmiles.useVirtualClock(0);
    defer openmiles.useRealClock();
    const rb = try openmiles.Redbook.init(allocator);
    defer rb.deinit();

    rb.play(1_000, 5);
    openmiles.clock.advance(500 * std.time.ns_per_ms);
    rb.pause();
    try testing.expectEqual(openmiles.RedbookStatus.paused, rb.status);
    try testing.expectEqual(@as(u32, 1_500), rb.getPosition());
    // Time passes while paused: the frozen position does not move.
    openmiles.clock.advance(50 * std.time.ns_per_ms);
    try testing.expectEqual(@as(u32, 1_500), rb.getPosition());
    // Resume continues from the frozen position, not from the pause wall.
    rb.resumePlayback();
    try testing.expectEqual(openmiles.RedbookStatus.playing, rb.status);
    try testing.expectEqual(@as(u32, 1_500), rb.getPosition());
    openmiles.clock.advance(100 * std.time.ns_per_ms);
    try testing.expectEqual(@as(u32, 1_600), rb.getPosition());
    // Pause before playing and resume while playing are no-ops.
    rb.stop();
    rb.pause();
    try testing.expectEqual(openmiles.RedbookStatus.stopped, rb.status);
    try testing.expectEqual(@as(u32, 0), rb.getPosition());
    rb.play(0, 5);
    rb.resumePlayback();
    try testing.expectEqual(openmiles.RedbookStatus.playing, rb.status);
}

test "buildAdpcmWav mono produces valid RIFF header" {
    const allocator = testing.allocator;
    const pcm = [_]i16{ 0, 100, -100, 200, -200, 300, -300, 400 };
    const wav = try openmiles.buildAdpcmWav(allocator, &pcm, pcm.len, 1, 22050);
    defer allocator.free(wav);

    try testing.expectEqualStrings("RIFF", wav[0..4]);
    try testing.expectEqualStrings("WAVE", wav[8..12]);
    try testing.expectEqualStrings("fmt ", wav[12..16]);

    const format_tag = std.mem.readInt(u16, wav[20..22], .little);
    try testing.expectEqual(@as(u16, 0x0011), format_tag);

    const channels = std.mem.readInt(u16, wav[22..24], .little);
    try testing.expectEqual(@as(u16, 1), channels);

    const rate = std.mem.readInt(u32, wav[24..28], .little);
    try testing.expectEqual(@as(u32, 22050), rate);
}

test "buildAdpcmWav stereo produces valid RIFF header" {
    const allocator = testing.allocator;
    const pcm = [_]i16{ 0, 0, 100, -100, 200, -200, 300, -300 };
    const wav = try openmiles.buildAdpcmWav(allocator, &pcm, pcm.len / 2, 2, 44100);
    defer allocator.free(wav);

    try testing.expectEqualStrings("RIFF", wav[0..4]);
    try testing.expectEqualStrings("WAVE", wav[8..12]);

    const format_tag = std.mem.readInt(u16, wav[20..22], .little);
    try testing.expectEqual(@as(u16, 0x0011), format_tag);

    const channels = std.mem.readInt(u16, wav[22..24], .little);
    try testing.expectEqual(@as(u16, 2), channels);
}

test "buildAdpcmWav zero channels returns error" {
    const allocator = testing.allocator;
    const pcm = [_]i16{0};
    try testing.expectError(error.InvalidParam, openmiles.buildAdpcmWav(allocator, &pcm, 1, 0, 22050));
}

test "buildAdpcmWav contains fact and data chunks" {
    const allocator = testing.allocator;
    const pcm = [_]i16{ 0, 100, -100, 200 };
    const wav = try openmiles.buildAdpcmWav(allocator, &pcm, pcm.len, 1, 22050);
    defer allocator.free(wav);

    var found_fact = false;
    var found_data = false;
    var i: usize = 12;
    while (i + 8 <= wav.len) {
        const chunk_id = wav[i .. i + 4];
        const chunk_size = std.mem.readInt(u32, wav[i + 4 ..][0..4], .little);
        if (std.mem.eql(u8, chunk_id, "fact")) found_fact = true;
        if (std.mem.eql(u8, chunk_id, "data")) found_data = true;
        i += 8 + chunk_size;
    }
    try testing.expect(found_fact);
    try testing.expect(found_data);
}

test "Timer init deinit and default properties" {
    const allocator = testing.allocator;
    const timer = try openmiles.Timer.init(allocator, noopTimerCb);

    try testing.expectEqual(@as(u32, 10000), timer.getPeriodUs());
    try testing.expectEqual(@as(u32, 0), timer.getUserData());
    try testing.expect(!timer.is_running);

    timer.deinit();
}

test "Timer setPeriodUs clamps zero and oversized periods" {
    // The run loop sleeps in period-sized slices: a 0 period would spin the
    // callback at full speed, and a period past u32 would truncate. Both
    // clamps are documented on setPeriodUs/min_period_us (the
    // frequency-conversion test reaches only the floor, through the API).
    const allocator = testing.allocator;
    const timer = try openmiles.Timer.init(allocator, noopTimerCb);
    defer timer.deinit();

    timer.setPeriodUs(0);
    try testing.expectEqual(openmiles.Timer.min_period_us, timer.getPeriodUs());
    try testing.expectEqual(@as(u32, 1), timer.getPeriodUs());
    timer.setPeriodUs(1);
    try testing.expectEqual(@as(u32, 1), timer.getPeriodUs());
    timer.setPeriodUs(std.math.maxInt(u32));
    try testing.expectEqual(std.math.maxInt(u32), timer.getPeriodUs());
    timer.setPeriodUs(@as(u64, std.math.maxInt(u32)) + 1);
    try testing.expectEqual(std.math.maxInt(u32), timer.getPeriodUs());
    timer.setPeriodUs(std.math.maxInt(u64));
    try testing.expectEqual(std.math.maxInt(u32), timer.getPeriodUs());
    // tick() is inert on the real clock even for a running timer: without
    // the virtual-clock guard a stepped timer would double-fire.
    timer.start();
    defer timer.stop();
    const before = timer.getPeriodUs();
    timer.tick();
    try testing.expectEqual(before, timer.getPeriodUs());
}

test "Timer setPeriodUs and setUserData" {
    const allocator = testing.allocator;
    const timer = try openmiles.Timer.init(allocator, noopTimerCb);
    defer timer.deinit();

    timer.setPeriodUs(5000);
    try testing.expectEqual(@as(u32, 5000), timer.getPeriodUs());

    timer.setUserData(42);
    try testing.expectEqual(@as(u32, 42), timer.getUserData());
}

test "AIL_set_timer_frequency/period/divisor convert to the right period (SDK)" {
    const timer = try openmiles.Timer.init(testing.allocator, noopTimerCb);
    defer timer.deinit();

    // frequency: rounded to the nearest microsecond, not truncated:
    // 1000000/60 = 16666.67 us, so 60 Hz is 16667 us (truncation to 16666
    // made the effective rate 60.00024 Hz, fast on every period).
    api_timer.AIL_set_timer_frequency(timer, 1000); // 1000 Hz -> 1000 us
    try testing.expectEqual(@as(u32, 1000), timer.getPeriodUs());
    api_timer.AIL_set_timer_frequency(timer, 60); // 60 Hz -> 16666.67 us -> 16667 us
    try testing.expectEqual(@as(u32, 16667), timer.getPeriodUs());

    // period: microseconds verbatim.
    api_timer.AIL_set_timer_period(timer, 4000);
    try testing.expectEqual(@as(u32, 4000), timer.getPeriodUs());

    // divisor: legacy 8254 PIT, period = divisor / 1193180 s, rounded to
    // nearest us. 1193 ticks = 999.83 us -> 1000 us (truncation gave 999).
    api_timer.AIL_set_timer_divisor(timer, 1193);
    try testing.expectEqual(@as(u32, (1193 * 1_000_000 + 1_193_180 / 2) / 1_193_180), timer.getPeriodUs());
    // Divisor 0 means 65536 (full PIT reload) = 54925.75 us -> 54926 us.
    api_timer.AIL_set_timer_divisor(timer, 0);
    try testing.expectEqual(@as(u32, (65536 * 1_000_000 + 1_193_180 / 2) / 1_193_180), timer.getPeriodUs());
    // Divisor 1 is 0.838 us: rounds to 1 us, the same floor truncation hit
    // only via the clamp after computing 0.
    api_timer.AIL_set_timer_divisor(timer, 1);
    try testing.expectEqual(@as(u32, 1), timer.getPeriodUs());

    // A rate above 1 MHz (and a zero period) truncate to a 0 us period, which
    // would leave the run loop with an empty sleep slice; the floor keeps the
    // loop sleeping instead of spinning the callback at full speed.
    api_timer.AIL_set_timer_frequency(timer, 2_000_000);
    try testing.expectEqual(openmiles.Timer.min_period_us, timer.getPeriodUs());
    api_timer.AIL_set_timer_period(timer, 0);
    try testing.expectEqual(openmiles.Timer.min_period_us, timer.getPeriodUs());

    // Null timer: all are no-ops (no crash).
    api_timer.AIL_set_timer_frequency(null, 100);
    api_timer.AIL_set_timer_period(null, 100);
    api_timer.AIL_set_timer_divisor(null, 100);
}

test "Timer start and stop lifecycle" {
    var called = std.atomic.Value(u32).init(0);
    const State = struct {
        var flag: *std.atomic.Value(u32) = undefined;
    };
    State.flag = &called;
    const cb = struct {
        fn f(_: u32) callconv(.winapi) void {
            _ = State.flag.fetchAdd(1, .monotonic);
        }
    }.f;
    const allocator = testing.allocator;
    const timer = try openmiles.Timer.init(allocator, cb);
    defer timer.deinit();

    timer.setPeriodUs(1000);
    timer.start();
    try testing.expect(timer.is_running);

    // The callback runs on its own thread; poll for the first fire (generous
    // window, same pattern as the self-stopping timer test) instead of trusting
    // a fixed sleep on a possibly loaded machine.
    var waited: u32 = 0;
    while (called.load(.monotonic) == 0 and waited < 5000) : (waited += 10) {
        pollSleep();
    }
    timer.stop();
    try testing.expect(!timer.is_running);

    try testing.expect(called.load(.monotonic) > 0);
}

test "Timer double start is idempotent" {
    const allocator = testing.allocator;
    const timer = try openmiles.Timer.init(allocator, noopTimerCb);
    defer timer.deinit();

    timer.start();
    timer.start();
    try testing.expect(timer.is_running);
    timer.stop();
    try testing.expect(!timer.is_running);
}

test "Timer double stop is safe" {
    // The risk a second stop carries is not the flag it leaves behind but the
    // state it leaves the loop in, so the timer is started again afterwards:
    // a stop that tore down the thread while the first was still joining it
    // leaves a timer that reports stopped and never runs again.
    var called = std.atomic.Value(u32).init(0);
    const State = struct {
        var flag: *std.atomic.Value(u32) = undefined;
    };
    State.flag = &called;
    const cb = struct {
        fn f(_: u32) callconv(.winapi) void {
            _ = State.flag.fetchAdd(1, .monotonic);
        }
    }.f;
    const allocator = testing.allocator;
    const timer = try openmiles.Timer.init(allocator, cb);
    defer timer.deinit();

    timer.stop();
    timer.stop();
    try testing.expect(!timer.is_running);

    timer.setPeriodUs(1000);
    timer.start();
    try testing.expect(timer.is_running);
    var waited: u32 = 0;
    while (called.load(.monotonic) == 0 and waited < 5000) : (waited += 10) {
        pollSleep();
    }
    timer.stop();
    try testing.expect(!timer.is_running);
    try testing.expect(called.load(.monotonic) > 0);
}

test "Timer concurrent start/stop never runs overlapping loops" {
    // Detector for the double-spawn race: two threads passing the is_running
    // check together spawned two run loops that fire the callback concurrently
    // (plus a leaked thread handle). One loop never overlaps itself, so any
    // nonzero entry count is a proven race.
    const CB = struct {
        var active: std.atomic.Value(u32) = .init(0);
        var overlapped: std.atomic.Value(bool) = .init(false);
        var fired: std.atomic.Value(u32) = .init(0);
        fn cb(_: u32) callconv(.winapi) void {
            _ = fired.fetchAdd(1, .monotonic);
            if (active.fetchAdd(1, .acq_rel) != 0) overlapped.store(true, .release);
            var spins: u32 = 0;
            while (spins < 200) : (spins += 1) std.atomic.spinLoopHint();
            _ = active.fetchSub(1, .acq_rel);
        }
        fn worker(t: *openmiles.Timer) void {
            for (0..200) |_| {
                t.start();
                t.stop();
            }
        }
    };
    const timer = try openmiles.Timer.init(openmiles.global_allocator.*, CB.cb);
    defer timer.deinit();
    // 1ms period. A start/stop pair can legitimately fire zero times: the
    // run loop checks is_running before its first callback, so a stop()
    // that lands first joins a loop that exits unfired. Under load every
    // pair can lose that race, so fired > 0 after the churn asserts a
    // scheduling outcome, not the no-overlap property. Prove a loop fired
    // deterministically instead: start once, poll to a bound for the
    // first fire, then stop. Zero fires there means start never spawned a
    // loop (the overlap assert alone would pass vacuously then).
    timer.setPeriodUs(1000);
    timer.start();
    var waited: u32 = 0;
    while (CB.fired.load(.monotonic) == 0 and waited < 5000) : (waited += 10) {
        pollSleep();
    }
    try testing.expect(CB.fired.load(.monotonic) > 0);
    timer.stop();

    var handles: [4]std.Thread = undefined;
    for (&handles) |*h| h.* = try std.Thread.spawn(.{}, CB.worker, .{timer});
    for (handles) |h| h.join();

    try testing.expect(!CB.overlapped.load(.acquire));
    try testing.expect(!timer.is_running);
}

test "Timer restart while a self-stopped callback is still running keeps one loop" {
    // A self-stop from inside the callback cannot join its own thread, so the
    // run loop is still alive (and its handle still owned by the Timer) when the
    // callback returns. Starting again at that moment used to spawn a second
    // loop over the old handle: both fired the callback concurrently, the old
    // handle was never joined, and deinit() freed the struct under the old loop.
    const CB = struct {
        var timer: *openmiles.Timer = undefined;
        var active: std.atomic.Value(u32) = .init(0);
        var overlapped: std.atomic.Value(bool) = .init(false);
        var restart_issued: std.atomic.Value(bool) = .init(false);
        var once: std.atomic.Value(bool) = .init(false);
        var fired: std.atomic.Value(u32) = .init(0);

        fn cb(_: u32) callconv(.winapi) void {
            if (active.fetchAdd(1, .acq_rel) != 0) overlapped.store(true, .release);
            _ = fired.fetchAdd(1, .monotonic);
            // First fire: stop from inside the callback, then block until the
            // other thread has asked for a restart. The restart is issued
            // before it calls start(), so the callback is still running when
            // start() runs: exactly the window the fix covers.
            if (!once.swap(true, .acq_rel)) {
                timer.stop();
                while (!restart_issued.load(.acquire)) std.atomic.spinLoopHint();
            }
            _ = active.fetchSub(1, .acq_rel);
        }

        fn restarter() void {
            // Wait for the self-stop to land, not just the first fire: `fired`
            // is bumped before the callback reaches stop(), so a restart on
            // that alone can beat the stop. start() would then see the timer
            // running, return without respawning, and the callback's stop()
            // would clear is_running for good: the "timer is still running"
            // assertion below reads false though the library did as asked.
            // is_running cleared with `fired` set is the window under test:
            // the callback has self-stopped and not yet returned.
            while (fired.load(.monotonic) == 0 or @atomicLoad(bool, &timer.is_running, .acquire)) std.atomic.spinLoopHint();
            restart_issued.store(true, .release);
            timer.start();
        }
    };
    const timer = try openmiles.Timer.init(openmiles.global_allocator.*, CB.cb);
    defer timer.deinit();
    CB.timer = timer;
    timer.setPeriodUs(200);

    const helper = try std.Thread.spawn(.{}, CB.restarter, .{});
    timer.start();
    helper.join();

    try testing.expect(!CB.overlapped.load(.acquire));
    try testing.expect(timer.is_running);
    // The single surviving loop still ticks after the handover.
    const before = CB.fired.load(.monotonic);
    var waited: u32 = 0;
    while (CB.fired.load(.monotonic) == before and waited < 5000) : (waited += 10) {
        pollSleep();
    }
    try testing.expect(CB.fired.load(.monotonic) > before);
}

test "Timer restart from inside its own callback resumes the same loop" {
    // start() from the callback cannot join its own thread, so it must resume
    // the existing loop, not spawn a second. Without the retire branch it
    // spawned a second loop or blocked on state_mutex forever; either way the
    // single surviving loop is the one the callback returns into.
    const CB = struct {
        var timer: *openmiles.Timer = undefined;
        var fires: std.atomic.Value(u32) = .init(0);
        var active: std.atomic.Value(u32) = .init(0);
        var overlapped: std.atomic.Value(bool) = .init(false);

        fn cb(_: u32) callconv(.winapi) void {
            if (active.fetchAdd(1, .acq_rel) != 0) overlapped.store(true, .release);
            const n = fires.fetchAdd(1, .monotonic);
            // First fire: stop and start again from the callback itself.
            if (n == 0) {
                timer.stop();
                timer.start();
            }
            _ = active.fetchSub(1, .acq_rel);
        }
    };
    const timer = try openmiles.Timer.init(openmiles.global_allocator.*, CB.cb);
    defer timer.deinit();
    CB.timer = timer;
    timer.setPeriodUs(200);
    timer.start();

    const before = CB.fires.load(.monotonic);
    var waited: u32 = 0;
    while (CB.fires.load(.monotonic) < before + 3 and waited < 5000) : (waited += 10) {
        pollSleep();
    }
    try testing.expect(CB.fires.load(.monotonic) >= before + 3);
    try testing.expect(!CB.overlapped.load(.acquire));
}

test "virtual clock replays a timer run from its step sequence" {
    // The point of the virtual clock: the callback sequence and the timestamps
    // it sees come from the steps taken, not from how fast the host is. The
    // same steps replay to the same trace, and no wall time is spent.
    const Recorder = struct {
        var stamps: [8]i64 = undefined;
        var count: u32 = 0;
        fn cb(_: u32) callconv(.winapi) void {
            if (count < stamps.len) {
                stamps[count] = openmiles.nowNs();
                count += 1;
            }
        }
        fn reset() void {
            count = 0;
        }
    };
    const periods = [_]u32{ 1000, 1000, 2500, 1000, 1000, 1000, 1000, 1000 };
    var first: [8]i64 = undefined;
    var second: [8]i64 = undefined;

    for (0..2) |replay| {
        openmiles.useVirtualClock(0);
        defer openmiles.useRealClock();
        Recorder.reset();

        const timer = try openmiles.Timer.init(testing.allocator, Recorder.cb);
        defer timer.deinit();

        // Counters are re-based on the virtual epoch, not on process start.
        try testing.expectEqual(@as(u32, 0), openmiles.getMsCount());

        timer.start();
        // No thread under a virtual clock: the steps below are the whole run.
        try testing.expectEqual(@as(?std.Thread, null), timer.thread);
        for (periods) |us| {
            timer.setPeriodUs(us);
            timer.tick();
        }
        timer.stop();
        try testing.expectEqual(@as(u32, periods.len), Recorder.count);
        @memcpy(if (replay == 0) &first else &second, &Recorder.stamps);
    }

    // Each stamp is the sum of the periods before it, exactly.
    var expected: i64 = 0;
    for (periods, 0..) |us, i| {
        try testing.expectEqual(expected, first[i]);
        expected += @as(i64, us) * std.time.ns_per_us;
    }
    try testing.expectEqualSlices(i64, &first, &second);
}

test "tickAllTimers steps every registered timer and is inert on the real clock" {
    // A simulation that starts the whole timer set has no thread to wait on,
    // so tickAllTimers is the only way its callbacks fire.
    const Recorder = struct {
        var fired: u32 = 0;
        var stamps: [4]i64 = undefined;
        fn cb(_: u32) callconv(.winapi) void {
            if (fired < stamps.len) stamps[fired] = openmiles.nowNs();
            fired += 1;
        }
    };

    openmiles.useVirtualClock(0);
    defer openmiles.useRealClock();
    Recorder.fired = 0;

    const fast = try openmiles.Timer.init(testing.allocator, Recorder.cb);
    defer fast.deinit();
    const slow = try openmiles.Timer.init(testing.allocator, Recorder.cb);
    defer slow.deinit();
    fast.setPeriodUs(1000);
    slow.setPeriodUs(4000);

    openmiles.startAllTimers();
    try testing.expectEqual(@as(?std.Thread, null), fast.thread);
    try testing.expectEqual(@as(i64, 0), openmiles.nowNs());

    // Registered after the start, so it is running-free: a step must not fire
    // a timer nobody started.
    const idle = try openmiles.Timer.init(testing.allocator, Recorder.cb);
    defer idle.deinit();
    idle.setPeriodUs(1000);

    // Deltas, not absolutes: an earlier test that left a timer registered
    // would be stepped by the same call, and this test pins the periods it
    // started itself rather than the whole registry's total.
    const t0 = openmiles.nowNs();
    openmiles.tickAllTimers();
    // Two running timers fired once each, and time moved by the sum of their
    // periods, not by the wall time the step took.
    try testing.expectEqual(@as(u32, 2), Recorder.fired);
    try testing.expectEqual(@as(i64, 5_000_000), openmiles.nowNs() - t0);
    // Each callback sees the time as it stood at its own step, in registration
    // order: the first reads 0, the second the period the first advanced. The
    // whole step is the sum of the two periods, with no wall time in it.
    try testing.expectEqualSlices(i64, &.{ t0, t0 + 1_000_000 }, Recorder.stamps[0..2]);

    const t1 = openmiles.nowNs();
    openmiles.tickAllTimers();
    try testing.expectEqual(@as(u32, 4), Recorder.fired);
    try testing.expectEqual(@as(i64, 5_000_000), openmiles.nowNs() - t1);

    const t2 = openmiles.nowNs();
    openmiles.stopAllTimers();
    openmiles.tickAllTimers();
    try testing.expectEqual(@as(u32, 4), Recorder.fired);
    try testing.expectEqual(@as(i64, 0), openmiles.nowNs() - t2);

    // On the real clock there is no step to take: the run loops own the periods
    // and a step would double-fire them.
    openmiles.useRealClock();
    const before = openmiles.nowNs();
    openmiles.tickAllTimers();
    try testing.expectEqual(@as(u32, 4), Recorder.fired);
    try testing.expect(openmiles.nowNs() >= before);
}

test "virtual clock sleep advances time instead of blocking" {
    openmiles.useVirtualClock(1_000_000);
    defer openmiles.useRealClock();
    try testing.expectEqual(@as(i64, 1_000_000), openmiles.nowNs());

    // AIL_delay(250) would block a quarter second on the real clock.
    @import("api/digital.zig").AIL_delay(250);
    try testing.expectEqual(@as(i64, 1_000_000 + 250 * std.time.ns_per_ms), openmiles.nowNs());
    try testing.expectEqual(@as(u32, 250), openmiles.getMsCount());

    api_v9.AIL_sleep(50);
    try testing.expectEqual(@as(u32, 300), openmiles.getMsCount());
    try testing.expectEqual(@as(u32, 300_000), openmiles.getUsCount());
}

test "real clock restored after a virtual-clock run" {
    openmiles.useVirtualClock(0);
    openmiles.clock.advance(std.time.ns_per_s);
    openmiles.useRealClock();
    // Off the virtual epoch and back on a monotonic one that is not zero.
    const real_now = openmiles.nowNs();
    try testing.expect(real_now > std.time.ns_per_s);
    try testing.expect(openmiles.getMsCount() < 60_000);
}

test "elapsed counters re-base exactly on a second virtual install" {
    // The startup base is a seqlock pair of 32-bit halves: a torn read across
    // a rebase would read a base near the torn mix and report a wildly wrong
    // elapsed. Installing twice pins that the stored base is whole each time.
    openmiles.useVirtualClock(1_000_000);
    defer openmiles.useRealClock();
    try testing.expectEqual(@as(u64, 0), openmiles.getMsCount64());
    openmiles.clock.advance(2 * std.time.ns_per_ms);
    try testing.expectEqual(@as(u64, 2), openmiles.getMsCount64());
    try testing.expectEqual(@as(u64, 2000), openmiles.getUsCount64());

    openmiles.useVirtualClock(5_000_000);
    try testing.expectEqual(@as(u64, 0), openmiles.getMsCount64());
    openmiles.clock.advance(3 * std.time.ns_per_ms);
    try testing.expectEqual(@as(u64, 3), openmiles.getMsCount64());
    try testing.expectEqual(@as(u32, 3000), openmiles.getUsCount());
}

test "simulation seed replays invented names, and production entropy does not" {
    // The seed is the second half of a replayable run: the virtual clock fixes
    // the time, this fixes the one name the run invents (the temporary file an
    // ASI provider image is written under). Same seed, same name.
    const Names = struct {
        fn draw() [3][8]u8 {
            var out: [3][8]u8 = undefined;
            for (&out) |*n| openmiles.randomNameBytes(n) catch unreachable;
            return out;
        }
    };

    openmiles.startSimulation(0xC0FFEE);
    try testing.expect(openmiles.isSimulated());
    try testing.expectEqual(@as(i64, 0), openmiles.nowNs());
    const first = Names.draw();

    openmiles.startSimulation(0xC0FFEE);
    const replay = Names.draw();
    try testing.expectEqualSlices(u8, &first[0], &replay[0]);

    openmiles.startSimulation(0xC0FFEF);
    const other = Names.draw();
    try testing.expect(!std.mem.eql(u8, &first[0], &other[0]));

    // A seed fixes the names, not their shape: consecutive draws differ, so
    // two providers in one run do not collide on one name.
    openmiles.startSimulation(0xC0FFEE);
    const seq = Names.draw();
    try testing.expect(!std.mem.eql(u8, &seq[0], &seq[1]));
    try testing.expect(!std.mem.eql(u8, &seq[1], &seq[2]));

    openmiles.endSimulation();
    try testing.expect(!openmiles.isSimulated());

    // Unseeded, the bytes come from the platform: eight draws in a row all
    // landing on one value would mean the simulation PRNG is still live.
    var prev: [8]u8 = undefined;
    var cur: [8]u8 = undefined;
    try openmiles.randomNameBytes(&prev);
    var differs = false;
    for (0..8) |_| {
        try openmiles.randomNameBytes(&cur);
        if (!std.mem.eql(u8, &prev, &cur)) differs = true;
        prev = cur;
    }
    try testing.expect(differs);
}

test "injected file faults reach the whole-file read path" {
    // A failing open and a short read are the two faults a real disk will not
    // produce on demand, and both are the sort a simulation has to replay.
    const io = openmiles.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const body = "RIFFxxxxWAVEfmt ";
    const file = try tmp.dir.createFile(io, "bank.mbnk", .{});
    try file.writeStreamingAll(io, body);
    file.close(io);

    // Relative to the cwd, which is where the test binary runs from.
    var path_buf: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, ".zig-cache{c}tmp{c}{s}{c}bank.mbnk", .{ std.fs.path.sep, std.fs.path.sep, &tmp.sub_path, std.fs.path.sep });

    const whole = try openmiles.readWholeFile(path);
    defer openmiles.global_allocator.*.free(whole);
    try testing.expectEqualStrings(body, whole);

    const Faults = struct {
        var fail_open: bool = true;
        var keep: usize = 8;
        fn open(p: []const u8) ?anyerror {
            if (!fail_open) return null;
            return if (std.mem.endsWith(u8, p, "bank.mbnk")) error.AccessDenied else null;
        }
        fn truncate(p: []const u8) ?usize {
            _ = p;
            return keep;
        }
    };
    const open_fault: openmiles.fs_compat.Fault = .{ .open = Faults.open };
    const truncate_fault: openmiles.fs_compat.Fault = .{ .truncate_read = Faults.truncate };
    defer openmiles.fs_compat.fault = null;

    openmiles.fs_compat.fault = &open_fault;
    // The seam reports the injected error verbatim; readWholeFile narrows it
    // to absence or "the open did not happen", never folding a denial into
    // absence, which is what its callers log.
    try testing.expectError(error.AccessDenied, openmiles.fs_compat.openFile(io, path, .{}));
    try testing.expectError(error.FileOpenFailed, openmiles.readWholeFile(path));
    // A sample load and the sound bank readers report the same denial the same
    // way, so one open cannot read differently depending on which asked.
    {
        const drv = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
        defer drv.deinit();
        const s = try openmiles.Sample.init(drv);
        defer s.deinit();
        try testing.expectError(error.FileOpenFailed, s.loadFromFile(path));
    }
    // Other paths are untouched by a schedule that names this one.
    Faults.fail_open = false;
    Faults.keep = 4;
    openmiles.fs_compat.fault = &truncate_fault;
    try testing.expectError(error.ReadFailed, openmiles.readWholeFile(path));

    openmiles.fs_compat.fault = null;
    const again = try openmiles.readWholeFile(path);
    defer openmiles.global_allocator.*.free(again);
    try testing.expectEqualStrings(body, again);
}

test "injected short reads reach AIL_file_read and the sample load" {
    // readWholeFile is not the only reader: a schedule that models a write that
    // never finished has to shorten these two as well, or a replay diverges
    // from the run that produced the failure.
    const io = openmiles.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const body = "RIFFxxxxWAVEfmt ";
    const file = try tmp.dir.createFile(io, "clip.wav", .{});
    try file.writeStreamingAll(io, body);
    file.close(io);

    var path_buf: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, ".zig-cache{c}tmp{c}{s}{c}clip.wav", .{ std.fs.path.sep, std.fs.path.sep, &tmp.sub_path, std.fs.path.sep });
    var path_z_buf: [256]u8 = undefined;
    const path_z = try std.fmt.bufPrintSentinel(&path_z_buf, "{s}", .{path}, 0);

    const Faults = struct {
        var keep: usize = 8;
        fn truncate(p: []const u8) ?usize {
            _ = p;
            return keep;
        }
    };
    const truncate_fault: openmiles.fs_compat.Fault = .{ .truncate_read = Faults.truncate };
    defer openmiles.fs_compat.fault = null;

    // AIL_file_read zero-fills the tail the read did not reach, out to the
    // file's own length, in both the caller-buffer and malloc'd-buffer forms.
    // Past that length the caller's buffer is left alone.
    openmiles.fs_compat.fault = &truncate_fault;
    var dst: [32]u8 = @splat(0xAA);
    try testing.expect(@intFromPtr(api_file.AIL_file_read(path_z.ptr, &dst)) == @intFromPtr(&dst));
    try testing.expectEqualStrings("RIFFxxxx", dst[0..8]);
    try testing.expectEqualSlices(u8, &@as([body.len - 8]u8, @splat(0)), dst[8..body.len]);
    try testing.expectEqualSlices(u8, &@as([dst.len - body.len]u8, @splat(0xAA)), dst[body.len..]);

    const owned = api_file.AIL_file_read(path_z.ptr, null) orelse return error.MissingFileReadResult;
    defer std.c.free(owned);
    const owned_slice: []u8 = @as([*]u8, @ptrCast(owned))[0..body.len];
    try testing.expectEqualStrings("RIFFxxxx", owned_slice[0..8]);
    try testing.expectEqualSlices(u8, &@as([body.len - 8]u8, @splat(0)), owned_slice[8..]);

    // A sample load refuses the short read rather than decoding a truncated
    // image, which is the behaviour the fault models.
    const drv = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer drv.deinit();
    const s = try openmiles.Sample.init(drv);
    defer s.deinit();
    try testing.expectError(error.ReadFailed, s.loadFromFile(path));

    openmiles.fs_compat.fault = null;
    try testing.expectEqual(@intFromPtr(&dst), @intFromPtr(api_file.AIL_file_read(path_z.ptr, &dst)));
    try testing.expectEqualStrings(body, dst[0..body.len]);
}

test "a denied open is not reported as a missing file" {
    // The only signal AIL_file_read and AIL_file_size give a game is
    // AIL_file_error, and the whole-file reader's callers log the error it
    // returns. An open denied for any reason other than absence used to arrive
    // as "File not found", pointing an operator at a file that was there.
    const missing = ".zig-cache" ++ [_]u8{std.fs.path.sep} ++ "tmp" ++ [_]u8{std.fs.path.sep} ++ "no_such_bank_here.mbnk";
    var path_z_buf: [256:0]u8 = undefined;
    const path_z = try std.fmt.bufPrintSentinel(&path_z_buf, "{s}", .{missing}, 0);

    // Absence keeps the name it has always had.
    try testing.expectError(error.FileNotFound, openmiles.readWholeFile(missing));
    try testing.expect(@intFromPtr(api_file.AIL_file_read(path_z.ptr, null)) == 0);
    try testing.expectEqualStrings("File not found", std.mem.span(api_file.AIL_file_error()));
    try testing.expectEqual(@as(u32, 0), api_file.AIL_file_size(path_z.ptr));
    try testing.expectEqualStrings("File not found", std.mem.span(api_file.AIL_file_error()));

    const Faults = struct {
        fn open(p: []const u8) ?anyerror {
            if (std.mem.endsWith(u8, p, "no_such_bank_here.mbnk")) return error.AccessDenied;
            return null;
        }
    };
    const fault: openmiles.fs_compat.Fault = .{ .open = Faults.open };
    defer openmiles.fs_compat.fault = null;
    openmiles.fs_compat.fault = &fault;

    try testing.expectError(error.FileOpenFailed, openmiles.readWholeFile(missing));
    try testing.expect(@intFromPtr(api_file.AIL_file_read(path_z.ptr, null)) == 0);
    try testing.expectEqualStrings("File access denied", std.mem.span(api_file.AIL_file_error()));
    try testing.expectEqual(@as(u32, 0), api_file.AIL_file_size(path_z.ptr));
    try testing.expectEqualStrings("File access denied", std.mem.span(api_file.AIL_file_error()));
}

test "AIL_file_size refuses a file past the load bound like AIL_file_read" {
    // A caller sizes its buffer from AIL_file_size, then AIL_file_read
    // (dest form) writes that extent: a size past max_file_load_bytes must
    // read 0 here too, not hand back a length the read then refuses, so the
    // pair cannot be followed into an oversized copy. A sparse file keeps
    // the fixture cheap: seek past the bound, write one byte.
    const io = openmiles.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(io, "oversize.bin", .{});
    try file.setLength(io, openmiles.max_file_load_bytes + 1);
    file.close(io);

    var path_buf: [256:0]u8 = undefined;
    const path_z = try std.fmt.bufPrintSentinel(&path_buf, ".zig-cache{c}tmp{c}{s}{c}oversize.bin", .{ std.fs.path.sep, std.fs.path.sep, &tmp.sub_path, std.fs.path.sep }, 0);
    try testing.expectEqual(@as(u32, 0), api_file.AIL_file_size(path_z.ptr));
    try testing.expect(@intFromPtr(api_file.AIL_file_read(path_z.ptr, null)) == 0);
    try testing.expect(std.mem.indexOf(u8, std.mem.span(api_file.AIL_file_error()), "oversized") != null);
}

test "unterminated caller strings refuse instead of scanning past the allocation" {
    // The string ends at a no-access page with no NUL in reach: an unbounded
    // span scan faults there (measured before the bound). Each entry point
    // must refuse with its failure value and never read the guard page.
    const page = std.heap.pageSize();
    const region = try std.heap.page_allocator.alignedAlloc(u8, .fromByteUnits(std.heap.page_size_min), page * 40);
    defer std.heap.page_allocator.free(region);
    const guard_at = region.len - page;
    const guard: []align(std.heap.page_size_min) u8 = @alignCast(region[guard_at..]);
    try std.process.protectMemory(guard, .{});
    defer std.process.protectMemory(guard, .{ .read = true, .write = true }) catch unreachable;
    const storage = region[guard_at - std.fs.max_path_bytes .. guard_at];
    @memset(storage, 'a');
    const raw: [*:0]const u8 = @ptrCast(storage.ptr);

    defer openmiles.clearFileError();
    try testing.expectEqual(@as(u32, 0), api_file.AIL_file_size(raw));
    try testing.expect(@intFromPtr(api_file.AIL_file_read(raw, null)) == 0);
    try testing.expectEqual(@as(i32, 0), api_file.AIL_file_write(raw, @ptrCast(@constCast(&storage[0])), 1));
    // Bounded by the path limit, not the identity limit: on Windows the
    // path limit is the larger one, and a 64 KiB run would reach the guard.
    _ = api_digital.AIL_set_redist_directory(raw);
    const wide = region[guard_at - openmiles.max_caller_string_bytes .. guard_at];
    @memset(wide, 'a');
    const wide_raw: [*:0]const u8 = @ptrCast(wide.ptr);
    try testing.expectEqual(@as(i32, 0), api_v8.AIL_stricmp(@constCast(wide_raw), @constCast("a")));
    try testing.expectEqual(@as(i32, 0), api_v8.AIL_strnicmp(@constCast(wide_raw), @constCast("a"), 4));
}

test "injected short writes store only the named prefix" {
    // The temp image is the only file the library writes; a short write would
    // be loaded as a module the caller never handed over. The write shares the
    // reads' schedule, so a simulation can produce a partial file.
    const io = openmiles.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const body = "MZ\x90\x00not-a-pe-image";

    // Relative to the cwd, which is where the test binary runs from.
    var path_buf: [256]u8 = undefined;
    const abs = try std.fmt.bufPrint(&path_buf, ".zig-cache{c}tmp{c}{s}{c}image.asi", .{ std.fs.path.sep, std.fs.path.sep, &tmp.sub_path, std.fs.path.sep });

    const Faults = struct {
        var keep: usize = 4;
        fn truncate(p: []const u8) ?usize {
            if (!std.mem.endsWith(u8, p, "image.asi")) return null;
            return keep;
        }
    };
    const fault: openmiles.fs_compat.Fault = .{ .truncate_write = Faults.truncate };
    defer openmiles.fs_compat.fault = null;

    const f = try openmiles.fs_compat.createFile(io, abs, .{});
    openmiles.fs_compat.fault = &fault;
    const written = try openmiles.fs_compat.writeAll(io, f, abs, body);
    f.close(io);
    // The caller is told how much landed, so it can refuse the file instead of
    // treating a partial write as a complete one.
    try testing.expectEqual(@as(usize, 4), written);

    // A schedule naming another path leaves this write whole.
    Faults.keep = body.len + 16; // longer than the buffer, so the clamp is what holds
    const f2 = try openmiles.fs_compat.createFile(io, abs, .{ .truncate = true });
    openmiles.fs_compat.fault = &fault;
    try testing.expectEqual(body.len, try openmiles.fs_compat.writeAll(io, f2, abs, body));
    f2.close(io);

    const round_trip = try openmiles.readWholeFile(abs);
    defer openmiles.global_allocator.*.free(round_trip);
    try testing.expectEqualStrings(body, round_trip);
}

test "injected delete failures and the absolute temp-image create reach the seam" {
    // The ASI image is created by absolute path and removed by provider
    // teardown or the failed-open path. Both went straight to std.Io, so a
    // schedule could not fail a create under the temp directory or replay an
    // image left on disk because it was still mapped.
    const io = openmiles.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const body = "MZ\x90\x00image";

    var path_buf: [256]u8 = undefined;
    const rel = try std.fmt.bufPrint(&path_buf, ".zig-cache{c}tmp{c}{s}{c}om_asi_image.dll", .{ std.fs.path.sep, std.fs.path.sep, &tmp.sub_path, std.fs.path.sep });

    const Faults = struct {
        var fail: bool = false;
        fn open(p: []const u8) ?anyerror {
            if (!fail) return null;
            return if (std.mem.endsWith(u8, p, "om_asi_image.dll")) error.AccessDenied else null;
        }
        fn remove(p: []const u8) ?anyerror {
            if (!fail) return null;
            return if (std.mem.endsWith(u8, p, "om_asi_image.dll")) error.PermissionDenied else null;
        }
    };
    const fault: openmiles.fs_compat.Fault = .{ .open = Faults.open, .remove = Faults.remove };
    defer openmiles.fs_compat.fault = null;

    // Unfaulted: the absolute create, the write, and the delete all pass.
    // The absolute form is what AIL_open_ASI_provider builds from the temp
    // directory, so the path has to be one for the call to mean anything.
    const cwd_z = try std.process.currentPathAlloc(io, openmiles.global_allocator.*);
    defer openmiles.global_allocator.*.free(cwd_z);
    var abs_buf: [512]u8 = undefined;
    const abs = try std.fmt.bufPrint(&abs_buf, "{s}{c}{s}", .{ cwd_z, std.fs.path.sep, rel });
    const f = try openmiles.fs_compat.createFileAbsolute(io, abs, .{ .exclusive = true });
    openmiles.fs_compat.fault = &fault;
    try testing.expectEqual(body.len, try openmiles.fs_compat.writeAll(io, f, abs, body));
    f.close(io);

    // The same three calls, with the schedule failing this path. The create is
    // the one that used to slip past the seam.
    Faults.fail = true;
    try testing.expectError(error.AccessDenied, openmiles.fs_compat.createFileAbsolute(io, abs, .{ .exclusive = true }));
    // The relative form is the same call, so the schedule names it too.
    try testing.expectError(error.AccessDenied, openmiles.fs_compat.createFile(io, rel, .{ .exclusive = true }));
    // A removal the schedule fails leaves the file in place, and reports why.
    try testing.expectError(error.PermissionDenied, openmiles.fs_compat.deleteFile(io, abs));
    // Another path is untouched by a schedule that names this one.
    try testing.expectError(error.FileNotFound, openmiles.fs_compat.deleteFile(io, ".zig-cache" ++ [_]u8{std.fs.path.sep} ++ "tmp" ++ [_]u8{std.fs.path.sep} ++ "absent-image.dll"));

    openmiles.fs_compat.fault = null;
    Faults.fail = false;
    // With the schedule gone the file is still there, which is what the
    // injection models: a locked image is not removed by asking again.
    const still_there = try openmiles.fs_compat.openFile(io, abs, .{});
    still_there.close(io);
    try openmiles.fs_compat.deleteFile(io, abs);
    try testing.expectError(error.FileNotFound, openmiles.fs_compat.openFile(io, abs, .{}));

    // The delete carries the opens' case-insensitive retry: a write made
    // under one spelling has to be removable under the same spelling, so a
    // name only the resolver can match ("OM_ASI_IMAGE.DLL") still finds the
    // file on a Windows host. On POSIX the name is a different file, so the
    // miss stays a miss there and the retry must not manufacture one.
    const made = try openmiles.fs_compat.createFileAbsolute(io, abs, .{ .exclusive = true });
    made.close(io);
    if (@import("builtin").os.tag == .windows) {
        var wrong_buf: [512]u8 = undefined;
        const wrong = try std.fmt.bufPrint(&wrong_buf, "{s}OM_ASI_IMAGE.DLL", .{abs[0 .. abs.len - "om_asi_image.dll".len]});
        try openmiles.fs_compat.deleteFile(io, wrong);
        try testing.expectError(error.FileNotFound, openmiles.fs_compat.openFile(io, abs, .{}));
    }
}

test "Sequence setChannelMap out-of-range physical clamps" {
    const allocator = testing.allocator;
    const driver = try openmiles.MidiDriver.init(allocator);
    defer driver.deinit();

    const seq = try openmiles.Sequence.init(driver);
    defer seq.deinit();

    seq.setChannelMap(0, 20);
    try testing.expectEqual(@as(i32, 15), seq.getPhysicalChannel(0));

    seq.setChannelMap(0, -5);
    try testing.expectEqual(@as(i32, 0), seq.getPhysicalChannel(0));
}

test "preference defaults cover the 3.x..8.x Pref values" {
    // Pref is the 3.x..8.x numbering; 9.x renumbered the table (version-aware
    // test above), so this sweep applies only pre-9.0 and pins the preferences
    // named below, not the whole table. SkipZigTest, not a plain return: that
    // reports passed at 9.x, claiming coverage this sweep never ran.
    if (openmiles.mss_version >= 90) return error.SkipZigTest;
    const P = openmiles.Pref;
    try testing.expectEqual(@as(i32, 64), openmiles.getPreference(@backingInt(P.DIG_MIXER_CHANNELS)));
    try testing.expectEqual(@as(i32, 1), openmiles.getPreference(@backingInt(P.MDI_QUANT_ADVANCE)));
    try testing.expectEqual(@as(i32, 0), openmiles.getPreference(@backingInt(P.MDI_ALLOW_LOOP_BRANCHING)));
    try testing.expectEqual(@as(i32, 2), openmiles.getPreference(@backingInt(P.MDI_DEFAULT_BEND_RANGE)));
    try testing.expectEqual(@as(i32, 0), openmiles.getPreference(@backingInt(P.MDI_DOUBLE_NOTE_OFF)));
    try testing.expectEqual(@as(i32, 1536), openmiles.getPreference(@backingInt(P.MDI_SYSEX_BUFFER_SIZE)));
    try testing.expectEqual(@as(i32, 49152), openmiles.getPreference(@backingInt(P.DIG_OUTPUT_BUFFER_SIZE)));
    try testing.expectEqual(@as(i32, 5), openmiles.getPreference(@backingInt(P.AIL_MM_PERIOD)));
    try testing.expectEqual(@as(i32, 1), openmiles.getPreference(@backingInt(P.DIG_ENABLE_RESAMPLE_FILTER)));
    try testing.expectEqual(@as(i32, 2048), openmiles.getPreference(@backingInt(P.DIG_DECODE_BUFFER_SIZE)));
}

test "preference set returns old value" {
    const pref = @backingInt(openmiles.Pref.DIG_MIXER_CHANNELS);
    const original = openmiles.getPreference(pref);
    defer _ = openmiles.setPreference(pref, original);

    const old = openmiles.setPreference(pref, 99);
    try testing.expectEqual(original, old);
    try testing.expectEqual(@as(i32, 99), openmiles.getPreference(pref));

    const old2 = openmiles.setPreference(pref, 50);
    try testing.expectEqual(@as(i32, 99), old2);
}

test "registerDriver fills slots and unregisterDriver frees them" {
    const allocator = testing.allocator;
    const d1 = try openmiles.DigitalDriver.init(allocator, 44100, 16, 2);
    const d2 = try openmiles.DigitalDriver.init(allocator, 22050, 8, 1);

    try testing.expect(openmiles.isKnownDriver(@ptrCast(d1)));
    try testing.expect(openmiles.isKnownDriver(@ptrCast(d2)));

    d1.deinit();
    try testing.expect(!openmiles.isKnownDriver(@ptrCast(d1)));
    try testing.expect(openmiles.isKnownDriver(@ptrCast(d2)));

    d2.deinit();
    try testing.expect(!openmiles.isKnownDriver(@ptrCast(d2)));
}

test "a driver handle stays classifiable within the table ceiling" {
    // isKnownDriver is what tells a driver handle from a Sample3D handle, so a
    // driver missing from the table would have a listener position written
    // through the Sample3D layout. Drivers past max_tracked_drivers are
    // refused at registration, never left untracked.
    const allocator = testing.allocator;
    var drivers: [12]*openmiles.DigitalDriver = undefined;
    for (&drivers) |*d| {
        d.* = try openmiles.DigitalDriver.init(allocator, 44100, 16, 2);
    }
    for (drivers) |d| try testing.expect(openmiles.isKnownDriver(@ptrCast(d)));
    for (drivers) |d| d.deinit();
    for (drivers) |d| try testing.expect(!openmiles.isKnownDriver(@ptrCast(d)));
}

test "isKnownDriver stays exact across unregister, drain, and re-register" {
    // The lock-free slot mirror must track the table through every order:
    // middle unregister (swapRemove moves the last driver into the hole),
    // a repeat unregister (the drain in closeAllDrivers already took the
    // table whole, so deinit's unregister finds no member), and a fresh
    // registration after a drain. A stale slot would misclassify a driver
    // handle as a Sample3D (or the reverse) in the 3D setters.
    const allocator = testing.allocator;
    const d1 = try openmiles.DigitalDriver.init(allocator, 44100, 16, 2);
    const d2 = try openmiles.DigitalDriver.init(allocator, 44100, 16, 2);
    const d3 = try openmiles.DigitalDriver.init(allocator, 44100, 16, 2);
    try testing.expect(openmiles.isKnownDriver(@ptrCast(d1)));
    try testing.expect(openmiles.isKnownDriver(@ptrCast(d2)));
    try testing.expect(openmiles.isKnownDriver(@ptrCast(d3)));

    // Middle out: d3 moves into d2's slot; both neighbours stay known.
    d2.deinit();
    try testing.expect(!openmiles.isKnownDriver(@ptrCast(d2)));
    try testing.expect(openmiles.isKnownDriver(@ptrCast(d1)));
    try testing.expect(openmiles.isKnownDriver(@ptrCast(d3)));

    // Drain takes the table whole and frees every drained driver itself
    // (closeAllDrivers calls destroyDigitalDriver), plus any driver another
    // test left open; the slot mirror must read empty for the drained bases
    // and exact again for a fresh registration. A second deinit of a drained
    // handle would double-free, so the drained pointers are only compared.
    openmiles.closeAllDrivers();
    try testing.expect(!openmiles.isKnownDriver(@ptrCast(d1)));
    try testing.expect(!openmiles.isKnownDriver(@ptrCast(d3)));

    const d4 = try openmiles.DigitalDriver.init(allocator, 44100, 16, 2);
    defer d4.deinit();
    try testing.expect(openmiles.isKnownDriver(@ptrCast(d4)));
    // A Sample3D-like foreign address never matches a slot.
    try testing.expect(!openmiles.isKnownDriver(@ptrCast(@as([*]u8, @ptrCast(d4)) + 1)));
}

test "Sample setPlaybackRate ignores rate <= 0 (SDK behavior)" {
    const allocator = testing.allocator;
    const driver = try openmiles.DigitalDriver.init(allocator, 44100, 16, 2);
    defer driver.deinit();

    const sample = try openmiles.Sample.init(driver);
    defer sample.deinit();

    sample.setPlaybackRate(22050);
    try testing.expectEqual(@as(?i32, 22050), sample.target_rate);

    // SDK (AIL_API_set_sample_playback_rate): rate <= 0 is ignored, leaving the
    // current rate unchanged, not stored as 0.
    sample.setPlaybackRate(0);
    try testing.expectEqual(@as(?i32, 22050), sample.target_rate);
    sample.setPlaybackRate(-100);
    try testing.expectEqual(@as(?i32, 22050), sample.target_rate);

    // Rates past f32's exact integers stay exact (an f32 field read
    // 16777217 back as 16777216 and maxInt(i32) as saturated 2^31).
    sample.setPlaybackRate(16777217);
    try testing.expectEqual(@as(?i32, 16777217), sample.target_rate);
    try testing.expectEqual(@as(i32, 16777217), sample.playbackRate());
    sample.setPlaybackRate(std.math.maxInt(i32));
    try testing.expectEqual(std.math.maxInt(i32), sample.playbackRate());
}

test "playback rate and rate_factor compose into the pitch (not overwrite)" {
    const s = try loadedSample(testing.allocator, 64, 1, 8000);
    const drv = s.driver;
    defer drv.deinit();
    defer s.deinit();

    // native = 8000. rate 4000 -> pitch 0.5.
    api_digital.AIL_set_sample_playback_rate(s, 4000);
    try testing.expect(@abs(openmiles.ma.ma_sound_get_pitch(&s.sound) - 0.5) < 0.001);
    // factor 2.0 composes: pitch = 0.5 * 2.0 = 1.0 (does not reset to 2.0).
    api_v8.AIL_set_sample_playback_rate_factor(s, 2.0);
    try testing.expect(@abs(openmiles.ma.ma_sound_get_pitch(&s.sound) - 1.0) < 0.001);
    // factor <= 0 is ignored (pitch unchanged, factor getter stays 2.0).
    api_v8.AIL_set_sample_playback_rate_factor(s, -1.0);
    try testing.expect(@abs(openmiles.ma.ma_sound_get_pitch(&s.sound) - 1.0) < 0.001);
    try testing.expectEqual(@as(f32, 2.0), api_v8.AIL_sample_playback_rate_factor(s));
    // SDK (wavefile.cpp): a null handle returns 0.0, not the 1.0 default.
    try testing.expectEqual(@as(f32, 0.0), api_v8.AIL_sample_playback_rate_factor(null));
}

test "a finite rate factor times a rate ratio saturates instead of pitching Inf" {
    const s = try loadedSample(testing.allocator, 64, 1, 8000);
    const drv = s.driver;
    defer drv.deinit();
    defer s.deinit();

    // Native 8000, rate 16000 -> ratio 2. A factor of 3e38 is finite, so the
    // setter accepts it, but 2 * 3e38 overflows f32: the pitch handed to
    // miniaudio (and stored for the getter) must saturate, not be infinite.
    api_digital.AIL_set_sample_playback_rate(s, 16000);
    api_v8.AIL_set_sample_playback_rate_factor(s, 3.0e38);
    try testing.expect(std.math.isFinite(openmiles.ma.ma_sound_get_pitch(&s.sound)));
    try testing.expectEqual(std.math.floatMax(f32), s.pitch);
    // The stored factor itself still round-trips verbatim.
    try testing.expectEqual(@as(f32, 3.0e38), api_v8.AIL_sample_playback_rate_factor(s));
}

test "loop_block setter: -2 keeps current offset, start>end swaps (SDK)" {
    const s = try loadedSample(testing.allocator, 4096, 1, 8000); // mono 16-bit, bpf=2
    const drv = s.driver;
    defer drv.deinit();
    defer s.deinit();

    var ls: i32 = 0;
    var le: i32 = 0;
    api_digital.AIL_set_sample_loop_block(s, 100, 200);
    // Return is orig_loop_count (default 1 until set), not a found-flag:
    // asserting it pins the discards below to a real contract.
    try testing.expectEqual(@as(i32, 1), api_v8.AIL_sample_loop_block(s, &ls, &le));
    try testing.expectEqual(@as(i32, 100), ls);
    try testing.expectEqual(@as(i32, 200), le);

    // -2 start keeps the current start (100); end updates to 400.
    api_digital.AIL_set_sample_loop_block(s, -2, 400);
    try testing.expectEqual(@as(i32, 1), api_v8.AIL_sample_loop_block(s, &ls, &le));
    try testing.expectEqual(@as(i32, 100), ls);
    try testing.expectEqual(@as(i32, 400), le);

    // start > end -> swapped.
    api_digital.AIL_set_sample_loop_block(s, 600, 300);
    try testing.expectEqual(@as(i32, 1), api_v8.AIL_sample_loop_block(s, &ls, &le));
    try testing.expectEqual(@as(i32, 300), ls);
    try testing.expectEqual(@as(i32, 600), le);
}

test "AIL_set_sample_loop_samples counts per-channel samples, not bytes (v9)" {
    // Stereo 16-bit: bytesPerFrame = 4. The *_samples form takes
    // per-channel sample counts, so 100/200 samples is frames 100/200,
    // reported by AIL_sample_loop_block in bytes as 400/800. Storing the
    // raw count as a frame (or skipping the channel divide) places the
    // loop 2x/4x off on stereo while every mono check above still passes.
    const s = try loadedSample(testing.allocator, 4096, 2, 8000);
    const drv = s.driver;
    defer drv.deinit();
    defer s.deinit();

    try testing.expectEqual(@as(i32, 1), api_v9.AIL_set_sample_loop_samples(s, 100, 200));
    var ls: i32 = 0;
    var le: i32 = 0;
    try testing.expectEqual(@as(i32, 1), api_v8.AIL_sample_loop_block(s, &ls, &le));
    try testing.expectEqual(@as(i32, 400), ls);
    try testing.expectEqual(@as(i32, 800), le);

    // Reversed counts swap like the byte form.
    try testing.expectEqual(@as(i32, 1), api_v9.AIL_set_sample_loop_samples(s, 150, 50));
    _ = api_v8.AIL_sample_loop_block(s, &ls, &le);
    try testing.expectEqual(@as(i32, 200), ls);
    try testing.expectEqual(@as(i32, 600), le);

    // Null handle refuses rather than reporting success.
    try testing.expectEqual(@as(i32, 0), api_v9.AIL_set_sample_loop_samples(null, 0, 10));
}

test "AIL_sample_playback_rate defaults to the file's native rate" {
    const s = try loadedSample(testing.allocator, 64, 1, 8000);
    const drv = s.driver;
    defer drv.deinit();
    defer s.deinit();
    // No explicit rate set: the getter must report the file's 8000 Hz (like the
    // SDK's original_playback_rate set at load), not a hardcoded 44100.
    try testing.expectEqual(@as(i32, 8000), api_digital.AIL_sample_playback_rate(s));
}

test "DigitalDriver multiple samples tracked correctly" {
    const allocator = testing.allocator;
    const driver = try openmiles.DigitalDriver.init(allocator, 44100, 16, 2);
    defer driver.deinit();

    const s1 = try openmiles.Sample.init(driver);
    const s2 = try openmiles.Sample.init(driver);
    const s3 = try openmiles.Sample.init(driver);
    try testing.expectEqual(@as(usize, 3), driver.samples.items.len);

    s2.deinit();
    try testing.expectEqual(@as(usize, 2), driver.samples.items.len);

    s1.deinit();
    s3.deinit();
    try testing.expectEqual(@as(usize, 0), driver.samples.items.len);
}

test "Sample3D and Sample coexist in same driver" {
    const allocator = testing.allocator;
    const driver = try openmiles.DigitalDriver.init(allocator, 44100, 16, 2);
    defer driver.deinit();

    const sample = try openmiles.Sample.init(driver);
    defer sample.deinit();
    const s3d = try openmiles.Sample3D.init(driver);
    defer s3d.deinit();

    try testing.expectEqual(@as(usize, 1), driver.samples.items.len);
    try testing.expectEqual(@as(usize, 1), driver.samples_3d.items.len);
}

test "Sample pause and resume lifecycle" {
    const allocator = testing.allocator;
    const driver = try openmiles.DigitalDriver.init(allocator, 44100, 16, 2);
    defer driver.deinit();

    const sample = try openmiles.Sample.init(driver);
    defer sample.deinit();

    const wav = try zeroWav(allocator);
    defer allocator.free(wav);

    try sample.loadFromMemory(wav, true);

    sample.start();
    try testing.expectEqual(openmiles.SampleStatus.playing, sample.status());

    sample.pause();
    try testing.expect(sample.is_paused.load(.acquire));

    sample.resumePlayback();
    try testing.expect(!sample.is_paused.load(.acquire));
}

test "Sample pause on uninitialized is no-op" {
    const allocator = testing.allocator;
    const driver = try openmiles.DigitalDriver.init(allocator, 44100, 16, 2);
    defer driver.deinit();

    const sample = try openmiles.Sample.init(driver);
    defer sample.deinit();

    sample.pause();
    try testing.expect(!sample.is_paused.load(.acquire));

    sample.resumePlayback();
    try testing.expect(!sample.is_paused.load(.acquire));
}

test "DigitalDriver listener position roundtrip" {
    const allocator = testing.allocator;
    const driver = try openmiles.DigitalDriver.init(allocator, 44100, 16, 2);
    defer driver.deinit();

    driver.setListenerPosition(1.0, 2.0, 3.0);
    const pos = driver.getListenerPosition();
    try testing.expectEqual(@as(f32, 1.0), pos.x);
    try testing.expectEqual(@as(f32, 2.0), pos.y);
    try testing.expectEqual(@as(f32, 3.0), pos.z);
}

test "3D coords negated at the miniaudio boundary (MSS left-handed -> ma right-handed)" {
    const allocator = testing.allocator;
    const driver = try openmiles.DigitalDriver.init(allocator, 44100, 16, 2);
    defer driver.deinit();
    driver.setListenerPosition(1.0, 2.0, 3.0);
    // MSS-space getter returns +Z unchanged...
    try testing.expectEqual(@as(f32, 3.0), driver.getListenerPosition().z);
    // ...but miniaudio stores the negated Z (the handedness conversion).
    const raw = openmiles.ma.ma_engine_listener_get_position(&driver.engine, 0);
    try testing.expectEqual(@as(f32, -3.0), raw.z);
    try testing.expectEqual(@as(f32, 1.0), raw.x); // X/Y unchanged
}

test "DigitalDriver listener velocity roundtrip" {
    const allocator = testing.allocator;
    const driver = try openmiles.DigitalDriver.init(allocator, 44100, 16, 2);
    defer driver.deinit();

    driver.setListenerVelocity(4.0, 5.0, 6.0);
    const vel = driver.getListenerVelocity();
    try testing.expectEqual(@as(f32, 4.0), vel.x);
    try testing.expectEqual(@as(f32, 5.0), vel.y);
    try testing.expectEqual(@as(f32, 6.0), vel.z);
}

test "DigitalDriver listener direction roundtrip" {
    const allocator = testing.allocator;
    const driver = try openmiles.DigitalDriver.init(allocator, 44100, 16, 2);
    defer driver.deinit();

    driver.setListenerDirection(0.0, 0.0, -1.0);
    const dir = driver.getListenerDirection();
    try testing.expectEqual(@as(f32, 0.0), dir.x);
    try testing.expectEqual(@as(f32, 0.0), dir.y);
    try testing.expectEqual(@as(f32, -1.0), dir.z);
}

test "DigitalDriver engine rate and channels match init" {
    const allocator = testing.allocator;
    const driver = try openmiles.DigitalDriver.init(allocator, 44100, 16, 2);
    defer driver.deinit();

    try testing.expectEqual(@as(u32, 44100), driver.engine_sample_rate);
    try testing.expectEqual(@as(u32, 2), driver.engine_channels);
}

test "Sample getPosition returns 0 when uninitialized" {
    const allocator = testing.allocator;
    const driver = try openmiles.DigitalDriver.init(allocator, 44100, 16, 2);
    defer driver.deinit();

    const sample = try openmiles.Sample.init(driver);
    defer sample.deinit();

    try testing.expectEqual(@as(u32, 0), sample.getPosition());
}

test "Sample getMsPosition returns zeros when uninitialized" {
    const allocator = testing.allocator;
    const driver = try openmiles.DigitalDriver.init(allocator, 44100, 16, 2);
    defer driver.deinit();

    const sample = try openmiles.Sample.init(driver);
    defer sample.deinit();

    const pos = sample.getMsPosition();
    try testing.expectEqual(@as(i32, 0), pos.total);
    try testing.expectEqual(@as(i32, 0), pos.current);
}

test "ms position rounds to nearest instead of truncating" {
    const s = try loadedSample(testing.allocator, 32000, 1, 8000);
    const drv = s.driver;
    defer drv.deinit();
    defer s.deinit();
    try testing.expectEqual(@as(i32, 2000), s.getMsPosition().total);
    s.setMsPosition(1000);
    try testing.expectEqual(@as(i32, 1000), s.getMsPosition().current);
    s.setMsPosition(1);
    try testing.expectEqual(@as(i32, 1), s.getMsPosition().current);
}

test "Sample bytesPerFrame never returns zero before load" {
    const allocator = testing.allocator;
    const driver = try openmiles.DigitalDriver.init(allocator, 44100, 16, 2);
    defer driver.deinit();
    const sample = try openmiles.Sample.init(driver);
    defer sample.deinit();
    // No decoder, no pcm_format: the documented fallback is 16-bit stereo, 4
    // bytes/frame. "> 0" would pass 1, 2, or 999, each breaking every
    // byte<->frame conversion while staying nonzero.
    try testing.expectEqual(@as(u32, 4), sample.bytesPerFrame());
    // setType(0,0) = DIG_F_MONO_8: 1 channel * 1 byte = 1.
    sample.setType(0, 0);
    try testing.expectEqual(@as(u32, 1), sample.bytesPerFrame());
    // DIG_F_MONO_16 (1): 1 * 2 = 2. DIG_F_STEREO_8 (2): 2 * 1 = 2.
    // DIG_F_STEREO_16 (3): 2 * 2 = 4.
    sample.setType(1, 0);
    try testing.expectEqual(@as(u32, 2), sample.bytesPerFrame());
    sample.setType(2, 0);
    try testing.expectEqual(@as(u32, 2), sample.bytesPerFrame());
    sample.setType(3, 0);
    try testing.expectEqual(@as(u32, 4), sample.bytesPerFrame());
    sample.setLoopBlock(0, 100);
}

test "Sample3D setPlaybackRate" {
    const allocator = testing.allocator;
    const driver = try openmiles.DigitalDriver.init(allocator, 44100, 16, 2);
    defer driver.deinit();

    const s = try openmiles.Sample3D.init(driver);
    defer s.deinit();

    s.setPlaybackRate(22050);
    try testing.expectEqual(@as(?i32, 22050), s.target_rate);
}

test "Sample3D getMsPosition returns zeros when uninitialized" {
    const allocator = testing.allocator;
    const driver = try openmiles.DigitalDriver.init(allocator, 44100, 16, 2);
    defer driver.deinit();

    const s = try openmiles.Sample3D.init(driver);
    defer s.deinit();

    const pos = s.getMsPosition();
    try testing.expectEqual(@as(i32, 0), pos.total);
    try testing.expectEqual(@as(i32, 0), pos.current);
}

test "DigitalDriver listener world-up roundtrip" {
    const allocator = testing.allocator;
    const driver = try openmiles.DigitalDriver.init(allocator, 44100, 16, 2);
    defer driver.deinit();

    driver.setListenerWorldUp(0.0, 1.0, 0.0);
    const up = driver.getListenerWorldUp();
    try testing.expectEqual(@as(f32, 0.0), up.x);
    try testing.expectEqual(@as(f32, 1.0), up.y);
    try testing.expectEqual(@as(f32, 0.0), up.z);
}

test "listener 3D orientation normalizes face & up like the SDK" {
    const drv = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer drv.deinit();
    // Non-unit face (0,0,5)->(0,0,1) and non-axis up (0,3,4)->(0,0.6,0.8).
    api_3d.AIL_set_listener_3D_orientation(drv, 0, 0, 5, 0, 3, 4);
    var fx: f32 = 0;
    var fy: f32 = 0;
    var fz: f32 = 0;
    var ux: f32 = 0;
    var uy: f32 = 0;
    var uz: f32 = 0;
    api_v7.AIL_listener_3D_orientation(drv, &fx, &fy, &fz, &ux, &uy, &uz);
    try testing.expect(@abs(fx) < 0.001 and @abs(fy) < 0.001 and @abs(fz - 1) < 0.001);
    try testing.expect(@abs(ux) < 0.001 and @abs(uy - 0.6) < 0.001 and @abs(uz - 0.8) < 0.001);
}

test "AIL_update_listener_3D_position advances by velocity * dt_ms (per-ms)" {
    const drv = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer drv.deinit();
    api_3d.AIL_set_listener_3D_position(drv, 0, 0, 0);
    // Listener velocity is per-millisecond (magnitude 1 = no scale): 2/ms on +x,
    // -1/ms on +z (Z round-trips through the negate-on-set/negate-on-get pair).
    api_3d.AIL_set_listener_3D_velocity(drv, 2, 0, -1, 1);
    var x: f32 = 0;
    var y: f32 = 0;
    var z: f32 = 0;
    api_v7.AIL_listener_3D_velocity(drv, &x, &y, &z);
    try testing.expectApproxEqAbs(@as(f32, 2.0), x, 0.001);
    try testing.expectApproxEqAbs(@as(f32, -1.0), z, 0.001);

    // SDK m3d.cpp: position += velocity * dt_ms. 50 ms -> +100 x, -50 z.
    api_v7.AIL_update_listener_3D_position(drv, 50);
    api_v7.AIL_listener_3D_position(drv, &x, &y, &z);
    try testing.expectApproxEqAbs(@as(f32, 100.0), x, 0.01);
    try testing.expectApproxEqAbs(@as(f32, -50.0), z, 0.01);

    // Zero velocity -> update is a no-op (early-out below MSS_EPSILON).
    api_3d.AIL_set_listener_3D_velocity(drv, 0, 0, 0, 1);
    api_v7.AIL_update_listener_3D_position(drv, 1000);
    api_v7.AIL_listener_3D_position(drv, &x, &y, &z);
    try testing.expectApproxEqAbs(@as(f32, 100.0), x, 0.01);
}

test "AIL_update_3D_position advances by velocity * dt_ms (per-ms)" {
    const drv = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer drv.deinit();
    const h3 = api_3d.AIL_allocate_3D_sample_handle(drv) orelse return error.NoSample;
    defer api_3d.AIL_release_3D_sample_handle(h3);
    // Sample velocity is per-millisecond (magnitude 1 = no scale): 2/ms on +x.
    api_3d.AIL_set_3D_velocity(h3, 2, 0, 0, 1);
    var x: f32 = 0;
    var y: f32 = 0;
    var z: f32 = 0;
    api_3d.AIL_3D_velocity(@constCast(h3), &x, &y, &z);
    try testing.expectApproxEqAbs(@as(f32, 2.0), x, 0.001);

    // SDK m3d.cpp: position += velocity * dt_ms. 50 ms -> +100 x. Dead
    // reckoning works before any audio is loaded (stored position only).
    api_3d.AIL_auto_update_3D_position(@constCast(h3), 1);
    api_3d.AIL_update_3D_position(@constCast(h3), 50);
    api_3d.AIL_3D_position(@constCast(h3), &x, &y, &z);
    try testing.expectApproxEqAbs(@as(f32, 100.0), x, 0.01);

    // The v5 legacy explicit form advances by the same per-ms units.
    api_3d.AIL_3D_auto_update_position(@constCast(h3), 1);
    api_3d.AIL_3D_update_position(@constCast(h3), 25);
    api_3d.AIL_3D_position(@constCast(h3), &x, &y, &z);
    try testing.expectApproxEqAbs(@as(f32, 150.0), x, 0.01);
}

test "AIL_update_3D_position ignores NaN/Inf dt instead of poisoning position" {
    const drv = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer drv.deinit();
    const h3 = api_3d.AIL_allocate_3D_sample_handle(drv) orelse return error.NoSample;
    defer api_3d.AIL_release_3D_sample_handle(h3);
    api_3d.AIL_set_3D_velocity(h3, 2, 0, 0, 1);
    api_3d.AIL_auto_update_3D_position(@constCast(h3), 1);
    // A NaN or Inf dt must be dropped like the listener/explicit paths do:
    // NaN += anything sticks forever and would feed NaN into the mixer's
    // distance-attenuation math on every later tick.
    api_3d.AIL_update_3D_position(@constCast(h3), std.math.nan(f32));
    api_3d.AIL_update_3D_position(@constCast(h3), std.math.inf(f32));
    var x: f32 = -1;
    var y: f32 = -1;
    var z: f32 = -1;
    api_3d.AIL_3D_position(@constCast(h3), &x, &y, &z);
    try testing.expectEqual(@as(f32, 0.0), x);
    try testing.expectEqual(@as(f32, 0.0), y);
    try testing.expectEqual(@as(f32, 0.0), z);
}

test "AIL_serve advances auto-updated 3D sources by the frame, not by process uptime" {
    openmiles.useVirtualClock(0);
    defer openmiles.useRealClock();
    const drv = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer drv.deinit();
    const h3 = api_3d.AIL_allocate_3D_sample_handle(drv) orelse return error.NoSample;
    defer api_3d.AIL_release_3D_sample_handle(h3);
    api_3d.AIL_set_3D_velocity(h3, 2, 0, 0, 1); // 2 units/ms on +x
    api_3d.AIL_auto_update_3D_position(@constCast(h3), 1);
    var x: f32 = 0;

    // The first serve has no previous frame to measure against, so the time the
    // clock had already run cannot be integrated: a host up for a day would
    // otherwise jump the source by 2 * 86_400_000 on the first tick.
    openmiles.clock.advance(10 * std.time.ns_per_s);
    drv.serve();
    api_3d.AIL_3D_position(@constCast(h3), &x, null, null);
    try testing.expectEqual(@as(f32, 0.0), x);

    // A 240 Hz game frame is 4.17 ms; a millisecond-truncated delta still lands
    // here, but a sub-millisecond frame would have been dropped entirely.
    openmiles.clock.advance(std.time.ns_per_s / 240);
    drv.serve();
    api_3d.AIL_3D_position(@constCast(h3), &x, null, null);
    try testing.expectApproxEqAbs(@as(f32, 2.0 * 1000.0 / 240.0), x, 0.001);

    // Half a millisecond: nothing a millisecond-truncated reading could carry.
    openmiles.clock.advance(std.time.ns_per_ms / 2);
    drv.serve();
    api_3d.AIL_3D_position(@constCast(h3), &x, null, null);
    try testing.expectApproxEqAbs(@as(f32, 2.0 * 1000.0 / 240.0 + 1.0), x, 0.001);
}

test "serve auto list tracks toggles and releases" {
    // serve() walks auto_samples_3d, not every 3D handle: toggles and
    // releases must keep list, indices, and count identical, including a
    // swap-remove moving a survivor into a hole.
    const allocator = testing.allocator;
    const drv = try openmiles.DigitalDriver.init(allocator, 44100, 16, 2);
    defer drv.deinit();
    const a = try openmiles.Sample3D.init(drv);
    const b = try openmiles.Sample3D.init(drv);
    const c = try openmiles.Sample3D.init(drv);
    defer b.deinit();
    defer c.deinit();
    a.setAutoUpdate(true);
    b.setAutoUpdate(true);
    c.setAutoUpdate(true);
    try testing.expectEqual(@as(u32, 3), drv.auto_update_count.load(.acquire));
    try testing.expectEqual(@as(usize, 3), drv.auto_samples_3d.items.len);
    b.setAutoUpdate(true); // already on: no duplicate
    try testing.expectEqual(@as(usize, 3), drv.auto_samples_3d.items.len);
    // Release the first handle: the last entry moves into its hole.
    a.deinit();
    try testing.expectEqual(@as(u32, 2), drv.auto_update_count.load(.acquire));
    try testing.expectEqual(@as(usize, 2), drv.auto_samples_3d.items.len);
    try testing.expectEqual(@as(usize, 0), c.auto_list_index);
    try testing.expectEqual(c, drv.auto_samples_3d.items[0]);
    try testing.expectEqual(b, drv.auto_samples_3d.items[1]);
    c.setAutoUpdate(false);
    try testing.expectEqual(@as(u32, 1), drv.auto_update_count.load(.acquire));
    try testing.expectEqual(@as(usize, 1), drv.auto_samples_3d.items.len);
    try testing.expectEqual(b, drv.auto_samples_3d.items[0]);
}

test "concurrent setAutoUpdate(true) adds one auto entry" {
    // Two threads enabling auto-update on one handle is the same logical
    // operation twice: the flag check must be inside registry_mutex, else
    // both append, auto_list_index keeps only the last slot, and one
    // duplicate entry outlives setAutoUpdate(false) (serve then walks a
    // manual handle, and the count never returns to zero).
    const allocator = testing.allocator;
    const drv = try openmiles.DigitalDriver.init(allocator, 44100, 16, 2);
    defer drv.deinit();
    const s = try openmiles.Sample3D.init(drv);
    defer s.deinit();
    var go = std.atomic.Value(bool).init(false);
    const worker = struct {
        fn run(s3: *openmiles.Sample3D, start: *std.atomic.Value(bool)) void {
            while (!start.load(.acquire)) std.atomic.spinLoopHint();
            for (0..2000) |_| s3.setAutoUpdate(true);
        }
    }.run;
    const t1 = try std.Thread.spawn(.{}, worker, .{ s, &go });
    const t2 = try std.Thread.spawn(.{}, worker, .{ s, &go });
    go.store(true, .release);
    t1.join();
    t2.join();
    try testing.expectEqual(@as(usize, 1), drv.auto_samples_3d.items.len);
    try testing.expectEqual(@as(u32, 1), drv.auto_update_count.load(.acquire));
    try testing.expectEqual(s, drv.auto_samples_3d.items[0]);
    s.setAutoUpdate(false);
    try testing.expectEqual(@as(usize, 0), drv.auto_samples_3d.items.len);
    try testing.expectEqual(@as(u32, 0), drv.auto_update_count.load(.acquire));
    s.setAutoUpdate(false); // repeat off: still no entry, no underflow
    try testing.expectEqual(@as(usize, 0), drv.auto_samples_3d.items.len);
    try testing.expectEqual(@as(u32, 0), drv.auto_update_count.load(.acquire));
}

test "concurrent serve and 3D handle churn do not tear the registry" {
    // AIL_serve walks the 3D registry while another thread allocates and
    // releases handles: before registry_mutex, the walk iterated a list
    // being reallocated and dereferenced a freed handle (GP fault in
    // updatePositionAuto). The churn handles are this thread's own; releasing
    // a handle another thread is mid-act on stays the SDK contract violation
    // it always was, so the churn targets handles the walk cannot be acting
    // on beyond updatePositionAuto's own atomic-safe reads.
    const allocator = testing.allocator;
    const driver = try openmiles.DigitalDriver.init(allocator, 44100, 16, 2);
    defer driver.deinit();
    driver.serve(); // baseline frame, as a game loop's first tick
    var stop = std.atomic.Value(bool).init(false);
    const th = try std.Thread.spawn(.{}, struct {
        fn run(d: *openmiles.DigitalDriver, s: *std.atomic.Value(bool)) void {
            while (!s.load(.acquire)) d.serve();
        }
    }.run, .{ driver, &stop });
    defer th.join();
    // try, not catch break: a first-iteration failure would break with
    // zero churn and the empty-registry assert below would pass having
    // exercised no overlap between churn and the serve walk.
    var i: usize = 0;
    while (i < 2000) : (i += 1) {
        const s = try openmiles.Sample3D.init(driver);
        s.setAutoUpdate(true);
        s.setVelocity(0.001, 0, 0);
        s.deinit();
    }
    stop.store(true, .release);
    try testing.expectEqual(@as(usize, 0), driver.samples_3d.items.len);
}

test "concurrent group walks and 2D handle churn do not tear the registry" {
    const allocator = testing.allocator;
    const driver = try openmiles.DigitalDriver.init(allocator, 44100, 16, 2);
    defer driver.deinit();
    var stop = std.atomic.Value(bool).init(false);
    const th = try std.Thread.spawn(.{}, struct {
        fn run(d: *openmiles.DigitalDriver, s: *std.atomic.Value(bool)) void {
            while (!s.load(.acquire)) {
                api_v9.AIL_start_sample_group(d, 7, 8);
                api_v9.AIL_stop_sample_group(d, 8, 9);
                api_v9.AIL_end_sample_group(d, 9);
            }
        }
    }.run, .{ driver, &stop });
    // One live group member so the walks always have a target; the churn
    // handles stay out of every group id the walker cycles through.
    const keep = try openmiles.Sample.init(driver);
    keep.setV9Id(8);
    // try, not catch break: see the 3D churn test above; a break on the
    // first iteration would pass this test with no churn at all.
    var i: usize = 0;
    while (i < 2000) : (i += 1) {
        const s = try openmiles.Sample.init(driver);
        s.deinit();
    }
    stop.store(true, .release);
    th.join(); // before keep.deinit: the walker must not act on a freed handle
    // Exactly the kept handle survives 2000 churn cycles: churn must not
    // lose, duplicate, or corrupt the registry entry the walker targets.
    try testing.expectEqual(@as(usize, 1), driver.samples.items.len);
    try testing.expectEqual(driver.samples.items[0], keep);
    keep.deinit();
    try testing.expectEqual(@as(usize, 0), driver.samples.items.len);
}

test "preferences survive concurrent read-modify-write setters" {
    // Two guarantees pinned here. setPreference is a plain atomic Xchg
    // (root.zig): it guarantees no torn value and that the returned
    // previous value is the one actually replaced, but it is not a CAS,
    // so a caller-side get/+1/set pair cannot be made exact through the
    // public API alone. The unguarded form lost updates whenever two
    // threads read the same value before either wrote (measured: 15877
    // of 20000 under load; 16599 in another run), so asserting its exact
    // total flaked on scheduling, not on atomicity. The setPreference
    // phase therefore pins atomicity: each thread writes only values in
    // its own band and checks every read/previous value is a whole
    // written value (an initial 0 or another thread's encoded value); a
    // torn or non-atomic store would surface a value no thread wrote,
    // and the final value must be one complete write, never a blend.
    // Each setter then increments through addPreference's CAS loop and
    // the exact total is counted. The last table slot holds no named
    // default in either era, so no other test reads it.
    const slot: u32 = @intCast(openmiles.preference_slot_count - 1);
    defer _ = openmiles.setPreference(slot, openmiles.getPreference(slot));
    _ = openmiles.setPreference(slot, 0);
    const nthreads = 4;
    const per = 5000;
    const base: i32 = 1_000_000;
    var torn = std.atomic.Value(bool).init(false);
    var threads: [nthreads]std.Thread = undefined;
    for (&threads, 0..) |*t, tid| {
        t.* = try std.Thread.spawn(.{}, struct {
            fn run(slot_: u32, tid_: usize, per_: usize, base_: i32, torn_: *std.atomic.Value(bool)) void {
                // This thread writes only values in its own band, so any
                // torn or invented value falls outside every band. Both the
                // replaced value and a fresh read must be a whole write.
                const band: i32 = @as(i32, @intCast(tid_)) * 100000;
                var i: usize = 0;
                while (i < per_) : (i += 1) {
                    const written: i32 = base_ + band + @as(i32, @intCast(i));
                    const prev = openmiles.setPreference(slot_, written);
                    const read = openmiles.getPreference(slot_);
                    const prev_ok = prev == 0 or (prev >= base_ and @rem(prev - base_, 100000) < @as(i32, @intCast(per_)));
                    const read_ok = read == 0 or (read >= base_ and @rem(read - base_, 100000) < @as(i32, @intCast(per_)));
                    if (!prev_ok or !read_ok) torn_.store(true, .release);
                }
            }
        }.run, .{ slot, tid, per, base, &torn });
    }
    for (threads) |t| t.join();
    try testing.expect(!torn.load(.acquire));
    const final = openmiles.getPreference(slot);
    try testing.expect(final != 0 and final >= base and @rem(final - base, 100000) < per);
    // addPreference phase: reset between phases so the CAS total is exact.
    _ = openmiles.setPreference(slot, 0);
    for (&threads) |*t| {
        t.* = try std.Thread.spawn(.{}, struct {
            fn run(s: u32) void {
                for (0..per) |_| {
                    _ = openmiles.addPreference(s, 1);
                }
            }
        }.run, .{slot});
    }
    for (threads) |t| t.join();
    try testing.expectEqual(@as(i32, nthreads * per), openmiles.getPreference(slot));
    // Saturation at the i32 bound, not wrap to negative.
    _ = openmiles.setPreference(slot, std.math.maxInt(i32));
    try testing.expectEqual(std.math.maxInt(i32), openmiles.addPreference(slot, 1));
    _ = openmiles.setPreference(slot, std.math.minInt(i32));
    try testing.expectEqual(std.math.minInt(i32), openmiles.addPreference(slot, -1));
}

test "AIL_init_sample resets level/reverb/filter/occlusion state to defaults (SDK)" {
    // SDK wavefile.cpp AIL_init_sample restores a reused handle's defaults:
    // volume_levels 1/1, low_pass 1.0, dry 1.0, wet 0.0, obstruction/occlusion/
    // exclusion 0. reset() must match or a reused sample keeps stale state.
    const driver = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer driver.deinit();
    const s = try openmiles.Sample.init(driver);
    defer s.deinit();
    const pcm: [4410]u8 = @splat(0);
    const wav = try openmiles.buildWavFromPcm(testing.allocator, &pcm, 1, 44100, 16); // mono16 -> bpf 2
    defer testing.allocator.free(wav);
    try s.loadFromMemory(wav, false);

    // Granularity reflects the source format (mono-16 = 2), whatever miniaudio
    // decodes to.
    try testing.expectEqual(@as(u32, 2), api_digital.AIL_sample_granularity(s));

    // Dirty the state.
    api_v7.AIL_set_sample_reverb_levels(s, 0.3, 0.7);
    api_v7.AIL_set_sample_low_pass_cut_off(s, 0, 0.4);
    api_v7.AIL_set_sample_obstruction(s, 0.9);
    api_v7.AIL_set_sample_occlusion(s, 0.8);
    api_v7.AIL_set_sample_volume_levels(s, 0.2, 0.6);
    // Source-format granularity is unchanged by reverb/level rebuilds.
    try testing.expectEqual(@as(u32, 2), api_digital.AIL_sample_granularity(s));
    api_digital.AIL_set_sample_adpcm_block_size(s, 512); // stale ADPCM block size
    try testing.expectEqual(@as(u32, 512), api_digital.AIL_sample_granularity(s)); // now reports the block size

    // Re-init.
    api_digital.AIL_init_sample(s);

    var dry: f32 = -1;
    var wet: f32 = -1;
    api_v7.AIL_sample_reverb_levels(s, &dry, &wet);
    try testing.expectApproxEqAbs(@as(f32, 1.0), dry, 0.001);
    try testing.expectApproxEqAbs(@as(f32, 0.0), wet, 0.001);
    try testing.expectApproxEqAbs(@as(f32, 1.0), api_v7.AIL_sample_low_pass_cut_off(s, 0), 0.001);
    try testing.expectApproxEqAbs(@as(f32, 0.0), api_v7.AIL_sample_obstruction(s), 0.001);
    try testing.expectApproxEqAbs(@as(f32, 0.0), api_v7.AIL_sample_occlusion(s), 0.001);
    var lft: f32 = -1;
    var rgt: f32 = -1;
    api_v7.AIL_sample_volume_levels(s, &lft, &rgt);
    try testing.expectApproxEqAbs(@as(f32, 1.0), lft, 0.001);
    try testing.expectApproxEqAbs(@as(f32, 1.0), rgt, 0.001);
    // adpcm block size cleared -> granularity back to the source-format frame
    // size (mono-16 = 2), no longer the stale 512.
    try testing.expectEqual(@as(u32, 2), api_digital.AIL_sample_granularity(s));
}

test "AIL_init_sample keeps the handle's user data (Miles 6.0i)" {
    // Miles 6.0i leaves a reused handle's user data as it was. Games rely on
    // it: NOLF's LithTech engine stores its voice record in slot 2 once, when
    // it allocates the handle, re-inits the handle for every sound, and reads
    // slot 2 back when the sound ends.
    const driver = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer driver.deinit();
    const s = try openmiles.Sample.init(driver);
    defer s.deinit();
    api_digital.AIL_set_sample_user_data(s, 0, 0x1111);
    api_digital.AIL_set_sample_user_data(s, 2, 0xDEADBEEF);
    api_digital.AIL_set_sample_user_data(s, 7, 0x7777);

    api_digital.AIL_init_sample(s);

    try testing.expectEqual(@as(u32, 0x1111), api_digital.AIL_sample_user_data(s, 0));
    try testing.expectEqual(@as(u32, 0xDEADBEEF), api_digital.AIL_sample_user_data(s, 2));
    try testing.expectEqual(@as(u32, 0x7777), api_digital.AIL_sample_user_data(s, 7));
}

test "fresh driver master reverb levels default to dry=1.0, wet=1.0 (SDK init)" {
    // SDK genericdig.cpp inits reverb[0].master_dry = master_wet = 1.0F;
    // master_wet multiplies per-sample wet sends, so a 0 default would silence
    // all reverb.
    const drv = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer drv.deinit();
    var dry: f32 = -1;
    var wet: f32 = -1;
    api_v7.AIL_digital_master_reverb_levels(drv, 0, &dry, &wet);
    try testing.expectApproxEqAbs(@as(f32, 1.0), dry, 0.0001);
    try testing.expectApproxEqAbs(@as(f32, 1.0), wet, 0.0001);
}

test "the _v7 spellings forward to bus 0 with their arguments in slot order" {
    // The v7 names predate the bus index the v9 bus mixer inserted as the second
    // argument, so each one forwards to the wider form with a literal 0 in that
    // slot. A slot-order slip is invisible from either name alone: the getters
    // take the same argument positions, so a transposed pair would read back
    // exactly what was written. Read the wide form back by slot instead.
    const drv = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer drv.deinit();
    const s = try openmiles.Sample.init(drv);
    defer s.deinit();

    api_v7.AIL_set_digital_master_reverb_levels_v7(drv, 0.3, 0.7);
    var dry: f32 = -1;
    var wet: f32 = -1;
    api_v7.AIL_digital_master_reverb_levels(drv, 0, &dry, &wet);
    try testing.expectApproxEqAbs(@as(f32, 0.3), dry, 0.0001);
    try testing.expectApproxEqAbs(@as(f32, 0.7), wet, 0.0001);

    // decay, predelay, damping: three f32s, so a shifted argument lands in a
    // neighbouring slot and still looks like a plausible value.
    api_v7.AIL_set_digital_master_reverb_v7(drv, 1.5, 0.02, 0.25);
    var decay: f32 = -1;
    var predelay: f32 = -1;
    var damping: f32 = -1;
    api_v7.AIL_digital_master_reverb(drv, 0, &decay, &predelay, &damping);
    try testing.expectApproxEqAbs(@as(f32, 1.5), decay, 0.0001);
    try testing.expectApproxEqAbs(@as(f32, 0.02), predelay, 0.0001);
    try testing.expectApproxEqAbs(@as(f32, 0.25), damping, 0.0001);

    // Room type: the setter also applies the EAX preset, which is how the bus
    // index is caught if it lands somewhere other than slot 0.
    api_v7.AIL_set_room_type_v7(drv, 2);
    try testing.expectEqual(@as(i32, 2), api_v7.AIL_room_type(drv, 0));
    api_v7.AIL_digital_master_reverb_levels(drv, 0, &dry, &wet);
    try testing.expectApproxEqAbs(@as(f32, 1.0), dry, 0.0001);
    try testing.expectApproxEqAbs(@as(f32, 0.417), wet, 0.0001);

    // Sample low-pass: the channel slot is the one the v9 form takes.
    api_v7.AIL_set_sample_low_pass_cut_off_v7(s, 0.4);
    try testing.expectApproxEqAbs(@as(f32, 0.4), api_v7.AIL_sample_low_pass_cut_off(s, 0), 0.0001);
    try testing.expectApproxEqAbs(@as(f32, 0.4), api_v7.AIL_sample_low_pass_cut_off_v7(s), 0.0001);
    // A null handle keeps the SDK's "no filtering" reading rather than crashing.
    try testing.expectEqual(@as(f32, 1.0), api_v7.AIL_sample_low_pass_cut_off_v7(null));
}

test "AIL_set_room_type applies the EAX preset to the master reverb (m3d.cpp rooms[])" {
    const drv = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer drv.deinit();
    // EAX_ENVIRONMENT_ROOM (index 2): { level 0.417, time 0.4, predelay 0.666,
    // damping 0.003 }; the setter applies dry=1.0, wet=level, decay/predelay/damping.
    api_v7.AIL_set_room_type(drv, 0, 2);
    try testing.expectEqual(@as(i32, 2), api_v7.AIL_room_type(drv, 0)); // room_type verbatim
    var dry: f32 = 0;
    var wet: f32 = 0;
    api_v7.AIL_digital_master_reverb_levels(drv, 0, &dry, &wet);
    try testing.expectApproxEqAbs(@as(f32, 1.0), dry, 0.0001);
    try testing.expectApproxEqAbs(@as(f32, 0.417), wet, 0.0001);
    var time: f32 = 0;
    var predelay: f32 = 0;
    var damping: f32 = 0;
    api_v7.AIL_digital_master_reverb(drv, 0, &time, &predelay, &damping);
    try testing.expectApproxEqAbs(@as(f32, 0.4), time, 0.0001);
    try testing.expectApproxEqAbs(@as(f32, 0.666), predelay, 0.0001);
    try testing.expectApproxEqAbs(@as(f32, 0.003), damping, 0.0001);

    // AIL_set_digital_master_room_type forwards to set_room_type(dig,0,rt).
    api_v7.AIL_set_digital_master_room_type(drv, 22); // UNDERWATER: wet 1.0
    api_v7.AIL_digital_master_reverb_levels(drv, 0, &dry, &wet);
    try testing.expectApproxEqAbs(@as(f32, 1.0), wet, 0.0001);

    // Out-of-range room_type: stored verbatim, preset NOT applied (no OOB read).
    api_v7.AIL_set_room_type(drv, 0, 9999);
    try testing.expectEqual(@as(i32, 9999), api_v7.AIL_room_type(drv, 0));
    api_v7.AIL_digital_master_reverb_levels(drv, 0, &dry, &wet);
    try testing.expectApproxEqAbs(@as(f32, 1.0), wet, 0.0001); // unchanged from UNDERWATER
}

test "AIL_sample_3D_distances round-trips via the S3D struct (uninitialized too)" {
    const drv = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer drv.deinit();
    const s = try openmiles.Sample.init(drv); // not loaded/initialized
    defer s.deinit();

    var maxd: f32 = -1;
    var mind: f32 = -1;
    var atten: i32 = -1;
    // Fresh defaults match wavefile.cpp AIL_init_sample: max 200, min 1, atten 0.
    api_v7.AIL_sample_3D_distances(s, &maxd, &mind, &atten);
    try testing.expectApproxEqAbs(@as(f32, 200.0), maxd, 0.001);
    try testing.expectApproxEqAbs(@as(f32, 1.0), mind, 0.001);
    try testing.expectEqual(@as(i32, 0), atten);

    // Round-trip on an uninitialized sample (previously returned 0/0).
    api_v7.AIL_set_sample_3D_distances(s, 100.0, 5.0, 1);
    api_v7.AIL_sample_3D_distances(s, &maxd, &mind, &atten);
    try testing.expectApproxEqAbs(@as(f32, 100.0), maxd, 0.001);
    try testing.expectApproxEqAbs(@as(f32, 5.0), mind, 0.001);
    try testing.expectEqual(@as(i32, 1), atten);

    // SDK swaps the pair when min > max so min_dist <= max_dist holds.
    api_v7.AIL_set_sample_3D_distances(s, 10.0, 50.0, 0); // max=10 < min=50 -> swap
    api_v7.AIL_sample_3D_distances(s, &maxd, &mind, &atten);
    try testing.expectApproxEqAbs(@as(f32, 50.0), maxd, 0.001);
    try testing.expectApproxEqAbs(@as(f32, 10.0), mind, 0.001);

    // A non-finite bound has no order: it must not store verbatim for the
    // getter (NaN fails the swap comparison both ways). Each axis keeps its
    // current bound; the finite axis still applies.
    api_v7.AIL_set_sample_3D_distances(s, std.math.nan(f32), 3.0, 0);
    api_v7.AIL_sample_3D_distances(s, &maxd, &mind, &atten);
    try testing.expect(std.math.isFinite(maxd) and std.math.isFinite(mind));
    try testing.expectApproxEqAbs(@as(f32, 50.0), maxd, 0.001);
    try testing.expectApproxEqAbs(@as(f32, 3.0), mind, 0.001);
    api_v7.AIL_set_sample_3D_distances(s, 80.0, std.math.inf(f32), 0);
    api_v7.AIL_sample_3D_distances(s, &maxd, &mind, &atten);
    try testing.expect(std.math.isFinite(maxd) and std.math.isFinite(mind));
    try testing.expectApproxEqAbs(@as(f32, 80.0), maxd, 0.001);
    try testing.expectApproxEqAbs(@as(f32, 3.0), mind, 0.001);
}

test "AIL_ftoa never emits non-finite text" {
    // "{d}" of Inf/NaN is "inf"/"nan": text a downstream numeric parse reads
    // back as a non-finite float. A non-finite input formats as 0 instead.
    var buf: [32]u8 = undefined;
    const inf_p = api_v8.AIL_ftoa(std.math.inf(f32), &buf) orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("0", std.mem.span(@as([*:0]u8, @ptrCast(inf_p))));
    const nan_p = api_v8.AIL_ftoa(std.math.nan(f32), &buf) orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("0", std.mem.span(@as([*:0]u8, @ptrCast(nan_p))));
    const neg_p = api_v8.AIL_ftoa(-std.math.inf(f32), &buf) orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("0", std.mem.span(@as([*:0]u8, @ptrCast(neg_p))));
    // Finite values are untouched.
    const fin_p = api_v8.AIL_ftoa(1.5, &buf) orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("1.5", std.mem.span(@as([*:0]u8, @ptrCast(fin_p))));
    // "{d}" needs 39 chars for floatMax(f32) (47 for the smallest
    // subnormal), past this 32-byte buffer: the scientific retry must
    // still produce the value's text, not "".
    const max_p = api_v8.AIL_ftoa(std.math.floatMax(f32), &buf) orelse return error.TestUnexpectedResult;
    const max_s = std.mem.span(@as([*:0]u8, @ptrCast(max_p)));
    try testing.expect(max_s.len > 0);
    try testing.expectApproxEqAbs(@as(f32, std.math.floatMax(f32)), std.fmt.parseFloat(f32, max_s) catch return error.TestUnexpectedResult, 1e30);
    const tiny_p = api_v8.AIL_ftoa(std.math.floatTrueMin(f32), &buf) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(f32, std.math.floatTrueMin(f32)), std.fmt.parseFloat(f32, std.mem.span(@as([*:0]u8, @ptrCast(tiny_p)))) catch return error.TestUnexpectedResult);
}

test "AIL_3D_sample_distances round-trips max/min in header param order" {
    // Mss.h: AIL_set_3D_sample_distances(S, max_dist, min_dist) and the getter
    // AIL_3D_sample_distances(S, *max_dist, *min_dist): max first, min second.
    const drv = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer drv.deinit();
    const s3p = api_3d.AIL_allocate_3D_sample_handle(drv) orelse return error.AllocFailed;
    defer api_3d.AIL_release_3D_sample_handle(s3p);
    const s3: *openmiles.Sample3D = @ptrCast(@alignCast(s3p));

    api_3d.AIL_set_3D_sample_distances(s3p, 100.0, 5.0); // max=100, min=5
    var max_d: f32 = -1;
    var min_d: f32 = -1;
    api_3d.AIL_3D_sample_distances(s3, &max_d, &min_d);
    try testing.expectEqual(@as(f32, 100.0), max_d);
    try testing.expectEqual(@as(f32, 5.0), min_d);

    api_3d.AIL_3D_sample_distances(null, &max_d, &min_d); // null: no write/crash
    try testing.expectEqual(@as(f32, 100.0), max_d);
}

test "AIL_(set_)3D_sample_distances_v5 applies max/min and zeroes the extra slots" {
    // The v5 @20 ABI carries two extra distance-model slots the v6 form
    // lacks. The v5 getter must still write max/min (in v6 order) and
    // zero a3/a4, and the float-distances spellings must route to the
    // same pair: a swapped max/min or a stale a3 would send a v5 game's
    // falloff model wrong slots while looking like a successful call.
    const drv = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer drv.deinit();
    const s3p = api_3d.AIL_allocate_3D_sample_handle(drv) orelse return error.AllocFailed;
    defer api_3d.AIL_release_3D_sample_handle(s3p);
    const s3: *openmiles.Sample3D = @ptrCast(@alignCast(s3p));

    api_3d.AIL_set_3D_sample_distances_v5(s3p, 100.0, 5.0, 7.0, 9.0); // max=100, min=5
    var max_d: f32 = -1;
    var min_d: f32 = -1;
    var a3: f32 = -1;
    var a4: f32 = -1;
    api_3d.AIL_3D_sample_distances_v5(s3, &max_d, &min_d, &a3, &a4);
    try testing.expectEqual(@as(f32, 100.0), max_d);
    try testing.expectEqual(@as(f32, 5.0), min_d);
    try testing.expectEqual(@as(f32, 0.0), a3);
    try testing.expectEqual(@as(f32, 0.0), a4);

    // The *_float_distances spellings share the implementation.
    api_3d.AIL_set_3D_sample_float_distances_v5(s3p, 80.0, 4.0, 0.0, 0.0);
    max_d = -1;
    min_d = -1;
    a3 = -1;
    a4 = -1;
    api_3d.AIL_3D_sample_float_distances_v5(s3, &max_d, &min_d, &a3, &a4);
    try testing.expectEqual(@as(f32, 80.0), max_d);
    try testing.expectEqual(@as(f32, 4.0), min_d);
    try testing.expectEqual(@as(f32, 0.0), a3);
    try testing.expectEqual(@as(f32, 0.0), a4);

    // Null handle: extras zeroed, max/min untouched.
    max_d = 100.0;
    min_d = 5.0;
    a3 = -1;
    a4 = -1;
    api_3d.AIL_3D_sample_distances_v5(null, &max_d, &min_d, &a3, &a4);
    try testing.expectEqual(@as(f32, 100.0), max_d);
    try testing.expectEqual(@as(f32, 5.0), min_d);
    try testing.expectEqual(@as(f32, 0.0), a3);
    try testing.expectEqual(@as(f32, 0.0), a4);
}

test "Sample3D loadFromMemory and start stop lifecycle" {
    const allocator = testing.allocator;
    const driver = try openmiles.DigitalDriver.init(allocator, 44100, 16, 2);
    defer driver.deinit();

    const s = try openmiles.Sample3D.init(driver);
    defer s.deinit();

    const wav = try zeroWav(allocator);
    defer allocator.free(wav);

    try s.loadFromMemory(wav, true);
    try testing.expect(s.is_initialized);
    try testing.expectEqual(openmiles.SampleStatus.done, s.status()); // loaded, never played -> SMP_DONE

    s.start();
    try testing.expectEqual(openmiles.SampleStatus.playing, s.status());

    s.stop();
    try testing.expectEqual(openmiles.SampleStatus.stopped, s.status());

    s.start();
    s.end();
    try testing.expectEqual(openmiles.SampleStatus.done, s.status());
}

test "Sample3D pause and resume lifecycle" {
    const allocator = testing.allocator;
    const driver = try openmiles.DigitalDriver.init(allocator, 44100, 16, 2);
    defer driver.deinit();

    const s = try openmiles.Sample3D.init(driver);
    defer s.deinit();

    const wav = try zeroWav(allocator);
    defer allocator.free(wav);

    try s.loadFromMemory(wav, true);

    s.start();
    try testing.expectEqual(openmiles.SampleStatus.playing, s.status());

    s.pause();
    try testing.expect(s.is_paused.load(.acquire));

    s.resumePlayback();
    try testing.expect(!s.is_paused.load(.acquire));
}

test "Sample3D getOffset and getLength return 0 when uninitialized" {
    const allocator = testing.allocator;
    const driver = try openmiles.DigitalDriver.init(allocator, 44100, 16, 2);
    defer driver.deinit();

    const s = try openmiles.Sample3D.init(driver);
    defer s.deinit();

    try testing.expectEqual(@as(u32, 0), s.getOffset());
    try testing.expectEqual(@as(u32, 0), s.getLength());
}

test "Sample setLoopBlock stores frame boundaries" {
    const allocator = testing.allocator;
    const driver = try openmiles.DigitalDriver.init(allocator, 44100, 16, 2);
    defer driver.deinit();

    const sample = try openmiles.Sample.init(driver);
    defer sample.deinit();

    const wav = try zeroWav(allocator);
    defer allocator.free(wav);

    try sample.loadFromMemory(wav, true);

    // The fixture is a 4410-byte 8-bit mono WAV, so a frame is one byte and the
    // byte offsets divide through unchanged. Storing the offsets unscaled, or
    // scaling by the wrong bytes-per-frame, passes a "> 0" check.
    sample.setLoopBlock(100, 1000);
    try testing.expectEqual(@as(u64, 100), sample.loop_start_frame);
    try testing.expectEqual(@as(u64, 1000), sample.loop_end_frame);

    sample.setLoopBlock(0, -1);
    try testing.expectEqual(@as(u64, 0), sample.loop_start_frame);
    try testing.expectEqual(@as(u64, 0), sample.loop_end_frame);
}

test "a loop block that spans no whole frame plays through instead of cutting off" {
    // An 8-bit mono sample is one byte a frame, so a block with both ends in
    // one frame is impossible there; on 16-bit, 100..101 is two ends inside
    // frame 50. Handed to the engine as a loop point, that truncates the play
    // range to frame 50, so the sound stops as soon as it starts.
    const allocator = testing.allocator;
    const driver = try openmiles.DigitalDriver.init(allocator, 44100, 16, 2);
    defer driver.deinit();

    const sample = try openmiles.Sample.init(driver);
    defer sample.deinit();

    const wav = try openmiles.buildWavFromPcm(allocator, &@as([4410]u8, @splat(0)), 1, 44100, 16);
    defer allocator.free(wav);

    try sample.loadFromMemory(wav, true);

    sample.setLoopBlock(100, 101);
    try testing.expectEqual(@as(u64, 50), sample.loop_start_frame);
    try testing.expectEqual(@as(u64, 0), sample.loop_end_frame);

    // A later well-formed block still loops, so the fallback is per call and
    // not a one-way latch on the handle.
    sample.setLoopBlock(400, 4000);
    try testing.expect(sample.loop_end_frame > sample.loop_start_frame);
}

test "Sample setPosition on initialized sample" {
    const allocator = testing.allocator;
    const driver = try openmiles.DigitalDriver.init(allocator, 44100, 16, 2);
    defer driver.deinit();

    const sample = try openmiles.Sample.init(driver);
    defer sample.deinit();

    const wav = try zeroWav(allocator);
    defer allocator.free(wav);

    try sample.loadFromMemory(wav, true);

    sample.setPosition(0);
    try testing.expectEqual(@as(u32, 0), sample.getPosition());
}

test "Redbook tracks returns 0 with no disc" {
    const allocator = testing.allocator;
    const rb = try openmiles.Redbook.init(allocator);
    defer rb.deinit();

    try testing.expectEqual(@as(u32, 0), api_redbook.AIL_redbook_tracks(rb));
}

test "Sample3D setLoopBlock stores frame boundaries" {
    const allocator = testing.allocator;
    const driver = try openmiles.DigitalDriver.init(allocator, 44100, 16, 2);
    defer driver.deinit();

    const s = try openmiles.Sample3D.init(driver);
    defer s.deinit();

    s.setLoopBlock(0, -1);
    try testing.expectEqual(@as(u64, 0), s.loop_start_frame);
    try testing.expectEqual(@as(u64, 0), s.loop_end_frame);

    // An unloaded 3D handle has no decoder, so it falls back to 16-bit stereo:
    // 4 bytes per frame, and the byte offsets have to divide through it.
    s.setLoopBlock(100, 1000);
    try testing.expectEqual(@as(u64, 25), s.loop_start_frame);
    try testing.expectEqual(@as(u64, 250), s.loop_end_frame);
}

test "Sample3D loadFromPcm initializes sample" {
    const allocator = testing.allocator;
    const driver = try openmiles.DigitalDriver.init(allocator, 44100, 16, 2);
    defer driver.deinit();

    const s = try openmiles.Sample3D.init(driver);
    defer s.deinit();

    const pcm: [4410]u8 = @splat(0);
    try s.loadFromPcm(&pcm, 1, 44100, 8);
    try testing.expect(s.is_initialized);
    try testing.expectEqual(openmiles.SampleStatus.done, s.status()); // loaded, never played -> SMP_DONE
}

test "Sequence setVolume boundary values" {
    const allocator = testing.allocator;
    const driver = try openmiles.MidiDriver.init(allocator);
    defer driver.deinit();

    const seq = try openmiles.Sequence.init(driver);
    defer seq.deinit();

    seq.setVolume(127, 0);
    try testing.expectEqual(@as(i32, 127), seq.getVolume());

    seq.setVolume(-1, 0);
    try testing.expectEqual(@as(i32, 0), seq.getVolume());
}

test "Sequence repeated faded setVolume does not re-arm the fade" {
    const allocator = testing.allocator;
    const driver = try openmiles.MidiDriver.init(allocator);
    defer driver.deinit();

    const seq = try openmiles.Sequence.init(driver);
    defer seq.deinit();

    seq.setVolume(64, 1000);
    // A duplicate delivery of the same faded set must not re-arm the fade
    // from the now-current volume over the full duration again.
    seq.setVolume(64, 1000);
    try testing.expectEqual(@as(i32, 64), seq.getVolume());
    try testing.expect(seq.volume_fade_key.load(.acquire) != 0);

    // A different duration is a new request and re-arms.
    seq.setVolume(64, 500);
    try testing.expectEqual(@as(u64, (@as(u64, 500) << 32) | 64), seq.volume_fade_key.load(.acquire));

    // An instant set clears the fade record, so the next faded set arms.
    seq.setVolume(64, 0);
    try testing.expectEqual(@as(u64, 0), seq.volume_fade_key.load(.acquire));
}

// DLS/XMI container split-join (AIL_find_DLS / AIL_extract_DLS / AIL_merge_*).

// Minimal but well-formed XMIDI image: FORM/XDIR group followed by CAT /XMID.
const test_xmi = [_]u8{
    'F', 'O', 'R', 'M', 0x00, 0x00, 0x00, 0x0E, // FORM, BE body=14
    'X', 'D', 'I', 'R',
    'I', 'N', 'F', 'O', 0x00, 0x00, 0x00, 0x02, 0xAA, 0xBB, // INFO chunk (2 bytes)
    'C', 'A', 'T', ' ', 0x00, 0x00, 0x00, 0x08, // CAT, BE body=8
    'X', 'M', 'I', 'D', 0x01, 0x02, 0x03, 0x04, // XMID + 4 payload bytes
}; // total = 38

// Minimal DLS RIFF with a colh chunk reporting 3 instruments.
const test_dls = [_]u8{
    'R', 'I', 'F', 'F', 0x10, 0x00, 0x00, 0x00, // RIFF, LE body=16
    'D', 'L', 'S', ' ',
    'c', 'o', 'l', 'h', 0x04, 0x00, 0x00, 0x00, 0x03, 0x00, 0x00, 0x00, // 3 instruments
}; // total = 24

test "dls_container xmiImageSize spans FORM+CAT groups" {
    try testing.expectEqual(@as(usize, 38), openmiles.dls_container.xmiImageSize(&test_xmi));
    try testing.expectEqual(@as(usize, 38), openmiles.dls_container.xmiImageSizePtr(&test_xmi));

    // A bare FORM XMID is the whole image: trailing CAT-like bytes are not
    // folded in, in either walker. (The slice walker folded them; the
    // pointer walker did not.)
    const bare = "FORM" ++ "\x00\x00\x00\x04" ++ "XMID" ++ "CAT " ++ "\x00\x00\x00\x08" ++ "XMID" ++ "1234";
    try testing.expectEqual(@as(usize, 12), openmiles.dls_container.xmiImageSize(bare));
    try testing.expectEqual(@as(usize, 12), openmiles.dls_container.xmiImageSizePtr(bare.ptr));

    // A track claiming bytes past the buffer was not measured: the slice
    // walker answers 0, not the whole buffer (which would swallow a
    // trailing DLS bank as music).
    const truncated_track = "MThd" ++ "\x00\x00\x00\x06" ++ "\x00\x01" ++ "\x00\x01" ++ "\x01\xE0" ++ "MTrk" ++ "\x00\x00\x00\x64" ++ "1234";
    try testing.expectEqual(@as(usize, 0), openmiles.dls_container.xmiImageSize(truncated_track));
}

test "a MIDI header with zero division is refused, not timed at infinity" {
    // Division (ticks per beat) 0 with a note-on track: upstream tml
    // admitted it (`num_tracks <= 0 && division <= 0`) and divided by
    // zero for milliseconds-per-tick, whose NaN cast to int is
    // undefined (aborts in Debug/sanitizer builds). The load refuses.
    const driver = try openmiles.MidiDriver.init(testing.allocator);
    defer driver.deinit();
    const seq = try openmiles.Sequence.init(driver);
    defer seq.deinit();
    const zero_div = "MThd" ++ "\x00\x00\x00\x06" ++ "\x00\x00" ++ "\x00\x01" ++ "\x00\x00" ++ "MTrk" ++ "\x00\x00\x00\x04" ++ "\x00\x90\x3C\x64";
    try testing.expectError(error.MidiLoadFailed, seq.loadMidi(zero_div, 0));
    // Zero tracks is refused too: no timing-bearing file names no events.
    const zero_trk = "MThd" ++ "\x00\x00\x00\x06" ++ "\x00\x00" ++ "\x00\x00" ++ "\x00\x78";
    try testing.expectError(error.MidiLoadFailed, seq.loadMidi(zero_trk, 0));
}

test "dls_container splits a merged XMI+DLS image" {
    const merged = test_xmi ++ test_dls;
    const dls = openmiles.dls_container.findDls(&merged) orelse return error.NoDls;
    try testing.expectEqual(@as(usize, 24), dls.len);
    try testing.expectEqual(@as(usize, 38), @intFromPtr(dls.ptr) - @intFromPtr(&merged[0]));

    const xmi = openmiles.dls_container.findXmi(&merged) orelse return error.NoXmi;
    try testing.expectEqual(@as(usize, 38), xmi.len);
}

test "dls_container DLS-only and XMI-only images" {
    try testing.expect(openmiles.dls_container.findDls(&test_xmi) == null);
    try testing.expect(openmiles.dls_container.findXmi(&test_dls) == null);
    const d = openmiles.dls_container.findDls(&test_dls) orelse return error.NoDls;
    try testing.expectEqual(@as(usize, 24), d.len);
}

test "AIL_list_DLS reads a lying header for the size but not past the scan window" {
    const mem = @import("api/memory.zig");
    // The bank header declares far more than the buffer holds, which is what a
    // hostile DLS image looks like: the size is reported to the caller, but the
    // colh scan stays inside a window the ABI's length-less pointer can support.
    var img: [256]u8 = undefined;
    @memset(&img, 0);
    @memcpy(img[0..4], "RIFF");
    std.mem.writeInt(u32, img[4..8], 0xFFFF_FFF0, .little);
    @memcpy(img[8..12], "sfbk");
    // colh near the front: a real bank puts it there, and it must still be found.
    @memcpy(img[12..16], "colh");
    std.mem.writeInt(u32, img[16..20], 4, .little);
    std.mem.writeInt(u32, img[20..24], 7, .little);

    var lst: ?*anyopaque = null;
    var lsz: u32 = 0;
    try testing.expectEqual(@as(i32, 1), api_dls.AIL_list_DLS(&img, &lst, &lsz, 0, null));
    defer if (lst) |p| mem.AIL_mem_free_lock(p);
    // The in-window colh count is read and reported with the declared size
    // clamped to the 256 MiB image cap: a bare lsz > 0 would pass a listing
    // that reported the lying size verbatim, or 0 instruments here.
    try testing.expectEqual(@as(u32, 47), lsz);
    try testing.expectEqualStrings("DLS\nDLS bank: 268435456 bytes, 7 instrument(s)\n", std.mem.span(@as([*:0]const u8, @ptrCast(lst.?))));

    // The same bank with colh pushed past the scan window is not read: the
    // listing reports no instruments rather than walking off the caller's buffer.
    var far: [128 * 1024 + 64]u8 = undefined;
    @memset(&far, 0);
    @memcpy(far[0..4], "RIFF");
    std.mem.writeInt(u32, far[4..8], 0xFFFF_FFF0, .little);
    @memcpy(far[8..12], "sfbk");
    const far_colh = 128 * 1024 + 16;
    @memcpy(far[far_colh..][0..4], "colh");
    std.mem.writeInt(u32, far[far_colh + 4 ..][0..4], 4, .little);
    std.mem.writeInt(u32, far[far_colh + 8 ..][0..4], 99, .little);

    var lst2: ?*anyopaque = null;
    var lsz2: u32 = 0;
    try testing.expectEqual(@as(i32, 1), api_dls.AIL_list_DLS(&far, &lst2, &lsz2, 0, null));
    defer if (lst2) |p| mem.AIL_mem_free_lock(p);
    const text = std.mem.span(@as([*:0]const u8, @ptrCast(lst2.?)));
    try testing.expect(std.mem.indexOf(u8, text, "0 instrument") != null);
}

// Double-buffered streaming source (AIL_load_sample_buffer ping-pong).

const StreamTestCtx = struct {
    eob_count: u32 = 0,
    last_idx: i32 = -1,
    last_len: u32 = 0,
    // The address the app submitted, so a drain can be checked against the
    // bytes the app still owns rather than against a bare count.
    last_addr: ?*anyopaque = null,
};

fn streamTestHook(ctx: ?*anyopaque, idx: i32, len: u32, addr: ?*anyopaque) void {
    const c: *StreamTestCtx = @ptrCast(@alignCast(ctx.?));
    c.eob_count += 1;
    c.last_idx = idx;
    c.last_len = len;
    c.last_addr = addr;
}

test "StreamSource ping-pongs two buffers and fires EOB on drain" {
    var ctx = StreamTestCtx{};
    var ss: openmiles.StreamSource = undefined;
    try ss.init(16, 2, 44100, streamTestHook, &ctx); // 16-bit stereo → 4 bytes/frame
    defer ss.deinit();

    const buf_a = [_]u8{ 1, 2, 3, 4, 5, 6, 7, 8 }; // 2 frames
    const buf_b = [_]u8{ 11, 12, 13, 14, 15, 16, 17, 18 }; // 2 frames
    _ = ss.loadBuffer(0, &buf_a, buf_a.len);
    _ = ss.loadBuffer(1, &buf_b, buf_b.len);
    try testing.expectEqual(@as(i32, -1), ss.bufferReady()); // both full

    var out: [16]u8 = undefined; // 4 frames
    var read: u64 = 0;
    const r = openmiles.ma.ma_data_source_read_pcm_frames(&ss.base, &out, 4, &read);
    try testing.expectEqual(openmiles.ma.MA_SUCCESS, r);
    try testing.expectEqual(@as(u64, 4), read);
    try testing.expectEqualSlices(u8, &buf_a, out[0..8]);
    try testing.expectEqualSlices(u8, &buf_b, out[8..16]);
    // Buffer 0 drained mid-read → EOB(0) fired once, slot 0 now free.
    try testing.expectEqual(@as(u32, 1), ctx.eob_count);
    try testing.expectEqual(@as(i32, 0), ctx.last_idx);
    try testing.expectEqual(@as(i32, 0), ss.bufferReady());
}

// miniaudio reports MA_AT_END on the read that yields 0 frames, so a source is
// drained in a loop until it says so; the return value is the frame count read.
fn drainToEnd(ss: *openmiles.StreamSource, out: []u8, bytes_per_frame: u64) !u64 {
    var total: u64 = 0;
    var guard: u32 = 0;
    while (guard < 8) : (guard += 1) {
        var read: u64 = 0;
        const r = openmiles.ma.ma_data_source_read_pcm_frames(&ss.base, out[@intCast(total * bytes_per_frame)..].ptr, bytes_per_frame - total, &read);
        total += read;
        if (r == openmiles.ma.MA_AT_END) return total;
        if (read == 0) return error.StreamNeverSignalledEnd;
    }
    return error.StreamNeverSignalledEnd;
}

test "StreamSource zero-length buffer signals end of stream" {
    var ss: openmiles.StreamSource = undefined;
    try ss.init(16, 2, 44100, null, null);
    defer ss.deinit();

    const buf_a = [_]u8{ 1, 2, 3, 4, 5, 6, 7, 8 }; // 2 frames
    _ = ss.loadBuffer(0, &buf_a, buf_a.len);
    _ = ss.loadBuffer(1, null, 0); // EOF marker

    // Total decoded frames must be exactly buf_a's 2 before EOF.
    var out: [16]u8 = undefined;
    const total = try drainToEnd(&ss, &out, 4);
    try testing.expectEqual(@as(u64, 2), total);
    try testing.expectEqualSlices(u8, &buf_a, out[0..8]);
}

test "StreamSource underrun emits silence and keeps playing" {
    var ss: openmiles.StreamSource = undefined;
    try ss.init(16, 1, 22050, null, null); // 16-bit mono → 2 bytes/frame
    defer ss.deinit();

    const buf_a = [_]u8{ 9, 9 }; // 1 frame
    _ = ss.loadBuffer(0, &buf_a, buf_a.len);

    var out: [8]u8 = @splat(0xAA); // request 4 frames, only 1 available
    var read: u64 = 0;
    const r = openmiles.ma.ma_data_source_read_pcm_frames(&ss.base, &out, 4, &read);
    try testing.expectEqual(openmiles.ma.MA_SUCCESS, r); // starved, not ended
    try testing.expectEqual(@as(u64, 4), read); // padded with silence
    try testing.expectEqualSlices(u8, &buf_a, out[0..2]);
    try testing.expectEqualSlices(u8, &@as([6]u8, @splat(0)), out[2..8]); // silence
}

// A buffer whose length is not whole frames must still drain: the trailing
// bytes are not a frame and cannot be completed from the next submission, so
// they are dropped and the slot fires EOB and moves on. (A sub-frame
// remainder left `avail` nonzero with 0 whole frames, so every read broke
// out and the sample never reached EOS.)
test "StreamSource drains a buffer ending mid-frame" {
    var ctx = StreamTestCtx{};
    var ss: openmiles.StreamSource = undefined;
    try ss.init(16, 2, 44100, streamTestHook, &ctx); // 16-bit stereo → 4 bytes/frame
    defer ss.deinit();

    // 2 whole frames plus 3 stray bytes.
    const buf_a = [_]u8{ 1, 2, 3, 4, 5, 6, 7, 8, 0xEE, 0xEE, 0xEE };
    _ = ss.loadBuffer(0, &buf_a, buf_a.len);
    _ = ss.loadBuffer(1, null, 0); // EOF marker

    var out: [16]u8 = undefined;
    // Reached end of stream instead of wedging, and the 2 whole frames survived.
    const total = try drainToEnd(&ss, &out, 4);
    try testing.expectEqual(@as(u64, 2), total);
    try testing.expectEqualSlices(u8, buf_a[0..8], out[0..8]);
    try testing.expectEqual(@as(u32, 1), ctx.eob_count);
    try testing.expectEqual(@as(i32, 0), ctx.last_idx);
}

// The configured ring depth (AIL_set_sample_buffer_count, 2..8) must be
// honored by the transport: a 4-deep ring stores and drains slots 0..3 in
// order, firing EOB per drain. (Regression: a fixed ping-pong transport
// dropped submissions to slot >= 2 while the loader reported success.)
test "StreamSource honors a 4-slot ring end to end" {
    var ctx = StreamTestCtx{};
    var ss: openmiles.StreamSource = undefined;
    try ss.init(16, 2, 44100, streamTestHook, &ctx); // 16-bit stereo → 4 bytes/frame
    defer ss.deinit();
    ss.setSlotCount(4); // the public path the driver's buffer-count setter uses

    const buf_a = [_]u8{ 1, 2, 3, 4 }; // 1 frame each
    const buf_b = [_]u8{ 5, 6, 7, 8 };
    const buf_c = [_]u8{ 9, 10, 11, 12 };
    const buf_d = [_]u8{ 13, 14, 15, 16 };
    _ = ss.loadBuffer(0, &buf_a, buf_a.len);
    _ = ss.loadBuffer(1, &buf_b, buf_b.len);
    _ = ss.loadBuffer(2, &buf_c, buf_c.len);
    _ = ss.loadBuffer(3, &buf_d, buf_d.len);
    try testing.expectEqual(@as(i32, -1), ss.bufferReady()); // ring full

    var out: [20]u8 = @splat(0xAA); // request 5 frames; only 4 are queued
    var read: u64 = 0;
    const r = openmiles.ma.ma_data_source_read_pcm_frames(&ss.base, &out, 5, &read);
    try testing.expectEqual(openmiles.ma.MA_SUCCESS, r); // underrun, not ended
    try testing.expectEqual(@as(u64, 5), read); // 5th frame padded with silence
    try testing.expectEqualSlices(u8, &buf_a, out[0..4]);
    try testing.expectEqualSlices(u8, &buf_b, out[4..8]);
    try testing.expectEqualSlices(u8, &buf_c, out[8..12]);
    try testing.expectEqualSlices(u8, &buf_d, out[12..16]);
    try testing.expectEqualSlices(u8, &@as([4]u8, @splat(0)), out[16..20]);
    // Every drain fired its hook, in ring order.
    try testing.expectEqual(@as(u32, 4), ctx.eob_count);
    try testing.expectEqual(@as(i32, 3), ctx.last_idx);
    // All four slots are free again.
    try testing.expectEqual(@as(i32, 0), ss.bufferReady());
}

// A buffer submitted to loadBuffer twice must leave the ring as one
// submission left it: the queued samples play and their EOB fires once.
// Overwriting an occupied slot drops them without an EOB, truncating a
// retried feed's stream.
test "StreamSource a repeated submit into a live slot keeps the first buffer" {
    var ctx = StreamTestCtx{};
    var ss: openmiles.StreamSource = undefined;
    try ss.init(16, 2, 44100, streamTestHook, &ctx); // 16-bit stereo → 4 bytes/frame
    defer ss.deinit();

    const buf_a = [_]u8{ 1, 2, 3, 4, 5, 6, 7, 8 }; // 2 frames
    const buf_b = [_]u8{ 9, 9, 9, 9, 9, 9, 9, 9 }; // the repeat
    _ = ss.loadBuffer(0, &buf_a, buf_a.len);
    // The repeat is reported, not taken: the caller has to learn that its
    // submission was dropped.
    try testing.expect(!ss.loadBuffer(0, &buf_b, buf_b.len));
    // The repeat did not free the slot, and did not replace the queued data:
    // the other slot is still the only one the app may fill.
    try testing.expectEqual(@as(i32, 1), ss.bufferReady());

    var out: [16]u8 = undefined;
    var read: u64 = 0;
    // 4 frames requested: 2 from buf_a, then the drain, then underrun padding.
    const r = openmiles.ma.ma_data_source_read_pcm_frames(&ss.base, &out, 4, &read);
    try testing.expectEqual(openmiles.ma.MA_SUCCESS, r);
    try testing.expectEqual(@as(u64, 4), read);
    try testing.expectEqualSlices(u8, &buf_a, out[0..8]);
    try testing.expectEqualSlices(u8, &@as([8]u8, @splat(0)), out[8..16]);
    try testing.expectEqual(@as(u32, 1), ctx.eob_count);
    try testing.expectEqual(@as(i32, 0), ctx.last_idx);
    try testing.expectEqual(@as(u32, buf_a.len), ctx.last_len);
    // The hook must return the address the app submitted, the buffer it now
    // owns again; returning the repeat would make it free the wrong one.
    try testing.expectEqualSlices(u8, &buf_a, @as([*]const u8, @ptrCast(ctx.last_addr.?))[0..buf_a.len]);
    // Drained: the slot is free again and takes a new buffer, which plays.
    try testing.expectEqual(@as(i32, 0), ss.bufferReady());
    _ = ss.loadBuffer(0, &buf_b, buf_b.len);
    var out2: [16]u8 = undefined;
    var read2: u64 = 0;
    const r2 = openmiles.ma.ma_data_source_read_pcm_frames(&ss.base, &out2, 4, &read2);
    try testing.expectEqual(openmiles.ma.MA_SUCCESS, r2);
    try testing.expectEqual(@as(u64, 4), read2);
    try testing.expectEqualSlices(u8, &buf_b, out2[0..8]);
    try testing.expectEqual(@as(u32, 2), ctx.eob_count);
}

// --- MSS v8/v9 implemented utilities ----------------------------------------

test "AIL_quick_set_volume: S32 0..127 form vs F32 0..1 form (version split)" {
    const drv = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer drv.deinit();
    const s = try openmiles.Sample.init(drv);
    defer s.deinit();
    // S32 form (exported through 6.1): volume/extravol are 0..127.
    // 64 scaled by extravol 127/127 -> 64.
    api_quick.AIL_quick_set_volume(s, 64, 127);
    try testing.expectEqual(@as(i32, 64), s.original_volume);
    // F32 form (6.2+, the quick_set_volume_f32 backing): volume/extravol are 0..1.
    // 0.5 * 1.0 -> 0.5*127 = 63.5, rounded to 64.
    api_quick.AIL_quick_set_volume_f32(s, 0.5, 1.0);
    try testing.expectEqual(@as(i32, 64), s.original_volume);
    // F32 clamps to 0..1, so an out-of-range 2.0 saturates to full (127), not
    // the bit-reinterpreted garbage the S32 path would make of a float.
    api_quick.AIL_quick_set_volume_f32(s, 2.0, 1.0);
    try testing.expectEqual(@as(i32, 127), s.original_volume);
}

test "v8 AIL_mem in-memory stream round-trips" {
    const m = api_v8.AIL_mem_create() orelse return error.NoMem;
    defer _ = api_v8.AIL_mem_close(m, null, null);
    var src = "hello world".*;
    try testing.expectEqual(@as(i32, 11), api_v8.AIL_mem_write(m, &src, 11));
    try testing.expectEqual(@as(i32, 11), api_v8.AIL_mem_pos(m));
    try testing.expectEqual(@as(i32, 11), api_v8.AIL_mem_size(m));
    try testing.expectEqual(@as(i32, 0), api_v8.AIL_mem_seek(m, 0));
    var dst: [16]u8 = undefined;
    try testing.expectEqual(@as(i32, 11), api_v8.AIL_mem_read(m, &dst, 11));
    try testing.expectEqualSlices(u8, "hello world", dst[0..11]);
    // Read past end returns 0; write past capacity truncates + flags error.
    try testing.expectEqual(@as(i32, 0), api_v8.AIL_mem_read(m, &dst, 8));
}

test "AIL_mem_close returns S32 1 and hands back the buffer + size (SDK)" {
    // SDK (miscutil.cpp): S32 return, 1 on success; *size and *buf are filled.
    const m = api_v8.AIL_mem_create() orelse return error.NoMem;
    var src = "payload!".*;
    try testing.expectEqual(@as(i32, 8), api_v8.AIL_mem_write(m, &src, 8));
    var data: ?*anyopaque = null;
    var size: u32 = 0;
    try testing.expectEqual(@as(i32, 1), api_v8.AIL_mem_close(m, &data, &size)); // S32 success
    try testing.expectEqual(@as(u32, 8), size);
    try testing.expect(data != null);
    const got: [*]const u8 = @ptrCast(data.?);
    try testing.expectEqualSlices(u8, "payload!", got[0..8]);
    std.c.free(data); // AIL_mem_close hands back a malloc'd copy
    // SDK: a NULL handle returns 1 and writes nothing (the body is `if (m)`).
    var d2: ?*anyopaque = @ptrFromInt(0xABCD);
    var s2: u32 = 0xDEAD;
    try testing.expectEqual(@as(i32, 1), api_v8.AIL_mem_close(null, &d2, &s2));
    try testing.expectEqual(@as(?*anyopaque, @ptrFromInt(0xABCD)), d2); // untouched
    try testing.expectEqual(@as(u32, 0xDEAD), s2); // untouched
}

test "v8 AIL_mem_open read-only view" {
    var data = "abcdef".*;
    const m = api_v8.AIL_mem_open(&data, 6) orelse return error.NoMem;
    defer _ = api_v8.AIL_mem_close(m, null, null);
    var dst: [8]u8 = undefined;
    try testing.expectEqual(@as(i32, 3), api_v8.AIL_mem_read(m, &dst, 3));
    try testing.expectEqualSlices(u8, "abc", dst[0..3]);
}

test "v8 AIL_mem views and writes refuse counts past the load bound" {
    // (pointer, size/count) with no extent proof, like Sample.load: a size
    // past the bound is a lying length over a shorter buffer, and slicing,
    // copying, or growing to it reads/writes past the caller's allocation.
    const lying: i32 = @intCast(openmiles.max_file_load_bytes + 1);
    var data = "abcdef".*;
    try testing.expect(api_v8.AIL_mem_open(&data, lying) == null);
    try testing.expect(api_v8.AIL_mem_create_from_existing(&data, lying) == null);
    // An oversized write count transfers nothing and flags the error rather
    // than copying maxInt(i32) bytes out of the caller's 6-byte source.
    const m = api_v8.AIL_mem_create() orelse return error.NoMem;
    defer _ = api_v8.AIL_mem_close(m, null, null);
    try testing.expectEqual(@as(i32, 0), api_v8.AIL_mem_write(m, &data, lying));
    try testing.expectEqual(@as(i32, 1), api_v8.AIL_mem_error(m));
    // An oversized read count transfers nothing, as the write refuses; a
    // clamped copy would still write past a short destination.
    try testing.expectEqual(@as(i32, 0), api_v8.AIL_mem_read(m, &data, lying));
    // An in-bound count still works after the refusal.
    try testing.expectEqual(@as(i32, 6), api_v8.AIL_mem_write(m, &data, 6));
}

test "AIL_find_DLS and AIL_extract_DLS refuse a length past the load bound" {
    // Same lying-length refusal: the split would walk and hand back
    // sub-images reaching past the caller's short buffer.
    const lying: u32 = @intCast(openmiles.max_file_load_bytes + 1);
    var x_out: ?*anyopaque = null;
    var x_len: u32 = 0xFFFF;
    var d_out: ?*anyopaque = null;
    var d_len: u32 = 0xFFFF;
    try testing.expectEqual(@as(i32, 0), api_dls.AIL_find_DLS(&test_dls, lying, &x_out, &x_len, &d_out, &d_len));
    try testing.expect(x_out == null and d_out == null);
    try testing.expectEqual(@as(i32, 0), api_dls.AIL_extract_DLS(&test_dls, lying, &x_out, &x_len, &d_out, &d_len, null));
    try testing.expect(x_out == null and d_out == null);
}

test "AIL_list_MIDI refuses a length past the load bound" {
    var smf: [14]u8 = undefined;
    @memset(&smf, 0);
    @memcpy(smf[0..4], "MThd");
    const lying: u32 = @intCast(openmiles.max_file_load_bytes + 1);
    var lst: ?*anyopaque = @ptrFromInt(0x1234);
    var lsz: u32 = 0xFFFF;
    try testing.expectEqual(@as(i32, 0), api_midi.AIL_list_MIDI(&smf, lying, &lst, &lsz, 0));
    try testing.expectEqual(@as(?*anyopaque, null), lst);
    try testing.expectEqual(@as(u32, 0), lsz);
}

test "AIL_process_digital_audio ignores a source claiming past the load bound" {
    // info.data_len is header-derived with no extent proof: a 16-bit source
    // claiming past the bound would slice that far past the caller's array;
    // the source is omitted and the mix is silent, not a crash.
    var a = [_]i16{ 100, 200 };
    var srcs = [_]openmiles.AILMIXINFO{.{}};
    srcs[0].Info = .{ .format = 1, .bits = 16, .channels = 1, .rate = 8000, .data_len = @intCast(openmiles.max_file_load_bytes + 1), .data_ptr = @ptrCast(&a) };
    var dest: [4]i16 = .{ 0, 0, 0, 0 };
    try testing.expectEqual(@as(i32, 0), api_digital.AIL_process_digital_audio(@ptrCast(&dest), @intCast(dest.len * 2), 8000, 1, 1, @ptrCast(&srcs)));
}

test "AIL_merge_DLS_with_XMI refuses a merged size past the load bound" {
    // Each header alone can claim nearly the bound; together they would
    // allocate and copy twice it out of bare pointers. The refusal fires
    // before either copy, so two short buffers with lying headers prove it.
    var fake_xmi: [38]u8 = undefined;
    @memcpy(&fake_xmi, &test_xmi);
    std.mem.writeInt(u32, fake_xmi[4..8], 0x0FFFFFF0, .big); // FORM body near 256 MiB
    var fake_dls: [24]u8 = undefined;
    @memcpy(&fake_dls, &test_dls);
    std.mem.writeInt(u32, fake_dls[4..8], 0x0FFFFFF0, .little); // RIFF body near 256 MiB
    var merged: ?*anyopaque = @ptrFromInt(0x1234);
    var merged_len: u32 = 0xFFFF;
    try testing.expectEqual(@as(i32, 0), api_dls.AIL_merge_DLS_with_XMI(&fake_xmi, &fake_dls, &merged, &merged_len));
    try testing.expectEqual(@as(?*anyopaque, null), merged);
}

test "v8 case-insensitive string compares" {
    var a = "Hello".*;
    var b = "hELLo".*;
    var c = "World".*;
    try testing.expectEqual(@as(i32, 0), api_v8.AIL_stricmp(&a, &b));
    try testing.expect(api_v8.AIL_stricmp(&a, &c) != 0);
    try testing.expectEqual(@as(i32, 0), api_v8.AIL_strnicmp(&a, &c, 0));
    var d = "HELxx".*;
    try testing.expectEqual(@as(i32, 0), api_v8.AIL_strnicmp(&a, &d, 3));
    try testing.expect(api_v8.AIL_strnicmp(&a, &d, 4) != 0);
    // Identity compare folds more than ASCII: accented case, decomposed
    // spelling, and the Kelvin sign agree with their folded forms, as the
    // event and bank name registries already treat them.
    var e_up = "CAF\u{c9}".*;
    var e_lo = "caf\u{e9}".*;
    var e_dec = "cafe\u{301}".*;
    var kelv = "\u{212a}ick".*;
    var kick = "kick".*;
    try testing.expectEqual(@as(i32, 0), api_v8.AIL_stricmp(&e_up, &e_lo));
    try testing.expectEqual(@as(i32, 0), api_v8.AIL_stricmp(&e_dec, &e_lo));
    try testing.expectEqual(@as(i32, 0), api_v8.AIL_stricmp(&kelv, &kick));
    try testing.expectEqual(@as(i32, 0), api_v8.AIL_strnicmp(&e_up, &e_lo, 5));
    try testing.expect(api_v8.AIL_stricmp(&e_up, &kick) != 0);
}

test "v9 64-bit counters are exact under a virtual clock" {
    // Exact, unlike a bounded poll: "> t0" passes a counter that jumps a
    // second or counts the wrong unit. Under the virtual clock the values are
    // known, so a frozen, backwards, or ms/us-swapped counter fails here, not
    // in a game polling for progress.
    openmiles.useVirtualClock(2 * std.time.ns_per_ms);
    defer openmiles.useRealClock();
    try testing.expectEqual(@as(u64, 0), api_v9.AIL_ms_count64());
    try testing.expectEqual(@as(u64, 0), api_v9.AIL_us_count64());
    openmiles.clock.advance(3 * std.time.ns_per_ms + 250 * std.time.ns_per_us);
    try testing.expectEqual(@as(u64, 3), api_v9.AIL_ms_count64());
    try testing.expectEqual(@as(u64, 3250), api_v9.AIL_us_count64());

    // Conversions: ms -> us ticks and back.
    try testing.expectEqual(@as(u64, 5000), api_v9.AIL_ms_to_time(5));
    try testing.expectEqual(@as(u64, 5), api_v9.AIL_time_to_ms(5000));
    try testing.expectEqual(@as(u64, 0), api_v9.AIL_ms_to_time(0));
    try testing.expectEqual(@as(u64, 0), api_v9.AIL_time_to_ms(0));
    try testing.expectEqual(@as(u64, 999), api_v9.AIL_time_to_ms(999_999));
}

// --- MSS v8 SoundBank loader (synthetic bank) -------------------------------

fn buildSyntheticBank(buf: []u8) usize {
    @memset(buf, 0);
    const w = std.mem.writeInt;
    // Header
    w(u32, buf[0..4], (@as(u32, 'B') << 24) | (@as(u32, 'A') << 16) | (@as(u32, 'N') << 8) | 'K', .little); // Tag
    w(i32, buf[4..8], 8, .little); // Version
    // meta_size filled below
    w(u32, buf[20..24], 0, .little); // events off (count 0)
    w(u32, buf[24..28], 0, .little); // envs
    w(u32, buf[28..32], 0, .little); // presets
    w(u32, buf[32..36], 60, .little); // sounds table at offset 60
    w(u32, buf[40..44], 0, .little); // event_count
    w(u32, buf[44..48], 0, .little); // env_count
    w(u32, buf[48..52], 0, .little); // preset_count
    w(u32, buf[52..56], 2, .little); // sound_count
    @memcpy(buf[56..60], "TST\x00"); // SoundBankName[4]
    // Sounds table (2 AssetEntry, 8 bytes each) at 60
    w(u32, buf[60..64], 76, .little); // Sounds[0].NameOffset
    w(u32, buf[64..68], 0, .little);
    w(u32, buf[68..72], 81, .little); // Sounds[1].NameOffset
    w(u32, buf[72..76], 0, .little);
    // String table
    @memcpy(buf[76..81], "kick\x00");
    @memcpy(buf[81..87], "snare\x00");
    const meta_size: usize = 87;
    w(i32, buf[8..12], @intCast(meta_size), .little);
    return meta_size;
}

test "v8 SoundBank loads and enumerates assets (synthetic)" {
    var img: [128]u8 = undefined;
    const sz = buildSyntheticBank(&img);
    const bank = try openmiles.soundbank.loadFromMemory(testing.allocator, "test.bank", img[0..sz]);
    defer bank.deinit();
    try testing.expectEqual(@as(i32, @intCast(sz)), bank.metaSize());
    try testing.expectEqualStrings("TST", std.mem.span(bank.name()));
    try testing.expectEqual(@as(u32, 2), bank.assetCount(.sounds));
    try testing.expectEqualStrings("kick", std.mem.span(bank.assetName(.sounds, 0).?));
    try testing.expectEqualStrings("snare", std.mem.span(bank.assetName(.sounds, 1).?));
    try testing.expect(bank.assetName(.sounds, 2) == null); // out of range
    try testing.expectEqual(@as(u32, 0), bank.assetCount(.events));
}

test "v8 SoundBank name is terminated when all 4 chars are non-NUL" {
    // SoundBankName[4] is a fixed-width field; a bank using all four bytes must
    // not send the C-string scan past the metadata allocation (over-read).
    var img: [128]u8 = undefined;
    const sz = buildSyntheticBank(&img);
    @memcpy(img[56..60], "ABCD");
    const bank = try openmiles.soundbank.loadFromMemory(testing.allocator, "test.bank", img[0..sz]);
    defer bank.deinit();
    try testing.expectEqualStrings("ABCD", std.mem.span(bank.name()));
}

test "v8 SoundBank rejects non-bank and truncated data" {
    try testing.expectError(error.TooShort, openmiles.soundbank.loadFromMemory(testing.allocator, "x", "short"));
    var img: [128]u8 = undefined;
    const sz = buildSyntheticBank(&img);
    // Corrupt the tag.
    img[0] = 'X';
    try testing.expectError(error.NotABank, openmiles.soundbank.loadFromMemory(testing.allocator, "x", img[0..sz]));
    // Lying sound_count -> asset table escapes meta.
    _ = buildSyntheticBank(&img);
    std.mem.writeInt(u32, img[52..56], 1000, .little);
    try testing.expectError(error.BadAssetTable, openmiles.soundbank.loadFromMemory(testing.allocator, "x", img[0..sz]));
}

test "v9 sample groups operate on samples by id" {
    const drv = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer drv.deinit();
    const a = try openmiles.Sample.init(drv);
    defer a.deinit();
    const b = try openmiles.Sample.init(drv);
    defer b.deinit();
    const c = try openmiles.Sample.init(drv);
    defer c.deinit();
    api_v9.AIL_set_sample_id(a, 5);
    api_v9.AIL_set_sample_id(b, 5);
    api_v9.AIL_set_sample_id(c, 7);
    // Start group 5, re-tagging matched samples to 9.
    api_v9.AIL_start_sample_group(drv, 5, 9);
    try testing.expectEqual(@as(i32, 9), api_v9.AIL_sample_id(a));
    try testing.expectEqual(@as(i32, 9), api_v9.AIL_sample_id(b));
    try testing.expectEqual(@as(i32, 7), api_v9.AIL_sample_id(c)); // untouched
    // A non-matching group id is a no-op.
    api_v9.AIL_stop_sample_group(drv, 1234, 0);
    try testing.expectEqual(@as(i32, 9), api_v9.AIL_sample_id(a));
}

test "AIL_open_stream_by_sample (never_export internal) is a safe null stub" {
    // Undocumented, in no header or reference DLL; no behavior to reproduce.
    // The contract held: it links and returns a defined failure (null) for
    // any args.
    try testing.expectEqual(@as(?*openmiles.Sample, null), api_stream.AIL_open_stream_by_sample(null, null, null, 0));
    var scratch: [4]u8 = .{ 1, 2, 3, 4 };
    const p: *anyopaque = @ptrCast(&scratch);
    try testing.expectEqual(@as(?*openmiles.Sample, null), api_stream.AIL_open_stream_by_sample(p, p, p, -1));
}

test "AIL_decompress_ASI decodes to a WAV (runs the decode loop; align-safe)" {
    const api_rib = @import("api/rib.zig");
    // A real PCM WAV (mono) that miniaudio can decode through the ASI path.
    const pcm: [512]u8 = @splat(0);
    const wav = try openmiles.buildWavFromPcm(testing.allocator, &pcm, 1, 22050, 16);
    defer testing.allocator.free(wav);
    var out_ptr: ?*anyopaque = null;
    var out_size: u32 = 0;
    const rc = api_rib.AIL_decompress_ASI(wav.ptr, @intCast(wav.len), null, &out_ptr, &out_size, null);
    try testing.expectEqual(@as(i32, 1), rc);
    try testing.expect(out_ptr != null and out_size > 0);
    defer std.c.free(out_ptr);
    // Output is a valid 16-bit PCM WAV (the decode loop wrote i16 samples).
    var info: openmiles.AILSOUNDINFO = .{};
    try testing.expect(api_digital.AIL_WAV_info(out_ptr.?, &info) != 0);
    try testing.expectEqual(@as(i32, 1), info.format);
    try testing.expectEqual(@as(i32, 16), info.bits);
}

test "AIL_decompress_ASI keeps the source's channels and rate" {
    const api_rib = @import("api/rib.zig");
    // A mono 22050 Hz ramp: the image comes back mono at 22050 Hz with the
    // same frames, not upmixed and resampled to stereo at 44100 Hz.
    const frames: usize = 2205;
    var pcm: [frames * 2]u8 = undefined;
    for (0..frames) |i| std.mem.writeInt(i16, pcm[i * 2 ..][0..2], @intCast(i), .little);
    const wav = try openmiles.buildWavFromPcm(testing.allocator, &pcm, 1, 22050, 16);
    defer testing.allocator.free(wav);
    var out_ptr: ?*anyopaque = null;
    var out_size: u32 = 0;
    try testing.expectEqual(@as(i32, 1), api_rib.AIL_decompress_ASI(wav.ptr, @intCast(wav.len), ".wav", &out_ptr, &out_size, null));
    defer std.c.free(out_ptr);
    var info: openmiles.AILSOUNDINFO = .{};
    try testing.expect(api_digital.AIL_WAV_info(out_ptr.?, &info) != 0);
    try testing.expectEqual(@as(i32, 1), info.channels);
    try testing.expectEqual(@as(u32, 22050), info.rate);
    try testing.expectEqual(@as(i32, 16), info.bits);
    try testing.expectEqual(@as(u32, pcm.len), info.data_len);
    const out: [*]const u8 = @ptrCast(info.data_ptr.?);
    try testing.expectEqualSlices(u8, &pcm, out[0..pcm.len]);
}

test "AIL_decompress_ASI decodes a mono 22050 Hz MP3 as mono 22050 Hz" {
    const api_rib = @import("api/rib.zig");
    // MPEG-2 Layer III, 32 kbit/s, 22050 Hz, mono, no CRC: a 104-byte frame
    // (72 * 32000 / 22050) of 576 samples, all-zero side info, so silence.
    const frame_len = 104;
    const frame_count = 16;
    var mp3: [frame_len * frame_count]u8 = @splat(0);
    for (0..frame_count) |f| @memcpy(mp3[f * frame_len ..][0..4], &[_]u8{ 0xFF, 0xF3, 0x40, 0xC0 });
    var out_ptr: ?*anyopaque = null;
    var out_size: u32 = 0;
    try testing.expectEqual(@as(i32, 1), api_rib.AIL_decompress_ASI(&mp3, mp3.len, ".mp3", &out_ptr, &out_size, null));
    defer std.c.free(out_ptr);
    var info: openmiles.AILSOUNDINFO = .{};
    try testing.expect(api_digital.AIL_WAV_info(out_ptr.?, &info) != 0);
    try testing.expectEqual(@as(i32, 1), info.channels);
    try testing.expectEqual(@as(u32, 22050), info.rate);
    try testing.expectEqual(@as(i32, 16), info.bits);
    // At most the frames given, one 16-bit sample each (the decoder may hold
    // back its first frame's delay), and never the 4x of stereo at 44100 Hz.
    try testing.expect(info.data_len > 0 and info.data_len <= frame_count * 576 * 2);
    try testing.expectEqual(@as(u32, 44), out_size - info.data_len);
}

test "AIL_decompress_ASI size-only query reports the size and leaks nothing" {
    const api_rib = @import("api/rib.zig");
    const pcm: [512]u8 = @splat(0);
    const wav = try openmiles.buildWavFromPcm(testing.allocator, &pcm, 1, 22050, 16);
    defer testing.allocator.free(wav);
    // Size-only: no out pointer, so no buffer owns an owner. The report must
    // match the allocated form's size (the previous call's value).
    var out_ptr: ?*anyopaque = null;
    var out_size: u32 = 0;
    try testing.expectEqual(@as(i32, 1), api_rib.AIL_decompress_ASI(wav.ptr, @intCast(wav.len), null, &out_ptr, &out_size, null));
    defer std.c.free(out_ptr);
    const allocated_size = out_size;
    var size_only: u32 = 0;
    try testing.expectEqual(@as(i32, 1), api_rib.AIL_decompress_ASI(wav.ptr, @intCast(wav.len), null, null, &size_only, null));
    try testing.expectEqual(allocated_size, size_only);
    // Both out-params null is still a successful decode probe.
    try testing.expectEqual(@as(i32, 1), api_rib.AIL_decompress_ASI(wav.ptr, @intCast(wav.len), null, null, null, null));
}

test "AIL_MIDI_to_XMI allocates the output and returns it via XMIDI** (SDK)" {
    const smf = [_]u8{ 'M', 'T', 'h', 'd', 1, 2, 3, 4, 5, 6, 7, 8 };
    // Size query: null output pointer, just reports the size.
    var size: u32 = 0;
    try testing.expectEqual(@as(i32, 1), api_midi.AIL_MIDI_to_XMI(@ptrCast(@constCast(&smf)), smf.len, null, &size, 0));
    try testing.expectEqual(@as(u32, smf.len), size);
    // Conversion: the function allocates a buffer and returns its pointer; the
    // caller's pointer variable is not overwritten with the data (no overflow).
    var out_ptr: ?*anyopaque = null;
    size = 0;
    try testing.expectEqual(@as(i32, 1), api_midi.AIL_MIDI_to_XMI(@ptrCast(@constCast(&smf)), smf.len, &out_ptr, &size, 0));
    try testing.expect(out_ptr != null);
    try testing.expectEqual(@as(u32, smf.len), size);
    const got: [*]const u8 = @ptrCast(out_ptr.?);
    try testing.expectEqualSlices(u8, &smf, got[0..smf.len]);
    std.c.free(out_ptr);
    // Empty input -> 0, output pointer set null.
    out_ptr = @ptrFromInt(0x1234);
    try testing.expectEqual(@as(i32, 0), api_midi.AIL_MIDI_to_XMI(@ptrCast(@constCast(&smf)), 0, &out_ptr, &size, 0));
    try testing.expectEqual(@as(?*anyopaque, null), out_ptr);
    // A length past the file-load bound is refused before any allocation or
    // copy: the 8-byte image above must not be read at a 1 GiB length.
    out_ptr = @ptrFromInt(0x1234);
    try testing.expectEqual(@as(i32, 0), api_midi.AIL_MIDI_to_XMI(@ptrCast(@constCast(&smf)), 1 << 30, &out_ptr, &size, 0));
    try testing.expectEqual(@as(?*anyopaque, null), out_ptr);
}

test "AIL_lock_channel/release_channel take the MIDI driver handle (SDK)" {
    const driver = try openmiles.MidiDriver.init(testing.allocator);
    defer driver.deinit();
    for (&openmiles.locked_channels.*) |*slot| slot.* = null;
    const ch = api_midi.AIL_lock_channel(driver); // HMDIDRIVER, not a sequence
    // Cleared above, so the first lock is exactly channel 0; an in-range
    // assert passes any slot but 9, including a wrong-start scan.
    try testing.expectEqual(@as(i32, 0), ch);
    try testing.expect(openmiles.locked_channels[@intCast(ch)] != null);
    api_midi.AIL_release_channel(driver, ch);
    try testing.expectEqual(@as(?*anyopaque, null), openmiles.locked_channels[@intCast(ch)]);
}
test "v9 update_sample_3D_position dead-reckons by velocity" {
    const s = try loadedSample(testing.allocator, 64, 1, 8000);
    const drv = s.driver;
    defer drv.deinit();
    defer s.deinit();
    api_v7.AIL_set_sample_3D_position(s, 0, 0, 0);
    api_v7.AIL_set_sample_3D_velocity(s, 10, 0, 0, 1); // 10 units/ms on +x (magnitude 1)
    // SDK m3d.cpp: position += velocity * dt_ms (velocity is per-millisecond, so
    // dt is used directly). 10/ms over 25 ms -> +250 on x.
    api_v7.AIL_update_sample_3D_position(s, 25);
    var px: f32 = 0;
    _ = api_v7.AIL_sample_3D_position(s, &px, null, null);
    try testing.expectApproxEqAbs(@as(f32, 250.0), px, 0.01);
    // NaN dt is ignored (no crash, position unchanged).
    api_v7.AIL_update_sample_3D_position(s, std.math.nan(f32));
    _ = api_v7.AIL_sample_3D_position(s, &px, null, null);
    try testing.expectApproxEqAbs(@as(f32, 250.0), px, 0.01);
    // Zero velocity -> update is a no-op (SDK early-outs below MSS_EPSILON).
    api_v7.AIL_set_sample_3D_velocity(s, 0, 0, 0, 1);
    api_v7.AIL_update_sample_3D_position(s, 1000);
    _ = api_v7.AIL_sample_3D_position(s, &px, null, null);
    try testing.expectApproxEqAbs(@as(f32, 250.0), px, 0.01);
    // Finite velocity * dt that overflows saturates instead of storing Inf,
    // as Sample3D dead reckoning does; Inf would poison every later step.
    api_v7.AIL_set_sample_3D_position(s, 1.0e38, 0, 0);
    api_v7.AIL_set_sample_3D_velocity(s, 1.0e38, 0, 0, 1);
    api_v7.AIL_update_sample_3D_position(s, 16);
    _ = api_v7.AIL_sample_3D_position(s, &px, null, null);
    try testing.expect(std.math.isFinite(px));
}

test "v7 set_sample_3D_velocity scales the direction by magnitude" {
    const s = try loadedSample(testing.allocator, 64, 1, 8000);
    const drv = s.driver;
    defer drv.deinit();
    defer s.deinit();
    // SDK multiplies each component by magnitude before storing. Unit +x dir × 7.
    api_v7.AIL_set_sample_3D_velocity(s, 1, 0, 0, 7);
    var vx: f32 = 0;
    var vy: f32 = 0;
    var vz: f32 = 0;
    api_v7.AIL_sample_3D_velocity(s, &vx, &vy, &vz);
    try testing.expect(@abs(vx - 7) < 0.001 and @abs(vy) < 0.001 and @abs(vz) < 0.001);
    // magnitude 0 yields a zero velocity vector (not ignored).
    api_v7.AIL_set_sample_3D_velocity(s, 3, 4, 5, 0);
    api_v7.AIL_sample_3D_velocity(s, &vx, &vy, &vz);
    try testing.expect(@abs(vx) < 0.001 and @abs(vy) < 0.001 and @abs(vz) < 0.001);
}

test "v7 unified 3D pos/vel/orient round-trip in MSS left-handed space" {
    const s = try loadedSample(testing.allocator, 64, 1, 8000);
    const drv = s.driver;
    defer drv.deinit();
    defer s.deinit();

    // Position: set MSS-space (1,2,3), the getter returns the same values.
    api_v7.AIL_set_sample_3D_position(s, 1, 2, 3);
    var px: f32 = 0;
    var py: f32 = 0;
    var pz: f32 = 0;
    try testing.expectEqual(@as(i32, 1), api_v7.AIL_sample_3D_position(s, &px, &py, &pz)); // is_3D now set
    try testing.expect(@abs(px - 1) < 0.001 and @abs(py - 2) < 0.001 and @abs(pz - 3) < 0.001);
    // miniaudio stores Z negated (right-handed boundary).
    try testing.expect(@abs(openmiles.ma.ma_sound_get_position(&s.sound).z - (-3)) < 0.001);

    // Velocity round-trips with Z preserved in MSS space (magnitude 1 = no scale).
    api_v7.AIL_set_sample_3D_velocity(s, 4, 5, 6, 1);
    var vx: f32 = 0;
    var vy: f32 = 0;
    var vz: f32 = 0;
    api_v7.AIL_sample_3D_velocity(s, &vx, &vy, &vz);
    try testing.expect(@abs(vx - 4) < 0.001 and @abs(vy - 5) < 0.001 and @abs(vz - 6) < 0.001);

    // Orientation face round-trips; +Z forward stays +Z forward.
    api_v7.AIL_set_sample_3D_orientation(s, 0, 0, 1, 0, 1, 0);
    var fx: f32 = 0;
    var fy: f32 = 0;
    var fz: f32 = 0;
    var ux: f32 = 0;
    var uy: f32 = 0;
    var uz: f32 = 0;
    api_v7.AIL_sample_3D_orientation(s, &fx, &fy, &fz, &ux, &uy, &uz);
    try testing.expect(@abs(fx) < 0.001 and @abs(fy) < 0.001 and @abs(fz - 1) < 0.001);
    try testing.expect(@abs(ux) < 0.001 and @abs(uy - 1) < 0.001 and @abs(uz) < 0.001);
}

test "v7 3D position/velocity round-trip via S3D struct (uninitialized sample)" {
    // The SDK returns S3D.position/velocity verbatim regardless of init state;
    // reading ma_sound (only valid post-load) lost values set before loading.
    const drv = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer drv.deinit();
    const s = try openmiles.Sample.init(drv); // never loaded -> not initialized
    defer s.deinit();

    var px: f32 = -1;
    var py: f32 = -1;
    var pz: f32 = -1;
    // Fresh, un-positioned sample: is_3D=0, position 0,0,0.
    try testing.expectEqual(@as(i32, 0), api_v7.AIL_sample_3D_position(s, &px, &py, &pz));
    try testing.expect(px == 0 and py == 0 and pz == 0);

    api_v7.AIL_set_sample_3D_position(s, 11, 22, 33);
    try testing.expectEqual(@as(i32, 1), api_v7.AIL_sample_3D_position(s, &px, &py, &pz)); // 3D enabled
    try testing.expectEqual(@as(f32, 11), px);
    try testing.expectEqual(@as(f32, 22), py);
    try testing.expectEqual(@as(f32, 33), pz); // Z not flipped on the way out

    var vx: f32 = 0;
    var vy: f32 = 0;
    var vz: f32 = 0;
    api_v7.AIL_set_sample_3D_velocity(s, 2, 3, 4, 5); // magnitude 5 -> (10,15,20)
    api_v7.AIL_sample_3D_velocity(s, &vx, &vy, &vz);
    try testing.expectEqual(@as(f32, 10), vx);
    try testing.expectEqual(@as(f32, 15), vy);
    try testing.expectEqual(@as(f32, 20), vz);

    // update advances position by velocity * dt_ms even before init.
    api_v7.AIL_set_sample_3D_velocity(s, 1, 0, 0, 1);
    api_v7.AIL_update_sample_3D_position(s, 10); // +10 on x
    _ = api_v7.AIL_sample_3D_position(s, &px, null, null);
    try testing.expectEqual(@as(f32, 21), px); // 11 + 1*10
}

test "AIL_3D_sample_attribute Position returns MSS-space Z (not negated) when live" {
    const drv = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer drv.deinit();
    const pcm: [64]u8 align(2) = @splat(0);
    const wav = try openmiles.buildWavFromPcm(testing.allocator, &pcm, 1, 8000, 16);
    defer testing.allocator.free(wav);
    const s = try openmiles.Sample3D.init(drv);
    defer s.deinit();
    try s.loadFromMemory(wav, false); // is_initialized = true (exercises the bug path)

    api_3d.AIL_set_3D_position(@as(*anyopaque, @ptrCast(s)), 1.0, 2.0, 3.0);
    var pos: [3]f32 = .{ 0, 0, 0 };
    api_3d.AIL_3D_sample_attribute(@as(*anyopaque, @ptrCast(s)), "Position", @ptrCast(&pos));
    try testing.expectApproxEqAbs(@as(f32, 1.0), pos[0], 0.001);
    try testing.expectApproxEqAbs(@as(f32, 2.0), pos[1], 0.001);
    try testing.expectApproxEqAbs(@as(f32, 3.0), pos[2], 0.001); // +Z, not -3
    // Consistent with the dedicated getter.
    var gx: f32 = 0;
    var gy: f32 = 0;
    var gz: f32 = 0;
    api_3d.AIL_3D_position(@as(*anyopaque, @ptrCast(s)), &gx, &gy, &gz);
    try testing.expectApproxEqAbs(@as(f32, 3.0), gz, 0.001);
}

test "AIL_3D_sample_attribute Velocity scales by the 4th component" {
    const drv = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer drv.deinit();
    const s = try openmiles.Sample3D.init(drv);
    defer s.deinit();

    var vel: [4]f32 = .{ 1.0, 2.0, 3.0, 2.0 };
    api_3d.AIL_set_3D_sample_preference(@as(*anyopaque, @ptrCast(s)), "Velocity", @ptrCast(&vel));
    try testing.expectEqual(@as(f32, 2.0), s.velocity_x);
    try testing.expectEqual(@as(f32, 4.0), s.velocity_y);
    try testing.expectEqual(@as(f32, 6.0), s.velocity_z);
}

test "AIL_sample_3D_cone round-trips inner/outer degrees + verbatim outer_volume" {
    const drv = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer drv.deinit();
    const s = try openmiles.Sample.init(drv); // uninitialized
    defer s.deinit();

    var inner: f32 = -1;
    var outer: f32 = -1;
    var gain: f32 = -1;
    // Defaults match wavefile.cpp AIL_init_sample: 360/360/1.0.
    api_v7.AIL_sample_3D_cone(s, &inner, &outer, &gain);
    try testing.expectApproxEqAbs(@as(f32, 360.0), inner, 0.001);
    try testing.expectApproxEqAbs(@as(f32, 360.0), outer, 0.001);
    try testing.expectApproxEqAbs(@as(f32, 1.0), gain, 0.001);

    // Round-trip (uninitialized): degrees recovered exactly, outer_volume verbatim.
    api_v7.AIL_set_sample_3D_cone(s, 30.0, 90.0, 0.25);
    api_v7.AIL_sample_3D_cone(s, &inner, &outer, &gain);
    try testing.expectApproxEqAbs(@as(f32, 30.0), inner, 0.001);
    try testing.expectApproxEqAbs(@as(f32, 90.0), outer, 0.001);
    try testing.expectApproxEqAbs(@as(f32, 0.25), gain, 0.001);

    // SDK stores outer_volume verbatim (no clamp) -> out-of-range round-trips.
    api_v7.AIL_set_sample_3D_cone(s, 45.0, 120.0, 1.5);
    api_v7.AIL_sample_3D_cone(s, &inner, &outer, &gain);
    try testing.expectApproxEqAbs(@as(f32, 1.5), gain, 0.001);
}

test "v7/v8 is_3D: position enables it, getter & set_sample_is_3D return it (SDK)" {
    const s = try loadedSample(testing.allocator, 64, 1, 8000);
    const drv = s.driver;
    defer drv.deinit();
    defer s.deinit();
    var a: f32 = 0;
    // Fresh sample is not yet 3D: getter returns 0.
    try testing.expectEqual(@as(i32, 0), api_v7.AIL_sample_3D_position(s, &a, &a, &a));
    // Specifying a 3D position enables 3D (stays set).
    api_v7.AIL_set_sample_3D_position(s, 1, 2, 3);
    try testing.expectEqual(@as(i32, 1), api_v7.AIL_sample_3D_position(s, &a, &a, &a));
    // AIL_set_sample_is_3D stores onoff verbatim and returns the previous value.
    try testing.expectEqual(@as(i32, 1), api_v8.AIL_set_sample_is_3D(s, 0)); // old was 1
    try testing.expectEqual(@as(i32, 0), api_v7.AIL_sample_3D_position(s, &a, &a, &a));
    try testing.expectEqual(@as(i32, 0), api_v8.AIL_set_sample_is_3D(s, 7)); // old was 0
    try testing.expectEqual(@as(i32, 7), api_v7.AIL_sample_3D_position(s, &a, &a, &a)); // verbatim store
    // Re-init clears 3D state.
    s.reset();
    try testing.expectEqual(@as(i32, 0), api_v7.AIL_sample_3D_position(s, &a, &a, &a));
}

test "v7 set_sample_3D_orientation normalizes face & up and round-trips both" {
    const s = try loadedSample(testing.allocator, 64, 1, 8000);
    const drv = s.driver;
    defer drv.deinit();
    defer s.deinit();
    // Non-unit face (0,0,5) -> (0,0,1); non-unit, non-axis up (0,3,4) -> (0,0.6,0.8).
    api_v7.AIL_set_sample_3D_orientation(s, 0, 0, 5, 0, 3, 4);
    var fx: f32 = 0;
    var fy: f32 = 0;
    var fz: f32 = 0;
    var ux: f32 = 0;
    var uy: f32 = 0;
    var uz: f32 = 0;
    api_v7.AIL_sample_3D_orientation(s, &fx, &fy, &fz, &ux, &uy, &uz);
    try testing.expect(@abs(fx) < 0.001 and @abs(fy) < 0.001 and @abs(fz - 1) < 0.001);
    try testing.expect(@abs(ux) < 0.001 and @abs(uy - 0.6) < 0.001 and @abs(uz - 0.8) < 0.001);
    // A zero-length vector is left unchanged (SDK guards len > 1e-4): up stays (0,0,0).
    api_v7.AIL_set_sample_3D_orientation(s, 1, 0, 0, 0, 0, 0);
    api_v7.AIL_sample_3D_orientation(s, &fx, &fy, &fz, &ux, &uy, &uz);
    try testing.expect(@abs(ux) < 0.001 and @abs(uy) < 0.001 and @abs(uz) < 0.001);
}

test "v7 sample_volume_levels returns the L/R scalars verbatim (SDK)" {
    const s = try loadedSample(testing.allocator, 64, 1, 8000);
    const drv = s.driver;
    defer drv.deinit();
    defer s.deinit();

    // The SDK stores left_volume/right_volume verbatim and the getter returns
    // them exactly, without quantizing through volume+pan.
    api_v7.AIL_set_sample_volume_levels(s, 0.8, 0.2);
    var l: f32 = 0;
    var r: f32 = 0;
    api_v7.AIL_sample_volume_levels(s, &l, &r);
    try testing.expectEqual(@as(f32, 0.8), l);
    try testing.expectEqual(@as(f32, 0.2), r);

    // set_sample_volume_levels also reconstructs save_pan/save_volume (wavefile.cpp):
    // ratio=(0.2/0.8)^(10/3)=0.00982 -> save_pan=0.00972;
    // save_volume=0.2*save_pan^-0.3=0.803 -> volume_pan returns save_volume^0.6=0.876.
    var vol: f32 = 0;
    var pan: f32 = 0;
    api_v7.AIL_sample_volume_pan(s, &vol, &pan);
    try testing.expect(@abs(pan - 0.00972) < 0.001);
    try testing.expect(@abs(vol - 0.876) < 0.003);

    // Setting via volume_pan also updates the reported L/R scalars
    // (left=gain*0.812..., right=gain*0.812... for centre, vol=1).
    api_digital.AIL_set_sample_volume_pan(s, 1.0, 0.5);
    api_v7.AIL_sample_volume_levels(s, &l, &r);
    try testing.expect(@abs(l - 0.812252196) < 0.001 and @abs(r - 0.812252196) < 0.001);
}

test "set_sample_volume_pan applies the 4+ channel front/back factor (SDK)" {
    // Stereo (<4 ch): centre vol=1 -> L/R = 0.812252196 (no extra factor).
    const st = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer st.deinit();
    const ss = try openmiles.Sample.init(st);
    defer ss.deinit();
    ss.setVolumePanF(1.0, 0.5);
    try testing.expect(@abs(ss.v51_levels[0] - 0.812252196) < 0.0005);
    // 5.1 (>=4 ch): the SDK multiplies the front L/R by an extra 0.812252196.
    const mc = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 6);
    defer mc.deinit();
    try testing.expect(openmiles.ma.ma_engine_get_channels(&mc.engine) >= 4); // 6ch honored (noDevice)
    const ms = try openmiles.Sample.init(mc);
    defer ms.deinit();
    ms.setVolumePanF(1.0, 0.5);
    try testing.expect(@abs(ms.v51_levels[0] - (0.812252196 * 0.812252196)) < 0.0005);

    // Same via the public API path (AIL_set_sample_volume_pan -> volume_levels).
    const pcm: [64]u8 align(2) = @splat(0);
    const wav = try openmiles.buildWavFromPcm(testing.allocator, &pcm, 1, 8000, 16);
    defer testing.allocator.free(wav);
    const ms2 = try openmiles.Sample.init(mc);
    defer ms2.deinit();
    try ms2.loadFromMemory(wav, false);
    api_digital.AIL_set_sample_volume_pan(ms2, 1.0, 0.5);
    var l: f32 = 0;
    var r: f32 = 0;
    api_v7.AIL_sample_volume_levels(ms2, &l, &r);
    try testing.expect(@abs(l - (0.812252196 * 0.812252196)) < 0.0005);
    try testing.expect(@abs(r - (0.812252196 * 0.812252196)) < 0.0005);
}

test "a non-finite volume level fails safe to silence" {
    // clamp() maps NaN to the upper bound (@min/@max skip NaN), so the peak
    // taken here reached unity gain from garbage input. The level path must
    // agree with setVolumePanF, which already guards.
    const s = try loadedSample(testing.allocator, 64, 1, 8000);
    const drv = s.driver;
    defer drv.deinit();
    defer s.deinit();

    s.setVolumeLevels(std.math.nan(f32), std.math.nan(f32));
    try testing.expectEqual(@as(i32, 0), api_digital.AIL_sample_volume(s));

    // The float and 0..127 views of one setting must agree: a finite pair
    // moves both getters, not only the float one.
    s.setVolumeLevels(1.0, 0.25);
    var vol: f32 = 0;
    var pan: f32 = 0;
    api_v7.AIL_sample_volume_pan(s, &vol, &pan);
    try testing.expectEqual(@as(i32, @intFromFloat(vol * 127.0)), api_digital.AIL_sample_volume(s));
    try testing.expectEqual(@as(i32, @intFromFloat(pan * 127.0)), api_digital.AIL_sample_pan(s));
}

test "a negative volume level reads back as the other channel, not silence" {
    // pow(-0.5, 10/3) is NaN: the reconstruction kept save_volume 0, so
    // AIL_sample_volume_pan reported silence while the 0..127 getter (which
    // plays the peak) reported full volume. A negative level plays out as
    // its magnitude (here: no right channel), like a 0 right level.
    const s = try loadedSample(testing.allocator, 64, 1, 8000);
    const drv = s.driver;
    defer drv.deinit();
    defer s.deinit();

    s.setVolumeLevels(1.0, -0.5);
    var vol: f32 = 0;
    var pan: f32 = 0;
    api_v7.AIL_sample_volume_pan(s, &vol, &pan);
    try testing.expect(@abs(vol - 1.0) < 0.001);
    try testing.expect(@abs(pan) < 0.001);
    try testing.expectEqual(@as(i32, 0), api_digital.AIL_sample_pan(s));
}

test "infinite volume levels fail safe to centre, not hard right" {
    // Inf + Inf is Inf, so the L/R balance ratio is NaN. clamp() maps NaN to
    // the upper bound, which drove the pan to 127 (hard right) on top of the
    // full volume the peak already gives; centre is the neutral answer.
    const s = try loadedSample(testing.allocator, 64, 1, 8000);
    const drv = s.driver;
    defer drv.deinit();
    defer s.deinit();

    s.setVolumeLevels(std.math.inf(f32), std.math.inf(f32));
    // 0.5 * 127 = 63.5 rounds to 64, the centre the S32 setter uses.
    try testing.expectEqual(@as(i32, 64), api_digital.AIL_sample_pan(s));

    // A finite pair still balances the usual way.
    s.setVolumeLevels(1.0, 0.0);
    try testing.expectEqual(@as(i32, 0), api_digital.AIL_sample_pan(s));
}

test "v7 master reverb decay/predelay/damping all round-trip" {
    const drv = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer drv.deinit();
    api_v7.AIL_set_digital_master_reverb(drv, 0, 1.5, 0.02, 0.7);
    var t: f32 = 0;
    var pd: f32 = 0;
    var dmp: f32 = 0;
    api_v7.AIL_digital_master_reverb(drv, 0, &t, &pd, &dmp);
    try testing.expect(@abs(t - 1.5) < 0.001);
    try testing.expect(@abs(pd - 0.02) < 0.001);
    try testing.expect(@abs(dmp - 0.7) < 0.001);
}

test "6.5/6.6 stream volume/reverb/low-pass round-trip" {
    const s = try loadedSample(testing.allocator, 64, 1, 8000);
    const drv = s.driver;
    defer drv.deinit();
    defer s.deinit();

    // Stream volume levels reconstruct like the sample form.
    api_stream.AIL_set_stream_volume_levels(s, 0.8, 0.2);
    var l: f32 = 0;
    var r: f32 = 0;
    api_stream.AIL_stream_volume_levels(s, &l, &r);
    try testing.expect(l > r and @abs(l - 0.8) < 0.02 and @abs(r - 0.2) < 0.02);

    // Combined volume/pan getter returns what the setter stored.
    api_stream.AIL_set_stream_volume_pan(s, 0.5, 0.75);
    var vol: f32 = 0;
    var pan: f32 = 0;
    api_stream.AIL_stream_volume_pan(s, &vol, &pan);
    try testing.expect(@abs(vol - 0.5) < 0.02 and @abs(pan - 0.75) < 0.02);

    // Reverb dry/wet stored independently.
    api_stream.AIL_set_stream_reverb_levels(s, 0.3, 0.6);
    var dry: f32 = 0;
    var wet: f32 = 0;
    api_stream.AIL_stream_reverb_levels(s, &dry, &wet);
    try testing.expect(@abs(dry - 0.3) < 0.001 and @abs(wet - 0.6) < 0.001);

    // Low-pass cutoff is MSS's normalized 0..1 (default 1.0 = fully open). It
    // round-trips through the stored value regardless of filter attachment.
    try testing.expectEqual(@as(f32, 1.0), api_stream.AIL_stream_low_pass_cut_off(s)); // default open
    try testing.expectEqual(@as(f32, 1.0), api_stream.AIL_stream_low_pass_cut_off(null)); // null -> open, not 0
    api_stream.AIL_set_stream_low_pass_cut_off(s, 0.5);
    try testing.expectEqual(@as(f32, 0.5), api_stream.AIL_stream_low_pass_cut_off(s));
    api_stream.AIL_set_stream_low_pass_cut_off(s, 4000.0); // >= 0.999 -> fully open
    try testing.expectEqual(@as(f32, 1.0), api_stream.AIL_stream_low_pass_cut_off(s));
}

test "6.5/6.6 3D sample exclusion round-trips" {
    const drv = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer drv.deinit();
    const s = try openmiles.Sample3D.init(drv);
    defer s.deinit();
    api_3d.AIL_set_3D_sample_exclusion(s, 0.42);
    try testing.expect(@abs(api_3d.AIL_3D_sample_exclusion(s) - 0.42) < 0.001);
    // SDK m3d.cpp stores verbatim: out-of-range must round-trip un-clamped.
    api_3d.AIL_set_3D_sample_exclusion(s, 5.0);
    try testing.expectEqual(@as(f32, 5.0), api_3d.AIL_3D_sample_exclusion(s));
    api_3d.AIL_set_3D_sample_exclusion(s, -2.0);
    try testing.expectEqual(@as(f32, -2.0), api_3d.AIL_3D_sample_exclusion(s));
    // Obstruction & occlusion likewise store verbatim (m3d.cpp).
    api_3d.AIL_set_3D_sample_obstruction(s, 3.5);
    try testing.expectEqual(@as(f32, 3.5), api_3d.AIL_3D_sample_obstruction(s));
    api_3d.AIL_set_3D_sample_occlusion(s, 2.25);
    try testing.expectEqual(@as(f32, 2.25), api_3d.AIL_3D_sample_occlusion(s));
}

test "6.5/6.6 DLS reverb levels and master room type round-trip" {
    const md = try openmiles.MidiDriver.init(testing.allocator);
    defer md.deinit();
    api_dls.AIL_DLS_set_reverb_levels(md, 0.25, 0.7);
    var dry: f32 = 0;
    var wet: f32 = 0;
    api_dls.AIL_DLS_get_reverb_levels(md, &dry, &wet);
    try testing.expect(@abs(dry - 0.25) < 0.001 and @abs(wet - 0.7) < 0.001);

    const drv = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer drv.deinit();
    api_v7.AIL_set_digital_master_room_type(drv, 3);
    try testing.expectEqual(@as(i32, 3), api_v7.AIL_room_type_v7(drv));
}

test "v9 system-state push/pop tracks depth and restores volume" {
    const drv = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer drv.deinit();
    drv.setMasterVolume(1.0);
    try testing.expectEqual(@as(u8, 0), api_v9.AIL_system_state_level(drv));
    api_v9.AIL_push_system_state(drv, 0, 0);
    try testing.expectEqual(@as(u8, 1), api_v9.AIL_system_state_level(drv));
    drv.setMasterVolume(0.25); // change while pushed
    api_v9.AIL_pop_system_state(drv, 0); // restores 1.0
    try testing.expectEqual(@as(u8, 0), api_v9.AIL_system_state_level(drv));
    try testing.expect(@abs(drv.getMasterVolume() - 1.0) < 0.001);
}

test "v9 system-state push/pop pairs every level with its own volume" {
    const drv = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer drv.deinit();
    // Each push records a distinct volume, then every level is changed after
    // the push. A pop that reached the wrong level's entry would restore one of
    // the other volumes here. The value is read back through the engine rather
    // than assumed, so the test holds whatever the engine stores.
    var pushed: [4]f32 = undefined;
    for (0..4) |i| {
        drv.setMasterVolume(0.1 * @as(f32, @floatFromInt(i + 1)));
        pushed[i] = drv.getMasterVolume();
        api_v9.AIL_push_system_state(drv, 0, 0);
        try testing.expectEqual(@as(u8, @intCast(i + 1)), api_v9.AIL_system_state_level(drv));
    }
    for (0..4) |i| {
        try testing.expect(pushed[i] != pushed[3 - i]);
        drv.setMasterVolume(0.9);
        api_v9.AIL_pop_system_state(drv, 0);
        try testing.expectEqual(@as(u8, @intCast(3 - i)), api_v9.AIL_system_state_level(drv));
        try testing.expectEqual(pushed[3 - i], drv.getMasterVolume());
    }
}

test "v9 system-state level cap keeps pushes and pops paired" {
    const drv = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer drv.deinit();
    drv.setMasterVolume(0.5);
    const pushed_volume = drv.getMasterVolume();
    for (0..openmiles.max_system_state_level) |_| api_v9.AIL_push_system_state(drv, 0, 0);
    try testing.expectEqual(@as(u8, @intCast(openmiles.max_system_state_level)), api_v9.AIL_system_state_level(drv));
    // A push past the cap must not raise the level, and the pop that pairs with
    // it must not reach a volume an inner level saved.
    drv.setMasterVolume(0.75);
    api_v9.AIL_push_system_state(drv, 0, 0);
    try testing.expectEqual(@as(u8, @intCast(openmiles.max_system_state_level)), api_v9.AIL_system_state_level(drv));
    api_v9.AIL_pop_system_state(drv, 0);
    try testing.expectEqual(@as(u8, @intCast(openmiles.max_system_state_level - 1)), api_v9.AIL_system_state_level(drv));
    try testing.expectEqual(pushed_volume, drv.getMasterVolume());
}

test "v9 system-state depth survives concurrent pushes" {
    // The stack length is a read-modify-write: unlocked, two threads pushing
    // claim the same slot and the depth ends below the push count (a lost
    // level, restored by the wrong pop). Deterministic only under the lock.
    const drv = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer drv.deinit();
    const pushes_per_thread = 24;
    const thread_count = 4;
    const PushCtx = struct {
        driver: *openmiles.DigitalDriver,
        fn run(self: *const @This()) void {
            for (0..pushes_per_thread) |_| api_v9.AIL_push_system_state(self.driver, 0, 0);
        }
    };
    var ctxs: [thread_count]PushCtx = @splat(.{ .driver = drv });
    var threads: [thread_count]std.Thread = undefined;
    for (&threads, &ctxs) |*t, *c| t.* = try std.Thread.spawn(.{}, PushCtx.run, .{c});
    for (&threads) |*t| t.join();
    try testing.expectEqual(@as(u8, @intCast(pushes_per_thread * thread_count)), api_v9.AIL_system_state_level(drv));
    for (0..pushes_per_thread * thread_count) |_| api_v9.AIL_pop_system_state(drv, 0);
    try testing.expectEqual(@as(u8, 0), api_v9.AIL_system_state_level(drv));
}

test "distance_factor folds into the per-sample Doppler factor (matches MSS)" {
    const drv = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer drv.deinit();
    const pcm: [64]u8 align(2) = @splat(0);
    const wav = try openmiles.buildWavFromPcm(testing.allocator, &pcm, 1, 8000, 16);
    defer testing.allocator.free(wav);
    const s = try openmiles.Sample3D.init(drv);
    defer s.deinit();
    try s.loadFromMemory(wav, false);
    // MSS: velocity *= distance_factor * doppler_factor, so ma's per-sound
    // doppler factor must carry the product, not just doppler_factor.
    api_3d.AIL_set_3D_doppler_factor(drv, 2.0);
    api_3d.AIL_set_3D_distance_factor(drv, 3.0);
    try testing.expect(@abs(openmiles.ma.ma_sound_get_doppler_factor(&s.sound) - 6.0) < 0.001);
}

test "3D distance/doppler/rolloff factors: 1.0 default, 0.0 on null handle (SDK)" {
    const drv = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer drv.deinit();
    // A fresh driver defaults all three factors to 1.0.
    try testing.expectEqual(@as(f32, 1.0), api_3d.AIL_3D_distance_factor(drv));
    try testing.expectEqual(@as(f32, 1.0), api_3d.AIL_3D_doppler_factor(drv));
    try testing.expectEqual(@as(f32, 1.0), api_3d.AIL_3D_rolloff_factor(drv));
    // SDK (mssds3d.cpp): a null handle returns 0.0, not the 1.0 default:
    // `if (!dig) return 0.0f;`.
    try testing.expectEqual(@as(f32, 0.0), api_3d.AIL_3D_distance_factor(null));
    try testing.expectEqual(@as(f32, 0.0), api_3d.AIL_3D_doppler_factor(null));
    try testing.expectEqual(@as(f32, 0.0), api_3d.AIL_3D_rolloff_factor(null));
    // Non-finite factors keep the current value instead of poisoning every
    // sample's doppler/rolloff computation for the driver's life.
    api_3d.AIL_set_3D_distance_factor(drv, std.math.nan(f32));
    api_3d.AIL_set_3D_doppler_factor(drv, std.math.inf(f32));
    api_3d.AIL_set_3D_rolloff_factor(drv, std.math.nan(f32));
    try testing.expectEqual(@as(f32, 1.0), api_3d.AIL_3D_distance_factor(drv));
    try testing.expectEqual(@as(f32, 1.0), api_3d.AIL_3D_doppler_factor(drv));
    try testing.expectEqual(@as(f32, 1.0), api_3d.AIL_3D_rolloff_factor(drv));
}

test "occlusion drives the low-pass cutoff (m3d.cpp model), obstruction does not" {
    const s = try loadedSample(testing.allocator, 64, 1, 8000);
    const drv = s.driver;
    defer drv.deinit();
    defer s.deinit();

    // A null handle returns 1.0 (fully open), never 0 (SDK wavefile.cpp).
    try testing.expectEqual(@as(f32, 1.0), api_v7.AIL_sample_low_pass_cut_off(null, 0));
    // Fresh sample: obstruction/occlusion/exclusion default to 0.0 (init_sample),
    // and a null handle returns 0.0 (SDK m3d.cpp guards).
    try testing.expectEqual(@as(f32, 0.0), api_v7.AIL_sample_obstruction(s));
    try testing.expectEqual(@as(f32, 0.0), api_v7.AIL_sample_occlusion(s));
    try testing.expectEqual(@as(f32, 0.0), api_v7.AIL_sample_exclusion(s));
    try testing.expectEqual(@as(f32, 0.0), api_v7.AIL_sample_obstruction(null));
    try testing.expectEqual(@as(f32, 0.0), api_v7.AIL_sample_occlusion(null));
    try testing.expectEqual(@as(f32, 0.0), api_v7.AIL_sample_exclusion(null));
    // occlusion=0.75 -> cutoff = (1-0.75)+0.01 = 0.26 (muffled).
    api_v7.AIL_set_sample_occlusion(s, 0.75);
    try testing.expect(@abs(api_v7.AIL_sample_low_pass_cut_off(s, 0) - 0.26) < 0.001);
    // occlusion=0 -> cutoff 1.01 -> fully open (1.0).
    api_v7.AIL_set_sample_occlusion(s, 0.0);
    try testing.expectEqual(@as(f32, 1.0), api_v7.AIL_sample_low_pass_cut_off(s, 0));
    // obstruction is stored only (no low-pass effect in the software model).
    api_v7.AIL_set_sample_obstruction(s, 0.9);
    try testing.expectEqual(@as(f32, 1.0), api_v7.AIL_sample_low_pass_cut_off(s, 0));
    try testing.expect(@abs(api_v7.AIL_sample_obstruction(s) - 0.9) < 0.001);
    // m3d.cpp stores these verbatim (no clamp); out-of-range values round-trip.
    api_v7.AIL_set_sample_obstruction(s, 1.7);
    try testing.expectEqual(@as(f32, 1.7), api_v7.AIL_sample_obstruction(s));
    api_v7.AIL_set_sample_exclusion(s, 2.5);
    try testing.expectEqual(@as(f32, 2.5), api_v7.AIL_sample_exclusion(s));
}

test "Doppler uses MSS speed of sound (0.355), not miniaudio's 343.3 default" {
    const drv = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer drv.deinit();
    // MSS games supply raw velocities compared against SPEED_OF_SOUND=0.355;
    // miniaudio's 343.3 default would make the same velocity ~1000x weaker.
    const c = openmiles.ma.ma_spatializer_listener_get_speed_of_sound(&drv.engine.listeners[0]);
    try testing.expect(@abs(c - 0.355) < 0.0001);
}

test "Sample3D.getLength saturates on an overflowing frame count (no panic)" {
    const drv = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer drv.deinit();
    const s = try openmiles.Sample3D.init(drv);
    defer s.deinit();
    // A malformed file could make the decoder report an absurd frame count;
    // length_in_bytes = frames * bytesPerFrame must saturate, not overflow u64
    // (which would panic in a safe build) nor wrap.
    s.is_initialized = true; // exercise the arithmetic path (noDevice leaves it false)
    s.cached_length_frames = std.math.maxInt(u64);
    const len = s.getLength();
    s.is_initialized = false; // restore so deinit doesn't touch the half-init sound
    try testing.expectEqual(@as(u32, std.math.maxInt(u32)), len);
}

test "AIL_DLS_load_memory rejects an implausibly-large header size (no panic)" {
    const md = try openmiles.MidiDriver.init(testing.allocator);
    defer md.deinit();
    // "RIFF" with a 0xFFFFFFFF size field -> detectAudioSize returns ~4GB, which
    // exceeds maxInt(c_int); the loader must reject it (return null) rather than
    // panic on the cast or hand tsf an out-of-range size.
    var buf = [_]u8{ 'R', 'I', 'F', 'F', 0xFF, 0xFF, 0xFF, 0xFF, 0, 0, 0, 0 };
    try testing.expect(api_dls.AIL_DLS_load_memory(md, &buf, 0) == null);
    // A valid 'RIFF' size that is not a soundfont also returns null.
    std.mem.writeInt(u32, buf[4..8], 4, .little); // body=4 -> total 12 == buf len
    try testing.expect(api_dls.AIL_DLS_load_memory(md, &buf, 0) == null);
    // A streaming-format header (OggS) has no sized extent: its sentinel must
    // not be passed to tsf as a 16 MiB length past this 12-byte buffer.
    var ogg = buf;
    @memcpy(ogg[0..4], "OggS");
    try testing.expect(api_dls.AIL_DLS_load_memory(md, &ogg, 0) == null);

    // AIL_DLS_open(mdi, dig, libname, ...) takes a file NAME; a null/missing
    // library just opens the device without a soundfont (no crash).
    const drv = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer drv.deinit();
    const dls_drv = api_dls.AIL_DLS_open(md, drv, null, 0, 44100, 16, 2);
    try testing.expect(dls_drv != null);
    if (dls_drv) |d| api_dls.AIL_DLS_close(d, 0);

    // A named library that cannot load fails the open (a handle with no bank
    // would render silence as success) and restores the driver the failed
    // device displaced as current, or the next AIL_open_midi_driver returns
    // the freed device instead of the app's own driver.
    const before = openmiles.lastMidiDriver();
    try testing.expect(api_dls.AIL_DLS_open(null, null, "no-such-bank.sf2", 0, 0, 0, 0) == null);
    try testing.expectEqual(before, openmiles.lastMidiDriver());
    try testing.expect(!std.mem.eql(u8, "", std.mem.span(openmiles.lastErrorSnapshot())));
}

test "AIL_DLS_get_info writes AILDLSINFO to param 2 and PercentCPU to param 3 (SDK)" {
    const md = try openmiles.MidiDriver.init(testing.allocator);
    defer md.deinit();
    // AILDLSINFO is 148 bytes: char Description[128] + 5 S32.
    const AILDLSINFO = extern struct {
        Description: [128]u8,
        MaxDLSMemory: i32,
        CurrentDLSMemory: i32,
        LargestSize: i32,
        GMAvailable: i32,
        GMBankSize: i32,
    };
    var info: AILDLSINFO = undefined;
    var cpu: i32 = -1;
    api_dls.AIL_DLS_get_info(md, &info, &cpu);
    // The description is written into param 2 (not the CPU S32).
    try testing.expect(std.mem.startsWith(u8, &info.Description, "OpenMiles DLS"));
    // No soundfont loaded -> GM not available, memory 0; CPU% written to param 3.
    try testing.expectEqual(@as(i32, 0), info.GMAvailable);
    try testing.expectEqual(@as(i32, 0), info.CurrentDLSMemory);
    try testing.expectEqual(@as(i32, 0), info.GMBankSize);
    try testing.expectEqual(@as(i32, 0), cpu);
    // With a bank loaded the reported size is the bank's, and unloading
    // zeroes it again: a stale length after unload would report the size of
    // a bank the device no longer holds.
    var bank_image: [4096]u8 = undefined;
    const bank_len = minimalSf2(&bank_image, 0);
    const bank = api_dls.AIL_DLS_load_memory(md, @ptrCast(&bank_image), 0) orelse return error.SoundfontLoadFailed;
    api_dls.AIL_DLS_get_info(md, &info, &cpu);
    try testing.expectEqual(@as(i32, 1), info.GMAvailable);
    try testing.expectEqual(@as(i32, @intCast(bank_len)), info.CurrentDLSMemory);
    try testing.expectEqual(@as(i32, @intCast(bank_len)), info.LargestSize);
    api_dls.AIL_DLS_unload(md, bank);
    api_dls.AIL_DLS_get_info(md, &info, &cpu);
    try testing.expectEqual(@as(i32, 0), info.GMAvailable);
    try testing.expectEqual(@as(i32, 0), info.CurrentDLSMemory);
    try testing.expectEqual(@as(i32, 0), info.GMBankSize);
    // Null out-params and null driver are safe no-ops.
    api_dls.AIL_DLS_get_info(md, null, null);
    api_dls.AIL_DLS_get_info(null, &info, &cpu);
}

test "clearing the soundfont source drops the size AIL_DLS_get_info reports" {
    const md = try openmiles.MidiDriver.init(testing.allocator);
    defer md.deinit();
    // Stand in for a bank whose size was captured on load; forgetting the
    // source has to forget it, or get_info answers with the length of a bank
    // that is no longer loaded.
    md.soundfont_size_bytes = 4096;
    md.clearSoundfontSource();
    try testing.expectEqual(@as(u32, 0), md.soundfont_size_bytes);
}

test "v7 set_sample_3D_distances orders the min/max pair (SDK swap)" {
    const s = try loadedSample(testing.allocator, 64, 1, 8000);
    const drv = s.driver;
    defer drv.deinit();
    defer s.deinit();
    api_v7.AIL_set_sample_3D_position(s, 0, 0, 0);
    // Normal order (max=100, min=3) is preserved.
    api_v7.AIL_set_sample_3D_distances(s, 100.0, 3.0, 0);
    try testing.expect(@abs(openmiles.ma.ma_sound_get_min_distance(&s.sound) - 3.0) < 0.01);
    try testing.expect(@abs(openmiles.ma.ma_sound_get_max_distance(&s.sound) - 100.0) < 0.01);
    // Reversed args (max=5, min=80) get swapped so min <= max holds.
    api_v7.AIL_set_sample_3D_distances(s, 5.0, 80.0, 0);
    try testing.expect(@abs(openmiles.ma.ma_sound_get_min_distance(&s.sound) - 5.0) < 0.01);
    try testing.expect(@abs(openmiles.ma.ma_sound_get_max_distance(&s.sound) - 80.0) < 0.01);

    // auto_3D_wet_atten round-trips through the getter (SDK S3D.auto_3D_atten).
    api_v7.AIL_set_sample_3D_distances(s, 100.0, 10.0, 1);
    var mx: f32 = 0;
    var mn: f32 = 0;
    var atten: i32 = -1;
    api_v7.AIL_sample_3D_distances(s, &mx, &mn, &atten);
    try testing.expectEqual(@as(i32, 1), atten);
    try testing.expect(@abs(mx - 100.0) < 0.01 and @abs(mn - 10.0) < 0.01);
    api_v7.AIL_set_sample_3D_distances(s, 100.0, 10.0, 0);
    api_v7.AIL_sample_3D_distances(s, &mx, &mn, &atten);
    try testing.expectEqual(@as(i32, 0), atten);
}

test "v9 set_sample_3D_volume_falloff maps graph range to distance attenuation" {
    const s = try loadedSample(testing.allocator, 64, 1, 8000);
    const drv = s.driver;
    defer drv.deinit();
    defer s.deinit();
    api_v7.AIL_set_sample_3D_position(s, 0, 0, 0);
    // Graph: near=2.0, far=50.0 (X = distance).
    var graph = [_]openmiles.FalloffGraphPoint{
        .{ .x = 2.0, .y = 1.0, .itx = 0, .ity = 0, .otx = 0, .oty = 0, .itype = 0, .otype = 0 },
        .{ .x = 50.0, .y = 0.0, .itx = 0, .ity = 0, .otx = 0, .oty = 0, .itype = 0, .otype = 0 },
    };
    api_v9.AIL_set_sample_3D_volume_falloff(s, &graph, 2);
    try testing.expect(@abs(openmiles.ma.ma_sound_get_min_distance(&s.sound) - 2.0) < 0.01);
    try testing.expect(@abs(openmiles.ma.ma_sound_get_max_distance(&s.sound) - 50.0) < 0.01);
    // The graph is stored verbatim on the sample (mirrors HSAMPLE.S3D).
    try testing.expectEqual(@as(u8, 2), s.falloff_count[@backingInt(openmiles.FalloffKind.volume)]);
}

test "v9 volume_falloff with a non-finite far point keeps the stored distances" {
    const s = try loadedSample(testing.allocator, 64, 1, 8000);
    const drv = s.driver;
    defer drv.deinit();
    defer s.deinit();
    api_v7.AIL_set_sample_3D_position(s, 0, 0, 0);
    api_v7.AIL_set_sample_3D_distances(s, 100.0, 10.0, 0);
    // An infinite far point passes `far > near` but has no distance meaning:
    // pushing it to miniaudio left max_distance infinite for the sample's
    // life. The finite stored pair stays.
    var graph = [_]openmiles.FalloffGraphPoint{
        .{ .x = 2.0, .y = 1.0, .itx = 0, .ity = 0, .otx = 0, .oty = 0, .itype = 0, .otype = 0 },
        .{ .x = std.math.inf(f32), .y = 0.0, .itx = 0, .ity = 0, .otx = 0, .oty = 0, .itype = 0, .otype = 0 },
    };
    api_v9.AIL_set_sample_3D_volume_falloff(s, &graph, 2);
    try testing.expect(@abs(openmiles.ma.ma_sound_get_min_distance(&s.sound) - 10.0) < 0.01);
    try testing.expect(@abs(openmiles.ma.ma_sound_get_max_distance(&s.sound) - 100.0) < 0.01);
}

test "v9 falloff setters store all four graphs and honor the SDK pointcount guard" {
    const drv = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer drv.deinit();
    const s = try openmiles.Sample.init(drv);
    defer s.deinit();
    const zero: openmiles.FalloffGraphPoint = .{ .x = 0, .y = 0, .itx = 0, .ity = 0, .otx = 0, .oty = 0, .itype = 0, .otype = 0 };
    var graph: [5]openmiles.FalloffGraphPoint = @splat(zero);
    graph[0].x = 1.0;
    graph[2].x = 9.0;
    // exclusion / lowpass / spread all store the count and points.
    api_v9.AIL_set_sample_3D_exclusion_falloff(s, &graph, 3);
    api_v9.AIL_set_sample_3D_lowpass_falloff(s, &graph, 4);
    api_v9.AIL_set_sample_3D_spread_falloff(s, &graph, 5);
    try testing.expectEqual(@as(u8, 3), s.falloff_count[@backingInt(openmiles.FalloffKind.exclusion)]);
    try testing.expectEqual(@as(u8, 4), s.falloff_count[@backingInt(openmiles.FalloffKind.lowpass)]);
    try testing.expectEqual(@as(u8, 5), s.falloff_count[@backingInt(openmiles.FalloffKind.spread)]);
    try testing.expect(s.falloff_graph[@backingInt(openmiles.FalloffKind.lowpass)][2].x == 9.0);
    // pointcount > MILES_MAX_FALLOFF_GRAPH_POINTS (5) is rejected: count unchanged.
    api_v9.AIL_set_sample_3D_lowpass_falloff(s, &graph, 6);
    try testing.expectEqual(@as(u8, 4), s.falloff_count[@backingInt(openmiles.FalloffKind.lowpass)]);
    // pointcount 0 clears the graph.
    api_v9.AIL_set_sample_3D_spread_falloff(s, &graph, 0);
    try testing.expectEqual(@as(u8, 0), s.falloff_count[@backingInt(openmiles.FalloffKind.spread)]);
    // A null graph with a positive count is a safe no-op (count cleared, no crash).
    api_v9.AIL_set_sample_3D_exclusion_falloff(s, null, 2);
    try testing.expectEqual(@as(u8, 0), s.falloff_count[@backingInt(openmiles.FalloffKind.exclusion)]);
}

test "v9 bus mixer allocates, routes samples, and frees" {
    const s = try loadedSample(testing.allocator, 64, 1, 8000);
    const drv = s.driver;
    defer drv.deinit();
    defer s.deinit();
    // Allocate a bus and route the sample to it.
    const bus = api_v9.AIL_allocate_bus(drv) orelse return error.NoBus;
    try testing.expectEqual(@as(usize, 1), drv.buses.items.len);
    api_v9.AIL_set_sample_bus(s, 0);
    try testing.expectEqual(@as(i32, 0), api_v9.AIL_sample_bus(s));
    // bus_sample_handle(0) returns the same bus object.
    try testing.expectEqual(bus, api_v9.AIL_bus_sample_handle(drv, 0).?);
    // Bus volume control reaches the group without crashing.
    const mb: *openmiles.MixBus = @ptrCast(@alignCast(bus));
    mb.setVolume(0.5);
    api_v9.AIL_free_all_busses(drv);
    try testing.expectEqual(@as(usize, 0), drv.buses.items.len);
}

test "v9 sample level mask round-trips and defaults to all levels" {
    // The mask is stored-only (no mixer gating), but games read it back to
    // decide level visibility: a dropped store or a wrong default would
    // hide every level. Fresh samples default to 0xFF (all levels).
    const s = try loadedSample(testing.allocator, 64, 1, 8000);
    const drv = s.driver;
    defer drv.deinit();
    defer s.deinit();
    try testing.expectEqual(@as(u8, 0xFF), api_v9.AIL_sample_level_mask(s));
    api_v9.AIL_set_sample_level_mask(s, 0x05);
    try testing.expectEqual(@as(u8, 0x05), api_v9.AIL_sample_level_mask(s));
    api_v9.AIL_set_sample_level_mask(s, 0x00);
    try testing.expectEqual(@as(u8, 0x00), api_v9.AIL_sample_level_mask(s));
    // Null guards: setter no-ops, getter reports 0.
    api_v9.AIL_set_sample_level_mask(null, 0xFF);
    try testing.expectEqual(@as(u8, 0), api_v9.AIL_sample_level_mask(null));
    try testing.expectEqual(@as(u8, 0x00), api_v9.AIL_sample_level_mask(s)); // null write did not leak in
}

test "v9 position segments enable spatialization on a loaded sample" {
    const s = try loadedSample(testing.allocator, 64, 1, 8000);
    const drv = s.driver;
    defer drv.deinit();
    defer s.deinit();
    try testing.expectEqual(@as(u32, 0), openmiles.ma.ma_sound_is_spatialization_enabled(&s.sound));
    api_v9.AIL_set_sample_3D_position_segments(s, null, 0);
    try testing.expectEqual(@as(i32, 1), s.is_3D);
    try testing.expectEqual(@as(u32, 1), openmiles.ma.ma_sound_is_spatialization_enabled(&s.sound));
}

test "v9 bus routing survives a reload" {
    const s = try loadedSample(testing.allocator, 64, 1, 8000);
    const drv = s.driver;
    defer drv.deinit();
    defer s.deinit();
    const bus_ptr = api_v9.AIL_allocate_bus(drv) orelse return error.NoBus;
    const bus: *openmiles.MixBus = @ptrCast(@alignCast(bus_ptr));
    api_v9.AIL_set_sample_bus(s, 0);
    const out_bus = s.sound.engineNode.baseNode.pOutputBuses[0];
    try testing.expectEqual(@as(?*openmiles.ma.ma_node, @ptrCast(&bus.group)), @as(?*openmiles.ma.ma_node, @ptrCast(out_bus.pInputNode)));
    // Reload the same handle: the fresh sound starts on the endpoint, so
    // the stored bus routing must be re-driven on load.
    const pcm = try testing.allocator.alloc(u8, 64);
    defer testing.allocator.free(pcm);
    @memset(pcm, 0);
    const wav = try openmiles.buildWavFromPcm(testing.allocator, pcm, 1, 8000, 16);
    defer testing.allocator.free(wav);
    try s.loadFromMemory(wav, true);
    const out_bus2 = s.sound.engineNode.baseNode.pOutputBuses[0];
    try testing.expectEqual(@as(?*openmiles.ma.ma_node, @ptrCast(&bus.group)), @as(?*openmiles.ma.ma_node, @ptrCast(out_bus2.pInputNode)));
}

test "exported low-pass setter wires a per-sample filter node" {
    // API_STATUS.md/README claim real-time low-pass for the exported
    // AIL_set_sample_low_pass_cut_off, but the setter only stored the value
    // (forwarding to an attached filter no exported call can attach), so a
    // loaded sample's output bus stayed on the endpoint. The setter must
    // wire sound -> built-in LPF -> endpoint, and reopening must unwire it.
    const s = try loadedSample(testing.allocator, 64, 1, 8000);
    const drv = s.driver;
    defer drv.deinit();
    defer s.deinit();
    const endpoint: ?*openmiles.ma.ma_node = openmiles.ma.ma_engine_get_endpoint(&drv.engine);
    const outNode = s.sound.engineNode.baseNode.pOutputBuses[0].pInputNode;
    try testing.expectEqual(endpoint, @as(?*openmiles.ma.ma_node, @ptrCast(outNode)));
    api_v7.AIL_set_sample_low_pass_cut_off(s, 0, 0.25);
    const lp = s.low_pass_node orelse return error.NoLowPassNode;
    const wired = s.sound.engineNode.baseNode.pOutputBuses[0].pInputNode;
    try testing.expectEqual(@as(?*openmiles.ma.ma_node, @ptrCast(&lp.baseNode)), @as(?*openmiles.ma.ma_node, @ptrCast(wired)));
    const lp_out = lp.baseNode.pOutputBuses[0].pInputNode;
    try testing.expectEqual(endpoint, @as(?*openmiles.ma.ma_node, @ptrCast(lp_out)));
    // Reopening the cutoff removes the node and restores the endpoint.
    api_v7.AIL_set_sample_low_pass_cut_off(s, 0, 1.0);
    try testing.expect(s.low_pass_node == null);
    const unwired = s.sound.engineNode.baseNode.pOutputBuses[0].pInputNode;
    try testing.expectEqual(endpoint, @as(?*openmiles.ma.ma_node, @ptrCast(unwired)));
}

test "low-pass composes with reverb and survives reload" {
    const s = try loadedSample(testing.allocator, 64, 1, 8000);
    const drv = s.driver;
    defer drv.deinit();
    defer s.deinit();
    const endpoint: ?*openmiles.ma.ma_node = openmiles.ma.ma_engine_get_endpoint(&drv.engine);
    api_v7.AIL_set_sample_low_pass_cut_off(s, 0, 0.3);
    const lp1 = s.low_pass_node orelse return error.NoLowPassNode;
    // Reverb installed after the low-pass must sit downstream of it, not
    // replace it on the sound's single output slot.
    s.setReverb(0.5, 0.08, 0.02);
    const rv = s.reverb_node orelse return error.NoReverbNode;
    try testing.expectEqual(lp1, s.low_pass_node);
    var target = s.sound.engineNode.baseNode.pOutputBuses[0].pInputNode;
    try testing.expectEqual(@as(?*openmiles.ma.ma_node, @ptrCast(&lp1.baseNode)), @as(?*openmiles.ma.ma_node, @ptrCast(target)));
    target = lp1.baseNode.pOutputBuses[0].pInputNode;
    try testing.expectEqual(@as(?*openmiles.ma.ma_node, @ptrCast(&rv.baseNode)), @as(?*openmiles.ma.ma_node, @ptrCast(target)));
    target = rv.baseNode.pOutputBuses[0].pInputNode;
    try testing.expectEqual(endpoint, @as(?*openmiles.ma.ma_node, @ptrCast(target)));
    // Removing reverb keeps the cutoff.
    s.setReverb(0.5, 0.0, 0.02);
    try testing.expect(s.reverb_node == null);
    try testing.expectEqual(lp1, s.low_pass_node);
    target = lp1.baseNode.pOutputBuses[0].pInputNode;
    try testing.expectEqual(endpoint, @as(?*openmiles.ma.ma_node, @ptrCast(target)));
    // Reload frees the old node and reinstalls for the stored cutoff.
    const pcm = try testing.allocator.alloc(u8, 64);
    defer testing.allocator.free(pcm);
    @memset(pcm, 0);
    const wav = try openmiles.buildWavFromPcm(testing.allocator, pcm, 1, 8000, 16);
    defer testing.allocator.free(wav);
    try s.loadFromMemory(wav, true);
    const lp2 = s.low_pass_node orelse return error.NoLowPassAfterReload;
    target = s.sound.engineNode.baseNode.pOutputBuses[0].pInputNode;
    try testing.expectEqual(@as(?*openmiles.ma.ma_node, @ptrCast(&lp2.baseNode)), @as(?*openmiles.ma.ma_node, @ptrCast(target)));
    target = lp2.baseNode.pOutputBuses[0].pInputNode;
    try testing.expectEqual(endpoint, @as(?*openmiles.ma.ma_node, @ptrCast(target)));
    // A cutoff set before any load installs on load (stored state).
    const drv2 = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer drv2.deinit();
    const s2 = try openmiles.Sample.init(drv2);
    defer s2.deinit();
    api_stream.AIL_set_stream_low_pass_cut_off(s2, 0.5);
    try testing.expect(s2.low_pass_node == null);
    try s2.loadFromMemory(wav, true);
    try testing.expect(s2.low_pass_node != null);
}

test "v9 bus allocation is bounded; freeing reopens the slots" {
    const drv = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer drv.deinit();
    for (0..openmiles.max_mixer_buses) |_| {
        _ = api_v9.AIL_allocate_bus(drv) orelse return error.NoBus;
    }
    // One past the cap: no bus, and the registry does not grow.
    try testing.expect(api_v9.AIL_allocate_bus(drv) == null);
    try testing.expectEqual(openmiles.max_mixer_buses, drv.buses.items.len);
    api_v9.AIL_free_all_busses(drv);
    _ = api_v9.AIL_allocate_bus(drv) orelse return error.NoBusAfterFree;
    try testing.expectEqual(@as(usize, 1), drv.buses.items.len);
}

test "v8 sample channel_count and loop_block report real state" {
    const s = try loadedSample(testing.allocator, 128, 1, 8000); // mono
    const drv = s.driver;
    defer drv.deinit();
    defer s.deinit();
    var mask: u32 = 0;
    try testing.expectEqual(@as(i32, 1), api_v8.AIL_sample_channel_count(s, &mask)); // mono
    // SDK: standard WAVs report channel_mask = ~0U ("default mapping"), not a
    // pre-resolved speaker mask.
    try testing.expectEqual(~@as(u32, 0), mask);
    // No loop block set: offsets are 0 and the return is the loop count
    // (orig_loop_count, default 1; the SDK returns the count, not a found-flag).
    var ls: i32 = -1;
    var le: i32 = -1;
    try testing.expectEqual(@as(i32, 1), api_v8.AIL_sample_loop_block(s, &ls, &le));
    try testing.expectEqual(@as(i32, 0), ls);
    try testing.expectEqual(@as(i32, 0), le);
    // After AIL_set_sample_loop_count(3), loop_block returns the original 3,
    // while AIL_sample_loop_count returns the (pre-play) remaining, also 3.
    api_digital.AIL_set_sample_loop_count(s, 3);
    try testing.expectEqual(@as(i32, 3), api_v8.AIL_sample_loop_block(s, null, null));
    try testing.expectEqual(@as(i32, 3), api_digital.AIL_sample_loop_count(s));
    // SDK null guards: AIL_API_sample_loop_count and
    // AIL_API_sample_buffer_available both return -1 on a null handle, not 0.
    try testing.expectEqual(@as(i32, -1), api_digital.AIL_sample_loop_count(null));
    try testing.expectEqual(@as(i32, -1), api_v8.AIL_sample_buffer_available(null));
}

test "v8 5.1 volume levels round-trip and volume_pan channel order" {
    const drv = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer drv.deinit();
    const s = try openmiles.Sample.init(drv);
    defer s.deinit();
    // SDK channel order: f_left, f_right, b_left, b_right, center, sub.
    api_v8.AIL_set_sample_51_volume_levels(s, 0.1, 0.2, 0.3, 0.4, 0.5, 0.6);
    var f_left: f32 = 0;
    var f_right: f32 = 0;
    var b_left: f32 = 0;
    var b_right: f32 = 0;
    var center: f32 = 0;
    var sub: f32 = 0;
    api_v8.AIL_sample_51_volume_levels(s, &f_left, &f_right, &b_left, &b_right, &center, &sub);
    try testing.expect(@abs(f_left - 0.1) < 0.001 and @abs(f_right - 0.2) < 0.001);
    try testing.expect(@abs(b_left - 0.3) < 0.001 and @abs(b_right - 0.4) < 0.001);
    try testing.expect(@abs(center - 0.5) < 0.001 and @abs(sub - 0.6) < 0.001);

    // Levels reported after set_51_volume_pan use the same channel order:
    // with pan=fb_pan=0.5 and volume=1, center/sub carry their levels (1.0)
    // and the four corners get left*front etc.; center must not land in a
    // back-channel slot.
    api_v8.AIL_set_sample_51_volume_pan(s, 1.0, 0.5, 0.5, 1.0, 1.0);
    api_v8.AIL_sample_51_volume_levels(s, &f_left, &f_right, &b_left, &b_right, &center, &sub);
    try testing.expectEqual(@as(f32, 1.0), center); // sv*center_level = 1
    try testing.expectEqual(@as(f32, 1.0), sub); // sv*sub_level = 1
    const corner = 0.812252196 * 0.812252196; // (left=front)*front
    try testing.expect(@abs(f_left - corner) < 0.001 and @abs(b_right - corner) < 0.001);
}

test "v8 WAV cue markers parse from cue/labl chunks" {
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    defer buf.deinit(testing.allocator);
    const al = testing.allocator;
    const H = struct {
        b: *std.ArrayListUnmanaged(u8),
        a: std.mem.Allocator,
        fn s(self: @This(), bytes: []const u8) !void {
            try self.b.appendSlice(self.a, bytes);
        }
        fn u32le(self: @This(), v: u32) !void {
            var t: [4]u8 = undefined;
            std.mem.writeInt(u32, &t, v, .little);
            try self.b.appendSlice(self.a, &t);
        }
        fn u16le(self: @This(), v: u16) !void {
            var t: [2]u8 = undefined;
            std.mem.writeInt(u16, &t, v, .little);
            try self.b.appendSlice(self.a, &t);
        }
    };
    const h = H{ .b = &buf, .a = al };
    try h.s("RIFF");
    const riff_size_pos = buf.items.len;
    try h.u32le(0); // patched later
    try h.s("WAVE");
    try h.s("fmt ");
    try h.u32le(16);
    try h.u16le(1);
    try h.u16le(1);
    try h.u32le(8000);
    try h.u32le(16000);
    try h.u16le(2);
    try h.u16le(16);
    try h.s("data");
    try h.u32le(0);
    try h.s("cue ");
    try h.u32le(4 + 48); // count field + two 24-byte cue points
    try h.u32le(2); // count
    // cue point 0
    try h.u32le(1); // id
    try h.u32le(100); // position
    try h.s("data");
    try h.u32le(0);
    try h.u32le(0);
    try h.u32le(100); // sampleOffset
    // cue point 1 (exercises the n*24 stride)
    try h.u32le(2); // id
    try h.u32le(500); // position
    try h.s("data");
    try h.u32le(0);
    try h.u32le(0);
    try h.u32le(500); // sampleOffset
    try h.s("LIST");
    try h.u32le(4 + (8 + 10) + (8 + 8)); // adtl + labl("start") + labl("end")
    try h.s("adtl");
    try h.s("labl");
    try h.u32le(4 + 6); // id + "start\0"
    try h.u32le(1); // cue id
    try h.s("start\x00");
    try h.s("labl");
    try h.u32le(4 + 4); // id + "end\0"
    try h.u32le(2); // cue id
    try h.s("end\x00");
    std.mem.writeInt(u32, buf.items[riff_size_pos..][0..4], @intCast(buf.items.len - 8), .little);

    const img: *const anyopaque = @ptrCast(buf.items.ptr);
    try testing.expectEqual(@as(i32, 2), api_v8.AIL_WAV_marker_count(img));
    var name: ?[*:0]const u8 = null;
    try testing.expectEqual(@as(i32, 100), api_v8.AIL_WAV_marker_by_index(img, 0, &name));
    try testing.expect(name != null);
    try testing.expectEqualStrings("start", std.mem.span(name.?));
    // Second marker: the 24-byte stride must land on cue point 1 and its label.
    try testing.expectEqual(@as(i32, 500), api_v8.AIL_WAV_marker_by_index(img, 1, &name));
    try testing.expectEqualStrings("end", std.mem.span(name.?));
    // Out-of-range and negative indices return -1 (SDK guard).
    try testing.expectEqual(@as(i32, -1), api_v8.AIL_WAV_marker_by_index(img, 2, &name));
    try testing.expectEqual(@as(i32, -1), api_v8.AIL_WAV_marker_by_index(img, -1, &name));
    try testing.expectEqual(@as(i32, 100), api_v8.AIL_WAV_marker_by_name(img, "start"));
    try testing.expectEqual(@as(i32, 500), api_v8.AIL_WAV_marker_by_name(img, "end"));
    // Identity compare, not bytes: a differently cased query answers the
    // same marker, as bank/event names do.
    try testing.expectEqual(@as(i32, 100), api_v8.AIL_WAV_marker_by_name(img, "START"));
    try testing.expectEqual(@as(i32, -1), api_v8.AIL_WAV_marker_by_name(img, "nope"));
    // Null-image guards.
    try testing.expectEqual(@as(i32, 0), api_v8.AIL_WAV_marker_count(null));
    try testing.expectEqual(@as(i32, -1), api_v8.AIL_WAV_marker_by_name(null, "start"));
}

test "v9 bus limiter: soft-clip math + attach/detach lifecycle" {
    // Soft-clip: below the knee passes through; peaks saturate below unity.
    try testing.expect(@abs(openmiles.LimiterNode.softClip(0.5) - 0.5) < 0.0001);
    const hi = openmiles.LimiterNode.softClip(2.0);
    try testing.expect(hi > 0.7 and hi < 1.0);
    try testing.expect(@abs(openmiles.LimiterNode.softClip(-2.0) + hi) < 0.0001); // odd symmetry
    // The tabulated curve must still track tanh over its whole useful range: the
    // table replaces a libm call per sample, and this is what bounds that cost.
    var step: usize = 0;
    while (step <= 400) : (step += 1) {
        const x = 0.7 + @as(f32, @floatFromInt(step)) * 0.01; // 0.7 .. 4.7
        const shaped = openmiles.LimiterNode.softClip(x);
        const want = 0.7 + 0.3 * @as(f32, @floatCast(std.math.tanh(@as(f64, @floatFromInt(step)) * 0.01 / 0.3)));
        try testing.expect(@abs(shaped - want) < 1e-5);
    }
    // Past the table the curve saturates at unity, and NaN stays non-finite.
    try testing.expectEqual(@as(f32, 1.0), openmiles.LimiterNode.softClip(1e6));
    try testing.expect(std.math.isNan(openmiles.LimiterNode.softClip(std.math.nan(f32))));

    const drv = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer drv.deinit();
    const bus = api_v9.AIL_allocate_bus(drv) orelse return error.NoBus;
    const mb: *openmiles.MixBus = @ptrCast(@alignCast(bus));
    api_v9.AIL_bus_enable_limiter(drv, 0, 1);
    try testing.expect(mb.limiter != null);
    // A repeat enable keeps the same installed node (no churn).
    const installed = mb.limiter.?;
    api_v9.AIL_bus_enable_limiter(drv, 0, 1);
    try testing.expectEqual(installed, mb.limiter.?);
    api_v9.AIL_bus_enable_limiter(drv, 0, 0);
    try testing.expect(mb.limiter == null);
    api_v9.AIL_bus_enable_limiter(drv, 0, 1); // re-enable; freed by driver deinit
}

test "v9 bus limiter process: early loud sample still soft-clips whole block" {
    // Process-level pin for the peak scan's early exit: a loud sample at
    // frame 0 (and a NaN at frame 0) must route the whole block through
    // softClip exactly as the full scan did, trailing quiet samples intact.
    var in_buf = [8]f32{ 2.0, -2.0, 0.5, -0.5, 0.25, -0.25, 0.0, -0.0 };
    var out_buf = [8]f32{ 9, 9, 9, 9, 9, 9, 9, 9 };
    var ip: [*c]const f32 = &in_buf;
    var op: [*c]f32 = &out_buf;
    var inc: u32 = 4;
    var outc: u32 = 4;
    openmiles.LimiterNode.process(null, &ip, &inc, &op, &outc);
    for (0..8) |i| {
        try testing.expectEqual(openmiles.LimiterNode.softClip(in_buf[i]), out_buf[i]);
    }
    // Quiet block: verbatim copy, -0.0 bit preserved.
    var qin = [4]f32{ 0.5, -0.5, 0.0, -0.0 };
    var qout = [4]f32{ 9, 9, 9, 9 };
    var qip: [*c]const f32 = &qin;
    var qop: [*c]f32 = &qout;
    var qc: u32 = 2;
    openmiles.LimiterNode.process(null, &qip, &qc, &qop, &qc);
    try testing.expectEqual(@as(u32, 0x8000_0000), @as(u32, @bitCast(qout[3])));
    // NaN first: routes per-sample, NaN passes through, loud still clipped.
    var nin = [4]f32{ std.math.nan(f32), 2.0, 0.5, -0.5 };
    var nout = [4]f32{ 9, 9, 9, 9 };
    var nip: [*c]const f32 = &nin;
    var nop: [*c]f32 = &nout;
    var nc: u32 = 2;
    openmiles.LimiterNode.process(null, &nip, &nc, &nop, &nc);
    try testing.expect(std.math.isNan(nout[0]));
    try testing.expectEqual(openmiles.LimiterNode.softClip(2.0), nout[1]);
    try testing.expectEqual(@as(f32, 0.5), nout[2]);
    // Loud sample mid-block: the quiet prefix bulk-copies verbatim (-0.0
    // kept) and the tail soft-clips, exactly as a per-sample pass would.
    var min_buf = [8]f32{ 0.5, -0.0, 2.0, -2.0, 0.25, -0.25, 0.0, -0.0 };
    var mout = [8]f32{ 9, 9, 9, 9, 9, 9, 9, 9 };
    var mip: [*c]const f32 = &min_buf;
    var mop: [*c]f32 = &mout;
    var mc: u32 = 4;
    openmiles.LimiterNode.process(null, &mip, &mc, &mop, &mc);
    for (min_buf, mout) |iv, ov| {
        try testing.expectEqual(@as(u32, @bitCast(openmiles.LimiterNode.softClip(iv))), @as(u32, @bitCast(ov)));
    }
    // In-place loud-mid block matches too (no bulk copy needed). Compare
    // against the separate-buffer result, not softClip of the mutated input.
    min_buf = .{ 0.5, -0.0, 2.0, -2.0, 0.25, -0.25, 0.0, -0.0 };
    var mip_out: [*c]f32 = @ptrCast(&min_buf);
    openmiles.LimiterNode.process(null, &mip, &mc, &mip_out, &mc);
    for (min_buf, mout) |iv, ov| {
        try testing.expectEqual(@as(u32, @bitCast(ov)), @as(u32, @bitCast(iv)));
    }
}

test "v9 bus compressor installs and reduces peaks" {
    const drv = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer drv.deinit();
    const bus = api_v9.AIL_allocate_bus(drv) orelse return error.NoBus;
    const mb: *openmiles.MixBus = @ptrCast(@alignCast(bus));
    try testing.expectEqual(@as(i32, 1), api_v9.AIL_install_bus_compressor(drv, 0, 0, -1));
    try testing.expect(mb.compressor != null);
    // A repeat install keeps the same installed node (no churn).
    const installed = mb.compressor.?;
    try testing.expectEqual(@as(i32, 1), api_v9.AIL_install_bus_compressor(drv, 0, 0, -1));
    try testing.expectEqual(installed, mb.compressor.?);
    // Drive a loud block through the node's process and confirm the envelope
    // pulls gain below unity (peaks are compressed).
    const node = mb.compressor.?;
    var in_buf: [64]f32 = @splat(0.9); // 32 stereo frames at 0.9 (> threshold 0.5)
    var out_buf: [64]f32 = @splat(0);
    var ip: [*c]const f32 = &in_buf;
    var op: [*c]f32 = &out_buf;
    var inc: u32 = 32;
    var outc: u32 = 32;
    openmiles.CompressorNode.process(@ptrCast(node), &ip, &inc, &op, &outc);
    try testing.expect(node.env < 1.0); // gain reduced
    try testing.expect(out_buf[0] < 0.9); // output attenuated
}

test "compressor survives an infinite peak" {
    // One Inf frame used to make the target Inf/Inf = NaN and pin the
    // envelope at NaN for the life of the bus.
    const drv = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer drv.deinit();
    const bus = api_v9.AIL_allocate_bus(drv) orelse return error.NoBus;
    const mb: *openmiles.MixBus = @ptrCast(@alignCast(bus));
    try testing.expectEqual(@as(i32, 1), api_v9.AIL_install_bus_compressor(drv, 0, 0, -1));
    const node = mb.compressor.?;
    var in_buf: [64]f32 = @splat(std.math.inf(f32));
    var out_buf: [64]f32 = @splat(0);
    var ip: [*c]const f32 = &in_buf;
    var op: [*c]f32 = &out_buf;
    var inc: u32 = 32;
    var outc: u32 = 32;
    openmiles.CompressorNode.process(@ptrCast(node), &ip, &inc, &op, &outc);
    // Pin the recovery, not just finiteness: an Inf peak targets 1/ratio
    // (0.25), so the envelope must move from 1.0 toward it and stay finite.
    // A NaN target would pin env at NaN; a no-op branch would leave it at 1.0.
    try testing.expect(std.math.isFinite(node.env));
    try testing.expect(node.env < 1.0);
    // And the next clean block still comes out finite and attenuated.
    var in2: [64]f32 = @splat(0.9);
    var out2: [64]f32 = @splat(0);
    ip = &in2;
    op = &out2;
    openmiles.CompressorNode.process(@ptrCast(node), &ip, &inc, &op, &outc);
    try testing.expect(std.math.isFinite(out2[0]));
    try testing.expect(@abs(out2[0]) < 0.9);
}

test "compressor does not let one NaN frame poison the envelope" {
    const drv2 = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer drv2.deinit();
    const bus2 = api_v9.AIL_allocate_bus(drv2) orelse return error.NoBus;
    const mb2: *openmiles.MixBus = @ptrCast(@alignCast(bus2));
    try testing.expectEqual(@as(i32, 1), api_v9.AIL_install_bus_compressor(drv2, 0, 0, -1));
    const node2 = mb2.compressor.?;
    node2.env = 0.5;
    // Peak via @max is 0.9 (the NaN channel is absorbed), so target/env stay
    // finite and the frame's outputs are NaN * env / finite * env. The
    // envelope must remain finite for the clean second frame.
    var in_buf2: [4]f32 = .{ std.math.nan(f32), 0.9, 0.9, 0.9 };
    var out_buf2: [4]f32 = @splat(0);
    var ip2: [*c]const f32 = &in_buf2;
    var op2: [*c]f32 = &out_buf2;
    var inc2: u32 = 2;
    var outc2: u32 = 2;
    openmiles.CompressorNode.process(@ptrCast(node2), &ip2, &inc2, &op2, &outc2);
    try testing.expect(std.math.isFinite(node2.env));
    try testing.expect(std.math.isFinite(out_buf2[2]));
}

test "compressor unity envelope: quiet prefix copies verbatim, loud tail compresses" {
    // At env==1 the quiet-or-NaN prefix passes through bit-for-bit (-0.0,
    // NaN operand absorbed by @max) and only the loud tail moves the
    // envelope; the result matches a per-frame pass over the same bytes.
    const drv3 = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer drv3.deinit();
    const bus3 = api_v9.AIL_allocate_bus(drv3) orelse return error.NoBus;
    const mb3: *openmiles.MixBus = @ptrCast(@alignCast(bus3));
    try testing.expectEqual(@as(i32, 1), api_v9.AIL_install_bus_compressor(drv3, 0, 0, -1));
    const node3 = mb3.compressor.?;
    node3.env = 1.0;
    var in_buf3 = [12]f32{ 0.25, -0.0, std.math.nan(f32), 0.25, 0.9, 0.9, 0.9, 0.9, 0.1, -0.1, 0.0, -0.0 };
    var out_buf3: [12]f32 = @splat(9);
    var ip3: [*c]const f32 = &in_buf3;
    var op3: [*c]f32 = &out_buf3;
    var c3: u32 = 6;
    openmiles.CompressorNode.process(@ptrCast(node3), &ip3, &c3, &op3, &c3);
    // Quiet prefix (frames 0-1) verbatim, -0.0 kept; NaN frame passes.
    try testing.expectEqual(@as(u32, @bitCast(in_buf3[0])), @as(u32, @bitCast(out_buf3[0])));
    try testing.expectEqual(@as(u32, 0x8000_0000), @as(u32, @bitCast(out_buf3[1])));
    try testing.expect(std.math.isNan(out_buf3[2]));
    try testing.expectEqual(in_buf3[3], out_buf3[3]);
    // Loud tail compressed, envelope below unity and finite.
    try testing.expect(out_buf3[4] < in_buf3[4]);
    try testing.expect(node3.env < 1.0 and std.math.isFinite(node3.env));
    // All-quiet unity block: verbatim copy, env stays 1.0.
    var qin3 = [4]f32{ 0.1, -0.0, 0.2, -0.2 };
    var qout3: [4]f32 = @splat(9);
    var qip3: [*c]const f32 = &qin3;
    var qop3: [*c]f32 = &qout3;
    var qc3: u32 = 2;
    const node3b = mb3.compressor.?;
    node3b.env = 1.0;
    openmiles.CompressorNode.process(@ptrCast(node3b), &qip3, &qc3, &qop3, &qc3);
    for (qin3, qout3) |iv, ov| {
        try testing.expectEqual(@as(u32, @bitCast(iv)), @as(u32, @bitCast(ov)));
    }
    try testing.expectEqual(@as(f32, 1.0), node3b.env);
}

test "infinite volume levels store a finite float volume" {
    const s = try loadedSample(testing.allocator, 64, 1, 8000);
    const drv = s.driver;
    defer drv.deinit();
    defer s.deinit();

    s.setVolumeLevels(1.0, std.math.inf(f32));
    var vol: f32 = 0;
    var pan: f32 = 0;
    api_v7.AIL_sample_volume_pan(s, &vol, &pan);
    // Left=1.0, right=Inf: ratio=Inf, pan pins to 1.0, save_volume=Inf, so
    // the float volume must fall back to the clamped peak (1.0) - not merely
    // be finite (0.0 would pass that yet silence a full-volume sample).
    try testing.expectEqual(@as(f32, 1.0), vol);
    try testing.expectEqual(@as(f32, 1.0), pan);
    try testing.expectEqual(@as(i32, 127), api_digital.AIL_sample_volume(s));
    try testing.expectEqual(@as(i32, 127), api_digital.AIL_sample_pan(s));
}

var mix_cb_hits: u32 = 0;
fn testMixCb(_: ?*openmiles.DigitalDriver) callconv(.winapi) void {
    mix_cb_hits += 1;
}
test "v9 register_mix_callback fires per engine mix" {
    const drv = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer drv.deinit();
    mix_cb_hits = 0;
    const prev = api_v9.AIL_register_mix_callback(drv, @ptrCast(@constCast(&testMixCb)));
    try testing.expect(prev == null); // no previous callback
    // The engine fires mixDispatch per mixed block on a real device; invoke it
    // directly here (noDevice test mode) to confirm it routes to the callback.
    openmiles.DigitalDriver.mixDispatch(@ptrCast(drv), null, 0);
    openmiles.DigitalDriver.mixDispatch(@ptrCast(drv), null, 0);
    try testing.expectEqual(@as(u32, 2), mix_cb_hits);
    // Unregister; returns our callback as the previous one.
    const back = api_v9.AIL_register_mix_callback(drv, null);
    try testing.expect(back != null);
}

test "v8 playback delay + MMX available" {
    const drv = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer drv.deinit();
    const s = try openmiles.Sample.init(drv);
    defer s.deinit();
    api_v8.AIL_set_sample_playback_delay(s, 250);
    try testing.expectEqual(@as(i32, 250), api_v8.AIL_sample_playback_delay(s));
    try testing.expectEqual(@as(i32, 1), api_digital.AIL_MMX_available());
}

test "playback delay holds the voice until the delay elapses on the engine clock" {
    const allocator = testing.allocator;
    const drv = try openmiles.DigitalDriver.init(allocator, 44100, 16, 2);
    defer drv.deinit();
    const s = try openmiles.Sample.init(drv);
    defer s.deinit();
    const wav = try zeroWav(allocator);
    defer allocator.free(wav);
    try s.loadFromMemory(wav, true);

    // No delay: the voice starts in the next mixed buffer.
    api_digital.AIL_start_sample(s);
    try testing.expectEqual(@as(u64, 0), s.scheduled_start_frames);

    // 250 ms at 44100 is 11025 frames past the engine clock's reading at start.
    api_v8.AIL_set_sample_playback_delay(s, 250);
    api_digital.AIL_start_sample(s);
    const delayed: u64 = 11025;
    try testing.expect(s.scheduled_start_frames >= delayed);
    try testing.expect(s.scheduled_start_frames < delayed + 44100 / 10);

    // The delay is an attribute, so it applies to every start until cleared.
    api_digital.AIL_start_sample(s);
    try testing.expect(s.scheduled_start_frames >= delayed);
    api_v8.AIL_set_sample_playback_delay(s, 0);
    api_digital.AIL_start_sample(s);
    try testing.expectEqual(@as(u64, 0), s.scheduled_start_frames);

    // An absolute AIL_schedule_start_sample still wins over the relative delay.
    api_v8.AIL_set_sample_playback_delay(s, 250);
    api_v9.AIL_schedule_start_sample(s, 500);
    try testing.expectEqual(
        @as(u64, 22050),
        s.scheduled_start_frames,
    );
}

test "MP3 inspector parses real Layer III frames" {
    // Two MPEG-1 Layer III frames, 128 kbps, 44100 Hz, stereo (header FF FB 90 00).
    // frame size = 144*128000/44100 = 417 bytes each.
    const frame_size = 417;
    var img: [frame_size * 2]u8 = @splat(0);
    inline for (.{ 0, frame_size }) |base| {
        img[base + 0] = 0xFF;
        img[base + 1] = 0xFB;
        img[base + 2] = 0x90;
        img[base + 3] = 0x00;
    }
    var es: openmiles.mp3.MP3_INFO = undefined;
    api_v7.AIL_inspect_MP3(&es, &img, img.len); // void in the SDK; success is shown by enumerate below
    // First frame.
    try testing.expectEqual(@as(i32, 1), api_v7.AIL_enumerate_MP3_frames(&es));
    try testing.expectEqual(@as(i32, 44100), es.sample_rate);
    try testing.expectEqual(@as(i32, 128000), es.bit_rate);
    try testing.expectEqual(@as(i32, 2), es.channels_per_sample);
    try testing.expectEqual(@as(i32, 1152), es.samples_per_frame);
    try testing.expectEqual(@as(i32, 0), es.byte_offset);
    // Second frame at offset 417.
    try testing.expectEqual(@as(i32, 1), api_v7.AIL_enumerate_MP3_frames(&es));
    try testing.expectEqual(@as(i32, frame_size), es.byte_offset);
    // End.
    try testing.expectEqual(@as(i32, 0), api_v7.AIL_enumerate_MP3_frames(&es));
}

// A free-format header (bitrate_index 0) computes to a zero-byte frame.
// Reported as a valid frame, it advanced neither the cursor nor the
// remaining-byte count: AIL_enumerate_MP3_frames returned 1
// forever on the same header, so the app's `while (AIL_enumerate_MP3_frames(&s))`
// loop never terminated. The enumerator must skip past it and reach the end.
test "MP3 inspector refuses an image_size past the load bound" {
    // enumerateFrames slices ptr[0..bytes_left] from the inspected size, so
    // a size past max_file_load_bytes is a lying length over a shorter
    // buffer: the state stays zeroed and no frame is reported.
    var img: [16]u8 = @splat(0);
    img[0] = 0xFF;
    img[1] = 0xFB;
    img[2] = 0x90;
    var es: openmiles.mp3.MP3_INFO = undefined;
    const huge: i32 = @intCast(openmiles.max_file_load_bytes + 1);
    api_v7.AIL_inspect_MP3(&es, &img, huge);
    try testing.expectEqual(@as(i32, 0), es.MP3_image_size);
    try testing.expectEqual(@as(i32, 0), api_v7.AIL_enumerate_MP3_frames(&es));
}

test "MP3 inspector skips a free-format zero-length frame instead of looping" {
    // A valid 128 kbps frame (FF FB 90 00, 417 bytes) followed by two free-format
    // headers (bitrate_index 0) that no tabulated bitrate can size.
    var img: [417 + 8]u8 = @splat(0);
    inline for (.{ 0, 417, 421 }) |base| {
        img[base + 0] = 0xFF;
        img[base + 1] = 0xFB;
        img[base + 2] = 0x90;
        img[base + 3] = 0x00;
    }
    img[417 + 2] = 0x00; // bitrate_index 0 → free format
    img[421 + 2] = 0x00;
    var es: openmiles.mp3.MP3_INFO = undefined;
    api_v7.AIL_inspect_MP3(&es, &img, img.len);

    try testing.expectEqual(@as(i32, 1), api_v7.AIL_enumerate_MP3_frames(&es));
    try testing.expectEqual(@as(i32, 0), es.byte_offset);
    try testing.expectEqual(@as(i32, 128000), es.bit_rate);
    // The two free-format headers are not frames; the scan runs off the end.
    try testing.expectEqual(@as(i32, 0), api_v7.AIL_enumerate_MP3_frames(&es));
}

test "MP3 bitrate/sample-rate tables match the MPEG Layer III spec" {
    // The inspector tests only probe a couple of table entries; lock the full
    // MPEG-1 / MPEG-2(.5) Layer III bitrate and sample-rate tables so a corrupted
    // entry (e.g. a wrong 320 kbps or 48 kHz value) is caught directly.
    const br = openmiles.mp3.MPEG_bit_rate;
    // MPEG-2/2.5 Layer III bitrates (index 0 = free).
    try testing.expectEqualSlices(i32, &.{ 0, 8000, 16000, 24000, 32000, 40000, 48000, 56000, 64000, 80000, 96000, 112000, 128000, 144000, 160000 }, &br[0]);
    // MPEG-1 Layer III bitrates.
    try testing.expectEqualSlices(i32, &.{ 0, 32000, 40000, 48000, 56000, 64000, 80000, 96000, 112000, 128000, 160000, 192000, 224000, 256000, 320000 }, &br[1]);
    const sr = openmiles.mp3.MPEG_sample_rate;
    try testing.expectEqualSlices(i32, &.{ 22050, 24000, 16000, 22050 }, &sr[0][0]); // MPEG-2
    try testing.expectEqualSlices(i32, &.{ 44100, 48000, 32000, 44100 }, &sr[0][1]); // MPEG-1
    try testing.expectEqualSlices(i32, &.{ 11025, 12000, 8000, 11025 }, &sr[1][0]); // MPEG-2.5
}

test "MP3 inspector: mono channel mode and 192 kbps bitrate index" {
    // MPEG-1 Layer III, 192 kbps, 44100 Hz, MONO. Header FF FB B0 C0:
    //   byte2 = 1011(idx 11 -> 192k) 00(44100) 0(pad) 0  = 0xB0
    //   byte3 = 11(mono) ...                              = 0xC0
    // Exercises a different bitrate-table index and the mono channel mode than
    // the stereo/128k case above. frame size = 144*192000/44100 = 626; two frames
    // so the first is confirmed by the second's sync.
    const frame_size = 626;
    var img: [frame_size * 2]u8 = @splat(0);
    inline for (.{ 0, frame_size }) |base| {
        img[base + 0] = 0xFF;
        img[base + 1] = 0xFB;
        img[base + 2] = 0xB0;
        img[base + 3] = 0xC0;
    }
    var es: openmiles.mp3.MP3_INFO = undefined;
    api_v7.AIL_inspect_MP3(&es, &img, img.len); // void in the SDK; success is shown by enumerate below
    try testing.expectEqual(@as(i32, 1), api_v7.AIL_enumerate_MP3_frames(&es));
    try testing.expectEqual(@as(i32, 44100), es.sample_rate);
    try testing.expectEqual(@as(i32, 192000), es.bit_rate);
    try testing.expectEqual(@as(i32, 1), es.channels_per_sample); // mono
    try testing.expectEqual(@as(i32, 1152), es.samples_per_frame);
}

test "MP3 inspector: MPEG-2 Layer III is 576 samples/frame at the lower rates" {
    // MPEG-2 Layer III, 64 kbps, 22050 Hz, stereo. Header FF F3 80 00:
    //   byte1 = 1111 0011: sync, version 10 (MPEG-2), layer 01 (L3), protection 1
    //   byte2 = 1000(idx 8 -> 64k in the MPEG-2 table) 00(22050) 0(pad) 0 = 0x80
    // MPEG-2/2.5 Layer III has half the samples per frame (576, not 1152) and
    // frame-size multiplier 72, not 144: frame size = 72*64000/22050 = 208.
    const frame_size = 208;
    var img: [frame_size * 2]u8 = @splat(0);
    inline for (.{ 0, frame_size }) |base| {
        img[base + 0] = 0xFF;
        img[base + 1] = 0xF3;
        img[base + 2] = 0x80;
        img[base + 3] = 0x00;
    }
    var es: openmiles.mp3.MP3_INFO = undefined;
    api_v7.AIL_inspect_MP3(&es, &img, img.len); // void in the SDK; success is shown by enumerate below
    try testing.expectEqual(@as(i32, 1), api_v7.AIL_enumerate_MP3_frames(&es));
    try testing.expectEqual(@as(i32, 22050), es.sample_rate);
    try testing.expectEqual(@as(i32, 64000), es.bit_rate);
    try testing.expectEqual(@as(i32, 2), es.channels_per_sample); // stereo
    try testing.expectEqual(@as(i32, 576), es.samples_per_frame); // half of MPEG-1
}

test "event constructor + decoder round-trip (byte-faithful text)" {
    const ev = api_v8.AIL_create_event() orelse return error.NoEvent;
    _ = api_v9.AIL_add_clear_state_event_step(ev);
    _ = api_v8.AIL_add_comment_event_step(ev, "hello");
    _ = api_v9.AIL_add_exec_event_event_step(ev, "boom");
    const str = api_v8.AIL_close_event(ev) orelse return error.NoStr;
    defer std.c.free(str);
    // Byte-exact Miles text.
    try testing.expectEqualStrings("9;4;<;4;hello;=;boom;", std.mem.span(@as([*:0]const u8, @ptrCast(str))));
    // Decode each step.
    var buf: [512]u8 align(8) = undefined;
    var sp: ?*openmiles.event.EVENT_STEP_INFO = null;
    var cur: ?*const anyopaque = @ptrCast(str);
    // clear_state
    cur = api_v8.AIL_next_event_step(cur, &sp, &buf, buf.len);
    try testing.expectEqual(@backingInt(openmiles.event.StepType.clear_state), sp.?.type);
    // comment "hello"
    cur = api_v8.AIL_next_event_step(cur, &sp, &buf, buf.len);
    try testing.expectEqual(@backingInt(openmiles.event.StepType.comment), sp.?.type);
    const c = sp.?.u.comment.comment;
    try testing.expectEqualStrings("hello", c.str.?[0..@intCast(c.len)]);
    // exec_event "boom"
    cur = api_v8.AIL_next_event_step(cur, &sp, &buf, buf.len);
    try testing.expectEqual(@backingInt(openmiles.event.StepType.exec_event), sp.?.type);
    const e2 = sp.?.u.exec.eventname;
    try testing.expectEqualStrings("boom", e2.str.?[0..@intCast(e2.len)]);
    // end
    cur = api_v8.AIL_next_event_step(cur, &sp, &buf, buf.len);
    try testing.expect(cur == null);
}

test "event decoder rejects a step-type tag outside the enum range" {
    // A step-type byte is file data; '0' and '@' decode to tags the StepType enum
    // has no case for, and must end the walk instead of trapping the conversion.
    var buf: [256]u8 align(8) = undefined;
    var step: openmiles.event.EVENT_STEP_INFO = undefined;
    for ([_][:0]const u8{ "0;4;", "@;4;" }) |bad| {
        try testing.expect(openmiles.event.nextStep(bad.ptr, &step, &buf) == null);
    }
    // A leading version header still decodes into the step after it.
    const ok = openmiles.event.nextStep("9;4;<;", &step, &buf).?;
    try testing.expectEqual(@backingInt(openmiles.event.StepType.clear_state), step.type);
    try testing.expect(ok[0] == 0);
}

test "event decoder bounds the version-header chain" {
    // A crafted bank can repeat the header; each one re-enters the decoder, so
    // the chain has to end somewhere instead of eating the stack.
    var buf: [256]u8 align(8) = undefined;
    var step: openmiles.event.EVENT_STEP_INFO = undefined;
    const chained = "9;4;9;4;9;4;9;4;9;4;9;4;<;";
    try testing.expect(openmiles.event.nextStep(chained.ptr, &step, &buf) == null);

    // Boundary: max_version_headers (4) chained headers still decode the
    // following step; a fifth header refuses the event. A bound tightened
    // or loosened by one would pass the over-long chain above while
    // breaking real banks (or the stack guard) at the limit.
    var step2: openmiles.event.EVENT_STEP_INFO = undefined;
    const at_limit = "9;4;9;4;9;4;9;4;<;";
    const after = openmiles.event.nextStep(at_limit.ptr, &step2, &buf) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(i32, @backingInt(openmiles.event.StepType.clear_state)), step2.type);
    try testing.expect(after[0] == 0);
    const past_limit = "9;4;9;4;9;4;9;4;9;4;<;";
    try testing.expect(openmiles.event.nextStep(past_limit.ptr, &step2, &buf) == null);
}

test "DLS unload C-ABI variants free a loaded soundfont" {
    // Built from minimalSf2 rather than the gitignored test_media/test.sf2
    // fixture: the fixture path skipped on every CI checkout, so the four
    // unload variants went untested there. Each variant frees the bank, so
    // reload a fresh one before the next; the size the bank recorded goes
    // with it, or AIL_DLS_get_info would report an unloaded bank's length.
    const hm = try openmiles.MidiDriver.init(testing.allocator);
    defer hm.deinit();
    var image: [4096]u8 = undefined;
    const image_len = minimalSf2(&image, 0);
    inline for (.{
        api_dls.AIL_DLS_unload,
        api_dls.AIL_DLS_unload_file,
        api_dls.DLSClose,
        api_dls.DLSUnloadFile,
    }) |unloadFn| {
        const bank = api_dls.AIL_DLS_load_memory(hm, @ptrCast(&image), 0) orelse return error.SoundfontLoadFailed;
        try testing.expect(hm.soundfont != null);
        try testing.expectEqual(@intFromPtr(bank), @intFromPtr(hm.soundfont.?));
        try testing.expectEqual(@as(u32, 1), hm.soundfont_refs);
        // A second load of the same image hands back the same bank with a
        // second reference, so the first unload below answers only that
        // load and the bank (and its size) stay.
        const again = api_dls.AIL_DLS_load_memory(hm, @ptrCast(&image), 0) orelse return error.SoundfontLoadFailed;
        try testing.expectEqual(bank, again);
        try testing.expectEqual(@as(u32, 2), hm.soundfont_refs);
        unloadFn(hm, bank);
        try testing.expect(hm.soundfont != null);
        try testing.expectEqual(@as(u32, 1), hm.soundfont_refs);
        try testing.expectEqual(@as(u32, @intCast(image_len)), hm.soundfont_size_bytes);
        // The last unload drops the bank and its recorded size.
        unloadFn(hm, bank);
        try testing.expect(hm.soundfont == null);
        try testing.expectEqual(@as(u32, 0), hm.soundfont_size_bytes);
    }
}

test "MidiDriver concurrent repeat loads of one image keep one bank" {
    const hm = try openmiles.MidiDriver.init(testing.allocator);
    defer hm.deinit();
    var image: [4096]u8 = undefined;
    const image_len = minimalSf2(&image, 0);
    const threads = 8;
    var results: [threads]?*anyopaque = @splat(null);
    var errs: [threads]?anyerror = @splat(null);
    var ths: [threads]std.Thread = undefined;
    var go: std.atomic.Value(bool) = .init(false);
    for (&ths, &results, &errs) |*th, *res, *err| {
        th.* = try std.Thread.spawn(.{}, struct {
            fn run(driver: *openmiles.MidiDriver, img: [*]u8, len: usize, gate: *std.atomic.Value(bool), out: *?*anyopaque, err_slot: *?anyerror) void {
                while (!gate.load(.acquire)) std.atomic.spinLoopHint();
                out.* = driver.loadSoundfontImage(img, @intCast(len)) catch |e| {
                    err_slot.* = e;
                    return;
                };
            }
        }.run, .{ hm, &image, image_len, &go, res, err });
    }
    go.store(true, .release);
    for (&ths) |*th| th.join();
    for (errs) |e| if (e) |x| return x;
    const first = results[0].?;
    for (results) |r| try testing.expectEqual(first, r.?);
    try testing.expectEqual(@as(u32, threads), hm.soundfont_refs);
    var n: usize = 0;
    while (n < threads) : (n += 1) hm.unloadDLS(first);
    try testing.expectEqual(@as(?*openmiles.tsf.tsf, null), hm.soundfont);
}

fn noopTimerCb(_: u32) callconv(.winapi) void {}

test "release_all_timers frees registered timers and registration still works" {
    // `!= null` alone would pass if release_all_timers freed nothing (leak)
    // or poisoned the registry so the next register returned a stale handle.
    // Pin the registry contents: exactly the new timer after register,
    // empty after the bulk release, and usable again afterwards.
    api_timer.AIL_release_all_timers();
    try testing.expectEqual(@as(usize, 0), openmiles.global_timers.items.len);

    const h1 = api_timer.AIL_register_timer(noopTimerCb);
    try testing.expect(h1 != null);
    try testing.expectEqual(@as(usize, 1), openmiles.global_timers.items.len);
    try testing.expectEqual(@intFromPtr(h1.?), @intFromPtr(openmiles.global_timers.items[0]));

    api_timer.AIL_release_all_timers();
    try testing.expectEqual(@as(usize, 0), openmiles.global_timers.items.len);

    // Registry usable again after a bulk release.
    const h2 = api_timer.AIL_register_timer(noopTimerCb);
    try testing.expect(h2 != null);
    try testing.expectEqual(@as(usize, 1), openmiles.global_timers.items.len);
    try testing.expectEqual(@intFromPtr(h2.?), @intFromPtr(openmiles.global_timers.items[0]));
    api_timer.AIL_release_all_timers();
    try testing.expectEqual(@as(usize, 0), openmiles.global_timers.items.len);
}

test "timer registry refuses registration past its ceiling" {
    // Each registration appends a live timer (and, once started, a thread);
    // a register-without-release loop must stop at the ceiling, not grow
    // the registry without bound. Mirrors the sequence cap.
    api_timer.AIL_release_all_timers();
    defer api_timer.AIL_release_all_timers();
    var timers: std.ArrayListUnmanaged(*openmiles.Timer) = .empty;
    defer timers.deinit(testing.allocator);
    while (timers.items.len < openmiles.max_registered_timers) {
        try timers.append(testing.allocator, try openmiles.Timer.init(testing.allocator, noopTimerCb));
    }
    try testing.expectError(error.TooManyTimers, openmiles.Timer.init(testing.allocator, noopTimerCb));
    try testing.expectEqual(openmiles.max_registered_timers, openmiles.global_timers.items.len);
}

test "v9 pending enqueue ceiling and null-name end" {
    openmiles.miles_events.clearPendingEnqueues();
    defer openmiles.miles_events.clearPendingEnqueues();
    var tokens: std.ArrayListUnmanaged(i32) = .empty;
    defer tokens.deinit(testing.allocator);
    while (tokens.items.len < openmiles.miles_events.max_pending_enqueues) {
        try tokens.append(testing.allocator, api_v9.AIL_enqueue_event_start());
    }
    try testing.expectEqual(@as(u32, openmiles.miles_events.max_pending_enqueues), api_v9.AIL_event_system_command_queue_remaining());
    const over = api_v9.AIL_enqueue_event_start();
    try testing.expectEqual(@as(u32, openmiles.miles_events.max_pending_enqueues), api_v9.AIL_event_system_command_queue_remaining());
    _ = api_v9.AIL_enqueue_event_end_named(over, null);
    const tracked = tokens.items[0];
    _ = api_v9.AIL_enqueue_event_end_named(tracked, null);
    try testing.expectEqual(@as(u32, openmiles.miles_events.max_pending_enqueues - 1), api_v9.AIL_event_system_command_queue_remaining());
    for (tokens.items[1..]) |tok| api_v9.AIL_enqueue_event_cancel(tok);
    try testing.expectEqual(@as(u32, 0), api_v9.AIL_event_system_command_queue_remaining());
}

test "Miles event-system variables roundtrip on default and named systems" {
    const sys = api_miles.MilesStartupEventSystem(null, 0, null, 0);
    defer api_miles.MilesShutdownEventSystem();
    try testing.expect(sys != null);

    api_miles.MilesSetVarI(0, "hp", 42); // default system == context 0
    api_miles.MilesSetVarF(0, "vol", 0.5);
    var iv: i32 = 0;
    var fv: f32 = 0;
    try testing.expectEqual(@as(i32, 1), api_miles.MilesGetVarI(0, "hp", &iv));
    try testing.expectEqual(@as(i32, 42), iv);
    try testing.expectEqual(@as(i32, 1), api_miles.MilesGetVarF(0, "vol", &fv));
    try testing.expectEqual(@as(f32, 0.5), fv);

    // type mismatch and unknown name both report "not found"
    try testing.expectEqual(@as(i32, 0), api_miles.MilesGetVarF(0, "hp", &fv));
    try testing.expectEqual(@as(i32, 0), api_miles.MilesGetVarI(0, "missing", &iv));

    // case-insensitive update of an existing var (AIL_stricmp semantics)
    api_miles.MilesSetVarI(0, "HP", 7);
    _ = api_miles.MilesGetVarI(0, "hp", &iv);
    try testing.expectEqual(@as(i32, 7), iv);

    // a second system has an independent variable namespace
    const sys2 = api_miles.MilesAddEventSystem(null);
    try testing.expect(sys2 != null);
    try testing.expectEqual(@as(i32, 0), api_miles.MilesGetVarI(@intFromPtr(sys2.?), "hp", &iv));
    api_miles.MilesSetVarI(@intFromPtr(sys2.?), "hp", 99);
    try testing.expectEqual(@as(i32, 1), api_miles.MilesGetVarI(@intFromPtr(sys2.?), "hp", &iv));
    try testing.expectEqual(@as(i32, 99), iv);
    // default system unchanged by the named-system write
    _ = api_miles.MilesGetVarI(0, "hp", &iv);
    try testing.expectEqual(@as(i32, 7), iv);
}

// The cap map owns the lowercased label it stores, so a limits string naming
// one label twice is one entry and the second put's name is freed, not
// dropped: a set_limits step repeated over a bank leaked a copy of every
// repeat. Only the leak-checked allocator shows it; the map holds one entry
// either way.
test "Miles label limits take a repeated label once and leak no name" {
    const saved = openmiles.global_allocator.*;
    openmiles.global_allocator.* = testing.allocator;
    defer openmiles.global_allocator.* = saved;
    // Registered after the allocator swap, so the instances the eviction walk
    // allocates are freed while testing.allocator is still installed.
    api_miles.MilesShutdownEventSystem();
    defer api_miles.MilesShutdownEventSystem();

    _ = api_miles.MilesSetSoundLabelLimits(null, "music 2:sfx 1:MUSIC 5:music 7");
    // Resetting empties the map, and with it every name the string carried.
    _ = api_miles.MilesSetSoundLabelLimits(null, "");
    // The v8 entry point reaches the same map.
    _ = api_miles.MilesSetSoundLabelLimits_v8("music 3:music 3");
    _ = api_miles.MilesSetSoundLabelLimits_v8("");

    // The one entry is observable through what the cap does at start time: a
    // repeat is one entry with the last count winning, whether the repeat
    // differs in case or only in spelling. "music 2:music 1" caps at 1, so the
    // second start evicts the first; a map that kept both counts (2 and 1) or
    // the earlier one would leave two instances alive.
    try testing.expectEqual(@as(i32, 1), api_miles.MilesSetSoundLabelLimits(null, "music 2:music 1"));
    _ = api_miles.MilesStartSoundInstance(null, "dup1", 0, 0, "music", null, 0, 0);
    _ = api_miles.MilesStartSoundInstance(null, "dup2", 0, 0, "music", null, 0, 0);
    var info: api_miles.MILESEVENTSOUNDINFO = undefined;
    var nx: ?*anyopaque = @ptrFromInt(std.math.maxInt(usize));
    var count: i32 = 0;
    while (api_miles.MilesEnumerateSoundInstances(null, &nx, 0, "music", 0, @ptrCast(&info)) == 1) count += 1;
    try testing.expectEqual(@as(i32, 1), count);

    // The same repeat written in a different case collapses the same way, and a
    // cap of 0 is a real value: it evicts every instance carrying the label
    // before the new one is added, so the survivor is the new sound alone. A
    // map that kept the earlier count (2) would have left dup2 alive beside it.
    try testing.expectEqual(@as(i32, 1), api_miles.MilesSetSoundLabelLimits(null, "MUSIC 2:music 0"));
    _ = api_miles.MilesStartSoundInstance(null, "dup3", 0, 0, "music", null, 0, 0);
    nx = @ptrFromInt(std.math.maxInt(usize));
    count = 0;
    var seen_dup2 = false;
    while (api_miles.MilesEnumerateSoundInstances(null, &nx, 0, "music", 0, @ptrCast(&info)) == 1) {
        count += 1;
        if (std.mem.eql(u8, std.mem.span(info.UsedSound.?), "dup2")) seen_dup2 = true;
    }
    try testing.expectEqual(@as(i32, 1), count);
    try testing.expect(!seen_dup2);
    // The map is a process global the next test would inherit, so hand back an
    // empty one rather than a live cap on a common label.
    _ = api_miles.MilesSetSoundLabelLimits(null, "");
}

// bufPrint leaves the buffer unterminated; the AIL_* calls take C strings.
fn zprint(buf: []u8, comptime fmt: []const u8, args: anytype) [:0]const u8 {
    const written = std.fmt.bufPrint(buf, fmt, args) catch unreachable;
    buf[written.len] = 0;
    return buf[0..written.len :0];
}

test "Miles event variables hold a long name and many entries" {
    // The variable table is keyed on a lowercased name in a fixed stack
    // buffer, so a longer name must be found on the heap and still match
    // case-insensitively, and a many-entry table must return the right one
    // for each.
    const sys = api_miles.MilesStartupEventSystem(null, 0, null, 0);
    defer api_miles.MilesShutdownEventSystem();
    try testing.expect(sys != null);

    // A name past the 128-byte stack buffer the key probe holds it in, so the
    // table has to keep the name on the heap and still match it case-blind.
    const long_name = "var" ++ (@as([200]u8, @splat('x'))) ++ "end";
    var long_buf: [long_name.len + 1]u8 = undefined;
    for (long_name, 0..) |c, i| long_buf[i] = c;
    long_buf[long_name.len] = 0;
    const long_z: [:0]const u8 = long_buf[0..long_name.len :0];

    api_miles.MilesSetVarI(0, long_z, 5);
    var iv: i32 = 0;
    try testing.expectEqual(@as(i32, 1), api_miles.MilesGetVarI(0, long_z, &iv));
    try testing.expectEqual(@as(i32, 5), iv);

    var up_buf: [long_name.len + 1]u8 = undefined;
    for (long_name, 0..) |c, i| up_buf[i] = std.ascii.toUpper(c);
    up_buf[long_name.len] = 0;
    const upper: [:0]const u8 = up_buf[0..long_name.len :0];
    try testing.expectEqual(@as(i32, 1), api_miles.MilesGetVarI(0, upper, &iv));

    var buf: [32]u8 = undefined;
    for (0..64) |n| {
        const name = zprint(&buf, "v{d}", .{n});
        api_miles.MilesSetVarI(0, name, @intCast(n));
    }
    for (0..64) |n| {
        const name = zprint(&buf, "V{d}", .{n});
        try testing.expectEqual(@as(i32, 1), api_miles.MilesGetVarI(0, name, &iv));
        try testing.expectEqual(@as(i32, @intCast(n)), iv);
    }
}

test "Miles event variable names fold Unicode case and normalization" {
    // One variable under three spellings of one name: NFC upper, NFD lower.
    // ASCII folding missed the accented letter in both directions.
    const sys = api_miles.MilesStartupEventSystem(null, 0, null, 0);
    defer api_miles.MilesShutdownEventSystem();
    try testing.expect(sys != null);
    api_miles.MilesSetVarI(0, "CAF\u{c9}", 9);
    var iv: i32 = 0;
    try testing.expectEqual(@as(i32, 1), api_miles.MilesGetVarI(0, "cafe\u{301}", &iv));
    try testing.expectEqual(@as(i32, 9), iv);
    api_miles.MilesSetVarI(0, "stra\u{df}e", 3);
    try testing.expectEqual(@as(i32, 1), api_miles.MilesGetVarI(0, "STRASSE", &iv));
    try testing.expectEqual(@as(i32, 3), iv);
}

test "Miles empty-state queries return documented empty values" {
    const sys = api_miles.MilesStartupEventSystem(null, 256, null, 0);
    try testing.expect(sys != null);
    defer api_miles.MilesShutdownEventSystem();
    var state: api_miles.MILESEVENTSTATE = undefined;
    api_miles.MilesGetEventSystemState(null, &state);
    try testing.expectEqual(@as(i32, 256), state.CommandBufferSize);
    try testing.expectEqual(@as(i32, 0), state.PlayingSoundCount);
    try testing.expectEqual(@as(i32, 0), state.LoadedBankCount);
    try testing.expectEqual(@as(u64, 0), api_miles.MilesEnqueueEvent(null, null, 0, 0, 0));
    try testing.expect(api_miles.MilesFindEvent(null, "x") == null);
    try testing.expectEqual(@as(i32, 0), api_miles.MilesGetEventLength("x"));
}

test "Miles event system frees all systems and variables (no leaks)" {
    // Route the module's allocations through the leak-checked test allocator.
    const saved = openmiles.global_allocator.*;
    openmiles.global_allocator.* = testing.allocator;
    defer openmiles.global_allocator.* = saved;

    const root_sys = api_miles.MilesStartupEventSystem(null, 0, null, 0);
    try testing.expect(root_sys != null);
    // many vars on the default system, plus several extra systems each with vars
    var n: i32 = 0;
    while (n < 32) : (n += 1) {
        var buf: [16]u8 = undefined;
        const name = std.fmt.bufPrintSentinel(&buf, "var{d}", .{n}, 0) catch unreachable;
        api_miles.MilesSetVarI(0, name, n);
        api_miles.MilesSetVarF(0, name, @floatFromInt(n)); // overwrite path
    }
    var k: i32 = 0;
    var added: usize = 0;
    while (k < 8) : (k += 1) {
        const sys = api_miles.MilesAddEventSystem(null) orelse return error.NoEventSystem;
        added += 1;
        api_miles.MilesSetVarI(@intFromPtr(sys), "hp", k);
        var hv: i32 = -1;
        try testing.expectEqual(@as(i32, 1), api_miles.MilesGetVarI(@intFromPtr(sys), "hp", &hv));
        try testing.expectEqual(k, hv);
    }
    try testing.expectEqual(@as(usize, 8), added);
    // Sound instances live in a list that grows its own backing array, so
    // starting one makes the list an allocation shutdown must free; otherwise
    // the leak check below never sees it.
    _ = api_miles.MilesStartSoundInstance(null, "leakcheck", 0, 0, "sfx", null, 0, 0);
    // Shutdown must free every system, its variable list, and the instance
    // list's storage; if it leaks, the test allocator flags it at teardown.
    api_miles.MilesShutdownEventSystem();
}

test "AIL_shutdown releases Miles event-system state" {
    // A session that brings up a Miles system and shuts down through
    // AIL_shutdown alone (no MilesShutdownEventSystem) must free the
    // systems, their variables, and the instance list; otherwise each
    // startup/shutdown cycle leaks the whole set. Runs on the default
    // allocator like the other shutdown tests: swapping in the test
    // allocator would free driver-table storage grown under the default
    // one. The state assertions pin the release; the deferred Miles
    // shutdown is the no-op repeat.
    defer api_miles.MilesShutdownEventSystem();

    try testing.expect(api_miles.MilesStartupEventSystem(null, 0, null, 0) != null);
    try testing.expect(api_miles.MilesAddEventSystem(null) != null);
    api_miles.MilesSetVarI(0, "shutdown_leakcheck", 7);
    _ = api_miles.MilesStartSoundInstance(null, "shutdownleak", 0, 0, "sfx", null, 0, 0);

    openmiles.shutdown();

    const ev = openmiles.miles_events;
    try testing.expect(ev.g_root == null);
    try testing.expectEqual(@as(usize, 0), ev.g_instances.items.len);
    try testing.expectEqual(@as(usize, 0), ev.g_persists.items.len);
    try testing.expectEqual(@as(usize, 0), ev.g_cached.count());
    // A repeat shutdown on empty state is a no-op.
    openmiles.shutdown();
    // Leave the engine up for the tests that follow.
    _ = api_digital.AIL_startup();
}

test "MilesAddEventSystem refuses systems past its ceiling" {
    // Systems are freed only at shutdown, so an add-without-shutdown loop
    // must stop at max_event_systems instead of growing the list unbounded.
    const saved = openmiles.global_allocator.*;
    openmiles.global_allocator.* = testing.allocator;
    defer openmiles.global_allocator.* = saved;
    defer api_miles.MilesShutdownEventSystem();

    try testing.expect(api_miles.MilesStartupEventSystem(null, 0, null, 0) != null);
    var added: usize = 1;
    while (added < openmiles.miles_events.max_event_systems) : (added += 1) {
        try testing.expect(api_miles.MilesAddEventSystem(null) != null);
    }
    try testing.expectEqual(@as(?*anyopaque, null), api_miles.MilesAddEventSystem(null));
}

test "a restarted event system starts with empty registries" {
    // MilesShutdownEventSystem clears the cache, persists and limits, so a
    // later startup is a fresh system. Leaving those strings allocated across
    // the shutdown handed the new run the previous session's entries; the
    // restarted system must see none.
    const ev = openmiles.miles_events;
    api_miles.MilesShutdownEventSystem();
    defer api_miles.MilesShutdownEventSystem();

    _ = api_miles.MilesSetSoundLabelLimits(null, "music 1");
    // cacheAdd/persistAdd are private to the engine module, exercised here
    // through the public clears the shutdown performs instead.
    try testing.expectEqual(@as(usize, 0), ev.g_persists.items.len);

    api_miles.MilesShutdownEventSystem();
    const sys = api_miles.MilesStartupEventSystem(null, 0, null, 0);
    try testing.expect(sys != null);
    try testing.expectEqual(@as(usize, 0), ev.g_persists.items.len);
    var st: api_miles.MILESEVENTSTATE = undefined;
    api_miles.MilesGetEventSystemState(null, &st);
    try testing.expectEqual(@as(i32, 0), st.PersistCount);
}

fn cstr(s: [*:0]const u8) ?*anyopaque {
    return @ptrCast(@constCast(s));
}

test "ramp event step encodes byte-faithfully and round-trips" {
    const ev = api_v8.AIL_create_event() orelse return error.NoEvent;
    _ = api_v9.AIL_add_ramp_event_step(ev, cstr("vol"), cstr("music"), 2.5, cstr("0.8"), 3, 1, 2);
    const str = api_v8.AIL_close_event(ev) orelse return error.NoStr;
    defer std.c.free(str);
    try testing.expectEqualStrings("9;4;:;vol;music;2.500000;0.8;3;1;2;", std.mem.span(@as([*:0]const u8, @ptrCast(str))));

    var buf: [512]u8 align(8) = undefined;
    var sp: ?*openmiles.event.EVENT_STEP_INFO = null;
    var cur: ?*const anyopaque = @ptrCast(str);
    cur = api_v8.AIL_next_event_step(cur, &sp, &buf, buf.len);
    try testing.expectEqual(@backingInt(openmiles.event.StepType.ramp), sp.?.type);
    const r = sp.?.u.ramp;
    try testing.expectEqualStrings("vol", r.name.str.?[0..@intCast(r.name.len)]);
    try testing.expectEqualStrings("music", r.labels.str.?[0..@intCast(r.labels.len)]);
    try testing.expectApproxEqAbs(@as(f32, 2.5), r.time, 0.0001);
    try testing.expectEqualStrings("0.8", r.target.str.?[0..@intCast(r.target.len)]);
    try testing.expectEqual(@as(u8, 3), r.type);
    try testing.expectEqual(@as(u8, 1), r.apply_to_new);
    try testing.expectEqual(@as(u8, 2), r.interpolate_type);
    cur = api_v8.AIL_next_event_step(cur, &sp, &buf, buf.len);
    try testing.expect(cur == null);
}

test "control_sounds and start_sound steps round-trip all fields" {
    const ev = api_v8.AIL_create_event() orelse return error.NoEvent;
    // control: labels, ms, me, pos, preset, presetapply=4, fadeout=1.5, loopcount=7, type=5
    _ = api_v8.AIL_add_control_sounds_event_step(ev, cstr("amb"), cstr("a"), cstr("b"), cstr("p"), cstr("pre"), 4, 1.5, 7, 5);
    // start_sound: full field set
    _ = api_v8.AIL_add_start_sound_event_step(ev, cstr("snd"), cstr("pst"), 1, cstr("evt"), cstr("ms"), cstr("me"), cstr("sv"), cstr("vi"), cstr("lbl"), 1, 0, 100, 200, 5, 3, cstr("off"), 0.1, 0.9, 0.5, 1.5, 0.25, 2, 1);
    const str = api_v8.AIL_close_event(ev) orelse return error.NoStr;
    defer std.c.free(str);

    var buf: [1024]u8 align(8) = undefined;
    var sp: ?*openmiles.event.EVENT_STEP_INFO = null;
    var cur: ?*const anyopaque = @ptrCast(str);
    cur = api_v8.AIL_next_event_step(cur, &sp, &buf, buf.len);
    try testing.expectEqual(@backingInt(openmiles.event.StepType.control_sounds), sp.?.type);
    const c = sp.?.u.control;
    try testing.expectEqualStrings("amb", c.labels.str.?[0..@intCast(c.labels.len)]);
    try testing.expectEqualStrings("pre", c.presetname.str.?[0..@intCast(c.presetname.len)]);
    try testing.expectEqual(@as(u8, 7), c.loopcount);
    try testing.expectEqual(@as(u8, 5), c.type);
    try testing.expectApproxEqAbs(@as(f32, 1.5), c.fadeouttime, 0.0001);
    try testing.expectEqual(@as(u8, 4), c.presetapplytype);

    cur = api_v8.AIL_next_event_step(cur, &sp, &buf, buf.len);
    try testing.expectEqual(@backingInt(openmiles.event.StepType.start_sound), sp.?.type);
    const s = sp.?.u.start;
    try testing.expectEqualStrings("snd", s.soundname.str.?[0..@intCast(s.soundname.len)]);
    try testing.expectEqualStrings("lbl", s.labels.str.?[0..@intCast(s.labels.len)]);
    try testing.expectEqualStrings("off", s.startoffset.str.?[0..@intCast(s.startoffset.len)]);
    try testing.expectEqual(@as(u16, 100), s.delaymin);
    try testing.expectEqual(@as(u16, 200), s.delaymax);
    try testing.expectEqual(@as(u8, 5), s.priority);
    try testing.expectEqual(@as(u8, 3), s.loopcount);
    try testing.expectEqual(@as(u8, 1), s.presetisdynamic);
    try testing.expectApproxEqAbs(@as(f32, 0.1), s.volmin, 0.0001);
    try testing.expectApproxEqAbs(@as(f32, 1.5), s.pitchmax, 0.0001);
    try testing.expectEqual(@as(u8, 2), s.evictiontype);
    try testing.expectEqual(@as(u8, 1), s.selecttype);

    cur = api_v8.AIL_next_event_step(cur, &sp, &buf, buf.len);
    try testing.expect(cur == null);
}

test "set_lfo, enable_limit and move_var steps round-trip" {
    const ev = api_v8.AIL_create_event() orelse return error.NoEvent;
    _ = api_v9.AIL_add_set_lfo_event_step(ev, cstr("lvol"), cstr("0.5"), cstr("0.3"), cstr("2.0"), 1, 0, 2, 200, 1);
    _ = api_v9.AIL_add_enable_limit_event_step(ev, cstr("mylimit"));
    var times = [_]f32{ 1.0, 2.0 };
    var interps = [_]i32{ 2, 3 };
    var values = [_]f32{ 0.0, 0.5, 1.0 };
    _ = api_v9.AIL_add_move_var_event_step(ev, cstr("hp"), &times, &interps, &values);
    const str = api_v8.AIL_close_event(ev) orelse return error.NoStr;
    defer std.c.free(str);

    var buf: [512]u8 align(8) = undefined;
    var sp: ?*openmiles.event.EVENT_STEP_INFO = null;
    var cur: ?*const anyopaque = @ptrCast(str);
    cur = api_v8.AIL_next_event_step(cur, &sp, &buf, buf.len);
    try testing.expectEqual(@backingInt(openmiles.event.StepType.set_lfo), sp.?.type);
    const l = sp.?.u.setlfo;
    try testing.expectEqualStrings("lvol", l.name.str.?[0..@intCast(l.name.len)]);
    try testing.expectEqualStrings("0.5", l.base.str.?[0..@intCast(l.base.len)]);
    try testing.expectEqualStrings("2.0", l.freq.str.?[0..@intCast(l.freq.len)]);
    try testing.expectEqual(@as(i32, 1), l.invert);
    try testing.expectEqual(@as(i32, 2), l.waveform);
    try testing.expectEqual(@as(i32, 200), l.dutycycle);
    try testing.expectEqual(@as(i32, 1), l.islfo);

    cur = api_v8.AIL_next_event_step(cur, &sp, &buf, buf.len);
    try testing.expectEqual(@backingInt(openmiles.event.StepType.enable_limit), sp.?.type);
    const el = sp.?.u.enablelimit.limitname;
    try testing.expectEqualStrings("mylimit", el.str.?[0..@intCast(el.len)]);

    cur = api_v8.AIL_next_event_step(cur, &sp, &buf, buf.len);
    try testing.expectEqual(@backingInt(openmiles.event.StepType.move_var), sp.?.type);
    const mv = sp.?.u.movevar;
    try testing.expectEqualStrings("hp", mv.name.str.?[0..@intCast(mv.name.len)]);
    try testing.expectApproxEqAbs(@as(f32, 1.0), mv.times[0], 0.0001);
    try testing.expectApproxEqAbs(@as(f32, 2.0), mv.times[1], 0.0001);
    try testing.expectEqual(@as(i32, 2), mv.interp_types[0]);
    try testing.expectEqual(@as(i32, 3), mv.interp_types[1]);
    try testing.expectApproxEqAbs(@as(f32, 0.5), mv.values[1], 0.0001);

    cur = api_v8.AIL_next_event_step(cur, &sp, &buf, buf.len);
    try testing.expect(cur == null);
}

test "set_blend step round-trips name, count and per-sound curves" {
    const ev = api_v8.AIL_create_event() orelse return error.NoEvent;
    var in_min = [_]f32{ 0.1, 0.2 };
    var in_max = [_]f32{ 0.9, 1.0 };
    var out_min = [_]f32{ 0.0, 0.1 };
    var out_max = [_]f32{ 1.0, 0.8 };
    var min_p = [_]f32{ -1.0, -0.5 };
    var max_p = [_]f32{ 1.0, 0.5 };
    _ = api_v9.AIL_add_setblend_event_step(ev, cstr("blend1"), 2, &in_min, &in_max, &out_min, &out_max, &min_p, &max_p);
    const str = api_v8.AIL_close_event(ev) orelse return error.NoStr;
    defer std.c.free(str);

    var buf: [1024]u8 align(8) = undefined;
    var sp: ?*openmiles.event.EVENT_STEP_INFO = null;
    var cur: ?*const anyopaque = @ptrCast(str);
    cur = api_v8.AIL_next_event_step(cur, &sp, &buf, buf.len);
    try testing.expectEqual(@backingInt(openmiles.event.StepType.set_blend), sp.?.type);
    const b = sp.?.u.blend;
    try testing.expectEqualStrings("blend1", b.name.str.?[0..@intCast(b.name.len)]);
    try testing.expectEqual(@as(u8, 2), b.count);
    try testing.expectApproxEqAbs(@as(f32, 0.1), b.inmin[0], 0.0001);
    try testing.expectApproxEqAbs(@as(f32, 1.0), b.inmax[1], 0.0001);
    try testing.expectApproxEqAbs(@as(f32, -0.5), b.minp[1], 0.0001);
    try testing.expectApproxEqAbs(@as(f32, 0.5), b.maxp[1], 0.0001);
    cur = api_v8.AIL_next_event_step(cur, &sp, &buf, buf.len);
    try testing.expect(cur == null);
}

test "cache_sounds step splits the colon-separated sound list into namelist" {
    const ev = api_v8.AIL_create_event() orelse return error.NoEvent;
    _ = api_v8.AIL_add_cache_sounds_event_step(ev, cstr("bank"), cstr("a:bee:cee"));
    const str = api_v8.AIL_close_event(ev) orelse return error.NoStr;
    defer std.c.free(str);
    var buf: [512]u8 align(8) = undefined;
    var sp: ?*openmiles.event.EVENT_STEP_INFO = null;
    var cur: ?*const anyopaque = @ptrCast(str);
    cur = api_v8.AIL_next_event_step(cur, &sp, &buf, buf.len);
    try testing.expectEqual(@backingInt(openmiles.event.StepType.cache_sounds), sp.?.type);
    const ld = sp.?.u.load;
    try testing.expectEqualStrings("bank", ld.lib.str.?[0..@intCast(ld.lib.len)]);
    try testing.expectEqual(@as(i32, 3), ld.namecount);
    const list = ld.namelist.?;
    try testing.expectEqualStrings("a", std.mem.span(@as([*:0]const u8, @ptrCast(list[0].?))));
    try testing.expectEqualStrings("bee", std.mem.span(@as([*:0]const u8, @ptrCast(list[1].?))));
    try testing.expectEqualStrings("cee", std.mem.span(@as([*:0]const u8, @ptrCast(list[2].?))));
    cur = api_v8.AIL_next_event_step(cur, &sp, &buf, buf.len);
    try testing.expect(cur == null);
}

test "EVENT_STEP_INFO union member layouts match the SDK field order" {
    const ev = openmiles.event;
    const ssc = @sizeOf(ev.MSSStringC); // {const char* str; S32 len}
    // start: 9 counted strings, then stream (U32) at offset 9*ssc.
    try testing.expectEqual(@as(usize, 0), @offsetOf(ev.StartStep, "soundname"));
    try testing.expectEqual(ssc, @offsetOf(ev.StartStep, "presetname"));
    try testing.expectEqual(9 * ssc, @offsetOf(ev.StartStep, "stream"));
    // control: 5 strings then fadeouttime (F32).
    try testing.expectEqual(5 * ssc, @offsetOf(ev.ControlStep, "fadeouttime"));
    // load: lib, then namelist pointer, then namecount.
    try testing.expectEqual(@as(usize, 0), @offsetOf(ev.LoadStep, "lib"));
    try testing.expectEqual(ssc, @offsetOf(ev.LoadStep, "namelist"));
    // ramp: name, labels, target (3 strings) then time (F32).
    try testing.expectEqual(3 * ssc, @offsetOf(ev.RampStep, "time"));
    // setlfo: 4 strings then invert..islfo (5 x S32).
    try testing.expectEqual(4 * ssc, @offsetOf(ev.SetLfoStep, "invert"));
    try testing.expectEqual(4 * ssc + 4 * @sizeOf(i32), @offsetOf(ev.SetLfoStep, "islfo"));
    // movevar: name then time[2], interp_types[2], values[3].
    try testing.expectEqual(ssc, @offsetOf(ev.MoveVarStep, "times"));
    // EVENT_STEP_INFO: type tag at offset 0.
    try testing.expectEqual(@as(usize, 0), @offsetOf(ev.EVENT_STEP_INFO, "type"));
    // blend is the largest union member (6 x [10]F32 plus name and count).
    try testing.expect(@sizeOf(ev.StepUnion) >= @sizeOf(ev.BlendStep));
    try testing.expect(@sizeOf(ev.MSSStringC) == 2 * @sizeOf(usize) or @sizeOf(ev.MSSStringC) == @sizeOf(usize) + @sizeOf(i32));
}

fn buildEventBank(buf: []u8) usize {
    const sb = openmiles.soundbank;
    @memset(buf, 0);
    std.mem.writeInt(u32, buf[0..4], sb.BANK_TAG, .little);
    std.mem.writeInt(i32, buf[4..8], 8, .little); // version
    std.mem.writeInt(u32, buf[20..24], 60, .little); // events table offset
    std.mem.writeInt(u32, buf[40..44], 1, .little); // event count
    @memcpy(buf[56..60], "tb\x00\x00"); // SoundBankName[4]
    // events table: entry 0 = { NameOffset=68, DataOffset=73 }
    std.mem.writeInt(u32, buf[60..64], 68, .little);
    std.mem.writeInt(u32, buf[64..68], 73, .little);
    @memcpy(buf[68..73], "boom\x00");
    const data = "9;4;<;";
    @memcpy(buf[73 .. 73 + data.len], data);
    buf[73 + data.len] = 0;
    const total = 73 + data.len + 1;
    std.mem.writeInt(i32, buf[8..12], @intCast(total), .little); // meta_size
    return total;
}

test "soundbank loader resolves event assets and bytecode" {
    var img: [128]u8 = undefined;
    const n = buildEventBank(&img);
    const bank = try openmiles.soundbank.loadFromMemory(testing.allocator, "syn.mbnk", img[0..n]);
    defer bank.deinit();
    try testing.expectEqual(@as(u32, 1), bank.assetCount(.events));
    try testing.expectEqual(@as(u32, 0), bank.assetCount(.sounds));
    try testing.expectEqualStrings("boom", std.mem.span(bank.assetName(.events, 0).?));
    const ev = bank.findEventContents("boom") orelse return error.NoEvent;
    try testing.expectEqualStrings("9;4;<;", std.mem.span(@as([*:0]const u8, @ptrCast(ev))));
    try testing.expect(bank.findEventContents("BOOM") != null); // case-insensitive
    try testing.expect(bank.findEventContents("missing") == null);
    try testing.expect(bank.assetName(.events, 1) == null); // out of range
}

test "MilesFindEvent and MilesReleaseSoundBank operate on a loaded bank" {
    var img: [128]u8 = undefined;
    const n = buildEventBank(&img);
    // The file-read path (readWholeFile) is shared with AIL_open_soundbank and is
    // fuzzed; this test covers the C-ABI query/release on a directly-loaded bank.
    const bank = try openmiles.soundbank.loadFromMemory(openmiles.global_allocator.*, "syn.mbnk", img[0..n]);
    const bptr: ?*anyopaque = @ptrCast(bank);
    const ev = api_miles.MilesFindEvent(bptr, "boom") orelse return error.NoEvent;
    try testing.expectEqualStrings("9;4;<;", std.mem.span(@as([*:0]const u8, @ptrCast(ev))));
    try testing.expect(api_miles.MilesFindEvent(bptr, "nope") == null);
    try testing.expectEqual(@as(i32, 1), api_miles.MilesReleaseSoundBank(bptr));
}

test "MilesGetEventSystemState reports the live loaded-bank count" {
    var img: [128]u8 = undefined;
    const n = buildEventBank(&img);
    var state: api_miles.MILESEVENTSTATE = undefined;
    api_miles.MilesGetEventSystemState(null, &state);
    const base = state.LoadedBankCount; // order-independent baseline
    const b1 = try openmiles.soundbank.loadFromMemory(openmiles.global_allocator.*, "a.mbnk", img[0..n]);
    const b2 = try openmiles.soundbank.loadFromMemory(openmiles.global_allocator.*, "b.mbnk", img[0..n]);
    api_miles.MilesGetEventSystemState(null, &state);
    try testing.expectEqual(base + 2, state.LoadedBankCount);
    b1.deinit();
    b2.deinit();
    api_miles.MilesGetEventSystemState(null, &state);
    try testing.expectEqual(base, state.LoadedBankCount);
}

test "the bank name check compares over the field, not the caller's length" {
    // SoundBankName[4] is a fixed four-byte field, and "café" is five bytes: the
    // field holds the first three and the lead byte of the é, and the bank's
    // own read-back drops the partial character. Comparing the caller's whole
    // string against that three-byte result rejects the name the field does
    // spell, so the bank never opens.
    var img: [128]u8 = undefined;
    const n = buildEventBank(&img);
    @memcpy(img[56..60], "caf\xC3"[0..4]);

    const write = struct {
        fn go(bytes: []const u8) !void {
            var tmp = testing.tmpDir(.{});
            defer tmp.cleanup();
            const f = try tmp.dir.createFile(openmiles.io, "n.mbnk", .{});
            try f.writeStreamingAll(openmiles.io, bytes);
            f.close(openmiles.io);
            var path_buf: [256]u8 = undefined;
            const path = try std.fmt.bufPrint(&path_buf, ".zig-cache{c}tmp{c}{s}{c}n.mbnk", .{ std.fs.path.sep, std.fs.path.sep, &tmp.sub_path, std.fs.path.sep });
            const path_z: [:0]u8 = try openmiles.global_allocator.*.dupeSentinel(u8, path, 0);
            defer openmiles.global_allocator.*.free(path_z);

            const before = openmiles.soundbank.loadedCount();
            // The name the field spells, in a spelling the field is one byte
            // too short for, opens the bank.
            const want: [:0]const u8 = "caf\u{00e9}";
            const bank = api_v8.AIL_open_soundbank(@ptrCast(path_z.ptr), @ptrCast(@constCast(want.ptr))) orelse return error.OpenFailed;
            try testing.expectEqual(before + 1, openmiles.soundbank.loadedCount());
            api_v8.AIL_close_soundbank(bank);

            // A name the field cannot spell is still a mismatch, in the byte
            // where the two first differ.
            const other: [:0]const u8 = "musi";
            try testing.expect(api_v8.AIL_open_soundbank(@ptrCast(path_z.ptr), @ptrCast(@constCast(other.ptr))) == null);
            try testing.expectEqual(before, openmiles.soundbank.loadedCount());

            // The decomposed spelling of the same name opens it too: the
            // check folds the caller name, so bytes past the read-back
            // length are alphabet, not the cut character.
            const nfd: [:0]const u8 = "cafe\u{0301}";
            const bank_nfd = api_v8.AIL_open_soundbank(@ptrCast(path_z.ptr), @ptrCast(@constCast(nfd.ptr))) orelse return error.OpenFailed;
            api_v8.AIL_close_soundbank(bank_nfd);
            try testing.expectEqual(before, openmiles.soundbank.loadedCount());

            // A longer name continuing past the cut character mismatches:
            // the field spells four bytes, not five characters.
            const longer: [:0]const u8 = "caf\u{00e9}x";
            try testing.expect(api_v8.AIL_open_soundbank(@ptrCast(path_z.ptr), @ptrCast(@constCast(longer.ptr))) == null);
            try testing.expectEqual(before, openmiles.soundbank.loadedCount());
        }
    };
    try write.go(img[0..n]);
}

test "opening the same soundbank file twice loads one bank" {
    // A game that opens a bank, does not see what it expected, and opens it
    // again must end where one open leaves it: one bank in the container, one
    // metadata copy, and a close matching each open.
    var img: [128]u8 = undefined;
    const n = buildEventBank(&img);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = openmiles.io;
    {
        const file = try tmp.dir.createFile(io, "once.mbnk", .{});
        try file.writeStreamingAll(io, img[0..n]);
        file.close(io);
    }
    var path_buf: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, ".zig-cache{c}tmp{c}{s}{c}once.mbnk", .{ std.fs.path.sep, std.fs.path.sep, &tmp.sub_path, std.fs.path.sep });
    const path_z: [:0]u8 = try openmiles.global_allocator.*.dupeSentinel(u8, path, 0);
    defer openmiles.global_allocator.*.free(path_z);

    const before = openmiles.soundbank.loadedCount();
    const first = api_v8.AIL_open_soundbank(@ptrCast(path_z.ptr), null) orelse return error.OpenFailed;
    const second = api_v8.AIL_open_soundbank(@ptrCast(path_z.ptr), null) orelse return error.OpenFailed;
    try testing.expectEqual(@intFromPtr(first), @intFromPtr(second));
    try testing.expectEqual(before + 1, openmiles.soundbank.loadedCount());

    // The event is resolvable through either handle, and the first close leaves
    // it resolvable: the second open is still open.
    const ev = api_miles.MilesFindEvent(first, "boom") orelse return error.NoEvent;
    try testing.expectEqualStrings("9;4;<;", std.mem.span(@as([*:0]const u8, @ptrCast(ev))));
    api_v8.AIL_close_soundbank(first);
    try testing.expectEqual(before + 1, openmiles.soundbank.loadedCount());
    try testing.expect(api_miles.MilesFindEvent(second, "boom") != null);

    api_v8.AIL_close_soundbank(second);
    try testing.expectEqual(before, openmiles.soundbank.loadedCount());

    // A repeat close of the last handle is a no-op, not a double free: the
    // address is re-presented after teardown freed the Bank.
    api_v8.AIL_close_soundbank(second);
    try testing.expectEqual(before, openmiles.soundbank.loadedCount());
}

test "AIL_get_event_contents returns the event bytecode pointer" {
    var img: [128]u8 = undefined;
    const n = buildEventBank(&img);
    const bank = try openmiles.soundbank.loadFromMemory(openmiles.global_allocator.*, "syn.mbnk", img[0..n]);
    defer bank.deinit();
    const bptr: ?*anyopaque = @ptrCast(bank);
    var ev: ?[*]const u8 = null;
    try testing.expectEqual(@as(i32, 1), api_v8.AIL_get_event_contents(bptr, cstr("boom"), @ptrCast(&ev)));
    try testing.expectEqualStrings("9;4;<;", std.mem.span(@as([*:0]const u8, @ptrCast(ev.?))));
    try testing.expectEqual(@as(i32, 0), api_v8.AIL_get_event_contents(bptr, cstr("nope"), @ptrCast(&ev)));
    try testing.expect(ev == null);
}

test "AIL_sound_asset_filename formats *<bank><sound> and returns DataLen" {
    var img: [200]u8 = undefined;
    @memset(&img, 0);
    const sb = openmiles.soundbank;
    std.mem.writeInt(u32, img[0..4], sb.BANK_TAG, .little);
    std.mem.writeInt(i32, img[4..8], 8, .little);
    std.mem.writeInt(u32, img[32..36], 60, .little); // sounds table offset
    std.mem.writeInt(u32, img[52..56], 1, .little); // sound count
    @memcpy(img[56..60], "g\x00\x00\x00");
    std.mem.writeInt(u32, img[60..64], 68, .little); // Sounds[0].NameOffset
    std.mem.writeInt(u32, img[64..68], 80, .little); // Sounds[0].DataOffset -> Sound struct
    @memcpy(img[68..73], "shot\x00");
    // Sound struct at 80: FileNameOffset (Sound+4) = 40 -> filename at 120
    std.mem.writeInt(u32, img[84..88], 40, .little);
    // MILESBANKSOUNDINFO.DataLen at Sound+12(Info)+12 = 104
    std.mem.writeInt(i32, img[104..108], 12345, .little);
    @memcpy(img[120..129], "shot.wav\x00");
    const total: i32 = 129;
    std.mem.writeInt(i32, img[8..12], total, .little);

    const bank = try openmiles.soundbank.loadFromMemory(openmiles.global_allocator.*, "guns.mbnk", img[0..@intCast(total)]);
    defer bank.deinit();
    var out: [128]u8 = undefined;
    const dl = api_v8.AIL_sound_asset_filename_v8(@ptrCast(bank), cstr("shot"), @ptrCast(&out));
    try testing.expectEqual(@as(i32, 12345), dl);
    try testing.expectEqualStrings("*guns.mbnkshot.wav", std.mem.span(@as([*:0]const u8, @ptrCast(&out))));
    try testing.expectEqual(@as(i32, -1), api_v8.AIL_sound_asset_filename_v8(@ptrCast(bank), cstr("nope"), @ptrCast(&out)));
}

// One-sound bank image (200 bytes, meta_size 120) shared by the Miles
// soundbank tests: header + the directory/record pointing at the sound
// struct at 80, name "boom" at 76. Callers patch the fields under test
// (duration, data offset, filename info) before loading.
fn boomBankImage() [200]u8 {
    var img: [200]u8 = undefined;
    @memset(&img, 0);
    const sb = openmiles.soundbank;
    std.mem.writeInt(u32, img[0..4], sb.BANK_TAG, .little);
    std.mem.writeInt(i32, img[4..8], 8, .little);
    std.mem.writeInt(u32, img[32..36], 60, .little);
    std.mem.writeInt(u32, img[52..56], 1, .little);
    std.mem.writeInt(u32, img[60..64], 76, .little);
    std.mem.writeInt(u32, img[64..68], 80, .little);
    @memcpy(img[76..81], "boom\x00");
    std.mem.writeInt(i32, img[8..12], 120, .little);
    return img;
}

test "AIL_sound_asset_info copies MILESBANKSOUNDINFO and returns buffer requirement" {
    var img: [200]u8 = undefined;
    @memset(&img, 0);
    const sb = openmiles.soundbank;
    std.mem.writeInt(u32, img[0..4], sb.BANK_TAG, .little);
    std.mem.writeInt(i32, img[4..8], 8, .little);
    std.mem.writeInt(u32, img[32..36], 60, .little);
    std.mem.writeInt(u32, img[52..56], 1, .little);
    @memcpy(img[56..60], "g\x00\x00\x00");
    std.mem.writeInt(u32, img[60..64], 68, .little);
    std.mem.writeInt(u32, img[64..68], 80, .little);
    @memcpy(img[68..73], "shot\x00");
    // Sound struct at 80. Info occupies 92..136, so the filename goes after it.
    std.mem.writeInt(u32, img[84..88], 56, .little); // FileNameOffset (Sound+4) -> 80+56=136
    // Info at Sound+12 = 92: ChannelCount=2, Rate=44100 (Info+8), DataLen=12345 (Info+12)
    std.mem.writeInt(i32, img[92..96], 2, .little);
    std.mem.writeInt(i32, img[100..104], 44100, .little);
    std.mem.writeInt(i32, img[104..108], 12345, .little);
    @memcpy(img[136..145], "shot.wav\x00");
    const total: i32 = 145;
    std.mem.writeInt(i32, img[8..12], total, .little);

    const bank = try openmiles.soundbank.loadFromMemory(openmiles.global_allocator.*, "guns.mbnk", img[0..@intCast(total)]);
    defer bank.deinit();
    var fnbuf: [128]u8 = undefined;
    var info: [44]u8 = undefined;
    const req = api_v9.AIL_sound_asset_info(@ptrCast(bank), cstr("shot"), @ptrCast(&fnbuf), @ptrCast(&info));
    try testing.expectEqual(@as(i32, 2 + 9 + 8), req);
    try testing.expectEqualStrings("*guns.mbnkshot.wav", std.mem.span(@as([*:0]const u8, @ptrCast(&fnbuf))));
    try testing.expectEqual(@as(i32, 2), std.mem.readInt(i32, info[0..4], .little)); // ChannelCount
    try testing.expectEqual(@as(i32, 44100), std.mem.readInt(i32, info[8..12], .little)); // Rate
    try testing.expectEqual(@as(i32, 12345), std.mem.readInt(i32, info[12..16], .little)); // DataLen
    // querying with null output buffers still returns the requirement
    try testing.expectEqual(@as(i32, 19), api_v9.AIL_sound_asset_info(@ptrCast(bank), cstr("shot"), null, null));
}

test "MilesGetEventLength resolves first start-sound duration via the container" {
    // Build a start-sound event that references sound "boom".
    const ev = api_v8.AIL_create_event() orelse return error.NoEvent;
    _ = api_v8.AIL_add_start_sound_event_step(ev, cstr("boom:0:"), null, 0, null, null, null, null, null, null, 0, 0, 0, 0, 0, 0, null, 0, 0, 0, 0, 0, 0, 0);
    const estr = api_v8.AIL_close_event(ev) orelse return error.NoStr;
    defer std.c.free(estr);
    const etext = std.mem.span(@as([*:0]const u8, @ptrCast(estr)));
    const elen = etext.len + 1;

    var img: [512]u8 = undefined;
    @memset(&img, 0);
    const sb = openmiles.soundbank;
    std.mem.writeInt(u32, img[0..4], sb.BANK_TAG, .little);
    std.mem.writeInt(i32, img[4..8], 8, .little);
    std.mem.writeInt(u32, img[20..24], 60, .little); // events table @60
    std.mem.writeInt(u32, img[32..36], 68, .little); // sounds table @68
    std.mem.writeInt(u32, img[40..44], 1, .little); // event count
    std.mem.writeInt(u32, img[52..56], 1, .little); // sound count
    @memcpy(img[56..60], "b\x00\x00\x00");
    std.mem.writeInt(u32, img[60..64], 76, .little); // Events[0].NameOffset -> "evt"
    std.mem.writeInt(u32, img[64..68], 100, .little); // Events[0].DataOffset -> event text
    std.mem.writeInt(u32, img[68..72], 82, .little); // Sounds[0].NameOffset -> "boom"
    std.mem.writeInt(u32, img[72..76], 300, .little); // Sounds[0].DataOffset -> Sound struct
    @memcpy(img[76..80], "evt\x00");
    @memcpy(img[82..87], "boom\x00");
    @memcpy(img[100 .. 100 + elen], etext.ptr[0..elen]);
    // Sound struct @300: DurationMs is at Sound+12(Info)+24 = 336.
    std.mem.writeInt(u32, img[336..340], 4500, .little);
    std.mem.writeInt(i32, img[8..12], 344, .little); // meta_size

    const bank = try openmiles.soundbank.loadFromMemory(openmiles.global_allocator.*, "fx.mbnk", img[0..344]);
    defer bank.deinit();
    try testing.expectEqual(@as(i32, 4500), api_miles.MilesGetEventLength("evt"));
    try testing.expectEqual(@as(i32, 0), api_miles.MilesGetEventLength("missing"));
}

test "Miles sound instance lifecycle: enqueue, enumerate, process, stop" {
    _ = api_miles.MilesStopSoundInstances(null, 0); // clear any leftover

    // Bank with sound "boom" of 4500 ms.
    var img = boomBankImage();
    std.mem.writeInt(u32, img[116..120], 4500, .little); // DurationMs at Sound+36
    const bank = try openmiles.soundbank.loadFromMemory(openmiles.global_allocator.*, "fx.mbnk", img[0..120]);
    defer bank.deinit();

    // A start-sound event referencing "boom".
    const ev = api_v8.AIL_create_event() orelse return error.NoEvent;
    _ = api_v8.AIL_add_start_sound_event_step(ev, cstr("boom:0:"), null, 0, null, null, null, null, null, null, 0, 0, 0, 0, 0, 0, null, 0, 0, 0, 0, 0, 0, 0);
    const estr = api_v8.AIL_close_event(ev) orelse return error.NoStr;
    const qid = api_miles.MilesEnqueueEvent(@ptrCast(estr), null, 0, 0x2, 0); // FREE_EVENT
    defer _ = api_miles.MilesStopSoundInstances(null, 0);
    try testing.expect(qid != 0);

    var nx: ?*anyopaque = @ptrFromInt(std.math.maxInt(usize)); // MSS_FIRST
    var info: api_miles.MILESEVENTSOUNDINFO = undefined;
    try testing.expectEqual(@as(i32, 1), api_miles.MilesEnumerateSoundInstances(null, &nx, 0x1, null, 0, @ptrCast(&info)));
    try testing.expectEqualStrings("boom", std.mem.span(info.UsedSound.?));
    try testing.expectEqual(@as(i32, 0x1), info.Status); // PENDING
    try testing.expectEqual(@as(i32, 0), api_miles.MilesEnumerateSoundInstances(null, &nx, 0x1, null, 0, @ptrCast(&info)));

    _ = api_miles.MilesBeginEventQueueProcessing();
    var state: api_miles.MILESEVENTSTATE = undefined;
    api_miles.MilesGetEventSystemState(null, &state);
    try testing.expectEqual(@as(i32, 1), state.PlayingSoundCount);

    try testing.expectEqual(@as(u64, 1), api_miles.MilesStopSoundInstances(null, 0));
    nx = @ptrFromInt(std.math.maxInt(usize));
    try testing.expectEqual(@as(i32, 0), api_miles.MilesEnumerateSoundInstances(null, &nx, 0, null, 0, @ptrCast(&info)));
}

test "Miles stop by label stops only matching instances" {
    // The documented enumerate-then-stop pattern passes the enumerated
    // instance's own label buffer as the query. The snapshot in
    // MilesStopSoundInstances must keep that query alive across the destroy
    // that frees it, so a second instance with a different label survives.
    _ = api_miles.MilesStopSoundInstances(null, 0);
    api_miles.MilesClearEventQueue();

    var img = boomBankImage();
    std.mem.writeInt(u32, img[116..120], 4500, .little);
    const bank = try openmiles.soundbank.loadFromMemory(openmiles.global_allocator.*, "fx2.mbnk", img[0..120]);
    defer bank.deinit();

    // Instances carry the label they were started with; the stop query below
    // is matched against labels, so both instances share the label "grp"
    // and a third carries a different one that must survive.
    try testing.expect(api_miles.MilesStartSoundInstance(null, "boom", 0, 0, "grp", null, 0, 0) != 0);
    try testing.expect(api_miles.MilesStartSoundInstance(null, "boom", 0, 0, "grp", null, 0, 0) != 0);
    try testing.expect(api_miles.MilesStartSoundInstance(null, "boom", 0, 0, "other", null, 0, 0) != 0);
    defer _ = api_miles.MilesStopSoundInstances(null, 0);

    // Stop by the first instance's label: the snapshot keeps the query text
    // alive across its owner's destroy, so the second "grp" instance still
    // matches while "other" survives. Without it the first destroy zeroed the
    // caller's query buffer, and every later instance matched the empty query
    // and was stopped too.
    try testing.expectEqual(@as(u64, 2), api_miles.MilesStopSoundInstances("grp", 0));
    // Pause/resume by label report the touched count on the survivor.
    try testing.expectEqual(@as(u64, 1), api_miles.MilesPauseSoundInstances("other", 0));
    try testing.expectEqual(@as(u64, 1), api_miles.MilesResumeSoundInstances("other", 0));
    try testing.expectEqual(@as(u64, 1), api_miles.MilesStopSoundInstances(null, 0));
}

test "cache_sounds/purge_sounds events update LoadedSoundCount" {
    _ = api_miles.MilesStopSoundInstances(null, 0);
    api_miles.MilesClearEventQueue();
    api_miles.MilesShutdownEventSystem(); // clears the cache set

    var state: api_miles.MILESEVENTSTATE = undefined;
    api_miles.MilesGetEventSystemState(null, &state);
    const base = state.LoadedSoundCount;

    // Cache three sounds.
    const ev = api_v8.AIL_create_event() orelse return error.NoEvent;
    _ = api_v8.AIL_add_cache_sounds_event_step(ev, cstr("lib"), cstr("a:bee:cee"));
    const e1 = api_v8.AIL_close_event(ev) orelse return error.NoStr;
    _ = api_miles.MilesEnqueueEvent(@ptrCast(e1), null, 0, 0x2, 0);
    api_miles.MilesGetEventSystemState(null, &state);
    try testing.expectEqual(base + 3, state.LoadedSoundCount);

    // Duplicate cache is deduped.
    const ev2 = api_v8.AIL_create_event() orelse return error.NoEvent;
    _ = api_v8.AIL_add_cache_sounds_event_step(ev2, cstr("lib"), cstr("a:bee"));
    const e2 = api_v8.AIL_close_event(ev2) orelse return error.NoStr;
    _ = api_miles.MilesEnqueueEvent(@ptrCast(e2), null, 0, 0x2, 0);
    api_miles.MilesGetEventSystemState(null, &state);
    try testing.expectEqual(base + 3, state.LoadedSoundCount);

    // So is the same name in another case: the container resolves sound names
    // case-insensitively, so "BEE" is the sound already cached as "bee".
    const ev2b = api_v8.AIL_create_event() orelse return error.NoEvent;
    _ = api_v8.AIL_add_cache_sounds_event_step(ev2b, cstr("lib"), cstr("BEE:a"));
    const e2b = api_v8.AIL_close_event(ev2b) orelse return error.NoStr;
    _ = api_miles.MilesEnqueueEvent(@ptrCast(e2b), null, 0, 0x2, 0);
    api_miles.MilesGetEventSystemState(null, &state);
    try testing.expectEqual(base + 3, state.LoadedSoundCount);

    // Purge two.
    const ev3 = api_v8.AIL_create_event() orelse return error.NoEvent;
    _ = api_v8.AIL_add_uncache_sounds_event_step(ev3, cstr("lib"), cstr("a:cee"));
    const e3 = api_v8.AIL_close_event(ev3) orelse return error.NoStr;
    _ = api_miles.MilesEnqueueEvent(@ptrCast(e3), null, 0, 0x2, 0);
    api_miles.MilesGetEventSystemState(null, &state);
    try testing.expectEqual(base + 1, state.LoadedSoundCount);

    // A purge that differs only in case still evicts the cached sound.
    const ev4 = api_v8.AIL_create_event() orelse return error.NoEvent;
    _ = api_v8.AIL_add_uncache_sounds_event_step(ev4, cstr("lib"), cstr("BEE"));
    const e4 = api_v8.AIL_close_event(ev4) orelse return error.NoStr;
    _ = api_miles.MilesEnqueueEvent(@ptrCast(e4), null, 0, 0x2, 0);
    api_miles.MilesGetEventSystemState(null, &state);
    try testing.expectEqual(base, state.LoadedSoundCount);

    api_miles.MilesShutdownEventSystem();
}

test "persist events populate PersistCount and MilesEnumeratePresetPersists" {
    api_miles.MilesShutdownEventSystem(); // clear persists/cache/instances

    const ev = api_v8.AIL_create_event() orelse return error.NoEvent;
    // persist(preset, name, labels, isdynamic): the persist's identity is "name".
    _ = api_v8.AIL_add_persist_preset_event_step(ev, cstr("preset_a"), cstr("save1"), cstr(""), 0);
    const e1 = api_v8.AIL_close_event(ev) orelse return error.NoStr;
    _ = api_miles.MilesEnqueueEvent(@ptrCast(e1), null, 0, 0x2, 0);

    var state: api_miles.MILESEVENTSTATE = undefined;
    api_miles.MilesGetEventSystemState(null, &state);
    try testing.expectEqual(@as(i32, 1), state.PersistCount);

    var nx: ?*anyopaque = @ptrFromInt(std.math.maxInt(usize));
    var name: ?[*:0]const u8 = null;
    try testing.expectEqual(@as(i32, 1), api_miles.MilesEnumeratePresetPersists(null, &nx, &name));
    try testing.expectEqualStrings("save1", std.mem.span(name.?));
    try testing.expectEqual(@as(i32, 0), api_miles.MilesEnumeratePresetPersists(null, &nx, &name));

    // Re-persisting the same name is deduped.
    const ev2 = api_v8.AIL_create_event() orelse return error.NoEvent;
    _ = api_v8.AIL_add_persist_preset_event_step(ev2, cstr("preset_b"), cstr("save1"), cstr(""), 0);
    const e2 = api_v8.AIL_close_event(ev2) orelse return error.NoStr;
    _ = api_miles.MilesEnqueueEvent(@ptrCast(e2), null, 0, 0x2, 0);
    api_miles.MilesGetEventSystemState(null, &state);
    try testing.expectEqual(@as(i32, 1), state.PersistCount);

    // So is the same name in another case: the persist registry is keyed like
    // every other name registry here, so "SAVE1" is the stored "save1", not a
    // second persist.
    const ev3 = api_v8.AIL_create_event() orelse return error.NoEvent;
    _ = api_v8.AIL_add_persist_preset_event_step(ev3, cstr("preset_c"), cstr("SAVE1"), cstr(""), 0);
    const e3 = api_v8.AIL_close_event(ev3) orelse return error.NoStr;
    _ = api_miles.MilesEnqueueEvent(@ptrCast(e3), null, 0, 0x2, 0);
    api_miles.MilesGetEventSystemState(null, &state);
    try testing.expectEqual(@as(i32, 1), state.PersistCount);
    nx = @ptrFromInt(std.math.maxInt(usize));
    try testing.expectEqual(@as(i32, 1), api_miles.MilesEnumeratePresetPersists(null, &nx, &name));
    try testing.expectEqual(@as(i32, 0), api_miles.MilesEnumeratePresetPersists(null, &nx, &name));

    api_miles.MilesShutdownEventSystem();
}

test "Miles enumerate resumes past the cursor after the handed-out instance is stopped" {
    // The documented walk is enumerate-then-act: a game handles one entry,
    // stops it through a separate call, then resumes from the cursor. The
    // resume must name the next match past the cursor id (not repeat the
    // stopped entry, not skip the following one) however the list compacted
    // in between, and a cursor past every live id ends the walk.
    api_miles.MilesShutdownEventSystem();
    defer api_miles.MilesShutdownEventSystem();

    _ = api_miles.MilesStartSoundInstance(null, "e_a", 0, 0, "walkA", null, 0, 0);
    _ = api_miles.MilesStartSoundInstance(null, "e_b", 0, 0, "walkB", null, 0, 0);
    _ = api_miles.MilesStartSoundInstance(null, "e_c", 0, 0, "walkB", null, 0, 0);

    var nx: ?*anyopaque = @ptrFromInt(std.math.maxInt(usize)); // MSS_FIRST
    var info: api_miles.MILESEVENTSOUNDINFO = undefined;
    try testing.expectEqual(@as(i32, 1), api_miles.MilesEnumerateSoundInstances(null, &nx, 0, null, 0, @ptrCast(&info)));
    try testing.expectEqualStrings("e_a", std.mem.span(info.UsedSound.?));

    // Stop the entry just handed out, then resume from its cursor.
    try testing.expectEqual(@as(u64, 1), api_miles.MilesStopSoundInstances("walkA", 0));
    try testing.expectEqual(@as(i32, 1), api_miles.MilesEnumerateSoundInstances(null, &nx, 0, null, 0, @ptrCast(&info)));
    try testing.expectEqualStrings("e_b", std.mem.span(info.UsedSound.?));
    try testing.expectEqual(@as(i32, 1), api_miles.MilesEnumerateSoundInstances(null, &nx, 0, null, 0, @ptrCast(&info)));
    try testing.expectEqualStrings("e_c", std.mem.span(info.UsedSound.?));
    try testing.expectEqual(@as(i32, 0), api_miles.MilesEnumerateSoundInstances(null, &nx, 0, null, 0, @ptrCast(&info)));

    // A cursor past every live id ends the walk.
    nx = @ptrFromInt(std.math.maxInt(usize) - 1);
    try testing.expectEqual(@as(i32, 0), api_miles.MilesEnumerateSoundInstances(null, &nx, 0, null, 0, @ptrCast(&info)));
}

test "Miles sound instances filter by label query" {
    api_miles.MilesShutdownEventSystem();
    // Two start-sound instances with different labels.
    _ = api_miles.MilesStartSoundInstance(null, "music_a", 0, 0, "music", null, 0, 0);
    _ = api_miles.MilesStartSoundInstance(null, "sfx_a", 0, 0, "sfx,gun", null, 0, 0);
    defer api_miles.MilesShutdownEventSystem();

    // Enumerate by label "music" -> only the music instance.
    var nx: ?*anyopaque = @ptrFromInt(std.math.maxInt(usize));
    var info: api_miles.MILESEVENTSOUNDINFO = undefined;
    try testing.expectEqual(@as(i32, 1), api_miles.MilesEnumerateSoundInstances(null, &nx, 0, "music", 0, @ptrCast(&info)));
    try testing.expectEqualStrings("music_a", std.mem.span(info.UsedSound.?));
    try testing.expectEqual(@as(i32, 0), api_miles.MilesEnumerateSoundInstances(null, &nx, 0, "music", 0, @ptrCast(&info)));

    // Glob: "gu*" matches the "gun" label.
    nx = @ptrFromInt(std.math.maxInt(usize));
    try testing.expectEqual(@as(i32, 1), api_miles.MilesEnumerateSoundInstances(null, &nx, 0, "gu*", 0, @ptrCast(&info)));

    // Stop only "sfx" -> one removed, music remains.
    try testing.expectEqual(@as(u64, 1), api_miles.MilesStopSoundInstances("sfx", 0));
    nx = @ptrFromInt(std.math.maxInt(usize));
    try testing.expectEqual(@as(i32, 1), api_miles.MilesEnumerateSoundInstances(null, &nx, 0, null, 0, @ptrCast(&info)));
    try testing.expectEqualStrings("music_a", std.mem.span(info.UsedSound.?));
}

test "Miles label query past the stack-cache cap matches the ninth label" {
    api_miles.MilesShutdownEventSystem();
    defer api_miles.MilesShutdownEventSystem();

    // Nine labels overflow labelMatch's 8-span stack cache; the per-term
    // fallback must still find the ninth label and reject a miss.
    _ = api_miles.MilesStartSoundInstance(null, "many_a", 0, 0, "l1,l2,l3,l4,l5,l6,l7,l8,l9", null, 0, 0);
    var nx: ?*anyopaque = @ptrFromInt(std.math.maxInt(usize));
    var info: api_miles.MILESEVENTSOUNDINFO = undefined;
    try testing.expectEqual(@as(i32, 1), api_miles.MilesEnumerateSoundInstances(null, &nx, 0, "l9", 0, @ptrCast(&info)));
    try testing.expectEqualStrings("many_a", std.mem.span(info.UsedSound.?));
    nx = @ptrFromInt(std.math.maxInt(usize));
    try testing.expectEqual(@as(i32, 0), api_miles.MilesEnumerateSoundInstances(null, &nx, 0, "nope", 0, @ptrCast(&info)));
    // Multi-term query: a late term matching the ninth label still hits.
    nx = @ptrFromInt(std.math.maxInt(usize));
    try testing.expectEqual(@as(i32, 1), api_miles.MilesEnumerateSoundInstances(null, &nx, 0, "nope l9", 0, @ptrCast(&info)));
}

test "MilesSetSoundLabelLimits caps concurrent sounds per label (evicts oldest)" {
    api_miles.MilesShutdownEventSystem();
    defer api_miles.MilesShutdownEventSystem();
    try testing.expectEqual(@as(i32, 1), api_miles.MilesSetSoundLabelLimits(null, "music 2:sfx 4"));

    _ = api_miles.MilesStartSoundInstance(null, "m1", 0, 0, "music", null, 0, 0);
    _ = api_miles.MilesStartSoundInstance(null, "m2", 0, 0, "music", null, 0, 0);
    _ = api_miles.MilesStartSoundInstance(null, "m3", 0, 0, "music", null, 0, 0);

    // Only 2 "music" instances survive; the oldest (m1) was evicted.
    var count: i32 = 0;
    var seen_m1 = false;
    var nx: ?*anyopaque = @ptrFromInt(std.math.maxInt(usize));
    var info: api_miles.MILESEVENTSOUNDINFO = undefined;
    while (api_miles.MilesEnumerateSoundInstances(null, &nx, 0, "music", 0, @ptrCast(&info)) == 1) {
        count += 1;
        if (std.mem.eql(u8, std.mem.span(info.UsedSound.?), "m1")) seen_m1 = true;
    }
    try testing.expectEqual(@as(i32, 2), count);
    try testing.expect(!seen_m1);

    // sfx limit of 4 leaves a single sfx untouched.
    _ = api_miles.MilesStartSoundInstance(null, "s1", 0, 0, "sfx", null, 0, 0);
    nx = @ptrFromInt(std.math.maxInt(usize));
    var sfx: i32 = 0;
    while (api_miles.MilesEnumerateSoundInstances(null, &nx, 0, "sfx", 0, @ptrCast(&info)) == 1) sfx += 1;
    try testing.expectEqual(@as(i32, 1), sfx);
}

test "label wildcard '?' spans a whole multi-byte character" {
    api_miles.MilesShutdownEventSystem();
    defer api_miles.MilesShutdownEventSystem();

    // "caf\u{00E9}" is five bytes and four characters. A '?' is one character, so
    // "caf?" must match it and "caf" alone must not.
    _ = api_miles.MilesStartSoundInstance(null, "m1", 0, 0, "caf\u{00E9}", null, 0, 0);
    var nx: ?*anyopaque = @ptrFromInt(std.math.maxInt(usize));
    var info: api_miles.MILESEVENTSOUNDINFO = undefined;
    try testing.expectEqual(@as(i32, 1), api_miles.MilesEnumerateSoundInstances(null, &nx, 0, "caf?", 0, @ptrCast(&info)));
    nx = @ptrFromInt(std.math.maxInt(usize));
    try testing.expectEqual(@as(i32, 0), api_miles.MilesEnumerateSoundInstances(null, &nx, 0, "caf", 0, @ptrCast(&info)));
}

test "label limits evict the oldest instances by id after the list is shuffled" {
    api_miles.MilesShutdownEventSystem();
    defer api_miles.MilesShutdownEventSystem();
    try testing.expectEqual(@as(i32, 1), api_miles.MilesSetSoundLabelLimits(null, "music 2"));

    _ = api_miles.MilesStartSoundInstance(null, "m1", 0, 0, "music", null, 0, 0);
    _ = api_miles.MilesStartSoundInstance(null, "m2", 0, 0, "music", null, 0, 0);
    _ = api_miles.MilesStartSoundInstance(null, "x1", 0, 0, "other", null, 0, 0);
    _ = api_miles.MilesStartSoundInstance(null, "m3", 0, 0, "music", null, 0, 0);
    _ = api_miles.MilesStartSoundInstance(null, "m4", 0, 0, "music", null, 0, 0);
    // Stopping the middle entry moves the last one into its slot, so the list
    // order no longer tracks instance_id.
    try testing.expectEqual(@as(u64, 1), api_miles.MilesStopSoundInstances("other", 0));
    _ = api_miles.MilesStartSoundInstance(null, "m5", 0, 0, "music", null, 0, 0);

    // Cap 2 over 4 music instances: the three oldest by id (m1, m2, m3) go.
    var seen_m1 = false;
    var seen_m2 = false;
    var seen_m3 = false;
    var seen_m4 = false;
    var seen_m5 = false;
    var nx: ?*anyopaque = @ptrFromInt(std.math.maxInt(usize));
    var info: api_miles.MILESEVENTSOUNDINFO = undefined;
    var count: i32 = 0;
    while (api_miles.MilesEnumerateSoundInstances(null, &nx, 0, "music", 0, @ptrCast(&info)) == 1) {
        count += 1;
        const used = std.mem.span(info.UsedSound.?);
        if (std.mem.eql(u8, used, "m1")) seen_m1 = true;
        if (std.mem.eql(u8, used, "m2")) seen_m2 = true;
        if (std.mem.eql(u8, used, "m3")) seen_m3 = true;
        if (std.mem.eql(u8, used, "m4")) seen_m4 = true;
        if (std.mem.eql(u8, used, "m5")) seen_m5 = true;
    }
    try testing.expectEqual(@as(i32, 2), count);
    try testing.expect(!seen_m1);
    try testing.expect(!seen_m2);
    try testing.expect(!seen_m3);
    try testing.expect(seen_m4);
    try testing.expect(seen_m5);

    // A cap of 0 evicts every existing instance carrying the label before the new
    // one is added, so only the sound just started survives.
    try testing.expectEqual(@as(i32, 1), api_miles.MilesSetSoundLabelLimits(null, "music 0"));
    _ = api_miles.MilesStartSoundInstance(null, "m6", 0, 0, "music", null, 0, 0);
    nx = @ptrFromInt(std.math.maxInt(usize));
    try testing.expectEqual(@as(i32, 1), api_miles.MilesEnumerateSoundInstances(null, &nx, 0, "music", 0, @ptrCast(&info)));
    try testing.expectEqualStrings("m6", std.mem.span(info.UsedSound.?));
}

test "label limits with two labels on one sound evict under both caps in one pass" {
    api_miles.MilesShutdownEventSystem();
    defer api_miles.MilesShutdownEventSystem();
    try testing.expectEqual(@as(i32, 1), api_miles.MilesSetSoundLabelLimits(null, "music 2:sfx 1"));

    _ = api_miles.MilesStartSoundInstance(null, "m1", 0, 0, "music", null, 0, 0);
    _ = api_miles.MilesStartSoundInstance(null, "m2", 0, 0, "music", null, 0, 0);
    _ = api_miles.MilesStartSoundInstance(null, "s1", 0, 0, "sfx", null, 0, 0);
    // One sound under both labels: evicts the oldest music (cap 2) and the
    // only sfx (cap 1) before it is added.
    _ = api_miles.MilesStartSoundInstance(null, "both", 0, 0, "music,sfx", null, 0, 0);

    var info: api_miles.MILESEVENTSOUNDINFO = undefined;
    var nx: ?*anyopaque = @ptrFromInt(std.math.maxInt(usize));
    var seen_m1 = false;
    var seen_m2 = false;
    var seen_both_music = false;
    var music_count: i32 = 0;
    while (api_miles.MilesEnumerateSoundInstances(null, &nx, 0, "music", 0, @ptrCast(&info)) == 1) {
        const used = std.mem.span(info.UsedSound.?);
        if (std.mem.eql(u8, used, "m1")) seen_m1 = true;
        if (std.mem.eql(u8, used, "m2")) seen_m2 = true;
        if (std.mem.eql(u8, used, "both")) seen_both_music = true;
        music_count += 1;
    }
    try testing.expectEqual(@as(i32, 2), music_count);
    try testing.expect(!seen_m1);
    try testing.expect(seen_m2);
    try testing.expect(seen_both_music);

    nx = @ptrFromInt(std.math.maxInt(usize));
    var sfx_count: i32 = 0;
    var sfx_is_both = false;
    while (api_miles.MilesEnumerateSoundInstances(null, &nx, 0, "sfx", 0, @ptrCast(&info)) == 1) {
        if (std.mem.eql(u8, std.mem.span(info.UsedSound.?), "both")) sfx_is_both = true;
        sfx_count += 1;
    }
    try testing.expectEqual(@as(i32, 1), sfx_count);
    try testing.expect(sfx_is_both);
}

test "zero-duration instances complete on processing instead of accumulating" {
    api_miles.MilesShutdownEventSystem();
    defer api_miles.MilesShutdownEventSystem();

    // No bank is loaded, so both sounds resolve to duration 0. Before queue
    // processing they are tracked (PENDING); Begin+Complete must reap them
    // rather than leave them PLAYING forever (unbounded per-event growth).
    _ = api_miles.MilesStartSoundInstance(null, "unknown_a", 0, 0, "", null, 0, 0);
    _ = api_miles.MilesStartSoundInstance(null, "unknown_b", 0, 0, "", null, 0, 0);
    var nx: ?*anyopaque = @ptrFromInt(std.math.maxInt(usize));
    var info: api_miles.MILESEVENTSOUNDINFO = undefined;
    var pending: i32 = 0;
    while (api_miles.MilesEnumerateSoundInstances(null, &nx, 0x1, null, 0, @ptrCast(&info)) == 1) pending += 1;
    try testing.expectEqual(@as(i32, 2), pending); // PENDING before processing

    _ = api_miles.MilesBeginEventQueueProcessing();
    _ = api_miles.MilesCompleteEventQueueProcessing();

    nx = @ptrFromInt(std.math.maxInt(usize));
    try testing.expectEqual(@as(i32, 0), api_miles.MilesEnumerateSoundInstances(null, &nx, 0, null, 0, @ptrCast(&info)));
    var state: api_miles.MILESEVENTSTATE = undefined;
    api_miles.MilesGetEventSystemState(null, &state);
    try testing.expectEqual(@as(i32, 0), state.PlayingSoundCount);
}

test "completing the queue keeps survivors in id order" {
    api_miles.MilesShutdownEventSystem();
    defer api_miles.MilesShutdownEventSystem();
    _ = api_miles.MilesStartSoundInstance(null, "keep_a", 0, 0, "", null, 0, 0);
    _ = api_miles.MilesStartSoundInstance(null, "drop_b", 0, 0, "", null, 0, 0);
    _ = api_miles.MilesStartSoundInstance(null, "keep_c", 0, 0, "", null, 0, 0);
    _ = api_miles.MilesBeginEventQueueProcessing();
    // Expire only the middle instance (zero duration: elapsed 0 >= 0 completes
    // it on the next expiry visit); survivors keep long durations. The
    // in-place compaction must leave them in creation (id) order.
    const ev = openmiles.miles_events;
    ev.g_instances.items[0].duration_ms = std.math.maxInt(u32);
    ev.g_instances.items[1].duration_ms = 0;
    ev.g_instances.items[2].duration_ms = std.math.maxInt(u32);
    _ = api_miles.MilesCompleteEventQueueProcessing();
    try testing.expectEqual(@as(usize, 2), ev.g_instances.items.len);
    try testing.expectEqualStrings("keep_a", ev.g_instances.items[0].sound_name);
    try testing.expectEqualStrings("keep_c", ev.g_instances.items[1].sound_name);
    try testing.expect(ev.g_instances.items[0].instance_id < ev.g_instances.items[1].instance_id);
}

test "pending instances are bounded and finished ones are reaped on poll" {
    api_miles.MilesShutdownEventSystem();
    defer api_miles.MilesShutdownEventSystem();

    // PENDING instances never expire on their own, so starting sounds in a
    // loop without queue processing must stay at the tracked-instances cap
    // (oldest evicted), not grow g_instances for the life of the process.
    const cap = openmiles.miles_events.max_tracked_instances;
    var buf: [32]u8 = undefined;
    var i: usize = 0;
    while (i < cap + 16) : (i += 1) {
        _ = api_miles.MilesStartSoundInstance(null, zprint(&buf, "bound{d}", .{i}), 0, 0, "", null, 0, 0);
    }
    try testing.expectEqual(cap, openmiles.miles_events.g_instances.items.len);

    // A poll that expires a PLAYING instance to COMPLETE reaps it in the same
    // pass, so a game that only reads system state still releases it.
    _ = api_miles.MilesBeginEventQueueProcessing();
    var state: api_miles.MILESEVENTSTATE = undefined;
    api_miles.MilesGetEventSystemState(null, &state);
    try testing.expectEqual(@as(i32, 0), state.PlayingSoundCount);
    try testing.expectEqual(@as(usize, 0), openmiles.miles_events.g_instances.items.len);
}

test "an instance enumeration walk survives stopping instances mid-walk" {
    api_miles.MilesShutdownEventSystem();
    defer api_miles.MilesShutdownEventSystem();

    _ = api_miles.MilesStartSoundInstance(null, "a", 0, 0, "grp,a", null, 0, 0);
    _ = api_miles.MilesStartSoundInstance(null, "b", 0, 0, "grp,b", null, 0, 0);
    _ = api_miles.MilesStartSoundInstance(null, "c", 0, 0, "grp,c", null, 0, 0);
    _ = api_miles.MilesStartSoundInstance(null, "d", 0, 0, "grp,d", null, 0, 0);

    // The documented MSS pattern: enumerate, act on what came back, keep
    // walking. Stopping an entry compacts the list under the cursor, so a
    // cursor naming a position rather than an identity would resume on whatever
    // slid into the freed slot and never report the rest. Each instance also
    // carries its own label so the walk stops exactly the one it enumerated.
    var seen: usize = 0;
    var seen_c = false;
    var nx: ?*anyopaque = @ptrFromInt(std.math.maxInt(usize));
    var info: api_miles.MILESEVENTSOUNDINFO = undefined;
    while (api_miles.MilesEnumerateSoundInstances(null, &nx, 0, "grp", 0, @ptrCast(&info)) == 1) {
        seen += 1;
        const used = info.UsedSound.?;
        if (std.mem.eql(u8, std.mem.span(used), "c")) seen_c = true;
        try testing.expectEqual(@as(u64, 1), api_miles.MilesStopSoundInstances(used, 0));
    }
    try testing.expectEqual(@as(usize, 4), seen);
    try testing.expect(seen_c);

    // Everything the walk acted on is gone.
    try testing.expectEqual(@as(u64, 0), api_miles.MilesStopSoundInstances("grp", 0));
}

test "container resolves bank-prefixed sound names (Container_GetSound)" {
    var img = boomBankImage();
    std.mem.writeInt(u32, img[116..120], 4500, .little); // DurationMs at Sound+36
    const bank = try openmiles.soundbank.loadFromMemory(openmiles.global_allocator.*, "fx.mbnk", img[0..120]);
    defer bank.deinit();
    // "<bank>/<sound>" and the bare name both resolve; an unknown name does not.
    try testing.expectEqual(@as(?u32, 4500), openmiles.soundbank.containerSoundDurationMs("fx/boom"));
    // A Windows-authored reference spells the separator '\' on every host.
    try testing.expectEqual(@as(?u32, 4500), openmiles.soundbank.containerSoundDurationMs("fx\\boom"));
    try testing.expectEqual(@as(?u32, 4500), openmiles.soundbank.containerSoundDurationMs("boom"));
    try testing.expectEqual(@as(?u32, null), openmiles.soundbank.containerSoundDurationMs("nope"));
}

test "soundbank rejects lying u32 sound offsets without overflowing" {
    var img = boomBankImage();
    // DataOffset = maxInt(u32): every offset computation on this record must
    // widen/saturate instead of overflowing a u32 addition (panic in safe
    // builds, wrap -> bogus reads in release).
    std.mem.writeInt(u32, img[64..68], std.math.maxInt(u32), .little);
    const bank = try openmiles.soundbank.loadFromMemory(testing.allocator, "evil.mbnk", img[0..120]);
    defer bank.deinit();

    var fname: [64]u8 = undefined;
    try testing.expectEqual(@as(i32, -1), bank.soundAssetFilename("boom", &fname));
    try testing.expectEqual(@as(u8, 0), fname[0]);
    try testing.expectEqual(@as(i32, 0), bank.soundAssetInfo("boom", &fname, null));
    try testing.expectEqual(@as(u8, 0), fname[0]);
    // Found by name but its record lies past the metadata: duration reports 0.
    try testing.expectEqual(@as(?u32, 0), openmiles.soundbank.containerSoundDurationMs("boom"));
}

test "MilesTextDumpEventSystem reports system/instance/persist counts" {
    api_miles.MilesShutdownEventSystem();
    defer api_miles.MilesShutdownEventSystem();
    _ = api_miles.MilesStartupEventSystem(null, 0, null, 0);
    _ = api_miles.MilesStartSoundInstance(null, "a", 0, 0, "", null, 0, 0);
    const dump = api_miles.MilesTextDumpEventSystem() orelse return error.NoDump;
    defer std.c.free(dump);
    const text = std.mem.span(@as([*:0]const u8, @ptrCast(dump)));
    try testing.expect(std.mem.indexOf(u8, text, "Event System Count: 1") != null);
    try testing.expect(std.mem.indexOf(u8, text, "Sound Instance Count: 1") != null);
    // Named in the test title: with no persist created the count is 0, so
    // a dump that printed a stale or wrong persist count fails here.
    try testing.expect(std.mem.indexOf(u8, text, "Persistent Preset Count: 0") != null);
}

test "MilesEnqueueEventByName resolves the event from the container and enqueues it" {
    api_miles.MilesShutdownEventSystem();
    defer api_miles.MilesShutdownEventSystem();

    // Build a start-sound event referencing "boom" and store it in a bank under "evt".
    const ev = api_v8.AIL_create_event() orelse return error.NoEvent;
    _ = api_v8.AIL_add_start_sound_event_step(ev, cstr("boom:0:"), null, 0, null, null, null, null, null, cstr("ambient"), 0, 0, 0, 0, 0, 0, null, 0, 0, 0, 0, 0, 0, 0);
    const estr = api_v8.AIL_close_event(ev) orelse return error.NoStr;
    defer std.c.free(estr);
    const etext = std.mem.span(@as([*:0]const u8, @ptrCast(estr)));
    const elen = etext.len + 1;

    var img: [512]u8 = undefined;
    @memset(&img, 0);
    const sb = openmiles.soundbank;
    std.mem.writeInt(u32, img[0..4], sb.BANK_TAG, .little);
    std.mem.writeInt(i32, img[4..8], 8, .little);
    std.mem.writeInt(u32, img[20..24], 60, .little); // events table
    std.mem.writeInt(u32, img[32..36], 68, .little); // sounds table
    std.mem.writeInt(u32, img[40..44], 1, .little);
    std.mem.writeInt(u32, img[52..56], 1, .little);
    std.mem.writeInt(u32, img[60..64], 76, .little); // event name @76
    std.mem.writeInt(u32, img[64..68], 100, .little); // event data @100
    std.mem.writeInt(u32, img[68..72], 82, .little); // sound name @82
    std.mem.writeInt(u32, img[72..76], 300, .little); // Sound struct @300
    @memcpy(img[76..80], "evt\x00");
    @memcpy(img[82..87], "boom\x00");
    @memcpy(img[100 .. 100 + elen], etext.ptr[0..elen]);
    std.mem.writeInt(u32, img[336..340], 2000, .little); // DurationMs at Sound+36
    std.mem.writeInt(i32, img[8..12], 344, .little);
    const bank = try openmiles.soundbank.loadFromMemory(openmiles.global_allocator.*, "amb.mbnk", img[0..344]);
    defer bank.deinit();

    // Enqueue by name -> creates a "boom" instance with the event's labels.
    try testing.expect(api_miles.MilesEnqueueEventByName("evt") != 0);
    try testing.expectEqual(@as(u64, 0), api_miles.MilesEnqueueEventByName("nope"));

    var nx: ?*anyopaque = @ptrFromInt(std.math.maxInt(usize));
    var info: api_miles.MILESEVENTSOUNDINFO = undefined;
    try testing.expectEqual(@as(i32, 1), api_miles.MilesEnumerateSoundInstances(null, &nx, 0, "ambient", 0, @ptrCast(&info)));
    try testing.expectEqualStrings("boom", std.mem.span(info.UsedSound.?));
}

test "a repeated enqueue end enqueues the event only once" {
    api_miles.MilesShutdownEventSystem();
    defer api_miles.MilesShutdownEventSystem();
    openmiles.miles_events.clearPendingEnqueues();
    defer openmiles.miles_events.clearPendingEnqueues();

    const ev = api_v8.AIL_create_event() orelse return error.NoEvent;
    _ = api_v8.AIL_add_start_sound_event_step(ev, cstr("boom:0:"), null, 0, null, null, null, null, null, cstr("ambient"), 0, 0, 0, 0, 0, 0, null, 0, 0, 0, 0, 0, 0, 0);
    const estr = api_v8.AIL_close_event(ev) orelse return error.NoStr;
    defer std.c.free(estr);
    const etext = std.mem.span(@as([*:0]const u8, @ptrCast(estr)));
    const elen = etext.len + 1;

    var img: [512]u8 = undefined;
    @memset(&img, 0);
    const sb = openmiles.soundbank;
    std.mem.writeInt(u32, img[0..4], sb.BANK_TAG, .little);
    std.mem.writeInt(i32, img[4..8], 8, .little);
    std.mem.writeInt(u32, img[20..24], 60, .little);
    std.mem.writeInt(u32, img[32..36], 68, .little);
    std.mem.writeInt(u32, img[40..44], 1, .little);
    std.mem.writeInt(u32, img[52..56], 1, .little);
    std.mem.writeInt(u32, img[60..64], 76, .little);
    std.mem.writeInt(u32, img[64..68], 100, .little);
    std.mem.writeInt(u32, img[68..72], 82, .little);
    std.mem.writeInt(u32, img[72..76], 300, .little);
    @memcpy(img[76..80], "evt\x00");
    @memcpy(img[82..87], "boom\x00");
    @memcpy(img[100 .. 100 + elen], etext.ptr[0..elen]);
    std.mem.writeInt(i32, img[8..12], 344, .little);
    const bank = try openmiles.soundbank.loadFromMemory(openmiles.global_allocator.*, "amb2.mbnk", img[0..344]);
    defer bank.deinit();

    const name: [*:0]const u8 = "evt";
    const tok = api_v9.AIL_enqueue_event_start();
    try testing.expect(api_v9.AIL_enqueue_event_end_named(tok, @ptrCast(@constCast(name))) != 0);
    // The same logical end again (a retry, a double finish): no second event.
    try testing.expectEqual(@as(u64, 0), api_v9.AIL_enqueue_event_end_named(tok, @ptrCast(@constCast(name))));
    // Cancel-then-end likewise enqueues nothing.
    const tok2 = api_v9.AIL_enqueue_event_start();
    api_v9.AIL_enqueue_event_cancel(tok2);
    try testing.expectEqual(@as(u64, 0), api_v9.AIL_enqueue_event_end_named(tok2, @ptrCast(@constCast(name))));
    try testing.expectEqual(@as(u32, 0), api_v9.AIL_event_system_command_queue_remaining());
}

test "cache_sounds namelist handles a trailing colon without a wild slot" {
    const ev = api_v8.AIL_create_event() orelse return error.NoEvent;
    // Trailing-colon list: counts 3 entries but writes only "a","b".
    _ = api_v8.AIL_add_cache_sounds_event_step(ev, cstr("lib"), cstr("a:b:"));
    const str = api_v8.AIL_close_event(ev) orelse return error.NoStr;
    defer std.c.free(str);
    var buf: [512]u8 align(8) = undefined;
    var sp: ?*openmiles.event.EVENT_STEP_INFO = null;
    var cur: ?*const anyopaque = @ptrCast(str);
    cur = api_v8.AIL_next_event_step(cur, &sp, &buf, buf.len);
    try testing.expectEqual(@backingInt(openmiles.event.StepType.cache_sounds), sp.?.type);
    const ld = sp.?.u.load;
    const list = ld.namelist.?;
    try testing.expectEqualStrings("a", std.mem.span(@as([*:0]const u8, @ptrCast(list[0].?))));
    try testing.expectEqualStrings("b", std.mem.span(@as([*:0]const u8, @ptrCast(list[1].?))));
    // The over-counted trailing slot must be null (not uninitialized scratch).
    // "a:b:" holds two names and two colons, and the count adds one for the
    // list's own length, so the count is pinned at 3 rather than left to a
    // guard that would drop this check if the count ever moved.
    try testing.expectEqual(@as(i32, 3), ld.namecount);
    try testing.expect(list[2] == null);
    cur = api_v8.AIL_next_event_step(cur, &sp, &buf, buf.len);
    try testing.expect(cur == null);
}

test "set_sample_volume_pan maps F32 0..1 to the engine volume/pan scale" {
    const hd = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer hd.deinit();
    const s = try openmiles.Sample.init(hd);
    defer s.deinit();
    api_digital.AIL_set_sample_volume_pan(s, 1.0, 0.5); // full volume, centre pan
    try testing.expectEqual(@as(i32, 127), s.original_volume);
    try testing.expectApproxEqAbs(@as(f32, 0.0), s.pan, 0.02);
    api_digital.AIL_set_sample_volume_pan(s, 0.0, 0.0); // silent, hard left
    try testing.expectEqual(@as(i32, 0), s.original_volume);
    try testing.expectApproxEqAbs(@as(f32, -1.0), s.pan, 0.02);
    api_digital.AIL_set_sample_volume_pan(s, 0.5, 1.0); // half, hard right
    try testing.expectEqual(@as(i32, 64), s.original_volume);
    try testing.expectApproxEqAbs(@as(f32, 1.0), s.pan, 0.02);
}

test "volume/pan match the exact MSS curve (gain = volume^(10/6))" {
    // wavefile.cpp: gain = volume^(10/6) (0.5 -> -10 dB ~= 0.3162), pan law
    // left=gain*(1-pan)^0.3, right=gain*pan^0.3, center uses 0.5^0.3=0.812252.
    try testing.expectEqual(@as(f32, 0.0), openmiles.mssVolumeToGain(0));
    try testing.expectEqual(@as(f32, 1.0), openmiles.mssVolumeToGain(127));
    // (before 6.5 the 0..127 table is linear, as Miles 6.0i measures)
    try testing.expectApproxEqAbs(@as(f32, if (openmiles.mss_version < 65) 64.0 / 127.0 else 0.319), openmiles.mssVolumeToGain(64), 0.01);

    const hd = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer hd.deinit();
    const s = try openmiles.Sample.init(hd);
    defer s.deinit();
    s.setVolumePanF(1.0, 0.0); // hard left
    try testing.expectApproxEqAbs(@as(f32, -1.0), s.pan, 0.001);
    s.setVolumePanF(1.0, 1.0); // hard right
    try testing.expectApproxEqAbs(@as(f32, 1.0), s.pan, 0.001);
    s.setVolumePanF(1.0, 0.5); // center -> pan 0, vol = 1*0.812 (MSS center cut)
    try testing.expectApproxEqAbs(@as(f32, 0.0), s.pan, 0.001);
    try testing.expectApproxEqAbs(@as(f32, 0.8123), s.volume, 0.01);

    // AIL_sample_pan must still report the 0..127 pan the app set, not the
    // internal balance-panner value.
    s.setVolumePanF(1.0, 0.25);
    try testing.expectEqual(@as(i32, 32), api_digital.AIL_sample_pan(s)); // 0.25*127 = 31.75, rounded
    api_digital.AIL_set_sample_pan(s, 100);
    try testing.expectEqual(@as(i32, 100), api_digital.AIL_sample_pan(s));

    // The F32 AIL_sample_volume_pan getter returns the original 0..1 vol/pan
    // the app set (the SDK inverts the gain curve / returns save_pan), not the
    // internal balance-pan value.
    api_digital.AIL_set_sample_volume_pan(s, 0.8, 0.25);
    var gv: f32 = 0;
    var gp: f32 = 0;
    api_v7.AIL_sample_volume_pan(s, &gv, &gp);
    // Exact float round-trip (no i32 0..127 quantization).
    try testing.expectApproxEqAbs(@as(f32, 0.8), gv, 0.0001);
    try testing.expectApproxEqAbs(@as(f32, 0.25), gp, 0.0001);

    // SDK wavefile.cpp stores save_volume = pow(volume,10/6) and save_pan
    // verbatim (no clamp); the getter returns pow(save_volume,6/10) == volume
    // for volume >= 0 and save_pan as-is, so out-of-range values round-trip.
    api_digital.AIL_set_sample_volume_pan(s, 1.5, 0.9);
    api_v7.AIL_sample_volume_pan(s, &gv, &gp);
    try testing.expectApproxEqAbs(@as(f32, 1.5), gv, 0.0001); // NOT clamped to 1.0
    try testing.expectApproxEqAbs(@as(f32, 0.9), gp, 0.0001);

    // Null handle: the getter leaves the caller's out-params untouched (unlike
    // AIL_sample_reverb_levels, which zeroes them).
    gv = 7.0;
    gp = 8.0;
    api_v7.AIL_sample_volume_pan(null, &gv, &gp);
    try testing.expectEqual(@as(f32, 7.0), gv);
    try testing.expectEqual(@as(f32, 8.0), gp);
}

test "non-finite volume/pan store the fallback the engine used, not NaN/Inf" {
    // The clamped v/p drove the gain while raw NaN/Inf went into save_*, so
    // the F32 getter returned an unusable value for a setting the engine had
    // sanitized. Finite out-of-range values still round-trip verbatim
    // (previous test); only non-finite falls back.
    const hd = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer hd.deinit();
    const s = try openmiles.Sample.init(hd);
    defer s.deinit();
    s.setVolumePanF(std.math.nan(f32), std.math.nan(f32));
    try testing.expectEqual(@as(f32, 0.0), s.save_vol_f);
    try testing.expectEqual(@as(f32, 0.5), s.save_pan_f);
    s.setVolumePanF(std.math.inf(f32), -std.math.inf(f32));
    try testing.expectEqual(@as(f32, 1.0), s.save_vol_f);
    try testing.expectEqual(@as(f32, 0.0), s.save_pan_f);
    var gv: f32 = 0;
    var gp: f32 = 0;
    api_v7.AIL_sample_volume_pan(s, &gv, &gp);
    try testing.expect(std.math.isFinite(gv));
    try testing.expect(std.math.isFinite(gp));
}

test "5.1 non-finite center/sub levels keep the previous level" {
    const hd = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer hd.deinit();
    const s = try openmiles.Sample.init(hd);
    defer s.deinit();
    api_v8.AIL_set_sample_51_volume_pan(s, 0.8, 0.3, 0.7, 0.5, 0.9);
    api_v8.AIL_set_sample_51_volume_pan(s, 0.8, 0.3, 0.7, std.math.nan(f32), std.math.inf(f32));
    var v: f32 = 0;
    var p: f32 = 0;
    var fb: f32 = 0;
    var c: f32 = 0;
    var sub: f32 = 0;
    api_v8.AIL_sample_51_volume_pan(s, &v, &p, &fb, &c, &sub);
    try testing.expectEqual(@as(f32, 0.5), c);
    try testing.expectEqual(@as(f32, 0.9), sub);
    try testing.expect(std.math.isFinite(s.v51_levels[4]));
    try testing.expect(std.math.isFinite(s.v51_levels[5]));
}

test "5.1 set_levels reconstructs save_pan/fb_pan/volume (inverts volume_pan)" {
    const drv = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer drv.deinit();
    const s = try openmiles.Sample.init(drv);
    defer s.deinit();
    // Set via volume_pan, read the six levels, feed them to set_levels, then
    // query volume_pan: the params must come back (the SDK reconstruction).
    api_v8.AIL_set_sample_51_volume_pan(s, 0.8, 0.5, 0.5, 0.7, 0.3);
    var fl: f32 = 0;
    var fr: f32 = 0;
    var bl: f32 = 0;
    var br: f32 = 0;
    var c: f32 = 0;
    var sub: f32 = 0;
    api_v8.AIL_sample_51_volume_levels(s, &fl, &fr, &bl, &br, &c, &sub);
    api_v8.AIL_set_sample_51_volume_levels(s, fl, fr, bl, br, c, sub);
    var v: f32 = 0;
    var p: f32 = 0;
    var fb: f32 = 0;
    var cl: f32 = 0;
    var sl: f32 = 0;
    api_v8.AIL_sample_51_volume_pan(s, &v, &p, &fb, &cl, &sl);
    try testing.expectApproxEqAbs(@as(f32, 0.8), v, 0.005);
    try testing.expectApproxEqAbs(@as(f32, 0.5), p, 0.005);
    try testing.expectApproxEqAbs(@as(f32, 0.5), fb, 0.005);
    try testing.expectApproxEqAbs(@as(f32, 0.7), cl, 0.005);
    try testing.expectApproxEqAbs(@as(f32, 0.3), sl, 0.005);
}

test "AIL_set/sample_51_volume_pan round-trips the params verbatim" {
    // The getter must return the params the app set (save_*), not values derived
    // from the computed channel levels.
    const hd = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer hd.deinit();
    const s = try openmiles.Sample.init(hd);
    defer s.deinit();
    api_v8.AIL_set_sample_51_volume_pan(s, 0.8, 0.3, 0.7, 0.5, 0.9);
    var v: f32 = 0;
    var p: f32 = 0;
    var fb: f32 = 0;
    var c: f32 = 0;
    var sub: f32 = 0;
    api_v8.AIL_sample_51_volume_pan(s, &v, &p, &fb, &c, &sub);
    try testing.expectApproxEqAbs(@as(f32, 0.8), v, 0.02);
    try testing.expectApproxEqAbs(@as(f32, 0.3), p, 0.02);
    try testing.expectApproxEqAbs(@as(f32, 0.7), fb, 0.001);
    try testing.expectApproxEqAbs(@as(f32, 0.5), c, 0.001);
    try testing.expectApproxEqAbs(@as(f32, 0.9), sub, 0.001);
}

test "AIL_set/sample_reverb_levels round-trips dry and wet independently" {
    const hd = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer hd.deinit();
    const s = try openmiles.Sample.init(hd);
    defer s.deinit();
    // dry and wet are independent in MSS (they need not sum to 1).
    api_v7.AIL_set_sample_reverb_levels(s, 0.5, 0.3);
    var dry: f32 = 0;
    var wet: f32 = 0;
    api_v7.AIL_sample_reverb_levels(s, &dry, &wet);
    try testing.expectApproxEqAbs(@as(f32, 0.5), dry, 0.001); // not 1-0.3
    try testing.expectApproxEqAbs(@as(f32, 0.3), wet, 0.001);
    // Setter and getter take the pair in the same order, so a transposed pair
    // reads back exactly what was written. The three-parameter form reads the
    // engine's wet level from a different field, so the two orders disagree
    // there: wet is the second argument, not the first.
    var rev_level: f32 = -1;
    var reflect: f32 = -1;
    var decay: f32 = -1;
    api_digital.AIL_sample_reverb(s, &rev_level, &reflect, &decay);
    try testing.expectApproxEqAbs(@as(f32, 0.3), rev_level, 0.001);
    // The SDK stores dry/wet verbatim (no clamp); out-of-range values round-trip
    // even though the engine drives the reverb node with a clamped wet.
    api_v7.AIL_set_sample_reverb_levels(s, 1.5, 1.8);
    api_v7.AIL_sample_reverb_levels(s, &dry, &wet);
    try testing.expectEqual(@as(f32, 1.5), dry);
    try testing.expectEqual(@as(f32, 1.8), wet);
}

test "digital master volume is linear (vol/127), not the sample-volume curve" {
    // The master volume is a linear final gain (F32 master sets dig->master_volume
    // directly), unlike the perceptual ^(10/6) sample-volume curve.
    const hd = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer hd.deinit();
    api_digital.AIL_set_digital_master_volume(hd, 64);
    try testing.expectApproxEqAbs(@as(f32, 0.504), hd.getMasterVolume(), 0.01); // 64/127, not ~0.319
    try testing.expectEqual(@as(i32, 64), api_digital.AIL_digital_master_volume(hd)); // round-trip
    api_digital.AIL_set_digital_master_volume(hd, 127);
    try testing.expectApproxEqAbs(@as(f32, 1.0), hd.getMasterVolume(), 0.001);
}

test "AIL_digital_master_volume_level (F32) round-trips verbatim, null->0, default 1.0" {
    // SDK genericdig.cpp: default dig->master_volume = 1.0F; the F32 setter
    // stores verbatim (no clamp) and the getter returns the raw field.
    try testing.expectEqual(@as(f32, 0.0), api_v7.AIL_digital_master_volume_level(null));
    const hd = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer hd.deinit();
    try testing.expectApproxEqAbs(@as(f32, 1.0), api_v7.AIL_digital_master_volume_level(hd), 0.001); // default
    api_v7.AIL_set_digital_master_volume_level(hd, 0.5);
    try testing.expectApproxEqAbs(@as(f32, 0.5), api_v7.AIL_digital_master_volume_level(hd), 0.001);
    // Out-of-range value must survive the round-trip un-clamped (SDK stores verbatim).
    api_v7.AIL_set_digital_master_volume_level(hd, 1.5);
    try testing.expectApproxEqAbs(@as(f32, 1.5), api_v7.AIL_digital_master_volume_level(hd), 0.001);
    api_v7.AIL_set_digital_master_volume_level(null, 0.3); // null setter: no crash
}

test "AIL_digital_configuration reports rate + DIG_F_* format, null-safe" {
    // SDK genericdig.cpp: *rate = dig->DMA_rate; *format = dig->hw_format.
    // Our 16-bit miniaudio backend => DIG_F_MONO_16=1 / DIG_F_STEREO_16=3.
    var rate: i32 = -1;
    var format: i32 = -1;
    api_digital.AIL_digital_configuration(null, &rate, &format, null); // null driver: no write
    try testing.expectEqual(@as(i32, -1), rate);
    try testing.expectEqual(@as(i32, -1), format);

    const stereo = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer stereo.deinit();
    api_digital.AIL_digital_configuration(stereo, &rate, &format, null);
    try testing.expectEqual(@as(i32, 44100), rate);
    try testing.expectEqual(@as(i32, 3), format); // DIG_F_STEREO_16

    const mono = try openmiles.DigitalDriver.init(testing.allocator, 22050, 16, 1);
    defer mono.deinit();
    api_digital.AIL_digital_configuration(mono, &rate, &format, null);
    try testing.expectEqual(@as(i32, 22050), rate);
    try testing.expectEqual(@as(i32, 1), format); // DIG_F_MONO_16

    // A driver wider than stereo reports the DIG_F_MULTICHANNEL_MASK spelling
    // AIL_WAV_file_write reads back: channel count in the high 16 bits, gated
    // to MSS 8.0+ (pre-8.0 bit 16 was DIG_F_USING_ASI). Below 8.0 the stereo
    // code stands, as the write side falls back to it.
    const multi = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 6);
    defer multi.deinit();
    api_digital.AIL_digital_configuration(multi, &rate, &format, null);
    if (openmiles.mss_version >= 80) {
        try testing.expectEqual(@as(i32, @intCast((@as(u32, 6) << 16) | openmiles.dig_f_multichannel_mask | @as(u32, @backingInt(openmiles.DigFormat.stereo_16)))), format);
    } else {
        try testing.expectEqual(@as(i32, 3), format); // DIG_F_STEREO_16
    }
}

test "AIL_stream_info reports the multichannel DIG_F spelling for a wide stream" {
    // Both arms (decoder and driver fallback) go through digFormatCode, the
    // encoding half of AIL_WAV_file_write's multichannel decode.
    const multi = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 6);
    defer multi.deinit();
    const s = try openmiles.Sample.init(multi);
    defer s.deinit();

    var sndtype: i32 = -1;
    api_stream.AIL_stream_info(s, null, &sndtype, null, null);
    if (openmiles.mss_version >= 80) {
        try testing.expectEqual(@as(i32, @intCast((@as(u32, 6) << 16) | openmiles.dig_f_multichannel_mask | @as(u32, @backingInt(openmiles.DigFormat.stereo_16)))), sndtype);
    } else {
        try testing.expectEqual(@as(i32, 3), sndtype); // DIG_F_STEREO_16
    }

    const pcm: [1200]u8 = @splat(0); // 100 frames of 6ch 16-bit
    const wav = try openmiles.buildWavFromPcm(testing.allocator, &pcm, 6, 44100, 16);
    defer testing.allocator.free(wav);
    try s.loadFromMemory(wav, true);
    sndtype = -1;
    api_stream.AIL_stream_info(s, null, &sndtype, null, null);
    if (openmiles.mss_version >= 80) {
        try testing.expectEqual(@as(i32, @intCast((@as(u32, 6) << 16) | openmiles.dig_f_multichannel_mask | @as(u32, @backingInt(openmiles.DigFormat.stereo_16)))), sndtype);
    } else {
        try testing.expectEqual(@as(i32, 3), sndtype); // DIG_F_STEREO_16
    }
}

test "AIL_3D_position/velocity/orientation round-trip (H3DPOBJECT: sample + listener)" {
    // Getters return exactly what the setters stored; AIL_set_3D_velocity scales
    // each component by `magnitude` (m3d.cpp set_listener_3D_velocity -> *_vector
    // with dX*magnitude), so the getter sees the pre-scaled value.
    const drv = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer drv.deinit();
    const s3 = api_3d.AIL_allocate_3D_sample_handle(drv) orelse return error.AllocFailed;
    defer api_3d.AIL_release_3D_sample_handle(s3);

    var x: f32 = 0;
    var y: f32 = 0;
    var z: f32 = 0;

    // --- Sample3D (the "else" H3DPOBJECT branch) ---
    api_3d.AIL_set_3D_position(s3, 1.0, 2.0, 3.0);
    api_3d.AIL_3D_position(s3, &x, &y, &z);
    try testing.expectEqual(@as(f32, 1.0), x);
    try testing.expectEqual(@as(f32, 2.0), y);
    try testing.expectEqual(@as(f32, 3.0), z);

    api_3d.AIL_set_3D_velocity(s3, 1.0, 2.0, 3.0, 2.0); // magnitude=2 -> (2,4,6)
    api_3d.AIL_3D_velocity(s3, &x, &y, &z);
    try testing.expectEqual(@as(f32, 2.0), x);
    try testing.expectEqual(@as(f32, 4.0), y);
    try testing.expectEqual(@as(f32, 6.0), z);

    var fx: f32 = 0;
    var fy: f32 = 0;
    var fz: f32 = 0;
    var ux: f32 = 0;
    var uy: f32 = 0;
    var uz: f32 = 0;
    api_3d.AIL_set_3D_orientation(s3, 0.0, 0.0, -1.0, 0.0, 1.0, 0.0);
    api_3d.AIL_3D_orientation(s3, &fx, &fy, &fz, &ux, &uy, &uz);
    try testing.expectEqual(@as(f32, -1.0), fz);
    try testing.expectEqual(@as(f32, 1.0), uy);

    // --- listener (the isKnownDriver branch of the same polymorphic getter) ---
    const lobj: *anyopaque = @ptrCast(drv);
    api_3d.AIL_set_3D_position(lobj, -5.0, 6.0, 7.0);
    api_3d.AIL_3D_position(lobj, &x, &y, &z);
    try testing.expectEqual(@as(f32, -5.0), x);
    try testing.expectEqual(@as(f32, 6.0), y);
    try testing.expectEqual(@as(f32, 7.0), z);
}

test "AIL_redbook_set_volume_level returns the previous volume (F32)" {
    const rb = try openmiles.Redbook.init(testing.allocator);
    defer rb.deinit();
    _ = api_v7.AIL_redbook_set_volume_level(rb, 0.8);
    const prev = api_v7.AIL_redbook_set_volume_level(rb, 0.3); // returns the prior 0.8
    try testing.expectApproxEqAbs(@as(f32, 0.8), prev, 0.02);
    try testing.expectApproxEqAbs(@as(f32, 0.3), api_v7.AIL_redbook_volume_level(rb), 0.02);
}

// A minimal in-memory VFS exercising the MSS file-callback ABI.
var vfs_data: []const u8 = "";
var vfs_pos: u32 = 0;
fn vfsOpen(name: [*:0]const u8, handle: *u32) callconv(.winapi) u32 {
    _ = name;
    handle.* = 0xABCD; // arbitrary token
    vfs_pos = 0;
    return @intCast(vfs_data.len); // MSS open returns the file length
}
fn vfsClose(h: u32) callconv(.winapi) void {
    _ = h;
}
fn vfsSeek(h: u32, offset: i32, typ: u32) callconv(.winapi) i32 {
    _ = h;
    vfs_pos = switch (typ) {
        openmiles.SEEK_SET => @intCast(@max(offset, 0)),
        openmiles.SEEK_END => @intCast(@max(@as(i64, @intCast(vfs_data.len)) + offset, 0)),
        else => vfs_pos +% @as(u32, @bitCast(offset)),
    };
    return @intCast(vfs_pos);
}
fn vfsRead(h: u32, buffer: *anyopaque, bytes: u32) callconv(.winapi) u32 {
    _ = h;
    const remain: u32 = @intCast(vfs_data.len - vfs_pos);
    const n = @min(bytes, remain);
    @memcpy(@as([*]u8, @ptrCast(buffer))[0..n], vfs_data[vfs_pos..][0..n]);
    vfs_pos += n;
    return n;
}

test "file callbacks route through the VFS with the correct ABI" {
    vfs_data = "Hello VFS payload!";
    // SDK order: (open, close, seek, read). If seek/read were swapped, the read
    // below would invoke the seek callback and fail.
    api_file.AIL_set_file_callbacks(@ptrCast(@constCast(&vfsOpen)), @ptrCast(@constCast(&vfsClose)), @ptrCast(@constCast(&vfsSeek)), @ptrCast(@constCast(&vfsRead)));
    defer api_file.AIL_set_file_callbacks(null, null, null, null);

    // AIL_file_size returns open()'s length value.
    try testing.expectEqual(@as(u32, @intCast(vfs_data.len)), api_file.AIL_file_size("any"));

    // AIL_file_read pulls the whole file through open->read->close.
    var dst: [64]u8 = undefined;
    const r = api_file.AIL_file_read("any", &dst);
    try testing.expect(r != null);
    try testing.expectEqualStrings("Hello VFS payload!", dst[0..vfs_data.len]);

    // The _info tracking variants (the REAL exports; the plain names are
    // __FILE__/__LINE__ macros) must do the same work, not return null/0.
    const fname: ?*anyopaque = @ptrCast(@constCast("any"));
    try testing.expectEqual(@as(i32, @intCast(vfs_data.len)), api_v9.AIL_file_size_info(fname, null, 0));
    var dst2: [64]u8 = undefined;
    const r2 = api_v9.AIL_file_read_info(fname, &dst2, null, 0);
    try testing.expect(r2 != null);
    try testing.expectEqualStrings("Hello VFS payload!", dst2[0..vfs_data.len]);
    // Null filename is guarded (no deref of the span).
    try testing.expectEqual(@as(i32, 0), api_v9.AIL_file_size_info(null, null, 0));
}

// A VFS whose open reports length 0 (empty or sizeless file). Counts closes so
// the test can pin that AIL_file_size releases the handle on every path: open
// hands out a live token even when it cannot name a size.
var zero_len_open_calls: u32 = 0;
var zero_len_close_calls: u32 = 0;
var zero_len_seek_end: i32 = 0;
var zero_len_seek_set: i32 = 0;
fn zeroLenOpen(name: [*:0]const u8, handle: *u32) callconv(.winapi) u32 {
    _ = name;
    zero_len_open_calls += 1;
    handle.* = 0xBEEF;
    return 0;
}
fn zeroLenClose(h: u32) callconv(.winapi) void {
    if (h == 0xBEEF) zero_len_close_calls += 1;
}
fn zeroLenSeek(h: u32, offset: i32, typ: u32) callconv(.winapi) i32 {
    _ = h;
    if (typ == openmiles.SEEK_END and offset == 0) return zero_len_seek_end;
    if (typ == openmiles.SEEK_SET) return zero_len_seek_set;
    return 0;
}

test "AIL_file_size closes the VFS handle when open reports length 0" {
    api_file.AIL_set_file_callbacks(@ptrCast(@constCast(&zeroLenOpen)), @ptrCast(@constCast(&zeroLenClose)), @ptrCast(@constCast(&zeroLenSeek)), @ptrCast(@constCast(&vfsRead)));
    defer api_file.AIL_set_file_callbacks(null, null, null, null);

    // No seek fallback: size stays 0, but the opened handle must still be closed.
    zero_len_open_calls = 0;
    zero_len_close_calls = 0;
    zero_len_seek_end = 0;
    try testing.expectEqual(@as(u32, 0), api_file.AIL_file_size("empty"));
    try testing.expectEqual(@as(u32, 1), zero_len_open_calls);
    try testing.expectEqual(@as(u32, 1), zero_len_close_calls);
    // The failed probe sets the documented error state.
    try testing.expectEqualStrings("File not found", std.mem.span(api_file.AIL_file_error()));

    // Seek-to-end names a size for a length-0 open: the fallback value is
    // returned and the handle is closed exactly once more.
    zero_len_close_calls = 0;
    zero_len_seek_end = 42;
    zero_len_seek_set = 0;
    try testing.expectEqual(@as(u32, 42), api_file.AIL_file_size("sizeless"));
    try testing.expectEqual(@as(u32, 1), zero_len_close_calls);

    // A rewind that reports failure refuses the size instead of returning a
    // length whose read would start at end-of-file; the handle still closes.
    zero_len_close_calls = 0;
    zero_len_seek_set = -1;
    try testing.expectEqual(@as(u32, 0), api_file.AIL_file_size("sizeless"));
    try testing.expectEqual(@as(u32, 1), zero_len_close_calls);
    try testing.expectEqualStrings("File not found", std.mem.span(api_file.AIL_file_error()));
    zero_len_seek_set = 0;
}

test "AIL_mem_alloc_lock_info actually allocates (the real exported allocator)" {
    // AIL_mem_alloc_lock(size) is a macro for AIL_mem_alloc_lock_info(size,
    // __FILE__, __LINE__), so the _info form must allocate, not return null.
    const p = api_v9.AIL_mem_alloc_lock_info(64, null, 0);
    try testing.expect(p != null);
    // Writable, and freeable via the matching AIL_mem_free_lock.
    const bytes: [*]u8 = @ptrCast(p.?);
    bytes[0] = 0xAB;
    bytes[63] = 0xCD;
    try testing.expectEqual(@as(u8, 0xAB), bytes[0]);
    const mem = @import("api/memory.zig");
    mem.AIL_mem_free_lock(p.?);
}

test "caller lengths past the load bound are refused, not walked" {
    const api_file_local = @import("api/file.zig");
    const api_v8_local = @import("api/v8.zig");
    const api_rib_local = @import("api/rib.zig");
    const mem_local = @import("api/memory.zig");
    const api_v9_local = @import("api/v9.zig");
    // A lying length over a small buffer: both file_type spellings slice
    // the extent verbatim, so past the bound must read as UNKNOWN without
    // touching the buffer at the claimed extent.
    var junk = [_]u8{ 'J', 'U', 'N', 'K', 0, 0, 0, 0 };
    const huge: u32 = @intCast(openmiles.max_file_load_bytes + 1);
    try testing.expectEqual(@as(i32, 0), api_file_local.AIL_file_type(&junk, huge));
    try testing.expectEqual(@as(i32, 0), api_v8_local.AIL_file_type_named(&junk, "x.bin", huge));
    // decompress_ASI hands insize to the decoder before any header check.
    var out_ptr: ?*anyopaque = null;
    var out_size: u32 = 0;
    try testing.expectEqual(@as(i32, 0), api_rib_local.AIL_decompress_ASI(&junk, huge, null, &out_ptr, &out_size, null));
    try testing.expect(out_ptr == null);
    // Zero-size allocation requests must not alias OOM: a returned pointer
    // is freeable storage on every allocator spelling.
    if (mem_local.AIL_mem_alloc_lock(0)) |p| mem_local.AIL_mem_free_lock(p) else return error.TestUnexpectedResult;
    if (api_v9_local.AIL_mem_alloc_lock_info(0, null, 0)) |p| mem_local.AIL_mem_free_lock(p) else return error.TestUnexpectedResult;
    if (mem_local.MSS_alloc_info(0, 0, null, 0)) |p| mem_local.MSS_free_info(p, 0, null, 0) else return error.TestUnexpectedResult;
    // A claim past the bound is refused whole (null, not a GiB malloc), and
    // freeing a failed allocation's null is a no-op (free(NULL) in C).
    try testing.expectEqual(@as(?*anyopaque, null), mem_local.AIL_mem_alloc_lock(huge));
    try testing.expectEqual(@as(?*anyopaque, null), api_v9_local.AIL_mem_alloc_lock_info(huge, null, 0));
    try testing.expectEqual(@as(?*anyopaque, null), mem_local.MSS_alloc_info(@as(usize, huge), 0, null, 0));
    mem_local.AIL_mem_free_lock(null);
    mem_local.MSS_free_info(null, 0, null, 0);
}

// The accessors and guards the section above leaves untouched: the init-time
// parameter check, the ring-depth clamp, the read-back of play position, the
// underrun flag, and the index bound on submit.
test "StreamSource.init rejects a zero channel count" {
    // Zero channels yields frame_size 0, which divides by zero in the read
    // path, so the ring has to refuse it at the boundary.
    var ss: openmiles.StreamSource = undefined;
    try testing.expectError(error.InvalidParam, ss.init(16, 0, 44100, null, null));
}

test "StreamSource.setSlotCount clamps to the SDK ring range" {
    var ss: openmiles.StreamSource = undefined;
    try ss.init(16, 1, 22050, null, null);
    defer ss.deinit();

    var pos: u32 = 0;
    var len: u32 = 0;
    const pcm: [8]u8 = @splat(0);

    // Below mss.h's low end: the ring still offers min_slots fillable slots.
    ss.setSlotCount(0);
    // Pin the stored depth directly: bufferReady below would also pass at
    // 2 by coincidence if a sibling test left slot_count at 2 and the
    // clamp stored 0/1 but the probe loop started at current.
    try testing.expectEqual(openmiles.StreamSource.min_slots, ss.slot_count);
    _ = ss.loadBuffer(0, &pcm, pcm.len);
    _ = ss.loadBuffer(1, &pcm, pcm.len);
    try testing.expectEqual(@as(i32, -1), ss.bufferReady());

    // Above its high end: the deepest ring is max_slots, and an index past it
    // is silently dropped, not submitted, so the app's fill is reported as
    // taken by a ring that never plays it.
    ss.setSlotCount(99);
    try testing.expectEqual(openmiles.StreamSource.max_slots, ss.slot_count);
    var i: usize = 2;
    while (i < openmiles.StreamSource.max_slots) : (i += 1) _ = ss.loadBuffer(i, &pcm, pcm.len);
    try testing.expectEqual(@as(i32, -1), ss.bufferReady());
    // Past the ring depth, slotInfo reports empty rather than reading outside
    // the slot array.
    ss.slotInfo(openmiles.StreamSource.max_slots, &pos, &len);
    try testing.expectEqual(@as(u32, 0), pos);
    try testing.expectEqual(@as(u32, 0), len);
    ss.slotInfo(openmiles.StreamSource.max_slots - 1, &pos, &len);
    try testing.expectEqual(@as(u32, 0), pos);
    try testing.expectEqual(@as(u32, pcm.len), len);
}

test "StreamSource.loadBuffer ignores a slot index past the ring depth" {
    var ss: openmiles.StreamSource = undefined;
    try ss.init(16, 1, 22050, null, null);
    defer ss.deinit();

    // A 2-deep ring is the default; slot 2 belongs to no configured ring.
    const pcm: [8]u8 = @splat(0xAB);
    _ = ss.loadBuffer(2, &pcm, pcm.len);

    var pos: u32 = 0;
    var len: u32 = 0;
    ss.slotInfo(2, &pos, &len);
    try testing.expectEqual(@as(u32, 0), pos);
    try testing.expectEqual(@as(u32, 0), len);
    // The rejection leaves the real ring untouched, so slot 0 is still free.
    try testing.expectEqual(@as(i32, 0), ss.bufferReady());
}

test "StreamSource.bufferInfo reports each slot's play position and length" {
    var ss: openmiles.StreamSource = undefined;
    try ss.init(16, 1, 22050, null, null);
    defer ss.deinit();

    var pos0: u32 = 0;
    var len0: u32 = 0;
    var pos1: u32 = 0;
    var len1: u32 = 0;
    ss.bufferInfo(&pos0, &len0, &pos1, &len1);
    try testing.expectEqual(@as(u32, 0), pos0);
    try testing.expectEqual(@as(u32, 0), len0);
    try testing.expectEqual(@as(u32, 0), pos1);
    try testing.expectEqual(@as(u32, 0), len1);

    const first: [8]u8 = @splat(0);
    const second: [4]u8 = @splat(0);
    _ = ss.loadBuffer(0, &first, first.len);
    _ = ss.loadBuffer(1, &second, second.len);

    // Two 16-bit mono frames out of slot 0. Slot 1 has not been touched, so its
    // position must still read 0 with its full length pending.
    var out: [4]u8 = undefined;
    var read: u64 = 0;
    _ = openmiles.ma.ma_data_source_read_pcm_frames(&ss.base, &out, 2, &read);
    try testing.expectEqual(@as(u64, 2), read);

    ss.bufferInfo(&pos0, &len0, &pos1, &len1);
    try testing.expectEqual(@as(u32, 4), pos0);
    try testing.expectEqual(@as(u32, first.len), len0);
    try testing.expectEqual(@as(u32, 0), pos1);
    try testing.expectEqual(@as(u32, second.len), len1);

    // A depth below 2 cannot be set through the public clamp (min_slots is
    // 2), so drive the field directly: slotInfo zeroes past-depth reads and
    // bufferInfo must not leak the slot-1 buffer through the legacy path.
    ss.slot_count = 1;
    ss.bufferInfo(&pos0, &len0, &pos1, &len1);
    try testing.expectEqual(@as(u32, 4), pos0);
    try testing.expectEqual(@as(u32, first.len), len0);
    try testing.expectEqual(@as(u32, 0), pos1);
    try testing.expectEqual(@as(u32, 0), len1);
}

test "StreamSource.isStarved latches until the next submission" {
    var ss: openmiles.StreamSource = undefined;
    try ss.init(16, 1, 22050, null, null);
    defer ss.deinit();

    try testing.expect(!ss.isStarved());

    // An underrun is what a starved ring reports; a submit that lands clears
    // the flag, which is the "the app refilled in time" signal.
    var out: [8]u8 = undefined;
    var read: u64 = 0;
    _ = openmiles.ma.ma_data_source_read_pcm_frames(&ss.base, &out, 4, &read);
    try testing.expectEqual(@as(u64, 4), read);
    try testing.expect(ss.isStarved());

    _ = ss.loadBuffer(0, &@as([4]u8, @splat(0)), 4);
    try testing.expect(!ss.isStarved());
}

test "a miniaudio result code reaches the log as something an operator can act on" {
    // These failure lines are what a field log is read for: no playback device
    // under Wine is the common report, and a bare -1003 tells the reader
    // nothing. The code stays beside the description so the line can still be
    // matched against upstream.
    // Exact strings, not len > 0: the "(no description)" fallback is
    // non-empty too, so a length check passes a MA_SUCCESS whose lookup
    // fell back, erasing the code's meaning from the log line.
    try testing.expectEqualStrings("No error", openmiles.maResultDescription(openmiles.ma.MA_SUCCESS));
    try testing.expectEqualStrings("Invalid argument", openmiles.maResultDescription(openmiles.ma.MA_INVALID_ARGS));

    // An unlisted code still comes back as text ("Unknown error"), never
    // blank: the fallback covers a null or empty string, which the C API does
    // not currently produce, and a blank would erase the code's meaning from
    // its line.
    try testing.expectEqualStrings("Unknown error", openmiles.maResultDescription(-123456));
}

test "concurrent Miles starts, drains and queries lose no instance" { // A game's worker thread starting sounds while its main thread drains the
    // queue and reads the state is the ordinary split. Every registry behind
    // these calls is process-global: the instance list appends and grows its own
    // backing array, the id counter is a read-modify-write, and the status walk
    // reads the list while the drain swap-removes from it. The claim is
    // arithmetic, not timing: every started instance must be reachable in the
    // walk, so a torn length, a lost growth or a duplicated id shows up as a
    // count below the number of starts.
    _ = api_miles.MilesStartupEventSystem(null, 256, null, 0);
    defer api_miles.MilesShutdownEventSystem();
    api_miles.MilesClearEventQueue();

    const thread_count = 4;
    const per_thread = 250;
    const CB = struct {
        var gate: std.atomic.Value(u32) = .init(0);

        fn starter(slot: usize) void {
            _ = gate.fetchAdd(1, .release);
            // Bounded gate spin (see the startup race test): a peer that
            // never arrives must not hang the suite with no failure line.
            var spins: u32 = 0;
            while (gate.load(.acquire) < thread_count and spins < 100_000_000) : (spins += 1) std.atomic.spinLoopHint();
            var i: usize = 0;
            while (i < per_thread) : (i += 1) {
                // A distinct label per thread and per iteration, so the stop
                // filter below is exact rather than an approximation.
                var buf: [32]u8 = undefined;
                const nm = std.fmt.bufPrintSentinel(&buf, "s{d}_{d}", .{ slot, i }, 0) catch unreachable;
                var lb: [32]u8 = undefined;
                const label = std.fmt.bufPrintSentinel(&lb, "w{d}", .{slot}, 0) catch unreachable;
                _ = api_miles.MilesStartSoundInstance(null, nm, 0, 0, label, null, 0, 0);
            }
        }

        fn reader() void {
            _ = gate.fetchAdd(1, .release);
            var spins: u32 = 0;
            while (gate.load(.acquire) < thread_count and spins < 100_000_000) : (spins += 1) std.atomic.spinLoopHint();
            var i: usize = 0;
            while (i < per_thread) : (i += 1) {
                var st: api_miles.MILESEVENTSTATE = undefined;
                api_miles.MilesGetEventSystemState(null, &st);
                var nx: ?*anyopaque = @ptrFromInt(std.math.maxInt(usize));
                var info: api_miles.MILESEVENTSOUNDINFO = undefined;
                _ = api_miles.MilesEnumerateSoundInstances(null, &nx, 0, null, 0, @ptrCast(&info));
            }
        }
    };

    var handles: [thread_count + 1]std.Thread = undefined;
    for (handles[0..thread_count], 0..) |*h, i| h.* = try std.Thread.spawn(.{}, CB.starter, .{i});
    handles[thread_count] = try std.Thread.spawn(.{}, CB.reader, .{});
    for (handles) |h| h.join();

    // Every start is reachable in the walk, and every entry is distinct: the
    // cursor is the instance id, so two instances sharing one would make the
    // second unreachable and the count fall short.
    var seen: usize = 0;
    var nx: ?*anyopaque = @ptrFromInt(std.math.maxInt(usize));
    var info: api_miles.MILESEVENTSOUNDINFO = undefined;
    while (api_miles.MilesEnumerateSoundInstances(null, &nx, 0, null, 0, @ptrCast(&info)) == 1) {
        seen += 1;
        if (seen > thread_count * per_thread) return error.TooManyInstances;
    }
    try testing.expectEqual(@as(usize, thread_count * per_thread), seen);
    try testing.expectEqual(@as(u64, @intCast(seen)), milesLiveInstanceCount());
}

// Live instances as the module's own walk reports them. The concurrent test
// asserts against this rather than reaching into the module's list, so the
// number checked is the one a game would see.
test "perf: enumerating instances is linear, not quadratic" {
    // Each enumerate call must not rescan every instance: a full walk over
    // N instances should visit each entry about once, not once per call.
    // The counter below is the verdict, not a wall clock and not a
    // benchmark (none is kept in this tree): it counts each walk's work
    // units (binary-search probes past the cursor, plus entries the scan
    // visits, plus one per glob attempt `labelMatch` runs on a visited
    // entry and one per `globMatch` loop step, plus the query and labels
    // bytes it tokenizes per entry), so
    // a rescan that returns to the head on every call, or a per-entry
    // label cost that grows with the list, fails here even on a loaded
    // machine, whichever path does the work.
    const ev = openmiles.miles_events;
    api_miles.MilesShutdownEventSystem();
    defer api_miles.MilesShutdownEventSystem();
    _ = api_miles.MilesStartupEventSystem(null, 0, null, 0);
    const N: usize = 300;
    var buf: [32]u8 = undefined;
    var lbuf: [32]u8 = undefined;
    for (0..N) |i| {
        const nm = std.fmt.bufPrintSentinel(&buf, "s{d}", .{i}, 0) catch unreachable;
        // A distinct label per instance, so the stop below can name the
        // head entry alone instead of every instance sharing one label.
        const lbl = std.fmt.bufPrintSentinel(&lbuf, "w{d}", .{i}, 0) catch unreachable;
        _ = api_miles.MilesStartSoundInstance(null, nm, 0, 0, lbl, null, 0, 0);
    }
    try testing.expectEqual(N, ev.g_instances.items.len);
    // List stays in instance_id order (append order), so enumeration is a
    // single forward scan per walk rather than a min-search per call.
    for (ev.g_instances.items[0 .. ev.g_instances.items.len - 1], ev.g_instances.items[1..]) |a, b| {
        try testing.expect(a.instance_id < b.instance_id);
    }
    // Stopping the head entry mid-list must not shuffle the tail into its
    // slot: ordered removal keeps the survivors ascending, which is what
    // the forward scan relies on. (A swapRemove here would leave the last
    // id first and break both the order assertion and the walk below.)
    try testing.expectEqual(@as(u64, 1), api_miles.MilesStopSoundInstances("w0", 0));
    try testing.expectEqual(N - 1, ev.g_instances.items.len);
    for (ev.g_instances.items[0 .. ev.g_instances.items.len - 1], ev.g_instances.items[1..]) |a, b| {
        try testing.expect(a.instance_id < b.instance_id);
    }
    // Full walk work bound. Each live entry is visited once and each call
    // after the first spends O(log N) binary-search probes finding the
    // entry past its cursor, so the linear total is visits (N-1) plus
    // probes (at most ceil(log2(N)) per call). A rescan-from-head walk
    // visits the already-handed-out prefix on every call (quadratic),
    // as does a linear skip-to-cursor scan; either passes the old
    // visits-only equality on the first walk below but lands far past
    // this bound (quadratic alone is ~N*(N-1)/2 visits).
    ev.enumerate_for_test_visits = 0;
    var nx: ?*anyopaque = @ptrFromInt(std.math.maxInt(usize));
    var info: api_miles.MILESEVENTSOUNDINFO = undefined;
    var seen: usize = 0;
    var prev: u64 = 0;
    while (api_miles.MilesEnumerateSoundInstances(null, &nx, 0, null, 0, @ptrCast(&info)) == 1) {
        seen += 1;
        try testing.expect(info.InstanceID > prev);
        prev = info.InstanceID;
        if (seen > N) return error.TooMany;
    }
    try testing.expectEqual(N - 1, seen);
    // Binary search over N-1 entries probes at most ceil(log2(N)) times
    // per call; the terminating call probes once more. A linear total
    // (visits plus probes) stays inside twice that ceiling; quadratic
    // does not.
    const log_steps: usize = std.math.log2_int(usize, N - 1) + 1;
    // The lower bound proves the scan charged at all: visits alone are
    // N-1, so a counter that never charges (or a walk that exits before
    // scanning) stays below it, as in the MThd gate. The null query
    // runs no glob, so no step charge hides here.
    try testing.expect(ev.enumerate_for_test_visits >= N - 1);
    try testing.expect(ev.enumerate_for_test_visits <= 2 * (N - 1) + 2 * N * log_steps);

    // Re-walk with a label matching only the last entry (w299; w0 was
    // stopped above). Linear walk: the first call scans every entry to
    // find it (N-1 visits, no probes: the walk starts at the head), the
    // terminating call scans nothing past the cursor but still probes
    // for its start. A rescan-from-head walk re-examines every entry on
    // the terminating call too: 2*(N-1) visits.
    ev.enumerate_for_test_visits = 0;
    var nx2: ?*anyopaque = @ptrFromInt(std.math.maxInt(usize));
    var seen2: usize = 0;
    while (api_miles.MilesEnumerateSoundInstances(null, &nx2, 0, "w299", 0, @ptrCast(&info)) == 1) {
        seen2 += 1;
        if (seen2 > N) return error.TooMany;
    }
    try testing.expectEqual(@as(usize, 1), seen2);
    // Per entry the charges are bounded: one visit, one glob attempt,
    // the 4 query bytes and that entry's label bytes tokenized once
    // (labelMatch caches the entry's label spans per entry, not per
    // term), and at most one step per pattern or text byte the match
    // consumes (the query holds no '*', so no star retry can re-consume
    // text; each step advances the pattern or the text). The glob step
    // bound is therefore query bytes plus label bytes per entry.
    // Probes add at most log_steps for the terminating call. A
    // rescan-from-head walk doubles every charge; a linear
    // skip-to-cursor scans the N-1 prefix on that terminating call
    // (each entry's visit counted), failing the bound below.
    var label_bytes: usize = 0;
    for (ev.g_instances.items) |inst| label_bytes += inst.labels.len;
    const walk2_bound: usize = 2 * (N - 1) + 4 * (N - 1) + label_bytes + (1 + label_bytes) + log_steps;
    try testing.expect(ev.enumerate_for_test_visits >= label_bytes);
    try testing.expect(ev.enumerate_for_test_visits <= walk2_bound);
    // Bound the terminating call alone: no scans past the cursor, only
    // its binary-search probes.
    ev.enumerate_for_test_visits = 0;
    _ = api_miles.MilesEnumerateSoundInstances(null, &nx2, 0, "w299", 0, @ptrCast(&info));
    try testing.expect(ev.enumerate_for_test_visits <= log_steps);

    // One long-label entry against a star query that cannot match it:
    // the glob steps are the verdict. The two-pointer match advances
    // the text once per star retry, so its steps stay within pattern
    // bytes plus text bytes plus one retry per text byte; a body that
    // rescans the text per retry (or recurses per star) charges far
    // past that on this shape, where the short labels above could not
    // show it. The match outcome (no match) is asserted too, so a glob
    // that exits before stepping fails the lower bound, not only a
    // slow one the upper.
    const long_len: usize = 400;
    var long_buf: [520]u8 = undefined;
    @memset(long_buf[0..long_len], 'a');
    long_buf[long_len] = 0;
    const long_label = std.mem.span(@as([*:0]const u8, @ptrCast(&long_buf)));
    _ = api_miles.MilesStartSoundInstance(null, "slong", 0, 0, long_label, null, 0, 0);
    try testing.expectEqual(N, ev.g_instances.items.len);
    var star_buf: [64]u8 = undefined;
    @memset(star_buf[0..48], '*');
    @memcpy(star_buf[48..53], "*a*bx");
    star_buf[53] = 0;
    const star_query = @as([*:0]const u8, @ptrCast(&star_buf));
    const star_pat_len: usize = 53;
    ev.enumerate_for_test_visits = 0;
    var nx3: ?*anyopaque = @ptrFromInt(std.math.maxInt(usize));
    var seen3: usize = 0;
    while (api_miles.MilesEnumerateSoundInstances(null, &nx3, 0, star_query, 0, @ptrCast(&info)) == 1) {
        seen3 += 1;
        if (seen3 > N + 1) return error.TooMany;
    }
    try testing.expectEqual(@as(usize, 0), seen3);
    // Visits (N entries) plus per entry: the query and label tokenize
    // bytes (once per entry: labelMatch caches label spans), one glob
    // attempt, and glob steps. One step per star retry
    // at most (each retry advances the text by one), each retry
    // re-consuming at most the pattern tail past the last star (5
    // bytes), so steps per entry stay within
    // star_pat_len + 5 * (long_len + 1). The tokenize charge is the
    // query length plus this entry's label length, summed here.
    var walk3_label_bytes: usize = 0;
    for (ev.g_instances.items) |inst| walk3_label_bytes += inst.labels.len;
    const walk3_bound: usize = N + walk3_label_bytes + star_pat_len * N + N +
        N * (star_pat_len + 5 * (long_len + 1));
    try testing.expect(ev.enumerate_for_test_visits >= walk3_label_bytes);
    try testing.expect(ev.enumerate_for_test_visits <= walk3_bound);

    // Many query terms against one long label: labelMatch tokenizes
    // labels once per entry into a stack cache, so the labels sweep
    // charges once per entry whatever the term count. The query's 200
    // terms ("zz" each, joined by commas) never match the all-'a'
    // label, so every entry runs every term attempt (one glob attempt
    // charge each); a per-term label tokenize rescan would charge
    // terms x labels and land far past the bound below, which carries
    // one sweep per entry plus one attempt per term x entry.
    const many_terms: usize = 200;
    const term_len: usize = 2; // "zz"
    // Wire length is terms*term_len + (terms-1) commas = 599, then NUL.
    var many_buf: [600]u8 = undefined;
    for (0..many_terms) |ti| {
        many_buf[3 * ti] = 'z';
        many_buf[3 * ti + 1] = 'z';
        if (ti + 1 < many_terms) many_buf[3 * ti + 2] = ',';
    }
    many_buf[599] = 0;
    const many_query = @as([*:0]const u8, @ptrCast(&many_buf));
    ev.enumerate_for_test_visits = 0;
    var nx4: ?*anyopaque = @ptrFromInt(std.math.maxInt(usize));
    var seen4: usize = 0;
    while (api_miles.MilesEnumerateSoundInstances(null, &nx4, 0, many_query, 0, @ptrCast(&info)) == 1) {
        seen4 += 1;
        if (seen4 > N + 1) return error.TooMany;
    }
    try testing.expectEqual(@as(usize, 0), seen4);
    // Attempts: many_terms per entry, N entries. Per attempt the glob
    // steps are at most term_len (a nonmatching first character exits
    // the two-pointer match on its first step), so steps add at most
    // many_terms * N * term_len. Labels tokenize once per entry
    // (summed label_bytes), query spans once per entry (599 * N).
    // A per-term labels rescan charges many_terms x summed label
    // bytes and lands far past this bound.
    var walk4_label_bytes: usize = 0;
    for (ev.g_instances.items) |inst| walk4_label_bytes += inst.labels.len;
    const many_query_len: usize = 599;
    const walk4_bound: usize = N + many_query_len * N + walk4_label_bytes +
        many_terms * N + many_terms * N * term_len;
    try testing.expect(ev.enumerate_for_test_visits >= walk4_label_bytes + many_terms * N);
    try testing.expect(ev.enumerate_for_test_visits <= walk4_bound);

    // Multi-term query: labelMatch tokenizes each entry's labels once
    // (stack cache), so eight no-match terms charge one sweep per
    // entry plus eight glob attempts per entry, not eight sweeps.
    // The lower bound carries one sweep plus eight attempts per
    // entry; the upper bound adds the query span per entry and glob
    // steps (patterns hold no '*', so each attempt exits on its first
    // mismatch). A per-term rescan charged eight sweeps and is gone.
    const multi_query: [*:0]const u8 = "za zb zc zd ze zf zg zh";
    ev.enumerate_for_test_visits = 0;
    var nx5: ?*anyopaque = @ptrFromInt(std.math.maxInt(usize));
    var seen5: usize = 0;
    while (api_miles.MilesEnumerateSoundInstances(null, &nx5, 0, multi_query, 0, @ptrCast(&info)) == 1) {
        seen5 += 1;
        if (seen5 > N + 1) return error.TooMany;
    }
    try testing.expectEqual(@as(usize, 0), seen5);
    var term_labels_bytes: usize = 0;
    for (ev.g_instances.items) |inst| term_labels_bytes += inst.labels.len;
    const multi_query_len: usize = 23;
    try testing.expect(ev.enumerate_for_test_visits >= term_labels_bytes + 8 * N);
    try testing.expect(ev.enumerate_for_test_visits <= walk3_bound + term_labels_bytes + 8 * N + multi_query_len * N);
}

fn milesLiveInstanceCount() usize {
    var n: usize = 0;
    var nx: ?*anyopaque = @ptrFromInt(std.math.maxInt(usize));
    var info: api_miles.MILESEVENTSOUNDINFO = undefined;
    while (api_miles.MilesEnumerateSoundInstances(null, &nx, 0, null, 0, @ptrCast(&info)) == 1) n += 1;
    return n;
}

// A f32 out-param for the filter attribute calls, which take a void* the
// wrapper retypes; the test reads the value back through the same type.
fn filterAttr(handle: *anyopaque, name: [:0]const u8) f32 {
    var v: f32 = std.math.nan(f32);
    api_filter.AIL_filter_attribute(handle, name.ptr, @ptrCast(&v));
    return v;
}

fn setFilterAttr(handle: *anyopaque, name: [:0]const u8, value: f32) void {
    var v = value;
    api_filter.AIL_set_filter_attribute(handle, name.ptr, @ptrCast(&v));
}

// A filter plus the provider it registered against. AIL_open_filter refuses a
// null provider, and the process startup provider exists only while an
// earlier test's startup is outstanding, so each test builds its own instead
// of inheriting a run-order-dependent global.
const OwnedFilter = struct {
    provider: *openmiles.Provider,
    handle: *anyopaque,

    fn open(allocator: std.mem.Allocator, driver: *openmiles.DigitalDriver) !OwnedFilter {
        const provider = try openmiles.Provider.init(allocator);
        errdefer provider.deinit();
        const handle = api_filter.AIL_open_filter(provider, driver) orelse
            return error.FilterOpenFailed;
        return .{ .provider = provider, .handle = handle };
    }

    fn close(self: OwnedFilter) void {
        api_filter.AIL_close_filter(self.handle);
        self.provider.deinit();
    }
};

test "AIL_open_filter needs both a provider and a driver" {
    const allocator = testing.allocator;
    const driver = try openmiles.DigitalDriver.init(allocator, 44100, 16, 2);
    defer driver.deinit();
    const provider = try openmiles.Provider.init(allocator);
    defer provider.deinit();

    // The real SDK rejects either half being null rather than substituting a
    // default, and a caller that ignores the null handle then dereferences it.
    // A refusal names what was missing in AIL_last_error; a stale error from
    // an earlier call must not survive a successful open.
    openmiles.setLastError("stale");
    try testing.expectEqual(@as(?*anyopaque, null), api_filter.AIL_open_filter(null, driver));
    try testing.expect(!std.mem.eql(u8, "stale", std.mem.span(api_digital.AIL_last_error())));
    try testing.expectEqual(@as(?*anyopaque, null), api_filter.AIL_open_filter(provider, null));
    try testing.expectEqual(@as(?*anyopaque, null), api_filter.AIL_open_filter(null, null));
    openmiles.setLastError("stale");
    const stale_ok = try OwnedFilter.open(allocator, driver);
    try testing.expectEqualStrings("", std.mem.span(api_digital.AIL_last_error()));
    stale_ok.close();

    const filter = try OwnedFilter.open(allocator, driver);
    filter.close();
}

test "filter cutoff is clamped to 20 Hz..Nyquist and NaN is 1000 Hz" {
    const allocator = testing.allocator;
    const driver = try openmiles.DigitalDriver.init(allocator, 44100, 16, 2);
    defer driver.deinit();
    const filter = try OwnedFilter.open(allocator, driver);
    defer filter.close();
    const handle = filter.handle;

    // An untouched filter sits at the live engine's Nyquist, so a normalized
    // cutoff of 1.0 means "no filtering" whatever the device rate is.
    try testing.expectEqual(@as(f32, 22050.0), filterAttr(handle, "Cutoff"));
    try testing.expectEqual(@as(f32, 2.0), filterAttr(handle, "Order"));

    // The name is matched case-insensitively, as AIL_set_filter_attribute's
    // callers spell it either way.
    setFilterAttr(handle, "cutoff", 1000.0);
    try testing.expectEqual(@as(f32, 1000.0), filterAttr(handle, "CUTOFF"));

    // Below the floor and above the ceiling are the two ends of the clamp, and
    // both land on the bound rather than on the requested value.
    setFilterAttr(handle, "Cutoff", 0.0);
    try testing.expectEqual(@as(f32, 20.0), filterAttr(handle, "Cutoff"));
    setFilterAttr(handle, "Cutoff", -5000.0);
    try testing.expectEqual(@as(f32, 20.0), filterAttr(handle, "Cutoff"));
    setFilterAttr(handle, "Cutoff", 1.0e9);
    try testing.expectEqual(@as(f32, 22050.0), filterAttr(handle, "Cutoff"));

    // NaN would slip past the @max/@min pair and panic in the node config, so
    // the setter substitutes 1000 Hz and that is what a later read reports.
    setFilterAttr(handle, "Cutoff", std.math.nan(f32));
    try testing.expectEqual(@as(f32, 1000.0), filterAttr(handle, "Cutoff"));
}

test "unterminated attribute name reads as unknown, not past the buffer" {
    const allocator = testing.allocator;
    const driver = try openmiles.DigitalDriver.init(allocator, 44100, 16, 2);
    defer driver.deinit();
    const filter = try OwnedFilter.open(allocator, driver);
    defer filter.close();
    // No terminator in reach: std.mem.span would scan past this stack array
    // (into whatever follows), so the bounded read must refuse and the
    // attribute must read as unknown (0 from the getter, no-op setter).
    var unterminated: [64]u8 = undefined;
    @memset(&unterminated, 'a');
    const raw: [*:0]const u8 = @ptrCast(&unterminated);
    var v: f32 = std.math.nan(f32);
    api_filter.AIL_filter_attribute(filter.handle, raw, @ptrCast(&v));
    try testing.expectEqual(@as(f32, 0.0), v);
    var set_v: f32 = 1000.0;
    api_filter.AIL_set_filter_attribute(filter.handle, raw, @ptrCast(&set_v));
    try testing.expectEqual(@as(f32, 22050.0), filterAttr(filter.handle, "Cutoff"));
}

test "filter order is clamped to 1..4 and NaN is order 1" {
    const allocator = testing.allocator;
    const driver = try openmiles.DigitalDriver.init(allocator, 44100, 16, 2);
    defer driver.deinit();
    const filter = try OwnedFilter.open(allocator, driver);
    defer filter.close();
    const handle = filter.handle;

    setFilterAttr(handle, "Order", 0.0);
    try testing.expectEqual(@as(f32, 1.0), filterAttr(handle, "Order"));
    setFilterAttr(handle, "Order", 9.0);
    try testing.expectEqual(@as(f32, 4.0), filterAttr(handle, "Order"));
    setFilterAttr(handle, "Order", 3.0);
    try testing.expectEqual(@as(f32, 3.0), filterAttr(handle, "Order"));
    // Fractional values round to the nearest order (2.9 -> 3, not floor 2);
    // 2.4 rounds down to 2.
    setFilterAttr(handle, "Order", 2.9);
    try testing.expectEqual(@as(f32, 3.0), filterAttr(handle, "Order"));
    setFilterAttr(handle, "Order", 2.4);
    try testing.expectEqual(@as(f32, 2.0), filterAttr(handle, "Order"));
    setFilterAttr(handle, "Order", std.math.nan(f32));
    try testing.expectEqual(@as(f32, 1.0), filterAttr(handle, "Order"));

    // A name the filter does not implement reads as 0 and leaves the state it
    // would have changed alone, rather than matching a prefix.
    setFilterAttr(handle, "Resonance", 42.0);
    try testing.expectEqual(@as(f32, 0.0), filterAttr(handle, "Resonance"));
    try testing.expectEqual(@as(f32, 1.0), filterAttr(handle, "Order"));
}

test "filter attribute enumeration walks Cutoff and Order then exhausts" {
    const allocator = testing.allocator;
    const driver = try openmiles.DigitalDriver.init(allocator, 44100, 16, 2);
    defer driver.deinit();
    const filter = try OwnedFilter.open(allocator, driver);
    defer filter.close();
    const handle = filter.handle;

    var next: ?*anyopaque = null;
    var name: [*:0]const u8 = undefined;
    try testing.expectEqual(@as(i32, 1), api_filter.AIL_enumerate_filter_attributes(handle, &next, &name));
    try testing.expectEqualStrings("Cutoff", std.mem.span(name));
    try testing.expectEqual(@as(i32, 1), api_filter.AIL_enumerate_filter_attributes(handle, &next, &name));
    try testing.expectEqualStrings("Order", std.mem.span(name));

    // The terminal call clears the cursor and the name, so a loop that follows
    // `next` stops and a caller cannot read a stale name off it.
    try testing.expectEqual(@as(i32, 0), api_filter.AIL_enumerate_filter_attributes(handle, &next, &name));
    try testing.expectEqual(@as(?*anyopaque, null), next);
    try testing.expectEqualStrings("", std.mem.span(name));
}

test "HMSSENUM walks seeded with MSS_FIRST start at the first entry" {
    // MSS_FIRST ((HMSSENUM)-1, mss.h) seeds every HMSSENUM walk, as the
    // v8 filter-properties and Miles walks already decode it; the pre-v7
    // walks decoded it as a huge index and returned an empty walk.
    const first: ?*anyopaque = @ptrFromInt(std.math.maxInt(usize));
    _ = api_digital.AIL_startup();
    defer _ = api_digital.AIL_shutdown();

    var next: ?*anyopaque = first;
    var dest: ?*openmiles.Provider = null;
    var name: [*:0]const u8 = undefined;
    try testing.expectEqual(@as(i32, 1), api_filter.AIL_enumerate_filters(&next, &dest, &name));
    try testing.expectEqualStrings(std.mem.span(openmiles.builtin_filter_name), std.mem.span(name));
    try testing.expect(dest != null);

    next = first;
    const handle: *anyopaque = @ptrCast(dest.?);
    try testing.expectEqual(@as(i32, 1), api_filter.AIL_enumerate_filter_attributes(handle, &next, &name));
    try testing.expectEqualStrings("Cutoff", std.mem.span(name));

    next = first;
    var prov: ?*openmiles.Provider = null;
    try testing.expectEqual(@as(i32, 1), api_3d.AIL_enumerate_3D_providers(&next, &prov, &name));
    try testing.expectEqualStrings("OpenMiles Software 3D", std.mem.span(name));

    next = first;
    try testing.expectEqual(@as(i32, 1), api_3d.AIL_enumerate_3D_provider_attributes(handle, &next, &name));

    next = first;
    var rib_handle: ?*openmiles.Provider = null;
    const rib = @import("api/rib.zig");
    try testing.expectEqual(@as(i32, 1), rib.RIB_enumerate_providers("ASI codec", &next, &rib_handle));
    try testing.expect(rib_handle != null);

    const provider = dest.?;
    var entry: openmiles.RIB_INTERFACE_ENTRY = undefined;
    next = first;
    try testing.expectEqual(@as(i32, 1), rib.RIB_enumerate_interface(provider, "ASI codec", 0, &next, &entry));

    const allocator = testing.allocator;
    const driver = try openmiles.DigitalDriver.init(allocator, 44100, 16, 2);
    defer driver.deinit();
    const filter = try OwnedFilter.open(allocator, driver);
    defer filter.close();
    const s = try openmiles.Sample.init(driver);
    defer s.deinit();
    {
        const wav = try zeroWav16(allocator);
        defer allocator.free(wav);
        try s.loadFromMemory(wav, true);
    }
    api_filter.AIL_set_sample_filter(s, filter.handle, 0);
    try testing.expect(s.attached_filter != null);
    next = first;
    try testing.expectEqual(@as(i32, 1), api_v7.AIL_enumerate_sample_stage_attributes(s, &next, @ptrCast(&name)));
    try testing.expectEqualStrings("Cutoff", std.mem.span(name));
}

test "filter enumeration yields the built-in provider once" {
    var next: ?*anyopaque = null;
    var dest: ?*openmiles.Provider = null;
    var name: [*:0]const u8 = undefined;
    try testing.expectEqual(@as(i32, 1), api_filter.AIL_enumerate_filters(&next, &dest, &name));
    try testing.expectEqualStrings(std.mem.span(openmiles.builtin_filter_name), std.mem.span(name));
    // The built-in entry is backed by the process startup provider, which only
    // exists while a startup is outstanding; the identity is the contract, not
    // any particular run's use count.
    try testing.expectEqual(openmiles.startupProvider(), dest);

    try testing.expectEqual(@as(i32, 0), api_filter.AIL_enumerate_filters(&next, &dest, &name));
    try testing.expectEqual(@as(?*anyopaque, null), next);
    try testing.expectEqual(@as(?*openmiles.Provider, null), dest);
}

test "Miles 6 sample volume is linear: 64 is -6 dB, 32 is -12 dB (6.0i, measured)" {
    // Miles 6.0/6.1 work the 0..127 sample volume in integers over 128 and
    // linear in amplitude; v^(10/6) is the curve of 6.5 and later.
    if (openmiles.mss_version >= 65) return error.SkipZigTest;
    const driver = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer driver.deinit();
    const s = try openmiles.Sample.init(driver);
    defer s.deinit();
    api_digital.AIL_set_sample_volume(s, 127);
    try testing.expectApproxEqAbs(@as(f32, 1.0), s.volume, 1e-6);
    api_digital.AIL_set_sample_volume(s, 64);
    try testing.expectApproxEqAbs(@as(f32, 0.5), s.volume, 1e-6);
    api_digital.AIL_set_sample_volume(s, 32);
    try testing.expectApproxEqAbs(@as(f32, 0.25), s.volume, 1e-6);
    api_digital.AIL_set_sample_volume(s, 0);
    try testing.expectEqual(@as(f32, 0.0), s.volume);
    try testing.expectEqual(@as(i32, 0), api_digital.AIL_sample_volume(s));
}

test "Miles 6 master volume combines with a sample's in integers (6.0i, measured)" {
    // A sample's level is (v6Scale128(sample) * v6Scale128(master)) >> 7, over
    // 128, so a quiet sample under a master below full loses its fraction.
    if (openmiles.mss_version >= 65) return error.SkipZigTest;
    const driver = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer driver.deinit();
    const s = try openmiles.Sample.init(driver);
    defer s.deinit();
    try testing.expectEqual(@as(i32, 127), api_digital.AIL_digital_master_volume(driver));
    api_digital.AIL_set_digital_master_volume(driver, 88);
    try testing.expectEqual(@as(i32, 88), api_digital.AIL_digital_master_volume(driver));
    // master 88 -> 88 over 128; the sample's own gain is its level over that
    api_digital.AIL_set_sample_volume(s, 1);
    try testing.expectEqual(@as(f32, 0.0), s.volume); // (1 * 88) >> 7 == 0: silent
    api_digital.AIL_set_sample_volume(s, 2);
    try testing.expectApproxEqAbs(@as(f32, 1.0 / 88.0), s.volume, 1e-6); // (2 * 88) >> 7 == 1
    // a sample set before the master follows it
    api_digital.AIL_set_sample_volume(s, 127);
    api_digital.AIL_set_digital_master_volume(driver, 127);
    try testing.expectApproxEqAbs(@as(f32, 1.0), s.volume, 1e-6);
    try testing.expectEqual(@as(i32, 127), api_digital.AIL_digital_master_volume(driver));
    // 128 is the full master on the 0..128 scale: it must not read back
    // above the 0..127 getter ceiling, and it must leave a full sample at
    // full gain rather than scaling it by 129/128.
    api_digital.AIL_set_sample_volume(s, 127);
    api_digital.AIL_set_digital_master_volume(driver, 128);
    try testing.expectApproxEqAbs(@as(f32, 1.0), s.volume, 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 1.0), driver.getMasterVolume(), 1e-6);
    try testing.expectEqual(@as(i32, 127), api_digital.AIL_digital_master_volume(driver));
}

test "Miles 6 pan: the far side is its distance from the edge over 64.5 (6.0i, measured)" {
    if (openmiles.mss_version >= 65) return error.SkipZigTest;
    const driver = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer driver.deinit();
    const s = try openmiles.Sample.init(driver);
    defer s.deinit();
    api_digital.AIL_set_sample_pan(s, 64);
    try testing.expectEqual(@as(f32, 0.0), s.pan);
    api_digital.AIL_set_sample_pan(s, 0);
    try testing.expectApproxEqAbs(@as(f32, -1.0), s.pan, 1e-6);
    api_digital.AIL_set_sample_pan(s, 127);
    try testing.expectApproxEqAbs(@as(f32, 1.0), s.pan, 1e-6);
    // right gain at pan 32 is 32 * 2 / 129; as a balance, that minus 1
    api_digital.AIL_set_sample_pan(s, 32);
    try testing.expectApproxEqAbs(@as(f32, 64.0 / 129.0 - 1.0), s.pan, 1e-6);
    // left gain at pan 96 is (127 - 96) * 2 / 129
    api_digital.AIL_set_sample_pan(s, 96);
    try testing.expectApproxEqAbs(@as(f32, 1.0 - 62.0 / 129.0), s.pan, 1e-6);
    try testing.expectEqual(@as(i32, 96), api_digital.AIL_sample_pan(s));
}

test "a \\\\<handle> stream name parses to its handle, anything else does not" {
    // Miles names an already-open Win32 file handle as "\\<n>", n in decimal.
    try testing.expectEqual(@as(usize, 420), @intFromPtr(api_stream.handleFromStreamName("\\\\420").?));
    // AvP2's and Primal Hunt's engines write four backslashes.
    try testing.expectEqual(@as(usize, 528), @intFromPtr(api_stream.handleFromStreamName("\\\\\\\\528").?));
    try testing.expectEqual(@as(?*anyopaque, null), api_stream.handleFromStreamName("\\\\\\528"));
    try testing.expectEqual(@as(?*anyopaque, null), api_stream.handleFromStreamName("\\\\\\\\"));
    try testing.expectEqual(@as(?*anyopaque, null), api_stream.handleFromStreamName("\\\\0"));
    try testing.expectEqual(@as(?*anyopaque, null), api_stream.handleFromStreamName("\\\\"));
    try testing.expectEqual(@as(?*anyopaque, null), api_stream.handleFromStreamName("\\\\12ab"));
    try testing.expectEqual(@as(?*anyopaque, null), api_stream.handleFromStreamName("\\\\server\\share\\a.wav"));
    try testing.expectEqual(@as(?*anyopaque, null), api_stream.handleFromStreamName("C:\\music\\a.wav"));
    try testing.expectEqual(@as(?*anyopaque, null), api_stream.handleFromStreamName("420"));
}

const stream_handle_test_win32 = if (@import("builtin").os.tag == .windows) struct {
    extern "kernel32" fn GetTempPathA(n: u32, buf: [*]u8) callconv(.winapi) u32;
    extern "kernel32" fn CreateFileA(name: [*:0]const u8, access: u32, share: u32, sa: ?*anyopaque, disposition: u32, flags: u32, template: ?*anyopaque) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn WriteFile(h: ?*anyopaque, buf: [*]const u8, n: u32, written: *u32, ov: ?*anyopaque) callconv(.winapi) i32;
    extern "kernel32" fn SetFilePointer(h: ?*anyopaque, dist: i32, high: ?*i32, method: u32) callconv(.winapi) u32;
    extern "kernel32" fn CloseHandle(h: ?*anyopaque) callconv(.winapi) i32;
} else struct {};

test "AIL_open_stream reads a RIFF file at an open handle's position (Windows)" {
    // LithTech streams a sound inside a .rez archive by opening the archive,
    // seeking to the sound and passing "\\<handle>": the stream is the RIFF
    // file there, as long as its header says, and the handle stays the
    // caller's: open, and just past the sound.
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    const k = stream_handle_test_win32;
    const driver = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer driver.deinit();

    const pcm: [4410]u8 = @splat(0); // 100 ms of mono 16-bit at 22050 Hz
    const wav = try openmiles.buildWavFromPcm(testing.allocator, &pcm, 1, 22050, 16);
    defer testing.allocator.free(wav);

    var path: [300]u8 = undefined;
    const dir_len = k.GetTempPathA(260, &path);
    try testing.expect(dir_len > 0 and dir_len < 260);
    const leaf = "openmiles_stream_handle_test.bin";
    @memcpy(path[dir_len .. dir_len + leaf.len], leaf);
    path[dir_len + leaf.len] = 0;
    const GENERIC_RW: u32 = 0x80000000 | 0x40000000;
    const CREATE_ALWAYS: u32 = 2;
    const DELETE_ON_CLOSE: u32 = 0x04000000;
    const h = k.CreateFileA(@ptrCast(&path), GENERIC_RW, 0, null, CREATE_ALWAYS, DELETE_ON_CLOSE, null) orelse return error.CreateFileFailed;
    try testing.expect(@intFromPtr(h) != std.math.maxInt(usize)); // INVALID_HANDLE_VALUE
    defer _ = k.CloseHandle(h);

    // an archive: something before the sound, the sound, something after
    const pad: [100]u8 = @splat(0xAA);
    var n: u32 = 0;
    try testing.expect(k.WriteFile(h, &pad, pad.len, &n, null) != 0);
    try testing.expect(k.WriteFile(h, wav.ptr, @intCast(wav.len), &n, null) != 0);
    try testing.expect(k.WriteFile(h, &pad, pad.len, &n, null) != 0);
    try testing.expectEqual(@as(u32, pad.len), k.SetFilePointer(h, pad.len, null, 0));

    var name_buf: [32]u8 = undefined;
    const name = try std.fmt.bufPrintSentinel(&name_buf, "\\\\{d}", .{@intFromPtr(h)}, 0);
    const s = api_stream.AIL_open_stream(driver, name.ptr, 0) orelse return error.StreamDidNotOpen;
    defer api_stream.AIL_close_stream(s);

    var total_ms: i32 = 0;
    var current_ms: i32 = 0;
    api_stream.AIL_stream_ms_position(s, &total_ms, &current_ms);
    try testing.expectEqual(@as(i32, 100), total_ms);
    // read exactly the sound: the handle is just past it, and still open
    try testing.expectEqual(@as(u32, @intCast(pad.len + wav.len)), k.SetFilePointer(h, 0, null, 1));
}

// Goertzel power of one frequency in a mono signal, Hann-windowed.
fn tonePower(x: []const f32, rate: f64, freq: f64) f64 {
    const w = 2.0 * std.math.pi * freq / rate;
    const coeff = 2.0 * @cos(w);
    var s1: f64 = 0;
    var s2: f64 = 0;
    const n: f64 = @floatFromInt(x.len);
    for (x, 0..) |v, i| {
        const hann = 0.5 - 0.5 * @cos(2.0 * std.math.pi * @as(f64, @floatFromInt(i)) / (n - 1.0));
        const s0 = @as(f64, v) * hann + coeff * s1 - s2;
        s2 = s1;
        s1 = s0;
    }
    return s1 * s1 + s2 * s2 - coeff * s1 * s2;
}

test "a 22050 Hz sound upsampled to a 44100 Hz mix leaves no mirror image, at any pitch" {
    // miniaudio's engine switches the pitch resampler's low-pass filter off,
    // so a 22050 Hz sound mixed at 44100 Hz was upsampled by bare linear
    // interpolation: a 5 kHz tone came with its image at 17.05 kHz, about
    // 23 dB down. The driver turns the filter on.
    const drv = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer drv.deinit();
    try testing.expectEqual(@as(u32, openmiles.ma.MA_MAX_FILTER_ORDER), drv.engine.pitchResamplingConfig.linear.lpfOrder);

    const frames_in = 22050; // 1 s
    var pcm: [frames_in * 2]u8 = undefined;
    for (0..frames_in) |i| {
        const v: i16 = @intFromFloat(@round(16000.0 * @sin(2.0 * std.math.pi * 5000.0 * @as(f64, @floatFromInt(i)) / 22050.0)));
        std.mem.writeInt(i16, pcm[i * 2 ..][0..2], v, .little);
    }
    const wav = try openmiles.buildWavFromPcm(testing.allocator, &pcm, 1, 22050, 16);
    defer testing.allocator.free(wav);
    const s = try openmiles.Sample.init(drv);
    defer s.deinit();
    try s.loadFromMemory(wav, false);
    api_digital.AIL_start_sample(s);

    var out: [4096 * 2]f32 = undefined;
    var read: u64 = 0;
    _ = openmiles.ma.ma_engine_read_pcm_frames(&drv.engine, &out, 1024, &read); // past the filter's start
    try testing.expectEqual(openmiles.ma.MA_SUCCESS, openmiles.ma.ma_engine_read_pcm_frames(&drv.engine, &out, 4096, &read));
    try testing.expectEqual(@as(u64, 4096), read);
    var left: [4096]f32 = undefined;
    for (&left, 0..) |*v, i| v.* = out[i * 2];
    const tone = tonePower(&left, 44100, 5000);
    const image = tonePower(&left, 44100, 17050);
    try testing.expect(tone > 0);
    try testing.expect(10.0 * std.math.log10(image / tone) < -50.0);

    // miniaudio left the filter off for fear of it going unstable under a
    // changing pitch: change it every 256 frames and the output stays bounded.
    for (0..40) |k| {
        api_digital.AIL_set_sample_playback_rate(s, if (k % 2 == 0) 16000 else 30000);
        try testing.expectEqual(openmiles.ma.MA_SUCCESS, openmiles.ma.ma_engine_read_pcm_frames(&drv.engine, &out, 256, &read));
        for (out[0 .. @as(usize, @intCast(read)) * 2]) |v| try testing.expect(std.math.isFinite(v) and @abs(v) < 2.0);
    }
}

// A mono IMA ADPCM WAV of `blocks` silent 512-byte blocks (1017 frames each).
fn imaAdpcmWav(allocator: std.mem.Allocator, blocks: u32) ![]u8 {
    const block_align: u32 = 512;
    const frames_per_block: u32 = (block_align - 4) * 2 + 1;
    const data_len = blocks * block_align;
    const buf = try allocator.alloc(u8, 60 + data_len);
    @memset(buf, 0);
    @memcpy(buf[0..4], "RIFF");
    std.mem.writeInt(u32, buf[4..8], @intCast(buf.len - 8), .little);
    @memcpy(buf[8..16], "WAVEfmt ");
    std.mem.writeInt(u32, buf[16..20], 20, .little);
    std.mem.writeInt(u16, buf[20..22], 0x11, .little); // IMA ADPCM
    std.mem.writeInt(u16, buf[22..24], 1, .little); // mono
    std.mem.writeInt(u32, buf[24..28], 22050, .little);
    std.mem.writeInt(u32, buf[28..32], 22050 * block_align / frames_per_block, .little);
    std.mem.writeInt(u16, buf[32..34], @intCast(block_align), .little);
    std.mem.writeInt(u16, buf[34..36], 4, .little);
    std.mem.writeInt(u16, buf[36..38], 2, .little); // cbSize
    std.mem.writeInt(u16, buf[38..40], @intCast(frames_per_block), .little);
    @memcpy(buf[40..44], "fact");
    std.mem.writeInt(u32, buf[44..48], 4, .little);
    std.mem.writeInt(u32, buf[48..52], blocks * frames_per_block, .little);
    @memcpy(buf[52..56], "data");
    std.mem.writeInt(u32, buf[56..60], data_len, .little);
    return buf;
}

test "an IMA ADPCM loop block is in bytes of its compressed blocks (Miles 6.0i, measured)" {
    // AIL_set_sample_loop_block takes byte offsets into the sample's own data,
    // so for IMA ADPCM they are offsets into the compressed blocks, and Miles
    // loops at the start of the block each falls in. NOLF's crane (LIFT3.wav,
    // 512-byte blocks) sets bytes 3709..9535, and Miles 6.0i loops frames
    // 7119..18306: blocks 7 and 18 of 1017 frames. Dividing by the decoded
    // frame size put the loop at a fraction of that.
    const drv = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer drv.deinit();
    const wav = try imaAdpcmWav(testing.allocator, 20);
    defer testing.allocator.free(wav);
    const s = try openmiles.Sample.init(drv);
    defer s.deinit();
    try s.loadFromMemory(wav, false);

    api_digital.AIL_set_sample_loop_block(s, 3709, 9535);
    try testing.expectEqual(@as(u64, 7119), s.loop_start_frame);
    try testing.expectEqual(@as(u64, 18306), s.loop_end_frame);

    // -2 keeps a side: its frame converts back to the start of its block
    // (3584), which lands on the same frame.
    api_digital.AIL_set_sample_loop_block(s, -2, 9000);
    try testing.expectEqual(@as(u64, 7119), s.loop_start_frame);
    try testing.expectEqual(@as(u64, 17289), s.loop_end_frame);
    var lo: i32 = 0;
    var hi: i32 = 0;
    _ = api_v8.AIL_sample_loop_block(s, &lo, &hi);
    try testing.expectEqual(@as(i32, 3584), lo);
    try testing.expectEqual(@as(i32, 8704), hi);

    // a PCM sample still counts its loop block in bytes of frames
    const pcm: [4410]u8 = @splat(0);
    const pcm_wav = try openmiles.buildWavFromPcm(testing.allocator, &pcm, 1, 22050, 16);
    defer testing.allocator.free(pcm_wav);
    try s.loadFromMemory(pcm_wav, false);
    api_digital.AIL_set_sample_loop_block(s, 1000, 3000);
    try testing.expectEqual(@as(u64, 500), s.loop_start_frame);
    try testing.expectEqual(@as(u64, 1500), s.loop_end_frame);
}

test "the mix is clipped to full scale, hard, as Miles 6 saturates it" {
    // Miles 6 sums into 32-bit integers and saturates them into the output
    // (packssdw): a sum past full scale is clipped flat, with no soft knee.
    // The f32 mix went to the device as it was, past 1.0.
    try testing.expectEqual(@as(f32, 0.5), openmiles.DigitalDriver.clipToFullScale(0.5));
    try testing.expectEqual(@as(f32, -0.999), openmiles.DigitalDriver.clipToFullScale(-0.999));
    try testing.expectEqual(@as(f32, 1.0), openmiles.DigitalDriver.clipToFullScale(1.1));
    try testing.expectEqual(@as(f32, -1.0), openmiles.DigitalDriver.clipToFullScale(-3.0));
    try testing.expectEqual(@as(f32, 0.0), openmiles.DigitalDriver.clipToFullScale(std.math.nan(f32)));

    const drv = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer drv.deinit();
    // Four loud mono sounds at once: each alone is below full scale, together
    // well past it.
    const frames_in = 4410;
    var pcm: [frames_in * 2]u8 = undefined;
    for (0..frames_in) |i| std.mem.writeInt(i16, pcm[i * 2 ..][0..2], 30000, .little);
    const wav = try openmiles.buildWavFromPcm(testing.allocator, &pcm, 1, 44100, 16);
    defer testing.allocator.free(wav);
    var samples: [4]*openmiles.Sample = undefined;
    for (&samples) |*s| {
        s.* = try openmiles.Sample.init(drv);
        try s.*.loadFromMemory(wav, false);
        api_digital.AIL_start_sample(s.*);
    }
    defer for (samples) |s| s.deinit();

    var out: [1024 * 2]f32 = undefined;
    var read: u64 = 0;
    try testing.expectEqual(openmiles.ma.MA_SUCCESS, openmiles.ma.ma_engine_read_pcm_frames(&drv.engine, &out, 1024, &read));
    try testing.expectEqual(@as(u64, 1024), read);
    var peak: f32 = 0;
    for (out[0 .. @as(usize, @intCast(read)) * 2]) |v| peak = @max(peak, @abs(v));
    try testing.expectEqual(@as(f32, 1.0), peak);
    // past the resampler's start the whole block sits flat at full scale
    try testing.expectEqual(@as(f32, 1.0), out[out.len - 1]);
}

test "mixDispatch clips using the cached engine channel count" {
    const drv = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer drv.deinit();
    try testing.expectEqual(@as(u32, 2), drv.engine_channels);
    var block = [4]f32{ 2.0, -2.0, 2.0, -2.0 };
    openmiles.DigitalDriver.mixDispatch(@ptrCast(drv), &block, 1);
    try testing.expectEqual(@as(f32, 1.0), block[0]);
    try testing.expectEqual(@as(f32, -1.0), block[1]);
    try testing.expectEqual(@as(f32, 2.0), block[2]);
    try testing.expectEqual(@as(f32, -2.0), block[3]);
}

test "mixDispatch in-range scan leaves quiet blocks byte-identical" {
    // The per-block fast path scans for a sample needing clip and only then
    // runs the full clip pass. Its proof is this comparison against the
    // reference clip pass on the same bytes: a quiet block (including -0.0,
    // whose sign clipToFullScale returns verbatim) must come out bit for
    // bit unchanged, and a block with one late out-of-range or NaN sample
    // must be clipped everywhere the reference clips. The sentinel prefill
    // exposes any element the dispatch fails to reach.
    const drv = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer drv.deinit();
    const sentinel: f32 = 12345.0;
    const quiet = [_]f32{ 0.0, -0.0, 0.5, -1.0, 1.0, -0.25 };
    const late = [_]f32{ 0.0, -0.0, 0.5, -1.0, 1.0, 2.0 };
    const with_nan = [_]f32{ 0.0, -0.0, 0.5, -1.0, 1.0, std.math.nan(f32) };
    for ([_]struct { src: [6]f32, frames: u64 }{
        .{ .src = quiet, .frames = 3 },
        .{ .src = late, .frames = 3 },
        .{ .src = with_nan, .frames = 3 },
        .{ .src = late, .frames = 2 },
    }) |case| {
        var got: [6]f32 = @splat(sentinel);
        var want: [6]f32 = @splat(sentinel);
        @memcpy(got[0..], &case.src);
        @memcpy(want[0..], &case.src);
        const total = @as(usize, @intCast(case.frames)) * 2;
        for (want[0..total]) |*v| v.* = openmiles.DigitalDriver.clipToFullScale(v.*);
        openmiles.DigitalDriver.mixDispatch(@ptrCast(drv), &got, case.frames);
        for (got, want) |g, w| {
            try testing.expectEqual(@as(u32, @bitCast(w)), @as(u32, @bitCast(g)));
        }
    }
}

test "non-finite rate_factor is ignored, like factor <= 0" {
    const s = try loadedSample(testing.allocator, 64, 1, 8000);
    const drv = s.driver;
    defer drv.deinit();
    defer s.deinit();
    api_digital.AIL_set_sample_playback_rate(s, 4000);
    api_v8.AIL_set_sample_playback_rate_factor(s, 2.0);
    try testing.expectEqual(@as(f32, 2.0), api_v8.AIL_sample_playback_rate_factor(s));
    api_v8.AIL_set_sample_playback_rate_factor(s, std.math.nan(f32));
    try testing.expectEqual(@as(f32, 2.0), api_v8.AIL_sample_playback_rate_factor(s));
    api_v8.AIL_set_sample_playback_rate_factor(s, std.math.inf(f32));
    try testing.expectEqual(@as(f32, 2.0), api_v8.AIL_sample_playback_rate_factor(s));
    try testing.expect(@abs(openmiles.ma.ma_sound_get_pitch(&s.sound) - 1.0) < 0.001);
}

test "non-finite positions and master volume do not stick" {
    const drv = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer drv.deinit();
    const s3d = try openmiles.Sample3D.init(drv);
    defer s3d.deinit();
    s3d.setPosition(1.0, 2.0, 3.0);
    s3d.setPosition(std.math.nan(f32), std.math.inf(f32), 3.0);
    try testing.expectEqual(@as(f32, 0.0), s3d.pos_x);
    try testing.expectEqual(@as(f32, 0.0), s3d.pos_y);
    try testing.expectEqual(@as(f32, 3.0), s3d.pos_z);
    drv.setMasterVolume(0.5);
    drv.setMasterVolume(std.math.nan(f32));
    try testing.expect(drv.getMasterVolume() > 0.49 and drv.getMasterVolume() < 0.51);
    drv.setMasterVolume(std.math.inf(f32));
    try testing.expect(drv.getMasterVolume() > 0.49 and drv.getMasterVolume() < 0.51);
}

test "orientation normalize handles huge components without collapse" {
    const drv = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer drv.deinit();
    api_3d.AIL_set_listener_3D_orientation(drv, 1.5e38, 2.0e38, 0.0, 0.0, 1.0, 0.0);
    const dir = drv.getListenerDirection();
    try testing.expect(std.math.isFinite(dir.x) and std.math.isFinite(dir.y) and std.math.isFinite(dir.z));
    try testing.expect(@abs(dir.x - 0.6) < 0.001);
    try testing.expect(@abs(dir.y - 0.8) < 0.001);
}

test "a repeat direct load answers with the loaded module and one free keeps it" {
    // RIB_load_provider_library loads a game-named path. A second load of it
    // must return the module the first loaded, not dlopen a second copy with
    // diverging interface state, and freeing one answer must not unload the
    // module the other still names. The module is copied to its own path so
    // no other test in this process registered its identity.
    try requireMockPlugin();
    var tmp: testing.TmpDir = undefined;
    defer tmp.cleanup();
    var dir_buf: [256]u8 = undefined;
    var copy_buf: [512]u8 = undefined;
    const copied = try mockPluginCopy(&tmp, &dir_buf, &copy_buf);

    const api_rib = @import("api/rib.zig");
    const path_z = try testing.allocator.dupeSentinel(u8, copied.copy_path, 0);
    defer testing.allocator.free(path_z);

    const first = api_rib.RIB_load_provider_library(path_z) orelse return error.DirectLoadRefused;
    const second = api_rib.RIB_load_provider_library(path_z) orelse return error.DirectLoadRefused;
    try testing.expectEqual(first, second);
    try testing.expectEqual(@as(u32, 2), first.file_refs);

    // One free drops one open: the module stays loaded and listed.
    api_rib.RIB_free_provider_library(first);
    try testing.expectEqual(@as(u32, 1), first.file_refs);
    try testing.expect(openmiles.findLoadedProviderByPath(copied.copy_path) != null);
    // That lookup took its own reference; hand it back through the matching
    // free shape so the count below is the two answers' again.
    try testing.expectEqual(@as(u32, 2), first.file_refs);
    api_rib.RIB_free_provider_library(first);
    try testing.expectEqual(@as(u32, 1), first.file_refs);

    // The last free unloads it: a later load of the path loads afresh instead
    // of being answered with the freed module.
    api_rib.RIB_free_provider_library(second);
    try testing.expect(openmiles.findLoadedProviderByPath(copied.copy_path) == null);
}

test "a balanced load and free of a scan-loaded provider keeps the scan copy" {
    // A scan (startup or RIB_load_application_providers) owns its provider
    // for the process: the lists hold it until shutdown regardless of any
    // direct load. A game that then direct-loads the same path and frees
    // its own answer once has balanced its pair, so the scan copy must
    // stay loaded and listed, not unload under the scan that still owns it.
    try requireMockPlugin();
    var tmp: testing.TmpDir = undefined;
    defer tmp.cleanup();
    var dir_buf: [256]u8 = undefined;
    var copy_buf: [512]u8 = undefined;
    const copied = try mockPluginCopy(&tmp, &dir_buf, &copy_buf);

    const api_rib = @import("api/rib.zig");
    const path_z = try testing.allocator.dupeSentinel(u8, copied.copy_path, 0);
    defer testing.allocator.free(path_z);

    // The scan's load and adoption, as loadApplicationProviders does it.
    const scanned = try openmiles.Provider.load(testing.allocator, copied.copy_path);
    try testing.expect(openmiles.adoptPlugin(scanned, null));
    defer {
        // Shutdown's shape: unpublish and free the scan's copy whatever the
        // counts say, so a failed assertion cannot leak it into later tests.
        if (!openmiles.isHandleReleased(.provider, @intFromPtr(scanned))) {
            openmiles.unpublishProvider(scanned);
            scanned.deinit();
        }
    }

    const loaded = api_rib.RIB_load_provider_library(path_z) orelse return error.DirectLoadRefused;
    try testing.expectEqual(scanned, loaded);
    api_rib.RIB_free_provider_library(loaded);
    // The balanced pair is spent; the scan's own reference remains, so the
    // module is still the loaded answer for the path. That lookup takes a
    // reference of its own: still the scan base plus that one.
    const again = openmiles.findLoadedProviderByPath(copied.copy_path) orelse return error.ScanCopyFreed;
    try testing.expectEqual(scanned, again);
    try testing.expectEqual(@as(u32, 2), again.file_refs);
    api_rib.RIB_free_provider_library(again);
    try testing.expectEqual(@as(u32, 1), again.file_refs);
}

test "releasing an image provider twice releases it once" {
    // The untracked-copy case: never published, so the first release reads
    // `image_refs` 0 and unloads, and a repeat must not claim last again.
    const allocator = testing.allocator;
    const p = try openmiles.Provider.init(allocator);
    try testing.expect(p.releaseImage());
    p.deinit();
    try testing.expect(!p.releaseImage());
}

test "freeing a provider handle twice frees it once" {
    // A codebase that reaches its close from two paths frees the same
    // provider twice. The count alone cannot tell a first free of a
    // never-file-opened handle (`file_refs` 0 before it) from a repeat
    // after the last free (`file_refs` 0 after it): the second claim must
    // be refused by address, or the module unloads and frees again. Assert
    // the gate by address (no dereference of `p` after the free: it is
    // freed memory) so dropping the released-set check in
    // `releaseFileProvider` fails here by name, not only via the test
    // allocator's leak/double-free report. A provider whose first free
    // became a no-op also fails: `isHandleReleased` stays false and the
    // allocator reports the leak at scope exit.
    const allocator = testing.allocator;
    const api_rib = @import("api/rib.zig");
    const p = try openmiles.Provider.init(allocator);
    const addr = @intFromPtr(p);
    try testing.expect(!openmiles.isHandleReleased(.provider, addr));
    // `releaseFileProvider` on a never-file-opened handle counts as the
    // last open: true, and it must not claim the release itself (deinit
    // does), so the address is still unclaimed until the free runs.
    try testing.expect(openmiles.releaseFileProvider(p));
    try testing.expect(!openmiles.isHandleReleased(.provider, addr));
    // Restore the count the probe consumed so the real frees below are the
    // ones under test, not the probe's.
    p.file_refs = 1;
    api_rib.RIB_free_provider_handle(p);
    try testing.expect(openmiles.isHandleReleased(.provider, addr));
    // Repeats by either free spelling are refused by address: no second
    // deinit, no double-free. The leak checker backs this if the repeats
    // free again.
    try testing.expect(!openmiles.releaseFileProvider(@ptrFromInt(addr)));
    api_rib.RIB_free_provider_handle(@ptrFromInt(addr));
    api_rib.RIB_free_provider_library(@ptrFromInt(addr));
    try testing.expect(openmiles.isHandleReleased(.provider, addr));
}

test "AIL_filter_property sets, reads before/after, and clamps like the 6.x attribute spelling" {
    const allocator = testing.allocator;
    const driver = try openmiles.DigitalDriver.init(allocator, 44100, 16, 2);
    defer driver.deinit();
    const filter = try OwnedFilter.open(allocator, driver);
    defer filter.close();
    const prov: *anyopaque = @ptrCast(filter.provider);

    // Set Cutoff through the v7+ triplet: before reports the value the
    // set replaces, new applies, after reports what the set left behind,
    // and the 6.x reader sees the same state.
    var newv: f32 = 1000.0;
    var before: f32 = -1;
    var after: f32 = -1;
    const rc = api_v8.AIL_filter_property(prov, @ptrCast(@constCast("Cutoff")), @ptrCast(&before), @ptrCast(&newv), @ptrCast(&after));
    try testing.expectEqual(@as(i32, 0), rc);
    try testing.expectEqual(@as(f32, 22050.0), before);
    try testing.expectEqual(@as(f32, 1000.0), after);
    try testing.expectEqual(@as(f32, 1000.0), filterAttr(filter.handle, "Cutoff"));

    // A null new_value is a pure read: before and after both report the
    // current value and nothing changes.
    before = -1;
    after = -1;
    try testing.expectEqual(@as(i32, 0), api_v8.AIL_filter_property(prov, @ptrCast(@constCast("Cutoff")), @ptrCast(&before), null, @ptrCast(&after)));
    try testing.expectEqual(@as(f32, 1000.0), before);
    try testing.expectEqual(@as(f32, 1000.0), after);

    // An out-of-range request is clamped to the bound the 6.x setter
    // enforces (Nyquist), and after reports the bound, not the request.
    newv = 1.0e9;
    try testing.expectEqual(@as(i32, 0), api_v8.AIL_filter_property(prov, @ptrCast(@constCast("Cutoff")), null, @ptrCast(&newv), @ptrCast(&after)));
    try testing.expectEqual(@as(f32, 22050.0), after);
    try testing.expectEqual(@as(f32, 22050.0), filterAttr(filter.handle, "Cutoff"));

    // An unknown property reports RIB_NOT_FOUND and touches no buffer.
    newv = 500.0;
    before = -1;
    after = -1;
    try testing.expectEqual(@as(i32, 2), api_v8.AIL_filter_property(prov, @ptrCast(@constCast("Resonance")), @ptrCast(&before), @ptrCast(&newv), @ptrCast(&after)));
    try testing.expectEqual(@as(f32, -1.0), before);
    try testing.expectEqual(@as(f32, -1.0), after);
    try testing.expectEqual(@as(f32, 22050.0), filterAttr(filter.handle, "Cutoff"));

    // A provider with no opened filter (and a null handle) likewise miss.
    const other = try openmiles.Provider.init(allocator);
    defer other.deinit();
    try testing.expectEqual(@as(i32, 2), api_v8.AIL_filter_property(@ptrCast(other), @ptrCast(@constCast("Cutoff")), null, null, null));
    try testing.expectEqual(@as(i32, 2), api_v8.AIL_filter_property(null, @ptrCast(@constCast("Cutoff")), null, null, null));
    try testing.expectEqual(@as(i32, 2), api_v8.AIL_filter_property(prov, null, null, null, null));
}

test "AIL_sample_stage_property routes filter stages to the sample's attached filter only" {
    const allocator = testing.allocator;
    const driver = try openmiles.DigitalDriver.init(allocator, 44100, 16, 2);
    defer driver.deinit();
    const filter = try OwnedFilter.open(allocator, driver);
    defer filter.close();
    const s = try openmiles.Sample.init(driver);
    defer s.deinit();
    {
        const wav = try zeroWav16(allocator);
        defer allocator.free(wav);
        try s.loadFromMemory(wav, true);
    }
    // Attach requires an initialized sample on the filter's driver; assert
    // the back-reference landed so a silent refuse fails here, not below.
    api_filter.AIL_set_sample_filter(s, filter.handle, 0);
    try testing.expect(s.attached_filter != null);

    // SP_FILTER_0 (=1) with channel -1 is the AIL_filter_sample_property
    // macro: set Order through it, then read it back through the 6.x
    // sample reader and both triplet slots.
    var newv: f32 = 3.0;
    var before: f32 = -1;
    var after: f32 = -1;
    const rc = api_v8.AIL_sample_stage_property(s, 1, @ptrCast(@constCast("Order")), -1, @ptrCast(&before), @ptrCast(&newv), @ptrCast(&after));
    try testing.expectEqual(@as(i32, 0), rc);
    try testing.expectEqual(@as(f32, 2.0), before);
    try testing.expectEqual(@as(f32, 3.0), after);
    var readback: f32 = 0;
    api_filter.AIL_filter_sample_attribute(s, "Order", @ptrCast(&readback));
    try testing.expectEqual(@as(f32, 3.0), readback);

    // The v7 6-arg spelling (no after slot) sets the same state.
    newv = 2.0;
    try testing.expectEqual(@as(i32, 0), api_v8.AIL_sample_stage_property_v7(s, 8, @ptrCast(@constCast("Order")), -1, null, @ptrCast(&newv)));
    api_filter.AIL_filter_sample_attribute(s, "Order", @ptrCast(&readback));
    try testing.expectEqual(@as(f32, 2.0), readback);

    // Non-filter stages (decoder/SP_MERGE/output) and stages past the
    // table miss with RIB_NOT_FOUND and leave the filter alone.
    newv = 4.0;
    before = -1;
    after = -1;
    try testing.expectEqual(@as(i32, 2), api_v8.AIL_sample_stage_property(s, 0, @ptrCast(@constCast("Order")), -1, @ptrCast(&before), @ptrCast(&newv), @ptrCast(&after)));
    try testing.expectEqual(@as(i32, 2), api_v8.AIL_sample_stage_property(s, 9, @ptrCast(@constCast("Order")), -1, null, @ptrCast(&newv), null));
    try testing.expectEqual(@as(i32, 2), api_v8.AIL_sample_stage_property(s, 10, @ptrCast(@constCast("Order")), -1, null, @ptrCast(&newv), null));
    try testing.expectEqual(@as(f32, -1.0), before);
    try testing.expectEqual(@as(f32, -1.0), after);
    api_filter.AIL_filter_sample_attribute(s, "Order", @ptrCast(&readback));
    try testing.expectEqual(@as(f32, 2.0), readback);

    // A sample with no filter attached misses on every stage.
    const bare = try openmiles.Sample.init(driver);
    defer bare.deinit();
    try testing.expectEqual(@as(i32, 2), api_v8.AIL_sample_stage_property(bare, 1, @ptrCast(@constCast("Cutoff")), -1, null, null, @ptrCast(&after)));
    try testing.expectEqual(@as(i32, 2), api_v8.AIL_sample_stage_property(null, 1, @ptrCast(@constCast("Cutoff")), -1, null, null, null));
}

test "v7 sample stage attributes route filter stages to the attached filter" {
    const allocator = testing.allocator;
    const driver = try openmiles.DigitalDriver.init(allocator, 44100, 16, 2);
    defer driver.deinit();
    const filter = try OwnedFilter.open(allocator, driver);
    defer filter.close();
    const s = try openmiles.Sample.init(driver);
    defer s.deinit();
    {
        const wav = try zeroWav16(allocator);
        defer allocator.free(wav);
        try s.loadFromMemory(wav, true);
    }
    // No filter attached yet: a filter-stage read answers 0 (the 6.x
    // sample reader's no-filter answer), not the sentinel in the slot.
    var order: f32 = -1;
    api_v7.AIL_sample_stage_attribute_v7(s, 1, "Order", @ptrCast(&order));
    try testing.expectEqual(@as(f32, 0.0), order);

    api_filter.AIL_set_sample_filter(s, filter.handle, 0);
    try testing.expect(s.attached_filter != null);

    // Every filter stage (1..8) sets and reads the one attached filter.
    for ([_]i32{ 1, 8 }) |stage| {
        var v: f32 = 3.0;
        api_v7.AIL_set_sample_stage_preference_v7(s, stage, "Order", @ptrCast(&v));
        order = -1;
        api_v7.AIL_sample_stage_attribute_v7(s, stage, "Order", @ptrCast(&order));
        try testing.expectEqual(@as(f32, 3.0), order);
        var readback: f32 = 0;
        api_filter.AIL_filter_sample_attribute(s, "Order", @ptrCast(&readback));
        try testing.expectEqual(@as(f32, 3.0), readback);
    }

    // Non-filter stages (decoder 0, merge 9) leave the filter and the
    // caller's read slot alone.
    var one: f32 = 1.0;
    api_v7.AIL_set_sample_stage_preference_v7(s, 0, "Order", @ptrCast(&one));
    api_v7.AIL_set_sample_stage_preference_v7(s, 9, "Order", @ptrCast(&one));
    order = -1;
    api_v7.AIL_sample_stage_attribute_v7(s, 0, "Order", @ptrCast(&order));
    try testing.expectEqual(@as(f32, -1.0), order);
    order = -1;
    api_v7.AIL_sample_stage_attribute_v7(s, 9, "Order", @ptrCast(&order));
    try testing.expectEqual(@as(f32, -1.0), order);
    order = -1;
    api_v7.AIL_sample_stage_attribute_v7(s, 1, "Order", @ptrCast(&order));
    try testing.expectEqual(@as(f32, 3.0), order);

    // Enumeration walks Cutoff/Order on a filter stage only.
    var next: ?*anyopaque = null;
    var namep: ?[*:0]const u8 = null;
    try testing.expectEqual(@as(i32, 1), api_v7.AIL_enumerate_sample_stage_attributes_v7(s, 1, &next, @ptrCast(&namep)));
    try testing.expectEqualStrings("Cutoff", std.mem.span(namep.?));
    try testing.expectEqual(@as(i32, 1), api_v7.AIL_enumerate_sample_stage_attributes_v7(s, 8, &next, @ptrCast(&namep)));
    try testing.expectEqualStrings("Order", std.mem.span(namep.?));
    try testing.expectEqual(@as(i32, 0), api_v7.AIL_enumerate_sample_stage_attributes_v7(s, 1, &next, @ptrCast(&namep)));
    try testing.expectEqual(@as(?*anyopaque, null), next);
    next = @ptrCast(s);
    try testing.expectEqual(@as(i32, 0), api_v7.AIL_enumerate_sample_stage_attributes_v7(s, 0, &next, @ptrCast(&namep)));
    try testing.expectEqual(@as(?*anyopaque, null), next);
}

test "filter property enumeration fills RIB entries with name, token, and FLOAT subtype" {
    const allocator = testing.allocator;
    const driver = try openmiles.DigitalDriver.init(allocator, 44100, 16, 2);
    defer driver.deinit();
    const filter = try OwnedFilter.open(allocator, driver);
    defer filter.close();
    const prov: *anyopaque = @ptrCast(filter.provider);

    var next: ?*anyopaque = @ptrFromInt(std.math.maxInt(usize)); // MSS_FIRST
    var entry: openmiles.RIB_INTERFACE_ENTRY = undefined;
    try testing.expectEqual(@as(i32, 1), api_v8.AIL_enumerate_filter_properties(prov, &next, &entry));
    try testing.expectEqualStrings("Cutoff", std.mem.span(entry.name));
    try testing.expectEqual(@as(usize, 0), entry.token);
    try testing.expectEqual(@as(u32, 3), entry.subtype); // RIB_FLOAT
    try testing.expectEqual(@as(i32, 1), api_v8.AIL_enumerate_filter_properties(prov, &next, &entry));
    try testing.expectEqualStrings("Order", std.mem.span(entry.name));
    try testing.expectEqual(@as(usize, 1), entry.token);
    try testing.expectEqual(@as(u32, 3), entry.subtype);
    // Exhaustion clears the cursor, like the 6.x walk.
    try testing.expectEqual(@as(i32, 0), api_v8.AIL_enumerate_filter_properties(prov, &next, &entry));
    try testing.expectEqual(@as(?*anyopaque, null), next);

    // The sample enumerator walks the same built-in table.
    next = null; // null also starts the walk
    try testing.expectEqual(@as(i32, 1), api_v8.AIL_enumerate_filter_sample_properties(prov, &next, &entry));
    try testing.expectEqualStrings("Cutoff", std.mem.span(entry.name));

    // A null provider or dest exhausts without touching the cursor slot
    // the other argument would need.
    try testing.expectEqual(@as(i32, 0), api_v8.AIL_enumerate_filter_properties(null, &next, &entry));
}

test "sample stage property enumeration walks the attached filter table on filter stages only" {
    const allocator = testing.allocator;
    const driver = try openmiles.DigitalDriver.init(allocator, 44100, 16, 2);
    defer driver.deinit();
    const filter = try OwnedFilter.open(allocator, driver);
    defer filter.close();
    const s = try openmiles.Sample.init(driver);
    defer s.deinit();
    {
        const wav = try zeroWav16(allocator);
        defer allocator.free(wav);
        try s.loadFromMemory(wav, true);
    }
    // Attach requires an initialized sample on the filter's driver; assert
    // the back-reference landed so a silent refuse fails here, not below.
    api_filter.AIL_set_sample_filter(s, filter.handle, 0);
    try testing.expect(s.attached_filter != null);

    var next: ?*anyopaque = null;
    var entry: openmiles.RIB_INTERFACE_ENTRY = undefined;
    try testing.expectEqual(@as(i32, 1), api_v8.AIL_enumerate_sample_stage_properties(s, 1, &next, &entry));
    try testing.expectEqualStrings("Cutoff", std.mem.span(entry.name));
    try testing.expectEqual(@as(i32, 1), api_v8.AIL_enumerate_sample_stage_properties(s, 1, &next, &entry));
    try testing.expectEqualStrings("Order", std.mem.span(entry.name));
    try testing.expectEqual(@as(i32, 0), api_v8.AIL_enumerate_sample_stage_properties(s, 1, &next, &entry));
    try testing.expectEqual(@as(?*anyopaque, null), next);

    // Decoder/merge/output stages and a filterless sample walk nothing.
    try testing.expectEqual(@as(i32, 0), api_v8.AIL_enumerate_sample_stage_properties(s, 0, &next, &entry));
    try testing.expectEqual(@as(i32, 0), api_v8.AIL_enumerate_sample_stage_properties(s, 9, &next, &entry));
    const bare = try openmiles.Sample.init(driver);
    defer bare.deinit();
    try testing.expectEqual(@as(i32, 0), api_v8.AIL_enumerate_sample_stage_properties(bare, 1, &next, &entry));
}

test "sample stage property enumeration clears the cursor on an empty walk" {
    const allocator = testing.allocator;
    const driver = try openmiles.DigitalDriver.init(allocator, 44100, 16, 2);
    defer driver.deinit();
    const bare = try openmiles.Sample.init(driver);
    defer bare.deinit();
    var next: ?*anyopaque = @ptrFromInt(std.math.maxInt(usize)); // MSS_FIRST
    var entry: openmiles.RIB_INTERFACE_ENTRY = undefined;
    try testing.expectEqual(@as(i32, 0), api_v8.AIL_enumerate_sample_stage_properties(bare, 1, &next, &entry));
    try testing.expectEqual(@as(?*anyopaque, null), next);
    next = @ptrFromInt(std.math.maxInt(usize));
    try testing.expectEqual(@as(i32, 0), api_v8.AIL_enumerate_sample_stage_properties(bare, 0, &next, &entry));
    try testing.expectEqual(@as(?*anyopaque, null), next);
}

test "AIL_file_type PCM tag at non-8/16-bit widths is OTHER_WAV, not PCM_WAV" {
    const api_file2 = @import("api/file.zig");
    // Format tag 1 at 32 bits: not the 8/16-bit PCM the PCM_WAV code names.
    var img = [_]u8{ 'R', 'I', 'F', 'F', 0, 0, 0, 0, 'W', 'A', 'V', 'E', 'f', 'm', 't', ' ', 16, 0, 0, 0, 1, 0, 1, 0, 0x44, 0xAC, 0, 0, 0, 0, 0, 0, 4, 0, 32, 0, 'd', 'a', 't', 'a', 4, 0, 0, 0, 0, 0, 0, 0 };
    img[4] = @truncate(img.len - 8);
    try testing.expectEqual(@as(i32, 3), api_file2.AIL_file_type(&img, img.len));
    // Float tag 3 likewise stays OTHER_WAV (never PCM_WAV).
    img[20] = 3;
    try testing.expectEqual(@as(i32, 3), api_file2.AIL_file_type(&img, img.len));
}

test "AIL_size_processed_digital_audio requires 4 bits for the ADPCM count" {
    // format 0x0011 at 16 bits is not IMA data: count it as 16-bit PCM
    // (1600 bytes -> 800 points -> 1856), not doubled as ADPCM (6656).
    var info: openmiles.AILSOUNDINFO = .{};
    info.format = 0x0011;
    info.bits = 16;
    info.channels = 1;
    info.rate = 8000;
    info.data_len = 1600;
    try testing.expectEqual(@as(i32, 1856), api_digital.AIL_size_processed_digital_audio(8000, 1, 1, &info));
}

test "AIL_mem_printf formats its variadic arguments (not the format verbatim)" {
    const m = api_v8.AIL_mem_create() orelse return error.NoMem;
    defer _ = api_v8.AIL_mem_close(m, null, null);
    const f = api_v8.AIL_mem_printf;
    const n = f(m, "x=%d s=%s f=%.2f", @as(c_int, 42), "hi", @as(f64, 1.5));
    try testing.expectEqual(@as(i32, 16), n);
    _ = api_v8.AIL_mem_seek(m, 0);
    var dst: [64]u8 = undefined;
    const r = api_v8.AIL_mem_read(m, &dst, 32);
    try testing.expectEqual(@as(i32, 16), r);
    try testing.expectEqualSlices(u8, "x=42 s=hi f=1.50", dst[0..16]);
    // No conversion specifiers: the format goes in unchanged. A null
    // stream or format, or an empty result, writes nothing and reports 0.
    try testing.expectEqual(@as(i32, 5), f(m, "plain"));
    try testing.expectEqual(@as(i32, 0), f(null, "x=%d", @as(c_int, 1)));
    try testing.expectEqual(@as(i32, 0), f(m, null));
    try testing.expectEqual(@as(i32, 0), f(m, ""));
    // The 4096-byte ceiling: 4095 formatted bytes fit beside the NUL; 4096
    // are refused whole, not truncated, and the stream does not move.
    try testing.expectEqual(@as(i32, 4095), f(m, "%*s", @as(c_int, 4095), ""));
    const before = api_v8.AIL_mem_pos(m);
    try testing.expectEqual(@as(i32, 0), f(m, "%*s", @as(c_int, 4096), ""));
    try testing.expectEqual(before, api_v8.AIL_mem_pos(m));
}

test "a file that grows under its reader is refused, not decoded truncated" {
    // A whole-file reader sizes its allocation from the stat, then reads.
    // A file still being written grows between the two: trusting the read
    // alone hands the decoder the first stat-many bytes as the whole
    // image with no signal. sameLengthAfterRead re-stats the open handle
    // after the read; the unit proof is in utils/limits.zig. The readLength
    // seam only shortens, so this drives the same refusal family end to
    // end: the shortened read refuses, the full read then succeeds.
    const io = openmiles.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const body = "RIFFxxxxWAVEfmt ";
    const file = try tmp.dir.createFile(io, "grow.wav", .{});
    try file.writeStreamingAll(io, body);
    file.close(io);
    var path_buf: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, ".zig-cache{c}tmp{c}{s}{c}grow.wav", .{ std.fs.path.sep, std.fs.path.sep, &tmp.sub_path, std.fs.path.sep });
    var path_z_buf: [256]u8 = undefined;
    const path_z = try std.fmt.bufPrintSentinel(&path_z_buf, "{s}", .{path}, 0);
    const Short = struct {
        fn readLen(p: []const u8) ?usize {
            return if (std.mem.endsWith(u8, p, "grow.wav")) @as(?usize, 3) else null;
        }
    };
    const fault: openmiles.fs_compat.Fault = .{ .truncate_read = Short.readLen };
    openmiles.fs_compat.fault = &fault;
    defer openmiles.fs_compat.fault = null;
    try testing.expectError(error.ReadFailed, openmiles.readWholeFile(path));
    var dest: [64]u8 = @splat(0xAA);
    try testing.expect(@intFromPtr(api_file.AIL_file_read(path_z.ptr, &dest)) == @intFromPtr(&dest));
    openmiles.fs_compat.fault = null;
    const whole = try openmiles.readWholeFile(path);
    defer openmiles.global_allocator.*.free(whole);
    try testing.expectEqualStrings(body, whole);
}

test "closing a digital driver orphans playing samples until released" {
    // SMP_PLAYINGBUTRELEASED (16): a sample the driver's close stopped
    // mid-play reports playing-but-released, stays queryable, and frees
    // itself on the game's later release, instead of dangling over the
    // freed driver. A stopped sample keeps SMP_STOPPED/SMP_DONE.
    const allocator = testing.allocator;
    const driver = try openmiles.DigitalDriver.init(allocator, 44100, 16, 2);
    const sample = try openmiles.Sample.init(driver);
    const wav = try zeroWav(allocator);
    defer allocator.free(wav);
    try sample.loadFromMemory(wav, true);
    sample.start();
    try testing.expectEqual(openmiles.SampleStatus.playing, sample.status());
    openmiles.closeDigitalDriver(driver);
    try testing.expectEqual(openmiles.SampleStatus.playing_but_released, sample.status());
    try testing.expectEqual(@as(u32, 16), @backingInt(sample.status())); // SMP_PLAYINGBUTRELEASED
    sample.deinit();

    const driver2 = try openmiles.DigitalDriver.init(allocator, 44100, 16, 2);
    const stopped = try openmiles.Sample.init(driver2);
    try stopped.loadFromMemory(wav, true);
    stopped.start();
    stopped.stop();
    openmiles.closeDigitalDriver(driver2);
    try testing.expect(stopped.status() != .playing_but_released);
    stopped.deinit();
}
