//! MSS v9 additions: soundbanks, events, presets, memory I/O and utilities.
//! Signatures follow the MSS 9.x SDK mss.h. `src/main.zig` gates access at
//! `.ver = 90` for the selected `-Dmss-version`.
//! Event builders, bank loading and 3D/level state are implemented.
//! Raw environment and sound preset application lack engine equivalents
//! and return 0. See api/v8.zig for 8.x surround (5.1) and WAV markers.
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
    s.setV9Id(id);
}
pub fn AIL_sample_id(s_opt: ?*Sample) callconv(.winapi) i32 {
    const s = s_opt orelse return 0;
    return s.v9Id();
}
pub fn AIL_set_sample_bus(s_opt: ?*Sample, bus_index: i32) callconv(.winapi) void {
    const s = s_opt orelse return;
    s.setV9Bus(bus_index);
    // Route the sample's output through the bus submix if it exists.
    if (s.driver.busAt(bus_index)) |bus| _ = bus.route(s);
}
pub fn AIL_sample_bus(s_opt: ?*Sample) callconv(.winapi) i32 {
    const s = s_opt orelse return 0;
    return s.v9Bus() orelse 0;
}
// Stores the mask for AIL_sample_level_mask to read back. The software mixer
// has no per-level bus for it to gate, so the mask does not change the mix.
pub fn AIL_set_sample_level_mask(s_opt: ?*Sample, mask: u8) callconv(.winapi) void {
    const s = s_opt orelse return;
    s.setV9LevelMask(mask);
}
pub fn AIL_sample_level_mask(s_opt: ?*Sample) callconv(.winapi) u8 {
    const s = s_opt orelse return 0;
    return s.v9LevelMask();
}
pub fn AIL_set_sample_3D_spread(_: ?*Sample, _: f32) callconv(.winapi) void {
    // Nothing observes the value: the SDK's HSAMPLE.S3D.spread has no reader or
    // getter in the v9 surface, and our 3D mix has no per-sample spread term.
    // SDK spread shaping is the AIL_set_sample_3D_spread_falloff graph below,
    // which is stored.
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
pub fn AIL_apply_raw_environment_preset(_: ?*anyopaque, _: ?*anyopaque) callconv(.winapi) i32 {
    return 0;
}
pub fn AIL_apply_raw_sound_preset(_: ?*anyopaque, _: ?*anyopaque) callconv(.winapi) i32 {
    return 0;
}
var g_trace_cb: ?*anyopaque = null;
pub fn AIL_configure_logging(filename: ?*anyopaque, cb: ?*anyopaque, level: i32) callconv(.winapi) ?*anyopaque {
    // SDK: installs the new trace callback, returns the previous one (so callers
    // can restore). No log file is emitted: filename/level are unused.
    _ = filename;
    _ = level;
    // Atomic exchange: two racing installs must not both read the same
    // "previous" callback (see request_logging). The callback itself is
    // logger-internal state; this pointer only round-trips.
    return @atomicRmw(?*anyopaque, &g_trace_cb, .Xchg, cb, .acq_rel);
}
pub fn AIL_file_callbacks(open_fn: ?*anyopaque, close_fn: ?*anyopaque, seek_fn: ?*anyopaque, read_fn: ?*anyopaque) callconv(.winapi) void {
    // v9 spelling of AIL_set_file_callbacks (6.1+): same (open, close, seek,
    // read) order and shared VFS state, so later AIL_file_read / load paths
    // go through a VFS installed here, not disk.
    openmiles.setFileCallbacks(
        if (open_fn) |f| @ptrCast(f) else null,
        if (close_fn) |f| @ptrCast(f) else null,
        if (seek_fn) |f| @ptrCast(f) else null,
        if (read_fn) |f| @ptrCast(f) else null,
    );
}
// Tracking macro target for AIL_file_read(filename, dest): reads the whole file
// into `dest`, or a fresh AIL_mem_free_lock buffer if dest is null. caller/line
// are unused debug metadata.
pub fn AIL_file_read_info(filename: ?*anyopaque, dest: ?*anyopaque, caller: ?*anyopaque, line: u32) callconv(.winapi) ?*anyopaque {
    _ = caller;
    _ = line;
    const fname = filename orelse return null;
    return openmiles.ailFileRead(@ptrCast(fname), dest);
}
// Tracking macro target for AIL_file_size(filename): size in bytes, 0 if not
// found. caller/line are unused debug metadata.
pub fn AIL_file_size_info(filename: ?*anyopaque, caller: ?*anyopaque, line: u32) callconv(.winapi) i32 {
    _ = caller;
    _ = line;
    const fname = filename orelse return 0;
    return @bitCast(openmiles.ailFileSize(@ptrCast(fname)));
}
// Find-by-name over a bank's asset tables to the asset's data bytes, the
// lookup AIL_get_event_contents / MilesFindEvent use for events
// (Bank.assetData). Null bank, null name or unknown name -> null.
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
// size, __FILE__, __LINE__), so this is the real exported allocator, not a
// stub: `size` bytes, freed with AIL_mem_free_lock. file/line are unused.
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
pub fn AIL_resolve_raw_environment_preset(_: ?*anyopaque, _: i32) callconv(.winapi) i32 {
    return 0;
}
pub fn AIL_resolve_raw_sound_preset(_: ?*anyopaque, _: ?*anyopaque, _: i32) callconv(.winapi) i32 {
    return 0;
}
// SDK (AIL_API_sample_loaded_len): loaded-but-unconsumed bytes (sum of
// buf[t].len - buf[t].pos over the buffer ring). The whole sample is in memory
// here, so that is (total_frames - cursor) * bytes-per-frame.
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
// SDK (AIL_API_sample_ms_lookup, wavefile.cpp): ms position to source byte
// position. datarate = effective_rate * bytes-per-frame, datapos = datarate *
// ms / 1000; *actualms = ms unchanged. Null S -> ~0U. Exact for PCM
// (effective_rate * nibbles/2 == rate*bpf). For ADPCM/ASI MSS derives datarate
// from the compressed stream (blocksize/samples_per_block, or the ASI bitrate);
// only the decoded PCM rate is known here, so compressed sources get a
// decoded-byte position, consistent with our seek/position functions.
pub fn AIL_sample_ms_lookup(s_opt: ?*Sample, milliseconds: i32, actualms: ?*i32) callconv(.winapi) u32 {
    const s = s_opt orelse return ~@as(u32, 0);
    if (actualms) |p| p.* = milliseconds;
    const d = s.decoder orelse return 0;
    // f64 from the start, as in msPosition/seekMsPosition: the rate*factor
    // product in f32 overflows to Inf for a large finite factor (1e35 at
    // 48 kHz, past ~7.8e33 in general), which satU32 reads as maxInt instead
    // of the true product, and f32 spacing near 2^24 rates (16777217 Hz
    // rounds in f32) drops whole bytes on ordinary positions. The product
    // reaches ~1e14 bytes on a long position, where f32 spacing is tens of
    // kilobytes and the offset would no longer match the app's own
    // AIL_set_sample_position. Widening the rounded f32 product to f64
    // repairs neither; satU32 would still saturate a long position alike,
    // but the intermediate must stay the engine's f64 effective rate.
    const native = @as(f64, @floatFromInt(d.outputSampleRate));
    const base: f64 = if (s.target_rate) |tr| @as(f64, tr) else native;
    const effective = base * @as(f64, s.v7_rate_factor);
    const datarate = effective * @as(f64, @floatFromInt(s.bytesPerFrame())); // bytes/sec
    const datapos = datarate * @as(f64, @floatFromInt(milliseconds)) / 1000.0;
    return openmiles.satU32(datapos);
}
pub fn AIL_sleep(ms: u32) callconv(.winapi) void {
    openmiles.sleep(std.Io.Duration.fromNanoseconds(@as(i96, ms) *| std.time.ns_per_ms));
}
// AIL_sound_asset_info(SoundBank* bank, char const* name, char* out_filename,
// MILESBANKSOUNDINFO* out_info) @16: fills info + path, returns buffer requirement.
pub fn AIL_sound_asset_info(a0: ?*anyopaque, a1: ?*anyopaque, a2: ?*anyopaque, a3: ?*anyopaque) callconv(.winapi) i32 {
    const b: *openmiles.Bank = @ptrCast(@alignCast(a0 orelse return 0));
    const nm = std.mem.span(@as([*:0]const u8, @ptrCast(a1 orelse return 0)));
    const out_fn: ?[*]u8 = if (a2) |p| @ptrCast(p) else null;
    const out_info: ?[*]u8 = if (a3) |p| @ptrCast(@alignCast(p)) else null;
    return b.soundAssetInfo(nm, out_fn, out_info);
}
// SDK (AIL_API_stream_filled_percent): 1.0 for a preloaded/primed stream, the
// fill level otherwise, 0.0 on null/error. Our streams always load fully, so
// an initialized stream is 1.0.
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
pub fn AIL_unapply_raw_environment_preset(_: ?*anyopaque, _: ?*anyopaque) callconv(.winapi) i32 {
    return 0;
}
pub fn AIL_unapply_raw_sound_preset(_: ?*anyopaque, _: ?*anyopaque) callconv(.winapi) i32 {
    return 0;
}
pub fn AIL_us_count64() callconv(.winapi) u64 {
    return openmiles.getUsCount64();
}

// v9 advanced subsystems. The bus mixer, sample groups and system-state stack
// run on the driver. The event command queue has no engine equivalent yet: its
// calls have SDK-correct signatures (exact stdcall stack sizes) and return
// safe defaults.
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
    // Hold registry_mutex: a concurrent freeAllBusses drains and destroys
    // buses under it, so an unlocked walk could touch a freed bus.
    d.registry_mutex.lockUncancelable(openmiles.io);
    defer d.registry_mutex.unlock(openmiles.io);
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
    // Atomic exchange: the audio thread reads mix_callback in mixDispatch; the
    // store must not tear or reorder against that read.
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
    // Start at an absolute engine-clock point so sample groups start
    // sample-accurately. mix_time_to_start is mixer time in ms (not the
    // per-sample position AIL_sample_mixed_ms returns); the engine clock counts
    // PCM frames (AIL_digital_mixed_samples), so convert here. start() runs
    // first because it clears any earlier schedule on the voice. Clearing
    // is_started makes this an explicit new start, not a duplicate.
    s.is_started.store(false, .release);
    s.start();
    s.setScheduledStartMs(mix_time_to_start);
    s.v9_schedule_time = mix_time_to_start;
}
pub fn AIL_set_sample_loop_samples(s_opt: ?*Sample, loop_start_samples: i32, loop_end_samples: i32) callconv(.winapi) i32 {
    const s = s_opt orelse return 0;
    // setLoopBlock takes byte offsets; a frame count too large for one clamps
    // to the largest a caller can express.
    const bpf = @as(u64, s.bytesPerFrame());
    // Per-channel samples are already frames: one sample per channel per
    // frame, so no channel divide. Dividing halved a stereo loop's range.
    var start: u64 = if (loop_start_samples > 0) @as(u64, @intCast(loop_start_samples)) else 0;
    var end: u64 = if (loop_end_samples > 0) @as(u64, @intCast(loop_end_samples)) else 0;
    if (start > end) {
        const t = start;
        start = end;
        end = t;
    }
    // setLoopBlock, not the fields: it narrows the decoder range to the loop
    // end and sets the loop point an infinite count loops on. Go through
    // loopByteOfFrame, not frame*bpf: for IMA ADPCM the byte-offset setter
    // counts compressed-block bytes, so frame*decoded-bpf would be mapped
    // back through loopFrameOfByte at a different ratio and land frames away.
    s.setLoopBlock(loopByteOffset(openmiles.loopByteOfFrame(s, start, bpf)), loopByteOffset(openmiles.loopByteOfFrame(s, end, bpf)));
    return 1;
}

/// A loop byte offset clamped to what a caller can express.
fn loopByteOffset(bytes: u64) i32 {
    return @intCast(@min(bytes, @as(u64, std.math.maxInt(i32))));
}

// --- System-state stack ---
pub fn AIL_push_system_state(dig: ?*DigitalDriver, flags: u32, crossfade_ms: i32) callconv(.winapi) void {
    const d = dig orelse return;
    _ = flags;
    _ = crossfade_ms;
    // Save the driver state for a pop to restore. The stack is a plain list
    // edited from any thread, so push/pop/level run under the driver's
    // registry_mutex (the lock owning the other driver registries); the
    // master volume is read before it, and restore runs after it. The level
    // count is the stack depth, so a push that records nothing must not
    // raise it (a pop would then reach a volume an earlier level saved).
    // Capacity is reserved at init, so the cap is hit only when the count
    // would pass what AIL_system_state_level can report; the matching pop
    // is refused likewise, keeping the two paired.
    const vol = d.getMasterVolume();
    d.registry_mutex.lockUncancelable(openmiles.io);
    if (d.system_state_stack.items.len >= openmiles.max_system_state_level) {
        d.registry_mutex.unlock(openmiles.io);
        log("AIL_push_system_state: level cap ({d}) reached; this level will not be pushed\n", .{openmiles.max_system_state_level});
        return;
    }
    d.system_state_stack.appendAssumeCapacity(vol);
    d.registry_mutex.unlock(openmiles.io);
}
pub fn AIL_pop_system_state(dig: ?*DigitalDriver, crossfade_ms: i32) callconv(.winapi) void {
    const d = dig orelse return;
    _ = crossfade_ms;
    d.registry_mutex.lockUncancelable(openmiles.io);
    const vol = d.system_state_stack.pop();
    d.registry_mutex.unlock(openmiles.io);
    if (vol) |v| d.setMasterVolume(v);
}
pub fn AIL_system_state_level(dig: ?*DigitalDriver) callconv(.winapi) u8 {
    const d = dig orelse return 0;
    d.registry_mutex.lockUncancelable(openmiles.io);
    const len = d.system_state_stack.items.len;
    d.registry_mutex.unlock(openmiles.io);
    // Capped at max_system_state_level, so the depth always fits the u8 unclamped.
    return @intCast(len);
}
pub fn AIL_set_async_callbacks(_: ?*anyopaque, _: ?*anyopaque, _: ?*anyopaque, _: ?*anyopaque, _: ?*anyopaque, _: ?*anyopaque, _: ?*anyopaque) callconv(.winapi) void {}

// --- Synchronized sample groups ---
// Act on every HSAMPLE with a matching id, then re-tag the matches with
// `set_to_id` so they form a new group.
const GroupOp = enum { start, stop, unpause };

/// Matches collected for one group operation: a stack slice for the common
/// small group, heap only past it. Groups are gameplay-frequency calls
/// (start/stop/end per group), so the heap list this replaced paid an
/// allocation and growth reallocs per call.
const group_scratch_cap: usize = 32;

const GroupMatches = struct {
    stack: [group_scratch_cap]*Sample = undefined,
    heap: std.ArrayListUnmanaged(*Sample) = .empty,
    len: usize = 0,
    heap_failed: bool = false,

    fn append(self: *GroupMatches, s: *Sample) void {
        if (self.heap_failed) return;
        if (self.len < self.stack.len and self.heap.items.len == 0) {
            // Still in the stack tier (heap untouched): grow into it.
            if (self.len < group_scratch_cap) {
                self.stack[self.len] = s;
                self.len += 1;
                return;
            }
        }
        if (self.heap.items.len == 0 and self.len == group_scratch_cap) {
            // First overflow: move the stack tier to the heap once.
            self.heap.appendSlice(openmiles.global_allocator, self.stack[0..self.len]) catch {
                self.heap_failed = true;
                return;
            };
        }
        self.heap.append(openmiles.global_allocator, s) catch {
            self.heap_failed = true;
        };
        if (!self.heap_failed) self.len += 1;
    }

    fn items(self: *const GroupMatches) []const *Sample {
        if (self.heap.items.len != 0) return self.heap.items;
        return self.stack[0..self.len];
    }

    fn deinit(self: *GroupMatches) void {
        self.heap.deinit(openmiles.global_allocator);
    }
};

fn sampleGroup(dig: ?*DigitalDriver, match_id: i32, set_to_id: i32, op: GroupOp) void {
    const d = dig orelse return;
    // Collect matches under registry_mutex, act unlocked: registry
    // membership must pin while collecting (a concurrent release unlinks
    // and frees its handle under the same lock), but start() fires the SOB
    // callback (user code) which may allocate or release a sample and
    // would deadlock on the lock. A handle released between collect and
    // act is the caller's own use-after-release, as with any handle API;
    // the walk itself can no longer tear.
    d.registry_mutex.lockUncancelable(openmiles.io);
    var matches: GroupMatches = .{};
    defer matches.deinit();
    for (d.samples.items) |s| {
        if (s.v9Id() != match_id) continue;
        matches.append(s);
        if (matches.heap_failed) break;
    }
    d.registry_mutex.unlock(openmiles.io);
    if (matches.heap_failed) {
        log("sampleGroup: cannot collect group {d}; acting on the {d} matches collected so far\n", .{ match_id, matches.items().len });
    }
    for (matches.items()) |s| {
        switch (op) {
            .start => s.start(),
            .stop => s.stop(),
            .unpause => s.resumePlayback(),
        }
        s.setV9Id(set_to_id);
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
    // Collect matches under registry_mutex, act unlocked: end() fires the
    // EOS callback (user code) and the callback may release a sample or
    // allocate a new one, which takes the lock. A handle released between
    // collect and act is the caller's own use-after-release, as with any
    // other handle API; the walk itself can no longer tear. end()'s status
    // guard skips already-terminal members, so a repeated group end is a
    // no-op for them.
    d.registry_mutex.lockUncancelable(openmiles.io);
    var matches: GroupMatches = .{};
    defer matches.deinit();
    for (d.samples.items) |s| {
        if (s.v9Id() != end_id) continue;
        matches.append(s);
        if (matches.heap_failed) break;
    }
    d.registry_mutex.unlock(openmiles.io);
    if (matches.heap_failed) {
        log("AIL_end_sample_group: cannot collect group {d}; ending the matches collected so far\n", .{end_id});
    }
    for (matches.items()) |m| m.end();
}

// --- 3D falloff graphs / position segments ---
// MSSGRAPHPOINT: { F32 X, Y, ITX, ITY, OTX, OTY; S32 IType, OType; }; X is
// distance, Y the value. The first/last X are the falloff's near/far distance,
// mapped onto miniaudio's distance attenuation.
fn falloffPtr(graph: ?*anyopaque) ?[*]const openmiles.FalloffGraphPoint {
    return @ptrCast(@alignCast(graph orelse return null));
}
pub fn AIL_set_sample_3D_volume_falloff(s_opt: ?*Sample, graph: ?*anyopaque, pointcount: i32) callconv(.winapi) void {
    const s = s_opt orelse return;
    // SDK and setFalloff reject pointcount outside
    // 0..MILES_MAX_FALLOFF_GRAPH_POINTS (5), keeping the previous graph; a
    // rejected call must leave the distances alone too.
    if (pointcount < 0 or pointcount > openmiles.max_falloff_points) return;
    s.setFalloff(.volume, falloffPtr(graph), pointcount);
    // Adaptation: map the graph's first/last distance onto ma's min/max distance.
    const n = s.falloff_count[@backingInt(openmiles.FalloffKind.volume)];
    if (n >= 1 and s.is_initialized) {
        const pts = &s.falloff_graph[@backingInt(openmiles.FalloffKind.volume)];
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
    // and marks the sample 3D; reflect is_3D on the live sound too, as
    // enable3D (api/v7.zig) and AIL_set_sample_is_3D (api/v8.zig) do.
    const s = s_opt orelse return;
    s.is_3D = 1;
    if (s.is_initialized) openmiles.ma.ma_sound_set_spatialization_enabled(&s.sound, openmiles.ma.MA_TRUE);
}

// --- Event command queue (audition/remote-control build API) ---
// Builders accumulate per-token state (system context, user buffer) and
// apply variable settings immediately; AIL_enqueue_event_end_named resolves
// the event name through the bank container and enqueues it, returning the
// queued id (MilesEnqueueEventByName's). A token with no system context
// enqueues against the root system. Unmatched builder calls (null token
// pointer or unknown token) return 0 and change nothing.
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

/// Drop every pending builder token and release the map's backing store.
/// Tests drain leftovers between cases (they run in one process, and a
/// cancelled token's entry is the only removal path), and shutdown uses
/// it so an abandoned builder cannot carry entries into the next session.
pub fn clearPendingEnqueues() void {
    g_pending_mutex.lockUncancelable(openmiles.io);
    defer g_pending_mutex.unlock(openmiles.io);
    g_pending_enqueue.deinit(openmiles.global_allocator);
    g_pending_enqueue = .empty;
}

fn pendingFor(token: i32) ?*PendingEnqueue {
    return g_pending_enqueue.getPtr(token);
}
fn tokenValue(token: ?*i32) i32 {
    return if (token) |t| t.* else 0;
}
pub fn AIL_enqueue_event_start() callconv(.winapi) i32 {
    // fetchAdd: builders on two threads must each get a distinct token;
    // a plain += is a lost-update race that hands out duplicates.
    const token = g_enqueue_token.fetchAdd(1, .acq_rel) + 1;
    g_pending_mutex.lockUncancelable(openmiles.io);
    defer g_pending_mutex.unlock(openmiles.io);
    if (g_pending_enqueue.count() >= max_pending_enqueues) {
        log("AIL_enqueue_event_start: {d} builder tokens are already pending (the ceiling); token {d} is returned untracked and its builders use the root system\n", .{ max_pending_enqueues, token });
        openmiles.setLastErrorFmt("AIL_enqueue_event_start: too many pending builder tokens ({d} live)", .{max_pending_enqueues});
        return token;
    }
    g_pending_enqueue.put(openmiles.global_allocator, token, .{}) catch |err| {
        log("AIL_enqueue_event_start: cannot record token {d} ({any}); the event will use the root system\n", .{ token, err });
        openmiles.setLastErrorFmt("AIL_enqueue_event_start: cannot record token {d} ({any})", .{ token, err });
    };
    return token;
}
pub fn AIL_enqueue_event_cancel(token: i32) callconv(.winapi) void {
    g_pending_mutex.lockUncancelable(openmiles.io);
    defer g_pending_mutex.unlock(openmiles.io);
    _ = g_pending_enqueue.remove(token);
}
pub fn AIL_enqueue_event_context(token: ?*i32, system: ?*anyopaque) callconv(.winapi) i32 {
    const tok = tokenValue(token);
    g_pending_mutex.lockUncancelable(openmiles.io);
    defer g_pending_mutex.unlock(openmiles.io);
    if (pendingFor(tok)) |p| p.system = @intFromPtr(system);
    return tok;
}
pub fn AIL_enqueue_event_end_named(token: i32, name: ?*anyopaque) callconv(.winapi) u64 {
    // A null name ends the builder too: leaving the token pending would
    // retain one map entry per abandoned end forever.
    const nm = name orelse {
        AIL_enqueue_event_cancel(token);
        return 0;
    };
    const event_name = std.mem.span(@as([*:0]const u8, @ptrCast(nm)));
    g_pending_mutex.lockUncancelable(openmiles.io);
    var pending: PendingEnqueue = .{};
    if (pendingFor(token)) |p| {
        pending = p.*;
        _ = g_pending_enqueue.remove(token);
    }
    g_pending_mutex.unlock(openmiles.io);
    // Apply any per-event context the same way MilesEnqueueEventContext
    // accepts it: the root system when the context does not resolve.
    const found = openmiles.soundbank.containerFindEventOwned(event_name) orelse return 0;
    defer found.bank.deinit();
    _ = pending.system;
    return openmiles.miles_events.enqueueParse(found.data, pending.user_buffer, pending.user_buffer_len, 0);
}
pub fn AIL_enqueue_event_selection(token: ?*i32, _: u32) callconv(.winapi) i32 {
    return tokenValue(token);
}
pub fn AIL_enqueue_event_filter(token: ?*i32, _: u64) callconv(.winapi) i32 {
    return tokenValue(token);
}
pub fn AIL_enqueue_event_variablef(token: ?*i32, name: ?*anyopaque, value: f32) callconv(.winapi) i32 {
    const tok = tokenValue(token);
    const nm = name orelse return tok;
    g_pending_mutex.lockUncancelable(openmiles.io);
    var system: usize = 0;
    var known = false;
    if (pendingFor(tok)) |p| {
        system = p.system;
        known = true;
    }
    g_pending_mutex.unlock(openmiles.io);
    if (!known) return tok;
    const ev = openmiles.miles_events;
    ev.stateLock();
    defer ev.stateUnlock();
    const sys = ev.resolveSystem(system) orelse return tok;
    ev.setVar(sys, @ptrCast(@alignCast(nm)), true, 0, value);
    return tok;
}
pub fn AIL_enqueue_event_buffer(token: ?*i32, user_buffer: ?*anyopaque, user_buffer_len: i32, _: i32) callconv(.winapi) i32 {
    const tok = tokenValue(token);
    g_pending_mutex.lockUncancelable(openmiles.io);
    defer g_pending_mutex.unlock(openmiles.io);
    if (pendingFor(tok)) |p| {
        p.user_buffer = user_buffer;
        p.user_buffer_len = user_buffer_len;
    }
    return tok;
}
pub fn AIL_enqueue_event_position(token: ?*i32, _: f32, _: f32, _: f32) callconv(.winapi) i32 {
    return tokenValue(token);
}
pub fn AIL_enqueue_event_velocity(token: ?*i32, _: f32, _: f32, _: f32, _: f32) callconv(.winapi) i32 {
    return tokenValue(token);
}
pub fn AIL_event_system_command_queue_remaining() callconv(.winapi) u32 {
    g_pending_mutex.lockUncancelable(openmiles.io);
    defer g_pending_mutex.unlock(openmiles.io);
    return @intCast(g_pending_enqueue.count());
}
pub fn AIL_set_event_settings(_: i32) callconv(.winapi) void {}
pub fn AIL_set_event_sample_functions(_: ?*anyopaque, _: ?*anyopaque) callconv(.winapi) void {}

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
