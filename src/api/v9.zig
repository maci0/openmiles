//! MSS v9 additive API. Soundbank/event/preset system, in-memory I/O, util
//! helpers — gated at v9+ by the `src/main.zig` export table (`.ver = 90`);
//! builds select one `-Dmss-version` surface, so this file is reachable only
//! through the v9 exports it backs. Signatures from the MSS 9.x
//! SDK mss.h. The event-step builders, the bank loader, and the 3D/level state
//! are real; the raw environment and sound preset application calls have no
//! engine equivalent and return 0. 5.1 surround and the WAV marker calls are
//! 8.x-era and live in api/v8.zig.
const std = @import("std");
const openmiles = @import("openmiles");
const log = openmiles.log;

pub fn AIL_IO_thread_handle(a0: ?*anyopaque) callconv(.winapi) i32 {
    _ = a0;
    return 0;
}

// --- v9 per-sample attributes (synchronized control / buses / system levels) ---
const Sample = openmiles.Sample;
pub fn AIL_set_sample_id(s_opt: ?*Sample, id: i32) callconv(.winapi) void {
    const s = s_opt orelse return;
    s.v9_id = id;
}
pub fn AIL_sample_id(s_opt: ?*Sample) callconv(.winapi) i32 {
    const s = s_opt orelse return 0;
    return s.v9_id;
}
pub fn AIL_set_sample_bus(s_opt: ?*Sample, bus_index: i32) callconv(.winapi) void {
    const s = s_opt orelse return;
    s.v9_bus = bus_index;
    // Route the sample's output through the bus submix if it exists.
    if (s.driver.busAt(bus_index)) |bus| _ = bus.route(s);
}
pub fn AIL_sample_bus(s_opt: ?*Sample) callconv(.winapi) i32 {
    const s = s_opt orelse return 0;
    return s.v9_bus;
}
// Stores the mask for AIL_sample_level_mask to read back. The software mixer
// has no per-level bus for it to gate, so the mask does not change the mix.
pub fn AIL_set_sample_level_mask(s_opt: ?*Sample, mask: u8) callconv(.winapi) void {
    const s = s_opt orelse return;
    s.v9_level_mask = mask;
}
pub fn AIL_sample_level_mask(s_opt: ?*Sample) callconv(.winapi) u8 {
    const s = s_opt orelse return 0;
    return s.v9_level_mask;
}
pub fn AIL_set_sample_3D_spread(s_opt: ?*Sample, spread: f32) callconv(.winapi) void {
    // The SDK's HSAMPLE.S3D.spread has no reader and no getter in the v9 surface,
    // and the 3D mix this engine renders has no per-sample spread term, so
    // nothing observes the value. The SDK's per-sample spread shaping is the
    // AIL_set_sample_3D_spread_falloff graph below, which is stored.
    _ = s_opt;
    _ = spread;
}
pub fn AIL_add_clear_state_event_step(event: ?*anyopaque) callconv(.winapi) i32 {
    const e: *openmiles.event.EventConstruct = @ptrCast(@alignCast(event orelse return 0));
    return if (e.addClearState()) 1 else 0;
}
pub fn AIL_add_exec_event_event_step(a0: ?*anyopaque, event_name: ?[*:0]const u8) callconv(.winapi) i32 {
    const e: *openmiles.event.EventConstruct = @ptrCast(@alignCast(a0 orelse return 0));
    const name = if (event_name) |p| std.mem.span(p) else "";
    return if (e.addOneString(.exec_event, name)) 1 else 0;
}
pub fn AIL_add_ramp_event_step(a0: ?*anyopaque, a1: ?*anyopaque, a2: ?*anyopaque, a3: f32, a4: ?*anyopaque, a5: i32, a6: i32, a7: i32) callconv(.winapi) i32 {
    const e: *openmiles.event.EventConstruct = @ptrCast(@alignCast(a0 orelse return 0));
    // SDK: name(a1), labels(a2), time(a3), target(a4), type(a5), applytonew(a6), interp(a7).
    return if (e.addRamp(a1, a2, a3, a4, a5, a6, a7)) 1 else 0;
}
pub fn AIL_add_setblend_event_step(a0: ?*anyopaque, a1: ?*anyopaque, a2: i32, a3: ?*anyopaque, a4: ?*anyopaque, a5: ?*anyopaque, a6: ?*anyopaque, a7: ?*anyopaque, a8: ?*anyopaque) callconv(.winapi) i32 {
    const e: *openmiles.event.EventConstruct = @ptrCast(@alignCast(a0 orelse return 0));
    // SDK: name(a1), soundcount(a2), inmin, inmax, outmin, outmax, minp, maxp.
    const ok = e.addSetBlend(a1, a2, @ptrCast(@alignCast(a3)), @ptrCast(@alignCast(a4)), @ptrCast(@alignCast(a5)), @ptrCast(@alignCast(a6)), @ptrCast(@alignCast(a7)), @ptrCast(@alignCast(a8)));
    return if (ok) 1 else 0;
}
pub fn AIL_apply_raw_environment_preset(a0: ?*anyopaque, a1: ?*anyopaque) callconv(.winapi) i32 {
    _ = a0;
    _ = a1;
    return 0;
}
pub fn AIL_apply_raw_sound_preset(a0: ?*anyopaque, a1: ?*anyopaque) callconv(.winapi) i32 {
    _ = a0;
    _ = a1;
    return 0;
}
var g_trace_cb: ?*anyopaque = null;
pub fn AIL_configure_logging(filename: ?*anyopaque, cb: ?*anyopaque, level: i32) callconv(.winapi) ?*anyopaque {
    // SDK: returns the previous trace callback after installing the new one. We
    // don't emit a log file, so filename/level are accepted but unused; the
    // callback contract (store + return old) is honored so callers can restore.
    _ = filename;
    _ = level;
    const old = g_trace_cb;
    g_trace_cb = cb;
    return old;
}
pub fn AIL_file_callbacks(open_fn: ?*anyopaque, close_fn: ?*anyopaque, seek_fn: ?*anyopaque, read_fn: ?*anyopaque) callconv(.winapi) void {
    // v9 spelling of AIL_set_file_callbacks (6.1+): same (open, close, seek,
    // read) order, same shared VFS state — a v9 game installing its VFS here
    // must route later AIL_file_read / load paths through it, not disk.
    openmiles.setFileCallbacks(
        if (open_fn) |f| @ptrCast(f) else null,
        if (close_fn) |f| @ptrCast(f) else null,
        if (seek_fn) |f| @ptrCast(f) else null,
        if (read_fn) |f| @ptrCast(f) else null,
    );
}
// Tracking macro target for AIL_file_read(filename, dest): reads the whole file
// into `dest` (or a fresh AIL_mem_free_lock buffer if dest is null). caller/line
// are debug metadata.
pub fn AIL_file_read_info(filename: ?*anyopaque, dest: ?*anyopaque, caller: ?*anyopaque, line: u32) callconv(.winapi) ?*anyopaque {
    _ = caller;
    _ = line;
    const fname = filename orelse return null;
    return openmiles.ailFileRead(@ptrCast(fname), dest);
}
// Tracking macro target for AIL_file_size(filename): returns the file size in
// bytes (0 if not found). caller/line are debug metadata.
pub fn AIL_file_size_info(filename: ?*anyopaque, caller: ?*anyopaque, line: u32) callconv(.winapi) i32 {
    _ = caller;
    _ = line;
    const fname = filename orelse return 0;
    return @bitCast(openmiles.ailFileSize(@ptrCast(fname)));
}
// Find-by-name over a bank's asset tables into the asset's data bytes, the
// same lookup AIL_get_event_contents / MilesFindEvent run for events
// (Bank.assetData). A null bank or name, or a name the table does not carry,
// reports null.
fn findBankAsset(bank_opt: ?*anyopaque, name_opt: ?*anyopaque, kind: openmiles.soundbank.AssetKind) ?*anyopaque {
    const bank: *openmiles.Bank = @ptrCast(@alignCast(bank_opt orelse return null));
    const name_p = name_opt orelse return null;
    const name = std.mem.span(@as([*:0]const u8, @ptrCast(name_p)));
    return @ptrCast(@constCast(bank.assetData(kind, name) orelse return null));
}
pub fn AIL_find_environment_preset(bank: ?*anyopaque, name: ?*anyopaque) callconv(.winapi) ?*anyopaque {
    return findBankAsset(bank, name, .environments);
}
pub fn AIL_find_sound_preset(bank: ?*anyopaque, name: ?*anyopaque) callconv(.winapi) ?*anyopaque {
    return findBankAsset(bank, name, .presets);
}
pub fn AIL_get_soundbank_name(bank: ?*anyopaque) callconv(.winapi) ?*anyopaque {
    const b: *openmiles.Bank = @ptrCast(@alignCast(bank orelse return null));
    return @ptrCast(@constCast(b.name()));
}
pub fn AIL_get_time() callconv(.winapi) u64 {
    return openmiles.getUsCount64(); // Miles "time" is a microsecond tick
}
// AIL_mem_alloc_lock(size) is the tracking macro for AIL_mem_alloc_lock_info(
// size, __FILE__, __LINE__) -- so the _info form is the real exported allocator,
// not a stub. file/line are debug metadata. Allocate `size` bytes (free with
// AIL_mem_free_lock), matching the non-instrumented path.
pub fn AIL_mem_alloc_lock_info(size: u32, file: ?*anyopaque, line: u32) callconv(.winapi) ?*anyopaque {
    _ = file;
    _ = line;
    // +1 so a zero-size request never aliases OOM as a null/non-null
    // coin flip: see AIL_mem_alloc_lock.
    return std.c.malloc(size +| 1);
}
pub fn AIL_ms_count64() callconv(.winapi) u64 {
    return openmiles.getMsCount64();
}
pub fn AIL_ms_to_time(ms: u64) callconv(.winapi) u64 {
    return ms *| 1000; // ms -> microsecond ticks
}
pub fn AIL_resolve_raw_environment_preset(a0: ?*anyopaque, a1: i32) callconv(.winapi) i32 {
    _ = a0;
    _ = a1;
    return 0;
}
pub fn AIL_resolve_raw_sound_preset(a0: ?*anyopaque, a1: ?*anyopaque, a2: i32) callconv(.winapi) i32 {
    _ = a0;
    _ = a1;
    _ = a2;
    return 0;
}
// SDK (AIL_API_sample_loaded_len): the amount of loaded-but-unconsumed sample
// data in bytes (sum of buf[t].len - buf[t].pos across the buffer ring). Our
// model holds the whole sample in memory, so that is the remaining unplayed
// span = (total_frames - cursor) * bytes-per-frame.
pub fn AIL_sample_loaded_len(s_opt: ?*Sample) callconv(.winapi) i32 {
    const s = s_opt orelse return 0;
    if (!s.is_initialized) return 0;
    var cursor: u64 = 0;
    const cursor_result = openmiles.ma.ma_sound_get_cursor_in_pcm_frames(&s.sound, &cursor);
    if (cursor_result != openmiles.ma.MA_SUCCESS) {
        log("AIL_sample_loaded_len: cursor query failed ({d}: {s}); reporting 0\n", .{ cursor_result, openmiles.maResultDescription(cursor_result) });
        return 0;
    }
    const total = s.cached_length_frames;
    const remaining: u64 = if (cursor < total) total - cursor else 0;
    const bpf: u64 = s.bytesPerFrame();
    return @intCast(@min(remaining *| bpf, @as(u64, std.math.maxInt(i32))));
}
// SDK (AIL_API_sample_ms_lookup, wavefile.cpp): convert a ms position to the
// source byte position. datarate = effective_rate * bytes-per-frame, datapos =
// datarate * ms / 1000; *actualms = ms (the input, unchanged). Null S -> ~0U.
// For PCM this is exactly our formula (effective_rate * nibbles/2 == rate*bpf).
// MSS computes datarate from the COMPRESSED stream for ADPCM/ASI (blocksize/
// samples_per_block, or the ASI bitrate), returning a position in the source
// bytes; our decoder-based model only has the decoded PCM rate, so for compressed
// sources this returns a decoded-byte position -- consistent with our own
// seek/position functions, which also operate on decoded frames.
pub fn AIL_sample_ms_lookup(s_opt: ?*Sample, milliseconds: i32, actualms: ?*i32) callconv(.winapi) u32 {
    const s = s_opt orelse return ~@as(u32, 0);
    if (actualms) |p| p.* = milliseconds;
    const d = s.decoder orelse return 0;
    const native = @as(f32, @floatFromInt(d.outputSampleRate));
    const effective = (s.target_rate orelse native) * s.v7_rate_factor;
    // f64: the product runs to ~1e14 bytes over a long position, where f32
    // spacing is already tens of kilobytes and the byte offset the app gets
    // back no longer matches its own AIL_set_sample_position.
    const datarate = @as(f64, effective) * @as(f64, @floatFromInt(s.bytesPerFrame())); // bytes/sec
    const datapos = datarate * @as(f64, @floatFromInt(milliseconds)) / 1000.0;
    return openmiles.satU32(datapos);
}
pub fn AIL_sleep(ms: u32) callconv(.winapi) void {
    openmiles.sleep(std.Io.Duration.fromNanoseconds(@as(i96, ms) *| std.time.ns_per_ms));
}
// AIL_sound_asset_info(SoundBank* bank, char const* name, char* out_filename,
// MILESBANKSOUNDINFO* out_info) @16 — fills info + path, returns buffer requirement.
pub fn AIL_sound_asset_info(a0: ?*anyopaque, a1: ?*anyopaque, a2: ?*anyopaque, a3: ?*anyopaque) callconv(.winapi) i32 {
    const b: *openmiles.Bank = @ptrCast(@alignCast(a0 orelse return 0));
    const nm = std.mem.span(@as([*:0]const u8, @ptrCast(a1 orelse return 0)));
    const out_fn: ?[*]u8 = if (a2) |p| @ptrCast(p) else null;
    const out_info: ?[*]u8 = if (a3) |p| @ptrCast(@alignCast(p)) else null;
    return b.soundAssetInfo(nm, out_fn, out_info);
}
// SDK (AIL_API_stream_filled_percent): 1.0 for a preloaded/primed stream, the
// fill level otherwise, 0.0 on null/error. Our streams load fully into memory
// (always preloaded), so an initialized stream is 100% filled.
pub fn AIL_stream_filled_percent(s_opt: ?*Sample) callconv(.winapi) f32 {
    const s = s_opt orelse return 0.0;
    return if (s.is_initialized) 1.0 else 0.0;
}
pub fn AIL_time_to_ms(t: u64) callconv(.winapi) u64 {
    return t / 1000;
}
pub fn AIL_timer_thread_handle(a0: ?*anyopaque) callconv(.winapi) i32 {
    _ = a0;
    return 0;
}
pub fn AIL_unapply_raw_environment_preset(a0: ?*anyopaque, a1: ?*anyopaque) callconv(.winapi) i32 {
    _ = a0;
    _ = a1;
    return 0;
}
pub fn AIL_unapply_raw_sound_preset(a0: ?*anyopaque, a1: ?*anyopaque) callconv(.winapi) i32 {
    _ = a0;
    _ = a1;
    return 0;
}
pub fn AIL_us_count64() callconv(.winapi) u64 {
    return openmiles.getUsCount64();
}

// v9 advanced subsystems. The bus mixer, sample groups and the system-state
// stack run on the driver below. The event command queue has no engine
// equivalent yet, so its calls link with the SDK-correct signatures (exact
// stdcall stack sizes) and return safe defaults.
const DigitalDriver = openmiles.DigitalDriver;

// --- Bus mixer / limiter ---
pub fn AIL_allocate_bus(dig: ?*DigitalDriver) callconv(.winapi) ?*anyopaque {
    const d = dig orelse return null;
    return @ptrCast(d.allocateBus());
}
pub fn AIL_free_all_busses(dig: ?*DigitalDriver) callconv(.winapi) void {
    const d = dig orelse return;
    d.freeAllBusses();
}
pub fn AIL_bus_sample_handle(dig: ?*DigitalDriver, bus_index: i32) callconv(.winapi) ?*anyopaque {
    const d = dig orelse return null;
    return @ptrCast(d.busAt(bus_index));
}
pub fn AIL_enable_limiter(dig: ?*DigitalDriver, on_off: i32) callconv(.winapi) void {
    // Master limiter == limiter on every bus (the master submix path here).
    const d = dig orelse return;
    for (d.buses.items) |bus| bus.enableLimiter(on_off != 0);
}
pub fn AIL_bus_enable_limiter(dig: ?*DigitalDriver, bus_index: i32, on_off: i32) callconv(.winapi) void {
    const d = dig orelse return;
    if (d.busAt(bus_index)) |bus| bus.enableLimiter(on_off != 0);
}
pub fn AIL_install_bus_compressor(dig: ?*DigitalDriver, bus_index: i32, filter_stage: i32, input_bus_index: i32) callconv(.winapi) i32 {
    _ = filter_stage;
    _ = input_bus_index; // sidechain input not modeled; main-path compression
    const d = dig orelse return 0;
    const bus = d.busAt(bus_index) orelse return 0;
    bus.installCompressor(true);
    return 1;
}

// --- Mixer status / scheduling / per-sample misc ---
pub fn AIL_digital_mixed_samples(dig: ?*DigitalDriver) callconv(.winapi) u64 {
    const d = dig orelse return 0;
    // Total sample frames the engine has mixed since startup (its PCM clock).
    return openmiles.ma.ma_engine_get_time_in_pcm_frames(&d.engine);
}
const AilMixerCb = *const fn (?*DigitalDriver) callconv(.winapi) void;
pub fn AIL_register_mix_callback(dig: ?*DigitalDriver, mixcb: ?*anyopaque) callconv(.winapi) ?*anyopaque {
    const d = dig orelse return null;
    // Atomic exchange: the audio thread reads mix_callback in mixDispatch, so the
    // store must not be torn or reordered against that read.
    const next: ?AilMixerCb = if (mixcb) |p| @as(AilMixerCb, @ptrCast(@alignCast(p))) else null;
    const prev = @atomicRmw(?AilMixerCb, &d.mix_callback, .Xchg, next, .acq_rel);
    return if (prev) |p| @ptrCast(@constCast(p)) else null;
}
pub fn AIL_end_fade_sample(s_opt: ?*Sample) callconv(.winapi) void {
    const s = s_opt orelse return;
    s.stop();
}
pub fn AIL_sample_mixed_ms(s_opt: ?*Sample) callconv(.winapi) u32 {
    const s = s_opt orelse return 0;
    const cur = s.getMsPosition().current;
    return if (cur > 0) @intCast(cur) else 0;
}
pub fn AIL_sample_schedule_time(s_opt: ?*Sample) callconv(.winapi) u64 {
    const s = s_opt orelse return 0;
    return s.v9_schedule_time;
}
pub fn AIL_schedule_start_sample(s_opt: ?*Sample, mix_time_to_start: u64) callconv(.winapi) void {
    const s = s_opt orelse return;
    // Begin playback at an absolute point on the engine clock, so groups of
    // samples can be started sample-accurately. mix_time_to_start is mixer time
    // in milliseconds; the engine measures that clock in PCM frames
    // (AIL_digital_mixed_samples), so the conversion happens here rather than at
    // the call site. It is not the per-sample playback position
    // AIL_sample_mixed_ms returns. start() runs first because it clears any
    // earlier schedule on the voice.
    s.start();
    s.setScheduledStartMs(mix_time_to_start);
    s.v9_schedule_time = mix_time_to_start;
}
pub fn AIL_set_sample_loop_samples(s_opt: ?*Sample, loop_start_samples: i32, loop_end_samples: i32) callconv(.winapi) i32 {
    const s = s_opt orelse return 0;
    // setLoopBlock takes byte offsets; a frame count that does not fit one
    // clamps to the largest a caller can express.
    const bpf = @as(u64, s.bytesPerFrame());
    // The *_samples form counts per-channel samples; loop_start_frame is a
    // frame index and AIL_sample_loop_block converts it back with
    // bytesPerFrame (bytes per frame = bytes per sample * channels). Storing
    // the raw count put a stereo 16-bit sample's loop a factor of
    // channels * bytesPerSample too far in, and reported it back that way.
    const ch = @as(u64, s.channelCount());
    var start: u64 = if (loop_start_samples > 0) @as(u64, @intCast(loop_start_samples)) / ch else 0;
    var end: u64 = if (loop_end_samples > 0) @as(u64, @intCast(loop_end_samples)) / ch else 0;
    if (start > end) {
        const t = start;
        start = end;
        end = t;
    }
    // setLoopBlock, not the fields directly: it is what narrows the decoder's
    // range to the loop end and sets the loop point an infinite count loops on.
    s.setLoopBlock(loopByteOffset(start, bpf), loopByteOffset(end, bpf));
    return 1;
}

/// `frames` samples of `bytes_per_frame` bytes each, as a byte offset clamped
/// to what a caller can express.
fn loopByteOffset(frames: u64, bytes_per_frame: u64) i32 {
    return @intCast(@min(frames *| bytes_per_frame, @as(u64, std.math.maxInt(i32))));
}

// --- System-state stack ---
pub fn AIL_push_system_state(dig: ?*DigitalDriver, flags: u32, crossfade_ms: i32) callconv(.winapi) void {
    const d = dig orelse return;
    _ = flags;
    _ = crossfade_ms;
    // Save the current driver state so a pop restores it. The level count is
    // this stack's depth, so a push that records nothing must not raise the
    // level either: a pop would then reach a volume an earlier level saved.
    // Capacity is reserved at init, so the only way to hit the cap is the level
    // count itself running past what AIL_system_state_level can report; the
    // matching pop is refused for the same reason, which keeps the two paired.
    if (d.system_state_stack.items.len >= openmiles.max_system_state_level) {
        log("AIL_push_system_state: level cap ({d}) reached; this level will not be pushed\n", .{openmiles.max_system_state_level});
        return;
    }
    d.system_state_stack.appendAssumeCapacity(d.getMasterVolume());
}
pub fn AIL_pop_system_state(dig: ?*DigitalDriver, crossfade_ms: i32) callconv(.winapi) void {
    const d = dig orelse return;
    _ = crossfade_ms;
    if (d.system_state_stack.pop()) |vol| d.setMasterVolume(vol);
}
pub fn AIL_system_state_level(dig: ?*DigitalDriver) callconv(.winapi) u8 {
    const d = dig orelse return 0;
    // The stack is capped at max_system_state_level, so the depth always fits
    // the u8 this reports and never has to be clamped down.
    return @intCast(d.system_state_stack.items.len);
}
pub fn AIL_set_async_callbacks(_: ?*anyopaque, _: ?*anyopaque, _: ?*anyopaque, _: ?*anyopaque, _: ?*anyopaque, _: ?*anyopaque, _: ?*anyopaque) callconv(.winapi) void {}

// --- Synchronized sample groups ---
// Sample groups act on every HSAMPLE whose id matches; the matched samples are
// then re-tagged with `set_to_id` so they can be controlled as a new group.
const GroupOp = enum { start, stop, unpause };
fn sampleGroup(dig: ?*DigitalDriver, match_id: i32, set_to_id: i32, op: GroupOp) void {
    const d = dig orelse return;
    for (d.samples.items) |s| {
        if (s.v9_id != match_id) continue;
        switch (op) {
            .start => s.start(),
            .stop => s.stop(),
            .unpause => s.resumePlayback(),
        }
        s.v9_id = set_to_id;
    }
}
pub fn AIL_start_sample_group(dig: ?*DigitalDriver, start_id: i32, set_to_id: i32) callconv(.winapi) void {
    sampleGroup(dig, start_id, set_to_id, .start);
}
pub fn AIL_stop_sample_group(dig: ?*DigitalDriver, stop_id: i32, set_to_id: i32) callconv(.winapi) void {
    sampleGroup(dig, stop_id, set_to_id, .stop);
}
pub fn AIL_resume_sample_group(dig: ?*DigitalDriver, resume_id: i32, set_to_id: i32) callconv(.winapi) void {
    sampleGroup(dig, resume_id, set_to_id, .unpause);
}
pub fn AIL_end_sample_group(dig: ?*DigitalDriver, end_id: i32) callconv(.winapi) void {
    const d = dig orelse return;
    for (d.samples.items) |s| {
        if (s.v9_id == end_id) s.end();
    }
}

// --- 3D falloff graphs / position segments ---
// MSSGRAPHPOINT: { F32 X, Y, ITX, ITY, OTX, OTY; S32 IType, OType; } — X is the
// distance, Y the value. The graph's first/last X give the falloff's near/far
// distance, which we map onto miniaudio's distance attenuation.
fn falloffPtr(graph: ?*anyopaque) ?[*]const openmiles.FalloffGraphPoint {
    return @ptrCast(@alignCast(graph orelse return null));
}
pub fn AIL_set_sample_3D_volume_falloff(s_opt: ?*Sample, graph: ?*anyopaque, pointcount: i32) callconv(.winapi) void {
    const s = s_opt orelse return;
    // SDK rejects pointcount outside 0..MILES_MAX_FALLOFF_GRAPH_POINTS (5), and
    // so does setFalloff: an out-of-range count leaves the previous graph, and
    // a rejected call has to leave the distances alone with it.
    if (pointcount < 0 or pointcount > openmiles.max_falloff_points) return;
    s.setFalloff(.volume, falloffPtr(graph), pointcount);
    // Adaptation: map the graph's first/last distance onto ma's min/max distance.
    const n = s.falloff_count[@intFromEnum(openmiles.FalloffKind.volume)];
    if (n >= 1 and s.is_initialized) {
        const pts = &s.falloff_graph[@intFromEnum(openmiles.FalloffKind.volume)];
        const near = pts[0].x;
        const far = pts[n - 1].x;
        // isFinite, not just not-NaN: an infinite endpoint passes
        // `far > near` but has no distance meaning (see applyS3DState).
        if (far > near and std.math.isFinite(near) and std.math.isFinite(far)) {
            openmiles.ma.ma_sound_set_min_distance(&s.sound, near);
            openmiles.ma.ma_sound_set_max_distance(&s.sound, far);
        }
    }
}
pub fn AIL_set_sample_3D_exclusion_falloff(s_opt: ?*Sample, graph: ?*anyopaque, pointcount: i32) callconv(.winapi) void {
    const s = s_opt orelse return;
    s.setFalloff(.exclusion, falloffPtr(graph), pointcount);
}
pub fn AIL_set_sample_3D_lowpass_falloff(s_opt: ?*Sample, graph: ?*anyopaque, pointcount: i32) callconv(.winapi) void {
    const s = s_opt orelse return;
    s.setFalloff(.lowpass, falloffPtr(graph), pointcount);
}
pub fn AIL_set_sample_3D_spread_falloff(s_opt: ?*Sample, graph: ?*anyopaque, pointcount: i32) callconv(.winapi) void {
    const s = s_opt orelse return;
    s.setFalloff(.spread, falloffPtr(graph), pointcount);
}
pub fn AIL_set_sample_3D_position_segments(s_opt: ?*Sample, segments: ?*anyopaque, count: i32) callconv(.winapi) void {
    _ = segments;
    _ = count;
    // SDK (m3d.cpp) stores the position-segment graph (no engine consumer yet)
    // and marks the sample 3D; reflect at least the observable is_3D state.
    const s = s_opt orelse return;
    s.is_3D = 1;
}

// --- Event command queue (audition/remote-control build API) ---
// The deferred command queue itself is not implemented; these match the SDK
// signatures (return types matter — S32 in EAX, U64 in EDX:EAX) and report
// benign success so a caller's result register is defined. Builders return the
// running token; the *_start/*_by_name/*_end_named finalizers return an id.
var g_enqueue_token: i32 = 1;
pub fn AIL_enqueue_event_start() callconv(.winapi) i32 {
    g_enqueue_token +%= 1;
    return g_enqueue_token;
}
pub fn AIL_enqueue_event_cancel(token: i32) callconv(.winapi) void {
    _ = token;
}
pub fn AIL_enqueue_event_context(token: ?*i32, system: ?*anyopaque) callconv(.winapi) i32 {
    _ = system;
    return if (token) |t| t.* else 0;
}
pub fn AIL_enqueue_event_end_named(token: i32, name: ?*anyopaque) callconv(.winapi) u64 {
    _ = name;
    return @intCast(@max(token, 0));
}
pub fn AIL_enqueue_event_selection(token: ?*i32, selection: u32) callconv(.winapi) i32 {
    _ = selection;
    return if (token) |t| t.* else 0;
}
pub fn AIL_enqueue_event_filter(token: ?*i32, apply_to_id: u64) callconv(.winapi) i32 {
    _ = apply_to_id;
    return if (token) |t| t.* else 0;
}
pub fn AIL_enqueue_event_variablef(token: ?*i32, name: ?*anyopaque, value: f32) callconv(.winapi) i32 {
    _ = name;
    _ = value;
    return if (token) |t| t.* else 0;
}
pub fn AIL_enqueue_event_buffer(token: ?*i32, user_buffer: ?*anyopaque, user_buffer_len: i32, user_buffer_is_ptr: i32) callconv(.winapi) i32 {
    _ = user_buffer;
    _ = user_buffer_len;
    _ = user_buffer_is_ptr;
    return if (token) |t| t.* else 0;
}
pub fn AIL_enqueue_event_position(token: ?*i32, x: f32, y: f32, z: f32) callconv(.winapi) i32 {
    _ = x;
    _ = y;
    _ = z;
    return if (token) |t| t.* else 0;
}
pub fn AIL_enqueue_event_velocity(token: ?*i32, _: f32, _: f32, _: f32, _: f32) callconv(.winapi) i32 {
    return if (token) |t| t.* else 0;
}
pub fn AIL_event_system_command_queue_remaining() callconv(.winapi) u32 {
    return 0;
}
pub fn AIL_set_event_settings(a0: i32) callconv(.winapi) void {
    _ = a0;
}
pub fn AIL_set_event_sample_functions(a0: ?*anyopaque, a1: ?*anyopaque) callconv(.winapi) void {
    _ = a0;
    _ = a1;
}

// --- Event-step builders (event VM bytecode) ---
pub fn AIL_add_enable_limit_event_step(a0: ?*anyopaque, a1: ?*anyopaque) callconv(.winapi) i32 {
    const e: *openmiles.event.EventConstruct = @ptrCast(@alignCast(a0 orelse return 0));
    const name = if (a1) |p| std.mem.span(@as([*:0]const u8, @ptrCast(p))) else "";
    return if (e.addOneString(.enable_limit, name)) 1 else 0;
}
pub fn AIL_add_move_var_event_step(a0: ?*anyopaque, a1: ?*anyopaque, a2: ?*anyopaque, a3: ?*anyopaque, a4: ?*anyopaque) callconv(.winapi) i32 {
    const e: *openmiles.event.EventConstruct = @ptrCast(@alignCast(a0 orelse return 0));
    // SDK: name(a1), times F32[2](a2), interp_types S32[2](a3), values F32[3](a4).
    const ok = e.addMoveVar(a1, @ptrCast(@alignCast(a2)), @ptrCast(@alignCast(a3)), @ptrCast(@alignCast(a4)));
    return if (ok) 1 else 0;
}
pub fn AIL_add_set_lfo_event_step(a0: ?*anyopaque, a1: ?*anyopaque, a2: ?*anyopaque, a3: ?*anyopaque, a4: ?*anyopaque, a5: i32, a6: i32, a7: i32, a8: i32, a9: i32) callconv(.winapi) i32 {
    const e: *openmiles.event.EventConstruct = @ptrCast(@alignCast(a0 orelse return 0));
    // SDK: name(a1), base(a2), amp(a3), freq(a4), invert(a5), polarity(a6),
    // waveform(a7), dutycycle(a8), isLFO(a9).
    return if (e.addSetLfo(a1, a2, a3, a4, a5, a6, a7, a8, a9)) 1 else 0;
}
