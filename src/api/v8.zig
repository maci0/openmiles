//! MSS v8 additive API. The faithfully-implementable pieces are real here —
//! in-memory I/O (AIL_mem_*), case-insensitive string compares, float-to-ascii,
//! 5.1 volumes mapped to the engine, sample 3D/rate helpers, and the soundbank /
//! event / preset layer. Applying a preset to a live sound still returns a
//! default: a bank preset is not decoded into engine parameters.
//! Signatures from the MSS 9.x SDK mss.h.
const std = @import("std");
const openmiles = @import("openmiles");
const log = openmiles.log;
const Sample = openmiles.Sample;
const ma = openmiles.ma;

const MSS_FIRST: usize = std.math.maxInt(usize);

/// RIB property result codes (mss.h RIBRESULT): the property entry points
/// return RIB_NOERR (0) on success and RIB_NOT_FOUND (2) when the named
/// property does not exist on the target.
const RIB_NOERR: i32 = 0;
const RIB_NOT_FOUND: i32 = 2;

/// RIB_FLOAT subtype for the built-in filter's Cutoff/Order properties.
const RIB_FLOAT: u32 = 3;

/// SAMPLESTAGE values (mss.h): SP_ASI_DECODER = 0, SP_FILTER_0..7 = 1..8,
/// SP_MERGE = 9, N_SAMPLE_STAGES/SP_OUTPUT = 10. Only the filter stages
/// route to a sample's attached filter; every other stage has no
/// provider on a sample in this build.
const sp_filter_first: i32 = 1;
const sp_filter_last: i32 = 8;

/// The v7+ property triplet over one built-in filter property: `before`
/// receives the value before any set, `new_value` (when non-null) is
/// applied through the same clamped setAttribute the 6.x preference
/// spelling uses, and `after` receives the value the set left behind
/// (so a clamped request reports the bound, not the request). Null
/// before/after simply skip their copy. Returns RIB_NOT_FOUND without
/// touching any buffer when the property name is unknown.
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
/// into a caller-supplied RIB entry. `next` is the HMSSENUM cursor in
/// the SDK spelling: MSS_FIRST (-1) or null starts the walk, each hit
/// stores the following index, and exhaustion stores null and returns
/// 0 -- the same terminal-clear contract the 6.x name walk has.
/// `token` carries the property index (0 = Cutoff, 1 = Order), which is
/// what a PROVIDER_property-style dispatch keys on. The entry type is
/// written raw: wire value 1 is RIB_ATTRIBUTE in this build's enum and
/// RIB_PROPERTY in the Miles 9.x header, the same word either way.
fn enumerateFilterProperties(next: *?*anyopaque, entry: *openmiles.RIB_INTERFACE_ENTRY) i32 {
    const names = [_][*:0]const u8{ "Cutoff", "Order" };
    const idx: usize = if (next.* == null or next.* == @as(?*anyopaque, @ptrFromInt(MSS_FIRST))) 0 else @intFromPtr(next.*);
    if (idx >= names.len) {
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
    if (idx >= b.assetCount(kind)) return 0;
    const nm = b.assetName(kind, @intCast(idx)) orelse return 0;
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
        const m = openmiles.global_allocator.create(MemStream) catch {
            openmiles.setLastError("Cannot allocate the memory stream");
            return null;
        };
        m.* = .{ .buf = self_buf, .len = length, .owns = owns, .writable = writable };
        // Every stream AIL_mem_printf can be handed comes from here, so the C
        // side's writer is set before it can be called with a live stream.
        @atomicStore(?*const MemWriteFn, &openmiles_mem_write_fn, &memWriteC, .release);
        return m;
    }
};

// --- WAV cue-point ("marker") parsing -------------------------------------
// A RIFF/WAVE image can carry a 'cue ' chunk (a list of cue points, each with a
// sample offset) and a LIST/adtl/'labl' chunk mapping cue ids to names. These
// helpers walk those chunks with full bounds checking so a malformed/truncated
// image is rejected rather than over-read.

fn wavImageLen(p: [*]const u8) ?usize {
    // RIFF<size>WAVE ; total image = size + 8.
    if (p[0] != 'R' or p[1] != 'I' or p[2] != 'F' or p[3] != 'F') return null;
    if (p[8] != 'W' or p[9] != 'A' or p[10] != 'V' or p[11] != 'E') return null;
    const riff = std.mem.readInt(u32, p[4..8], .little);
    // Reject sizes that overflow the address width (usize is u32 on the
    // shipped x86 build): riff+8 must be representable.
    const sum = @addWithOverflow(@as(usize, riff), 8);
    if (sum[1] != 0) return null;
    // A length that does not overflow can still be an implausible claim on a
    // bare pointer: every other header sniffer here caps the declared size.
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
        // A chunk claiming past the image truncates the walk, not just its
        // own length: stepping by the clamped length lands inside its
        // payload and can match a fourcc there. Same contract as
        // wavSourceFormat in digital.zig and the chunk walks in midi.zig.
        if (@as(usize, csz) > img.len - data) return null;
        if (std.mem.eql(u8, img[i..][0..4], fourcc)) return .{ .off = data, .len = csz };
        i = data + @as(usize, csz) + (csz & 1); // chunks are word-aligned
    }
    return null;
}

/// Name for cue `id` from `list`'s adtl/labl chunks, or null. The returned
/// slice points into the image (NUL-terminated there). Taking the LIST range
/// the caller already found keeps a marker-by-name scan to one chunk walk
/// instead of one per cue checked; it is invariant over the scan.
fn cueLabel(img: []const u8, list: ChunkRange, id: u32) ?[*:0]const u8 {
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
                if (std.mem.indexOfScalar(u8, img[str_start .. data + csz], 0) != null)
                    return @ptrCast(img.ptr + str_start);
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

/// The number of cue points `cue` really holds: its own count field, capped
/// by the records that fit in the chunk. A file may claim more markers than
/// it stores, and the bytes past the last record belong to the chunks after
/// it, so counting the claim would hand out markers assembled from whatever
/// follows. `cue` comes from findCueChunk, so its length holds the count field.
fn cueCountOf(img: []const u8, cue: ChunkRange) u32 {
    const declared = std.mem.readInt(u32, img[cue.off..][0..4], .little);
    return @min(declared, (cue.len - 4) / 24);
}

/// Cue point `n` of an already-located `cue` chunk holding `count` points.
/// Passing both in keeps a per-marker scan from re-walking the chunk list and
/// re-deriving the count for every index; both are invariant over the image.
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
    if (name) |np| np.* = if (findChunk(img, "LIST")) |list| cueLabel(img, list, c.id) else null;
    return @intCast(@min(c.offset, std.math.maxInt(i32)));
}

pub fn AIL_WAV_marker_by_name(wav_image: ?*const anyopaque, name: ?[*:0]const u8) callconv(.winapi) i32 {
    const raw = wav_image orelse return -1;
    const want = name orelse return -1;
    const want_s = std.mem.span(want);
    const p: [*]const u8 = @ptrCast(raw);
    const len = wavImageLen(p) orelse return -1;
    const img = p[0..len];
    const cue = findCueChunk(img) orelse return -1;
    const count = cueCountOf(img, cue);
    if (count == 0) return -1;
    // The cue chunk, its count, and the LIST chunk are fixed for this image:
    // locate each once instead of re-walking the chunk list per marker (and
    // per label lookup, which re-found LIST again).
    const list = findChunk(img, "LIST");
    var i: usize = 0;
    while (i < count) : (i += 1) {
        const c = wavCueAt(img, cue, count, i) orelse break;
        const lbl = if (list) |l| cueLabel(img, l, c.id) else null;
        if (lbl) |label| {
            if (std.mem.eql(u8, std.mem.span(label), want_s)) return @intCast(@min(c.offset, std.math.maxInt(i32)));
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
    const c = if (comment) |p| std.mem.span(p) else "";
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
pub fn AIL_apply_environment_preset(a0: ?*anyopaque, a1: ?*anyopaque, a2: ?*anyopaque) callconv(.winapi) i32 {
    _ = a0;
    _ = a1;
    _ = a2;
    return 0;
}
pub fn AIL_apply_sound_preset(a0: ?*anyopaque, a1: ?*anyopaque, a2: ?*anyopaque) callconv(.winapi) i32 {
    _ = a0;
    _ = a1;
    _ = a2;
    return 0;
}
pub fn AIL_close_event(event: ?*anyopaque) callconv(.winapi) ?*anyopaque {
    const e: *EventConstruct = @ptrCast(@alignCast(event orelse return null));
    return @ptrCast(e.close());
}
pub fn AIL_close_soundbank(bank: ?*anyopaque) callconv(.winapi) void {
    const b: *openmiles.Bank = @ptrCast(@alignCast(bank orelse return));
    b.deinit();
}
const EventConstruct = openmiles.event.EventConstruct;
pub fn AIL_create_event() callconv(.winapi) ?*anyopaque {
    return @ptrCast(EventConstruct.create(openmiles.global_allocator));
}
pub fn AIL_debug(a0: ?*anyopaque) callconv(.c) void {
    _ = a0;
}
pub fn AIL_debug_log(a0: ?*anyopaque) callconv(.c) void {
    _ = a0;
}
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
    // *dest). `lib` is the provider AIL_open_filter took (or the one
    // AIL_enumerate_filters hands back); the built-in filter's table is
    // the same whatever handle names it, so it is not consulted beyond
    // the null check. The walk fills the RIB entry, not a name pointer.
    _ = lib orelse return 0;
    return enumerateFilterProperties(next_var, dest);
}
pub fn AIL_enumerate_filter_sample_properties(lib: ?*anyopaque, next_var: *?*anyopaque, dest: *openmiles.RIB_INTERFACE_ENTRY) callconv(.winapi) i32 {
    // SDK (mss.h): same (HPROVIDER, HMSSENUM*, RIB_INTERFACE_ENTRY*)
    // shape over the filter provider's per-sample properties, which for
    // the built-in filter are the same Cutoff/Order pair.
    _ = lib orelse return 0;
    return enumerateFilterProperties(next_var, dest);
}
pub fn AIL_enumerate_output_filter_driver_properties(a0: ?*anyopaque, a1: ?*anyopaque, a2: ?*anyopaque) callconv(.winapi) i32 {
    _ = a0;
    _ = a1;
    _ = a2;
    return 0;
}
pub fn AIL_enumerate_output_filter_sample_properties(a0: ?*anyopaque, a1: ?*anyopaque, a2: ?*anyopaque) callconv(.winapi) i32 {
    _ = a0;
    _ = a1;
    _ = a2;
    return 0;
}
pub fn AIL_enumerate_sample_stage_properties(sample: ?*anyopaque, stage: i32, next_var: *?*anyopaque, dest: *openmiles.RIB_INTERFACE_ENTRY) callconv(.winapi) i32 {
    // SDK (mss.h): (HSAMPLE S, SAMPLESTAGE stage, HMSSENUM *next,
    // RIB_INTERFACE_ENTRY *dest). A filter stage on a sample with an
    // attached filter enumerates that filter's Cutoff/Order; any other
    // stage (or a sample with no filter attached) has no properties.
    const smp = sample orelse return 0;
    if (stage < sp_filter_first or stage > sp_filter_last) return 0;
    const sm: *Sample = @ptrCast(@alignCast(smp));
    if (sm.attached_filter == null) return 0;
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
        const name = std.mem.span(fp);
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
    // The 6.x AIL_filter_attribute / AIL_set_filter_attribute pair took
    // an opened HFILTER; the v7+ spelling keys on the provider handle
    // AIL_open_filter was given, so `lib` here is matched against the
    // opened filter's provider: only the filter opened on that provider
    // answers, and an unknown name (or a provider with no opened
    // filter) reports RIB_NOT_FOUND without touching the buffers.
    const lib_p = lib orelse return RIB_NOT_FOUND;
    const nm = name_p orelse return RIB_NOT_FOUND;
    const name = std.mem.span(@as([*:0]const u8, @ptrCast(nm)));
    const prov: *openmiles.Provider = @ptrCast(@alignCast(lib_p));
    const f = openmiles.filterForProvider(prov) orelse return RIB_NOT_FOUND;
    return filterPropertyOn(f, name, before_value, new_value, after_value);
}
pub fn AIL_find_marker_in_list(a0: i32, a1: ?*anyopaque, a2: ?*anyopaque) callconv(.winapi) i32 {
    _ = a0;
    _ = a1;
    _ = a2;
    return 0;
}
pub fn AIL_ftoa(v: f32, buf: ?*anyopaque) callconv(.winapi) ?*anyopaque {
    const b = buf orelse return null;
    const out = @as([*]u8, @ptrCast(b));
    // A non-finite value formats to "inf"/"nan" text, which every downstream
    // numeric parse in this codebase (event fields, INI-style values) reads
    // back as a real Inf/NaN or, worse, as 0 with no trace. g_fmtD in the SDK
    // is C's %g-family formatting of a float the caller produced from finite
    // engine state; a caller handing us Inf/NaN gets the parseable "0".
    const fv: f32 = if (std.math.isFinite(v)) v else 0.0;
    _ = std.fmt.bufPrint(out[0..32], "{d}\x00", .{fv}) catch |err| {
        // Not a silent empty string: the caller handed back an empty buffer
        // would read it as the value 0 with no reason anywhere. Say which
        // value did not fit and set the last error the API already exposes.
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
    const name = std.mem.span(@as([*:0]const u8, @ptrCast(name_p)));
    const out: *?[*]const u8 = @ptrCast(@alignCast(a2 orelse return 0));
    if (b.findEventContents(name)) |ev| {
        out.* = ev;
        return 1;
    }
    out.* = null;
    return 0;
}
pub fn AIL_get_marker_list(bank: ?*anyopaque, sound_name: ?*anyopaque) callconv(.winapi) isize {
    _ = bank;
    _ = sound_name;
    // SDK returns SINTa = a handle to the named sound's marker list, or 0 when
    // there is none. The soundbank marker subsystem is not modelled, so report
    // 0 (no marker list) — the documented "no markers" result.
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
pub fn AIL_indent(a0: i32) callconv(.c) void {
    _ = a0;
}
// SDK (miscutil.cpp): S32 AIL_mem_close(HMEMDUMP, void** buf, U32* size). Returns
// 1 on success, 0 only if the output allocation fails; a NULL handle returns 1
// and writes nothing (the body is guarded by `if (m)`). `size` is written
// independently of `buf`.
pub fn AIL_mem_close(mem: ?*anyopaque, data_out: ?*?*anyopaque, size_out: ?*u32) callconv(.winapi) i32 {
    const m: *MemStream = @ptrCast(@alignCast(mem orelse return 1));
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
    if (m.owns) openmiles.global_allocator.free(m.buf);
    openmiles.global_allocator.destroy(m);
    return ret;
}
// Real MSS: AIL_mem_create() @0 — create an empty, growable in-memory write
// stream (writes append and grow the backing buffer; see AIL_mem_close).
pub fn AIL_mem_create() callconv(.winapi) ?*anyopaque {
    const buf = openmiles.global_allocator.alloc(u8, 0) catch {
        openmiles.setLastError("AIL_mem_create: cannot allocate the stream");
        return null;
    };
    const m = MemStream.create(buf, 0, true, true) orelse {
        openmiles.global_allocator.free(buf);
        return null;
    };
    return @ptrCast(m);
}
pub fn AIL_mem_create_from_existing(data: ?*anyopaque, size: i32) callconv(.winapi) ?*anyopaque {
    const d = data orelse return null;
    if (size <= 0) return null;
    // The ABI carries (pointer, size) with no extent proof, so a size past
    // the whole-file load bound is a lying length over a shorter buffer:
    // slicing it would hand AIL_mem_read/close a view reaching far past the
    // caller's allocation. Refuse it, as Sample.load does.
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
// exported by a /EXPORT: directive in main.zig. It formats there and appends
// through openmiles_mem_write_fn, a C function-pointer global that
// MemStream.create sets to memWriteC. C calls a pointer rather than a Zig
// symbol so the C object also links into binaries without this module.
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
    return AIL_mem_write(mem, @ptrCast(@constCast(sp)), @intCast(@min(len, @as(usize, std.math.maxInt(i32)))));
}
pub fn AIL_mem_read(mem: ?*anyopaque, dst: ?*anyopaque, n: i32) callconv(.winapi) i32 {
    const m: *MemStream = @ptrCast(@alignCast(mem orelse return 0));
    const d = dst orelse return 0;
    if (n <= 0) return 0;
    // The count sizes the destination write: clamp it to the load bound as
    // AIL_mem_write does, so a lying count cannot drive a write past the
    // caller's destination allocation any farther than the stream's own
    // valid length already would.
    const want: usize = @min(@as(usize, @intCast(n)), @as(usize, @intCast(openmiles.max_file_load_bytes)));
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
    // A count past the whole-file load bound is a lying length over a
    // shorter source: refuse it (transferring nothing, flagging the error
    // a truncated write already flags) instead of growing toward it and
    // copying from it. Counts within the bound keep the grow/truncate
    // contract below.
    if (@as(u64, want) > openmiles.max_file_load_bytes) {
        m.err = true;
        return 0;
    }
    const want_capped: usize = want;
    // Owned write streams grow to fit (AIL_mem_create semantics); views over
    // caller memory stay fixed and truncate at the end of the buffer. Grow the
    // capacity geometrically so a stream filled by many small AIL_mem_write
    // calls stays amortized O(n) rather than reallocating-and-copying on every
    // call (O(n^2)). The valid byte count is tracked separately in `m.len`, so
    // the slack capacity past `m.len` is never read back.
    if (m.owns and m.pos +| want_capped > m.buf.len) {
        // Cap owned growth at the same bound readWholeFile applies to a file
        // image: the count is game-supplied, and an unbounded doubling realloc
        // turns one write call into an arbitrary allocation (input.zig caps
        // its ring the same way). Past the cap the write truncates below and
        // flags the error, exactly as a failed realloc already did.
        const capped_want = @min(m.pos +| want_capped, @as(usize, @intCast(openmiles.max_file_load_bytes)));
        const new_cap = @max(capped_want, m.buf.len *| 2);
        const new_cap_capped = @min(new_cap, @as(usize, @intCast(openmiles.max_file_load_bytes)));
        if (new_cap_capped > m.buf.len) {
            if (openmiles.global_allocator.realloc(m.buf, new_cap_capped)) |nb| {
                m.buf = nb;
            } else |err| {
                // The truncate below flags m.err, but only the caller asking
                // AIL_mem_error learns the write was short; name the failed
                // growth here or a partial write reads as an unexplained
                // short count with no operation or cause in the log.
                log("AIL_mem_write: cannot grow stream to {d} bytes ({any}); the write truncates at {d} bytes\n", .{ new_cap_capped, err, m.buf.len });
            }
        }
    }
    const room = if (m.pos < m.buf.len) m.buf.len - m.pos else 0;
    const take = @min(want_capped, room);
    if (take < want_capped) m.err = true; // truncated write
    @memcpy(m.buf[m.pos .. m.pos + take], @as([*]const u8, @ptrCast(sp))[0..take]);
    m.pos += take;
    if (m.pos > m.len) m.len = m.pos;
    return @intCast(take);
}
// AIL_next_event_step(eventString, &stepInfo, buffer, bufferSize) — decode the
// next step of the serialized event text. Writes a decoded EVENT_STEP_INFO into
// the caller's scratch buffer and returns the pointer past this step, or null at
// the end (the event string is NUL-terminated).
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
    const fname_slice = std.mem.span(fname);
    // Read the file via the configured callbacks / filesystem.
    const image = openmiles.readWholeFile(fname_slice) catch |err| {
        log("AIL_open_soundbank: read '{s}' failed ({any})\n", .{ fname_slice, err });
        openmiles.setLastError("Failed to read sound bank file");
        return null;
    };
    defer openmiles.global_allocator.free(image);
    const bank = openmiles.soundbank.loadFromMemory(openmiles.global_allocator, fname_slice, image) catch |err| {
        log("AIL_open_soundbank: parse '{s}' failed ({any})\n", .{ fname_slice, err });
        openmiles.setLastError("Failed to open sound bank");
        return null;
    };
    // Optional name check. The header's SoundBankName field is a fixed four
    // bytes, so the caller's name is compared over the bytes that field holds
    // rather than over the caller's own length: a name the field can store but
    // the bank's own read-back is shorter than (bank.name() drops a character
    // the four-byte field cut in half) is not a mismatch, and a caller string
    // reaching past the end of the field is a mismatch in the byte where the
    // two first differ.
    if (name) |np| {
        const want: [*:0]const u8 = @ptrCast(np);
        const want_s = std.mem.span(want);
        const have_s = std.mem.span(bank.name());
        const n = @min(@min(want_s.len, have_s.len), openmiles.soundbank.bank_name_field_bytes);
        // A caller name longer than the bank's read-back differs in the byte
        // after the read-back, unless the read-back is short only because the
        // 4-byte field cut a multi-byte character in half. Comparing over the
        // shorter of the two hid that byte: "TSTX" against a bank whose field
        // spells "TST" opened the bank.
        const past_field = !bank.name_field_full and want_s.len > have_s.len;
        if (have_s.len == 0 or n != have_s.len or past_field or !std.ascii.eqlIgnoreCase(have_s[0..n], want_s[0..n])) {
            bank.deinit();
            openmiles.setLastError("Bank name mismatch");
            return null;
        }
    }
    return @ptrCast(bank);
}
pub fn AIL_output_filter_driver_property(_: ?*anyopaque, _: ?*anyopaque, _: ?*anyopaque, _: ?*anyopaque, _: ?*anyopaque) callconv(.winapi) i32 {
    // No output-filter driver is opened in this build (AIL_digital_output_filter
    // returns null and its property enumeration is empty), so no property can
    // be answered: RIB_NOT_FOUND, like AIL_filter_property/sample_stage_property
    // when their target has no such property, touching no buffer. Returning
    // RIB_NOERR (0) would report a set that never happened as success.
    return RIB_NOT_FOUND;
}
pub fn AIL_platform_property(_: ?*anyopaque, _: i32, _: ?*anyopaque, _: ?*anyopaque, _: ?*anyopaque) callconv(.winapi) i32 {
    // Same contract: no platform property is registered in this build, so
    // every name is not-found rather than a silent success.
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
pub fn AIL_register_trace_callback(a0: ?*anyopaque) callconv(.winapi) void {
    _ = a0;
}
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
    // In the setter's units: bytes of the sample's own data, which for IMA
    // ADPCM are bytes of its compressed blocks.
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
    const row = speakerRow(s);
    // Cap the walk at the speaker-slot width (spk_count entries): an uncapped
    // `n_levels` reads dest/levels past any array a caller sized to the SDK's
    // MSS_SPEAKER range, before the per-entry range check below can skip it.
    const n_capped: usize = @min(@as(usize, @intCast(n_levels)), speaker_mod.spk_count);
    var i: usize = 0;
    while (i < n_capped) : (i += 1) {
        const spk = dest[i];
        // Unmapped/invalid speakers read as 0, as the v7 channel-levels
        // getter does for unmapped pairs: leaving the caller's slot untouched
        // would hand back whatever the caller had there before.
        if (spk < 0 or spk > SPK_MAX_INDEX) {
            lv[i] = 0.0;
            continue;
        }
        const chan = row[@intCast(spk)];
        lv[i] = if (chan != SPK_X) s.speaker_levels[@intCast(chan)] else 0.0;
    }
}
pub fn AIL_sample_stage_property(sample: ?*anyopaque, stage: i32, name_p: ?*anyopaque, channel: i32, before_value: ?*anyopaque, new_value: ?*anyopaque, after_value: ?*anyopaque) callconv(.winapi) i32 {
    // SDK (mss.h): AIL_sample_stage_property(HSAMPLE S, SAMPLESTAGE
    // stage, C8 const *name, S32 channel, void *before_value,
    // void const *new_value, void *after_value). The macro
    // AIL_filter_sample_property(S, name, ...) is this call at
    // SP_FILTER_0 with channel -1, so a filter stage routes to the
    // sample's attached filter and every other stage reports
    // RIB_NOT_FOUND (no provider owns Cutoff/Order there).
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
    const name = std.mem.span(@as([*:0]const u8, @ptrCast(nm)));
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
            b_right * std.math.pow(f32, save_pan * save_fb_pan, -0.3)
        else
            f_right * std.math.pow(f32, save_pan, -0.3);
    } else {
        return if (save_fb_pan > openmiles.mss_epsilon)
            b_left * std.math.pow(f32, save_fb_pan, -0.3)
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
// SDK header order: (S, f_left, f_right, b_left, b_right, center, sub).
pub fn AIL_set_sample_51_volume_levels(s_opt: ?*Sample, f_left: f32, f_right: f32, b_left: f32, b_right: f32, center: f32, sub: f32) callconv(.winapi) void {
    const s = s_opt orelse return;
    s.v51_levels = .{ f_left, f_right, b_left, b_right, center, sub }; // canonical order, round-trips via the getter

    // Reconstruct save_pan/save_fb_pan/save_volume from the levels exactly as
    // AIL_API_set_sample_51_volume_levels does, so a later volume_pan query
    // reflects them (this inverts AIL_set_sample_51_volume_pan).
    var save_pan: f32 = 0.5;
    var save_fb_pan: f32 = 0.5;
    var save_volume: f32 = 0;
    if (f_left > openmiles.mss_epsilon) {
        save_pan = panFromRatio(std.math.pow(f32, f_right / f_left, 10.0 / 3.0));
        save_fb_pan = panFromRatio(std.math.pow(f32, b_left / f_left, 10.0 / 3.0));
        save_volume = recon51Volume(save_pan, save_fb_pan, f_left, f_right, b_left, b_right);
    } else if (b_left > openmiles.mss_epsilon) {
        save_pan = panFromRatio(std.math.pow(f32, b_right / b_left, 10.0 / 3.0));
        save_fb_pan = 1.0 - panFromRatio(std.math.pow(f32, f_left / b_left, 10.0 / 3.0));
        save_volume = recon51Volume(save_pan, save_fb_pan, f_left, f_right, b_left, b_right);
    } else if (f_right > openmiles.mss_epsilon) {
        save_fb_pan = panFromRatio(std.math.pow(f32, b_right / f_right, 10.0 / 3.0));
        save_pan = 1.0;
        save_volume = if (save_fb_pan > openmiles.mss_epsilon) b_right * std.math.pow(f32, save_fb_pan, -0.3) else f_right;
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

    // Engine is stereo; drive output from the front L/R pair (this sets the
    // quantized save_*; we overwrite with the exact reconstruction below).
    // NaN fails safe to silence: clamp() maps NaN to the upper bound, so a
    // garbage level pair came out at full volume, the failure the 2D
    // AIL_set_sample_volume_levels path already guards against.
    const peak: f32 = @max(f_left, f_right);
    s.setVolume(openmiles.unitToMidi127(openmiles.clampUnitOr(peak, 0.0)));
    const sum = f_left + f_right;
    if (sum > openmiles.mss_epsilon) {
        // Two infinite levels sum to Inf and their ratio is NaN, which clamp()
        // would hand to setPan as the upper bound: garbage in, hard right.
        const balance = f_right / sum;
        s.setPan(openmiles.unitToMidi127(openmiles.clampUnitOr(balance, 0.5)));
    }

    // Store the reconstructed save_* (the F32 getter returns volume = save_volume^(6/10)).
    // A non-finite save_volume would store Inf and hand it back verbatim while
    // the engine played the clamped peak above.
    s.save_pan_f = openmiles.clampUnitOr(save_pan, 0.5);
    s.save_vol_f = if (std.math.isFinite(save_volume)) std.math.pow(f32, @max(save_volume, 0.0), 6.0 / 10.0) else openmiles.clampUnitOr(peak, 0.0);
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
    // Compute the 6 channel levels exactly as AIL_API_set_sample_51_volume_pan
    // does. (v51_fb_pan/center/sub are stored after setVolumePanF below, which
    // resets them to the 2D-neutral defaults.)
    const sv = std.math.pow(f32, v, 10.0 / 6.0);
    const front: f32 = if (fb == 0.5) 0.812252196 else std.math.pow(f32, 1.0 - fb, 0.3);
    const back: f32 = if (fb == 0.5) 0.812252196 else std.math.pow(f32, fb, 0.3);
    // Pan law on p alone: the p == fb arm computed front/back, which are the
    // same expressions evaluated at fb == p, so both arms were sv * panlaw(p).
    const left: f32 = if (p == 0.5) sv * 0.812252196 else sv * std.math.pow(f32, 1.0 - p, 0.3);
    const right: f32 = if (p == 0.5) sv * 0.812252196 else sv * std.math.pow(f32, p, 0.3);
    // Drive the stereo engine first (setVolumePanF also writes v51_levels[0..1]
    // as the 2D pair) -- then store the full 5.1 channel set so it isn't
    // clobbered.
    // Non-finite center/sub keep the previous level: the getter returns these
    // verbatim, and the channel levels below would carry NaN/Inf into every
    // later levels query. Same selection the cone setter makes per axis.
    // Captured before setVolumePanF, which resets both to 1.0.
    const cl = if (std.math.isFinite(center_level)) center_level else s.v51_center_level;
    const sl = if (std.math.isFinite(sub_level)) sub_level else s.v51_sub_level;
    s.setVolumePanF(volume, pan);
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
// SDK: AIL_API_set_sample_buffer_count -- rejects n_buffers outside the
// transport's [min_slots, max_slots] range (returns 0), otherwise sets the
// ring count and returns 1.
pub fn AIL_set_sample_buffer_count(s_opt: ?*Sample, n_buffers: i32) callconv(.winapi) i32 {
    const s = s_opt orelse return 0;
    if (n_buffers < openmiles.StreamSource.min_slots or n_buffers > openmiles.StreamSource.max_slots) return 0;
    s.n_buffers = n_buffers;
    // Keep an already-streaming transport in sync so its slots and the
    // configured ring can never disagree. Through the setter: the audio thread
    // is walking the ring by this same count.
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
    s.v9_playback_delay = delay_ms;
}
pub fn AIL_set_sample_playback_rate_factor(s_opt: ?*Sample, factor: f32) callconv(.winapi) void {
    const s = s_opt orelse return;
    // SDK (AIL_API_set_sample_playback_rate_factor): a factor <= 0 is ignored.
    // The factor composes with the playback rate (effective rate = rate*factor),
    // it does not overwrite the rate's pitch. NaN also fails `factor <= 0`, so
    // require finite: a NaN/Inf factor would poison every pitch and ms position.
    if (!(factor > 0) or !std.math.isFinite(factor)) return;
    s.v7_rate_factor = factor;
    s.applyEffectivePitch();
}
const speaker_mod = openmiles.speaker;
// Not re-exported: the routing table's home is utils/speaker.zig, reached
// through openmiles.speaker. Tests read it there too, so the table has one
// owner instead of a second public alias on this C-ABI module.
const SPK_MAX_INDEX = speaker_mod.SPK_MAX_INDEX;
const SPK_X = speaker_mod.SPK_X;
fn speakerRow(s: *Sample) *const [SPK_MAX_INDEX + 1]i8 {
    const logical = @min(@as(usize, s.driver.engine_channels), speaker_mod.max_logical_channels);
    return &speaker_mod.output_speaker_index[logical];
}
pub fn AIL_set_sample_speaker_scale_factors(s_opt: ?*Sample, dest_speaker_indexes: ?[*]const i32, levels: ?[*]const f32, n_levels: i32) callconv(.winapi) void {
    // SDK (wavefile.cpp): map each MSS_SPEAKER to a driver channel and store the
    // level there; skip unmapped speakers. Guards on null args / n_levels == 0.
    const s = s_opt orelse return;
    const dest = dest_speaker_indexes orelse return;
    const lv = levels orelse return;
    if (n_levels <= 0) return;
    const row = speakerRow(s);
    // Cap the walk at the speaker-slot width (spk_count entries), as the
    // getter above: an uncapped `n_levels` reads dest/levels past any array a
    // caller sized to the SDK's MSS_SPEAKER range.
    const n_capped: usize = @min(@as(usize, @intCast(n_levels)), speaker_mod.spk_count);
    var i: usize = 0;
    while (i < n_capped) : (i += 1) {
        const spk = dest[i];
        if (spk < 0 or spk > SPK_MAX_INDEX) continue;
        const chan = row[@intCast(spk)];
        if (chan != SPK_X) s.speaker_levels[@intCast(chan)] = lv[i];
    }
}
pub fn AIL_sound_asset_filename(a0: ?*anyopaque, a1: i32) callconv(.winapi) void {
    _ = a0;
    _ = a1;
}
pub fn AIL_stricmp(a: ?*anyopaque, b: ?*anyopaque) callconv(.winapi) i32 {
    // Both operands are NUL-terminated, so the bounded compare stops on the
    // terminator well before the bound.
    return AIL_strnicmp(a, b, std.math.maxInt(u32));
}
pub fn AIL_strnicmp(a: ?*anyopaque, b: ?*anyopaque, n: u32) callconv(.winapi) i32 {
    const pa: [*:0]const u8 = @ptrCast(a orelse return 0);
    const pb: [*:0]const u8 = @ptrCast(b orelse return 0);
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const ca = std.ascii.toLower(pa[i]);
        const cb = std.ascii.toLower(pb[i]);
        if (ca != cb) return @as(i32, ca) - @as(i32, cb);
        if (ca == 0) return 0;
    }
    return 0;
}
pub fn AIL_sys_debug(a0: ?*anyopaque) callconv(.c) void {
    _ = a0;
}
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
// forward to the v9 implementations, defaulting the parameters v9 later added.
// AIL_sound_asset_filename is the exception: the v9-shaped body above is a stub, so the implementation lives in the v8-named function below.
// Only v8 exports the name (src/main.zig gates it ver 80..80).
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
// The v8 AIL_ftoa takes no caller buffer and hands back a pointer to the
// formatter's own storage (rib.cpp keeps a static one), so the buffer is part
// of the ABI: a game reads the returned string until its next call. Per-thread
// rather than process-global, because a game logging a float from a worker
// while its main thread does the same would otherwise have one thread's digits
// rewritten under the other's read. One buffer per thread keeps the
// last-call-wins contract and stops the two from sharing it.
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
// @12 — writes "*<bankfile><soundfile>" and returns the sound's DataLen (hlbank.cpp).
pub fn AIL_sound_asset_filename_v8(bank: ?*anyopaque, name: ?*anyopaque, out: ?*anyopaque) callconv(.winapi) i32 {
    const b: *openmiles.Bank = @ptrCast(@alignCast(bank orelse return -1));
    const nm = std.mem.span(@as([*:0]const u8, @ptrCast(name orelse return -1)));
    const o: [*]u8 = @ptrCast(out orelse return -1);
    return b.soundAssetFilename(nm, o);
}
// MSSDisableThreadLibraryCalls(HMODULE)@4 — a v8 DllMain helper; no-op here.
pub fn MSSDisableThreadLibraryCalls(hmodule: ?*anyopaque) callconv(.winapi) void {
    _ = hmodule;
}
