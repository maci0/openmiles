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
//! The backing storage is fixed and process-lifetime: the registries
//! allocate only from their own process-stable allocator (see
//! `registry_allocator` below), never a caller's. A per-test
//! (leak-checked) allocator would report the registries' growth as
//! that test's leaks and, once that allocator is gone, leave the maps
//! pointing into freed memory for the next test to dereference. The
//! caller allocator is therefore unused by the registry; it stays in
//! the signatures so callers keep naming the allocator their handle
//! was created with.

const std = @import("std");
const log = @import("logger.zig").log;

const io: std.Io = std.Io.Threaded.global_single_threaded.io();

/// Released handle addresses (samples, 3D samples, filters, timers,
/// inputs), each tagged by kind. A close claims its handle by unlinking
/// its address here under `mutex`, so a repeated close (retried teardown,
/// an SDK path that also runs the game's, two threads) finds the address
/// already gone and stops instead of freeing freed memory again.
/// The comparison is by address value only, never a dereference: the
/// handle being closed is already freed, and its fields are gone. Each set
/// is bounded by its cap; eviction drops the oldest entry, so neither set
/// can grow without bound.
///
/// Both sets are hash maps keyed by (kind, address) with an intrusive FIFO
/// list through the map values, so track, claim, and eviction are O(1):
/// at the 8192 caps the scan-and-shift lists this replaced charged ~4096
/// compares per create/close plus an 8191-entry memmove per eviction, on
/// every sample/filter/stream alloc and release. Node slots recycle
/// through a free list, so steady-state track/claim allocate nothing.
pub const HandleKind = enum { sample, sample_3d, filter, timer, input, redbook, mem_stream, asi_stream, event_construct, provider };
var mutex: std.Io.Mutex = .init;

/// Process-stable allocator for the registries' own growth, as in
/// `soundbank.registry_alloc`: never a caller's (a leak-checked test
/// allocator is freed after its test, and the maps must not point into
/// it). The page allocator serves the hash maps and node arrays for
/// the process life; neither set is ever freed wholesale.
const registry_allocator = std.heap.page_allocator;
const max_tracked_handles: usize = 8192;
const max_released_handles: usize = 8192;

/// (kind, address) packed into one hashable key. Kinds fit in the high
/// word; the address value alone identifies a handle within its kind.
const Key = u128;

fn packKey(kind: HandleKind, addr: usize) Key {
    return (@as(Key, @backingInt(kind)) << 64) | @as(Key, @intCast(addr));
}

const Node = struct {
    key: Key,
    prev: ?u32 = null,
    next: ?u32 = null,
};

/// One bounded (kind, address) set: hash lookup plus FIFO eviction order.
/// Nodes live in one array; `free_head` chains the recyclable slots
/// through their `next` fields, and `head`/`tail` chain the live entries
/// oldest to newest.
const KeySet = struct {
    map: std.AutoHashMapUnmanaged(Key, u32) = .empty,
    nodes: std.ArrayListUnmanaged(Node) = .empty,
    free_head: ?u32 = null,
    head: ?u32 = null,
    tail: ?u32 = null,
    count: usize = 0,

    fn contains(self: *const KeySet, key: Key) bool {
        return self.map.contains(key);
    }

    fn allocNode(self: *KeySet, allocator: std.mem.Allocator, key: Key) ?u32 {
        if (self.free_head) |id| {
            self.free_head = self.nodes.items[id].next;
            self.nodes.items[id] = .{ .key = key };
            return id;
        }
        const id: u32 = @intCast(self.nodes.items.len);
        self.nodes.append(allocator, .{ .key = key }) catch return null;
        return id;
    }

    fn freeNode(self: *KeySet, id: u32) void {
        self.nodes.items[id].prev = null;
        self.nodes.items[id].next = self.free_head;
        self.free_head = id;
    }

    fn unlink(self: *KeySet, id: u32) void {
        const node = &self.nodes.items[id];
        if (node.prev) |prev| {
            self.nodes.items[prev].next = node.next;
        } else {
            self.head = node.next;
        }
        if (node.next) |next| {
            self.nodes.items[next].prev = node.prev;
        } else {
            self.tail = node.prev;
        }
    }

    /// Insert `key` newest. False only when an allocation failed; the set
    /// is unchanged then (the reserved slot is recycled).
    fn insert(self: *KeySet, allocator: std.mem.Allocator, key: Key) bool {
        const id = self.allocNode(allocator, key) orelse return false;
        self.map.put(allocator, key, id) catch {
            self.freeNode(id);
            return false;
        };
        const node = &self.nodes.items[id];
        node.prev = self.tail;
        node.next = null;
        if (self.tail) |tail| {
            self.nodes.items[tail].next = id;
        } else {
            self.head = id;
        }
        self.tail = id;
        self.count += 1;
        return true;
    }

    /// Remove `key`; true when it was present.
    fn remove(self: *KeySet, key: Key) bool {
        const kv = self.map.fetchRemove(key) orelse return false;
        self.unlink(kv.value);
        self.freeNode(kv.value);
        self.count -= 1;
        return true;
    }

    /// Drop the oldest entry. No-op when empty.
    fn evictOldest(self: *KeySet) void {
        const id = self.head orelse return;
        _ = self.remove(self.nodes.items[id].key);
    }
};

var live_handles: KeySet = .{};
var released_handles: KeySet = .{};

/// Record `addr` as a live `kind` handle. Called at creation; failure to
/// record (allocation) only loses repeat-close forgiveness, never the
/// handle.
pub fn trackLiveHandle(allocator: std.mem.Allocator, kind: HandleKind, addr: usize) void {
    _ = allocator;
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    const key = packKey(kind, addr);
    // A freed address is routinely reallocated as the next handle of the
    // same kind. The live entry wins over any released entry for the same
    // address, so drop the stale released record now (and never insert a
    // second live entry for an address already live).
    _ = released_handles.remove(key);
    if (live_handles.contains(key)) return;
    if (live_handles.count >= max_tracked_handles) live_handles.evictOldest();
    if (!live_handles.insert(registry_allocator, key)) {
        log("trackLiveHandle: cannot track this handle; a repeated close will not be forgiven\n", .{});
    }
}

/// Whether `addr`/`kind` has already been claimed as released (its live
/// entry is gone and the address is retained in the released set).
/// Address-only, like `claimHandleRelease`: a caller deciding whether a
/// possibly-freed handle is a repeat must not dereference it first, so
/// this is the gate before any field read. An address never tracked (past
/// the live cap, or never tracked) and still untracked reads false, so
/// such a caller keeps its old path exactly as before.
pub fn isHandleReleased(allocator: std.mem.Allocator, kind: HandleKind, addr: usize) bool {
    _ = allocator;
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    const key = packKey(kind, addr);
    if (live_handles.contains(key)) return false;
    return released_handles.contains(key);
}

pub fn claimHandleRelease(allocator: std.mem.Allocator, kind: HandleKind, addr: usize) bool {
    _ = allocator;
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    const key = packKey(kind, addr);
    // Live wins over released at the same address: the address may have
    // been reallocated as a new live handle (see `trackLiveHandle`).
    const was_live = live_handles.remove(key);
    if (!was_live and released_handles.contains(key)) return false;
    if (released_handles.count >= max_released_handles) released_handles.evictOldest();
    if (!released_handles.insert(registry_allocator, key)) {
        log("claimHandleRelease: cannot record the release; a repeated close will not be forgiven\n", .{});
    }
    return true;
}

const testing = std.testing;

test "track then claim once; a repeat claim is refused until re-tracked" {
    // The global sets grow through the registry's own process-stable
    // allocator, never the caller's, so no test allocator reports them.
    // Addresses are unique to this test. The allocator argument is
    // ignored (see above), so pass the test allocator, never the root hub.
    const alloc = testing.allocator;
    trackLiveHandle(alloc, .sample, 0x5a0001);
    // Duplicate track is a no-op: one claim still succeeds exactly once.
    trackLiveHandle(alloc, .sample, 0x5a0001);
    try testing.expect(claimHandleRelease(alloc, .sample, 0x5a0001));
    try testing.expect(!claimHandleRelease(alloc, .sample, 0x5a0001));
    // The same address under another kind is a different handle.
    try testing.expect(claimHandleRelease(alloc, .filter, 0x5a0001));
    trackLiveHandle(alloc, .sample, 0x5a0001);
    try testing.expect(claimHandleRelease(alloc, .sample, 0x5a0001));
    try testing.expect(!claimHandleRelease(alloc, .sample, 0x5a0001));
}

test "an untracked address claims true once, by absence" {
    const alloc = testing.allocator;
    try testing.expect(claimHandleRelease(alloc, .timer, 0x5a0002));
    try testing.expect(!claimHandleRelease(alloc, .timer, 0x5a0002));
}

test "KeySet removes, re-inserts, and evicts oldest first" {
    const alloc = testing.allocator;
    var set: KeySet = .{};
    defer {
        set.map.deinit(alloc);
        set.nodes.deinit(alloc);
    }
    try testing.expect(set.insert(alloc, 10));
    try testing.expect(set.insert(alloc, 20));
    try testing.expect(set.insert(alloc, 30));
    try testing.expect(set.contains(10) and set.contains(20) and set.contains(30));
    // Middle removal keeps the neighbours' FIFO order.
    try testing.expect(set.remove(20));
    try testing.expect(!set.remove(20));
    try testing.expect(set.contains(10) and set.contains(30));
    // Re-insertion recycles the freed slot and lands newest.
    try testing.expect(set.insert(alloc, 20));
    set.evictOldest();
    try testing.expect(!set.contains(10));
    set.evictOldest();
    try testing.expect(!set.contains(30));
    set.evictOldest();
    try testing.expect(!set.contains(20));
    try testing.expectEqual(@as(usize, 0), set.count);
    set.evictOldest(); // empty: no-op
}

test "KeySet holds at cap with recycled slots" {
    const alloc = testing.allocator;
    var set: KeySet = .{};
    defer {
        set.map.deinit(alloc);
        set.nodes.deinit(alloc);
    }
    var i: usize = 0;
    while (i < max_tracked_handles + 64) : (i += 1) {
        const key: Key = @intCast(0x3000000 + i * 16);
        try testing.expect(set.insert(alloc, key));
        if (set.count > max_tracked_handles) set.evictOldest();
        try testing.expect(set.contains(key));
    }
    try testing.expectEqual(max_tracked_handles, set.count);
    // The oldest inserted keys were evicted; the retained window is intact.
    try testing.expect(!set.contains(@as(Key, @intCast(0x3000000))));
    try testing.expect(set.contains(@as(Key, @intCast(0x3000000 + (max_tracked_handles + 63) * 16))));
}
