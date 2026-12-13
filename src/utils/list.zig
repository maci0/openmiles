//! List edits shared by the engine's handle registries. The atomic
//! slot claim/release lives in ceilings.zig, the one definition every
//! ceiling site shares.
//!
//! Leaf module: touches no engine state, so any layer may use it.

const std = @import("std");
const testing = std.testing;

/// Drop the first entry equal to `item`, if any. Callers' registries hold
/// distinct handles, so the first match is the only one; a miss is the normal
/// outcome of a double unregister.
pub fn removeFirst(list: anytype, item: anytype) void {
    for (list.items, 0..) |entry, i| {
        if (entry == item) {
            _ = list.swapRemove(i);
            return;
        }
    }
}

/// Index of the first entry equal to `item`, if any. Lets a caller do its
/// own removal with the index it already found instead of scanning the
/// list a second time to unlink the same entry.
pub fn indexOfFirst(list: anytype, item: anytype) ?usize {
    for (list.items, 0..) |entry, i| {
        if (entry == item) return i;
    }
    return null;
}

/// Unlink the entry at `index`, passing `fixup` the entry swapRemove moved
/// into the hole so the caller can re-index it.
///
/// For registries that store an index per entry (the driver's sample lists): a
/// linear search per free cost O(n^2) for games that allocate and release
/// handles in a loop. `fixup` runs only when another entry moved (the removed
/// one was not last), never for an out-of-range index.
pub fn removeAt(list: anytype, index: usize, fixup: anytype) void {
    if (!(index < list.items.len)) return;
    const moved: ?@TypeOf(list.items[0]) = if (index + 1 < list.items.len) list.items[list.items.len - 1] else null;
    _ = list.swapRemove(index);
    if (moved) |m| fixup(m, index);
}

test "removeFirst drops only the first match and leaves a miss unchanged" {
    var list: std.ArrayListUnmanaged(u32) = .empty;
    defer list.deinit(testing.allocator);
    try list.appendSlice(testing.allocator, &.{ 10, 20, 20, 30 });
    removeFirst(&list, 20);
    // swapRemove moves the last element into the hole: one 20 remains.
    try testing.expectEqualSlices(u32, &.{ 10, 30, 20 }, list.items);
    removeFirst(&list, 99);
    try testing.expectEqualSlices(u32, &.{ 10, 30, 20 }, list.items);
    removeFirst(&list, 10);
    removeFirst(&list, 30);
    removeFirst(&list, 20);
    try testing.expectEqual(@as(usize, 0), list.items.len);
    removeFirst(&list, 10); // empty: no-op, no panic
    try testing.expectEqual(@as(usize, 0), list.items.len);
}

test "indexOfFirst returns the first match index or null" {
    var list: std.ArrayListUnmanaged(u32) = .empty;
    defer list.deinit(testing.allocator);
    try testing.expectEqual(@as(?usize, null), indexOfFirst(&list, 20));
    try list.appendSlice(testing.allocator, &.{ 10, 20, 20, 30 });
    try testing.expectEqual(@as(?usize, 1), indexOfFirst(&list, 20));
    try testing.expectEqual(@as(?usize, 3), indexOfFirst(&list, 30));
    try testing.expectEqual(@as(?usize, null), indexOfFirst(&list, 99));
}

test "removeAt fixup fires only when another entry moved into the hole" {
    const Fixup = struct {
        var moved: ?u32 = null;
        var calls: u32 = 0;
        var at: usize = 999;
        fn apply(item: u32, index: usize) void {
            moved = item;
            calls += 1;
            at = index;
        }
        fn reset() void {
            moved = null;
            calls = 0;
            at = 999;
        }
    };
    var list: std.ArrayListUnmanaged(u32) = .empty;
    defer list.deinit(testing.allocator);
    try list.appendSlice(testing.allocator, &.{ 1, 2, 3, 4 });

    // Middle removal: last entry (4) moves into index 1 and fixup re-indexes it.
    Fixup.reset();
    removeAt(&list, 1, Fixup.apply);
    try testing.expectEqualSlices(u32, &.{ 1, 4, 3 }, list.items);
    try testing.expectEqual(@as(?u32, 4), Fixup.moved);
    try testing.expectEqual(@as(u32, 1), Fixup.calls);
    try testing.expectEqual(@as(usize, 1), Fixup.at);

    // Last-element removal: nothing moves, fixup must not fire.
    Fixup.reset();
    removeAt(&list, list.items.len - 1, Fixup.apply);
    try testing.expectEqualSlices(u32, &.{ 1, 4 }, list.items);
    try testing.expectEqual(@as(u32, 0), Fixup.calls);

    // Out-of-range: no removal, no fixup.
    Fixup.reset();
    removeAt(&list, 99, Fixup.apply);
    removeAt(&list, list.items.len, Fixup.apply);
    try testing.expectEqualSlices(u32, &.{ 1, 4 }, list.items);
    try testing.expectEqual(@as(u32, 0), Fixup.calls);
}
