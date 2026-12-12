//! MSS v8+ SoundBank loader (the `BANK`-tagged format of Miles 9.x SDK
//! hlbank.cpp). Parses the metadata block (header, the Events / Environments /
//! Presets / Sounds asset tables, the string table) for the soundbank
//! query/enumeration API. Soundbank asset lookup by name
//! (`soundAssetFilename`/`soundAssetInfo` below, behind
//! `AIL_sound_asset_filename`/`AIL_sound_asset_info` in `src/api/v8.zig` and
//! `src/api/v9.zig`) is implemented here. Asset *data* (preset values,
//! event-step bytecode) stays opaque: executing it needs the Miles event VM,
//! a separate subsystem.
//!
//! Banks for the 32-bit mss32.dll store 4-byte pointer slots holding
//! file-relative offsets, which the loader resolves. Every offset read is
//! bounds-checked against the metadata, so a malformed or truncated bank is
//! rejected rather than over-read.

const std = @import("std");
// Leaf imports, not the root hub: this file needs only the logger, the fs and
// wide-string leaves, and root imports this file back, so the edge stays
// one-way (the limits.zig/speaker.zig pattern in root.zig).
const fs_compat = @import("../utils/fs_compat.zig");
const textkey = @import("../utils/textkey.zig");
const wide = @import("../utils/wide.zig");
const log = @import("../utils/logger.zig").log;
const io: std.Io = std.Io.Threaded.global_single_threaded.io();

pub const BANK_TAG: u32 = (@as(u32, 'B') << 24) | (@as(u32, 'A') << 16) | (@as(u32, 'N') << 8) | @as(u32, 'K');
pub const BANK_VERSION: i32 = 8;

// Global registry of loaded banks (the SDK's "container"). Banks join in
// loadFromMemory and leave in Bank.deinit, so the container resolves an event
// or sound by name across all loaded banks (as MilesGetEventLength and event
// enqueue do). Kept in load order; the first bank holding a name answers, so a
// game overriding a bank by loading a second one after it is unaffected by the
// order unrelated banks are later released in.
var g_registry: std.ArrayListUnmanaged(*Bank) = .empty;
var g_registry_mutex: std.Io.Mutex = .init;
// Process-stable allocator, independent of each bank's own (which in tests may
// be the leak-checked test allocator).
const registry_alloc = std.heap.page_allocator;

/// Most distinct banks one process holds at once. A game loads a handful; a
/// new distinct file past this count is refused, so an unbounded stream of
/// distinct bank images cannot grow the registry (and the metadata copies
/// behind it) without bound. A re-open of a held bank is not a new entry and
/// is never refused for this.
const max_loaded_banks: usize = 256;

fn regLock() void {
    g_registry_mutex.lockUncancelable(io);
}
fn regUnlock() void {
    g_registry_mutex.unlock(io);
}

/// Reserve one more registry entry before a load owns any memory, so a load
/// that cannot be registered fails before building its metadata. Best-effort:
/// reservation and publishing append take separate lock acquisitions, so the
/// append stays fallible and registryAdd reports a bank that still cannot be
/// tracked.
fn registryReserve() void {
    regLock();
    defer regUnlock();
    g_registry.ensureUnusedCapacity(registry_alloc, 1) catch {
        log("soundbank: cannot reserve a registry slot; the load reports a failure only if the publishing append cannot grow the list\n", .{});
    };
}

/// Track a loaded bank in the registry, or return the bank already loaded from
/// the same file (see `registryAcquireBySource`) with a reference taken for
/// this open. Null when the registry cannot take the entry; the caller then
/// tears the bank down, since an unregistered bank holds memory while every
/// containerFindEventOwned / containerSoundDurationMs lookup misses it.
fn registryAdd(bank: *Bank) ?*Bank {
    regLock();
    defer regUnlock();
    if (registryFindLocked(bank.source_path)) |existing| {
        existing.refs += 1;
        return existing;
    }
    if (g_registry.items.len >= max_loaded_banks) {
        log("soundbank: refusing bank '{s}': {d} banks are already loaded (the ceiling); close one before loading another\n", .{ bank.source_path, g_registry.items.len });
        return null;
    }
    // Fallible, not appendAssumeCapacity: two concurrent loads can reserve
    // against the same length (see registryReserve), landing the second
    // append past capacity.
    g_registry.append(registry_alloc, bank) catch |err| {
        log("soundbank: cannot register bank '{s}' ({any}); the load fails rather than hold an untracked bank\n", .{ bank.source_path, err });
        return null;
    };
    return bank;
}
/// The live bank with resolved source path `source_path`, or null. Caller
/// holds the registry lock.
fn registryFindLocked(source_path: []const u8) ?*Bank {
    for (g_registry.items) |b| {
        if (fs_compat.pathEql(b.source_path, source_path)) return b;
    }
    return null;
}

/// One bank per file: the live bank loaded from `source_path`, with a
/// reference taken for this open, or null when not loaded yet. Opening the
/// same .mbnk twice (a retry, a scene reload, a "did it register?" check) must
/// not create two registry entries and metadata copies, or the second answers
/// lookups the first already answers and LoadedBankCount overstates.
///
/// Lookup and reference share one lock: releasing it in between would race
/// another load's registration and hand out a bank about to be freed.
fn registryAcquireBySource(source_path: []const u8) ?*Bank {
    regLock();
    defer regUnlock();
    const existing = registryFindLocked(source_path) orelse return null;
    existing.refs += 1;
    return existing;
}

/// Drop one reference; true when it was the last. Membership in the registry
/// is the claim, tested by address under the registry lock against
/// registryAcquireBySource: a concurrent open either takes its reference first
/// and keeps the bank alive, or misses it and loads its own. A repeat close
/// names freed memory, so this never dereferences `bank` to decide: only a
/// pointer still listed is live, and only its last reference unregisters and
/// goes on to free. The entry is removed at the last reference, so a
/// second close finds no entry and stops. (The bank list itself is the
/// ledger; no separate handle-registry claim is needed.)
fn registryRelease(bank: *Bank) bool {
    g_registry_mutex.lockUncancelable(io);
    defer g_registry_mutex.unlock(io);
    var found: ?usize = null;
    for (g_registry.items, 0..) |b, i| {
        if (b == bank) {
            found = i;
            break;
        }
    }
    const idx = found orelse return false;
    bank.refs -= 1;
    if (bank.refs > 0) return false;
    // orderedRemove, not swapRemove: registry order is resolution order
    // (first-loaded wins a duplicated name). swapRemove would move the
    // last-loaded bank into the slot, so an unload would change which bank
    // answers a name it never defined. Cost: an O(n) shift over a handful
    // of banks.
    _ = g_registry.orderedRemove(idx);
    return true;
}

pub fn loadedCount() u32 {
    g_registry_mutex.lockUncancelable(io);
    defer g_registry_mutex.unlock(io);
    return @intCast(g_registry.items.len);
}

/// Force every still-open bank out of the registry and free it, ignoring
/// outstanding references. root.shutdown() calls this (after the drivers,
/// whose samples may hold bank pointers) so a caller that never released a
/// bank, or a host restarting the library in-process, does not leak one
/// registry entry plus its metadata copy per bank forever. A release after
/// the drain finds no entry and frees nothing (registryRelease), so a late
/// deinit cannot double-free.
pub fn closeAllBanks() void {
    g_registry_mutex.lockUncancelable(io);
    var drained = g_registry;
    g_registry = .empty;
    g_registry_mutex.unlock(io);
    for (drained.items) |bank| bank.teardown();
    drained.deinit(registry_alloc);
}

/// A found event's bytecode plus a reference on its owning bank. The bytes are
/// valid only while the reference is held; drop it with `bank.deinit()` after
/// the walk.
const FoundEvent = struct { bank: *Bank, data: [*]const u8 };

/// Resolve a named event's step bytecode across all loaded banks
/// (Container_GetEvent), taking the keep-alive reference under the resolving
/// lock; taking it afterwards would let a release in between free the bank.
pub fn containerFindEventOwned(event_name: []const u8) ?FoundEvent {
    g_registry_mutex.lockUncancelable(io);
    defer g_registry_mutex.unlock(io);
    for (g_registry.items) |b| {
        if (b.findEventContents(event_name)) |ev| {
            b.refs += 1;
            return .{ .bank = b, .data = ev };
        }
    }
    return null;
}

// Event sound references read "<bank>/<sound>"; the asset table is keyed by the
// bare name, so drop any leading "<bank>/" (Container_GetSound). Either
// separator, as in root.zig's lastPathComponent (which this file must not
// import): a Windows-authored bank may use '\' on a POSIX host (and vice
// versa), which lastIndexOfScalar('/') and host-separator basename miss.
fn bareSoundName(name: []const u8) []const u8 {
    const slash = std.mem.lastIndexOfAny(u8, name, "/\\") orelse return name;
    return name[slash + 1 ..];
}

/// Resolve a named sound's playback duration (ms) across all loaded banks
/// (Container_GetSound -> MILESBANKSOUNDINFO.DurationMs).
pub fn containerSoundDurationMs(sound_name: []const u8) ?u32 {
    const bare = bareSoundName(sound_name);
    g_registry_mutex.lockUncancelable(io);
    defer g_registry_mutex.unlock(io);
    for (g_registry.items) |b| {
        if (b.soundDurationMs(bare)) |ms| return ms;
    }
    return null;
}

// Field byte offsets in the on-disk SoundBank header (32-bit pointer layout).
const off_tag = 0;
const off_version = 4;
const off_meta_size = 8;
const off_events = 20; // pointer slot holding the Events table offset
const off_envs = 24;
const off_presets = 28;
const off_sounds = 32;
const off_event_count = 40;
const off_env_count = 44;
const off_preset_count = 48;
const off_sound_count = 52;
const off_name = 56; // char SoundBankName[4]
const header_size = 60;
const asset_entry_size = 8; // { U32 NameOffset; U32 DataOffset; }

/// Width in bytes of the fixed-width header field SoundBankName, and so the
/// width a caller-supplied bank name is compared over: the name read back can
/// be shorter (see the character cut at load), and comparing the caller's
/// whole string against it would reject a name the field holds.
pub const bank_name_field_bytes: usize = 4;

/// Longest "*<bank file name><sound file name>" asset path reported. Both
/// names come from the bank file and neither C entry point carries a buffer
/// size, so the write is bounded here. MAX_PATH, the bound on the file open
/// that consumes such a path.
const max_asset_path_bytes: usize = 260;

/// Case-insensitive asset-name index for one table: lowercased name -> entry
/// index. Keys are owned lowercase copies (freed with the Bank); values are
/// entry indices, so offset validation stays with the callers.
/// `complete == false` (build ran out of memory) makes lookups use the linear
/// scan.
const NameIndex = struct {
    map: std.StringHashMapUnmanaged(u32) = .empty,
    complete: bool = false,

    fn deinit(self: *NameIndex, allocator: std.mem.Allocator) void {
        var it = self.map.keyIterator();
        while (it.next()) |k| allocator.free(k.*);
        self.map.deinit(allocator);
        self.* = .{};
    }
};

pub const Bank = struct {
    meta: []u8,
    // SoundBankName[4] copied out NUL-terminated at load: the field may use
    // all 4 bytes, so a pointer into meta would let C-string consumers run
    // past the block (over-read under ReleaseFast). Immutable after load, so
    // sharing is race-free.
    name_buf: [5]u8 = @splat(0),
    /// The raw SoundBankName field bytes (before the character cut above),
    /// for the open-time name check. The cut read-back cannot serve: a
    /// decomposed caller spelling is longer than the precomposed read-back
    /// and its bytes past that length are real alphabet, not the cut.
    name_field: [bank_name_field_bytes]u8 = @splat(0),
    filename: [:0]u8,
    /// Resolved `filename`; the registry dedup key. Owned like `filename`
    /// (sentinel-typed, the slice type its allocator frees) and freed with the
    /// bank.
    source_path: [:0]u8,
    /// Successful opens still holding this bank. Each open finding it loaded
    /// adds one; the last release unregisters and frees it. A second open of
    /// the same file is matched by a second release, not a second copy.
    refs: u32 = 1,
    allocator: std.mem.Allocator,
    // Name indexes for the queried tables (events, sounds). Built once at
    // load, before the bank joins the registry, so lookups never race the
    // build; immutable afterwards.
    event_index: NameIndex = .{},
    sound_index: NameIndex = .{},

    /// True when the `n` bytes at `off` lie inside the metadata block.
    ///
    /// A subtraction, never `off + n > len`: a bank-supplied u32 offset near
    /// the top of the 32-bit address space wraps the sum on the 32-bit x86
    /// target the DLL ships for, making the check a false pass and the slice
    /// an out-of-bounds read. The 64-bit test host never wraps, so tests
    /// cannot see the bug.
    fn inBounds(self: *const Bank, off: usize, n: usize) bool {
        return off <= self.meta.len and self.meta.len - off >= n;
    }

    fn rdU32(self: *const Bank, off: usize) u32 {
        if (!self.inBounds(off, 4)) return 0;
        return std.mem.readInt(u32, self.meta[off..][0..4], .little);
    }
    fn rdI32(self: *const Bank, off: usize) i32 {
        return @bitCast(self.rdU32(off));
    }

    pub fn metaSize(self: *const Bank) i32 {
        return self.rdI32(off_meta_size);
    }
    pub fn name(self: *const Bank) [*:0]const u8 {
        return @ptrCast(&self.name_buf);
    }

    /// The raw field name for the open-time check: field bytes up to the
    /// first NUL (a full field has none).
    pub fn nameField(self: *const Bank) []const u8 {
        return std.mem.sliceTo(&self.name_field, 0);
    }

    fn countFor(self: *const Bank, which: AssetKind) u32 {
        return switch (which) {
            .events => self.rdU32(off_event_count),
            .environments => self.rdU32(off_env_count),
            .presets => self.rdU32(off_preset_count),
            .sounds => self.rdU32(off_sound_count),
        };
    }
    fn tableOff(self: *const Bank, which: AssetKind) u32 {
        return switch (which) {
            .events => self.rdU32(off_events),
            .environments => self.rdU32(off_envs),
            .presets => self.rdU32(off_presets),
            .sounds => self.rdU32(off_sounds),
        };
    }

    /// Byte offset of table entry `idx`, or null when outside the metadata
    /// block. Saturating: both operands are u32 and the product overflows a
    /// 32-bit usize.
    fn entryOffset(self: *const Bank, which: AssetKind, idx: u32) ?usize {
        const base: usize = @intCast(self.tableOff(which));
        const entry = base +| (@as(usize, idx) *| asset_entry_size);
        if (!self.inBounds(entry, asset_entry_size)) return null;
        return entry;
    }

    /// Name of asset `idx` in the table, or null if out of range or the name
    /// offset escapes the metadata block.
    pub fn assetName(self: *const Bank, which: AssetKind, idx: u32) ?[*:0]const u8 {
        if (idx >= self.countFor(which)) return null;
        const entry = self.entryOffset(which, idx) orelse return null;
        const name_off = self.rdU32(entry);
        if (name_off == 0 or name_off >= self.meta.len) return null;
        // Require a NUL terminator within bounds.
        if (std.mem.indexOfScalar(u8, self.meta[name_off..], 0) == null) return null;
        return @ptrCast(self.meta.ptr + name_off);
    }

    pub fn assetCount(self: *const Bank, which: AssetKind) u32 {
        return self.countFor(which);
    }

    /// Resolve `target` to an entry index in `which`: the load-time hash index
    /// when available, else (or when the key cannot be lowered) a linear scan.
    /// First match in table order wins on both paths, as in SDK FindAsset.
    fn findEntry(self: *const Bank, which: AssetKind, target: []const u8) ?u32 {
        const ix: ?*const NameIndex = switch (which) {
            .events => &self.event_index,
            .sounds => &self.sound_index,
            else => null,
        };
        if (ix) |index| {
            if (index.complete) {
                switch (self.indexGet(index, target)) {
                    .entry => |e| return e,
                    .absent => return null,
                    .unavailable => {}, // could not lower the key; scan instead
                }
            }
        }
        const count = self.countFor(which);
        var i: u32 = 0;
        while (i < count) : (i += 1) {
            if (self.entryNameAt(which, i)) |nm| {
                if (textkey.eqlFolded(nm, target)) return i;
            }
        }
        return null;
    }

    const IndexHit = union(enum) { entry: u32, absent, unavailable };

    /// Hash-index lookup of the folded key of `target`.
    fn indexGet(self: *const Bank, ix: *const NameIndex, target: []const u8) IndexHit {
        // The map is keyed on folded names (case folding plus NFC, see
        // textkey.zig), so an NFD or upper-case probe finds the NFC entry
        // the scan would find. A probe whose key exceeds the stack buffer
        // (or an allocation failure) reads as unavailable and scans instead.
        var buf: [512]u8 = undefined;
        if (textkey.writeFoldedIfFits(&buf, target)) |key| {
            return if (ix.map.get(key)) |e| .{ .entry = e } else .absent;
        }
        const heap = textkey.allocFolded(self.allocator, target) catch |err| {
            log("soundbank: cannot copy lookup name '{s}' ({any}); the entry reads as unavailable\n", .{ target, err });
            return .unavailable;
        };
        defer self.allocator.free(heap);
        return if (ix.map.get(heap)) |e| .{ .entry = e } else .absent;
    }

    /// Name of table entry `i`, or null when the offset escapes the metadata.
    fn entryNameAt(self: *const Bank, which: AssetKind, i: u32) ?[]const u8 {
        const entry = self.entryOffset(which, i) orelse return null;
        const name_off = self.rdU32(entry);
        if (name_off == 0 or name_off >= self.meta.len) return null;
        return std.mem.sliceTo(self.meta[name_off..], 0);
    }

    /// Build one table's name index. First occurrence wins, as in findEntry's
    /// scan. Any allocation failure discards the partial index, so lookups
    /// scan.
    fn buildNameIndex(self: *Bank, which: AssetKind) !NameIndex {
        var idx: NameIndex = .{};
        errdefer idx.deinit(self.allocator);
        const count = self.countFor(which);
        // Size the map up front: grown per key it rehashes log(count) times,
        // reinserting every key so far, so a bank with thousands of sounds
        // pays a multiple of the insert cost. A failed reserve is not an
        // error; the map grows on demand. Bounded by the entries the metadata
        // block can hold, so a header count past the file end cannot size the
        // table.
        const capacity_hint: u32 = @intCast(@min(@as(usize, count), self.meta.len / asset_entry_size));
        idx.map.ensureTotalCapacity(self.allocator, capacity_hint) catch |err| {
            log("soundbank: reserving {d} index slots for '{s}' failed ({any}); the index grows on demand\n", .{ capacity_hint, self.filename, err });
        };
        var i: u32 = 0;
        while (i < count) : (i += 1) {
            const nm = self.entryNameAt(which, i) orelse continue;
            const key = try textkey.allocFolded(self.allocator, nm);
            // One hash lookup, not contains+put. A name already present keeps
            // its entry: first occurrence wins, as in the scan.
            const gop = idx.map.getOrPut(self.allocator, key) catch |err| {
                self.allocator.free(key);
                return err;
            };
            if (gop.found_existing) {
                self.allocator.free(key);
            } else {
                gop.value_ptr.* = i;
            }
        }
        idx.complete = true;
        return idx;
    }

    /// Pointer to the data at DataOffset of the asset named `target`
    /// (case-insensitive), or null if not found or the offset escapes the
    /// metadata. Mirrors SDK FindAsset + AIL_ptr_add(bank, pAsset->DataOffset).
    pub fn assetData(self: *const Bank, which: AssetKind, target: []const u8) ?[*]const u8 {
        const i = self.findEntry(which, target) orelse return null;
        const entry = self.entryOffset(which, i) orelse return null;
        const data_off = self.rdU32(entry + 4);
        if (data_off == 0 or data_off >= self.meta.len) return null;
        return @ptrCast(self.meta.ptr + data_off);
    }

    /// The event-step bytecode for a named event (MilesFindEvent).
    pub fn findEventContents(self: *const Bank, event_name: []const u8) ?[*]const u8 {
        return self.assetData(.events, event_name);
    }

    /// Raw DataOffset of a named sound's table entry, or null if not found or
    /// the entry escapes the metadata. Callers validate the offset against
    /// what they read from the record.
    fn findSoundDataOffset(self: *const Bank, sound_name: []const u8) ?u32 {
        const i = self.findEntry(.sounds, sound_name) orelse return null;
        const entry = self.entryOffset(.sounds, i) orelse return null;
        return self.rdU32(entry + 4);
    }

    /// Resolve a sound's table offset and its NUL-terminated file name, or null
    /// when the sound is not found or its FileNameOffset escapes the metadata.
    /// The Sound layout (NameOffset@0, FileNameOffset@4, Info@12) is from
    /// hlbank.cpp.
    const SoundFileName = struct { data_off: u32, sfn: []const u8 };

    fn findSoundFileName(self: *const Bank, sound_name: []const u8) ?SoundFileName {
        const data_off = self.findSoundDataOffset(sound_name) orelse return null;
        if (data_off == 0 or !self.inBounds(data_off, 8)) return null;
        // Saturating: a FileNameOffset pushing the sum past the address space
        // must read as out of range, not wrap to a small in-bounds offset.
        const fn_abs = @as(usize, data_off) +| self.rdU32(data_off + 4); // pSound + FileNameOffset
        if (fn_abs >= self.meta.len) return null;
        return .{ .data_off = data_off, .sfn = std.mem.sliceTo(self.meta[fn_abs..], 0) };
    }

    /// Write a sound asset's source filename into `out` as the SDK formats it:
    /// "*" + bank filename + the sound's filename. Returns the sound's
    /// MILESBANKSOUNDINFO.DataLen, -1 if not found, or 0 if truncated. `out`
    /// must fit the result (the C API takes no size, as in the SDK).
    pub fn soundAssetFilename(self: *const Bank, sound_name: []const u8, out: [*]u8) i32 {
        const found = self.findSoundFileName(sound_name) orelse {
            out[0] = 0;
            return -1;
        };
        // A path over the cap cannot have been opened by the loader, so report
        // unresolved rather than write a truncated string the caller opens.
        if (self.soundAssetPathBytes(found.sfn) == 0) {
            out[0] = 0;
            return -1;
        }
        _ = self.writeSoundAssetPath(found.sfn, out);
        // MILESBANKSOUNDINFO.DataLen is at Sound+12 (Info) +12.
        if (!self.inBounds(found.data_off, 28)) return 0;
        return self.rdI32(found.data_off + 24);
    }

    // MILESBANKSOUNDINFO (SDK mss.h): the compiled-bank sound record, copied
    // verbatim into AIL_sound_asset_info's out_info. The SDK calls the layout
    // bank-format-critical, so its size is locked at comptime.
    pub const MILESBANKSOUNDINFO = extern struct {
        ChannelCount: i32,
        ChannelMask: u32,
        Rate: i32,
        DataLen: i32,
        SoundLimit: i32,
        IsExternal: i32,
        DurationMs: u32,
        StreamBufferSize: i32,
        IsAdpcm: i32,
        AdpcmBlockSize: i32,
        MixVolumeDAC: f32,
    };
    const sound_info_size = @sizeOf(MILESBANKSOUNDINFO);
    comptime {
        if (sound_info_size != 44) @compileError("MILESBANKSOUNDINFO must be 44 bytes (compiled-bank format)");
        // 44 bytes survives any reorder of the eleven 4-byte fields, but the
        // record is memcpy'd verbatim, so each field must sit at its mss.h
        // offset: lock the order too.
        const field_names = @typeInfo(MILESBANKSOUNDINFO).@"struct".field_names;
        const order = [_][]const u8{
            "ChannelCount", "ChannelMask", "Rate",             "DataLen", "SoundLimit",
            "IsExternal",   "DurationMs",  "StreamBufferSize", "IsAdpcm", "AdpcmBlockSize",
            "MixVolumeDAC",
        };
        if (field_names.len != order.len) @compileError("MILESBANKSOUNDINFO field count drifted");
        for (order, 0..) |fname, i| {
            if (!std.mem.eql(u8, field_names[i], fname)) @compileError("MILESBANKSOUNDINFO field order drifted at " ++ fname);
        }
    }

    /// Write `*<bank file name><sound file name>` (MSS's DOS-style relative
    /// asset path) into `out`, NUL-terminated. Returns the bytes required: 1
    /// for `*`, both names, 1 for the terminator. A path over
    /// `max_asset_path_bytes` is not written (see `soundAssetPathBytes`).
    ///
    /// The SDK call has no size parameter, so `out` must hold at least this
    /// many bytes; AIL_sound_asset_info returns the requirement for that reason.
    fn writeSoundAssetPath(self: *const Bank, sfn: []const u8, out: [*]u8) i32 {
        const need = self.soundAssetPathBytes(sfn);
        if (need == 0) {
            out[0] = 0;
            return 0;
        }
        var w: usize = 0;
        out[w] = '*';
        w += 1;
        @memcpy(out[w .. w + self.filename.len], self.filename);
        w += self.filename.len;
        @memcpy(out[w .. w + sfn.len], sfn);
        w += sfn.len;
        out[w] = 0;
        return need;
    }

    /// Bytes writeSoundAssetPath needs for `sfn`, or 0 when over
    /// `max_asset_path_bytes` (a megabyte bank-supplied name would otherwise
    /// overrun a buffer sized for what real Miles produces).
    fn soundAssetPathBytes(self: *const Bank, sfn: []const u8) i32 {
        const need: usize = 1 + self.filename.len + sfn.len + 1;
        if (need > max_asset_path_bytes) return 0;
        return @intCast(need);
    }

    /// AIL_sound_asset_info: optionally copy the sound's MILESBANKSOUNDINFO to
    /// `out_info` and format its path into `out_filename`; return the
    /// filename-buffer requirement (`2 + bankNameLen + soundNameLen`), or 0 if
    /// not found. Mirrors hlbank.cpp.
    pub fn soundAssetInfo(self: *const Bank, sound_name: []const u8, out_filename: ?[*]u8, out_info: ?[*]u8) i32 {
        const found = self.findSoundFileName(sound_name) orelse {
            if (out_filename) |o| o[0] = 0;
            return 0;
        };
        // Over the cap: the sound resolves but its path is too long for an
        // unsized buffer, so report unresolved and write only the terminator.
        if (self.soundAssetPathBytes(found.sfn) == 0) {
            if (out_filename) |o| o[0] = 0;
            return 0;
        }
        if (out_info) |oi| {
            if (self.inBounds(found.data_off, 12 + sound_info_size)) {
                @memcpy(oi[0..sound_info_size], self.meta[found.data_off + 12 ..][0..sound_info_size]);
            } else {
                // Truncated record: zero the struct, since the fill is
                // documented to happen whenever the sound resolves.
                @memset(oi[0..sound_info_size], 0);
            }
        }
        const o = out_filename orelse return self.soundAssetPathBytes(found.sfn);
        return self.writeSoundAssetPath(found.sfn, o);
    }

    /// MILESBANKSOUNDINFO.DurationMs (Sound+12 Info, +24) for a named sound.
    pub fn soundDurationMs(self: *const Bank, sound_name: []const u8) ?u32 {
        const data_off = self.findSoundDataOffset(sound_name) orelse return null;
        if (!self.inBounds(data_off, 40)) return 0;
        return self.rdU32(data_off + 36);
    }

    /// Drop this open's reference. The last release unregisters and frees the
    /// bank, so a re-open of a loaded bank and its matching close leave the
    /// state the first open alone would.
    pub fn deinit(self: *Bank) void {
        // The last release frees; see `registryRelease` for the refcount,
        // the unregister, and why a repeat finds no entry to touch.
        if (!registryRelease(self)) return;
        self.teardown();
    }

    /// Free a bank never published to the registry (the load path's failure
    /// and duplicate cases). Only `deinit` frees a published bank.
    fn teardown(self: *Bank) void {
        self.event_index.deinit(self.allocator);
        self.sound_index.deinit(self.allocator);
        self.allocator.free(self.meta);
        self.allocator.free(self.source_path);
        self.allocator.free(self.filename);
        self.allocator.destroy(self);
    }
};

pub const AssetKind = enum { events, environments, presets, sounds };

/// Parse a BANK image already in memory. Validates tag/version and that the
/// asset tables fit. Returns an owned Bank or an error.
pub fn loadFromMemory(allocator: std.mem.Allocator, filename: []const u8, image: []const u8) !*Bank {
    if (image.len < header_size) return error.TooShort;
    if (std.mem.readInt(u32, image[off_tag..][0..4], .little) != BANK_TAG) return error.NotABank;
    if (std.mem.readInt(i32, image[off_version..][0..4], .little) != BANK_VERSION) return error.BadVersion;

    // A file already in the container answers with a reference to its copy,
    // before metadata copy and index build. The header checks above still run,
    // so non-bank bytes still get their error, not the bank of the named file.
    const source = try fs_compat.dupeResolvedPathZ(allocator, filename);
    if (registryAcquireBySource(source)) |existing| {
        allocator.free(source);
        return existing;
    }
    var source_owned = true;
    errdefer if (source_owned) allocator.free(source);
    registryReserve();

    const meta_size = std.mem.readInt(i32, image[off_meta_size..][0..4], .little);
    if (meta_size < header_size or @as(usize, @intCast(meta_size)) > image.len) return error.BadMetaSize;
    const msz: usize = @intCast(meta_size);

    // Check each asset table fits inside the metadata, through a view of the
    // caller's image. Done before any copy, so a rejected bank owns nothing and
    // ownership below moves once with no errdefer to unwind against it.
    const probe: Bank = .{
        // The checks only read, and the bank holds a mutable copy of these
        // bytes, so the const image needs only a type cast.
        .meta = @constCast(image[0..msz]),
        .filename = source,
        .source_path = source,
        .allocator = undefined,
    };
    inline for (.{ AssetKind.events, .environments, .presets, .sounds }) |k| {
        const cnt = probe.countFor(k);
        const base = probe.tableOff(k);
        if (cnt != 0) {
            const end = @as(u64, base) + @as(u64, cnt) * asset_entry_size;
            if (base == 0 or end > msz) return error.BadAssetTable;
        }
    }

    // Copy the metadata plus a trailing NUL sentinel: fixed-width string
    // fields (SoundBankName[4]) and event-step text are read as C strings via
    // bare pointers, so a malformed bank non-zero up to the block end must not
    // send strlen/step-decode scans past the allocation (over-read under
    // ReleaseFast).
    const meta = try allocator.alloc(u8, msz + 1);
    var meta_owned = true;
    errdefer if (meta_owned) allocator.free(meta);
    @memcpy(meta[0..msz], image[0..msz]);
    meta[msz] = 0;
    const fname = try allocator.dupeSentinel(u8, filename, 0);
    var fname_owned = true;
    errdefer if (fname_owned) allocator.free(fname);

    const self = try allocator.create(Bank);
    // The struct owns meta, fname and source from here; the errdefers above are
    // spent and the remaining step cannot fail.
    source_owned = false;
    meta_owned = false;
    fname_owned = false;
    self.* = .{ .meta = meta, .filename = fname, .source_path = source, .allocator = allocator };

    // Copy SoundBankName[4] out terminated (meta_size >= header_size >
    // off_name, enforced above, so in bounds). A non-ASCII name can be cut
    // mid-character: "café" is 5 bytes, the field holds "caf" plus the é's lead
    // byte. name() hands this to the C surface as a string matched against the
    // game's name, so drop the partial character; AIL_open_soundbank compares
    // over bank_name_field_bytes so the cut is no mismatch. The scratch has a
    // NUL past the field because utf8Prefix only trims a string longer than
    // its limit, and 4 bytes is exactly the field.
    const nlen = @min(msz - off_name, bank_name_field_bytes);
    var name_field: [5]u8 = @splat(0);
    @memcpy(name_field[0..nlen], image[off_name..][0..nlen]);
    const cut_name = wide.utf8Prefix(&name_field, nlen);
    @memcpy(self.name_buf[0..cut_name.len], cut_name);
    @memcpy(self.name_field[0..nlen], name_field[0..nlen]);

    // Build the events/sounds indexes before registryAdd publishes the Bank:
    // no other thread can reach it, so no lock and no race. A failed build
    // leaves that table on the linear scan: slower, not wrong, so it stays,
    // but is logged so a bank scanning thousands of sounds per lookup is
    // attributable.
    self.event_index = self.buildNameIndex(.events) catch |err| blk: {
        log("soundbank: building the '{s}' event name index failed ({any}); the table falls back to a linear scan\n", .{ self.filename, err });
        break :blk .{};
    };
    self.sound_index = self.buildNameIndex(.sounds) catch |err| blk: {
        log("soundbank: building the '{s}' sound name index failed ({any}); the table falls back to a linear scan\n", .{ self.filename, err });
        break :blk .{};
    };
    // The bank owns `meta`, `fname` and `source`, so the errdefers must be
    // spent before a teardown path below returns: teardown frees all three and
    // a live errdefer would double-free them (reachable only on registry
    // refusal).
    const registered = registryAdd(self) orelse {
        self.teardown();
        return error.RegistryFull;
    };
    if (registered != self) {
        // Another load of the same file registered between the lookup above
        // and this one; drop the redundant copy and return the live bank's
        // reference.
        self.teardown();
    }
    return registered;
}

// Hand-built images for the tests below: a little-endian field write and a
// NUL-terminated name appended to the string pool.
fn writeU32(buf: []u8, off: usize, v: u32) void {
    std.mem.writeInt(u32, buf[off..][0..4], v, .little);
}

fn putName(buf: []u8, at: usize, s: []const u8) usize {
    @memcpy(buf[at .. at + s.len], s);
    buf[at + s.len] = 0;
    return at + s.len + 1;
}

test "asset lookup: index parity with scan semantics" {
    const testing = std.testing;
    var img: [2048]u8 = undefined;
    @memset(&img, 0);

    // Header: two event entries + one sound entry, tables right after it.
    const ev_off: u32 = header_size;
    const snd_off: u32 = ev_off + 3 * asset_entry_size;
    writeU32(&img, off_tag, BANK_TAG);
    writeU32(&img, off_version, @bitCast(BANK_VERSION));
    writeU32(&img, off_events, ev_off);
    writeU32(&img, off_sounds, snd_off);
    writeU32(&img, off_event_count, 3);
    writeU32(&img, off_sound_count, 1);

    // String/data pool after both tables.
    var pool: usize = snd_off + asset_entry_size;
    const d0: u32 = @intCast(pool);
    pool = putName(&img, pool, "E0DATA");
    const d1: u32 = @intCast(pool);
    pool = putName(&img, pool, "E1DATA");
    const n0: u32 = @intCast(pool);
    pool = putName(&img, pool, "Boom");
    const n1: u32 = @intCast(pool); // duplicate name, different case
    pool = putName(&img, pool, "BOOM");
    const n2: u32 = @intCast(pool); // >128 bytes to exercise the heap key path
    var long_buf: [200]u8 = undefined;
    @memset(&long_buf, 'x');
    long_buf[199] = 'Z';
    pool = putName(&img, pool, &long_buf);
    const s0: u32 = @intCast(pool);
    pool = putName(&img, pool, "kick");

    // events: e0 "Boom" (first match must win over e1), e1 "BOOM", e2 long name.
    writeU32(&img, ev_off, n0);
    writeU32(&img, ev_off + 4, d0);
    writeU32(&img, ev_off + 8, n1);
    writeU32(&img, ev_off + 12, d1);
    writeU32(&img, ev_off + 16, n2);
    writeU32(&img, ev_off + 20, d1);
    // sounds: one entry.
    writeU32(&img, snd_off, s0);
    writeU32(&img, snd_off + 4, d0);

    writeU32(&img, off_meta_size, @intCast(pool));
    const bank = try loadFromMemory(testing.allocator, "idx.mbnk", img[0..pool]);
    defer bank.deinit();

    try testing.expect(bank.event_index.complete);
    try testing.expect(bank.sound_index.complete);

    const p_first = bank.findEventContents("boom") orelse return error.NoEvent;
    try testing.expectEqual(@as(usize, d0), @intFromPtr(p_first) - @intFromPtr(bank.meta.ptr));
    // Case-insensitive hit resolves to the SAME (first) entry.
    const p_upper = bank.findEventContents("BOOM") orelse return error.NoEvent;
    try testing.expectEqual(@intFromPtr(p_first), @intFromPtr(p_upper));
    // Long name (> stack key buffer) still hits through the heap path.
    var long_query: [200]u8 = undefined;
    @memset(&long_query, 'x');
    long_query[199] = 'z'; // case-insensitive against the stored 'Z'
    try testing.expect(bank.findEventContents(&long_query) != null);
    // Miss is a definitive miss on the indexed path too.
    try testing.expect(bank.findEventContents("nope") == null);
    // Sounds table lookups go through their own index.
    try testing.expectEqual(d0, bank.findSoundDataOffset("KICK") orelse return error.NoSound);
}

test "container: a duplicated event name resolves by load order, not unload history" {
    const testing = std.testing;

    // One event per image, the same name in all of them, distinct contents.
    const BankImage = struct {
        bytes: [256]u8,
        len: usize,
        data_off: u32,

        fn build(img: *@This(), tag: u8) void {
            @memset(&img.bytes, 0);
            writeU32(&img.bytes, off_events, @intCast(header_size));
            writeU32(&img.bytes, off_tag, BANK_TAG);
            writeU32(&img.bytes, off_version, @bitCast(BANK_VERSION));
            writeU32(&img.bytes, off_event_count, 1);
            var pool: usize = header_size + asset_entry_size;
            const name = "Boom";
            writeU32(&img.bytes, header_size, @intCast(pool));
            @memcpy(img.bytes[pool..][0..name.len], name[0..name.len]);
            pool += name.len + 1;
            img.data_off = @intCast(pool);
            writeU32(&img.bytes, header_size + 4, img.data_off);
            @memset(img.bytes[pool..][0..4], tag);
            pool += 4;
            writeU32(&img.bytes, off_meta_size, @intCast(pool));
            img.len = pool;
        }
    };

    var imgs: [3]BankImage = undefined;
    for (&imgs, 0..) |*img, i| img.build(@intCast('A' + i));

    const resolvesTo = struct {
        fn f(bank: *Bank, off: u32) bool {
            const found = containerFindEventOwned("boom") orelse return false;
            defer found.bank.deinit();
            return @intFromPtr(found.data) - @intFromPtr(bank.meta.ptr) == off;
        }
    }.f;

    // Banks are released mid-test; guards track which are live so an
    // assertion failure cannot double-free one.
    const first = try loadFromMemory(testing.allocator, "one.mbnk", imgs[0].bytes[0..imgs[0].len]);
    var first_live = true;
    defer if (first_live) first.deinit();
    const second = try loadFromMemory(testing.allocator, "two.mbnk", imgs[1].bytes[0..imgs[1].len]);
    var second_live = true;
    defer if (second_live) second.deinit();
    const third = try loadFromMemory(testing.allocator, "three.mbnk", imgs[2].bytes[0..imgs[2].len]);
    defer third.deinit();

    try testing.expect(resolvesTo(first, imgs[0].data_off));
    // Releasing the winner must promote the next-loaded bank, not the
    // registry's last.
    first.deinit();
    first_live = false;
    try testing.expect(resolvesTo(second, imgs[1].data_off));
    second.deinit();
    second_live = false;
    try testing.expect(resolvesTo(third, imgs[2].data_off));
}

test "owned lookup holds the bank for the walk and gives the reference back" {
    const testing = std.testing;
    var img: [256]u8 = undefined;
    @memset(&img, 0);
    const w32 = struct {
        fn f(buf: []u8, off: u32, v: u32) void {
            std.mem.writeInt(u32, buf[off..][0..4], v, .little);
        }
    }.f;

    w32(&img, off_tag, BANK_TAG);
    w32(&img, off_version, @bitCast(BANK_VERSION));
    w32(&img, off_events, header_size);
    w32(&img, off_event_count, 1);
    var pool: usize = header_size + asset_entry_size;
    const nm = "Boom";
    w32(&img, header_size, @intCast(pool));
    @memcpy(img[pool..][0..nm.len], nm);
    pool += nm.len + 1;
    const data_off: u32 = @intCast(pool);
    w32(&img, header_size + 4, data_off);
    @memset(img[pool..][0..4], 'A');
    pool += 4;
    w32(&img, off_meta_size, @intCast(pool));

    const bank = try loadFromMemory(testing.allocator, "owned.mbnk", img[0..pool]);
    var live = true;
    defer if (live) bank.deinit();

    // The owned lookup's reference is the caller's to drop; otherwise the
    // release below leaves the bank registered and the test allocator reports
    // its metadata leaked.
    const found = containerFindEventOwned("boom") orelse return error.NoEvent;
    try testing.expectEqual(bank, found.bank);
    try testing.expectEqual(@as(usize, data_off), @intFromPtr(found.data) - @intFromPtr(bank.meta.ptr));
    found.bank.deinit();
    try testing.expectEqual(@as(u32, 1), loadedCount());

    // Still live and answering: only the found reference is gone.
    try testing.expect(bank.findEventContents("boom") != null);
    bank.deinit();
    live = false;
    try testing.expectEqual(@as(u32, 0), loadedCount());
}

test "sound record: a DataOffset near the top of the 32-bit range is rejected" {
    const testing = std.testing;

    // The DLL is a 32-bit x86 PE, so a record's u32 DataOffset sits in a
    // 32-bit usize. Every bound adding to it (DataOffset + 4, + 8, + 28, + 40,
    // and DataOffset + FileNameOffset) wraps there, making `off + n > len` a
    // false pass and the slice an out-of-bounds read. These offsets cover the
    // wrap window; each must read as out of range, not as a small in-bounds
    // offset into unrelated metadata.
    const out_of_range: []const u32 = &.{
        0xFFFF_FFFC,
        0xFFFF_FFF8,
        0xFFFF_FFF0,
        0xFFFF_FF00,
        0xFFFF_F000,
    };

    for (out_of_range) |data_off| {
        var img: [256]u8 = undefined;
        @memset(&img, 0);

        // A well-formed one-entry sound table whose record lies out of range:
        // the table is in bounds, so the bank loads and lookups reach the
        // record path.
        const snd_off: u32 = header_size;
        var pool: usize = snd_off + asset_entry_size;
        const s0: u32 = @intCast(pool);
        pool = putName(&img, pool, "kick");
        writeU32(&img, off_tag, BANK_TAG);
        writeU32(&img, off_version, @bitCast(BANK_VERSION));
        writeU32(&img, off_sounds, snd_off);
        writeU32(&img, off_sound_count, 1);
        writeU32(&img, snd_off, s0);
        writeU32(&img, snd_off + 4, data_off);
        writeU32(&img, off_meta_size, @intCast(pool));

        const bank = try loadFromMemory(testing.allocator, "bad.mbnk", img[0..pool]);
        defer bank.deinit();

        // The name still resolves: only the record's own offset is a lie.
        try testing.expectEqual(data_off, bank.findSoundDataOffset("kick") orelse return error.NoSound);

        var out: [256]u8 = undefined;
        try testing.expectEqual(@as(i32, -1), bank.soundAssetFilename("kick", &out));
        try testing.expectEqual(@as(u8, 0), out[0]);
        try testing.expectEqual(@as(i32, 0), bank.soundAssetInfo("kick", &out, &out));
        try testing.expectEqual(@as(u8, 0), out[0]);
        // An out-of-range record reads as zero duration; the name resolved, so
        // not null.
        try testing.expectEqual(@as(u32, 0), bank.soundDurationMs("kick") orelse return error.NoSound);
        try testing.expectEqualStrings("kick", std.mem.span(bank.assetName(.sounds, 0) orelse return error.NoName));
    }
}

test "a bank name that does not fit SoundBankName[4] keeps whole characters" {
    const testing = std.testing;
    var img: [256]u8 = undefined;
    @memset(&img, 0);
    writeU32(&img, off_tag, BANK_TAG);
    writeU32(&img, off_version, @bitCast(BANK_VERSION));
    // "café" is 5 bytes; the 4-byte field holds "caf" plus the é's lead byte.
    // The C surface reads name() as a string, and AIL_open_soundbank matches
    // it against the game's requested name.
    const cafe = "caf\u{00e9}";
    @memcpy(img[off_name..][0..4], cafe[0..4]);
    writeU32(&img, off_meta_size, header_size);
    const bank = try loadFromMemory(testing.allocator, "cafe.mbnk", img[0..header_size]);
    defer bank.deinit();

    const name = std.mem.span(bank.name());
    try testing.expect(std.unicode.utf8ValidateSlice(name));
    try testing.expectEqualStrings("caf", name);
}

/// A bank image with one sound whose file name is `sfn_len` bytes, so the
/// "*<bank file><sound file>" path is 10 + sfn_len bytes for bank "big.mbnk".
fn bankWithSoundFileName(sfn_len: usize) struct { img: [1024]u8, len: usize } {
    var img: [1024]u8 = undefined;
    @memset(&img, 0);
    const snd_off: u32 = header_size;
    const rec_off: usize = header_size + asset_entry_size;
    const name_off: u32 = @intCast(rec_off + 64);
    @memcpy(img[name_off..][0..5], "kick\x00");
    const sfn_off: u32 = @intCast(name_off + 5);
    @memset(img[sfn_off..][0..sfn_len], 's');
    img[sfn_off + sfn_len] = 0;

    writeU32(&img, off_tag, BANK_TAG);
    writeU32(&img, off_version, @bitCast(BANK_VERSION));
    writeU32(&img, off_sounds, snd_off);
    writeU32(&img, off_sound_count, 1);
    writeU32(&img, snd_off, name_off);
    writeU32(&img, snd_off + 4, @intCast(rec_off));
    // Sound record: NameOffset, FileNameOffset (relative to the record), and
    // the MILESBANKSOUNDINFO Info block at +12.
    writeU32(&img, rec_off, name_off);
    writeU32(&img, rec_off + 4, sfn_off -| @as(u32, @intCast(rec_off)));
    const len = sfn_off + sfn_len + 1;
    writeU32(&img, off_meta_size, @intCast(len));
    return .{ .img = img, .len = len };
}

test "an asset path longer than the cap is refused, not written" {
    const testing = std.testing;

    // One byte over the cap: "*" + "big.mbnk" + name + terminator. The C entry
    // points take no buffer size, so an uncapped name runs as far past a
    // game-sized buffer as the bank file says.
    const over = bankWithSoundFileName(max_asset_path_bytes - 9);
    const bank = try loadFromMemory(testing.allocator, "big.mbnk", over.img[0..over.len]);
    defer bank.deinit();

    var out: [512]u8 = undefined;
    @memset(&out, 0xAA);
    try testing.expectEqual(@as(i32, -1), bank.soundAssetFilename("kick", &out));
    try testing.expectEqual(@as(u8, 0), out[0]);
    @memset(&out, 0xAA);
    try testing.expectEqual(@as(i32, 0), bank.soundAssetInfo("kick", &out, null));
    try testing.expectEqual(@as(u8, 0), out[0]);
    // The record itself is in bounds, so the rest of the sound still answers.
    try testing.expect(bank.soundDurationMs("kick") != null);

    // Exactly at the cap still resolves, and reports the exact requirement.
    const at = bankWithSoundFileName(max_asset_path_bytes - 10);
    const exact = try loadFromMemory(testing.allocator, "yes.mbnk", at.img[0..at.len]);
    defer exact.deinit();
    const req = exact.soundAssetInfo("kick", null, null);
    try testing.expectEqual(@as(i32, @intCast(max_asset_path_bytes)), req);
    const sized = try testing.allocator.alloc(u8, @intCast(req));
    defer testing.allocator.free(sized);
    @memset(sized, 0xAA);
    try testing.expectEqual(req, exact.soundAssetInfo("kick", sized.ptr, null));
    try testing.expectEqual(@as(usize, max_asset_path_bytes - 1), std.mem.span(@as([*:0]u8, @ptrCast(sized.ptr))).len);
    try testing.expect(sized[0] == '*');
}

test "the bank registry refuses a new distinct bank past the ceiling" {
    // One registry entry per distinct bank, so unbounded distinct images
    // would grow it (and the metadata behind it) without limit. At the
    // ceiling a new distinct load fails; a re-open of a held bank still
    // returns the live copy.
    const testing = std.testing;
    var img: [header_size]u8 = @splat(0);
    std.mem.writeInt(u32, img[off_tag..][0..4], BANK_TAG, .little);
    std.mem.writeInt(i32, img[off_version..][0..4], @bitCast(BANK_VERSION), .little);
    std.mem.writeInt(i32, img[off_meta_size..][0..4], @intCast(header_size), .little);

    try testing.expectEqual(@as(u32, 0), loadedCount());
    var held: std.ArrayListUnmanaged(*Bank) = .empty;
    defer {
        for (held.items) |b| b.deinit();
        held.deinit(testing.allocator);
    }
    var name_buf: [32]u8 = undefined;
    while (loadedCount() < max_loaded_banks) {
        const name = try std.fmt.bufPrint(&name_buf, "cap{}.mbnk", .{held.items.len});
        try held.append(testing.allocator, try loadFromMemory(testing.allocator, name, &img));
    }
    try testing.expectError(error.RegistryFull, loadFromMemory(testing.allocator, "cap_over.mbnk", &img));
    // A re-open of a held bank is not a new entry and is not refused.
    const again = try loadFromMemory(testing.allocator, "cap0.mbnk", &img);
    try testing.expectEqual(held.items[0], again);
    again.deinit();
    try testing.expectEqual(@as(u32, @intCast(max_loaded_banks)), loadedCount());
}

test "closeAllBanks forces still-open banks out of the registry" {
    const testing = std.testing;
    var img: [header_size]u8 = @splat(0);
    std.mem.writeInt(u32, img[off_tag..][0..4], BANK_TAG, .little);
    std.mem.writeInt(i32, img[off_version..][0..4], @bitCast(BANK_VERSION), .little);
    std.mem.writeInt(i32, img[off_meta_size..][0..4], @intCast(header_size), .little);
    try testing.expectEqual(@as(u32, 0), loadedCount());
    const leaked = try loadFromMemory(testing.allocator, "leaked.mbnk", &img);
    _ = leaked;
    try testing.expectEqual(@as(u32, 1), loadedCount());
    closeAllBanks();
    try testing.expectEqual(@as(u32, 0), loadedCount());
    const again = try loadFromMemory(testing.allocator, "again.mbnk", &img);
    defer again.deinit();
    try testing.expectEqual(@as(u32, 1), loadedCount());
}

test "event lookup folds Unicode case and normalization in index and scan" {
    const testing = std.testing;
    var img: [256]u8 = undefined;
    @memset(&img, 0);
    writeU32(&img, off_tag, BANK_TAG);
    writeU32(&img, off_version, @bitCast(BANK_VERSION));
    const ev_off: u32 = header_size;
    const name_off: u32 = header_size + asset_entry_size;
    const entry_name = "caf\u{00e9}";
    @memcpy(img[name_off..][0..entry_name.len], entry_name);
    img[name_off + entry_name.len] = 0;
    writeU32(&img, off_events, ev_off);
    writeU32(&img, off_event_count, 1);
    writeU32(&img, ev_off, name_off);
    const total = name_off + entry_name.len + 1;
    writeU32(&img, off_meta_size, @intCast(total));
    const bank = try loadFromMemory(testing.allocator, "fold.mbnk", img[0..total]);
    defer bank.deinit();
    try testing.expectEqual(@as(u32, 0), bank.findEntry(.events, "cafe\u{301}") orelse return error.NoEvent);
    try testing.expectEqual(@as(u32, 0), bank.findEntry(.events, "CAF\u{00c9}") orelse return error.NoEvent);
    // Scan path: drop the built index (freeing its keys) so findEntry scans.
    bank.event_index.deinit(bank.allocator);
    bank.event_index = .{};
    try testing.expectEqual(@as(u32, 0), bank.findEntry(.events, "cafe\u{301}") orelse return error.NoEvent);
    try testing.expect(bank.findEntry(.events, "cafe") == null);
}
