//! MSS v8 additive API. Real: in-memory I/O (AIL_mem_*), case-insensitive
//! string compares, float-to-ascii, 5.1 volumes mapped to the engine, sample
//! 3D/rate helpers, and the soundbank / event / preset layer. Applying a preset
//! to a live sound returns a default: bank presets are not decoded into engine
//! parameters. Signatures from the MSS 9.x SDK mss.h.
const std = @import("std");
const openmiles = @import("openmiles");
const log = openmiles.log;
const Sample = openmiles.Sample;
const ma = openmiles.ma;
const ceilings = openmiles.ceilings;

const MSS_FIRST: usize = openmiles.mss_first;

/// Most live memory streams / event constructs. Each holds a growable
/// buffer freed only by its close, so a create-without-close loop must
/// stop here; a real game holds a handful at once.
const max_open_mem_streams: usize = 256;
const max_open_event_constructs: usize = 256;
var live_mem_streams: std.atomic.Value(usize) = .init(0);
var live_event_constructs: std.atomic.Value(usize) = .init(0);

/// RIB property result codes (mss.h RIBRESULT): RIB_NOERR (0) on success,
/// RIB_NOT_FOUND (2) when the target has no such property.
const RIB_NOERR: i32 = 0;
const RIB_NOT_FOUND: i32 = 2;

/// RIB_FLOAT subtype for the built-in filter's Cutoff/Order properties.
const RIB_FLOAT: u32 = 3;

/// SAMPLESTAGE values (mss.h): SP_ASI_DECODER = 0, SP_FILTER_0..7 = 1..8,
/// SP_MERGE = 9, N_SAMPLE_STAGES/SP_OUTPUT = 10. Only filter stages route to
/// a sample's attached filter; other stages have no provider in this build.
const sp_filter_first: i32 = 1;
const sp_filter_last: i32 = 8;

/// The v7+ property triplet over one built-in filter property: `before` gets
/// the value before any set, non-null `new_value` goes through the clamped
/// setAttribute the 6.x preference spelling uses, and `after` gets the value
/// left behind (a clamped request reports the bound). Null before/after skip
/// their copy. An unknown name returns RIB_NOT_FOUND, touching no buffer.
fn filterPropertyOn(filter: *openmiles.Filter, name: []const u8, before_value: ?*anyopaque, new_value: ?*anyopaque, after_value: ?*anyopaque) i32 {
    if (!filter.hasAttribute(name)) return RIB_NOT_FOUND;
    if (before_value) |b| {
        const out: *f32 = @ptrCast(@alignCast(b));
        out.* = filter.getAttribute(name);
    }
    if (new_value) |v| {
        const vin: *const f32 = @ptrCast(@alignCast(v));
        filter.setAttribute(name, vin.*);
    }
    if (after_value) |a| {
        const out: *f32 = @ptrCast(@alignCast(a));
        out.* = filter.getAttribute(name);
    }
    return RIB_NOERR;
}

/// One walk step of the built-in filter's property table (Cutoff, Order)
/// into a caller-supplied RIB entry. `next` is the SDK HMSSENUM cursor:
/// MSS_FIRST (-1) or null starts, each hit stores the following index,
/// exhaustion stores null and returns 0 (the 6.x name walk's terminal-clear
/// contract). `token` is the property index (0 = Cutoff, 1 = Order), the
/// key of a PROVIDER_property-style dispatch. The entry type is written
/// raw: wire value 1 is RIB_ATTRIBUTE in this build's enum and RIB_PROPERTY
/// in the Miles 9.x header.
fn enumerateFilterProperties(next: *?*anyopaque, entry: *openmiles.RIB_INTERFACE_ENTRY) i32 {
    const names = [_][*:0]const u8{ "Cutoff", "Order" };
    const idx: usize = openmiles.enumCursorIndex(next.*);
    if (!(idx < names.len)) {
        next.* = null;
        return 0;
    }
    entry.* = .{
        .entry_type = .RIB_ATTRIBUTE,
        .name = names[idx],
        .token = idx,
        .subtype = RIB_FLOAT,
    };
    next.* = @ptrFromInt(idx + 1);
    return 1;
}

/// Shared enumerator over a bank asset table (sounds/events/presets/envs).
fn enumerateAssets(bank: ?*anyopaque, next: ?*anyopaque, name: ?*anyopaque, kind: openmiles.soundbank.AssetKind) i32 {
    const b: *openmiles.Bank = @ptrCast(@alignCast(bank orelse return 0));
    const np: *usize = @ptrCast(@alignCast(next orelse return 0));
    const out: *?*anyopaque = @ptrCast(@alignCast(name orelse return 0));
    const idx: usize = if (np.* == MSS_FIRST) 0 else np.*;
    // Exhaustion stores null (0 as the raw cursor) like the shared walk
    // above, so a caller following the cursor stops.
    if (idx >= b.assetCount(kind)) {
        np.* = 0;
        return 0;
    }
    const nm = b.assetName(kind, @intCast(idx)) orelse {
        np.* = 0;
        return 0;
    };
    out.* = @ptrCast(@constCast(nm));
    np.* = idx + 1;
    return 1;
}

/// MILESMEM: an in-memory byte stream (AIL_mem_* family).
const MemStream = struct {
    buf: []u8,
    len: usize, // valid bytes (for read views == buf.len; for write grows)
    pos: usize = 0,
    owns: bool, // buf was allocated by us (free on close)
    writable: bool,
    err: bool = false,

    fn create(self_buf: []u8, length: usize, owns: bool, writable: bool) ?*MemStream {
        if (!ceilings.claimSlot(&live_mem_streams, max_open_mem_streams)) {
            openmiles.setLastError("Cannot allocate the memory stream: too many live streams");
            return null;
        }
        const m = openmiles.global_allocator.*.create(MemStream) catch {
            ceilings.releaseSlot(&live_mem_streams);
            openmiles.setLastError("Cannot allocate the memory stream");
            return null;
        };
        m.* = .{ .buf = self_buf, .len = length, .owns = owns, .writable = writable };
        openmiles.trackLiveHandle(.mem_stream, @intFromPtr(m));
        // Every stream AIL_mem_printf can get comes from here, so the C
        // writer is set before any call with a live stream.
        @atomicStore(?*const MemWriteFn, &openmiles_mem_write_fn, &memWriteC, .release);
        return m;
    }
};

// --- WAV cue-point ("marker") parsing -------------------------------------
// A RIFF/WAVE image can carry a 'cue ' chunk (cue points, each with a sample
// offset) and a LIST/adtl/'labl' chunk mapping cue ids to names. These walks
// are fully bounds-checked: a malformed/truncated image is rejected, not
// over-read.

fn wavImageLen(p: [*]const u8) ?usize {
    // RIFF<size>WAVE ; total image = size + 8.
    if (p[0] != 'R' or p[1] != 'I' or p[2] != 'F' or p[3] != 'F') return null;
    if (p[8] != 'W' or p[9] != 'A' or p[10] != 'V' or p[11] != 'E') return null;
    const riff = std.mem.readInt(u32, p[4..8], .little);
    // Reject sizes that overflow the address width (usize is u32 on the
    // shipped x86 build): riff+8 must be representable.
    const sum = @addWithOverflow(@as(usize, riff), 8);
    if (sum[1] != 0) return null;
    // A non-overflowing length can still be implausible on a bare pointer;
    // every other header sniffer here caps the declared size.
    if (sum[0] > openmiles.max_declared_image_size) return null;
    return sum[0];
}

const WavCue = struct { id: u32, offset: u32 };

const ChunkRange = struct { off: usize, len: usize };

/// Find a chunk by fourcc within [12, len). Returns (data_offset, data_len).
fn findChunk(img: []const u8, fourcc: *const [4]u8) ?ChunkRange {
    var i: usize = 12;
    while (i + 8 <= img.len) {
        const csz = std.mem.readInt(u32, img[i + 4 ..][0..4], .little);
        const data = i + 8;
        if (data > img.len) break;
        // A chunk claiming past the image ends the walk: stepping by the
        // clamped length lands in its payload and can match a fourcc there.
        // Same contract as wavSourceFormat (digital.zig) and midi.zig's walks.
        if (@as(usize, csz) > img.len - data) return null;
        if (std.mem.eql(u8, img[i..][0..4], fourcc)) return .{ .off = data, .len = csz };
        i = data + @as(usize, csz) + (csz & 1); // chunks are word-aligned
    }
    return null;
}

/// Name for cue `id` from `list`'s adtl/labl chunks, or null. The slice
/// points into the image and ends at its in-chunk NUL. Returning the
/// bounded slice (not a `[*:0]` for a later `mem.span`) keeps a lying RIFF
/// length from driving a terminator scan past the caller's buffer in the
/// by-name compare; the by-index caller re-derives the sentinel pointer
/// from the slice, whose NUL is inside the chunk. Taking the caller's LIST
/// range, invariant over a marker-by-name scan, keeps that scan to one
/// chunk walk.
fn cueLabel(img: []const u8, list: ChunkRange, id: u32) ?[]const u8 {
    if (list.len < 4 or !std.mem.eql(u8, img[list.off..][0..4], "adtl")) return null;
    var i: usize = list.off + 4;
    const end = list.off + list.len;
    while (i + 8 <= end) {
        const csz = std.mem.readInt(u32, img[i + 4 ..][0..4], .little);
        const data = i + 8;
        if (data > end) break;
        // Truncated chunk: stop, do not step into its payload (findChunk).
        if (@as(usize, csz) > end - data) break;
        if (std.mem.eql(u8, img[i..][0..4], "labl") and csz >= 4) {
            const lid = std.mem.readInt(u32, img[data..][0..4], .little);
            if (lid == id) {
                const str_start = data + 4;
                // Require a NUL terminator within the chunk.
                if (std.mem.indexOfScalar(u8, img[str_start .. data + csz], 0)) |nul|
                    return img[str_start .. str_start + nul];
            }
        }
        i = data + @as(usize, csz) + (csz & 1);
    }
    return null;
}

/// The 'cue ' chunk, or null when the image does not carry one with a count.
fn findCueChunk(img: []const u8) ?ChunkRange {
    const cue = findChunk(img, "cue ") orelse return null;
    if (cue.len < 4) return null;
    return cue;
}

/// Cue points `cue` really holds: its count field, capped by the records that
/// fit in the chunk. A file may claim more markers than it stores; counting
/// the claim would build markers from the following chunks' bytes. `cue`
/// comes from findCueChunk, so its length holds the count field.
fn cueCountOf(img: []const u8, cue: ChunkRange) u32 {
    const declared = std.mem.readInt(u32, img[cue.off..][0..4], .little);
    return @min(declared, (cue.len - 4) / 24);
}

/// Cue point `n` of an already-located `cue` chunk holding `count` points.
/// Both are image invariants, passed in so a per-marker scan does not
/// re-walk the chunk list and re-derive the count per index.
fn wavCueAt(img: []const u8, cue: ChunkRange, count: u32, n: usize) ?WavCue {
    if (n >= count) return null;
    // Saturating so a huge file-supplied count cannot wrap the record offset
    // past the bounds check (usize is u32 on the shipped x86 build).
    const rec = cue.off +| 4 +| n *| 24; // each cue point is 24 bytes
    if (rec >= img.len or img.len - rec < 24) return null;
    return .{
        .id = std.mem.readInt(u32, img[rec..][0..4], .little),
        .offset = std.mem.readInt(u32, img[rec + 20 ..][0..4], .little), // dwSampleOffset
    };
}

pub fn AIL_WAV_marker_count(wav_image: ?*const anyopaque) callconv(.winapi) i32 {
    const raw = wav_image orelse return 0;
    const p: [*]const u8 = @ptrCast(raw);
    const len = wavImageLen(p) orelse return 0;
    const img = p[0..len];
    const cue = findCueChunk(img) orelse return 0;
    return @intCast(@min(cueCountOf(img, cue), std.math.maxInt(i32)));
}

pub fn AIL_WAV_marker_by_index(wav_image: ?*const anyopaque, n: i32, name: ?*?[*:0]const u8) callconv(.winapi) i32 {
    const raw = wav_image orelse return -1;
    if (n < 0) return -1;
    const p: [*]const u8 = @ptrCast(raw);
    const len = wavImageLen(p) orelse return -1;
    const img = p[0..len];
    const cue = findCueChunk(img) orelse return -1;
    const c = wavCueAt(img, cue, cueCountOf(img, cue), @intCast(n)) orelse return -1;
    if (name) |np| np.* = if (findChunk(img, "LIST")) |list| if (cueLabel(img, list, c.id)) |lbl| @as([*:0]const u8, @ptrCast(lbl.ptr)) else null else null;
    return @intCast(@min(c.offset, std.math.maxInt(i32)));
}

pub fn AIL_WAV_marker_by_name(wav_image: ?*const anyopaque, name: ?[*:0]const u8) callconv(.winapi) i32 {
    const raw = wav_image orelse return -1;
    const want = name orelse return -1;
    const want_s = openmiles.boundedCString(want, openmiles.max_caller_string_bytes) orelse return -1;
    const p: [*]const u8 = @ptrCast(raw);
    const len = wavImageLen(p) orelse return -1;
    const img = p[0..len];
    const cue = findCueChunk(img) orelse return -1;
    const count = cueCountOf(img, cue);
    if (count == 0) return -1;
    // The cue chunk, its count and the LIST chunk are fixed for this image:
    // locate each once, not per marker or per label lookup.
    const list = findChunk(img, "LIST");
    var i: usize = 0;
    while (i < count) : (i += 1) {
        const c = wavCueAt(img, cue, count, i) orelse break;
        const lbl = if (list) |l| cueLabel(img, l, c.id) else null;
        if (lbl) |label| {
            // Identity compare per textkey, as bank/event names: a marker
            // authored precomposed must answer a decomposed (or differently
            // cased) query, and byte equality would miss it.
            if (openmiles.textkey.eqlFolded(label, want_s)) return @intCast(@min(c.offset, std.math.maxInt(i32)));
        }
    }
    return -1;
}
pub fn AIL_add_apply_environment_event_step(a0: ?*anyopaque, a1: ?*anyopaque, a2: i32) callconv(.winapi) i32 {
    const e: *EventConstruct = @ptrCast(@alignCast(a0 orelse return 0));
    return if (e.addApplyEnv(a1, a2)) 1 else 0;
}
pub fn AIL_add_cache_sounds_event_step(a0: ?*anyopaque, a1: ?*anyopaque, a2: ?*anyopaque) callconv(.winapi) i32 {
    const e: *EventConstruct = @ptrCast(@alignCast(a0 orelse return 0));
    return if (e.addCacheSounds(.cache_sounds, a1, a2)) 1 else 0;
}
pub fn AIL_add_comment_event_step(event: ?*anyopaque, comment: ?[*:0]const u8) callconv(.winapi) i32 {
    const e: *EventConstruct = @ptrCast(@alignCast(event orelse return 0));
    const c = if (comment) |p| (openmiles.boundedCString(p, openmiles.max_caller_string_bytes) orelse return 0) else "";
    return if (e.addComment(c)) 1 else 0;
}
pub fn AIL_add_control_sounds_event_step(a0: ?*anyopaque, a1: ?*anyopaque, a2: ?*anyopaque, a3: ?*anyopaque, a4: ?*anyopaque, a5: ?*anyopaque, a6: i32, a7: f32, a8: i32, a9: i32) callconv(.winapi) i32 {
    const e: *EventConstruct = @ptrCast(@alignCast(a0 orelse return 0));
    // SDK order: labels, markerstart, markerend, position, presetname,
    // presetapply(a6), fadeout(a7), loopcount(a8), type(a9).
    const loop: u8 = @truncate(@as(u32, @bitCast(a8)));
    return if (e.addControlSounds(a1, a2, a3, a4, a5, loop, a9, a7, a6)) 1 else 0;
}
pub fn AIL_add_persist_preset_event_step(a0: ?*anyopaque, a1: ?*anyopaque, a2: ?*anyopaque, a3: ?*anyopaque, a4: i32) callconv(.winapi) i32 {
    const e: *EventConstruct = @ptrCast(@alignCast(a0 orelse return 0));
    return if (e.addPersist(a1, a2, a3, a4)) 1 else 0;
}
pub fn AIL_add_sound_limit_event_step(a0: ?*anyopaque, a1: ?*anyopaque, a2: ?*anyopaque) callconv(.winapi) i32 {
    const e: *EventConstruct = @ptrCast(@alignCast(a0 orelse return 0));
    return if (e.addSoundLimit(a1, a2)) 1 else 0;
}
pub fn AIL_add_start_sound_event_step(a0: ?*anyopaque, a1: ?*anyopaque, a2: ?*anyopaque, a3: i32, a4: ?*anyopaque, a5: ?*anyopaque, a6: ?*anyopaque, a7: ?*anyopaque, a8: ?*anyopaque, a9: ?*anyopaque, a10: u32, a11: i32, a12: i32, a13: i32, a14: i32, a15: i32, a16: ?*anyopaque, a17: f32, a18: f32, a19: f32, a20: f32, a21: f32, a22: i32, a23: i32) callconv(.winapi) i32 {
    const e: *EventConstruct = @ptrCast(@alignCast(a0 orelse return 0));
    // SDK arg order: soundnames, presetname, presetisdynamic, eventname,
    // startmarker, endmarker, statevar, varinit, labels, streaming, canload,
    // delay, delaymax, priority, loopcount, startoffset, vol/pitch/fade, types.
    const args = openmiles.event.StartSoundArgs{
        .soundname = a1,
        .presetname = a2,
        .presetisdynamic = a3,
        .eventname = a4,
        .markerstart = a5,
        .markerend = a6,
        .statevar = a7,
        .varinit = a8,
        .labels = a9,
        .stream = @bitCast(a10),
        .canload = a11,
        .delaymin = @truncate(@as(u32, @bitCast(a12))),
        .delaymax = @truncate(@as(u32, @bitCast(a13))),
        .priority = @truncate(@as(u32, @bitCast(a14))),
        .loopcount = @truncate(@as(u32, @bitCast(a15))),
        .startoffset = a16,
        .volmin = a17,
        .volmax = a18,
        .pitchmin = a19,
        .pitchmax = a20,
        .fadeintime = a21,
        .evictiontype = a22,
        .selecttype = a23,
    };
    return if (e.addStartSound(args)) 1 else 0;
}
pub fn AIL_add_uncache_sounds_event_step(a0: ?*anyopaque, a1: ?*anyopaque, a2: ?*anyopaque) callconv(.winapi) i32 {
    const e: *EventConstruct = @ptrCast(@alignCast(a0 orelse return 0));
    return if (e.addCacheSounds(.purge_sounds, a1, a2)) 1 else 0;
}
pub fn AIL_apply_environment_preset(_: ?*anyopaque, _: ?*anyopaque, _: ?*anyopaque) callconv(.winapi) i32 {
    return 0;
}
pub fn AIL_apply_sound_preset(_: ?*anyopaque, _: ?*anyopaque, _: ?*anyopaque) callconv(.winapi) i32 {
    return 0;
}
pub fn AIL_close_event(event: ?*anyopaque) callconv(.winapi) ?*anyopaque {
    const e: *EventConstruct = @ptrCast(@alignCast(event orelse return null));
    // Claim by address first, touching no field: a repeat close names
    // freed memory. See `claimHandleRelease` in root.zig. (The engine-side
    // `EventConstruct` stays a leaf with no root import; the claim lives
    // at this API boundary, where every close enters.)
    if (!openmiles.claimHandleRelease(.event_construct, @intFromPtr(e))) {
        log("AIL_close_event: this handle has already been released; the close is ignored\n", .{});
        return null;
    }
    ceilings.releaseSlot(&live_event_constructs);
    return @ptrCast(e.close());
}
pub fn AIL_close_soundbank(bank: ?*anyopaque) callconv(.winapi) void {
    const b: *openmiles.Bank = @ptrCast(@alignCast(bank orelse return));
    b.deinit();
}
const EventConstruct = openmiles.event.EventConstruct;
pub fn AIL_create_event() callconv(.winapi) ?*anyopaque {
    if (!ceilings.claimSlot(&live_event_constructs, max_open_event_constructs)) {
        log("AIL_create_event: refusing an event construct: {d} are already open (the ceiling); close one before creating another\n", .{max_open_event_constructs});
        return null;
    }
    const e = EventConstruct.create(openmiles.global_allocator.*) orelse {
        ceilings.releaseSlot(&live_event_constructs);
        return null;
    };
    openmiles.trackLiveHandle(.event_construct, @intFromPtr(e));
    return @ptrCast(e);
}
pub fn AIL_debug(_: ?*anyopaque) callconv(.c) void {}
pub fn AIL_debug_log(_: ?*anyopaque) callconv(.c) void {}
pub fn AIL_enumerate_environment_presets(bank: ?*anyopaque, next: ?*anyopaque, list: ?*anyopaque, name: ?*anyopaque) callconv(.winapi) i32 {
    _ = list;
    return enumerateAssets(bank, next, name, .environments);
}
pub fn AIL_enumerate_events(bank: ?*anyopaque, next: ?*anyopaque, list: ?*anyopaque, name: ?*anyopaque) callconv(.winapi) i32 {
    _ = list;
    return enumerateAssets(bank, next, name, .events);
}
pub fn AIL_enumerate_filter_properties(lib: ?*anyopaque, next_var: *?*anyopaque, dest: *openmiles.RIB_INTERFACE_ENTRY) callconv(.winapi) i32 {
    // SDK (mss.h): (HPROVIDER lib, HMSSENUM *next, RIB_INTERFACE_ENTRY
    // *dest). `lib` is the provider AIL_open_filter took (or
    // AIL_enumerate_filters returned); the built-in table is the same for
    // any handle, so `lib` is only null-checked. The walk fills the RIB
    // entry, not a name pointer.
    _ = lib orelse return 0;
    return enumerateFilterProperties(next_var, dest);
}
pub fn AIL_enumerate_filter_sample_properties(lib: ?*anyopaque, next_var: *?*anyopaque, dest: *openmiles.RIB_INTERFACE_ENTRY) callconv(.winapi) i32 {
    // SDK (mss.h): same (HPROVIDER, HMSSENUM*, RIB_INTERFACE_ENTRY*) shape
    // over the per-sample properties; for the built-in filter, Cutoff/Order.
    _ = lib orelse return 0;
    return enumerateFilterProperties(next_var, dest);
}
pub fn AIL_enumerate_output_filter_driver_properties(a0: ?*anyopaque, a1: ?*anyopaque, _: ?*anyopaque) callconv(.winapi) i32 {
    _ = a0;
    // empty walk (no output-filter driver): terminal-clear the cursor like the v7 attribute siblings
    if (a1) |p| (@as(*?*anyopaque, @ptrCast(@alignCast(p)))).* = null;
    return 0;
}
pub fn AIL_enumerate_output_filter_sample_properties(a0: ?*anyopaque, a1: ?*anyopaque, _: ?*anyopaque) callconv(.winapi) i32 {
    _ = a0;
    if (a1) |p| (@as(*?*anyopaque, @ptrCast(@alignCast(p)))).* = null;
    return 0;
}
pub fn AIL_enumerate_sample_stage_properties(sample: ?*anyopaque, stage: i32, next_var: *?*anyopaque, dest: *openmiles.RIB_INTERFACE_ENTRY) callconv(.winapi) i32 {
    // SDK (mss.h): (HSAMPLE S, SAMPLESTAGE stage, HMSSENUM *next,
    // RIB_INTERFACE_ENTRY *dest). A filter stage with an attached filter
    // enumerates its Cutoff/Order; any other stage, or no attached filter,
    // has no properties.
    const smp = sample orelse return 0;
    if (stage < sp_filter_first or stage > sp_filter_last) {
        next_var.* = null; // empty walk: terminal-clear like the shared walk
        return 0;
    }
    const sm: *Sample = @ptrCast(@alignCast(smp));
    if (sm.attached_filter == null) {
        next_var.* = null;
        return 0;
    }
    return enumerateFilterProperties(next_var, dest);
}
pub fn AIL_enumerate_sound_assets(bank: ?*anyopaque, next: ?*anyopaque, name: ?*anyopaque) callconv(.winapi) i32 {
    return enumerateAssets(bank, next, name, .sounds);
}
pub fn AIL_enumerate_sound_presets(bank: ?*anyopaque, next: ?*anyopaque, list: ?*anyopaque, name: ?*anyopaque) callconv(.winapi) i32 {
    _ = list;
    return enumerateAssets(bank, next, name, .presets);
}

// SDK (AIL_API_file_type_named, miscutil.cpp): special-case the Voxware/Speex
// voice suffixes by filename, otherwise delegate to AIL_file_type(data, size).
pub fn AIL_file_type_named(data: ?*anyopaque, filename: ?[*:0]const u8, size: u32) callconv(.winapi) i32 {
    if (filename) |fp| {
        const name = openmiles.boundedCString(fp, std.fs.max_path_bytes) orelse "";
        if (std.ascii.endsWithIgnoreCase(name, ".v12")) return @backingInt(openmiles.FileType.v12_voice);
        if (std.ascii.endsWithIgnoreCase(name, ".v24")) return @backingInt(openmiles.FileType.v24_voice);
        if (std.ascii.endsWithIgnoreCase(name, ".v29")) return @backingInt(openmiles.FileType.v29_voice);
        if (std.ascii.endsWithIgnoreCase(name, ".speex8")) return @backingInt(openmiles.FileType.s8_voice);
        if (std.ascii.endsWithIgnoreCase(name, ".speex16")) return @backingInt(openmiles.FileType.s16_voice);
        if (std.ascii.endsWithIgnoreCase(name, ".speex32")) return @backingInt(openmiles.FileType.s32_voice);
    }
    const d = data orelse return @backingInt(openmiles.FileType.unknown);
    if (@as(u64, size) > openmiles.max_file_load_bytes) return @backingInt(openmiles.FileType.unknown);
    return openmiles.detectFileType(d, size);
}
pub fn AIL_filter_property(lib: ?*anyopaque, name_p: ?*anyopaque, before_value: ?*anyopaque, new_value: ?*anyopaque, after_value: ?*anyopaque) callconv(.winapi) i32 {
    // SDK (mss.h): AIL_filter_property(HPROVIDER lib, C8 const *name,
    // void *before_value, void const *new_value, void *after_value).
    // The 6.x AIL_filter_attribute / AIL_set_filter_attribute pair took an
    // opened HFILTER; the v7+ spelling keys on the provider AIL_open_filter
    // was given, so only the filter opened on `lib` answers. An unknown name,
    // or a provider with no opened filter, reports RIB_NOT_FOUND without
    // touching the buffers.
    const lib_p = lib orelse return RIB_NOT_FOUND;
    const nm = name_p orelse return RIB_NOT_FOUND;
    const name = openmiles.boundedCString(@ptrCast(nm), openmiles.max_caller_string_bytes) orelse return RIB_NOT_FOUND;
    const prov: *openmiles.Provider = @ptrCast(@alignCast(lib_p));
    const f = openmiles.filterForProvider(prov) orelse return RIB_NOT_FOUND;
    return filterPropertyOn(f, name, before_value, new_value, after_value);
}
pub fn AIL_find_marker_in_list(_: i32, _: ?*anyopaque, _: ?*anyopaque) callconv(.winapi) i32 {
    return 0;
}
pub fn AIL_ftoa(v: f32, buf: ?*anyopaque) callconv(.winapi) ?*anyopaque {
    const b = buf orelse return null;
    const out = @as([*]u8, @ptrCast(b));
    // "inf"/"nan" text parses back downstream (event fields, INI-style values)
    // as a real Inf/NaN or as 0 with no trace. SDK g_fmtD is %g-family
    // formatting of a float from finite engine state; Inf/NaN input gets the
    // parseable "0".
    const fv: f32 = if (std.math.isFinite(v)) v else 0.0;
    // "{d}" expands floatMax(f32) to 39 digits (and the smallest subnormal
    // to 47), past a 32-byte caller buffer: retry in scientific form, which
    // the SDK's %g also emits for such magnitudes, instead of returning "".
    _ = std.fmt.bufPrint(out[0..32], "{d}\x00", .{fv}) catch
        std.fmt.bufPrint(out[0..32], "{e}\x00", .{fv}) catch |err| {
        // A silent empty buffer reads as 0 with no reason anywhere: name the
        // value that did not fit and set the API's last error.
        log("AIL_ftoa: cannot format {d} ({any}); output buffer is too small\n", .{ v, err });
        openmiles.setLastError("AIL_ftoa: value does not fit in the output buffer");
        out[0] = 0;
        return b;
    };
    return b;
}
pub fn AIL_get_event_contents(a0: ?*anyopaque, a1: ?*anyopaque, a2: ?*anyopaque) callconv(.winapi) i32 {
    // (SoundBank* bank, char const* name, U8 const** out_event)
    const b: *openmiles.Bank = @ptrCast(@alignCast(a0 orelse return 0));
    const name_p = a1 orelse return 0;
    const name = openmiles.boundedCString(@ptrCast(name_p), openmiles.max_caller_string_bytes) orelse return 0;
    const out: *?[*]const u8 = @ptrCast(@alignCast(a2 orelse return 0));
    if (b.findEventContents(name)) |ev| {
        out.* = ev;
        return 1;
    }
    out.* = null;
    return 0;
}
pub fn AIL_get_marker_list(_: ?*anyopaque, _: ?*anyopaque) callconv(.winapi) isize {
    // SDK returns a handle to the named sound's marker list, or 0 for none.
    // The soundbank marker subsystem is not modelled.
    return 0;
}
pub fn AIL_get_soundbank_filename(bank: ?*anyopaque) callconv(.winapi) ?*anyopaque {
    const b: *openmiles.Bank = @ptrCast(@alignCast(bank orelse return null));
    return @ptrCast(@constCast(b.filename.ptr));
}
pub fn AIL_get_soundbank_mem_usage(bank: ?*anyopaque) callconv(.winapi) i32 {
    const b: *openmiles.Bank = @ptrCast(@alignCast(bank orelse return 0));
    return b.metaSize();
}
pub fn AIL_indent(_: i32) callconv(.c) void {}
// SDK (miscutil.cpp): S32 AIL_mem_close(HMEMDUMP, void** buf, U32* size). Returns
// 1 on success, 0 only if the output allocation fails; a NULL handle returns 1
// and writes nothing (body guarded by `if (m)`). `size` is written
// independently of `buf`.
pub fn AIL_mem_close(mem: ?*anyopaque, data_out: ?*?*anyopaque, size_out: ?*u32) callconv(.winapi) i32 {
    const m: *MemStream = @ptrCast(@alignCast(mem orelse return 1));
    // Claim by address first, touching no field: a repeat close names
    // freed memory. See `claimHandleRelease` in root.zig.
    if (!openmiles.claimHandleRelease(.mem_stream, @intFromPtr(m))) {
        log("AIL_mem_close: this handle has already been released; the close is ignored\n", .{});
        if (data_out) |d| d.* = null;
        if (size_out) |s| s.* = 0;
        return 1;
    }
    ceilings.releaseSlot(&live_mem_streams);
    var ret: i32 = 1;
    if (size_out) |s| s.* = @intCast(@min(m.len, @as(usize, std.math.maxInt(u32)))); // SDK: *size = m->totalsize; m.len is never clamped, so saturate as AIL_mem_size does
    if (data_out) |d| {
        if (m.len > 0) {
            if (std.c.malloc(m.len)) |raw| {
                const out: [*]u8 = @ptrCast(raw);
                @memcpy(out[0..m.len], m.buf[0..m.len]);
                d.* = raw;
            } else {
                d.* = null;
                ret = 0; // SDK sets ret=0 when the copy buffer can't be allocated
                log("AIL_mem_close: cannot allocate {d} bytes for the output copy; the stream closes with no data handed back\n", .{m.len});
            }
        } else {
            d.* = null;
        }
    }
    if (m.owns) openmiles.global_allocator.*.free(m.buf);
    openmiles.global_allocator.*.destroy(m);
    return ret;
}
// Real MSS: AIL_mem_create() @0: an empty, growable in-memory write stream
// (writes append and grow the buffer; see AIL_mem_close).
pub fn AIL_mem_create() callconv(.winapi) ?*anyopaque {
    const buf = openmiles.global_allocator.*.alloc(u8, 0) catch {
        openmiles.setLastError("AIL_mem_create: cannot allocate the stream");
        return null;
    };
    const m = MemStream.create(buf, 0, true, true) orelse {
        openmiles.global_allocator.*.free(buf);
        return null;
    };
    return @ptrCast(m);
}
pub fn AIL_mem_create_from_existing(data: ?*anyopaque, size: i32) callconv(.winapi) ?*anyopaque {
    const d = data orelse return null;
    if (size <= 0) return null;
    // The ABI carries (pointer, size) with no extent proof: a size past the
    // whole-file load bound is a lying length, and slicing it would hand
    // AIL_mem_read/close a view past the caller's allocation. Refuse it, as
    // Sample.load does.
    if (@as(u64, @intCast(size)) > openmiles.max_file_load_bytes) return null;
    const view = @as([*]u8, @ptrCast(d))[0..@intCast(size)];
    const m = MemStream.create(view, @intCast(size), false, true) orelse return null;
    return @ptrCast(m);
}
pub fn AIL_mem_error(mem: ?*anyopaque) callconv(.winapi) i32 {
    const m: *MemStream = @ptrCast(@alignCast(mem orelse return 1));
    return if (m.err) 1 else 0;
}
pub fn AIL_mem_open(data: ?*anyopaque, size: i32) callconv(.winapi) ?*anyopaque {
    const d = data orelse return null;
    if (size < 0) return null;
    // Same lying-length refusal as AIL_mem_create_from_existing: past the
    // bound the view reaches past the caller's allocation.
    if (@as(u64, @intCast(size)) > openmiles.max_file_load_bytes) return null;
    const view = @as([*]u8, @ptrCast(@constCast(d)))[0..@intCast(size)];
    const m = MemStream.create(view, @intCast(size), false, false) orelse return null;
    return @ptrCast(m);
}
pub fn AIL_mem_pos(mem: ?*anyopaque) callconv(.winapi) i32 {
    const m: *MemStream = @ptrCast(@alignCast(mem orelse return 0));
    return @intCast(@min(m.pos, @as(usize, std.math.maxInt(i32))));
}
pub fn AIL_mem_printc(mem: ?*anyopaque, c: i32) callconv(.winapi) i32 {
    var ch: [1]u8 = .{@truncate(@as(u32, @bitCast(c)))};
    return AIL_mem_write(mem, &ch, 1);
}
// Variadic, so implemented in C (src/bindings/c_impl.c, as AIL_sprintf) and
// exported by a /EXPORT: directive in main.zig. It appends through
// openmiles_mem_write_fn, a C function-pointer global MemStream.create sets to
// memWriteC; a pointer, not a Zig symbol, so the C object also links into
// binaries without this module.
pub extern fn AIL_mem_printf(mem: ?*anyopaque, fmt: ?[*:0]const u8, ...) callconv(.c) i32;
const MemWriteFn = fn (?*anyopaque, ?*const anyopaque, i32) callconv(.c) i32;
extern var openmiles_mem_write_fn: ?*const MemWriteFn;
fn memWriteC(mem: ?*anyopaque, src: ?*const anyopaque, n: i32) callconv(.c) i32 {
    return AIL_mem_write(mem, @constCast(src), n);
}
pub fn AIL_mem_prints(mem: ?*anyopaque, str: ?*anyopaque) callconv(.winapi) i32 {
    const sp = str orelse return 0;
    const cstr: [*:0]const u8 = @ptrCast(sp);
    const len = std.mem.len(cstr);
    if (len == 0) return 0;
    // A string past the load bound refuses, as AIL_mem_write refuses its
    // count, rather than truncating to maxInt(i32) and copying toward it.
    if (@as(u64, @intCast(len)) > openmiles.max_file_load_bytes) return 0;
    return AIL_mem_write(mem, @ptrCast(@constCast(sp)), @intCast(len));
}
pub fn AIL_mem_read(mem: ?*anyopaque, dst: ?*anyopaque, n: i32) callconv(.winapi) i32 {
    const m: *MemStream = @ptrCast(@alignCast(mem orelse return 0));
    const d = dst orelse return 0;
    if (n <= 0) return 0;
    // The count sizes the destination write: refuse a count past the load
    // bound, as AIL_mem_write does, rather than copy toward it. A lying
    // count over a short destination writes past the caller's allocation;
    // clamping to the bound still exceeds any real destination.
    if (@as(u64, @intCast(n)) > openmiles.max_file_load_bytes) return 0;
    const want: usize = @intCast(n);
    const avail = if (m.pos < m.len) m.len - m.pos else 0;
    const take = @min(want, avail);
    @memcpy(@as([*]u8, @ptrCast(d))[0..take], m.buf[m.pos .. m.pos + take]);
    m.pos += take;
    return @intCast(take);
}
pub fn AIL_mem_seek(mem: ?*anyopaque, pos: i32) callconv(.winapi) i32 {
    const m: *MemStream = @ptrCast(@alignCast(mem orelse return -1));
    const p: usize = if (pos < 0) 0 else @intCast(pos);
    m.pos = @min(p, m.len);
    return @intCast(m.pos);
}
pub fn AIL_mem_size(mem: ?*anyopaque) callconv(.winapi) i32 {
    const m: *MemStream = @ptrCast(@alignCast(mem orelse return 0));
    return @intCast(@min(m.len, @as(usize, std.math.maxInt(i32))));
}
pub fn AIL_mem_write(mem: ?*anyopaque, src: ?*anyopaque, n: i32) callconv(.winapi) i32 {
    const m: *MemStream = @ptrCast(@alignCast(mem orelse return 0));
    const sp = src orelse return 0;
    if (n <= 0 or !m.writable) return 0;
    const want: usize = @intCast(n);
    // A count past the whole-file load bound is a lying length over a shorter
    // source: refuse it (transfer nothing, flag the truncated-write error)
    // rather than grow toward it and copy. Counts within the bound keep the
    // grow/truncate contract below.
    if (@as(u64, want) > openmiles.max_file_load_bytes) {
        m.err = true;
        return 0;
    }
    // Owned write streams grow to fit (AIL_mem_create semantics); views over
    // caller memory are fixed and truncate at the buffer end. Capacity grows
    // geometrically so many small AIL_mem_write calls stay amortized O(n), not
    // O(n^2). `m.len` tracks valid bytes; slack past it is never read back.
    if (m.owns and m.pos +| want > m.buf.len) {
        // Cap owned growth at readWholeFile's file-image bound: the count is
        // game-supplied, and unbounded doubling makes one write an arbitrary
        // allocation (input.zig caps its ring the same way). Past the cap the
        // write truncates below and flags the error, as a failed realloc does.
        const capped_want = @min(m.pos +| want, @as(usize, @intCast(openmiles.max_file_load_bytes)));
        const new_cap = @max(capped_want, m.buf.len *| 2);
        const new_cap_capped = @min(new_cap, @as(usize, @intCast(openmiles.max_file_load_bytes)));
        if (new_cap_capped > m.buf.len) {
            if (openmiles.global_allocator.*.realloc(m.buf, new_cap_capped)) |nb| {
                m.buf = nb;
            } else |err| {
                // m.err reaches only a caller asking AIL_mem_error; log the
                // failed growth so a short count has a cause in the log.
                log("AIL_mem_write: cannot grow stream to {d} bytes ({any}); the write truncates at {d} bytes\n", .{ new_cap_capped, err, m.buf.len });
            }
        }
    }
    const room = if (m.pos < m.buf.len) m.buf.len - m.pos else 0;
    const take = @min(want, room);
    if (take < want) m.err = true; // truncated write
    @memcpy(m.buf[m.pos .. m.pos + take], @as([*]const u8, @ptrCast(sp))[0..take]);
    m.pos += take;
    if (m.pos > m.len) m.len = m.pos;
    return @intCast(take);
}
// AIL_next_event_step(eventString, &stepInfo, buffer, bufferSize): decodes the
// next step of the NUL-terminated event text into an EVENT_STEP_INFO in the
// caller's scratch buffer; returns the pointer past this step, or null at end.
pub fn AIL_next_event_step(event_string: ?*const anyopaque, step_out: ?*?*openmiles.event.EVENT_STEP_INFO, buffer: ?*anyopaque, buffer_size: i32) callconv(.winapi) ?*const anyopaque {
    const p: [*:0]const u8 = @ptrCast(event_string orelse return null);
    const buf = buffer orelse return null;
    const ssz = @sizeOf(openmiles.event.EVENT_STEP_INFO);
    if (buffer_size < 0 or @as(usize, @intCast(buffer_size)) < ssz) return null;
    const info: *openmiles.event.EVENT_STEP_INFO = @ptrCast(@alignCast(buf));
    // Strings are copied into the buffer space following the struct.
    const scratch_ptr: [*]u8 = @as([*]u8, @ptrCast(buf)) + ssz;
    const scratch = scratch_ptr[0 .. @as(usize, @intCast(buffer_size)) - ssz];
    const next = openmiles.event.nextStep(p, info, scratch) orelse {
        if (step_out) |so| so.* = info;
        return null;
    };
    if (step_out) |so| so.* = info;
    return @ptrCast(next);
}
pub fn AIL_open_soundbank(filename: ?*anyopaque, name: ?*anyopaque) callconv(.winapi) ?*anyopaque {
    const fn_ptr = filename orelse return null;
    const fname: [*:0]const u8 = @ptrCast(fn_ptr);
    const fname_slice = openmiles.boundedCString(fname, std.fs.max_path_bytes) orelse {
        openmiles.setLastError("Failed to read sound bank file");
        return null;
    };
    // Read the file via the configured callbacks / filesystem.
    const image = openmiles.readWholeFile(fname_slice) catch |err| {
        log("AIL_open_soundbank: read '{s}' failed ({any})\n", .{ fname_slice, err });
        openmiles.setLastError("Failed to read sound bank file");
        return null;
    };
    defer openmiles.global_allocator.*.free(image);
    const bank = openmiles.soundbank.loadFromMemory(openmiles.global_allocator.*, fname_slice, image) catch |err| {
        log("AIL_open_soundbank: parse '{s}' failed ({any})\n", .{ fname_slice, err });
        openmiles.setLastError("Failed to open sound bank");
        return null;
    };
    // Optional name check over the raw bytes the fixed four-byte
    // SoundBankName field holds, not the character-cut read-back
    // (bank.name() drops a character the field cut in half) and not the
    // caller's length: a caller name longer than the field matches only
    // where the field cut it, in bytes comparing over the field width.
    // Folded whole-string, so a decomposed caller spelling matches the
    // precomposed field (and vice versa) where bytes past the read-back
    // length are real alphabet, not the cut.
    if (name) |np| {
        const want: [*:0]const u8 = @ptrCast(np);
        const want_s = openmiles.boundedCString(want, openmiles.max_caller_string_bytes) orelse {
            openmiles.setLastError("Failed to open sound bank");
            return null;
        };
        const have_s = bank.nameField();
        const width = openmiles.soundbank.bank_name_field_bytes;
        // A caller name longer than the field differs past it, unless the
        // folded forms agree over the field width and nothing follows the
        // cut character. Comparing over the shorter alone would open a
        // "TST" bank for "TSTX".
        const folded_match = blk: {
            if (openmiles.textkey.eqlFolded(have_s, want_s)) break :blk true;
            // A field that ended at its NUL spells the whole name: a
            // longer caller name differs in the byte after it.
            if (have_s.len < width) break :blk false;
            // A full field holds a byte prefix of the name, cut wherever
            // four bytes land (mid-character included). Compare that
            // prefix: the folded caller name's first `width` bytes
            // against the raw field. Cutting the folded name on a
            // character boundary instead would drop the cut character's
            // lead byte and reject "café" against "caf\xC3".
            const folded = openmiles.textkey.allocFolded(std.heap.page_allocator, want_s) catch break :blk false;
            defer std.heap.page_allocator.free(folded);
            if (folded.len <= width) break :blk false;
            if (!openmiles.textkey.eqlFolded(have_s, folded[0..width])) break :blk false;
            // Only the one character the field cut may follow, and
            // nothing after it: the folded remainder past the width
            // must be continuation bytes of the character the field
            // truncated (its lead byte is the field's last), never a
            // new character. "caféx" has an 'x' there and mismatches.
            const rest = folded[width..];
            for (rest) |b| {
                if (b & 0xC0 != 0x80) break :blk false;
            }
            break :blk rest.len > 0;
        };
        if (have_s.len == 0 or !folded_match) {
            bank.deinit();
            openmiles.setLastError("Bank name mismatch");
            return null;
        }
    }
    return @ptrCast(bank);
}
pub fn AIL_output_filter_driver_property(_: ?*anyopaque, _: ?*anyopaque, _: ?*anyopaque, _: ?*anyopaque, _: ?*anyopaque) callconv(.winapi) i32 {
    // No output-filter driver is opened in this build (AIL_digital_output_filter
    // returns null, its property enumeration is empty): RIB_NOT_FOUND, touching
    // no buffer, like AIL_filter_property/sample_stage_property for a missing
    // property. RIB_NOERR (0) would report a set that never happened.
    return RIB_NOT_FOUND;
}
pub fn AIL_platform_property(_: ?*anyopaque, _: i32, _: ?*anyopaque, _: ?*anyopaque, _: ?*anyopaque) callconv(.winapi) i32 {
    // Same contract: no platform property is registered in this build, so
    // every name is not-found, not a silent success.
    return RIB_NOT_FOUND;
}
pub fn AIL_register_falloff_function_callback(s_opt: ?*Sample, falloff_cb: ?*anyopaque) callconv(.winapi) ?*anyopaque {
    // SDK (m3d.cpp): return the sample's previous falloff callback, then install
    // the new one (null reverts to the engine default). Null sample returns 0.
    const s = s_opt orelse return null;
    const old = s.falloff_cb;
    s.falloff_cb = falloff_cb;
    return old;
}
pub fn AIL_register_trace_callback(_: ?*anyopaque) callconv(.winapi) void {}
// Channel order matches the SDK header: f_left, f_right, b_left, b_right,
// center, sub. v51_levels is stored in exactly this order.
pub fn AIL_sample_51_volume_levels(s_opt: ?*Sample, f_left: ?*f32, f_right: ?*f32, b_left: ?*f32, b_right: ?*f32, center: ?*f32, sub: ?*f32) callconv(.winapi) void {
    const s = s_opt orelse return;
    if (f_left) |p| p.* = s.v51_levels[0];
    if (f_right) |p| p.* = s.v51_levels[1];
    if (b_left) |p| p.* = s.v51_levels[2];
    if (b_right) |p| p.* = s.v51_levels[3];
    if (center) |p| p.* = s.v51_levels[4];
    if (sub) |p| p.* = s.v51_levels[5];
}
pub fn AIL_sample_51_volume_pan(s_opt: ?*Sample, volume: ?*f32, pan: ?*f32, fb_pan: ?*f32, center_level: ?*f32, lfe_level: ?*f32) callconv(.winapi) void {
    const s = s_opt orelse return;
    // Return the params the app set verbatim (the SDK getter returns save_*),
    // not values derived from the channel levels. Exact floats, not quantized.
    if (volume) |p| p.* = s.save_vol_f;
    if (pan) |p| p.* = s.save_pan_f;
    if (fb_pan) |p| p.* = s.v51_fb_pan;
    if (center_level) |p| p.* = s.v51_center_level;
    if (lfe_level) |p| p.* = s.v51_sub_level;
}
pub fn AIL_sample_buffer_available(s_opt: ?*Sample) callconv(.winapi) i32 {
    const s = s_opt orelse return -1; // SDK (wavefile.cpp) returns -1 on null, not 0
    if (!s.stream_active) return 0;
    return if (s.stream_src.bufferReady() >= 0) 1 else 0;
}
pub fn AIL_sample_buffer_count(s_opt: ?*Sample) callconv(.winapi) i32 {
    // SDK (wavefile.cpp): return S->n_buffers verbatim, 0 for a null handle.
    const s = s_opt orelse return 0;
    return s.n_buffers;
}
pub fn AIL_sample_channel_count(s_opt: ?*Sample, mask: ?*u32) callconv(.winapi) i32 {
    const s = s_opt orelse return 0;
    const ch: i32 = @intCast(s.channelCount());
    // SDK returns S->channel_mask verbatim: ~0U ("default mapping") for standard
    // mono/stereo WAVs, an explicit mask only for WAVEFORMATEXTENSIBLE / set_info.
    if (mask) |m| m.* = s.channel_mask;
    return ch;
}
pub fn AIL_sample_loop_block(s_opt: ?*Sample, loop_start: ?*i32, loop_end: ?*i32) callconv(.winapi) i32 {
    const s = s_opt orelse return 0;
    const bpf: u64 = s.bytesPerFrame();
    const sat = std.math.maxInt(i32);
    // Setter units: bytes of the sample's own data (compressed blocks for IMA
    // ADPCM).
    if (loop_start) |p| p.* = @intCast(@min(openmiles.loopByteOfFrame(s, s.loop_start_frame, bpf), sat));
    if (loop_end) |p| p.* = @intCast(@min(openmiles.loopByteOfFrame(s, s.loop_end_frame, bpf), sat));
    // SDK (AIL_API_sample_loop_block) returns orig_loop_count, not a found-flag.
    return s.loop_count;
}
pub fn AIL_sample_output_levels(_: ?*anyopaque, _: ?*anyopaque, _: ?*anyopaque, _: ?*anyopaque, _: i32) callconv(.winapi) f32 {
    return 0;
}
pub fn AIL_sample_playback_delay(s_opt: ?*Sample) callconv(.winapi) i32 {
    const s = s_opt orelse return 0;
    return s.v9_playback_delay;
}
pub fn AIL_sample_playback_rate_factor(s_opt: ?*Sample) callconv(.winapi) f32 {
    const s = s_opt orelse return 0.0; // SDK (wavefile.cpp): null handle -> 0, not the 1.0 default
    return if (s.v7_rate_factor > 0) s.v7_rate_factor else 1.0;
}
pub fn AIL_sample_speaker_scale_factors(s_opt: ?*Sample, dest_speaker_indexes: ?[*]const i32, levels: ?[*]f32, n_levels: i32) callconv(.winapi) void {
    // Inverse of the setter (wavefile.cpp): read each mapped speaker's stored
    // level back out. Guards on null args / n_levels == 0.
    const s = s_opt orelse return;
    const dest = dest_speaker_indexes orelse return;
    const lv = levels orelse return;
    if (n_levels <= 0) return;
    walkSpeakerLevels(s, dest, n_levels, lv, .get);
}
pub fn AIL_sample_stage_property(sample: ?*anyopaque, stage: i32, name_p: ?*anyopaque, channel: i32, before_value: ?*anyopaque, new_value: ?*anyopaque, after_value: ?*anyopaque) callconv(.winapi) i32 {
    // SDK (mss.h): AIL_sample_stage_property(HSAMPLE S, SAMPLESTAGE
    // stage, C8 const *name, S32 channel, void *before_value,
    // void const *new_value, void *after_value). The macro
    // AIL_filter_sample_property(S, name, ...) is this call at SP_FILTER_0,
    // channel -1. Filter stages route to the attached filter; other stages
    // report RIB_NOT_FOUND (no provider owns Cutoff/Order there).
    _ = channel;
    return sampleStageProperty(sample, stage, name_p, before_value, new_value, after_value);
}

/// Shared body of the 7-arg (v8+) and 6-arg (v7) stage-property spells.
fn sampleStageProperty(sample: ?*anyopaque, stage: i32, name_p: ?*anyopaque, before_value: ?*anyopaque, new_value: ?*anyopaque, after_value: ?*anyopaque) i32 {
    const smp = sample orelse return RIB_NOT_FOUND;
    const nm = name_p orelse return RIB_NOT_FOUND;
    if (stage < sp_filter_first or stage > sp_filter_last) return RIB_NOT_FOUND;
    const sm: *Sample = @ptrCast(@alignCast(smp));
    const f = sm.attached_filter orelse return RIB_NOT_FOUND;
    const name = openmiles.boundedCString(@ptrCast(nm), openmiles.max_caller_string_bytes) orelse return RIB_NOT_FOUND;
    return filterPropertyOn(f, name, before_value, new_value, after_value);
}
// v7 uses a 6-argument @24 form; 8.x and later take the 7-arg @28 form. 6.x
// does not export this name at all.
pub fn AIL_sample_stage_property_v7(sample: ?*anyopaque, stage: i32, name_p: ?*anyopaque, channel: i32, before_value: ?*anyopaque, new_value: ?*anyopaque) callconv(.winapi) i32 {
    // v7 @24 form: the 7-arg (sample, stage, name, channel, before,
    // new, after) minus the trailing after_value slot, so there is no
    // after copy to make.
    _ = channel;
    return sampleStageProperty(sample, stage, name_p, before_value, new_value, null);
}
// The save_volume reconstruction shared by the f_left>0 and b_left>0 branches
// of AIL_API_set_sample_51_volume_levels (wavefile.cpp).
fn recon51Volume(save_pan: f32, save_fb_pan: f32, f_left: f32, f_right: f32, b_left: f32, b_right: f32) f32 {
    if (save_pan > openmiles.mss_epsilon) {
        return if (save_fb_pan > openmiles.mss_epsilon)
            b_right * openmiles.invPanPow03(save_pan * save_fb_pan)
        else
            f_right * openmiles.invPanPow03(save_pan);
    } else {
        return if (save_fb_pan > openmiles.mss_epsilon)
            b_left * openmiles.invPanPow03(save_fb_pan)
        else
            f_left;
    }
}
// r/(r+1) with the overflow limit taken explicitly: a level ratio whose
// ^(10/3) power overflows to +inf means an extreme pan (1.0), not NaN.
fn panFromRatio(r: f32) f32 {
    if (std.math.isInf(r)) return if (r > 0) 1.0 else 0.0;
    if (std.math.isNan(r)) return 0.5; // non-finite input levels stay neutral
    return r / (r + 1);
}
// pow(ratio_level, 10/3) for a level ratio: a negative level's ratio is
// negative, and pow(negative, 10/3) is NaN (which panFromRatio would read as
// centre). Levels play out as magnitudes, so the ratio clamps at 0 first.
fn panRatioPow(numerator: f32, denominator: f32) f32 {
    const raw = numerator / denominator;
    // Finite negative ratios clamp at 0; non-finite ratios (Inf/Inf NaN,
    // overflow +Inf) pass through to panFromRatio's neutral/limit handling.
    const rl = if (std.math.isFinite(raw)) @max(raw, 0.0) else raw;
    return openmiles.panRatioPow10_3(rl);
}
// SDK header order: (S, f_left, f_right, b_left, b_right, center, sub).
pub fn AIL_set_sample_51_volume_levels(s_opt: ?*Sample, f_left: f32, f_right: f32, b_left: f32, b_right: f32, center: f32, sub: f32) callconv(.winapi) void {
    const s = s_opt orelse return;
    s.v51_levels = .{ f_left, f_right, b_left, b_right, center, sub }; // canonical order, round-trips via the getter

    // Reconstruct save_pan/save_fb_pan/save_volume exactly as
    // AIL_API_set_sample_51_volume_levels does, so a later volume_pan query
    // reflects them (inverts AIL_set_sample_51_volume_pan).
    var save_pan: f32 = 0.5;
    var save_fb_pan: f32 = 0.5;
    var save_volume: f32 = 0;
    if (f_left > openmiles.mss_epsilon) {
        save_pan = panFromRatio(panRatioPow(f_right, f_left));
        save_fb_pan = panFromRatio(panRatioPow(b_left, f_left));
        save_volume = recon51Volume(save_pan, save_fb_pan, f_left, f_right, b_left, b_right);
    } else if (b_left > openmiles.mss_epsilon) {
        save_pan = panFromRatio(panRatioPow(b_right, b_left));
        save_fb_pan = 1.0 - panFromRatio(panRatioPow(f_left, b_left));
        save_volume = recon51Volume(save_pan, save_fb_pan, f_left, f_right, b_left, b_right);
    } else if (f_right > openmiles.mss_epsilon) {
        save_fb_pan = panFromRatio(panRatioPow(b_right, f_right));
        save_pan = 1.0;
        save_volume = if (save_fb_pan > openmiles.mss_epsilon) b_right * openmiles.invPanPow03(save_fb_pan) else f_right;
    } else if (b_right > openmiles.mss_epsilon) {
        save_pan = 1.0;
        save_fb_pan = 1.0;
        save_volume = b_right;
    } else {
        save_pan = 0.5;
        save_fb_pan = 0.5;
        save_volume = 0;
    }
    // An infinite level over an infinite save_volume is Inf/Inf = NaN even
    // though neither operand is NaN: keep only a finite quotient.
    const center_ratio: f32 = blk: {
        if (!(save_volume > openmiles.mss_epsilon) or std.math.isNan(center)) break :blk 0;
        const q = center / save_volume;
        break :blk if (std.math.isFinite(q)) q else 0;
    };
    const sub_ratio: f32 = blk: {
        if (!(save_volume > openmiles.mss_epsilon) or std.math.isNan(sub)) break :blk 0;
        const q = sub / save_volume;
        break :blk if (std.math.isFinite(q)) q else 0;
    };

    // Engine is stereo: drive output from the front L/R pair (sets quantized
    // save_*, overwritten with the exact reconstruction below). NaN fails safe
    // to silence: clamp() maps NaN to the upper bound (full volume), which the
    // 2D AIL_set_sample_volume_levels path also guards against.
    const peak: f32 = @max(f_left, f_right);
    s.setVolume(openmiles.unitToMidi127(openmiles.clampUnitOr(peak, 0.0)));
    const sum = f_left + f_right;
    if (sum > openmiles.mss_epsilon) {
        // Two infinite levels give a NaN ratio, which clamp() would pass to
        // setPan as the upper bound (hard right).
        const balance = f_right / sum;
        s.setPan(openmiles.unitToMidi127(openmiles.clampUnitOr(balance, 0.5)));
    }

    // Store the reconstructed save_* (the F32 getter returns volume = save_volume^(6/10)).
    // A non-finite save_volume would be handed back verbatim while the engine
    // plays the clamped peak above.
    s.save_pan_f = openmiles.clampUnitOr(save_pan, 0.5);
    s.save_vol_f = if (std.math.isFinite(save_volume)) openmiles.invVolumePow06(@max(save_volume, 0.0)) else openmiles.clampUnitOr(peak, 0.0);
    s.original_pan = openmiles.unitToMidi127(s.save_pan_f);
    s.original_volume = openmiles.unitToMidi127(openmiles.clampUnitOr(s.save_vol_f, 0.0));
    s.v51_fb_pan = openmiles.clampUnitOr(save_fb_pan, 0.5);
    s.v51_center_level = center_ratio;
    s.v51_sub_level = sub_ratio;
}
// SDK order (wavefile.cpp): (S, volume, pan, fb_pan, center_level, sub_level).
pub fn AIL_set_sample_51_volume_pan(s_opt: ?*Sample, volume: f32, pan: f32, fb_pan: f32, center_level: f32, sub_level: f32) callconv(.winapi) void {
    const s = s_opt orelse return;
    // NaN fails safe (silence, centre): clamp() alone maps NaN to the upper
    // bound, i.e. garbage input -> full volume / hard pan.
    const v = openmiles.clampUnitOr(volume, 0.0);
    const p = openmiles.clampUnitOr(pan, 0.5);
    const fb = openmiles.clampUnitOr(fb_pan, 0.5);
    // The 6 channel levels exactly as AIL_API_set_sample_51_volume_pan computes
    // them. v51_fb_pan/center/sub are stored after setVolumePanF below, which
    // resets them to 2D-neutral defaults.
    const sv = openmiles.volumePow(v);
    const front: f32 = if (fb == 0.5) openmiles.pan_center_factor else openmiles.panPow03(1.0 - fb);
    const back: f32 = if (fb == 0.5) openmiles.pan_center_factor else openmiles.panPow03(fb);
    // Pan law on p alone: the SDK's p == fb arm evaluates front/back at
    // fb == p, so both arms are sv * panlaw(p).
    const pan_left: f32 = if (p == 0.5) openmiles.pan_center_factor else openmiles.panPow03(1.0 - p);
    const pan_right: f32 = if (p == 0.5) openmiles.pan_center_factor else openmiles.panPow03(p);
    const left: f32 = sv * pan_left;
    const right: f32 = sv * pan_right;
    // Drive the stereo engine first (setVolumePanF writes v51_levels[0..1] as
    // the 2D pair), then store the full 5.1 set so it is not clobbered.
    // Non-finite center/sub keep the previous level (the getter returns them
    // verbatim, and NaN/Inf would reach every later levels query), as the cone
    // setter does per axis. Captured before setVolumePanF resets both to 1.0.
    const cl = if (std.math.isFinite(center_level)) center_level else s.v51_center_level;
    const sl = if (std.math.isFinite(sub_level)) sub_level else s.v51_sub_level;
    // setVolumePanF recomputes sv/left/right from the same clamped v/p:
    // hand it the terms above instead of a second pow set.
    s.setVolumePanFTerms(volume, pan, .{ .gain = sv, .lr_left = pan_left, .lr_right = pan_right });
    s.original_volume = openmiles.unitToMidi127(v);
    s.original_pan = openmiles.unitToMidi127(p);
    s.v51_fb_pan = fb;
    s.v51_center_level = cl;
    s.v51_sub_level = sl;
    // SDK channel order (f_left, f_right, b_left, b_right, center, sub).
    s.v51_levels[0] = left * front; // f_left
    s.v51_levels[1] = right * front; // f_right
    s.v51_levels[2] = left * back; // b_left
    s.v51_levels[3] = right * back; // b_right
    s.v51_levels[4] = sv * cl; // center
    s.v51_levels[5] = sv * sl; // sub
}
// SDK: AIL_API_set_sample_buffer_count returns 0 for n_buffers outside the
// transport's [min_slots, max_slots], else sets the ring count and returns 1.
pub fn AIL_set_sample_buffer_count(s_opt: ?*Sample, n_buffers: i32) callconv(.winapi) i32 {
    const s = s_opt orelse return 0;
    if (n_buffers < openmiles.StreamSource.min_slots or n_buffers > openmiles.StreamSource.max_slots) return 0;
    s.n_buffers = n_buffers;
    // Keep a streaming transport's slots in sync with the configured ring,
    // through the setter: the audio thread walks the ring by this count.
    if (s.stream_active) s.stream_src.setSlotCount(@intCast(n_buffers));
    return 1;
}
pub fn AIL_set_sample_is_3D(s_opt: ?*Sample, is_3D: i32) callconv(.winapi) i32 {
    const s = s_opt orelse return 0;
    // SDK (wavefile.cpp): store onoff verbatim, return the previous value.
    const old = s.is_3D;
    s.is_3D = is_3D;
    if (s.is_initialized) ma.ma_sound_set_spatialization_enabled(&s.sound, if (is_3D != 0) ma.MA_TRUE else ma.MA_FALSE);
    return old;
}
pub fn AIL_set_sample_playback_delay(s_opt: ?*Sample, delay_ms: i32) callconv(.winapi) void {
    const s = s_opt orelse return;
    // A changed delay is a new start: clear is_started so the next start
    // re-applies it. Re-setting the same delay keeps a playing voice
    // playing (a duplicate start stays a no-op).
    if (s.v9_playback_delay != delay_ms) s.is_started.store(false, .release);
    s.v9_playback_delay = delay_ms;
}
pub fn AIL_set_sample_playback_rate_factor(s_opt: ?*Sample, factor: f32) callconv(.winapi) void {
    const s = s_opt orelse return;
    // SDK (AIL_API_set_sample_playback_rate_factor): a factor <= 0 is ignored.
    // It composes with the playback rate (effective rate = rate*factor), not
    // overwriting it. NaN also fails `factor <= 0`, so require finite: NaN/Inf
    // would poison every pitch and ms position.
    if (!(factor > 0) or !std.math.isFinite(factor)) return;
    s.v7_rate_factor = factor;
    s.applyEffectivePitch();
}
const speaker_mod = openmiles.speaker;
// Not re-exported: the routing table's one owner is utils/speaker.zig, reached
// (by tests too) through openmiles.speaker.
const SPK_MAX_INDEX = speaker_mod.SPK_MAX_INDEX;
const SPK_X = speaker_mod.SPK_X;
fn speakerRow(s: *Sample) *const [SPK_MAX_INDEX + 1]i8 {
    const logical = @min(@as(usize, s.driver.engine_channels), speaker_mod.max_logical_channels);
    return &speaker_mod.output_speaker_index[logical];
}

// Shared walk of the speaker scale factors: `.get` reads each mapped
// speaker's stored level back out (unmapped/invalid read as 0, as in the
// v7 channel-levels getter, not the caller's stale slot value); `.set`
// stores the caller's level per mapped speaker, skipping unmapped ones.
// The walk is capped at spk_count: an uncapped `n_levels` reads dest past
// an array sized to the SDK's MSS_SPEAKER range before the per-entry
// range check can skip it.
const SpeakerWalk = enum { get, set };
fn walkSpeakerLevels(s: *Sample, dest: [*]const i32, n_levels: i32, levels: [*]f32, walk: SpeakerWalk) void {
    const row = speakerRow(s);
    const n_capped: usize = @min(@as(usize, @intCast(n_levels)), speaker_mod.spk_count);
    var i: usize = 0;
    while (i < n_capped) : (i += 1) {
        const spk = dest[i];
        if (spk < 0 or spk > SPK_MAX_INDEX) {
            if (walk == .get) levels[i] = 0.0;
            continue;
        }
        const chan = row[@intCast(spk)];
        switch (walk) {
            .get => levels[i] = if (chan != SPK_X) s.speaker_levels[@intCast(chan)] else 0.0,
            .set => {
                if (chan != SPK_X) s.speaker_levels[@intCast(chan)] = levels[i];
            },
        }
    }
}
pub fn AIL_set_sample_speaker_scale_factors(s_opt: ?*Sample, dest_speaker_indexes: ?[*]const i32, levels: ?[*]const f32, n_levels: i32) callconv(.winapi) void {
    // SDK (wavefile.cpp): map each MSS_SPEAKER to a driver channel and store the
    // level there; skip unmapped speakers. Guards on null args / n_levels == 0.
    const s = s_opt orelse return;
    const dest = dest_speaker_indexes orelse return;
    const lv = levels orelse return;
    if (n_levels <= 0) return;
    walkSpeakerLevels(s, dest, n_levels, @constCast(lv), .set);
}
pub fn AIL_sound_asset_filename(_: ?*anyopaque, _: i32) callconv(.winapi) void {}
pub fn AIL_stricmp(a: ?*anyopaque, b: ?*anyopaque) callconv(.winapi) i32 {
    return AIL_strnicmp(a, b, std.math.maxInt(u32));
}
pub fn AIL_strnicmp(a: ?*anyopaque, b: ?*anyopaque, n: u32) callconv(.winapi) i32 {
    const pa: [*:0]const u8 = @ptrCast(a orelse return 0);
    const pb: [*:0]const u8 = @ptrCast(b orelse return 0);
    // Identity compare per textkey: full case folding plus NFC, so accented
    // uppercase, decomposed spellings, and Kelvin K agree with their folded
    // forms. `n` bounds bytes of the folded form. Invalid UTF-8 (legacy
    // code-page bytes) falls back to a byte compare in textkey. Each operand
    // is scanned only within the caller-string bound: an unterminated
    // operand refuses as equal (0, the null-operand answer) instead of
    // scanning past its allocation. The terminator need not sit within
    // `n`: strnicmp over the first `n` bytes of a longer string compares
    // them without ever reaching the NUL.
    const sa = openmiles.boundedCString(pa, openmiles.max_caller_string_bytes) orelse return 0;
    const sb = openmiles.boundedCString(pb, openmiles.max_caller_string_bytes) orelse return 0;
    return openmiles.textkey.compareFoldedN(sa, sb, @intCast(n));
}
pub fn AIL_sys_debug(_: ?*anyopaque) callconv(.c) void {}
pub fn AIL_unapply_environment_preset(a0: ?*anyopaque, a1: ?*anyopaque, a2: ?*anyopaque) callconv(.winapi) i32 {
    _ = a0;
    _ = a1;
    _ = a2;
    return 0;
}
pub fn AIL_unapply_sound_preset(a0: ?*anyopaque, a1: ?*anyopaque, a2: ?*anyopaque) callconv(.winapi) i32 {
    _ = a0;
    _ = a1;
    _ = a2;
    return 0;
}

// --- v8-only ABI variants (narrower than the v9 forms) -----------------------
// v8 predates several v9 parameters: an extra event-queue/limit argument on the
// event-step builders, the soundbank "name" argument, the per-marker list arg,
// and the ftoa output buffer. These variants match the exact v8 decorations and
// forward to the v9 implementations, defaulting the parameters v9 added.
// Exception: AIL_sound_asset_filename's v9-shaped body above is a stub; the
// implementation is the v8-named function below. Only v8 exports the name
// (src/main.zig gates it ver 80..80).
// v8 form is @32 (8 args); v9 adds two trailing args (@40).
pub fn AIL_add_control_sounds_event_step_v8(a0: ?*anyopaque, a1: ?*anyopaque, a2: ?*anyopaque, a3: ?*anyopaque, a4: ?*anyopaque, a5: ?*anyopaque, a6: i32, a7: f32) callconv(.winapi) i32 {
    return AIL_add_control_sounds_event_step(a0, a1, a2, a3, a4, a5, a6, a7, 0, 0);
}
// v8 form @8 (2 args); v9 adds a trailing S32 (@12).
pub fn AIL_add_apply_environment_event_step_v8(a0: ?*anyopaque, a1: ?*anyopaque) callconv(.winapi) i32 {
    return AIL_add_apply_environment_event_step(a0, a1, 0);
}
// v8 form @16 (4 args); v9 adds a trailing S32 (@20).
pub fn AIL_add_persist_preset_event_step_v8(a0: ?*anyopaque, a1: ?*anyopaque, a2: ?*anyopaque, a3: ?*anyopaque) callconv(.winapi) i32 {
    return AIL_add_persist_preset_event_step(a0, a1, a2, a3, 0);
}
// v8 form @8 (2 args); v9 dropped the second arg (@4).
pub fn AIL_get_soundbank_filename_v8(a0: ?*anyopaque, a1: ?*anyopaque) callconv(.winapi) ?*anyopaque {
    _ = a1;
    return AIL_get_soundbank_filename(a0);
}
pub fn AIL_add_sound_limit_event_step_v8(a0: ?*anyopaque, a1: ?*anyopaque) callconv(.winapi) i32 {
    return AIL_add_sound_limit_event_step(a0, a1, null);
}
// v8 form is @76 (19 args); v9 adds five trailing args (@96).
pub fn AIL_add_start_sound_event_step_v8(a0: ?*anyopaque, a1: ?*anyopaque, a2: ?*anyopaque, a3: i32, a4: ?*anyopaque, a5: ?*anyopaque, a6: ?*anyopaque, a7: ?*anyopaque, a8: ?*anyopaque, a9: ?*anyopaque, a10: u32, a11: i32, a12: i32, a13: i32, a14: i32, a15: i32, a16: ?*anyopaque, a17: f32, a18: f32) callconv(.winapi) i32 {
    return AIL_add_start_sound_event_step(a0, a1, a2, a3, a4, a5, a6, a7, a8, a9, a10, a11, a12, a13, a14, a15, a16, a17, a18, 0.0, 0.0, 1.0, 0, 0);
}
pub fn AIL_find_marker_in_list_v8(a0: i32, a1: ?*anyopaque) callconv(.winapi) i32 {
    return AIL_find_marker_in_list(a0, a1, null);
}
// The v8 AIL_ftoa takes no caller buffer and returns the formatter's own
// storage (rib.cpp keeps a static one), valid until the next call. Per-thread,
// not process-global: keeps last-call-wins without one thread's digits being
// rewritten under another thread's read.
threadlocal var ftoa_buf: [32]u8 = undefined;
pub fn AIL_ftoa_v8(v: f32) callconv(.winapi) ?*anyopaque {
    return AIL_ftoa(v, &ftoa_buf);
}
pub fn AIL_open_soundbank_v8(filename: ?*anyopaque) callconv(.winapi) ?*anyopaque {
    return AIL_open_soundbank(filename, null);
}
pub fn AIL_register_trace_callback_v8(a0: ?*anyopaque, a1: ?*anyopaque) callconv(.winapi) void {
    _ = a1;
    AIL_register_trace_callback(a0);
}
// AIL_sound_asset_filename(SoundBank* bank, char const* name, char* out_filename)
// @12: writes "*<bankfile><soundfile>", returns the sound's DataLen (hlbank.cpp).
pub fn AIL_sound_asset_filename_v8(bank: ?*anyopaque, name: ?*anyopaque, out: ?*anyopaque) callconv(.winapi) i32 {
    const b: *openmiles.Bank = @ptrCast(@alignCast(bank orelse return -1));
    const nm = openmiles.boundedCString(@ptrCast(name orelse return -1), openmiles.max_caller_string_bytes) orelse return -1;
    const o: [*]u8 = @ptrCast(out orelse return -1);
    return b.soundAssetFilename(nm, o);
}
// MSSDisableThreadLibraryCalls(HMODULE)@4: a v8 DllMain helper; no-op here.
pub fn MSSDisableThreadLibraryCalls(hmodule: ?*anyopaque) callconv(.winapi) void {
    _ = hmodule;
}
