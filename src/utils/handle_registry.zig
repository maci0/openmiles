//! Live/released handle-address registries for repeat-close forgiveness.
//!
//! Leaf module: imports only std, plus the allocator the caller passes
//! in, so engine files that must not import the root hub (input.zig,
//! redbook.zig) reach the claim without a back edge. Same leaf pattern as
//! clock.zig and ma_result.zig. `root.zig` re-exports
//! `HandleKind`, `trackLiveHandle` and `claimHandleRelease` under their
//! public names, bound to `global_allocator`; the registry state itself
//! lives here, so every caller names the one registry.
//!
//! The backing storage is fixed and process-lifetime: no entry is ever
//! allocated from a caller's allocator. A per-test (leak-checked)
//! allocator would report the registries' growth as that test's leaks
//! and, once that allocator is gone, leave the lists pointing into freed
//! memory for the next test to dereference. The caller allocator is
//! therefore unused; it stays in the signatures so callers keep naming
//! the allocator their handle was created with.

const std = @import("std");

const io: std.Io = std.Io.Threaded.global_single_threaded.io();

const Entry = struct { kind: HandleKind, addr: usize };

/// Released handle addresses (samples, 3D samples, filters, timers,
/// inputs), each tagged by kind, newest last. A close claims its handle by
/// unlinking its address here under `mutex`, so a repeated close (retried
/// teardown, an SDK path that also runs the game's, two threads) finds the
/// address already gone and stops instead of freeing freed memory again.
/// The comparison is by address value only, never a dereference: the
/// handle being closed is already freed, and its fields are gone. The
/// registry is bounded by the live-handle ceilings plus the retained
/// window; no entry is ever allocated per release beyond evicting the
/// oldest, so it cannot grow without bound.
pub const HandleKind = enum { sample, sample_3d, filter, timer, input, redbook, mem_stream, asi_stream, event_construct, provider };
const max_tracked_handles: usize = 8192;
var live_storage: [max_tracked_handles]Entry = undefined;
var live_count: usize = 0;
var mutex: std.Io.Mutex = .init;

/// Released handle addresses that were live once, retained so a repeat
/// close of an already-freed handle is recognized (and ignored) instead
/// of freeing it again. Newest last, bounded like the live registry.
const max_released_handles: usize = 8192;
var released_storage: [max_released_handles]Entry = undefined;
var released_count: usize = 0;

/// Record `addr` as a live `kind` handle. Called at creation; failure to
/// record (allocation) only loses repeat-close forgiveness, never the
/// handle.
pub fn trackLiveHandle(allocator: std.mem.Allocator, kind: HandleKind, addr: usize) void {
    _ = allocator;
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    // A freed address is routinely reallocated as the next handle of the
    // same kind. The live entry wins over any released entry for the same
    // address, so drop the stale released record now (and never append a
    // second live entry for an address already live).
    var w: usize = 0;
    while (w < released_count) : (w += 1) {
        const entry = released_storage[w];
        if (entry.kind == kind and entry.addr == addr) {
            // Shift the tail down over the stale record.
            var r: usize = w + 1;
            while (r < released_count) : (r += 1) {
                released_storage[r - 1] = released_storage[r];
            }
            released_count -= 1;
            break;
        }
    }
    for (live_storage[0..live_count]) |entry| {
        if (entry.kind == kind and entry.addr == addr) return;
    }
    if (live_count >= max_tracked_handles) {
        // Evict the oldest live record; its repeat close is no longer
        // forgiven, as under the former grow-on-demand list.
        std.mem.copyForwards(Entry, live_storage[0 .. max_tracked_handles - 1], live_storage[1..max_tracked_handles]);
        live_count = max_tracked_handles - 1;
    }
    live_storage[live_count] = .{ .kind = kind, .addr = addr };
    live_count += 1;
}

/// Claim one release of `addr`/`kind`: true the first time (the live entry
/// is removed and the address retained as released), false on every repeat
/// (live entry gone, released entry present). Address-only: `addr` may
/// name freed memory and is never dereferenced. A handle that was never
/// tracked (past the live cap) claims true once, by absence.
pub fn claimHandleRelease(allocator: std.mem.Allocator, kind: HandleKind, addr: usize) bool {
    _ = allocator;
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    // Live wins over released at the same address: the address may have
    // been reallocated as a new live handle (see `trackLiveHandle`).
    var was_live = false;
    for (live_storage[0..live_count], 0..) |entry, i| {
        if (entry.kind == kind and entry.addr == addr) {
            live_storage[i] = live_storage[live_count - 1];
            live_count -= 1;
            was_live = true;
            break;
        }
    }
    if (!was_live) {
        for (released_storage[0..released_count]) |entry| {
            if (entry.kind == kind and entry.addr == addr) return false;
        }
    }
    if (released_count >= max_released_handles) {
        std.mem.copyForwards(Entry, released_storage[0 .. max_released_handles - 1], released_storage[1..max_released_handles]);
        released_count = max_released_handles - 1;
    }
    released_storage[released_count] = .{ .kind = kind, .addr = addr };
    released_count += 1;
    return true;
}
