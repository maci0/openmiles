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
        return @bitCast(swapBits(&self.bits, @bitCast(v)));
    }

    pub fn fetchSub(self: *AtomicI64, v: i64, order: std.builtin.AtomicOrder) i64 {
        _ = order;
        return @bitCast(subBits(&self.bits, @bitCast(v)));
    }
};

/// `u64` twin of `AtomicI64`, for bit-stored f64 fields.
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
};

fn swapBits(self: *Bits, v: u64) u64 {
    const gen = self.claimWrite();
    const old = self.readHalves();
    self.writeHalves(v);
    self.seq.store(gen + 2, .release);
    return old;
}

fn subBits(self: *Bits, v: u64) u64 {
    const gen = self.claimWrite();
    const old = self.readHalves();
    self.writeHalves(old -% v);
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
