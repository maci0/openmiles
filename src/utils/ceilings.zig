//! Atomic live-handle ceilings shared by the engine and API layers.
//!
//! Leaf module: imports only std, so any layer may use it without a cycle.

const std = @import("std");
const testing = std.testing;

/// Claim one live-handle slot; false when already at `ceiling`. Claim
/// before opening (the open itself is slow and racy), so concurrent
/// creates cannot overshoot; release on every early-out and in
/// `deinit`. One definition for every ceiling site, so the claim
/// ordering and memory ordering cannot drift between copies.
pub fn claimSlot(counter: *std.atomic.Value(usize), ceiling: usize) bool {
    while (true) {
        const cur = counter.load(.acquire);
        if (cur >= ceiling) return false;
        if (counter.cmpxchgWeak(cur, cur + 1, .acq_rel, .acquire) == null) return true;
    }
}

/// Give one claimed slot back. Pairs `claimSlot`; the caller guarantees
/// a claim is held (its own handle is closing, or an open failed past
/// the claim). A release with no claim held is a caller bug, but the
/// counter saturates at 0 instead of wrapping to maxInt, where every
/// later claim would refuse until the counter crawled back down.
pub fn releaseSlot(counter: *std.atomic.Value(usize)) void {
    while (true) {
        const cur = counter.load(.acquire);
        if (cur == 0) return;
        if (counter.cmpxchgWeak(cur, cur - 1, .acq_rel, .acquire) == null) return;
    }
}

test "claimSlot stops at the ceiling and releaseSlot gives the slot back" {
    var live: std.atomic.Value(usize) = .init(0);
    try testing.expect(claimSlot(&live, 2));
    try testing.expect(claimSlot(&live, 2));
    try testing.expect(!claimSlot(&live, 2));
    try testing.expectEqual(@as(usize, 2), live.load(.acquire));
    releaseSlot(&live);
    try testing.expect(claimSlot(&live, 2));
    try testing.expect(!claimSlot(&live, 2));
    releaseSlot(&live);
    releaseSlot(&live);
    try testing.expectEqual(@as(usize, 0), live.load(.acquire));
    // A release with no claim held saturates at 0, not maxInt, so the
    // next claim still succeeds.
    releaseSlot(&live);
    try testing.expectEqual(@as(usize, 0), live.load(.acquire));
    try testing.expect(claimSlot(&live, 2));
}
