//! RIB provider/interface registry tests.
//!
//! Contract: a game replaying a recorded run sees the same interfaces and
//! entries in the same order every time, so enumeration walks the provider's
//! registration order, not a hash map's key order.

const std = @import("std");
const testing = std.testing;
const openmiles = @import("openmiles");
const rib = @import("api/rib.zig");

const Entry = openmiles.RIB_INTERFACE_ENTRY;

fn entry(comptime name: [:0]const u8, token: usize) Entry {
    return .{ .entry_type = .RIB_ATTRIBUTE, .name = name.ptr, .token = token, .subtype = 0 };
}

/// Registers `entries` under `iface_name` on a fresh provider and returns it.
fn providerWith(iface_name: [:0]const u8, entries: []const Entry) !*openmiles.Provider {
    const p = try openmiles.Provider.init(testing.allocator);
    errdefer p.deinit();
    _ = try p.registerInterface(iface_name, @intCast(entries.len), @ptrCast(@constCast(entries.ptr)));
    return p;
}

test "RIB_enumerate_interface yields entries in registration order" {
    const registered = [_]Entry{
        entry("zeta mixer", 0x10),
        entry("alpha codec", 0x20),
        entry("mid volume", 0x30),
        entry("beta rate", 0x40),
        entry("omega tempo", 0x50),
    };
    const p = try providerWith("ASI digital audio engine", &registered);
    defer p.deinit();

    var cursor: ?*anyopaque = null;
    var got: [registered.len]Entry = undefined;
    var n: usize = 0;
    while (n < got.len) {
        var out: Entry = undefined;
        try testing.expectEqual(1, rib.RIB_enumerate_interface(p, "ASI digital audio engine", 1, &cursor, &out));
        got[n] = out;
        n += 1;
    }
    // Past the last entry the call must report exhaustion, not wrap around.
    var past: Entry = undefined;
    try testing.expectEqual(0, rib.RIB_enumerate_interface(p, "ASI digital audio engine", 1, &cursor, &past));
    try testing.expectEqual(@as(?*anyopaque, null), cursor);

    for (registered, got) |want, seen| {
        try testing.expectEqualStrings(std.mem.span(want.name), std.mem.span(seen.name));
        try testing.expectEqual(want.token, seen.token);
        try testing.expectEqual(want.entry_type, seen.entry_type);
        try testing.expectEqual(want.subtype, seen.subtype);
    }
}

test "RIB entry lookup is filtered by the registered type and reports its subtype" {
    const registered = [_]Entry{
        .{ .entry_type = .RIB_FUNCTION, .name = "rate", .token = 0x10, .subtype = 0 },
        .{ .entry_type = .RIB_ATTRIBUTE, .name = "volume", .token = 0x20, .subtype = 3 },
    };
    const p = try providerWith("ASI digital audio engine", &registered);
    defer p.deinit();

    var token: usize = 0;
    try testing.expectEqual(0, rib.RIB_request_interface_entry(p, "ASI digital audio engine", 1, "rate", &token));
    try testing.expectEqual(1, rib.RIB_request_interface_entry(p, "ASI digital audio engine", 0, "rate", &token));
    try testing.expectEqual(@as(usize, 0x10), token);
    try testing.expectEqual(1, rib.RIB_request_interface_entry(p, "ASI digital audio engine", 1, "volume", &token));
    try testing.expectEqual(@as(usize, 0x20), token);

    var cursor: ?*anyopaque = null;
    var out: Entry = undefined;
    try testing.expectEqual(1, rib.RIB_enumerate_interface(p, "ASI digital audio engine", 1, &cursor, &out));
    try testing.expectEqualStrings("volume", std.mem.span(out.name));
    try testing.expectEqual(openmiles.RIB_ENTRY_TYPE.RIB_ATTRIBUTE, out.entry_type);
    try testing.expectEqual(@as(u32, 3), out.subtype);
    var past: Entry = undefined;
    try testing.expectEqual(0, rib.RIB_enumerate_interface(p, "ASI digital audio engine", 1, &cursor, &past));
}

test "RIB_enumerate_interface entry names stay readable after later registrations" {
    // A name handed to a C caller is a raw pointer the caller may read after
    // the provider registers more entries. Hash-map name storage fails this:
    // growing the map frees the key storage the pointer refers to.
    const p = try openmiles.Provider.init(testing.allocator);
    defer p.deinit();

    const first = [_]Entry{entry("held open", 1)};
    _ = try p.registerInterface("ASI digital audio engine", 1, @ptrCast(@constCast(&first)));

    var cursor: ?*anyopaque = null;
    var out: Entry = undefined;
    try testing.expectEqual(1, rib.RIB_enumerate_interface(p, "ASI digital audio engine", 1, &cursor, &out));
    const held: [*c]const u8 = out.name;

    const filler_count = 64;
    var names: [filler_count][24:0]u8 = undefined;
    var extra: [filler_count]Entry = undefined;
    for (&extra, &names, 0..) |*e, *n, i| {
        _ = std.fmt.bufPrint(n[0..23], "filler entry {d}", .{i}) catch unreachable;
        n[23] = 0;
        e.* = .{ .entry_type = .RIB_ATTRIBUTE, .name = n, .token = 0x1000 + i, .subtype = 0 };
    }
    _ = try p.registerInterface("ASI digital audio engine", filler_count, @ptrCast(@constCast(&extra[0])));

    try testing.expectEqualStrings("held open", std.mem.span(@as([*:0]const u8, @ptrCast(held))));
    try testing.expectEqual(@as(usize, 1), out.token);
}

test "a repeated entry name updates its token in place" {
    // An entry named twice resolves to the later token and keeps its first
    // slot, so the surrounding entries' enumeration order is unaffected.
    const iface = try openmiles.Interface.init(testing.allocator, "filter");
    defer iface.deinit();

    try iface.add("cutoff", 1, .RIB_FUNCTION, 0);
    try iface.add("order", 2, .RIB_ATTRIBUTE, 4);
    try iface.add("cutoff", 99, .RIB_ATTRIBUTE, 7);

    try testing.expectEqual(@as(?usize, 99), iface.tokenFor("cutoff"));
    try testing.expectEqual(@as(?usize, null), iface.tokenForType("cutoff", .RIB_FUNCTION));
    try testing.expectEqual(@as(?usize, 99), iface.tokenForType("cutoff", .RIB_ATTRIBUTE));
    try testing.expectEqual(@as(u32, 7), iface.entryAt(0).?.subtype);
    try testing.expectEqual(@as(?usize, 2), iface.tokenFor("order"));
    try testing.expectEqual(@as(?usize, null), iface.tokenFor("resonance"));

    try testing.expectEqualStrings("cutoff", iface.entryAt(0).?.name);
    try testing.expectEqual(@as(usize, 99), iface.entryAt(0).?.token);
    try testing.expectEqualStrings("order", iface.entryAt(1).?.name);
    try testing.expectEqual(@as(?openmiles.InterfaceEntry, null), iface.entryAt(2));
}

test "registering the same interface name twice keeps both registrations" {
    // RIB_Main calls register once per interface, so two calls with the same
    // name are two interfaces, and RIB_enumerate_interface matches the first.
    const p = try openmiles.Provider.init(testing.allocator);
    defer p.deinit();

    const first = [_]Entry{entry("cutoff", 1)};
    const second = [_]Entry{ entry("cutoff", 99), entry("order", 2) };
    _ = try p.registerInterface("filter", 1, @ptrCast(@constCast(&first[0])));
    _ = try p.registerInterface("filter", 2, @ptrCast(@constCast(&second[0])));
    try testing.expectEqual(@as(usize, 2), p.interfaces.items.len);

    const iface = p.interfaces.items[0];
    try testing.expectEqual(@as(?usize, 1), iface.tokenFor("cutoff"));
    try testing.expectEqual(@as(?usize, null), iface.tokenFor("order"));
}

test "interface and entry names fold case and normalization" {
    // Identity is the folded key, as bank and event names: an NFD or
    // differently cased spelling finds the entry the registration spelled,
    // and re-registering under it replaces rather than duplicates.
    const iface = try openmiles.Interface.init(testing.allocator, "Caf\u{00e9} audio");
    defer iface.deinit();
    try iface.add("caf\u{00e9} level", 7, .RIB_ATTRIBUTE, 0);
    try testing.expectEqual(@as(?usize, 7), iface.tokenFor("CAFE\u{0301} LEVEL"));
    try iface.add("CAFE\u{0301} LEVEL", 9, .RIB_ATTRIBUTE, 1);
    try testing.expectEqual(@as(usize, 1), iface.order.items.len);
    try testing.expectEqual(@as(?usize, 9), iface.tokenFor("caf\u{00e9} level"));

    const p = try openmiles.Provider.init(testing.allocator);
    defer p.deinit();
    const registered = [_]Entry{entry("caf\u{00e9} level", 5)};
    _ = try p.registerInterface("Caf\u{00e9} audio", 1, @ptrCast(@constCast(&registered[0])));
    _ = try p.registerInterface("cafe\u{0301} AUDIO", 1, @ptrCast(@constCast(&registered[0])));
    try testing.expectEqual(@as(usize, 1), p.interfaces.items.len);
    var tok: usize = 0;
    try testing.expectEqual(1, rib.RIB_request_interface_entry(p, "cafe\u{0301} audio", 1, "CAFE\u{0301} LEVEL", &tok));
    try testing.expectEqual(@as(usize, 5), tok);
    p.unregisterInterface("CAFE\u{0301} AUDIO");
    try testing.expectEqual(@as(usize, 0), p.interfaces.items.len);
}

test "RIB_enumerate_interface on an unknown interface reports exhaustion" {
    const registered = [_]Entry{entry("anything", 1)};
    const p = try providerWith("ASI digital audio engine", &registered);
    defer p.deinit();

    var cursor: ?*anyopaque = null;
    var out: Entry = undefined;
    try testing.expectEqual(0, rib.RIB_enumerate_interface(p, "no such interface", 1, &cursor, &out));
    try testing.expectEqual(@as(?*anyopaque, null), cursor);
}

test "an entry type a module wrote outside the enum is read as a function entry" {
    // The entry array is the loaded module's memory: RIB_load_provider_library
    // runs whatever RIB_Main a game-named path holds, so entry_type is
    // unvalidated. Reading it through the enum would operate on a value the
    // type does not admit, and the stored entry would carry it into every
    // later type-filtered lookup and enumeration. The wire view re-types the
    // field, so the registry only ever holds a value the enum has.
    const Wire = extern struct {
        entry_type: u32,
        name: [*c]const u8,
        token: usize,
        subtype: u32,
    };
    const declared_function: u32 = 1; // RIB_ATTRIBUTE, the SDK's numbering
    const out_of_range = [_]u32{ 0, 2, 7, 0xFFFFFFFF };
    for (out_of_range) |raw| {
        const entries = [_]Wire{
            .{ .entry_type = raw, .name = "ASI stream open", .token = 0x10, .subtype = 0 },
            .{ .entry_type = declared_function, .name = "ASI stream rate", .token = 0x20, .subtype = 0 },
        };
        const p = try openmiles.Provider.init(testing.allocator);
        defer p.deinit();
        _ = try p.registerInterface("ASI codec", @intCast(entries.len), @ptrCast(@constCast(&entries[0])));

        const iface = p.interfaces.items[0];
        // The RIB entry points' function-typed lookup still finds the entry,
        // and its stored type is one the enum admits.
        try testing.expectEqual(@as(?usize, 0x10), iface.tokenForType("ASI stream open", .RIB_FUNCTION));
        try testing.expectEqual(@as(?usize, 0x20), iface.tokenForType("ASI stream rate", .RIB_ATTRIBUTE));
        for (iface.order.items) |e| {
            try testing.expect(std.enums.tagName(openmiles.RIB_ENTRY_TYPE, e.entry_type) != null);
        }
    }
}

test "temp image name pattern matches only images this module writes" {
    // The orphan sweep deletes by this pattern alone, so it must accept
    // exactly "om_asi_" + 16 hex digits + ".dll", nothing a game could own.
    try testing.expect(rib.isTempImageName("om_asi_0123456789abcdef.dll"));
    try testing.expect(rib.isTempImageName("om_asi_0123456789ABCDEF.dll"));
    try testing.expect(!rib.isTempImageName("om_asi_0123456789abcde.dll"));
    try testing.expect(!rib.isTempImageName("om_asi_0123456789abcdef0.dll"));
    try testing.expect(!rib.isTempImageName("om_asi_0123456789abcdeg.dll"));
    try testing.expect(!rib.isTempImageName("om_asi_0123456789abcdef.exe"));
    try testing.expect(!rib.isTempImageName("xom_asi_0123456789abcdef.dll"));
    try testing.expect(!rib.isTempImageName("game.dll"));
}
