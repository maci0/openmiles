//! Atomic live-handle ceilings shared by the engine and API layers.
//!
//! Leaf module: imports only std, so any layer may use it without a cycle.

const std = @import("std");

/// Claim one live-handle slot; false when already at `ceiling`. Takes the
/// slot before allocating, so concurrent creates cannot overshoot.
pub fn claimSlot(counter: *std.atomic.Value(usize), ceiling: usize) bool {
    while (true) {
        const cur = counter.load(.acquire);
        if (cur >= ceiling) return false;
        if (counter.cmpxchgWeak(cur, cur + 1, .acq_rel, .acquire) == null) return true;
    }
}

pub fn releaseSlot(counter: *std.atomic.Value(usize)) void {
    _ = counter.fetchSub(1, .acq_rel);
}
