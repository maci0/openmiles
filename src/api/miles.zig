//! Miles 9.x event-system C-ABI (`Miles*` exports). The 9.x SDK header
//! `#define`s the classic `AIL_*` event names onto these symbols, so 9.x games
//! link against `_MilesStartupEventSystem@16`, `_MilesSetVarI@12`, etc. The
//! real mss32.dll (9.3f/9.3k) exports the `Miles*` set.
//!
//! This file is the ABI: the two `extern` records a caller sees and the
//! `callconv(.winapi)` functions that fill them. Their state lives in
//! `engine/miles_events.zig`, reachable here only through an export.
//!
//! Implemented: the event-system lifecycle (linked list of systems rooted at
//! `g_root`), the per-system variable store, the soundbank container (banks
//! register on load; events/sounds resolve by name across them), event
//! enqueue/decode creating tracked sound instances per start_sound step, the
//! sound-instance lifecycle (PENDING→PLAYING→COMPLETE by bank sound
//! duration), cache/purge bookkeeping (LoadedSoundCount) and the persisted-
//! preset list (PersistCount). MilesGetEventLength resolves a sound's duration
//! via the container.
//!
//! Not yet wired (safe defaults): audio playback through the miniaudio mixer
//! (instances progress by duration, not a playing sample), ramp/blend/LFO/
//! persist *application* to live sounds, and async file I/O (MilesAsync*).
//!
//! Deliberate SDK divergence: `MilesGetVarInternal` dereferences an arbitrary
//! `i_Context` as a `U32*` to sniff the 'ESYS' tag. We verify the pointer
//! against our live system list first, so a stray handle yields "not found",
//! not a wild read.

const std = @import("std");
const openmiles = @import("openmiles");
const log = openmiles.log;
const ev = openmiles.miles_events;

// MILESEVENTSTATE (mss.h _MILESEVENTSTATE), returned by MilesGetEventSystemState.
pub const MILESEVENTSTATE = extern struct {
    CommandBufferSize: i32,
    HeapSize: i32,
    HeapRemaining: i32,
    LoadedSoundCount: i32,
    PlayingSoundCount: i32,
    LoadedBankCount: i32,
    PersistCount: i32,
    SoundBankManagementMemory: i32,
    SoundDataMemory: i32,
};

// MILESEVENTSOUNDINFO (mss.h): one active sound instance, filled by
// MilesEnumerateSoundInstances.
pub const MILESEVENTSOUNDINFO = extern struct {
    QueuedID: u64 = 0,
    InstanceID: u64 = 0,
    EventID: u64 = 0,
    Sample: ?*anyopaque = null,
    Stream: ?*anyopaque = null,
    UserBuffer: ?*anyopaque = null,
    UserBufferLen: i32 = 0,
    Status: i32 = 0,
    Flags: u32 = 0,
    UsedDelay: i32 = 0,
    UsedVolume: f32 = 0,
    UsedPitch: f32 = 0,
    UsedSound: ?[*:0]const u8 = null,
    HasCompletionEvent: i32 = 0,
};

// --- lifecycle ---------------------------------------------------------------

pub fn MilesStartupEventSystem(driver: ?*anyopaque, command_buf_len: i32, memory_buf: ?[*]u8, memory_len: i32) callconv(.winapi) ?*anyopaque {
    _ = memory_buf;
    _ = memory_len;
    // Check-then-publish under the lock: otherwise two threads both see an
    // empty g_root and install a system, and the loser's handle (and its
    // variables) is unreachable from the shutdown walk and never freed.
    ev.stateLock();
    defer ev.stateUnlock();
    if (ev.g_root) |r| return @ptrCast(r);
    const sys = openmiles.global_allocator.create(ev.EventSystem) catch |err| {
        openmiles.setLastErrorFmt("MilesStartupEventSystem: cannot allocate the event system ({any})", .{err});
        return null;
    };
    errdefer openmiles.global_allocator.destroy(sys);
    sys.* = .{ .driver = driver, .command_buffer_size = command_buf_len };
    // A startup after a shutdown is a fresh system: carried-over registries
    // would answer the new run's cache/persist queries with the previous
    // session's entries.
    ev.cacheClear();
    ev.persistClear();
    ev.limitsClear();
    ev.g_root = sys;
    log("MilesStartupEventSystem(driver={*}, cmdbuf={d})\n", .{ driver, command_buf_len });
    return @ptrCast(sys);
}

pub fn MilesAddEventSystem(driver: ?*anyopaque) callconv(.winapi) ?*anyopaque {
    ev.stateLock();
    defer ev.stateUnlock();
    // Count before allocating: systems are freed only at shutdown, so an
    // add-without-shutdown loop must stop at the ceiling (see
    // max_event_systems).
    var system_count: usize = 0;
    var walk = ev.g_root;
    while (walk) |w| : (walk = w.next) system_count += 1;
    if (system_count >= ev.max_event_systems) {
        log("MilesAddEventSystem: refusing a system: {d} are already live (the ceiling); shut one down before adding another\n", .{system_count});
        openmiles.setLastErrorFmt("MilesAddEventSystem: too many event systems ({d} live)", .{system_count});
        return null;
    }
    const sys = openmiles.global_allocator.create(ev.EventSystem) catch |err| {
        openmiles.setLastErrorFmt("MilesAddEventSystem: cannot allocate the event system ({any})", .{err});
        return null;
    };
    sys.* = .{ .driver = driver };
    errdefer openmiles.global_allocator.destroy(sys);
    // Fresh start as above: a system added after a shutdown must not inherit
    // the cleared run's registries.
    if (ev.g_root == null) ev.cacheClear();
    // append to the tail of the list (root must stay at index 0)
    if (ev.g_root) |r| {
        var tail = r;
        while (tail.next) |n| tail = n;
        tail.next = sys;
    } else {
        ev.g_root = sys;
    }
    return @ptrCast(sys);
}

pub fn MilesShutdownEventSystem() callconv(.winapi) void {
    // Held across the frees: a concurrent enqueue after deinit would append
    // into a freed backing array.
    ev.stateLock();
    defer ev.stateUnlock();
    for (ev.g_instances.items) |inst| ev.destroyInstance(inst);
    // deinit, not clearRetainingCapacity (which leaks the backing array every
    // session that started a sound): it returns the array to the allocator
    // installed here, the one that grew it even when a caller swaps
    // allocators around this call.
    ev.g_instances.deinit(openmiles.global_allocator);
    // deinit leaves items undefined, and every walk (enumeration, label
    // eviction) reads it before the next append: those walks need an empty
    // slice, not the undefined pointer `.empty` carries.
    ev.g_instances = .empty;
    ev.cacheClear();
    ev.persistClear();
    ev.limitsClear();
    ev.clearPendingEnqueues();
    var s = ev.g_root;
    while (s) |sys| {
        const nxt = sys.next;
        ev.freeSystem(sys);
        s = nxt;
    }
    ev.g_root = null;
}

pub fn MilesGetEventSystemState(system: ?*anyopaque, state: ?*MILESEVENTSTATE) callconv(.winapi) void {
    const o = state orelse return;
    ev.stateLock();
    defer ev.stateUnlock();
    o.* = std.mem.zeroes(MILESEVENTSTATE);
    o.LoadedBankCount = @intCast(openmiles.soundbank.loadedCount());
    o.LoadedSoundCount = @intCast(ev.g_cached.count());
    o.PersistCount = @intCast(ev.g_persists.items.len);
    o.PlayingSoundCount = @intCast(ev.expireAndReapInstances(openmiles.getMsCount64()));
    if (ev.resolveSystem(@intFromPtr(system))) |sys| {
        o.CommandBufferSize = sys.command_buffer_size;
    }
}

// --- variables ---------------------------------------------------------------

pub fn MilesSetVarI(system: usize, name: [*:0]const u8, value: i32) callconv(.winapi) void {
    ev.stateLock();
    defer ev.stateUnlock();
    const sys = ev.resolveSystem(system) orelse return;
    ev.setVar(sys, name, false, value, 0);
}
pub fn MilesSetVarF(system: usize, name: [*:0]const u8, value: f32) callconv(.winapi) void {
    ev.stateLock();
    defer ev.stateUnlock();
    const sys = ev.resolveSystem(system) orelse return;
    ev.setVar(sys, name, true, 0, value);
}
pub fn MilesGetVarI(context: usize, name: [*:0]const u8, out_value: ?*i32) callconv(.winapi) i32 {
    const ov = out_value orelse return 0;
    ev.stateLock();
    defer ev.stateUnlock();
    return ev.getVar(context, name, false, ov);
}
pub fn MilesGetVarF(context: usize, name: [*:0]const u8, out_value: ?*f32) callconv(.winapi) i32 {
    const ov = out_value orelse return 0;
    ev.stateLock();
    defer ev.stateUnlock();
    return ev.getVar(context, name, true, ov);
}

// --- event queue + sound instances -------------------------------------------

pub fn MilesEnqueueEvent(event: ?[*]const u8, user_buffer: ?*anyopaque, user_buffer_len: i32, flags: i32, event_filter: u64) callconv(.winapi) u64 {
    _ = event_filter;
    return ev.enqueueParse(event, user_buffer, user_buffer_len, flags);
}
pub fn MilesEnqueueEventContext(context: ?*anyopaque, event: ?[*]const u8, user_buffer: ?*anyopaque, user_buffer_len: i32, flags: i32, event_filter: u64) callconv(.winapi) u64 {
    _ = context;
    _ = event_filter;
    return ev.enqueueParse(event, user_buffer, user_buffer_len, flags);
}
pub fn MilesEnqueueEventByName(name: ?[*:0]const u8) callconv(.winapi) u64 {
    const nm = std.mem.span(name orelse return 0);
    // The event string belongs to its bank: hold the bank for the whole parse
    // so a concurrent MilesReleaseSoundBank cannot free it mid-walk.
    const found = openmiles.soundbank.containerFindEventOwned(nm) orelse return 0;
    defer found.bank.deinit();
    return ev.enqueueParse(found.data, null, 0, 0);
}
// Pending instances become playing and start their clock here.
pub fn MilesBeginEventQueueProcessing() callconv(.winapi) i32 {
    ev.stateLock();
    defer ev.stateUnlock();
    const now = openmiles.getMsCount64();
    for (ev.g_instances.items) |inst| {
        if (inst.status == ev.STATUS_PENDING) {
            inst.status = ev.STATUS_PLAYING;
            // An instance paused before its queue turn keeps the pause: stamping
            // start_ms would let it expire while the caller holds it suspended.
            if (inst.paused) inst.paused_at_ms = now else inst.start_ms = now;
        }
    }
    return 0;
}
pub fn MilesCompleteEventQueueProcessing() callconv(.winapi) i32 {
    ev.stateLock();
    defer ev.stateUnlock();
    // One pass, one clock reading: expire and drop each instance in the same
    // visit. Survivors compact in place behind the write cursor (which never
    // passes the read cursor), not by orderedRemove memmoving the tail per
    // reap; their relative order, which the id-ordered enumerate walk reads,
    // is unchanged.
    const now = openmiles.getMsCount64();
    var w: usize = 0;
    for (ev.g_instances.items) |inst| {
        ev.expireInstanceAt(inst, now);
        if (inst.status == ev.STATUS_COMPLETE) {
            ev.destroyInstance(inst);
            continue;
        }
        ev.g_instances.items[w] = inst;
        w += 1;
    }
    ev.g_instances.shrinkRetainingCapacity(w);
    return 0;
}
pub fn MilesClearEventQueue() callconv(.winapi) void {
    ev.stateLock();
    defer ev.stateUnlock();
    for (ev.g_instances.items) |inst| ev.destroyInstance(inst);
    ev.g_instances.clearRetainingCapacity();
}

pub fn MilesStartSoundInstance(_: ?*anyopaque, sound_name: ?[*:0]const u8, _: u32, _: i32, labels: ?[*:0]const u8, user_buffer: ?*anyopaque, user_buffer_len: i32, _: i32) callconv(.winapi) u64 {
    const nm = sound_name orelse return 0;
    const lbl: []const u8 = if (labels) |p| std.mem.span(p) else "";
    // Id and instance are one allocation of state: a separate id lock would
    // let another enqueue publish a higher id first and reorder the
    // enumerate walk.
    ev.stateLock();
    defer ev.stateUnlock();
    const qid = ev.nextId();
    // The caller's handle is the instance ID (AILSOUNDINSTANCE's); the queue
    // ID belongs to MilesEnqueueEvent and names the step's batch.
    return ev.createInstance(qid, std.mem.span(nm), lbl, user_buffer, user_buffer_len);
}
pub fn MilesStopSoundInstances(labels: ?[*:0]const u8, filter: u64) callconv(.winapi) u64 {
    ev.stateLock();
    defer ev.stateUnlock();
    // The query may alias memory this call frees: enumerate-then-stop passes
    // an instance's UsedSound (its owned sound_name) as the label query, and
    // destroying it zeroes the buffer, so every later instance matches an
    // empty query and stops. Snapshot the query before destroying anything.
    const owned: ?[:0]u8 = if (labels) |l| (openmiles.global_allocator.dupeSentinel(u8, std.mem.span(l), 0) catch |err| {
        // Falling back to the caller's pointer reintroduces the aliasing
        // above: refuse visibly rather than silently stop everything.
        log("MilesStopSoundInstances: cannot snapshot the label query ({any}); no instances stopped\n", .{err});
        openmiles.setLastError("MilesStopSoundInstances: cannot snapshot the label query; no instances stopped");
        return 0;
    }) else null;
    defer if (owned) |q| openmiles.global_allocator.free(q);
    const query: []const u8 = if (owned) |q| q else if (labels) |p| std.mem.span(p) else "";
    // One forward compaction: survivors shift down in place (id-ordered, as
    // in expireAndReapInstances) and the tail shrinks once, not
    // O(removed * live) orderedRemove memmoves. Destroys run in the same
    // order; the query is read only from the snapshot above.
    var n: u64 = 0;
    var w: usize = 0;
    for (ev.g_instances.items) |inst| {
        if (ev.matchFilterSpan(inst, query, filter)) {
            ev.destroyInstance(inst);
            n += 1;
        } else {
            ev.g_instances.items[w] = inst;
            w += 1;
        }
    }
    ev.g_instances.shrinkRetainingCapacity(w);
    return n;
}
pub fn MilesPauseSoundInstances(labels: ?[*:0]const u8, filter: u64) callconv(.winapi) u64 {
    ev.stateLock();
    defer ev.stateUnlock();
    const now = openmiles.getMsCount64();
    const query: []const u8 = if (labels) |p| std.mem.span(p) else "";
    var n: u64 = 0;
    for (ev.g_instances.items) |inst| {
        if (inst.paused) continue;
        if (!ev.matchFilterSpan(inst, query, filter)) continue;
        inst.paused = true;
        inst.paused_at_ms = now;
        n += 1;
    }
    return n;
}
pub fn MilesResumeSoundInstances(labels: ?[*:0]const u8, filter: u64) callconv(.winapi) u64 {
    ev.stateLock();
    defer ev.stateUnlock();
    const now = openmiles.getMsCount64();
    const query: []const u8 = if (labels) |p| std.mem.span(p) else "";
    var n: u64 = 0;
    for (ev.g_instances.items) |inst| {
        if (!inst.paused) continue;
        if (!ev.matchFilterSpan(inst, query, filter)) continue;
        inst.paused = false;
        if (now > inst.paused_at_ms) inst.start_ms += now - inst.paused_at_ms;
        n += 1;
    }
    return n;
}
pub fn MilesEnumerateSoundInstances(system: ?*anyopaque, io_next: ?*?*anyopaque, status: i32, labels: ?[*:0]const u8, search_for_id: u64, out_info: ?*anyopaque) callconv(.winapi) i32 {
    _ = system;
    _ = search_for_id;
    const np = io_next orelse return 0;
    ev.stateLock();
    defer ev.stateUnlock();
    // One clock reading serves the scan: each instance is expired inline as
    // visited (one pass per call). Expiry only stamps it COMPLETE; reaping
    // stays with the poll sweeps (MilesGetEventSystemState and siblings), so
    // the list is not compacted under the enumeration.
    const now = openmiles.getMsCount64();
    // matchFilter reads filter 0 as "every status", the SDK's spelling here.
    const filter: u64 = @intCast(@as(u32, @bitCast(status)));
    // The cursor is the instance_id of the last entry handed out, not a
    // position, which compaction would invalidate (the documented walk is
    // enumerate-then-act: a game stops what it enumerated and resumes).
    //
    // instance_id is monotonic and never reused (nextId), and g_instances
    // stays in ascending id order (append on create, ordered removal on
    // free), so the next match past the cursor is the first one the forward
    // scan meets: one pass over the unvisited suffix, not an O(N^2) min-search
    // per call.
    //
    // MSS_FIRST ((HMSSENUM)-1) starts a fresh walk, as in
    // MilesEnumeratePresetPersists. 0 does too: no instance holds id 0
    // (nextId starts at 1).
    const cursor_raw = @intFromPtr(np.*);
    const after_id: u64 = if (cursor_raw == std.math.maxInt(usize) or cursor_raw == 0) 0 else cursor_raw;
    var found: ?*ev.SoundInstance = null;
    // Skip by id before matchFilter (tokenize + glob per label): entries at
    // or before the cursor cannot match again on this walk, so each entry
    // gets one glob attempt per walk, not O(N^2).
    var start: usize = 0;
    if (after_id != 0) {
        var lo: usize = 0;
        var hi: usize = ev.g_instances.items.len;
        while (lo < hi) {
            ev.enumerate_for_test_visits += 1;
            const mid = lo + (hi - lo) / 2;
            if (ev.g_instances.items[mid].instance_id <= after_id) {
                lo = mid + 1;
            } else {
                hi = mid;
            }
        }
        start = lo;
    }
    const query: []const u8 = if (labels) |p| std.mem.span(p) else "";
    for (ev.g_instances.items[start..]) |inst| {
        ev.enumerate_for_test_visits += 1;
        ev.expireInstanceAt(inst, now);
        if (!ev.matchFilterSpan(inst, query, filter)) continue;
        found = inst;
        break;
    }
    const inst = found orelse return 0;
    // The cursor is a pointer, so the id travels as usize, not u64:
    // @ptrFromInt on a 64-bit id does not compile for the shipped 32-bit x86
    // DLL. Ids are sequential from 1, one per instance, so they fit for any
    // real process lifetime and the usize round trip is exact. The bound is
    // checked, not truncated: an outgrown id ends the walk instead of
    // wrapping to an earlier id and repeating entries.
    if (inst.instance_id > std.math.maxInt(usize)) {
        log("MilesEnumerateSoundInstances: instance id {d} does not fit the cursor on this target; ending the walk\n", .{inst.instance_id});
        return 0;
    }
    if (out_info) |oi| {
        const o: *MILESEVENTSOUNDINFO = @ptrCast(@alignCast(oi));
        o.* = .{
            .QueuedID = inst.queued_id,
            .InstanceID = inst.instance_id,
            .EventID = inst.queued_id,
            .UserBuffer = inst.user_buffer,
            .UserBufferLen = inst.user_buffer_len,
            .Status = inst.status,
            .UsedSound = inst.sound_name.ptr,
        };
    }
    np.* = @ptrFromInt(@as(usize, @intCast(inst.instance_id)));
    return 1;
}
pub fn MilesEnumeratePresetPersists(system: ?*anyopaque, io_next: ?*?*anyopaque, out_name: ?*?[*:0]const u8) callconv(.winapi) i32 {
    _ = system;
    const np = io_next orelse return 0;
    ev.stateLock();
    defer ev.stateUnlock();
    const first = @intFromPtr(np.*) == std.math.maxInt(usize) or @intFromPtr(np.*) == 0;
    const idx: usize = if (first) 0 else @intFromPtr(np.*);
    if (idx >= ev.g_persists.items.len) {
        np.* = @ptrFromInt(idx);
        if (out_name) |o| o.* = null;
        return 0;
    }
    if (out_name) |o| o.* = ev.g_persists.items[idx].ptr;
    np.* = @ptrFromInt(idx + 1);
    return 1;
}
pub fn MilesSetSoundStartOffset(instance: usize, offset: i32, is_ms: i32) callconv(.winapi) void {
    ev.stateLock();
    defer ev.stateUnlock();
    // g_instances is id-ordered: exact-id lookup is a binary search.
    var lo: usize = 0;
    var hi: usize = ev.g_instances.items.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const id = ev.g_instances.items[mid].instance_id;
        if (id < instance) {
            lo = mid + 1;
        } else if (id > instance) {
            hi = mid;
        } else {
            ev.setInstanceStartOffsetAt(ev.g_instances.items[mid], openmiles.getMsCount64(), offset, is_ms);
            return;
        }
    }
}
pub fn MilesSetSoundLabelLimits(system: ?*anyopaque, sound_limits: ?[*:0]const u8) callconv(.winapi) i32 {
    _ = system;
    ev.stateLock();
    defer ev.stateUnlock();
    // Return 1: the SDK reports success for an accepted limits string, and a
    // partially applied one is applied. Dropped caps are named in the log and
    // AIL_last_error.
    const dropped = ev.setLimits(if (sound_limits) |p| std.mem.span(p) else "");
    if (dropped > 0) {
        openmiles.setLastErrorFmt("MilesSetSoundLabelLimits: {d} limit entries were malformed and are not enforced", .{dropped});
    }
    return 1;
}

// --- sound banks / events ----------------------------------------------------

pub fn MilesAddSoundBank(filename: ?[*:0]const u8, name: ?[*:0]const u8) callconv(.winapi) ?*anyopaque {
    const fname = std.mem.span(filename orelse return null);
    const image = openmiles.readWholeFile(fname) catch |err| {
        // Same signal as AIL_open_soundbank: a silent null gives the game (and
        // the log) no reason for the failed load.
        log("MilesAddSoundBank: read '{s}' failed ({any})\n", .{ fname, err });
        openmiles.setLastError("Failed to read sound bank file");
        return null;
    };
    defer openmiles.global_allocator.free(image);
    const bank = openmiles.soundbank.loadFromMemory(openmiles.global_allocator, fname, image) catch |err| {
        // Same signal as AIL_open_soundbank: the parse error names which check
        // rejected the bank (NotABank / BadVersion / BadMetaSize / BadAssetTable).
        log("MilesAddSoundBank: parse '{s}' failed ({any})\n", .{ fname, err });
        openmiles.setLastError("Failed to add sound bank");
        return null;
    };
    // `name` is dropped: the bank keeps its file's name (mss.h); a different
    // one neither renames the bank nor fails the load.
    _ = name;
    return @ptrCast(bank);
}
pub fn MilesReleaseSoundBank(bank: ?*anyopaque) callconv(.winapi) i32 {
    const b: *openmiles.Bank = @ptrCast(@alignCast(bank orelse return 0));
    b.deinit();
    return 1;
}
pub fn MilesFindEvent(bank: ?*anyopaque, event_name: ?[*:0]const u8) callconv(.winapi) ?[*]const u8 {
    const b: *openmiles.Bank = @ptrCast(@alignCast(bank orelse return null));
    const name = std.mem.span(event_name orelse return null);
    return b.findEventContents(name);
}
// MilesGetEventLength(name): find the event across loaded banks, locate its first
// start_sound step, and return that sound's playback duration in ms
// (Container_GetEvent -> first start sound -> Container_GetSound.DurationMs).
pub fn MilesGetEventLength(event_name: ?[*:0]const u8) callconv(.winapi) i32 {
    const name = std.mem.span(event_name orelse return 0);
    // Held for the walk: a concurrent release would free the bank metadata
    // the steps are read from.
    const found = openmiles.soundbank.containerFindEventOwned(name) orelse return 0;
    defer found.bank.deinit();
    var walker: ev.StepWalker = undefined;
    walker.init(found.data);
    while (walker.next()) |st| {
        if (st.type != @backingInt(openmiles.event.StepType.start_sound)) continue;
        const sn = st.u.start.soundname;
        const sp = sn.str orelse return 0;
        const full = sp[0..@intCast(@max(sn.len, 0))];
        const cut = std.mem.indexOfScalar(u8, full, ':') orelse full.len;
        // Saturating: the duration is a raw u32 file field; 0x80000000 ms
        // would panic the narrowing cast.
        if (openmiles.soundbank.containerSoundDurationMs(full[0..cut])) |ms| return openmiles.satI32(@floatFromInt(ms));
        return 0;
    }
    return 0;
}
// Human-readable diagnostic dump (mss.h AIL_text_dump_event_system). Mirrors the
// SDK's header lines; the returned buffer is malloc'd for the caller to free.
pub fn MilesTextDumpEventSystem() callconv(.winapi) ?[*:0]u8 {
    ev.stateLock();
    defer ev.stateUnlock();
    var sys_count: i32 = 0;
    var s = ev.g_root;
    while (s) |sys| : (s = sys.next) sys_count += 1;
    _ = ev.expireAndReapInstances(openmiles.getMsCount64());
    var buf: [512]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, "Event System Count: {d}\nSystem #1\nSound Source Count: {d}\nSound Instance Count: {d}\nPersistent Preset Count: {d}\nLoaded Bank Count: {d}\n", .{
        sys_count,
        ev.g_cached.count(),
        ev.g_instances.items.len,
        ev.g_persists.items.len,
        openmiles.soundbank.loadedCount(),
    }) catch |err| {
        openmiles.setLastErrorFmt("Cannot format the event system status ({any})", .{err});
        return null;
    };
    const out: [*]u8 = @ptrCast(std.c.malloc(text.len + 1) orelse {
        openmiles.setLastError("Cannot allocate the event system status");
        return null;
    });
    @memcpy(out[0..text.len], text);
    out[text.len] = 0;
    return @ptrCast(out);
}

// --- callbacks / config (no-op) ----------------------------------------------
//
// The engine's mixer draws no randomness and routes no error reporting, so
// these accept the call and drop the pointer instead of storing a callback
// nothing invokes.

pub fn MilesRegisterRand(_: ?*anyopaque) callconv(.winapi) void {}
pub fn MilesSetEventErrorCallback(_: ?*anyopaque) callconv(.winapi) void {}
pub fn MilesEventSetAuditionFunctions(_: ?*const anyopaque) callconv(.c) void {}
var stored_bank_functions: ?*const anyopaque = null;
pub fn MilesGetBankFunctions() callconv(.winapi) ?*const anyopaque {
    return @atomicLoad(?*const anyopaque, &stored_bank_functions, .acquire);
}
pub fn MilesSetBankFunctions(functions: ?*const anyopaque) callconv(.winapi) void {
    _ = @atomicRmw(?*const anyopaque, &stored_bank_functions, .Xchg, functions, .acq_rel);
}
pub fn MilesUseTelemetry(_: ?*anyopaque) callconv(.winapi) void {}
pub fn MilesUseTmLite(_: ?*anyopaque) callconv(.winapi) void {}

// --- async file I/O (stub) --------------------------------------------------
//
// Startup reports success to satisfy a game's bracket call; nothing reads the
// state. MilesAsyncFileRead returns 0 (failed) for every request.

pub fn MilesAsyncStartup() callconv(.winapi) i32 {
    return 1;
}
pub fn MilesAsyncShutdown() callconv(.winapi) i32 {
    return 1;
}
pub fn MilesAsyncFileRead(_: ?*anyopaque) callconv(.winapi) i32 {
    return 0;
}
pub fn MilesAsyncFileCancel(_: ?*anyopaque) callconv(.winapi) i32 {
    return 0;
}
pub fn MilesAsyncFileStatus(_: ?*anyopaque, _: u32) callconv(.winapi) i32 {
    return 0;
}
pub fn MilesAsyncSetPaused(_: i32) callconv(.winapi) void {}
pub fn MilesRequeueAsyncs() callconv(.winapi) void {}

// --- v8 ABI variants ---------------------------------------------------------
// v8 had a single-global-system Miles API: several calls lacked v9's
// HEVENTSYSTEM context, AddSoundBank lacked the name argument, the
// sound-instance ID was U32 (U64 in v9), and StartupEventSystem carried an
// extra trailing slot. These variants match the v8 decorations and forward to
// the v9 implementations.
//
// Exception: no export entry routes to MilesStartupEventSystem_v8 (a v8 build
// emits the @16 form); it is callable internally and from tests only.
pub fn MilesStartupEventSystem_v8(driver: ?*anyopaque, command_buf_len: i32, memory_buf: ?[*]u8, memory_len: i32, extra: i32) callconv(.winapi) ?*anyopaque {
    _ = extra;
    return MilesStartupEventSystem(driver, command_buf_len, memory_buf, memory_len);
}
pub fn MilesAddSoundBank_v8(filename: ?[*:0]const u8) callconv(.winapi) ?*anyopaque {
    return MilesAddSoundBank(filename, null);
}
pub fn MilesGetEventSystemState_v8(state: ?*MILESEVENTSTATE) callconv(.winapi) void {
    MilesGetEventSystemState(null, state);
}
pub fn MilesSetSoundLabelLimits_v8(sound_limits: ?[*:0]const u8) callconv(.winapi) i32 {
    return MilesSetSoundLabelLimits(null, sound_limits);
}
pub fn MilesEnumeratePresetPersists_v8(io_next: ?*?*anyopaque, out_name: ?*?[*:0]const u8) callconv(.winapi) i32 {
    return MilesEnumeratePresetPersists(null, io_next, out_name);
}
pub fn MilesEnumerateSoundInstances_v8(system: ?*anyopaque, io_next: ?*?*anyopaque, status: i32, labels: ?[*:0]const u8, search_for_id: u32, out_info: ?*anyopaque) callconv(.winapi) i32 {
    return MilesEnumerateSoundInstances(system, io_next, status, labels, search_for_id, out_info);
}
