//! 64-bit atomics on targets without native 64-bit atomic operations.
//!
//! `std.atomic.Value(i64)`/`(u64)` do not compile for x86-windows, the
//! shipped DLL's target: `@atomicStore`/`@atomicLoad` there reject any type
//! wider than 32 bits ("expected 32-bit integer type or smaller"), so a
//! single 64-bit atomic field breaks the cross build while the native
//! x86_64 build passes. Two 32-bit halves behind a sequence word (a
//! seqlock) give the same load/store/RMW surface on every target: writers
//! claim the word odd, publish both halves, then release it even; readers
//! retry while the word is odd or changed under them, so no load tears.
//! The word wraps at 2^32 writes; parity survives the wrap. RMW callers
//! spin on contention, which the serve/sequence callers tolerate (their
//! critical sections are two stores).

const std = @import("std");

const Bits = struct {
    seq: std.atomic.Value(u32) = .init(0),
    lo: std.atomic.Value(u32) = .init(0),
    hi: std.atomic.Value(u32) = .init(0),

    fn split(v: u64) struct { lo: u32, hi: u32 } {
        return .{ .lo = @truncate(v), .hi = @truncate(v >> 32) };
    }

    fn readHalves(self: *const Bits) u64 {
        return (@as(u64, self.hi.load(.monotonic)) << 32) | @as(u64, self.lo.load(.monotonic));
    }

    fn loadBits(self: *const Bits) u64 {
        while (true) {
            const s = self.seq.load(.acquire);
            if (s % 2 == 1) {
                std.atomic.spinLoopHint();
                continue;
            }
            const v = self.readHalves();
            if (self.seq.load(.acquire) == s) return v;
            std.atomic.spinLoopHint();
        }
    }

    /// Claim the sequence word (even -> odd) for one write; returns the
    /// claimed generation so the release store ends it at `gen + 2`.
    fn claimWrite(self: *Bits) u32 {
        while (true) {
            const s = self.seq.load(.acquire);
            if (s % 2 == 1) {
                std.atomic.spinLoopHint();
                continue;
            }
            if (self.seq.cmpxchgWeak(s, s + 1, .acq_rel, .acquire) == null) return s;
            std.atomic.spinLoopHint();
        }
    }

    fn writeHalves(self: *Bits, v: u64) void {
        const h = split(v);
        self.lo.store(h.lo, .monotonic);
        self.hi.store(h.hi, .monotonic);
    }

    fn storeBits(self: *Bits, v: u64) void {
        const gen = self.claimWrite();
        self.writeHalves(v);
        self.seq.store(gen + 2, .release);
    }
};

/// A 64-bit atomic with the `std.atomic.Value` call shape its callers use.
/// The order argument is accepted for spelling compatibility and ignored:
/// loads are acquire, stores and RMWs release/acquire by construction.
pub const AtomicI64 = struct {
    bits: Bits = .{},

    pub fn load(self: *const AtomicI64, order: std.builtin.AtomicOrder) i64 {
        _ = order;
        return @bitCast(self.bits.loadBits());
    }

    pub fn store(self: *AtomicI64, v: i64, order: std.builtin.AtomicOrder) void {
        _ = order;
        self.bits.storeBits(@bitCast(v));
    }

    pub fn swap(self: *AtomicI64, v: i64, order: std.builtin.AtomicOrder) i64 {
        _ = order;
        return @bitCast(updateBits(&self.bits, .swap, @bitCast(v)));
    }

    pub fn fetchSub(self: *AtomicI64, v: i64, order: std.builtin.AtomicOrder) i64 {
        _ = order;
        return @bitCast(updateBits(&self.bits, .sub, @bitCast(v)));
    }
};

/// Exactly-once capture over the same seqlock halves: the first
/// `capture(v)` publishes `v` and wins; later captures and `read()`
/// return the winner's value. `read()` is null until captured, so a
/// zero value stays distinguishable from "no value yet". Distinct
/// from the plain atomics above: it needs the never-captured state
/// aligned atomics have no spelling for.
pub const CapturedOnceI64 = struct {
    /// Even: stable. Odd: a writer owns the halves. 0 also means
    /// never captured, so the first claim is a CAS on seq 0 -> 1.
    seq: std.atomic.Value(u32) = .init(0),
    lo: std.atomic.Value(u32) = .init(0),
    hi: std.atomic.Value(u32) = .init(0),

    fn readUnchecked(self: *const CapturedOnceI64) i64 {
        return @bitCast((@as(u64, self.hi.load(.monotonic)) << 32) | @as(u64, self.lo.load(.monotonic)));
    }

    fn writeUnchecked(self: *CapturedOnceI64, v: i64) void {
        const bits: u64 = @bitCast(v);
        self.lo.store(@truncate(bits), .monotonic);
        self.hi.store(@truncate(bits >> 32), .monotonic);
    }

    /// The captured value, or null if nothing was ever captured. A null
    /// reader may race others into capture; capture resolves that race.
    /// Reads the state word as seq: 0 means never captured; a capture
    /// in flight (odd) spins until it publishes.
    pub fn read(self: *const CapturedOnceI64) ?i64 {
        while (true) {
            const s0 = self.seq.load(.acquire);
            if (s0 == 0) return null;
            if (s0 % 2 == 1) {
                std.atomic.spinLoopHint();
                continue;
            }
            const v = self.readUnchecked();
            if (self.seq.load(.acquire) == s0) return v;
        }
    }

    /// Capture `v` unless already captured; return the value in force, so a
    /// race loser uses the winner's origin.
    pub fn capture(self: *CapturedOnceI64, v: i64) i64 {
        // Claim an empty cell by seq 0 -> 1; only the winner writes.
        if (self.seq.cmpxchgStrong(0, 1, .acquire, .monotonic) == null) {
            self.writeUnchecked(v);
            self.seq.store(2, .release);
            return v;
        }
        return self.read() orelse v;
    }
};

test "CapturedOnceI64 captures once and keeps all 64 bits" {
    var c: CapturedOnceI64 = .{};
    try std.testing.expectEqual(@as(?i64, null), c.read());

    const wide: i64 = @bitCast(@as(u64, 0x1234_5678_9abc_def0));
    try std.testing.expectEqual(wide, c.capture(wide));
    try std.testing.expectEqual(wide, c.read());
    // A later proposal gets the first origin back, so racers share a base.
    try std.testing.expectEqual(wide, c.capture(1));

    // Halves differing in sign: what a 32-bit-wide store would flatten.
    var neg: CapturedOnceI64 = .{};
    try std.testing.expectEqual(@as(i64, -2), neg.capture(-2));
    try std.testing.expectEqual(@as(i64, -2), neg.read());
}

/// `u64` twin of `AtomicI64`, for bit-stored f64 fields and packed keys.
pub const AtomicU64 = struct {
    bits: Bits = .{},

    pub fn load(self: *const AtomicU64, order: std.builtin.AtomicOrder) u64 {
        _ = order;
        return self.bits.loadBits();
    }

    pub fn store(self: *AtomicU64, v: u64, order: std.builtin.AtomicOrder) void {
        _ = order;
        self.bits.storeBits(v);
    }

    pub fn cmpxchgWeak(self: *AtomicU64, expected: u64, new_value: u64, success_order: std.builtin.AtomicOrder, failure_order: std.builtin.AtomicOrder) ?u64 {
        _ = success_order;
        _ = failure_order;
        // Weak CAS as a load + conditional store under the same seq lock
        // updateBits takes: a concurrent writer bumps the generation, so
        // the expected check inside the lock never stores over a value
        // that changed after the load. Spurious failure (null return
        // shape is success-with-actual) is not offered: callers loop on
        // a non-null return, so returning the observed value here lets
        // them retry.
        const gen = self.bits.claimWrite();
        const old = self.bits.readHalves();
        if (old != expected) {
            self.bits.seq.store(gen + 2, .release);
            return old;
        }
        self.bits.writeHalves(new_value);
        self.bits.seq.store(gen + 2, .release);
        return null;
    }

    /// True when this call claimed the value (the key was absent); false
    /// when it already held `v`. Spins under contention like `store`.
    pub fn claim(self: *AtomicU64, v: u64) bool {
        const gen = self.bits.claimWrite();
        const old = self.bits.readHalves();
        if (old == v) {
            self.bits.seq.store(gen + 2, .release);
            return false;
        }
        self.bits.writeHalves(v);
        self.bits.seq.store(gen + 2, .release);
        return true;
    }
};

fn updateBits(self: *Bits, op: enum { swap, sub }, v: u64) u64 {
    const gen = self.claimWrite();
    const old = self.readHalves();
    self.writeHalves(if (op == .swap) v else old -% v);
    self.seq.store(gen + 2, .release);
    return old;
}

test "split halves round-trip and RMW" {
    var a: AtomicI64 = .{};
    a.store(-1, .release);
    try std.testing.expectEqual(@as(i64, -1), a.load(.acquire));
    try std.testing.expectEqual(@as(i64, -1), a.swap(5, .acq_rel));
    try std.testing.expectEqual(@as(i64, 5), a.fetchSub(7, .acq_rel));
    try std.testing.expectEqual(@as(i64, -2), a.load(.acquire));

    var b: AtomicU64 = .{};
    b.store(0xFFFF_FFFF_0000_0001, .release);
    try std.testing.expectEqual(@as(u64, 0xFFFF_FFFF_0000_0001), b.load(.acquire));
}

test "AtomicU64 load/store round-trip and cmpxchgWeak failure arm" {
    // A store that never lands, or a compare-exchange that always
    // reports success, reads back a stale value: MIDI times and the
    // volume fade key ride on these, so pin the round-trip and the
    // wrong-expected arm (reports the actual value, stores nothing)
    // alongside the success arm (stores, reports null).
    var v: AtomicU64 = .{};
    try std.testing.expectEqual(@as(u64, 0), v.load(.acquire));
    v.store(0xDEAD_BEEF_CAFE_F00D, .release);
    try std.testing.expectEqual(@as(u64, 0xDEAD_BEEF_CAFE_F00D), v.load(.acquire));
    try std.testing.expectEqual(@as(?u64, 0xDEAD_BEEF_CAFE_F00D), v.cmpxchgWeak(0, 42, .acq_rel, .acquire));
    try std.testing.expectEqual(@as(u64, 0xDEAD_BEEF_CAFE_F00D), v.load(.acquire));
    try std.testing.expectEqual(@as(?u64, null), v.cmpxchgWeak(0xDEAD_BEEF_CAFE_F00D, 42, .acq_rel, .acquire));
    try std.testing.expectEqual(@as(u64, 42), v.load(.acquire));
    // claim: first caller wins the key, second sees it already held.
    try std.testing.expect(v.claim(99));
    try std.testing.expect(!v.claim(99));
    try std.testing.expectEqual(@as(u64, 99), v.load(.acquire));
}
