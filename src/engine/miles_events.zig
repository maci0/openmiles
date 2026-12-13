//! The Miles* 9.x event system behind the `Miles*` C ABI in `api/miles.zig`
//! (that file holds wrappers, this one the behavior).
//!
//! Holds the event-system list and its per-system variable tables, the
//! tracked sound instances, and the cache / persist / per-label limit
//! registries the `cache_sounds`, `purge_sounds`, `persist` and `set_limits`
//! event steps maintain. `engine/event.zig` decodes an event string into
//! steps; this module walks them and keeps the state they mutate, including
//! the pending-enqueue builder tokens the AIL_* command-queue ABI in
//! api/v9.zig delegates here. The AIL_* ABI reaches the decoder directly,
//! the Miles* ABI through `enqueueParse`.

const std = @import("std");
// Leaf imports, not the root hub: the error setters come from their utils
// owner (asi.zig/filter.zig pattern), and getMsCount64 from the clock leaf
// (its elapsed-since-startup base lives there with the virtual-clock
// installs that re-base it), so this file does not pull in the hub that
// re-exports it.
// io is the single-threaded global, as in input.zig.
const clock_leaf = @import("../utils/clock.zig");
const error_state = @import("../utils/error_state.zig");
const io: std.Io = std.Io.Threaded.global_single_threaded.io();
const log = @import("../utils/logger.zig").log;
const textkey = @import("../utils/textkey.zig");
const event_mod = @import("event.zig");
const soundbank = @import("soundbank.zig");
const alloc_mod = @import("../utils/allocator.zig");
const limits = @import("../utils/limits.zig");

// MILESEVENT_ENQUEUE_* flags (mss.h).
pub const ENQUEUE_FREE_EVENT: i32 = 0x2;

// MILESEVENTSOUNDSTATUS states (mss.h): one bit each, so the backing
// values double as the enumerate/stop filter mask bits; an instance is in
// exactly one state, held as the enum, never a bare bitmask word. The
// STATUS_* spellings stay as the mask values other callers compare against.
pub const MilesSoundStatus = enum(i32) {
    pending = 0x1, // MILESEVENTSOUNDSTATUS_PENDING
    playing = 0x2, // MILESEVENTSOUNDSTATUS_PLAYING
    complete = 0x4, // MILESEVENTSOUNDSTATUS_COMPLETE
};

pub const STATUS_PENDING: i32 = @backingInt(MilesSoundStatus.pending);
pub const STATUS_PLAYING: i32 = @backingInt(MilesSoundStatus.playing);
pub const STATUS_COMPLETE: i32 = @backingInt(MilesSoundStatus.complete);

/// Hard bound on tracked sound instances. COMPLETE entries are reaped on
/// creation and on the poll paths, but PENDING entries never expire: a game
/// that enqueues without beginning/completing its queue (or starts sounds
/// directly) would grow g_instances, two owned strings per entry, without
/// bound. At the cap the oldest instance is evicted, like the per-label limit
/// eviction, so the newest sound is never refused. The figure sits well above
/// any concurrent-sound count a game legitimately enumerates.
pub const max_tracked_instances: usize = 4096;

/// Hard bound on systems in the g_root list. MilesAddEventSystem appends
/// one per call and only MilesShutdownEventSystem frees them, so an
/// add-without-shutdown loop must stop here; a real game adds one per
/// driver.
pub const max_event_systems: usize = 64;

/// Hard bound on distinct variable names per event system. Names are
/// game-supplied and removed only at shutdown, so an unbounded table grows one
/// owned key plus hash entry per distinct name. Real scripts declare tens;
/// past the cap a new name is refused and logged, while updates to stored
/// names keep working.
const max_vars_per_system: usize = 4096;

// One tracked sound instance. The miniaudio mixer is not wired to the event VM
// yet, so instances progress by the sound's bank duration, not playback:
// enough for game logic that gates on whether a queued sound still plays.
pub const SoundInstance = struct {
    queued_id: u64,
    instance_id: u64,
    status: MilesSoundStatus,
    start_ms: u64,
    duration_ms: u32,
    sound_name: [:0]u8, // owned
    labels: [:0]u8, // owned (comma/space-separated)
    user_buffer: ?*anyopaque,
    user_buffer_len: i32,
    // A paused instance keeps its lifecycle status (MSS has no PAUSED bit) but
    // stops accruing time: pause stamps the reading, resume moves start_ms
    // forward by the gap, so the sweep's expiry rule cannot expire it.
    paused: bool = false,
    paused_at_ms: u64 = 0,
    // Set while the instance is a selected eviction victim, so compaction
    // tests a field instead of scanning the victim list per instance.
    evict_mark: bool = false,
};

// Case-insensitive glob with '*' (any run) and '?' (one character).
// Each loop step charges `enumerate_for_test_visits`, star retries,
// '?' continuation skips and the trailing-star skip included: charging
// only the attempt (see
// `labelMatch`) let a glob body that rescans per retry pass the
// enumeration perf gate on its short test labels, where the retry cost
// is invisible whatever its shape on a long label.
fn isAsciiBytes(s: []const u8) bool {
    for (s) |c| if (c >= 0x80) return false;
    return true;
}

// Case-insensitive glob by identity key: fold pattern and text as whole
// strings (full case folding plus NFC, via textkey), then run the byte
// glob over the folded forms, so a decomposed spelling matches the
// precomposed text and accented capitals match their small forms, as the
// label dedup and limit paths already agree. Folding whole strings (not
// code point by code point) is what lets a combining sequence compose
// before it is matched. '*' and '?' are ASCII and fold to themselves, and
// no code point folds to either, so folding introduces no wildcards.
// Pure-ASCII inputs take the byte glob directly, allocation-free and
// unchanged. Invalid UTF-8 folds to its raw bytes, so the byte glob sees
// the same legacy bytes as before.
fn globMatch(pat: []const u8, text: []const u8) bool {
    if (isAsciiBytes(pat) and isAsciiBytes(text)) return globMatchBytes(pat, text);
    const stack_cap: usize = 512;
    if (pat.len <= stack_cap and text.len <= stack_cap) {
        var pbuf: [stack_cap]u8 = undefined;
        var tbuf: [stack_cap]u8 = undefined;
        if (textkey.writeFoldedIfFits(&pbuf, pat)) |fp| {
            if (textkey.writeFoldedIfFits(&tbuf, text)) |ft| return globMatchBytes(fp, ft);
        }
    }
    const alloc = std.heap.page_allocator;
    const fp = textkey.allocFolded(alloc, pat) catch return globMatchBytes(pat, text);
    defer alloc.free(fp);
    const ft = textkey.allocFolded(alloc, text) catch return globMatchBytes(pat, text);
    defer alloc.free(ft);
    return globMatchBytes(fp, ft);
}

fn globMatchBytes(pat: []const u8, text: []const u8) bool {
    var pi: usize = 0;
    var ti: usize = 0;
    var star: ?usize = null;
    // Index in `pat` of the byte after the recorded '*', kept with the
    // '*' so the retry target needs no recomputation.
    var star_next: usize = 0;
    var star_ti: usize = 0;
    // Lowered pattern byte at `pi`, computed once per position: the
    // star-retry path returns to the same byte after each failed
    // attempt, so re-lowering it per attempt rescanned the same pair.
    var pat_lower: u8 = if (pat.len > 0) std.ascii.toLower(pat[0]) else 0;
    // Each loop step is charged below, retries included, so a body that
    // rescans text per retry moves the counter on either path out of a
    // star (see the perf gate's long-label walk).
    while (ti < text.len) {
        enumerate_for_test_visits += 1;
        if (pi < pat.len and pat[pi] == '*') {
            star = pi;
            star_next = pi + 1;
            star_ti = ti;
            pi += 1;
            if (pi < pat.len) pat_lower = std.ascii.toLower(pat[pi]);
        } else if (star != null and pi < pat.len and pi == star_next and pat_lower != '?' and pat_lower != '*') {
            // Retry after a '*': find the next text position (at a
            // character boundary, as '?' requires) whose lowered byte
            // equals the lowered pattern byte, hoisted above so a retry
            // does not re-lower the same pattern byte per attempt. The
            // scan stops at the first continuation byte: a retry start
            // is never mid-character, and the per-byte path resumes
            // there on the next step.
            const want = pat_lower;
            var matched = false;
            if (text[ti] & 0xC0 != 0x80 and std.ascii.toLower(text[ti]) == want) {
                matched = true;
            } else {
                var scan = ti + 1;
                // Stay on character boundaries: stop before a
                // continuation byte and let the per-byte path take it
                // (the retry only advances one character).
                while (scan < text.len and text[scan] & 0xC0 != 0x80) : (scan += 1) {
                    enumerate_for_test_visits += 1;
                    if (std.ascii.toLower(text[scan]) == want) {
                        matched = true;
                        break;
                    }
                }
                ti = scan;
                if (!matched) {
                    // No boundary match in this run: the anchor moves to
                    // the run's end (every boundary in it mismatched the
                    // pattern byte), and the next step resumes past the
                    // continuation byte the scan stopped at.
                    star_ti = ti;
                    continue;
                }
            }
            if (matched) {
                // One byte consumed, as the per-byte path consumed it:
                // a multi-byte character's remaining pattern bytes match
                // its remaining text bytes on the next steps.
                pi += 1;
                ti += 1;
                if (pi < pat.len) pat_lower = std.ascii.toLower(pat[pi]);
                continue;
            }
        } else {
            if (pi >= pat.len) {
                if (star == null) return false;
                // Pattern exhausted with text left: retry the suffix
                // after the star from the next anchor character, as the
                // mismatch path below does. An empty suffix (the star
                // ends the pattern) absorbs the rest.
                pi = star_next;
                if (pi >= pat.len) return true;
                star_ti += 1;
                while (star_ti < text.len and text[star_ti] & 0xC0 == 0x80) : (star_ti += 1) {
                    enumerate_for_test_visits += 1;
                }
                ti = star_ti;
                pat_lower = std.ascii.toLower(pat[pi]);
                continue;
            }
            if (pat[pi] == '?') {
                pi += 1;
                ti += 1;
                while (ti < text.len and text[ti] & 0xC0 == 0x80) : (ti += 1) {
                    enumerate_for_test_visits += 1;
                }
                if (pi < pat.len) pat_lower = std.ascii.toLower(pat[pi]);
            } else if (pat_lower == std.ascii.toLower(text[ti])) {
                pi += 1;
                ti += 1;
                if (pi < pat.len) pat_lower = std.ascii.toLower(pat[pi]);
            } else if (star) |_| {
                // Retry: restart the pattern after the star one
                // character past the anchor, at a character boundary.
                pi = star_next;
                star_ti += 1;
                while (star_ti < text.len and text[star_ti] & 0xC0 == 0x80) : (star_ti += 1) {
                    enumerate_for_test_visits += 1;
                }
                ti = star_ti;
                if (pi < pat.len) pat_lower = std.ascii.toLower(pat[pi]);
            } else return false;
        }
    }
    while (pi < pat.len and pat[pi] == '*') : (pi += 1) {
        // The tail skip charges one step per star, like the main loop:
        // it is the whole match on empty text, so leaving it uncharged
        // passes a tail-walking shape the perf gate uncounted.
        enumerate_for_test_visits += 1;
    }
    return pi == pat.len;
}

// An instance matches the label query if the query is empty (match all) or any
// comma/space-separated query term globs onto any of its labels. (The SDK's
// comma-list wildcard grammar in mileseventsupport.cpp is richer; this
// token-glob covers the common stop/enumerate-by-label case and beats
// ignoring labels.)
fn labelMatchSpan(labels: []const u8, q: []const u8) bool {
    if (q.len == 0) return true;
    if (labels.len == 0) return false;
    // Charge this entry's tokenize scans (query span plus labels scan):
    // both run per visited entry, so a shape that grows them (a longer
    // query re-spanned per entry) must move the counter, not hide inside
    // the visit charge below.
    enumerate_for_test_visits += q.len + labels.len;

    // Tokenize labels into a stack cache once per entry, then glob each
    // query term against the cached spans: the previous per-term tokenize
    // rescanned the labels string per term (and per label glob). Labels
    // are short (a few dozen bytes; instances bounded at
    // max_tracked_instances), so 8 spans stacked allocation-free cover
    // the common case; overflow (9+ labels) falls back to the per-term
    // tokenize, still correct, only slower on that rare shape.
    const label_scratch_cap: usize = 8;
    var cached_labels: [label_scratch_cap][]const u8 = undefined;
    var cached_len: usize = 0;
    var cached_full = false;
    {
        var lit = std.mem.tokenizeAny(u8, labels, ", ");
        while (lit.next()) |lbl| {
            if (cached_len >= label_scratch_cap) {
                cached_full = true;
                break;
            }
            cached_labels[cached_len] = lbl;
            cached_len += 1;
        }
    }
    if (!cached_full) {
        if (cached_len == 0) return false;
        // One labels-tokenize sweep (charged above as labels.len) plus
        // one charge per glob attempt below. Query tokenize charges
        // q.len once above; glob steps charge inside globMatch.
        var qit = std.mem.tokenizeAny(u8, q, ", ");
        while (qit.next()) |qterm| {
            for (cached_labels[0..cached_len]) |lbl| {
                enumerate_for_test_visits += 1;
                if (globMatch(qterm, lbl)) return true;
            }
        }
        return false;
    }
    // Overflow (9+ labels): per-term tokenize fallback.
    var qit2 = std.mem.tokenizeAny(u8, q, ", ");
    while (qit2.next()) |qterm| {
        var lit = std.mem.tokenizeAny(u8, labels, ", ");
        while (lit.next()) |lbl| {
            enumerate_for_test_visits += 1;
            if (globMatch(qterm, lbl)) return true;
        }
    }
    return false;
}

// The event-system state below (instances, id counter, cache, persists, label
// limits, the system list and its variable tables) is process-global and
// reachable from Miles entry points a game may call from any thread: the SDK
// enumerates-then-acts from the main loop while a worker enqueues events (the
// split root.zig's atomic "current driver" slots assume). No container is
// safe under that: ArrayListUnmanaged append and StringHashMap put write a
// length and capacity beside their storage, so two threads corrupt the heap;
// nextId is a read-modify-write, so two instances share an id and the
// resumable enumerate skips and repeats entries; the system list walk reads a
// half-linked list and returns a freed system. One lock covers all of it.
//
// Lock order: this lock is outermost. The bank container duration/event
// lookups below take soundbank's registry lock, and soundbank never calls
// back here, so the order cannot cycle. It is the only lock this file takes,
// and no public entry point is called while it is held.
var state_mutex: std.Io.Mutex = .init;

/// Work units done by `MilesEnumerateSoundInstances` since it was last
/// reset: one per binary-search probe past the cursor, one per entry the
/// scan visits, one per `globMatch` attempt `labelMatch` runs for a
/// visited entry plus one per `globMatch` loop step (star retries and
/// '?' continuation skips and the trailing-star skip included), plus
/// the query bytes `labelMatch` spans per visited entry and one
/// labels-tokenize sweep (`labels.len`) per visited entry.
/// Test-only work counter: it lets a test fail when enumeration
/// rescans entries at or before the walk cursor, whatever path rescans
/// them, and when the per-entry label work itself grows (e.g.
/// re-tokenizing the query per entry is charged here, not hidden inside
/// a visit; a glob body that rescans per retry on a long label moves
/// the step charge, not only the attempt). `labelMatch` tokenizes
/// labels once per entry into a stack cache (8 spans; per-term tokenize
/// only past that), so its sweep charges once per entry. It runs on more
/// than enumeration (stop/pause/resume share it), so the counter also
/// moves there where nobody reads it. Incremented under `stateLock`;
/// production code never reads it. `globMatch` itself also runs
/// outside enumeration (its own unit tests), where the charge is
/// unread.
pub var enumerate_for_test_visits: usize = 0;

pub fn stateLock() void {
    state_mutex.lockUncancelable(io);
}
pub fn stateUnlock() void {
    state_mutex.unlock(io);
}

pub var g_instances: std.ArrayListUnmanaged(*SoundInstance) = .empty;
var g_next_id: u64 = 1;

// g_instances is sorted by instance_id: createInstance appends monotonic ids
// and every removal preserves order. MilesEnumerateSoundInstances relies on
// that to find the entry past its cursor in one forward scan.
//
// Sounds cached by cache_sounds steps (deduped), reported as
// MILESEVENTSTATE.LoadedSoundCount, removed by purge_sounds steps. Keyed
// case-insensitively like the bank container (soundbank's name index is
// lowercased), so cache_sounds("KICK") and purge_sounds("KICK") match.

// Every name-keyed registry here keys a hash map on the owned lowercased name,
// like the bank's name index (soundbank.zig). g_persists is an ordered array
// because MilesEnumeratePresetPersists walks it by position; a hash index
// beside it (g_persist_index) makes dedup O(1) instead of an O(n) scan per
// persist, which is O(n^2) at the cap (65536 entries a crafted bank can fill).

// A lowercased probe key, in a stack buffer when the name fits, else on the
// heap (like the bank's index probe). Filled in place: `key` points into the
// NameKey, so the NameKey must outlive the probe and not be returned by value.
const NameKey = struct {
    buf: [128]u8 = undefined,
    key: []const u8 = "",
    heap: ?[]u8 = null,

    fn init(self: *NameKey, name: []const u8) void {
        self.* = .{};
        if (textkey.writeFoldedIfFits(&self.buf, name)) |key| {
            self.key = key;
            return;
        }
        // Too long for the stack. A failed copy leaves the key empty, so the
        // name reads as absent (as after a failed insert). Log it: otherwise
        // an OOM miss is indistinguishable from a name never registered.
        const dup = textkey.allocFolded(alloc_mod.global_allocator, name) catch |err| {
            log("MilesEvents: cannot copy the probe key for a {d}-byte name ({any}); it reads as absent\n", .{ name.len, err });
            return;
        };
        self.heap = dup;
        self.key = dup;
    }

    fn deinit(self: *NameKey) void {
        if (self.heap) |h| alloc_mod.global_allocator.free(h);
    }
};

/// An owned folded copy of `name`, for a registry key.
fn lowerDupe(name: []const u8) ?[]u8 {
    return textkey.allocFolded(alloc_mod.global_allocator, name) catch |err| {
        log("MilesEvents: cannot copy registry key '{s}' ({any}); the entry is not stored\n", .{ name, err });
        return null;
    };
}

/// Hard bounds on the four name registries below. Each entry owns a copy of a
/// name from an event string or a game limits/variable call, and none expires:
/// without a ceiling a crafted bank's cache_sounds/persist/set_limits steps
/// (or distinct variable names) grow memory one copy per name, the growth
/// max_tracked_instances stops for instances. The figures sit far above what
/// a real bank declares (its sound count bounds its cache list); they exist
/// so file content cannot exhaust memory.
const max_cached_sounds: usize = 65536;
const max_persisted_count: usize = 65536;
const max_label_limits: usize = 65536;
const max_event_variables: usize = 65536;

pub var g_cached: std.StringHashMapUnmanaged(void) = .empty;

fn cacheAdd(name: []const u8) void {
    if (name.len == 0) return;
    var probe: NameKey = undefined;
    probe.init(name);
    defer probe.deinit();
    if (g_cached.contains(probe.key)) return;
    // Past the cap, evict an arbitrary entry (hash order; the map keeps no
    // insertion order) rather than refuse the newest, so LoadedSoundCount
    // stays at the cap and the sound just cached reports loaded.
    while (g_cached.count() >= max_cached_sounds) {
        var it = g_cached.keyIterator();
        const victim = it.next() orelse break;
        if (g_cached.fetchRemove(victim.*)) |kv| alloc_mod.global_allocator.free(kv.key);
    }
    const key = lowerDupe(name) orelse return;
    g_cached.put(alloc_mod.global_allocator, key, {}) catch |err| {
        log("MilesEvents: cannot cache name '{s}' ({any}); it is not cached\n", .{ name, err });
        alloc_mod.global_allocator.free(key);
    };
}
fn cacheRemove(name: []const u8) void {
    var probe: NameKey = undefined;
    probe.init(name);
    defer probe.deinit();
    if (g_cached.fetchRemove(probe.key)) |kv| {
        alloc_mod.global_allocator.free(kv.key);
    }
}
pub fn cacheClear() void {
    var it = g_cached.keyIterator();
    while (it.next()) |k| alloc_mod.global_allocator.free(k.*);
    g_cached.deinit(alloc_mod.global_allocator);
    g_cached = .empty;
}

// Persisted presets (persist event steps); enumerated by MilesEnumeratePresetPersists
// and counted in MILESEVENTSTATE.PersistCount. Keyed (deduped) by persist name.
pub var g_persists: std.ArrayListUnmanaged([:0]u8) = .empty;
// Dedup index over g_persists, keyed on an owned lowercased copy per entry
// (the array keeps the verbatim name for enumeration). Entries leave only
// via persistClear, so the index never needs removal bookkeeping there.
var g_persist_index: std.StringHashMapUnmanaged(void) = .empty;

fn persistAdd(name: []const u8) void {
    if (name.len == 0) return;
    // Case-blind like every registry here (see NameKey): "Menu" and "menu"
    // are one preset, counted and enumerated once. The probe lowercases into
    // a stack buffer, so the common short-name dedup allocates nothing.
    var probe: NameKey = undefined;
    probe.init(name);
    defer probe.deinit();
    if (probe.key.len == 0) return;
    if (g_persist_index.contains(probe.key)) return;
    // Refused, not evicted: MilesEnumeratePresetPersists walks by position,
    // so dropping the head would renumber entries under a walk in progress.
    if (g_persists.items.len >= max_persisted_count) {
        log("MilesEvents: persist cap ({d}) reached; '{s}' is not recorded\n", .{ max_persisted_count, name });
        return;
    }
    const key = lowerDupe(probe.key) orelse return;
    // Index first: a failed append rolls the index entry back out, so the two
    // stores never disagree on what is recorded.
    g_persist_index.put(alloc_mod.global_allocator, key, {}) catch |err| {
        log("MilesEvents: cannot record persist '{s}' ({any}); the persist is not recorded\n", .{ name, err });
        alloc_mod.global_allocator.free(key);
        return;
    };
    errdefer if (g_persist_index.fetchRemove(key)) |kv| alloc_mod.global_allocator.free(kv.key);
    // `dup` stays verbatim for enumeration ("SAVE1" enumerates as given,
    // dedups as "save1"); the index key above is the lowercased copy it owns.
    const dup = alloc_mod.global_allocator.dupeSentinel(u8, name, 0) catch |err| {
        log("MilesEvents: cannot copy persist name '{s}' ({any}); the persist is not recorded\n", .{ name, err });
        return;
    };
    g_persists.append(alloc_mod.global_allocator, dup) catch |err| {
        log("MilesEvents: cannot record persist '{s}' ({any}); the persist is not recorded\n", .{ name, err });
        alloc_mod.global_allocator.free(dup);
    };
}
pub fn persistClear() void {
    for (g_persists.items) |n| alloc_mod.global_allocator.free(n);
    // deinit, not clearRetainingCapacity: the backing array at the 65536
    // ceiling (512 KiB of pointers) must not outlive the cleared state
    // until the next persist grows it again; `g_instances` clears the
    // same way in shutdownAllSystems.
    g_persists.deinit(alloc_mod.global_allocator);
    g_persists = .empty;
    var it = g_persist_index.keyIterator();
    while (it.next()) |k| alloc_mod.global_allocator.free(k.*);
    g_persist_index.deinit(alloc_mod.global_allocator);
    g_persist_index = .empty;
}

// Per-label concurrent-sound caps (MilesSetSoundLabelLimits / set_limits steps).
// Format: "label count:label2 count2" (mss.h). A new sound must fit under the
// cap of every label it carries; the oldest matching instance is evicted to
// make room. Keyed on the owned lowercased label (see NameKey), count as value.
var g_limits: std.StringHashMapUnmanaged(u32) = .empty;

pub fn limitsClear() void {
    var it = g_limits.keyIterator();
    while (it.next()) |k| alloc_mod.global_allocator.free(k.*);
    g_limits.deinit(alloc_mod.global_allocator);
    g_limits = .empty;
}
/// Install the per-label concurrent-sound caps from `"label count:label2 count2"`.
/// Returns the dropped entries, each named in the log. The caller reports a
/// failure from this: an uninstalled cap leaves sound instances unbounded, so
/// reporting "applied" for an unparsed string is worse than saying nothing.
pub fn setLimits(limits_str: []const u8) u32 {
    limitsClear();
    var dropped: u32 = 0;
    var it = std.mem.tokenizeScalar(u8, limits_str, ':');
    while (it.next()) |entry| {
        var pit = std.mem.tokenizeAny(u8, entry, " \t");
        const label = pit.next() orelse {
            // An empty segment is a trailing separator, not a malformed entry:
            // nothing is dropped.
            if (entry.len == 0) continue;
            log("MilesSetSoundLabelLimits: entry '{s}' names no label; the cap is not applied\n", .{entry});
            dropped += 1;
            continue;
        };
        const count_s = pit.next() orelse {
            log("MilesSetSoundLabelLimits: entry '{s}' names no count for label '{s}'; the cap is not applied\n", .{ entry, label });
            dropped += 1;
            continue;
        };
        const count = std.fmt.parseInt(u32, count_s, 10) catch |err| {
            log("MilesSetSoundLabelLimits: count '{s}' for label '{s}' is not a number ({any}); the cap is not applied\n", .{ count_s, label, err });
            dropped += 1;
            continue;
        };
        // A repeated label is one entry, last count wins. put() on an owned
        // name keeps the stored key and drops the passed one, so the dupe
        // must be freed or every repeat leaks a name copy per set_limits step.
        var probe: NameKey = undefined;
        probe.init(label);
        defer probe.deinit();
        if (g_limits.getPtr(probe.key)) |slot| {
            slot.* = count;
            continue;
        }
        if (g_limits.count() >= max_label_limits) {
            log("MilesSetSoundLabelLimits: label cap ({d}) reached; the cap for label '{s}' is not applied\n", .{ max_label_limits, label });
            dropped += 1;
            continue;
        }
        const key = lowerDupe(probe.key) orelse {
            log("MilesSetSoundLabelLimits: cannot copy the name of label '{s}'; the cap is not applied\n", .{label});
            dropped += 1;
            continue;
        };
        g_limits.put(alloc_mod.global_allocator, key, count) catch |err| {
            alloc_mod.global_allocator.free(key);
            log("MilesSetSoundLabelLimits: cannot store the cap for label '{s}' ({any}); the cap is not applied\n", .{ label, err });
            dropped += 1;
        };
    }
    return dropped;
}
fn limitFor(label: []const u8) ?u32 {
    var probe: NameKey = undefined;
    probe.init(label);
    defer probe.deinit();
    return g_limits.get(probe.key);
}
fn instanceHasLabel(inst: *const SoundInstance, label: []const u8) bool {
    var lit = std.mem.tokenizeAny(u8, inst.labels, ", ");
    while (lit.next()) |lbl| {
        if (textkey.eqlFolded(lbl, label)) return true;
    }
    return false;
}
// Evict the oldest instances carrying `label` until a slot is free under `lim`
// (a cap of 0 evicts every one of them).
fn compactEvictMarked() void {
    // One pass testing the mark (a victim-identity check is O(N·V)), never
    // re-tokenizing labels. The write cursor never passes the read cursor,
    // so in-place compaction is safe and keeps survivors id-ordered.
    var w: usize = 0;
    for (g_instances.items) |inst| {
        if (inst.evict_mark) {
            destroyInstance(inst);
            continue;
        }
        g_instances.items[w] = inst;
        w += 1;
    }
    g_instances.shrinkRetainingCapacity(w);
}

fn evictOldestWithLabel(label: []const u8, lim: u32) void {
    const cap: usize = lim;
    // Victims are the first `matched - cap + 1` matches (all when cap <= 1,
    // none when matched < cap), freeing one slot for the new sound. A match
    // is a victim iff at least cap-1 matches follow it, so a ring of the last
    // cap-1 matches marks each match it pushes out: one label scan, no
    // allocation, even in the steady state where every start-sound step of a
    // capped sound evicts one.
    if (cap <= 1) {
        var any = false;
        for (g_instances.items) |inst| {
            if (!instanceHasLabel(inst, label)) continue;
            inst.evict_mark = true;
            any = true;
        }
        if (any) compactEvictMarked();
        return;
    }
    const ring_cap = cap - 1;
    if (ring_cap <= 64) {
        var ring: [64]*SoundInstance = undefined;
        var ring_len: usize = 0;
        var ring_head: usize = 0;
        var any = false;
        for (g_instances.items) |inst| {
            if (!instanceHasLabel(inst, label)) continue;
            if (ring_len < ring_cap) {
                ring[ring_head + ring_len] = inst;
                ring_len += 1;
            } else {
                // The ring's oldest has cap-1 matches behind it: a victim
                // whatever the final count.
                ring[ring_head].evict_mark = true;
                any = true;
                ring[ring_head] = inst;
                ring_head += 1;
                if (ring_head == ring_cap) ring_head = 0;
            }
        }
        if (any) compactEvictMarked();
        return;
    }
    // A cap past the stack ring: count first (under cap: one scan, no
    // allocation), then mark the victim prefix on a second scan.
    var matched: usize = 0;
    for (g_instances.items) |inst| {
        if (instanceHasLabel(inst, label)) matched += 1;
    }
    if (matched < cap) return;
    var victims_left = matched - cap + 1;
    for (g_instances.items) |inst| {
        if (victims_left == 0) break;
        if (!instanceHasLabel(inst, label)) continue;
        inst.evict_mark = true;
        victims_left -= 1;
    }
    compactEvictMarked();
}
// Make room under each limited label of a new sound before it is added.
// One walk over g_instances for every limited label: each instance's labels
// are tokenized once and matched against every cap, the per-label victim
// rings (same rule as evictOldestWithLabel: oldest by list order, which is
// id order) mark victims, and a single compaction destroys them. The old
// per-label loop re-walked the list and re-tokenized every instance's labels
// once per label, O(L*N*T) for L labels, N instances, T tokens. A cap of 0
// or 1 marks every match, so it needs no ring entry.
fn enforceLimits(labels_in: []const u8) void {
    // Collect this sound's limited labels. Dedup case-insensitively: a
    // repeated label would otherwise double-count the same cap.
    var caps: [16]struct { label: []const u8, lim: u32 } = undefined;
    var ncaps: usize = 0;
    var overflow = false;
    var lit = std.mem.tokenizeAny(u8, labels_in, ", ");
    while (lit.next()) |lbl| {
        const lim = limitFor(lbl) orelse continue;
        for (caps[0..ncaps]) |c| {
            if (textkey.eqlFolded(c.label, lbl)) break;
        } else {
            if (ncaps < caps.len) {
                caps[ncaps] = .{ .label = lbl, .lim = lim };
                ncaps += 1;
            } else {
                overflow = true;
            }
        }
    }
    if (overflow) {
        // Past the stack budget: keep the original per-label path. A sound
        // naming 16+ limited labels is far outside real banks.
        var lit2 = std.mem.tokenizeAny(u8, labels_in, ", ");
        while (lit2.next()) |lbl| {
            const lim = limitFor(lbl) orelse continue;
            evictOldestWithLabel(lbl, lim);
        }
        return;
    }
    if (ncaps == 0) return;
    if (ncaps == 1) {
        evictOldestWithLabel(caps[0].label, caps[0].lim);
        return;
    }
    // Per-cap ring of the last lim-1 matches (lim > 1 only), stack bound.
    const ring_max = 64;
    var rings: [16][64]*SoundInstance = undefined;
    var ring_len: [16]usize = @splat(0);
    var ring_head: [16]usize = @splat(0);
    var matched: [16]usize = @splat(0);
    var any = false;
    for (g_instances.items) |inst| {
        var ilit = std.mem.tokenizeAny(u8, inst.labels, ", ");
        while (ilit.next()) |ilbl| {
            for (caps[0..ncaps], 0..) |c, ci| {
                if (!textkey.eqlFolded(ilbl, c.label)) continue;
                matched[ci] += 1;
                if (c.lim <= 1) {
                    inst.evict_mark = true;
                    any = true;
                    continue;
                }
                const ring_cap = @min(@as(usize, c.lim) - 1, ring_max);
                if (c.lim - 1 > ring_max) continue; // large cap: counted below
                if (ring_len[ci] < ring_cap) {
                    rings[ci][ring_head[ci] + ring_len[ci]] = inst;
                    ring_len[ci] += 1;
                } else {
                    rings[ci][ring_head[ci]].evict_mark = true;
                    any = true;
                    rings[ci][ring_head[ci]] = inst;
                    ring_head[ci] += 1;
                    if (ring_head[ci] == ring_cap) ring_head[ci] = 0;
                }
                break;
            }
        }
    }
    // Large caps (> 64 victims kept) cannot use the stack ring: fall back to
    // count-then-mark for those labels only, still before compaction.
    for (caps[0..ncaps], 0..) |c, ci| {
        if (c.lim <= 65) continue;
        if (matched[ci] < c.lim) continue;
        var victims_left = matched[ci] - c.lim + 1;
        for (g_instances.items) |inst| {
            if (victims_left == 0) break;
            if (inst.evict_mark) continue;
            if (!instanceHasLabel(inst, c.label)) continue;
            inst.evict_mark = true;
            any = true;
            victims_left -= 1;
        }
    }
    if (any) compactEvictMarked();
}
// Apply a cache/purge step's namelist (built by the decoder) to the cache set.
fn applyCacheStep(load: anytype, add: bool) void {
    const list = load.namelist orelse return;
    const n: usize = @intCast(@max(load.namecount, 0));
    var k: usize = 0;
    while (k < n) : (k += 1) {
        const p = list[k] orelse continue;
        const name = limits.boundedCString(@ptrCast(p), limits.max_caller_string_bytes) orelse continue;
        if (add) cacheAdd(name) else cacheRemove(name);
    }
}

pub fn nextId() u64 {
    const id = g_next_id;
    // Saturating: a wrap to 0 would reuse ids the enumeration treats as
    // "already walked" (cursor 0) and alias a live instance.
    g_next_id +|= 1;
    return id;
}

/// Seek one instance to `offset` (ms when `is_ms`, else samples at the
/// nominal 44.1 kHz rate). The start origin moves so the next expiry sweep
/// reads elapsed == offset; a paused instance keeps its paused span credited.
/// Unknown ids are the caller's no-op.
pub fn setInstanceStartOffsetAt(inst: *SoundInstance, now: u64, offset: i32, is_ms: i32) void {
    const off_ms: u64 = if (is_ms != 0)
        @intCast(@max(offset, 0))
    else blk: {
        const rate: i64 = 44100;
        // Round to nearest (22073 samples is 500.5 ms): truncation made the
        // instance expire up to a ms early, half a ms of samples set back.
        const samples: i64 = @max(@as(i64, offset), 0);
        break :blk @intCast(@divTrunc(samples * 1000 + @divTrunc(rate, 2), rate));
    };
    const anchor: u64 = if (inst.paused) inst.paused_at_ms else now;
    inst.start_ms = if (anchor >= off_ms) anchor - off_ms else 0;
}

// Mark one instance COMPLETE once its bank duration has elapsed against the
// caller's clock reading, so a caller walking g_instances for another reason
// expires instances in that same visit.
pub fn expireInstanceAt(inst: *SoundInstance, now: u64) void {
    if (inst.status != .playing) return;
    // Not wrapping: a virtual clock rebases the ms counter, so under `-%` an
    // instance started before the rebase would complete on the first poll.
    const elapsed: u64 = if (now > inst.start_ms) @intCast(now - inst.start_ms) else 0;
    if (elapsed >= inst.duration_ms) inst.status = .complete;
}

/// Expire every PLAYING instance against `now`, free the ones now COMPLETE,
/// and return how many are still PLAYING. Caller holds state_mutex.
/// Compaction keeps survivors id-ordered. Expiry-only poll paths (the text
/// dump) discard the count; the reap stops a poll-only game holding COMPLETE
/// entries and their name/label copies until its next creation.
pub fn expireAndReapInstances(now: u64) u32 {
    var playing: u32 = 0;
    var w: usize = 0;
    for (g_instances.items) |inst| {
        expireInstanceAt(inst, now);
        if (inst.status == .complete) {
            destroyInstance(inst);
            continue;
        }
        if (inst.status == .playing) playing += 1;
        g_instances.items[w] = inst;
        w += 1;
    }
    g_instances.shrinkRetainingCapacity(w);
    return playing;
}

pub fn destroyInstance(inst: *SoundInstance) void {
    alloc_mod.global_allocator.free(inst.sound_name);
    alloc_mod.global_allocator.free(inst.labels);
    alloc_mod.global_allocator.destroy(inst);
}

// Queue/instance sweeps and counts the Miles* ABI delegates to, so
// api/miles.zig holds wrappers only and never mutates g_instances
// storage (its header contract). Semantics match the former inline
// api bodies exactly. Caller holds state_mutex, as every other
// g_instances walk here does.
pub fn beginQueueProcessing(now: u64) void {
    for (g_instances.items) |inst| {
        if (inst.status == .pending) {
            inst.status = .playing;
            // An instance paused before its queue turn keeps the pause: stamping
            // start_ms would let it expire while the caller holds it suspended.
            if (inst.paused) inst.paused_at_ms = now else inst.start_ms = now;
        }
    }
}

pub fn completeQueueProcessing(now: u64) void {
    // One pass, one clock reading: expireAndReapInstances expires and drops
    // each instance in the same visit; its playing count is unused here.
    _ = expireAndReapInstances(now);
}

pub fn clearQueue() void {
    for (g_instances.items) |inst| destroyInstance(inst);
    g_instances.clearRetainingCapacity();
}

// Stop matching instances with one forward compaction: survivors shift
// down in place (id-ordered, as in expireAndReapInstances) and the tail
// shrinks once, not O(removed * live) orderedRemove memmoves. Destroys
// run in the same order; the query is read only from the caller's
// snapshot (the api snapshots it because the query may alias a freed
// sound_name). Returns the count stopped.
pub fn stopInstances(query: []const u8, filter: u64) u64 {
    var n: u64 = 0;
    var w: usize = 0;
    for (g_instances.items) |inst| {
        if (matchFilterSpan(inst, query, filter)) {
            destroyInstance(inst);
            n += 1;
        } else {
            g_instances.items[w] = inst;
            w += 1;
        }
    }
    g_instances.shrinkRetainingCapacity(w);
    return n;
}

pub fn pauseInstances(query: []const u8, filter: u64, now: u64) u64 {
    var n: u64 = 0;
    for (g_instances.items) |inst| {
        if (inst.paused) continue;
        if (!matchFilterSpan(inst, query, filter)) continue;
        inst.paused = true;
        inst.paused_at_ms = now;
        n += 1;
    }
    return n;
}

pub fn resumeInstances(query: []const u8, filter: u64, now: u64) u64 {
    var n: u64 = 0;
    for (g_instances.items) |inst| {
        if (!inst.paused) continue;
        if (!matchFilterSpan(inst, query, filter)) continue;
        inst.paused = false;
        if (now > inst.paused_at_ms) inst.start_ms += now - inst.paused_at_ms;
        n += 1;
    }
    return n;
}

// Next matching instance past `after_id` for one enumerate walk step:
// binary-search to the suffix past the cursor, then one forward pass
// expiring each visited instance inline (expiry only stamps COMPLETE;
// reaping stays with the poll sweeps, so the list is not compacted under
// the enumeration). Caller holds state_mutex.
pub fn findNextInstance(after_id: u64, query: []const u8, filter: u64, now: u64) ?*SoundInstance {
    var start: usize = 0;
    if (after_id != 0) {
        var lo: usize = 0;
        var hi: usize = g_instances.items.len;
        while (lo < hi) {
            enumerate_for_test_visits += 1;
            const mid = lo + (hi - lo) / 2;
            if (g_instances.items[mid].instance_id <= after_id) {
                lo = mid + 1;
            } else {
                hi = mid;
            }
        }
        start = lo;
    }
    for (g_instances.items[start..]) |inst| {
        enumerate_for_test_visits += 1;
        expireInstanceAt(inst, now);
        if (!matchFilterSpan(inst, query, filter)) continue;
        return inst;
    }
    return null;
}

// Seek one instance by id: g_instances is id-ordered, so exact-id lookup
// is a binary search. Caller holds state_mutex.
pub fn setInstanceStartOffset(instance_id: usize, now: u64, offset: i32, is_ms: i32) void {
    var lo: usize = 0;
    var hi: usize = g_instances.items.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const id = g_instances.items[mid].instance_id;
        if (id < instance_id) {
            lo = mid + 1;
        } else if (id > instance_id) {
            hi = mid;
        } else {
            setInstanceStartOffsetAt(g_instances.items[mid], now, offset, is_ms);
            return;
        }
    }
}

pub fn countCachedSounds() usize {
    return g_cached.count();
}

pub fn countPersists() usize {
    return g_persists.items.len;
}

pub fn countInstances() usize {
    return g_instances.items.len;
}

pub fn persistAt(idx: u32) ?[*:0]const u8 {
    if (idx >= g_persists.items.len) return null;
    return g_persists.items[idx].ptr;
}

pub fn systemCount() usize {
    var n: usize = 0;
    var s = g_root;
    while (s) |sys| : (s = sys.next) n += 1;
    return n;
}

/// Whether `sys` is already in the g_root list. Caller holds stateLock.
fn systemListed(sys: *EventSystem) bool {
    var s = g_root;
    while (s) |cur| : (s = cur.next) {
        if (cur == sys) return true;
    }
    return false;
}

pub fn installSystem(sys: *EventSystem) void {
    // Naturally idempotent: a retried install of a system already in the
    // list must not splice it ahead of itself (sys.next = sys). Such a
    // cycle hangs every g_root walk (systemCount, resolveSystem) and
    // double-frees the system in shutdownAllSystems.
    if (systemListed(sys)) return;
    sys.next = g_root;
    g_root = sys;
}

// Append at the tail so the root stays at index 0 (MilesAddEventSystem).
pub fn appendSystem(sys: *EventSystem) void {
    // As installSystem: a repeat append finds the system already listed
    // and changes nothing, instead of linking the tail to a member
    // (a cycle) or one system twice (a double-free at shutdown).
    if (systemListed(sys)) return;
    if (g_root) |r| {
        var tail = r;
        while (tail.next) |n| tail = n;
        tail.next = sys;
    } else {
        g_root = sys;
    }
}

// Create a tracked instance for a start-sound step. soundname is taken up to the
// first ':'; its duration is resolved from the loaded-bank container.
pub fn createInstance(queued_id: u64, soundname_full: []const u8, labels_in: []const u8, user_buffer: ?*anyopaque, ubl: i32) u64 {
    // No expire-and-reap walk here (O(n^2) per event): the poll sweeps
    // (MilesGetEventSystemState and siblings) reap COMPLETE entries and the
    // hard cap below bounds the list.
    enforceLimits(labels_in); // evict to make room under each labelled cap
    // Bound the list (see max_tracked_instances): evict oldest first, which
    // is the head since g_instances is id-ordered.
    if (g_instances.items.len >= max_tracked_instances) {
        // Evict the whole excess head in one compaction, not an
        // orderedRemove(0) (a full shift) per entry.
        const excess = g_instances.items.len - max_tracked_instances + 1;
        for (g_instances.items[0..excess]) |inst| destroyInstance(inst);
        const keep = g_instances.items.len - excess;
        @memmove(g_instances.items[0..keep], g_instances.items[excess..][0..keep]);
        g_instances.shrinkRetainingCapacity(keep);
    }
    const cut = std.mem.indexOfScalar(u8, soundname_full, ':') orelse soundname_full.len;
    const sound = soundname_full[0..cut];
    const dur: u32 = soundbank.containerSoundDurationMs(sound) orelse 0;
    const name = alloc_mod.global_allocator.dupeSentinel(u8, sound, 0) catch |err| {
        log("MilesEvents: cannot copy sound name '{s}' ({any}); the instance is not created\n", .{ sound, err });
        error_state.setLastErrorFmt("MilesEvents: cannot create instance for '{s}' ({any})", .{ sound, err });
        return 0;
    };
    const labels = alloc_mod.global_allocator.dupeSentinel(u8, labels_in, 0) catch |err| {
        log("MilesEvents: cannot copy labels for '{s}' ({any}); the instance is not created\n", .{ sound, err });
        error_state.setLastErrorFmt("MilesEvents: cannot create instance for '{s}' ({any})", .{ sound, err });
        alloc_mod.global_allocator.free(name);
        return 0;
    };
    const inst = alloc_mod.global_allocator.create(SoundInstance) catch |err| {
        log("MilesEvents: cannot allocate an instance for '{s}' ({any}); the instance is not created\n", .{ sound, err });
        error_state.setLastErrorFmt("MilesEvents: cannot create instance for '{s}' ({any})", .{ sound, err });
        alloc_mod.global_allocator.free(name);
        alloc_mod.global_allocator.free(labels);
        return 0;
    };
    inst.* = .{
        .queued_id = queued_id,
        .instance_id = nextId(),
        .status = .pending,
        .start_ms = clock_leaf.getMsCount64(),
        .duration_ms = dur,
        .sound_name = name,
        .labels = labels,
        .user_buffer = user_buffer,
        .user_buffer_len = ubl,
    };
    g_instances.append(alloc_mod.global_allocator, inst) catch |err| {
        log("MilesEvents: cannot track instance for '{s}' ({any}); the instance is not created\n", .{ sound, err });
        error_state.setLastErrorFmt("MilesEvents: cannot create instance for '{s}' ({any})", .{ sound, err });
        destroyInstance(inst);
        return 0;
    };
    return inst.instance_id;
}

// Shared walk over an event string's decoded steps: nextStep with a per-walk
// scratch buffer, bounded at 256 steps so a corrupt/cyclic string cannot spin.
// A failed decode ends the walk without reporting the partial step.
pub const StepWalker = struct {
    step: event_mod.EVENT_STEP_INFO = undefined,
    scratch: [512]u8 align(8) = undefined,
    cur: ?[*:0]const u8,
    guard: u32 = 0,

    // The walker is ~740 bytes (step record plus scratch buffer), built once
    // per enqueued event, so it is initialized in place, not returned by value.
    pub fn init(self: *StepWalker, event: ?[*]const u8) void {
        self.* = .{ .cur = @ptrCast(event) };
    }

    pub fn next(self: *StepWalker) ?*const event_mod.EVENT_STEP_INFO {
        const c = self.cur orelse return null;
        if (self.guard >= 256) return null;
        self.guard += 1;
        self.cur = event_mod.nextStep(c, &self.step, &self.scratch) orelse return null;
        return &self.step;
    }
};

// Parse an event's bytecode and create an instance per start-sound step. The
// whole parse holds state_mutex: it allocates ids, appends instances and edits
// the cache/persists/limits registries while a worker thread may enqueue as
// the main thread drains.
pub fn enqueueParse(event: ?[*]const u8, user_buffer: ?*anyopaque, ubl: i32, flags: i32) u64 {
    if (event == null) return 0;
    stateLock();
    defer stateUnlock();
    var walker: StepWalker = undefined;
    walker.init(event);
    const qid = nextId();
    while (walker.next()) |st| {
        if (st.type == @backingInt(event_mod.StepType.start_sound)) {
            const sn = st.u.start.soundname;
            const lb = st.u.start.labels;
            const lbl: []const u8 = if (lb.str) |lp| lp[0..@intCast(@max(lb.len, 0))] else "";
            if (sn.str) |sp| _ = createInstance(qid, sp[0..@intCast(@max(sn.len, 0))], lbl, user_buffer, ubl);
        } else if (st.type == @backingInt(event_mod.StepType.cache_sounds)) {
            applyCacheStep(st.u.load, true);
        } else if (st.type == @backingInt(event_mod.StepType.purge_sounds)) {
            applyCacheStep(st.u.load, false);
        } else if (st.type == @backingInt(event_mod.StepType.persist)) {
            const pn = st.u.persist.name;
            if (pn.str) |sp| persistAdd(sp[0..@intCast(@max(pn.len, 0))]);
        } else if (st.type == @backingInt(event_mod.StepType.set_limits)) {
            // Caps the event declares itself, beside those installed via
            // MilesSetSoundLabelLimits. In event order, a limits step gates
            // the start-sound steps after it.
            const ls = st.u.limits.limits;
            if (ls.str) |lp| {
                const dropped = setLimits(lp[0..@intCast(@max(ls.len, 0))]);
                if (dropped > 0) {
                    error_state.setLastErrorFmt("set_limits step: {d} limit entries were malformed and are not enforced", .{dropped});
                }
            }
        }
    }
    if (flags & ENQUEUE_FREE_EVENT != 0) std.c.free(@ptrCast(@constCast(event.?)));
    return qid;
}

// One event variable. The name is the map key, lowercased and owned by the
// table, so get and set are hash lookups.
const Var = struct {
    is_float: bool,
    i: i32 = 0,
    f: f32 = 0,
};

// The variables of one event system, keyed on the lowercased name.
const VarTable = std.StringHashMapUnmanaged(Var);

pub const EventSystem = struct {
    next: ?*EventSystem = null,
    vars: VarTable = .empty,
    driver: ?*anyopaque = null,
    command_buffer_size: i32 = 0,
};

pub var g_root: ?*EventSystem = null;

// Resolve an event-system context: 0 means the default (root) system; a non-zero
// value is trusted only if it identifies one of our live systems.
pub fn resolveSystem(ctx: usize) ?*EventSystem {
    if (ctx == 0) return g_root;
    var s = g_root;
    while (s) |sys| : (s = sys.next) {
        if (@intFromPtr(sys) == ctx) return sys;
    }
    return null;
}

pub fn setVar(sys: *EventSystem, name: [*:0]const u8, is_float: bool, ival: i32, fval: f32) void {
    const value: Var = .{ .is_float = is_float, .i = ival, .f = fval };
    var probe: NameKey = undefined;
    probe.init(limits.boundedCString(name, limits.max_caller_string_bytes) orelse return);
    defer probe.deinit();
    if (sys.vars.getPtr(probe.key)) |slot| {
        slot.* = value;
        return;
    }
    if (sys.vars.count() >= max_vars_per_system) {
        log("MilesEvents: variable table holds {d} names (the ceiling); refusing new variable '{s}'\n", .{ sys.vars.count(), name });
        error_state.setLastErrorFmt("MilesEvents: variable table holds {d} names (the ceiling); variable '{s}' is not set", .{ sys.vars.count(), name });
        return;
    }
    // A new name (the case-blind probe above missed), so the table owns a
    // copy. Past the cap it is refused like an allocation failure; updates
    // to stored variables (above) are unaffected.
    if (sys.vars.count() >= max_event_variables) {
        log("MilesEvents: variable cap ({d}) reached; '{s}' is not set\n", .{ max_event_variables, name });
        error_state.setLastErrorFmt("MilesEvents: variable cap ({d}) reached; '{s}' is not set", .{ max_event_variables, name });
        return;
    }
    const key = lowerDupe(probe.key) orelse return;
    sys.vars.put(alloc_mod.global_allocator, key, value) catch |err| {
        log("MilesEvents: cannot store variable '{s}' ({any}); the variable is not set\n", .{ name, err });
        error_state.setLastErrorFmt("MilesEvents: cannot store variable '{s}' ({any})", .{ name, err });
        alloc_mod.global_allocator.free(key);
    };
}

pub fn getVar(ctx: usize, name: [*:0]const u8, is_float: bool, out: *anyopaque) i32 {
    const sys = resolveSystem(ctx) orelse return 0;
    var probe: NameKey = undefined;
    probe.init(limits.boundedCString(name, limits.max_caller_string_bytes) orelse return 0);
    defer probe.deinit();
    const vd = sys.vars.get(probe.key) orelse return 0;
    if (vd.is_float != is_float) return 0;
    if (is_float) {
        const o: *f32 = @ptrCast(@alignCast(out));
        o.* = vd.f;
    } else {
        const o: *i32 = @ptrCast(@alignCast(out));
        o.* = vd.i;
    }
    return 1;
}

pub fn freeSystem(sys: *EventSystem) void {
    var it = sys.vars.keyIterator();
    while (it.next()) |k| alloc_mod.global_allocator.free(k.*);
    sys.vars.deinit(alloc_mod.global_allocator);
    alloc_mod.global_allocator.destroy(sys);
}

/// Release every Miles event-system allocation: tracked instances, the
/// cache/persist/limit registries, pending builder tokens, and the
/// `g_root` system list. The body of `MilesShutdownEventSystem`, shared
/// with `root.shutdown` so an `AIL_shutdown` of a session that brought up
/// a Miles system (without a matching `MilesShutdownEventSystem`) frees
/// the same state instead of leaking it per startup/shutdown cycle.
/// Caller holds `stateLock`; a repeat call on empty state is a no-op.
pub fn shutdownAllSystems() void {
    for (g_instances.items) |inst| destroyInstance(inst);
    // deinit, not clearRetainingCapacity (which leaks the backing array):
    // it returns the array to the allocator installed here, the one that
    // grew it even when a caller swaps allocators around this call.
    g_instances.deinit(alloc_mod.global_allocator);
    // deinit leaves items undefined, and every walk (enumeration, label
    // eviction) reads it before the next append: those walks need an empty
    // slice, not the undefined pointer `.empty` carries.
    g_instances = .empty;
    cacheClear();
    persistClear();
    limitsClear();
    clearPendingEnqueues();
    var s = g_root;
    while (s) |sys| {
        const nxt = sys.next;
        freeSystem(sys);
        s = nxt;
    }
    g_root = null;
}

// An instance matches a stop/pause/resume filter when its status bit is in the
// filter (filter 0 = all) and its labels match the query (null/empty = all).
// Callers that filter a list of instances against one query span it once here
// instead of re-scanning the query to its NUL for every instance.
pub fn matchFilterSpan(inst: *const SoundInstance, query: []const u8, filter: u64) bool {
    const status_ok = filter == 0 or (@as(u64, @intCast(@backingInt(inst.status))) & filter) != 0;
    return status_ok and labelMatchSpan(inst.labels, query);
}
// --- Event command queue (audition/remote-control build API) ---
// Builders accumulate per-token state (system context, user buffer) and
// apply variable settings immediately; enqueueEventEndNamed resolves the
// event name through the bank container and enqueues it, returning the
// queued id (MilesEnqueueEventByName's). A token with no system context
// enqueues against the root system. Unmatched builder calls (null token
// pointer or unknown token) return 0 and change nothing. The AIL_*
// wrappers in api/v9.zig delegate here (the miles_events pattern:
// api holds the ABI, this module the behavior), so api/miles.zig reaches
// the clear through openmiles.miles_events instead of a sibling import.
const PendingEnqueue = struct {
    system: usize = 0,
    user_buffer: ?*anyopaque = null,
    user_buffer_len: i32 = 0,
};
var g_enqueue_token: std.atomic.Value(i32) = .init(1);
var g_pending_mutex: std.Io.Mutex = .init;
var g_pending_enqueue: std.AutoHashMapUnmanaged(i32, PendingEnqueue) = .empty;

/// Most builder tokens awaiting their end/cancel at once. A token leaves
/// only via end_named/cancel, so a start-without-end loop (or a dropped
/// token) would grow this map one entry per call forever. Past the
/// ceiling the token is returned untracked (like a failed put): its
/// builders no-op and its end enqueues against the root system, with no
/// entry retained. `pub` so tests can prove the ceiling.
pub const max_pending_enqueues: usize = 256;

/// Builder tokens whose end/cancel already claimed them. Ending the same
/// token twice (a retry, a double finish) must enqueue the event once:
/// the first end removes the pending entry, so without this ledger a
/// repeat fell through to the untracked root enqueue and fired the event
/// a second time. Bounded like the pending map: past the cap the oldest
/// ended token is forgotten, so only a repeat arriving after 1024 other
/// ends can enqueue again.
const max_ended_enqueues: usize = 1024;
var g_ended_enqueue_tokens: std.ArrayListUnmanaged(i32) = .empty;

/// Whether `token` was already ended or cancelled. Caller holds
/// g_pending_mutex.
fn endedBefore(token: i32) bool {
    return std.mem.indexOfScalar(i32, g_ended_enqueue_tokens.items, token) != null;
}

/// Record `token` as ended. Caller holds g_pending_mutex, and must have
/// checked endedBefore first (the claim is one lock section).
fn markEnded(token: i32) void {
    if (g_ended_enqueue_tokens.items.len >= max_ended_enqueues) {
        // At the cap the head drops: one overlapping memmove of the rest,
        // the same compaction createInstance uses, not orderedRemove(0)'s
        // checked element-wise shift.
        const keep = g_ended_enqueue_tokens.items.len - 1;
        @memmove(g_ended_enqueue_tokens.items[0..keep], g_ended_enqueue_tokens.items[1..][0..keep]);
        g_ended_enqueue_tokens.shrinkRetainingCapacity(keep);
    }
    g_ended_enqueue_tokens.append(alloc_mod.global_allocator, token) catch |err| {
        // Losing the ledger entry only reopens the duplicate this guards
        // against; the enqueue itself still proceeds.
        log("enqueueEventEndNamed: cannot record ended token {d} ({any}); a repeat end may enqueue again\n", .{ token, err });
    };
}

/// Forget an ended mark whose enqueue never resolved an event, so a retry
/// of the same end can still succeed once the bank is loaded. Caller holds
/// g_pending_mutex.
fn unmarkEnded(token: i32) void {
    if (std.mem.indexOfScalar(i32, g_ended_enqueue_tokens.items, token)) |idx| {
        // swapRemove, not orderedRemove: the ledger is membership-only
        // (endedBefore scans it), so order carries no meaning and the
        // O(n) tail shift per unmark is pure cost.
        _ = g_ended_enqueue_tokens.swapRemove(idx);
    }
}

/// Drop every pending builder token and release the map's backing store.
/// Tests drain leftovers between cases (they run in one process, and a
/// cancelled token's entry is the only removal path), and shutdown uses
/// it so an abandoned builder cannot carry entries into the next session.
pub fn clearPendingEnqueues() void {
    g_pending_mutex.lockUncancelable(io);
    defer g_pending_mutex.unlock(io);
    g_pending_enqueue.deinit(alloc_mod.global_allocator);
    g_pending_enqueue = .empty;
    g_ended_enqueue_tokens.deinit(alloc_mod.global_allocator);
    g_ended_enqueue_tokens = .empty;
}

fn pendingFor(token: i32) ?*PendingEnqueue {
    return g_pending_enqueue.getPtr(token);
}
fn tokenValue(token: ?*i32) i32 {
    return if (token) |t| t.* else 0;
}
pub fn enqueueEventStart() i32 {
    // fetchAdd: builders on two threads must each get a distinct token;
    // a plain += is a lost-update race that hands out duplicates.
    const token = g_enqueue_token.fetchAdd(1, .acq_rel) + 1;
    g_pending_mutex.lockUncancelable(io);
    defer g_pending_mutex.unlock(io);
    if (g_pending_enqueue.count() >= max_pending_enqueues) {
        log("enqueueEventStart: {d} builder tokens are already pending (the ceiling); token {d} is returned untracked and its builders use the root system\n", .{ max_pending_enqueues, token });
        error_state.setLastErrorFmt("enqueueEventStart: too many pending builder tokens ({d} live)", .{max_pending_enqueues});
        return token;
    }
    g_pending_enqueue.put(alloc_mod.global_allocator, token, .{}) catch |err| {
        log("enqueueEventStart: cannot record token {d} ({any}); the event will use the root system\n", .{ token, err });
        error_state.setLastErrorFmt("enqueueEventStart: cannot record token {d} ({any})", .{ token, err });
    };
    return token;
}
pub fn enqueueEventCancel(token: i32) void {
    g_pending_mutex.lockUncancelable(io);
    defer g_pending_mutex.unlock(io);
    // A cancelled builder is ended for good: a later end of the same token
    // enqueues nothing, instead of falling through to the root enqueue.
    if (g_pending_enqueue.remove(token)) markEnded(token);
}
pub fn enqueueEventContext(token: ?*i32, system: ?*anyopaque) i32 {
    const tok = tokenValue(token);
    g_pending_mutex.lockUncancelable(io);
    defer g_pending_mutex.unlock(io);
    if (pendingFor(tok)) |p| p.system = @intFromPtr(system);
    return tok;
}
pub fn enqueueEventEndNamed(token: i32, name: ?*anyopaque) u64 {
    // A null name ends the builder too: leaving the token pending would
    // retain one map entry per abandoned end forever.
    const nm = name orelse {
        enqueueEventCancel(token);
        return 0;
    };
    const event_name = limits.boundedCString(@ptrCast(nm), limits.max_caller_string_bytes) orelse {
        enqueueEventCancel(token);
        return 0;
    };
    // Claim the token under the lock, once: a repeat end (retry, double
    // finish, or a racing second thread) finds the ended mark and returns
    // 0 instead of enqueueing the event again against the root system.
    // Untracked tokens (past the pending ceiling, or never started) claim
    // the same way, so their first end still enqueues against the root.
    g_pending_mutex.lockUncancelable(io);
    if (endedBefore(token)) {
        g_pending_mutex.unlock(io);
        return 0;
    }
    var pending: PendingEnqueue = .{};
    if (pendingFor(token)) |p| {
        pending = p.*;
        _ = g_pending_enqueue.remove(token);
    }
    markEnded(token);
    g_pending_mutex.unlock(io);
    // Apply any per-event context the same way MilesEnqueueEventContext
    // accepts it: the root system when the context does not resolve.
    const found = soundbank.containerFindEventOwned(event_name) orelse {
        // No event resolved, so nothing was enqueued: release the claim
        // so a retry of this end can succeed once its bank is loaded.
        g_pending_mutex.lockUncancelable(io);
        unmarkEnded(token);
        g_pending_mutex.unlock(io);
        return 0;
    };
    defer found.bank.deinit();
    _ = pending.system;
    return enqueueParse(found.data, pending.user_buffer, pending.user_buffer_len, 0);
}
pub fn enqueueEventVariablef(token: ?*i32, name: ?*anyopaque, value: f32) i32 {
    const tok = tokenValue(token);
    const nm = name orelse return tok;
    g_pending_mutex.lockUncancelable(io);
    var system: usize = 0;
    var known = false;
    if (pendingFor(tok)) |p| {
        system = p.system;
        known = true;
    }
    g_pending_mutex.unlock(io);
    if (!known) return tok;
    stateLock();
    defer stateUnlock();
    const sys = resolveSystem(system) orelse return tok;
    setVar(sys, @ptrCast(@alignCast(nm)), true, 0, value);
    return tok;
}
pub fn enqueueEventBuffer(token: ?*i32, user_buffer: ?*anyopaque, user_buffer_len: i32, _: i32) i32 {
    const tok = tokenValue(token);
    g_pending_mutex.lockUncancelable(io);
    defer g_pending_mutex.unlock(io);
    if (pendingFor(tok)) |p| {
        p.user_buffer = user_buffer;
        p.user_buffer_len = user_buffer_len;
    }
    return tok;
}
pub fn eventSystemCommandQueueRemaining() u32 {
    g_pending_mutex.lockUncancelable(io);
    defer g_pending_mutex.unlock(io);
    return @intCast(g_pending_enqueue.count());
}

const testing = std.testing;

test "event name registries stay bounded past their caps" {
    defer cacheClear();
    var buf: [24]u8 = undefined;
    var i: usize = 0;
    while (i < max_cached_sounds + 8) : (i += 1) {
        cacheAdd(std.fmt.bufPrint(&buf, "capcache{d}", .{i}) catch unreachable);
    }
    try testing.expectEqual(max_cached_sounds, g_cached.count());
    const newest = std.fmt.bufPrint(&buf, "capcache{d}", .{max_cached_sounds + 7}) catch unreachable;
    var probe: NameKey = undefined;
    probe.init(newest);
    defer probe.deinit();
    try testing.expect(g_cached.contains(probe.key));

    defer persistClear();
    i = 0;
    while (i < max_persisted_count + 4) : (i += 1) {
        persistAdd(std.fmt.bufPrint(&buf, "cappersist{d}", .{i}) catch unreachable);
    }
    try testing.expectEqual(max_persisted_count, g_persists.items.len);

    defer limitsClear();
    var text: std.ArrayListUnmanaged(u8) = .empty;
    defer text.deinit(testing.allocator);
    i = 0;
    while (i < max_label_limits + 3) : (i += 1) {
        const entry = try std.fmt.bufPrint(&buf, "caplim{d} 1:", .{i});
        try text.appendSlice(testing.allocator, entry);
    }
    const dropped = setLimits(text.items);
    try testing.expectEqual(@as(usize, 3), dropped);
    try testing.expectEqual(max_label_limits, g_limits.count());
}

test "event variables stay bounded past their cap" {
    const sys = try alloc_mod.global_allocator.create(EventSystem);
    sys.* = .{};
    defer freeSystem(sys);
    var buf: [25:0]u8 = @splat(0);
    var i: usize = 0;
    // setVar refuses new names past max_vars_per_system first, so that is
    // the table's effective cap.
    while (i < max_vars_per_system + 4) : (i += 1) {
        _ = try std.fmt.bufPrint(&buf, "capvar{d}", .{i});
        setVar(sys, &buf, false, 1, 0);
    }
    try testing.expectEqual(max_vars_per_system, sys.vars.count());
    setVar(sys, "capvar0", false, 7, 0);
    var probe: NameKey = undefined;
    probe.init("capvar0");
    defer probe.deinit();
    try testing.expectEqual(@as(i32, 7), sys.vars.get(probe.key).?.i);
}

test "setVar refuses new names past max_vars_per_system but updates stored ones" {
    const saved = alloc_mod.global_allocator;
    alloc_mod.global_allocator = testing.allocator;
    defer alloc_mod.global_allocator = saved;
    const sys = try testing.allocator.create(EventSystem);
    sys.* = .{};
    defer freeSystem(sys);
    // getVar resolves contexts through the g_root chain.
    const saved_root = g_root;
    defer g_root = saved_root;
    g_root = sys;

    var name_buf: [32]u8 = undefined;
    var i: usize = 0;
    while (i < max_vars_per_system) : (i += 1) {
        const name = try std.fmt.bufPrintSentinel(&name_buf, "v{d}", .{i}, 0);
        setVar(sys, name, false, @intCast(i), 0);
    }
    try testing.expectEqual(@as(usize, max_vars_per_system), sys.vars.count());

    // A new name past the cap is refused, not stored.
    setVar(sys, "overflow", false, 1, 0);
    try testing.expectEqual(@as(usize, max_vars_per_system), sys.vars.count());
    var out: i32 = 0;
    try testing.expectEqual(@as(i32, 0), getVar(@intFromPtr(sys), "overflow", false, &out));

    // An update to a stored name still lands at the cap.
    setVar(sys, "V0", false, 99, 0);
    try testing.expectEqual(@as(i32, 1), getVar(@intFromPtr(sys), "v0", false, &out));
    try testing.expectEqual(@as(i32, 99), out);
}

test "glob: a retry after '*' restarts on a character boundary" {
    // "*", a lone continuation byte, "b" must not match "a<e-acute>b": 0xA9
    // is not the e-acute (U+00E9 is C3 A9), so a match could only come from
    // aligning it with the e-acute's trailing byte.
    try testing.expect(!globMatch("*\xA9b", "a\u{00e9}b"));
    // The whole character matches, as does a wildcard over it: only the
    // split is rejected.
    try testing.expect(globMatch("*\u{00e9}b", "a\u{00e9}b"));
    try testing.expect(globMatch("*\xe2\x98\x83b", "a\u{2603}b"));
    try testing.expect(globMatch("*?*", "a\u{00e9}b"));
    // A continuation byte names no character, so a pattern holding one never
    // matches text holding that character, whatever the wildcards.
    try testing.expect(!globMatch("*?\xA9*", "a\u{00e9}b"));
}

test "glob: literals fold case and normalization like name keys" {
    try testing.expect(globMatch("CAF\u{c9}", "caf\u{e9}"));
    try testing.expect(globMatch("caf\u{e9}", "cafe\u{301}"));
    try testing.expect(globMatch("\u{212a}ick", "kick"));
    try testing.expect(!globMatch("caf\u{e9}", "cafe"));
    try testing.expect(globMatch("*\u{c9}", "xcaf\u{e9}"));
}

test "glob: trailing stars charge the perf counter" {
    // A pattern of only stars over empty text never enters the main loop,
    // so the tail skip is the whole match: it must charge one step per
    // star, or a tail-walking shape passes the enumeration perf gate
    // uncharged. The "*a***" case reaches the tail after matching.
    var stars: [51:0]u8 = @splat('*');
    stars[50] = 0;
    enumerate_for_test_visits = 0;
    try testing.expect(globMatch(stars[0..50], ""));
    try testing.expect(enumerate_for_test_visits >= 50);
    enumerate_for_test_visits = 0;
    try testing.expect(globMatch("*a***", "a"));
    try testing.expect(enumerate_for_test_visits >= 5);
}

test "glob: '?' consumes one character, '*' any run" {
    try testing.expect(globMatch("kick", "kick"));
    try testing.expect(!globMatch("kick", "kicks"));
    try testing.expect(globMatch("k?ck", "kick"));
    // One '?' is one character, so a two-character name needs two.
    try testing.expect(!globMatch("??", "\u{00e9}"));
    try testing.expect(globMatch("??", "a\u{00e9}"));
    try testing.expect(globMatch("*.wav", "caf\u{00e9}.wav"));
    try testing.expect(globMatch("*", ""));
    try testing.expect(globMatch("", ""));
    try testing.expect(!globMatch("", "a"));
    // ASCII behavior is unchanged: every retry position is already a boundary.
    try testing.expect(globMatch("*bcd", "abcd"));
    try testing.expect(!globMatch("*bce", "abcd"));
}

test "setInstanceStartOffsetAt rounds a samples offset to nearest ms" {
    var inst: SoundInstance = .{
        .queued_id = 0,
        .instance_id = 0,
        .status = .playing,
        .start_ms = 0,
        .duration_ms = 0,
        .sound_name = @constCast(@as([:0]const u8, "")),
        .labels = @constCast(@as([:0]const u8, "")),
        .user_buffer = null,
        .user_buffer_len = 0,
    };
    // 22073 samples at 44.1 kHz is 500.5 ms -> 501 (truncation gave 500).
    setInstanceStartOffsetAt(&inst, 10000, 22073, 0);
    try testing.expectEqual(@as(u64, 10000 - 501), inst.start_ms);
    // 22072 samples is 500.49 ms -> 500.
    setInstanceStartOffsetAt(&inst, 10000, 22072, 0);
    try testing.expectEqual(@as(u64, 10000 - 500), inst.start_ms);
    // Negative offsets clamp to the start, as before.
    setInstanceStartOffsetAt(&inst, 10000, -22073, 0);
    try testing.expectEqual(@as(u64, 10000), inst.start_ms);
}

test "installSystem and appendSystem are idempotent" {
    const saved = g_root;
    defer g_root = saved;
    g_root = null;
    const a = try alloc_mod.global_allocator.create(EventSystem);
    defer alloc_mod.global_allocator.destroy(a);
    a.* = .{};
    const b = try alloc_mod.global_allocator.create(EventSystem);
    defer alloc_mod.global_allocator.destroy(b);
    b.* = .{};
    defer a.next = null;
    defer b.next = null;
    installSystem(a);
    installSystem(a);
    try testing.expectEqual(@as(usize, 1), systemCount());
    appendSystem(b);
    appendSystem(a);
    appendSystem(b);
    installSystem(b);
    try testing.expectEqual(@as(usize, 2), systemCount());
    try testing.expectEqual(a, resolveSystem(0).?);
    try testing.expectEqual(b, resolveSystem(@intFromPtr(b)).?);
    try testing.expectEqual(a, g_root.?);
    try testing.expectEqual(b, a.next.?);
    try testing.expectEqual(@as(?*EventSystem, null), b.next);
}
