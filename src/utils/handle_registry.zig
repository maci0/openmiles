//! Live/released handle-address registries for repeat-close forgiveness.
//!
//! Leaf module: imports only std and the logger leaf, plus the allocator
//! the caller passes in, so engine files that must not import the root hub
//! (input.zig, redbook.zig) reach the claim without a back edge. Same leaf
//! pattern as clock.zig and ma_result.zig. `root.zig` re-exports
//! `HandleKind`, `trackLiveHandle` and `claimHandleRelease` under their
//! public names, bound to `global_allocator`; the registry state itself
//! lives here, so every caller names the one registry.

const std = @import("std");
const log = @import("logger.zig").log;

const io: std.Io = std.Io.Threaded.global_single_threaded.io();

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
var handle_registry: std.ArrayListUnmanaged(struct { kind: HandleKind, addr: usize }) = .empty;
var mutex: std.Io.Mutex = .init;
const max_tracked_handles: usize = 8192;

/// Released handle addresses that were live once, retained so a repeat
/// close of an already-freed handle is recognized (and ignored) instead
/// of freeing it again. Newest last, bounded like the live registry.
var released_handle_ring: std.ArrayListUnmanaged(struct { kind: HandleKind, addr: usize }) = .empty;
const max_released_handles: usize = 8192;

/// Record `addr` as a live `kind` handle. Called at creation; failure to
/// record (allocation) only loses repeat-close forgiveness, never the
/// handle.
pub fn trackLiveHandle(allocator: std.mem.Allocator, kind: HandleKind, addr: usize) void {
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    // A freed address is routinely reallocated as the next handle of the
    // same kind. The live entry wins over any released entry for the same
    // address, so drop the stale released record now (and never append a
    // second live entry for an address already live).
    var w: usize = 0;
    for (released_handle_ring.items) |entry| {
        if (entry.kind == kind and entry.addr == addr) continue;
        released_handle_ring.items[w] = entry;
        w += 1;
    }
    released_handle_ring.items.len = w;
    for (handle_registry.items) |entry| {
        if (entry.kind == kind and entry.addr == addr) return;
    }
    if (handle_registry.items.len >= max_tracked_handles) {
        _ = handle_registry.orderedRemove(0);
    }
    handle_registry.append(allocator, .{ .kind = kind, .addr = addr }) catch {
        log("trackLiveHandle: cannot track this handle; a repeated close will not be forgiven\n", .{});
    };
}

/// Claim one release of `addr`/`kind`: true the first time (the live entry
/// is removed and the address retained as released), false on every repeat
/// (live entry gone, released entry present). Address-only: `addr` may
/// name freed memory and is never dereferenced. A handle that was never
/// tracked (past the live cap) claims true once, by absence.
pub fn claimHandleRelease(allocator: std.mem.Allocator, kind: HandleKind, addr: usize) bool {
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    // Live wins over released at the same address: the address may have
    // been reallocated as a new live handle (see `trackLiveHandle`).
    var was_live = false;
    for (handle_registry.items, 0..) |entry, i| {
        if (entry.kind == kind and entry.addr == addr) {
            _ = handle_registry.swapRemove(i);
            was_live = true;
            break;
        }
    }
    if (!was_live) {
        for (released_handle_ring.items) |entry| {
            if (entry.kind == kind and entry.addr == addr) return false;
        }
    }
    if (released_handle_ring.items.len >= max_released_handles) {
        _ = released_handle_ring.orderedRemove(0);
    }
    released_handle_ring.append(allocator, .{ .kind = kind, .addr = addr }) catch {
        log("claimHandleRelease: cannot record the release; a repeated close will not be forgiven\n", .{});
    };
    return true;
}
