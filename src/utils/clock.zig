//! The library clock: the only monotonic time source.
//!
//! Leaf module: imports only std and the logger leaf, so engine files reach
//! the clock (redbook.zig, timer.zig, miles_events.zig) without importing
//! root.zig, the stateful hub that imports them back. Same pattern as
//! limits.zig and speaker.zig. `root.zig` re-exports `Clock`, `clock`,
//! `nowNs`, `sleep` and the elapsed counters (`getMsCount` and friends)
//! from here under their public names, so `openmiles.clock` and
//! `openmiles.getMsCount64` keep their spelling for api/ and the tests;
//! the virtual-clock installs that re-base the counters stay here beside
//! the startup-time base they move.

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

// --- Startup time (elapsed counters) ---

var startup_ns_lo: std.atomic.Value(u32) = .init(0);
var startup_ns_hi: std.atomic.Value(u32) = .init(0);
var startup_ns_seqlock: std.atomic.Value(u32) = .init(0);
var startup_ns_mutex: std.Io.Mutex = .init;
// Atomic: ensureStartupTime's lock-free fast path reads it on every per-frame
// poll, and a plain bool read racing the writers below is a data race. Bool
// does not fit the 32-bit seqlock pair above, so it stays a separate u32.
var startup_ns_ready: std.atomic.Value(bool) = .init(false);

fn loadStartupNs() i64 {
    while (true) {
        const seq1 = startup_ns_seqlock.load(.acquire);
        if (seq1 & 1 != 0) continue;
        const lo = startup_ns_lo.load(.acquire);
        const hi = startup_ns_hi.load(.acquire);
        if (startup_ns_seqlock.load(.acquire) == seq1) {
            const bits: u64 = (@as(u64, hi) << 32) | lo;
            return @bitCast(bits);
        }
    }
}

fn storeStartupNs(value: i64) void {
    _ = startup_ns_seqlock.fetchAdd(1, .acq_rel);
    const bits: u64 = @bitCast(value);
    startup_ns_lo.store(@truncate(bits), .release);
    startup_ns_hi.store(@truncate(bits >> 32), .release);
    _ = startup_ns_seqlock.fetchAdd(1, .release);
}

pub fn ensureStartupTime() void {
    if (startup_ns_ready.load(.acquire)) return;
    startup_ns_mutex.lockUncancelable(io);
    defer startup_ns_mutex.unlock(io);
    if (!startup_ns_ready.load(.acquire)) {
        storeStartupNs(nowNs());
        startup_ns_ready.store(true, .release);
    }
}

/// Install a virtual clock and re-base the elapsed counters on it, so
/// AIL_ms_count and friends read from the simulated epoch, not the process
/// start time.
pub fn useVirtualClock(start_ns: i64) void {
    // Tests and simulation only: the library starts on the real clock and
    // production never calls this. Install before starting a timer, whose
    // thread loop would otherwise spin on a deadline no wall time reaches.
    clock.virtual_mutex.lockUncancelable(io);
    clock.virtual_ns = start_ns;
    clock.virtual_mutex.unlock(io);
    clock.virtual_enabled.store(true, .release);
    startup_ns_mutex.lockUncancelable(io);
    defer startup_ns_mutex.unlock(io);
    storeStartupNs(nowNs());
    startup_ns_ready.store(true, .release);
}

/// Restore the platform clock and drop the elapsed-counter base, so the next
/// count starts from the new clock.
pub fn useRealClock() void {
    // Virtual time is kept, so a test can still read where it left off.
    clock.virtual_enabled.store(false, .release);
    startup_ns_mutex.lockUncancelable(io);
    defer startup_ns_mutex.unlock(io);
    storeStartupNs(0);
    startup_ns_ready.store(false, .release);
}

fn elapsedNs() u64 {
    ensureStartupTime();
    // Seqlock, not a mutex: getMsCount/getUsCount are per-frame polls, and a
    // mutex would cost every call and serialize concurrent pollers. The base
    // changes only on clock install/restore, so a torn pair is retried.
    const base = loadStartupNs();
    // i128: a virtual clock rebased (or a real now just before an install)
    // can put base and now on opposite ends of i64, where the subtraction
    // overflows; clamped below to 0 elapsed in that case.
    const elapsed: i128 = @as(i128, nowNs()) - @as(i128, base);
    return @intCast(@max(@as(i128, 0), elapsed));
}

pub fn getMsCount() u32 {
    return @truncate(elapsedNs() / std.time.ns_per_ms);
}

pub fn getUsCount() u32 {
    return @truncate(elapsedNs() / std.time.ns_per_us);
}

/// 64-bit millisecond/microsecond counters since startup (MSS v9 AIL_*_count64).
pub fn getMsCount64() u64 {
    return elapsedNs() / std.time.ns_per_ms;
}
pub fn getUsCount64() u64 {
    return elapsedNs() / std.time.ns_per_us;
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
