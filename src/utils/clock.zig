//! The library clock: the only monotonic time source.
//!
//! Leaf module: imports only std and the logger leaf, so engine files reach
//! the clock (redbook.zig, timer.zig) without importing root.zig, the
//! stateful hub that imports them back. Same pattern as limits.zig and
//! speaker.zig. `root.zig` re-exports `Clock`, `clock`, `nowNs` and `sleep`
//! from here under their public names (`openmiles.clock` keeps its spelling
//! for api/ and the tests); the elapsed counters and the startup-time base
//! stay in root.zig beside the installs that re-base them.

const std = @import("std");
const log = @import("logger.zig").log;

const io: std.Io = std.Io.Threaded.global_single_threaded.io();

/// The library's only monotonic time source: every deadline, period, and
/// elapsed-counter read goes through it, so a test or simulation can install a
/// virtual clock and replay a run from the same step sequence.
pub const Clock = struct {
    // A mutex, not an atomic: the 32-bit target has no 64-bit atomics, and
    // virtual time is only read while a virtual clock is installed.
    virtual_ns: i64 = 0,
    virtual_mutex: std.Io.Mutex = .init,
    virtual_enabled: std.atomic.Value(bool) = .init(false),

    pub fn isVirtual(self: *const Clock) bool {
        return self.virtual_enabled.load(.acquire);
    }

    /// Move virtual time forward by `ns`, saturating at maxInt. Never moves
    /// it backwards: a negative step would push `nowNs` below the epoch, where
    /// every elapsed counter clamps to 0 and a rewound run reads as a stalled one.
    pub fn advance(self: *Clock, ns: i64) void {
        self.virtual_mutex.lockUncancelable(io);
        // Saturating: a step past maxInt pins at maxInt (the test
        // "virtual clock advance saturates at the top of the range" and
        // elapsed readers assume it) instead of overflowing in Debug or
        // wrapping negative in Release.
        const step: i64 = @max(@as(i64, 0), ns);
        const sum = @addWithOverflow(self.virtual_ns, step);
        self.virtual_ns = if (sum[1] != 0) std.math.maxInt(i64) else sum[0];
        self.virtual_mutex.unlock(io);
    }

    pub fn nowNs(self: *Clock) i64 {
        if (self.isVirtual()) {
            self.virtual_mutex.lockUncancelable(io);
            defer self.virtual_mutex.unlock(io);
            return self.virtual_ns;
        }
        return @intCast(std.Io.Timestamp.now(io, .awake).nanoseconds);
    }

    /// Wait `dur`. A virtual clock advances instead of blocking, so a simulated
    /// run costs no wall time and durations are exact, not "at least".
    pub fn sleep(self: *Clock, dur: std.Io.Duration) void {
        if (self.isVirtual()) {
            // Clamp to advance's i64 step range: a duration past maxInt(i64)
            // ns would overflow the cast before advance could saturate it.
            const step: i128 = std.math.clamp(dur.nanoseconds, 0, std.math.maxInt(i64));
            self.advance(@intCast(step));
            return;
        }
        // A refused sleep returns at once, so a looping caller (the timer run
        // loop in production) spins a core; the only fallback would be a busy
        // loop, the very failure reported. Logged once: per-iteration logging
        // would drown the thread that must keep making progress.
        io.sleep(dur, .awake) catch |err| {
            // Atomic exchange: two threads refused a sleep at once must not
            // both report (the check-then-set races a plain bool).
            if (!sleep_reported.swap(true, .acq_rel)) {
                log("Clock.sleep: the platform refused a {d} ns wait ({any}); the caller is spinning until it can wait again\n", .{ dur.nanoseconds, err });
            }
        };
    }

    /// Set once the first refused platform sleep is reported.
    var sleep_reported: std.atomic.Value(bool) = .init(false);
};

/// The one clock instance every layer reads. `root.clock` aliases it.
pub var clock: Clock = .{};

/// Nanoseconds on the library clock (virtual if a test or simulation
/// installed one).
pub fn nowNs() i64 {
    return clock.nowNs();
}

/// Wait `dur` on the library clock; see `Clock.sleep`.
pub fn sleep(dur: std.Io.Duration) void {
    clock.sleep(dur);
}

const testing = std.testing;

test "virtual clock advance saturates, ignores negative steps, sleep advances exactly" {
    // Pins only the leaf arithmetic elapsed readers assume: monotonic,
    // saturating, exact sleep. Seed-replay simulation is dst-review's.
    var c: Clock = .{};
    try testing.expect(!c.isVirtual());
    c.virtual_enabled.store(true, .release);
    defer c.virtual_enabled.store(false, .release);
    try testing.expectEqual(@as(i64, 0), c.nowNs());
    c.advance(100);
    c.advance(-50); // a negative step must not rewind below the epoch
    try testing.expectEqual(@as(i64, 100), c.nowNs());
    c.sleep(.fromNanoseconds(23));
    try testing.expectEqual(@as(i64, 123), c.nowNs());
    c.advance(std.math.maxInt(i64));
    try testing.expectEqual(std.math.maxInt(i64), c.nowNs());
    c.advance(1);
    try testing.expectEqual(std.math.maxInt(i64), c.nowNs());
}

test "virtual sleep of a duration past the i64 range saturates instead of overflowing the cast" {
    var c: Clock = .{};
    c.virtual_enabled.store(true, .release);
    defer c.virtual_enabled.store(false, .release);
    // A duration above maxInt(i64) ns used to panic in the i128 -> i64 cast
    // (debug) or wrap negative (release); it now pins at maxInt, like advance.
    c.sleep(.fromNanoseconds(@as(i128, std.math.maxInt(i64)) + 1));
    try testing.expectEqual(std.math.maxInt(i64), c.nowNs());
}
