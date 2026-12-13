//! API coverage smoke test.
//!
//! Calls each exported C-ABI function of the api modules imported below at
//! least once, verifying it links, is reachable, and survives a benign/null
//! call. Deep behavior and adversarial input are in fuzz_test.zig and
//! main_test.zig; scripts/check_exports.py and main_test.zig cover the rest of
//! the export table.
//!
//! Convention: nullable handles are passed null (exercises the guard path);
//! non-optional pointer params get a scratch buffer or a real handle where the
//! callee dereferences it (e.g. a filter).

const std = @import("std");
const testing = std.testing;
const openmiles = @import("openmiles");

const dg = @import("api/digital.zig");
const flt = @import("api/filter.zig");
const mem = @import("api/memory.zig");
const td = @import("api/3d.zig");
const st = @import("api/stream.zig");
const qk = @import("api/quick.zig");
const rb = @import("api/redbook.zig");
const tm = @import("api/timer.zig");
const fl = @import("api/file.zig");
const inp = @import("api/input.zig");
const md = @import("api/midi.zig");
const dl = @import("api/dls.zig");
const rib = @import("api/rib.zig");

fn dummyTimerCb(_: u32) callconv(.winapi) void {}

// Variadic C exports (defined in src/bindings/c_impl.c).
extern fn AIL_debug_printf(fmt: [*:0]const u8, ...) callconv(.c) void;
extern fn AIL_sprintf(buf: ?[*:0]u8, fmt: ?[*:0]const u8, ...) callconv(.c) ?[*:0]u8;

// Crash-verification smoke test: plain allocator (no leak abort). fuzz_test.zig
// leak-checks the parsing paths with testing.allocator.
const alloc = std.heap.page_allocator;

// File-wide scratch: one buffer, one set of out-params, one enumeration
// cursor. Tests run in declaration order, so this is deterministic, but a
// cursor left by an earlier test starts the next enumerate call mid-list;
// resetEnumerators() gives every test the same starting state.
var scratch: [512]u8 align(64) = @splat(0);
var u32o: u32 = 0;
var i32o: i32 = 0;
var f32o: f32 = 0;
var next: ?*anyopaque = null;
var prov: ?*openmiles.Provider = null;
var namep: [*:0]const u8 = "x";

fn sc() *anyopaque {
    return @ptrCast(&scratch);
}

fn resetEnumerators() void {
    next = null;
    prov = null;
    namep = "x";
}

fn freeLock(p: ?*anyopaque) void {
    if (p) |ptr| mem.AIL_mem_free_lock(ptr);
}

test "coverage: digital.zig exports" {
    resetEnumerators();
    // Lifecycle / globals. Each startup bumps the process use count by one
    // (pinned in main_test); this test balances it with one shutdown at the
    // end, which the lifecycle test below relies on.
    const uses_before = dg.startupUseCount();
    try testing.expectEqual(uses_before + 1, dg.AIL_startup());
    // last_error is a stable buffer pointer: the same address every call,
    // and set_error's text is visible through it.
    try testing.expectEqual(@intFromPtr(dg.AIL_last_error()), @intFromPtr(dg.AIL_last_error()));
    dg.AIL_set_error("om_cov_err");
    try testing.expectEqualStrings("om_cov_err", std.mem.span(dg.AIL_last_error()));
    dg.AIL_set_error(null); // null clears, per the SDK
    try testing.expectEqualStrings("", std.mem.span(dg.AIL_last_error()));
    // The preference table is a process global that outlives this test and
    // main_test asserts shipped defaults against it, so restore the prior
    // value after writing one the exporter would not be called with.
    const old_pref = dg.AIL_set_preference(0, 0);
    defer _ = dg.AIL_set_preference(0, old_pref);
    // set returns previous; get reads back the installed value.
    try testing.expectEqual(@as(i32, 0), dg.AIL_get_preference(0));
    try testing.expectEqual(@as(i32, 0), dg.AIL_set_preference(0, 17));
    try testing.expectEqual(@as(i32, 17), dg.AIL_get_preference(0));
    // Monotonic counters never go backwards across consecutive reads.
    const ms1 = dg.AIL_ms_count();
    try testing.expect(dg.AIL_ms_count() >= ms1);
    const us1 = dg.AIL_us_count();
    try testing.expect(dg.AIL_us_count() >= us1);
    dg.AIL_delay(0);
    // lock/unlock and lock_mutex/unlock_mutex are documented no-ops (the
    // engine is single-threaded at the API boundary); there is no state
    // to observe, so the call is the contract: balanced pairs must not
    // deadlock, crash, or disturb the counters around them.
    dg.AIL_lock();
    dg.AIL_unlock();
    dg.AIL_lock_mutex();
    dg.AIL_unlock_mutex();
    try testing.expect(dg.AIL_ms_count() >= ms1);
    try testing.expectEqual(@as(?*anyopaque, null), dg.AIL_background());
    try testing.expectEqual(@as(i32, 1), dg.AIL_MMX_available());
    try testing.expectEqual(@as(?*anyopaque, null), dg.AIL_HWND());
    dg.AIL_serve();
    // AIL_serve with no driver open is a no-op, not a deref of the null
    // last-driver slot. That it actually ticks an open driver is pinned
    // in main_test ("AIL_serve advances auto-updated 3D sources...").
    // Redist directory round-trips through the returned stored pointer.
    try testing.expectEqualStrings("x", std.mem.span(dg.AIL_set_redist_directory("x")));
    // Reset: this global is shared with the test binary's other files, and
    // main_test asserts a cleared directory reads back empty
    // ("getRedistDirectory is empty when none is set").
    openmiles.setRedistDirectory("");

    // A real device-less driver, initialized sample and filter for
    // dereferenced params.
    const drv = try openmiles.DigitalDriver.init(alloc, 44100, 16, 2);
    defer drv.deinit();
    const pcm: [64]u8 align(2) = @splat(0);
    const wav = try openmiles.buildWavFromPcm(alloc, &pcm, 1, 8000, 16);
    defer alloc.free(wav);
    const s = try openmiles.Sample.init(drv);
    defer s.deinit();
    // A swallowed load failure would leave the sample-block below running
    // against an empty handle and still report green.
    try s.loadFromMemory(wav, false);
    const myprov = try openmiles.Provider.init(alloc);
    defer myprov.deinit();
    // Filter.init appends to the driver and builds a miniaudio node, so null
    // is a real failure; silently skipping the filter block would drop every
    // filter export from this file's coverage.
    const filt = flt.AIL_open_filter(myprov, drv) orelse return error.NoFilter;

    // Driver-level.
    // Setting a primary driver reports that driver back as the primary.
    try testing.expectEqual(drv, dg.AIL_primary_digital_driver(drv).?);
    try testing.expectEqual(drv, dg.AIL_primary_digital_driver(null).?);
    // No sample is playing yet (s is loaded but not started): CPU percent is
    // 0, and a no-device driver's latency is the documented 10 ms fallback.
    try testing.expectEqual(@as(i32, 0), dg.AIL_digital_CPU_percent(drv));
    try testing.expectEqual(@as(u32, 10), dg.AIL_digital_latency(drv));
    try testing.expectEqual(@as(u32, 0), dg.AIL_digital_latency(null));
    var cfgbuf: [64]u8 = undefined;
    var cfg_rate: i32 = 0;
    var cfg_format: i32 = 0;
    dg.AIL_digital_configuration(drv, &cfg_rate, &cfg_format, &cfgbuf);
    try testing.expectEqual(@as(i32, 44100), cfg_rate);
    // drv was init'd stereo 16-bit: the DIG_F stereo code (exact values
    // pinned in main_test's AIL_digital_configuration test).
    try testing.expectEqual(@as(i32, @intCast(@as(u32, @backingInt(openmiles.DigFormat.stereo_16)))), cfg_format);
    try testing.expectEqualStrings("OpenMiles (miniaudio)", std.mem.span(@as([*:0]const u8, @ptrCast(&cfgbuf))));
    try testing.expectEqual(@as(i32, 0), dg.AIL_digital_master_volume(null));
    dg.AIL_set_digital_master_volume(drv, 64);
    try testing.expectEqual(@as(i32, 64), dg.AIL_digital_master_volume(drv));
    try testing.expectEqual(@as(u32, 0), dg.AIL_active_sample_count(drv));
    try testing.expectEqual(@as(u32, 0), dg.AIL_active_sample_count(null));
    // s holds the mono 16-bit wav above: 2 bytes per frame.
    try testing.expectEqual(@as(u32, 2), dg.AIL_sample_granularity(s));
    try testing.expectEqual(@as(u32, 2048), dg.AIL_minimum_sample_buffer_size(drv, 44100, 0));
    try testing.expectEqual(@as(u32, 0), dg.AIL_minimum_sample_buffer_size(null, 44100, 0));
    {
        // DirectSound is not the backend: both out-pointers must be nulled,
        // not left holding the caller's stale values.
        var ds: ?*anyopaque = @ptrFromInt(1);
        var dsb: ?*anyopaque = @ptrFromInt(1);
        dg.AIL_get_DirectSound_info(s, &ds, &dsb);
        try testing.expectEqual(@as(?*anyopaque, null), ds);
        try testing.expectEqual(@as(?*anyopaque, null), dsb);
    }
    try testing.expectEqual(@as(i32, 1), dg.AIL_set_DirectSound_HWND(drv, sc()));
    try testing.expectEqual(@as(i32, 0), dg.AIL_set_DirectSound_HWND(null, sc()));
    // First driver-processor install returns the previous (null) processor;
    // clearing it returns the installed pointer.
    try testing.expectEqual(@as(?*anyopaque, null), dg.AIL_set_digital_driver_processor(drv, 0, sc()));
    try testing.expectEqual(@as(*anyopaque, sc()), dg.AIL_set_digital_driver_processor(drv, 0, null).?);
    // Guard returns only (real mixes/sizes are pinned in main_test): null
    // source and zero sources/size all return 0, never a stale length.
    try testing.expectEqual(@as(i32, 0), dg.AIL_process_digital_audio(sc(), 0, 0, 0, 0, null));
    try testing.expectEqual(@as(i32, 0), dg.AIL_size_processed_digital_audio(44100, 1, 0, sc()));
    try testing.expectEqual(@as(i32, 0), dg.AIL_size_processed_digital_audio(0, 1, 1, sc()));
    try testing.expectEqual(@as(i32, 0), dg.AIL_size_processed_digital_audio(44100, 1, 1, null));
    try testing.expectEqual(@as(i32, 1), dg.AIL_digital_handle_release(drv));
    try testing.expectEqual(@as(i32, 1), dg.AIL_digital_handle_reacquire(drv));
    try testing.expectEqual(@as(i32, 0), dg.AIL_digital_handle_release(null));
    try testing.expectEqual(@as(i32, 0), dg.AIL_digital_handle_reacquire(null));

    // Sample-level (real handle). NOTE: AIL_init_sample resets the sample,
    // so the read-backs below run after the setters, not before them.
    dg.AIL_set_sample_type(s, 1, 0);
    dg.AIL_set_sample_volume(s, 64);
    dg.AIL_set_sample_pan(s, 100);
    dg.AIL_set_sample_playback_rate(s, 22050);
    dg.AIL_set_sample_loop_count(s, 1);
    dg.AIL_set_sample_position(s, 0);
    dg.AIL_set_sample_ms_position(s, 0);
    // Every getter must read back exactly what its setter stored, catching a
    // getter wired to a neighbouring field (volume for pan, rate for length)
    // or a setter that drops its value. Volume 64/pan 100 differ so a swap
    // shows. Position 0 is the seek target just set; status is SMP_DONE (2)
    // for a loaded, never-started sample (pinned in main_test).
    try testing.expectEqual(@as(i32, 64), dg.AIL_sample_volume(s));
    try testing.expectEqual(@as(i32, 100), dg.AIL_sample_pan(s));
    try testing.expectEqual(@as(i32, 22050), dg.AIL_sample_playback_rate(s));
    try testing.expectEqual(@as(i32, 1), dg.AIL_sample_loop_count(s));
    try testing.expectEqual(@as(u32, 0), dg.AIL_sample_position(s));
    try testing.expectEqual(@as(u32, 2), dg.AIL_sample_status(s)); // SMP_DONE
    // Null-handle sentinels for the same getters.
    try testing.expectEqual(@as(u32, 0), dg.AIL_sample_status(null));
    try testing.expectEqual(@as(i32, 0), dg.AIL_sample_volume(null));
    try testing.expectEqual(@as(i32, 0), dg.AIL_sample_pan(null));
    try testing.expectEqual(@as(i32, -1), dg.AIL_sample_loop_count(null));
    try testing.expectEqual(@as(u32, 0), dg.AIL_sample_position(null));
    try testing.expectEqual(@as(u32, 0), dg.AIL_sample_user_data(null, 0));
    // F32 volume/pan: 0.5/0.25 read back on the i32 getters as 64/32
    // (nearest-step rounding of 0.5*127 / 0.25*127), proving the float setter
    // reaches the same stored fields, not a side table.
    dg.AIL_set_sample_volume_pan(s, 0.5, 0.0);
    try testing.expectEqual(@as(i32, 64), dg.AIL_sample_volume(s));
    dg.AIL_set_sample_volume_pan(s, 0.0, 0.25);
    try testing.expectEqual(@as(i32, 32), dg.AIL_sample_pan(s));
    // Distinct out-params, set to sentinel first: loaded mono 8000 Hz, 64 PCM
    // bytes = 32 frames = 4 ms total; playback rate 22050 set above rescales
    // both to 32000*1000/22050 ~ 1.45 ms. Same-pointer-twice left both swaps
    // and no-writes invisible. Null handle must write neither.
    var ms_total: i32 = -777;
    var ms_current: i32 = -777;
    dg.AIL_sample_ms_position(s, &ms_total, &ms_current);
    try testing.expectEqual(@as(i32, 1), ms_total);
    try testing.expectEqual(@as(i32, 0), ms_current);
    ms_total = -777;
    ms_current = -777;
    dg.AIL_sample_ms_position(null, &ms_total, &ms_current);
    try testing.expectEqual(@as(i32, -777), ms_total);
    try testing.expectEqual(@as(i32, -777), ms_current);
    dg.AIL_set_sample_user_data(s, 0, 0xABCD);
    try testing.expectEqual(@as(u32, 0xABCD), dg.AIL_sample_user_data(s, 0));
    try testing.expectEqual(@as(u32, 0), dg.AIL_sample_user_data(s, 1));
    dg.AIL_set_sample_reverb(s, 0.5, 0.1, 0.8); // level, reflect, decay
    // Distinct out-params: a swapped slot (e.g. decay read out of slot 1,
    // the pre-0.8 bug main_test pins elsewhere) passed the same-pointer
    // smoke call unchecked.
    var rev_level: f32 = -1;
    var rev_reflect: f32 = -1;
    var rev_decay: f32 = -1;
    dg.AIL_sample_reverb(s, &rev_level, &rev_reflect, &rev_decay);
    try testing.expectApproxEqAbs(@as(f32, 0.5), rev_level, 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.1), rev_reflect, 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.8), rev_decay, 1e-6);
    dg.AIL_set_sample_loop_block(s, 0, -1);
    dg.AIL_set_sample_adpcm_block_size(s, 512);
    // This sample was started/stopped/ended above (not at end of stream, not
    // done), so no buffer slot is ready: -1. Info still reports the loaded
    // length without starving.
    try testing.expectEqual(@as(i32, -1), dg.AIL_sample_buffer_ready(s));
    try testing.expectEqual(@as(i32, 0), dg.AIL_sample_buffer_ready(null));
    try testing.expectEqual(@as(i32, 0), dg.AIL_sample_buffer_info(s, 0, &u32o, &u32o, &i32o, &i32o));
    try testing.expectEqual(@as(i32, 0), dg.AIL_sample_buffer_info(null, 0, &u32o, &u32o, &i32o, &i32o));
    try testing.expectEqual(@as(i32, -1), i32o); // null sample: head/tail = -1
    // EOB/SOB/EOS registration swaps and returns the previous word.
    try testing.expectEqual(@as(?*anyopaque, null), dg.AIL_register_EOB_callback(s, sc()));
    try testing.expectEqual(@as(*anyopaque, sc()), dg.AIL_register_EOB_callback(s, null).?);
    try testing.expectEqual(@as(?*anyopaque, null), dg.AIL_register_SOB_callback(s, sc()));
    try testing.expectEqual(@as(*anyopaque, sc()), dg.AIL_register_SOB_callback(s, null).?);
    try testing.expectEqual(@as(?*anyopaque, null), dg.AIL_register_EOS_callback(s, sc()));
    try testing.expectEqual(@as(*anyopaque, sc()), dg.AIL_register_EOS_callback(s, null).?);
    try testing.expectEqual(@as(?*anyopaque, null), dg.AIL_register_EOB_callback(null, null));
    try testing.expectEqual(@as(?*anyopaque, null), dg.AIL_set_sample_processor(s, 0, null));
    dg.AIL_start_sample(s);
    dg.AIL_pause_sample(s);
    dg.AIL_resume_sample(s);
    dg.AIL_stop_sample(s);
    dg.AIL_end_sample(s);
    dg.AIL_set_sample_address(s, sc(), 0);
    // Both take the complete WAV image built above, so 0 means the load failed
    // and the following calls would run against an empty sample.
    try testing.expectEqual(@as(i32, 1), dg.AIL_set_sample_file(s, @ptrCast(wav.ptr), -1));
    try testing.expectEqual(@as(i32, 1), dg.AIL_set_named_sample_file(s, "wav", @ptrCast(wav.ptr), @intCast(wav.len), 0));
    // Null sample refuses a buffer load with the SDK's -1.
    try testing.expectEqual(@as(i32, -1), dg.AIL_load_sample_buffer(null, 0, sc(), 0));
    flt.AIL_filter_sample_attribute(s, "Cutoff", sc());
    flt.AIL_set_filter_sample_preference(s, "Cutoff", sc());

    // Filter-level (real filter handle).
    resetEnumerators();
    flt.AIL_filter_attribute(filt, "Cutoff", sc());
    flt.AIL_set_filter_attribute(filt, "Cutoff", sc());
    flt.AIL_set_filter_preference(filt, "Cutoff", sc());
    // Enumeration contract (filter_attr_names = Cutoff, Order): each step
    // returns 1 with the next name; the terminal call returns 0, clears the
    // cursor, and blanks the name. Asserting the returns catches an always-1
    // walk (an infinite loop for a following caller).
    try testing.expectEqual(@as(i32, 1), flt.AIL_enumerate_filter_attributes(filt, &next, &namep));
    try testing.expectEqualStrings("Cutoff", std.mem.span(namep));
    try testing.expectEqual(@as(i32, 1), flt.AIL_enumerate_filter_attributes(filt, &next, &namep));
    try testing.expectEqualStrings("Order", std.mem.span(namep));
    try testing.expectEqual(@as(i32, 0), flt.AIL_enumerate_filter_attributes(filt, &next, &namep));
    try testing.expectEqual(@as(?*anyopaque, null), next);
    try testing.expectEqualStrings("", std.mem.span(namep));
    // Sample-attribute enumeration shares the same table and terminal rule:
    // full walk (2 names), then exhaustion with cleared cursor/name.
    try testing.expectEqual(@as(i32, 1), flt.AIL_enumerate_filter_sample_attributes(filt, &next, &namep));
    try testing.expectEqualStrings("Cutoff", std.mem.span(namep));
    try testing.expectEqual(@as(i32, 1), flt.AIL_enumerate_filter_sample_attributes(filt, &next, &namep));
    try testing.expectEqualStrings("Order", std.mem.span(namep));
    try testing.expectEqual(@as(i32, 0), flt.AIL_enumerate_filter_sample_attributes(filt, &next, &namep));
    try testing.expectEqual(@as(?*anyopaque, null), next);
    try testing.expectEqualStrings("", std.mem.span(namep));
    flt.AIL_set_sample_filter(s, filt, 0);
    flt.AIL_close_filter(filt);
    // Filter enumeration yields the startup provider exactly once, then
    // exhausts with a cleared cursor (resetEnumerators ran startup above, so
    // the first call reports it, the second 0).
    next = null;
    try testing.expectEqual(@as(i32, 1), flt.AIL_enumerate_filters(&next, &prov, &namep));
    try testing.expectEqual(openmiles.startupProvider(), prov);
    try testing.expectEqualStrings(std.mem.span(openmiles.builtin_filter_name), std.mem.span(namep));
    try testing.expectEqual(@as(i32, 0), flt.AIL_enumerate_filters(&next, &prov, &namep));
    try testing.expectEqual(@as(?*anyopaque, null), next);

    // Allocators / misc. A null allocation would mean the exported allocator
    // handed back no freeable storage for a plain 16-byte request.
    const m = mem.AIL_mem_alloc_lock(16) orelse return error.NoMemAlloc;
    mem.AIL_mem_free_lock(m);
    // Null installs revert to the default (modelled as null) and report the
    // previously installed null; a setter that stored the scratch pointer
    // instead would surface it on the next install.
    try testing.expectEqual(@as(?*anyopaque, null), mem.AIL_mem_use_malloc(null));
    try testing.expectEqual(@as(?*anyopaque, null), mem.AIL_mem_use_free(null));
    mem.AIL_set_mem_callbacks(null, null);
    // Dropping this handle leaks a driver-owned Sample per run; assert the
    // allocation and hand it back.
    const fs = dg.AIL_allocate_file_sample(drv, @ptrCast(wav.ptr), 0) orelse return error.NoFileSample;
    try testing.expect(fs.is_initialized);
    fs.deinit();

    // WAV info / encoders.
    var info: openmiles.AILSOUNDINFO = undefined;
    // buildWavFromPcm wrote the image above, so every header field is known:
    // an unparsed header reads as zeroes and would pass a bare "did not
    // crash" check.
    try testing.expectEqual(@as(i32, 1), dg.AIL_WAV_info(@ptrCast(wav.ptr), &info));
    try testing.expectEqual(@as(u32, 8000), info.rate);
    try testing.expectEqual(@as(i32, 16), info.bits);
    try testing.expectEqual(@as(i32, 1), info.channels);
    try testing.expectEqual(@as(u32, pcm.len), info.data_len);
    info = .{ .format = 1, .data_ptr = @ptrCast(&pcm), .data_len = pcm.len, .rate = 8000, .bits = 16, .channels = 1, .samples = 32, .block_size = 0, .initial_ptr = null };
    // This PCM is a valid compress source (format 1, 16-bit mono, 32 frames),
    // so success is required: `if (call != 0) free` passed either answer,
    // including an always-fail encoder. The output size is exact, not just
    // non-empty: 32 mono frames fit in one 256-byte block at 8000 Hz (base
    // alignment, no rate scaling), behind the 60-byte ADPCM WAV header; a
    // wrong block size or header length changes it.
    var outp: *anyopaque = undefined;
    u32o = 0;
    try testing.expectEqual(@as(i32, 1), dg.AIL_compress_ADPCM(&info, &outp, &u32o));
    defer mem.AIL_mem_free_lock(outp);
    try testing.expectEqual(@as(u32, 316), u32o); // 60-byte header + one 256-byte block
    try testing.expectEqualStrings("RIFF", @as([*]const u8, @ptrCast(outp))[0..4]);
    // Decompress refuses this PCM source (not IMA ADPCM): 0 with outputs
    // untouched, never a bogus success handing back stale storage.
    var dec_out: *anyopaque = @ptrFromInt(1);
    var dec_size: u32 = 0xDEAD_BEEF;
    try testing.expectEqual(@as(i32, 0), dg.AIL_decompress_ADPCM(&info, &dec_out, &dec_size));
    try testing.expectEqual(@as(*anyopaque, @ptrFromInt(1)), dec_out);
    try testing.expectEqual(@as(u32, 0xDEAD_BEEF), dec_size);

    // Wave synth: creation on a live driver must succeed (only allocation
    // failure refuses), and create+destroy must balance the live MIDI-driver
    // count. Tolerating null would silently drop both exports.
    {
        const before_synth = openmiles.liveMidiDriverCount();
        const synth = md.AIL_create_wave_synthesizer(drv, null, null, 0) orelse return error.NoSynth;
        try testing.expectEqual(before_synth + 1, openmiles.liveMidiDriverCount());
        md.AIL_destroy_wave_synthesizer(synth);
        try testing.expectEqual(before_synth, openmiles.liveMidiDriverCount());
        try testing.expectEqual(@as(?*openmiles.MidiDriver, null), md.AIL_create_wave_synthesizer(null, null, null, 0));
    }

    try testing.expectEqual(@as(?*anyopaque, null), dg.AIL_set_sample_processor(s, 1, null));
    try testing.expectEqual(@as(?*anyopaque, null), dg.AIL_set_sample_processor(null, 1, null));
}

test "coverage: 3d.zig exports" {
    resetEnumerators();
    const drv = try openmiles.DigitalDriver.init(alloc, 44100, 16, 2);
    defer drv.deinit();
    const dp: *anyopaque = @ptrCast(drv); // our 3D provider handle IS the driver
    // A real WAV image for the size-less set_3D_sample_file, which reads up
    // to the streaming sentinel, so a tiny scratch would overread.
    const pcm3: [64]u8 align(2) = @splat(0);
    const wav3 = try openmiles.buildWavFromPcm(alloc, &pcm3, 1, 8000, 16);
    defer alloc.free(wav3);

    // Enumeration yields the startup provider first when startup() has run
    // (the full suite leaves it up; a filtered run of this test alone does
    // not) and either way exhausts with 0 and a cleared cursor and handle,
    // catching an always-1 walk.
    next = null;
    const enum1 = td.AIL_enumerate_3D_providers(&next, &prov, &namep);
    if (openmiles.startupProvider() != null) {
        try testing.expectEqual(@as(i32, 1), enum1);
        try testing.expectEqual(openmiles.startupProvider(), prov);
        try testing.expectStringEndsWith(std.mem.span(namep), "3D");
    } else {
        try testing.expectEqual(@as(i32, 0), enum1);
        try testing.expectEqual(@as(?*openmiles.Provider, null), prov);
    }
    try testing.expectEqual(@as(i32, 0), td.AIL_enumerate_3D_providers(&next, &prov, &namep));
    try testing.expectEqual(@as(?*anyopaque, null), next);
    // open reports M3D_NOERR (0) for any handle, including null.
    try testing.expectEqual(@as(i32, 0), td.AIL_open_3D_provider(dp));
    try testing.expectEqual(@as(i32, 0), td.AIL_open_3D_provider(null));
    td.AIL_close_3D_provider(dp);
    const lis = td.AIL_open_3D_listener(dp);
    // The listener handle IS the provider handle in this engine.
    try testing.expectEqual(@as(?*anyopaque, dp), lis);
    if (lis) |l| td.AIL_close_3D_listener(l);
    const obj = td.AIL_open_3D_object(dp) orelse return error.NoObj;
    td.AIL_close_3D_object(obj);

    // Provider/listener (driver-backed).
    td.AIL_set_listener_3D_position(drv, 0, 0, 0);
    td.AIL_set_listener_3D_velocity(drv, 0, 0, 0, 1);
    td.AIL_set_listener_3D_orientation(drv, 0, 0, 1, 0, 1, 0);
    td.AIL_set_3D_distance_factor(drv, 0.5);
    try testing.expectEqual(@as(f32, 0.5), td.AIL_3D_distance_factor(drv));
    td.AIL_set_3D_doppler_factor(drv, 0.25);
    try testing.expectEqual(@as(f32, 0.25), td.AIL_3D_doppler_factor(drv));
    td.AIL_set_3D_rolloff_factor(drv, 2.0);
    try testing.expectEqual(@as(f32, 2.0), td.AIL_3D_rolloff_factor(drv));
    td.AIL_set_3D_room_type(drv, 3);
    try testing.expectEqual(@as(i32, 3), td.AIL_3D_room_type(drv));
    td.AIL_set_3D_speaker_type(drv, 2);
    try testing.expectEqual(@as(i32, 2), td.AIL_3D_speaker_type(drv));
    // A null driver reports 0.0 for the float factors (SDK mssds3d.cpp), not
    // the 1.0 default.
    try testing.expectEqual(@as(f32, 0.0), td.AIL_3D_distance_factor(null));
    try testing.expectEqual(@as(f32, 0.0), td.AIL_3D_doppler_factor(null));
    try testing.expectEqual(@as(f32, 0.0), td.AIL_3D_rolloff_factor(null));
    // No 3D sample is playing yet; s3 below is not started either.
    try testing.expectEqual(@as(u32, 0), td.AIL_active_3D_sample_count(drv));
    try testing.expectEqual(@as(u32, 0), td.AIL_active_3D_sample_count(null));
    td.AIL_3D_provider_attribute(dp, "x", sc());
    var max_samples: i32 = 1;
    td.AIL_3D_provider_attribute(dp, "Maximum supported samples", @ptrCast(&max_samples));
    try testing.expectEqual(@as(i32, 64), max_samples);
    // Single source: setting DIG_MIXER_CHANNELS moves the reported cap.
    {
        const pref_num: u32 = openmiles.digMixerChannelsSlot();
        _ = openmiles.setPreference(pref_num, 17);
        defer _ = openmiles.setPreference(pref_num, 64);
        var v2: i32 = -1;
        td.AIL_3D_provider_attribute(dp, "Maximum supported samples", @ptrCast(&v2));
        try testing.expectEqual(@as(i32, 17), v2);
    }
    var eax_env: i32 = 0;
    td.AIL_3D_provider_attribute(dp, "EAX environment selection", @ptrCast(&eax_env));
    try testing.expectEqual(@as(i32, -1), eax_env);
    // Preference setter: an unknown name is a no-op (rolloff stays 2.0 from
    // the setter above), and a known name delegates to the factor setter,
    // so the getter reads the new value back rather than the default.
    td.AIL_set_3D_provider_preference(dp, "x", sc());
    try testing.expectEqual(@as(f32, 2.0), td.AIL_3D_rolloff_factor(drv));
    var pref_factor: f32 = 3.0;
    td.AIL_set_3D_provider_preference(dp, "Rolloff factor", @ptrCast(&pref_factor));
    try testing.expectEqual(@as(f32, 3.0), td.AIL_3D_rolloff_factor(drv));
    // The enumeration must yield every name provider_attribute answers,
    // including the read-only pair above: a walk that sizes its UI from this
    // list otherwise never discovers them.
    next = null;
    var saw_max_samples = false;
    var saw_eax_env = false;
    while (td.AIL_enumerate_3D_provider_attributes(dp, &next, &namep) == 1) {
        const nm = std.mem.span(namep);
        if (std.mem.eql(u8, nm, "Maximum supported samples")) saw_max_samples = true;
        if (std.mem.eql(u8, nm, "EAX environment selection")) saw_eax_env = true;
    }
    try testing.expect(saw_max_samples);
    try testing.expect(saw_eax_env);
    try testing.expectEqual(@as(?*anyopaque, null), next);

    // Sample3D object (real handle `s3`).
    const s3 = td.AIL_allocate_3D_sample_handle(drv) orelse return error.No3D;
    defer td.AIL_release_3D_sample_handle(s3);
    // wav3 is a well-formed mono 16-bit 8000 Hz file with 64 PCM bytes: 0
    // means the load failed and every getter below would read an empty
    // sample. Length must be the PCM byte count and rate the file's.
    try testing.expectEqual(@as(i32, 1), td.AIL_set_3D_sample_file(s3, @ptrCast(wav3.ptr)));
    try testing.expectEqual(@as(u32, pcm3.len), td.AIL_3D_sample_length(s3));
    // Distinct, non-zero spatial values (zeros round-trip through a no-op
    // setter too). The velocity setter scales by its factor argument.
    td.AIL_set_3D_position(s3, 1, 2, 3);
    td.AIL_set_3D_velocity(s3, 0.5, 1, -1, 2);
    td.AIL_set_3D_orientation(s3, 0, 0, 1, 0, 1, 0);
    td.AIL_set_3D_sample_distances(s3, 100, 1);
    {
        var px: f32 = 0;
        var py: f32 = 0;
        var pz: f32 = 0;
        td.AIL_3D_position(s3, &px, &py, &pz);
        try testing.expectEqual(@as(f32, 1), px);
        try testing.expectEqual(@as(f32, 2), py);
        try testing.expectEqual(@as(f32, 3), pz);
        var vx: f32 = 0;
        var vy: f32 = 0;
        var vz: f32 = 0;
        td.AIL_3D_velocity(s3, &vx, &vy, &vz);
        try testing.expectEqual(@as(f32, 1), vx); // 0.5 * factor 2
        try testing.expectEqual(@as(f32, 2), vy); // 1 * factor 2
        try testing.expectEqual(@as(f32, -2), vz); // -1 * factor 2
        var dmax: f32 = 0;
        var dmin: f32 = 0;
        td.AIL_3D_sample_distances(@ptrCast(@alignCast(s3)), &dmax, &dmin);
        try testing.expectEqual(@as(f32, 100), dmax);
        try testing.expectEqual(@as(f32, 1), dmin);
    }
    // The vector form has no factor: values land verbatim.
    td.AIL_set_3D_velocity_vector(s3, 4, 5, 6);
    {
        var vx: f32 = 0;
        var vy: f32 = 0;
        var vz: f32 = 0;
        td.AIL_3D_velocity(s3, &vx, &vy, &vz);
        try testing.expectEqual(@as(f32, 4), vx);
        try testing.expectEqual(@as(f32, 5), vy);
        try testing.expectEqual(@as(f32, 6), vz);
    }
    td.AIL_start_3D_sample(s3);
    td.AIL_stop_3D_sample(s3);
    td.AIL_resume_3D_sample(s3);
    td.AIL_end_3D_sample(s3);
    // After end: status is SMP_DONE (2), the same convention as the 2D sample.
    try testing.expectEqual(@as(u32, 2), td.AIL_3D_sample_status(s3));
    td.AIL_set_3D_sample_volume(s3, 64);
    try testing.expectEqual(@as(i32, 64), td.AIL_3D_sample_volume(s3));
    td.AIL_set_3D_sample_loop_count(s3, 1);
    try testing.expectEqual(@as(i32, 1), td.AIL_3D_sample_loop_count(s3));
    td.AIL_set_3D_sample_playback_rate(s3, 22050);
    try testing.expectEqual(@as(i32, 22050), td.AIL_3D_sample_playback_rate(s3));
    td.AIL_set_3D_sample_offset(s3, 0);
    try testing.expectEqual(@as(u32, 0), td.AIL_3D_sample_offset(s3));
    td.AIL_set_3D_sample_ms_position(s3, 0);
    // Distinct out-params: 32 frames at 8000 Hz = 4 ms total, 0 after seek to
    // 0; playback rate 22050 set above rescales to ~1.45 ms. The same-pointer
    // call hid a total/current swap. Null handle writes neither.
    var s3_total: i32 = -777;
    var s3_current: i32 = -777;
    td.AIL_3D_sample_ms_position(s3, &s3_total, &s3_current);
    try testing.expectEqual(@as(i32, 1), s3_total);
    try testing.expectEqual(@as(i32, 0), s3_current);
    s3_total = -777;
    s3_current = -777;
    td.AIL_3D_sample_ms_position(null, &s3_total, &s3_current);
    try testing.expectEqual(@as(i32, -777), s3_total);
    try testing.expectEqual(@as(i32, -777), s3_current);
    // Null-handle sentinels for the whole 3D getter family.
    try testing.expectEqual(@as(u32, 0), td.AIL_3D_sample_status(null));
    try testing.expectEqual(@as(i32, 0), td.AIL_3D_sample_volume(null));
    try testing.expectEqual(@as(i32, 0), td.AIL_3D_sample_loop_count(null));
    try testing.expectEqual(@as(i32, 0), td.AIL_3D_sample_playback_rate(null));
    try testing.expectEqual(@as(u32, 0), td.AIL_3D_sample_offset(null));
    try testing.expectEqual(@as(u32, 0), td.AIL_3D_sample_length(null));
    try testing.expectEqual(@as(?*anyopaque, null), td.AIL_register_3D_EOS_callback(s3, null));
    try testing.expectEqual(@as(?*anyopaque, null), td.AIL_register_3D_EOS_callback(null, null));
    td.AIL_set_3D_user_data(s3, 0, 0xABCD);
    try testing.expectEqual(@as(u32, 0xABCD), td.AIL_3D_user_data(s3, 0));
    try testing.expectEqual(@as(u32, 0), td.AIL_3D_user_data(null, 0));
    td.AIL_set_3D_sample_loop_block(s3, 0, -1);
    td.AIL_set_3D_sample_cone(s3, 0, 360, 64);
    // The cone is stored in radians and returned in degrees, so the round
    // trip exercises both conversions. Distinct angles catch a getter that
    // swaps them; the volume out-param is 0..127 while the field holds 0..1,
    // catching a missing rescale.
    td.AIL_set_3D_sample_cone(s3, 30, 90, 64);
    var cone_inner: f32 = 0;
    var cone_outer: f32 = 0;
    var cone_vol: i32 = 0;
    td.AIL_3D_sample_cone(s3, &cone_inner, &cone_outer, &cone_vol);
    try testing.expectApproxEqAbs(@as(f32, 30), cone_inner, 1e-3);
    try testing.expectApproxEqAbs(@as(f32, 90), cone_outer, 1e-3);
    try testing.expectEqual(@as(i32, 64), cone_vol);
    td.AIL_set_3D_sample_effects_level(s3, 0.5);
    try testing.expectEqual(@as(f32, 0.5), td.AIL_3D_sample_effects_level(s3));
    td.AIL_set_3D_sample_obstruction(s3, 0.25);
    try testing.expectEqual(@as(f32, 0.25), td.AIL_3D_sample_obstruction(s3));
    td.AIL_set_3D_sample_occlusion(s3, 0.75);
    try testing.expectEqual(@as(f32, 0.75), td.AIL_3D_sample_occlusion(s3));
    td.AIL_set_3D_sample_preference(s3, "x", sc());
    td.AIL_3D_sample_attribute(s3, "x", sc());
    // Attribute identity is textkey-folded, as every other name registry:
    // a differently cased spelling drives both the preference setter and
    // the attribute getter, where byte equality silently no-oped.
    {
        var obs: f32 = 0;
        var lvl: f32 = 0;
        var half: f32 = 0.5;
        td.AIL_set_3D_sample_preference(s3, "obstruction", @ptrCast(&half));
        td.AIL_3D_sample_attribute(s3, "OBSTRUCTION", @ptrCast(&obs));
        try testing.expectEqual(@as(f32, 0.5), obs);
        td.AIL_set_3D_sample_preference(s3, "Effects Level", @ptrCast(&half));
        td.AIL_3D_sample_attribute(s3, "effects level", @ptrCast(&lvl));
        try testing.expectEqual(@as(f32, 0.5), lvl);
        // Provider side: the read-only pair answers a folded spelling too.
        var ms: i32 = 0;
        td.AIL_3D_provider_attribute(dp, "maximum supported samples", @ptrCast(&ms));
        try testing.expectEqual(@as(i32, 64), ms);
    }
    td.AIL_auto_update_3D_position(s3, 1);
    td.AIL_update_3D_position(s3, 0.016);
    // Orientation was set to forward (0,0,1) / up (0,1,0) above and must read
    // back in that order; a swapped fx/ux write would read (0,1,0)/(0,0,1).
    var ofx: f32 = 0;
    var ofy: f32 = 0;
    var ofz: f32 = 0;
    var oux: f32 = 0;
    var ouy: f32 = 0;
    var ouz: f32 = 0;
    td.AIL_3D_orientation(s3, &ofx, &ofy, &ofz, &oux, &ouy, &ouz);
    try testing.expectEqual(@as(f32, 0), ofx);
    try testing.expectEqual(@as(f32, 0), ofy);
    try testing.expectEqual(@as(f32, 1), ofz);
    try testing.expectEqual(@as(f32, 0), oux);
    try testing.expectEqual(@as(f32, 1), ouy);
    try testing.expectEqual(@as(f32, 0), ouz);
    // The enumeration must yield the whole declared attribute surface in
    // order, then exhaust with a cleared cursor: a walk that sizes its UI
    // from this list never discovers a name the table dropped, and an
    // always-1 walk loops forever for a following caller. Checking only the
    // first step passes a one-name or non-terminating table.
    next = null;
    for (openmiles.sample_3d_attr_names) |want| {
        try testing.expectEqual(@as(i32, 1), td.AIL_enumerate_3D_sample_attributes(s3, &next, &namep));
        try testing.expectEqualStrings(std.mem.span(want), std.mem.span(namep));
    }
    try testing.expectEqual(@as(i32, 0), td.AIL_enumerate_3D_sample_attributes(s3, &next, &namep));
    try testing.expectEqual(@as(?*anyopaque, null), next);
    // A valid PCM AILSOUNDINFO loads (1); a zero-length one refuses (0)
    // without disturbing the loaded sample, catching a setter that always
    // returns 0 or always loads silence.
    var sinfo: openmiles.AILSOUNDINFO = .{ .format = 0, .data_ptr = sc(), .data_len = 16, .rate = 8000, .bits = 16, .channels = 1, .samples = 0, .block_size = 0, .initial_ptr = null };
    try testing.expectEqual(@as(i32, 1), td.AIL_set_3D_sample_info(s3, &sinfo));
    try testing.expectEqual(@as(u32, 16), td.AIL_3D_sample_length(s3));
    sinfo.data_len = 0;
    try testing.expectEqual(@as(i32, 0), td.AIL_set_3D_sample_info(s3, &sinfo));
    try testing.expectEqual(@as(i32, 0), td.AIL_set_3D_sample_info(null, &sinfo));
    try testing.expectEqual(@as(u32, 16), td.AIL_3D_sample_length(s3));
}

test "coverage: stream.zig exports" {
    const drv = try openmiles.DigitalDriver.init(alloc, 44100, 16, 2);
    defer drv.deinit();
    // Null filename + null stream_mem is refused, not a silent empty stream.
    try testing.expectEqual(@as(?*openmiles.Sample, null), st.AIL_open_stream(drv, null, 0));
    try testing.expectEqual(@as(?*openmiles.Sample, null), st.AIL_open_stream(null, null, 0));
    // A missing backing file must also refuse, not return an uninitialized
    // handle callers then start/pause/read position from.
    try testing.expectEqual(@as(?*openmiles.Sample, null), st.AIL_open_stream(drv, "/nonexistent_om_stream.wav", 0));
    const n: ?*openmiles.Sample = null;
    st.AIL_close_stream(n);
    st.AIL_start_stream(n);
    st.AIL_pause_stream(n, 1);
    st.AIL_set_stream_volume(n, 64);
    st.AIL_set_stream_loop_count(n, 1);
    // Null-handle getters have documented SDK sentinels (-1 status/loop/
    // position/service, 0 scalars, null callbacks/processors); asserting them
    // catches a guard that returns 0 for status or crashes on write.
    try testing.expectEqual(@as(?*anyopaque, null), st.AIL_register_stream_callback(n, null));
    st.AIL_auto_service_stream(n, 1);
    st.AIL_set_stream_playback_rate(n, 22050);
    st.AIL_set_stream_pan(n, 64);
    st.AIL_set_stream_ms_position(n, 0);
    try testing.expectEqual(@as(i32, -1), st.AIL_stream_status(n));
    try testing.expectEqual(@as(i32, 0), st.AIL_stream_playback_rate(n));
    try testing.expectEqual(@as(i32, 0), st.AIL_stream_volume(n));
    try testing.expectEqual(@as(i32, 0), st.AIL_stream_pan(n));
    try testing.expectEqual(@as(i32, -1), st.AIL_stream_loop_count(n));
    i32o = -777;
    st.AIL_stream_ms_position(n, &i32o, &i32o);
    try testing.expectEqual(@as(i32, -777), i32o);
    try testing.expectEqual(@as(i32, -1), st.AIL_stream_position(n));
    st.AIL_set_stream_position(n, 0);
    try testing.expectEqual(@as(u32, 0), st.AIL_stream_user_data(n, 0));
    st.AIL_set_stream_user_data(n, 0, 0);
    f32o = 2.5;
    st.AIL_stream_reverb(n, &f32o, &f32o, &f32o);
    try testing.expectEqual(@as(f32, 2.5), f32o);
    st.AIL_set_stream_reverb(n, 1, 0.5, 0.1);
    i32o = -777;
    st.AIL_stream_info(n, &i32o, &i32o, &i32o, &i32o);
    try testing.expectEqual(@as(i32, -777), i32o);
    st.AIL_set_stream_loop_block(n, 0, -1);
    try testing.expectEqual(@as(i32, -1), st.AIL_service_stream(n, 1));
    try testing.expectEqual(@as(?*anyopaque, null), st.AIL_register_EOF_callback(n, null));
    try testing.expectEqual(@as(?*anyopaque, null), st.AIL_set_stream_processor(n, 0, null));
    st.AIL_filter_stream_attribute(n, "Cutoff", sc());
    st.AIL_set_filter_stream_preference(n, "Cutoff", sc());
    // Positive path: a real handle's setters must read back through the
    // getters (volume/pan/loop/user-data/reverb are stored fields), catching
    // a setter wired to the wrong field or a no-op.
    const real = try openmiles.Sample.init(drv);
    defer real.deinit();
    st.AIL_set_stream_volume(real, 64);
    try testing.expectEqual(@as(i32, 64), st.AIL_stream_volume(real));
    st.AIL_set_stream_pan(real, 32);
    try testing.expectEqual(@as(i32, 32), st.AIL_stream_pan(real));
    st.AIL_set_stream_user_data(real, 0, 0xABCD);
    try testing.expectEqual(@as(u32, 0xABCD), st.AIL_stream_user_data(real, 0));
    st.AIL_set_stream_reverb(real, 0.5, 0.25, 0.125);
    var rev_lvl: f32 = 0;
    var rev_reflect: f32 = 0;
    var rev_decay: f32 = 0;
    st.AIL_stream_reverb(real, &rev_lvl, &rev_reflect, &rev_decay);
    try testing.expectApproxEqAbs(@as(f32, 0.5), rev_lvl, 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.25), rev_reflect, 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.125), rev_decay, 1e-6);
    // Register handlers return the previous word: first register of a dummy
    // pointer returns null, re-registering returns it, clearing returns it.
    const cb_ptr: *anyopaque = sc();
    try testing.expectEqual(@as(?*anyopaque, null), st.AIL_register_stream_callback(real, cb_ptr));
    try testing.expectEqual(cb_ptr, st.AIL_register_stream_callback(real, null));
    try testing.expectEqual(@as(?*anyopaque, null), st.AIL_register_EOF_callback(real, cb_ptr));
    try testing.expectEqual(cb_ptr, st.AIL_register_EOF_callback(real, null));
}

test "coverage: quick.zig exports" {
    const n: ?*openmiles.Sample = null;
    // Each is a null handle, so each must return its SDK-promised value
    // instead of writing through the handle; a dropped guard reads through
    // null and crashes the test binary. The return values are checked.
    try testing.expectEqual(@as(?*openmiles.Sample, null), qk.AIL_quick_copy(n));
    qk.AIL_quick_unload(n);
    try testing.expectEqual(@as(i32, 0), qk.AIL_quick_play(n, 1));
    qk.AIL_quick_stop(n);
    try testing.expectEqual(@as(i32, 0), qk.AIL_quick_status(n));
    qk.AIL_quick_set_volume(n, 64, 127);
    qk.AIL_quick_set_speed(n, 22050);
    try testing.expectEqual(@as(i32, 0), qk.AIL_quick_ms_length(n));
    try testing.expectEqual(@as(i32, 0), qk.AIL_quick_ms_position(n));
    qk.AIL_quick_set_ms_position(n, 0);
    qk.AIL_quick_halt(n);
    qk.AIL_quick_set_reverb(n, 1, 0.5, 0.1);
    try testing.expectEqual(@as(i32, 0), qk.AIL_quick_type(n));
    var qs: ?*openmiles.Sample = null;
    var qd: ?*openmiles.DigitalDriver = null;
    var qm: ?*openmiles.MidiDriver = null;
    qk.AIL_quick_handles(&qs, &qd, &qm);
    // The quick-sample out-param is always nulled; the two driver out-params
    // report whatever is currently open, which this test does not set up.
    try testing.expectEqual(@as(?*openmiles.Sample, null), qs);
    // All-null out-params are a no-op rather than a write through null.
    qk.AIL_quick_handles(null, null, null);
    // load_mem with a too-short/garbage buffer (no driver open) -> null; the
    // same buffer with a stated length is rejected on content, not accepted
    // as silence.
    try testing.expectEqual(@as(?*openmiles.Sample, null), qk.AIL_quick_load_mem(sc(), 0));
    try testing.expectEqual(@as(?*openmiles.Sample, null), qk.AIL_quick_load_mem(sc(), 16));
}

test "coverage: redbook.zig exports" {
    // Redbook.init fails only on allocation failure, so null means a broken
    // allocator; a bare `return` would report green with every redbook export
    // below untested.
    const h = rb.AIL_redbook_open(0) orelse return error.NoRedbook;
    defer rb.AIL_redbook_close(h);
    // State machine, asserted at each transition (REDBOOK_* codes from
    // mss.h: STOPPED=0, PLAYING=1, PAUSED=2), catching a pause that never
    // pauses and a resume that never resumes.
    try testing.expectEqual(@as(u32, 0), rb.AIL_redbook_status(h));
    try testing.expectEqual(@as(u32, 1), rb.AIL_redbook_play(h, 1, 2));
    try testing.expectEqual(@as(u32, 1), rb.AIL_redbook_status(h));
    try testing.expectEqual(@as(u32, 1), rb.AIL_redbook_pause(h));
    try testing.expectEqual(@as(u32, 2), rb.AIL_redbook_status(h));
    // A second pause is a no-op transition and must report 0.
    try testing.expectEqual(@as(u32, 0), rb.AIL_redbook_pause(h));
    try testing.expectEqual(@as(u32, 1), rb.AIL_redbook_resume(h));
    try testing.expectEqual(@as(u32, 1), rb.AIL_redbook_status(h));
    // Resume while playing is likewise a no-op reporting 0.
    try testing.expectEqual(@as(u32, 0), rb.AIL_redbook_resume(h));
    try testing.expectEqual(@as(u32, 1), rb.AIL_redbook_stop(h));
    try testing.expectEqual(@as(u32, 0), rb.AIL_redbook_status(h));
    try testing.expectEqual(@as(u32, 0), rb.AIL_redbook_tracks(h)); // no disc
    rb.AIL_redbook_eject(h);
    try testing.expectEqual(@as(u32, 0), rb.AIL_redbook_status(h));
    rb.AIL_redbook_retract(h);
    try testing.expectEqualStrings("", std.mem.span(rb.AIL_redbook_id(h)));
    // Position counts from the play offset (1 ms here, plus any elapsed ms
    // between calls, so a range, not an exact value).
    try testing.expectEqual(@as(u32, 1), rb.AIL_redbook_play(h, 1, 2));
    const pos = rb.AIL_redbook_position(h);
    try testing.expect(pos >= 1 and pos <= 2);
    try testing.expectEqual(@as(u32, 0), rb.AIL_redbook_track(h)); // no disc: always 0
    // Null-handle transitions report 0 rather than dereferencing.
    try testing.expectEqual(@as(u32, 0), rb.AIL_redbook_play(null, 1, 2));
    try testing.expectEqual(@as(u32, 0), rb.AIL_redbook_stop(null));
    try testing.expectEqual(@as(u32, 0), rb.AIL_redbook_pause(null));
    try testing.expectEqual(@as(u32, 0), rb.AIL_redbook_resume(null));
    try testing.expectEqual(@as(u32, 0), rb.AIL_redbook_position(null));
    try testing.expectEqual(@as(u32, 0), rb.AIL_redbook_track(null));
    try testing.expectEqual(@as(i32, 0), rb.AIL_redbook_volume(null));
    // Track info has no drive to read, so both out-params must be zeroed,
    // not left holding the caller's values.
    u32o = 0xDEAD_BEEF;
    rb.AIL_redbook_track_info(h, 1, &u32o, &u32o);
    try testing.expectEqual(@as(u32, 0), u32o);
    // set_volume reports 1 on success, and the getter reads the clamped value
    // back: 64 stays 64, an out-of-range 200 clamps to the top of the range.
    try testing.expectEqual(@as(i32, 1), rb.AIL_redbook_set_volume(h, 64));
    try testing.expectEqual(@as(i32, 64), rb.AIL_redbook_volume(h));
    try testing.expectEqual(@as(i32, 1), rb.AIL_redbook_set_volume(h, 200));
    try testing.expectEqual(@as(i32, 127), rb.AIL_redbook_volume(h));
    // A fresh emulated drive has no disc: no tracks, stopped, position 0.
    // Fail loud as for `h` above: a conditional block would report green
    // with the fresh-state and null-sentinel checks never run.
    const h2 = rb.AIL_redbook_open(0) orelse return error.NoRedbook;
    defer rb.AIL_redbook_close(h2);
    try testing.expectEqual(@as(u32, 0), rb.AIL_redbook_status(h2));
    try testing.expectEqual(@as(u32, 0), rb.AIL_redbook_tracks(h2));
    try testing.expectEqual(@as(u32, 0), rb.AIL_redbook_position(h2));
    // The null-handle path reports the error status and zero counts instead
    // of dereferencing the missing drive.
    try testing.expectEqual(openmiles.redbook_status_error, rb.AIL_redbook_status(null));
    try testing.expectEqual(@as(u32, 0), rb.AIL_redbook_tracks(null));
    try testing.expectEqual(@as(i32, 0), rb.AIL_redbook_set_volume(null, 64));
}

test "coverage: timer.zig exports" {
    const t = tm.AIL_register_timer(dummyTimerCb) orelse return error.NoTimer;
    const tt: *openmiles.Timer = @ptrCast(@alignCast(t));
    // Period conversions pinned exactly: frequency 60 Hz -> 16666.67 us
    // rounded to 16667 us, period verbatim, PIT divisor 1 -> 0.838 us
    // rounded to 1 us (the engine floor). Catches a swapped conversion (e.g.
    // freq treated as period).
    tm.AIL_set_timer_frequency(tt, 60);
    try testing.expectEqual(@as(u32, 16667), tt.getPeriodUs());
    tm.AIL_set_timer_frequency(tt, 0);
    try testing.expectEqual(@as(u32, 16667), tt.getPeriodUs());
    tm.AIL_set_timer_period(tt, 16000);
    try testing.expectEqual(@as(u32, 16000), tt.getPeriodUs());
    tm.AIL_set_timer_period(tt, 0);
    try testing.expectEqual(@as(u32, openmiles.Timer.min_period_us), tt.getPeriodUs());
    tm.AIL_set_timer_divisor(tt, 1);
    try testing.expectEqual(@as(u32, openmiles.Timer.min_period_us), tt.getPeriodUs());
    tm.AIL_set_timer_divisor(tt, 1193180);
    try testing.expectEqual(@as(u32, 1_000_000), tt.getPeriodUs());
    tm.AIL_set_timer_divisor(tt, 0);
    try testing.expectEqual(@as(u32, @intCast(65536 * 1_000_000 / 1_193_180)), tt.getPeriodUs());
    // Null-handle paths: AIL_set_timer_user has a documented 0 sentinel and
    // must not store through null; the void setters must be no-ops.
    try testing.expectEqual(@as(u32, 0), tm.AIL_set_timer_user(null, 42));
    tm.AIL_set_timer_frequency(null, 60);
    tm.AIL_set_timer_period(null, 16000);
    tm.AIL_set_timer_user_data(null, 1);
    tm.AIL_set_timer_divisor(null, 1);
    tm.AIL_start_timer(null);
    tm.AIL_stop_timer(null);
    tm.AIL_release_timer_handle(null);
    // AIL_set_timer_user returns the previous word (SDK); AIL_set_timer_user_data
    // stores the same word the getter reads back.
    try testing.expectEqual(@as(u32, 0), tm.AIL_set_timer_user(tt, 77));
    try testing.expectEqual(@as(u32, 77), tt.getUserData());
    tm.AIL_set_timer_user_data(tt, 99);
    try testing.expectEqual(@as(u32, 99), tt.getUserData());
    try testing.expectEqual(@as(u32, 99), tm.AIL_set_timer_user(tt, 5));
    // Start/stop state is observable on the handle; highest_delay is the
    // documented constant 10.
    tm.AIL_start_timer(tt);
    try testing.expect(tt.is_running);
    tm.AIL_stop_timer(tt);
    try testing.expect(!tt.is_running);
    try testing.expectEqual(@as(u32, 10), tm.AIL_get_timer_highest_delay());
    tm.AIL_release_timer_handle(tt); // frees tt
    // A second timer exercises the *_all_timers paths (which free it).
    _ = tm.AIL_register_timer(dummyTimerCb) orelse return error.NoTimer;
    tm.AIL_start_all_timers();
    tm.AIL_stop_all_timers();
    tm.AIL_release_all_timers();
    // Null-handle release-all / start-all with nothing registered is a no-op.
    tm.AIL_start_all_timers();
    tm.AIL_stop_all_timers();
    tm.AIL_release_all_timers();
}

test "coverage: file/input.zig exports" {
    // A missing file is the negative path each must answer without inventing
    // a result: size 0, read null, write into a nonexistent directory -> 0
    // with a named file error. The returns are asserted to verify the guards.
    // Empty file-error buffer reads "No error" until a failure names one.
    try testing.expectEqualStrings("No error", std.mem.span(fl.AIL_file_error()));
    try testing.expectEqual(@as(u32, 0), fl.AIL_file_size("/nonexistent_om_test"));
    // A directory sizes as no file at all: 0 with a named file error, never
    // the directory's own length, which a caller would size a read buffer
    // from and then fail to fill. The whole-file read refuses it too,
    // instead of returning a buffer sized from that length.
    try testing.expectEqual(@as(u32, 0), fl.AIL_file_size(".zig-cache"));
    try testing.expect(!std.mem.eql(u8, "No error", std.mem.span(fl.AIL_file_error())));
    try testing.expect(fl.AIL_file_read(".zig-cache", null) == null);
    try testing.expect(fl.AIL_file_type(sc(), 16) == 0); // all-zero scratch: unknown
    try testing.expect(fl.AIL_file_read("/nonexistent_om_test", null) == null);
    // Bytes this test owns, not the shared scratch, so the read-back compares
    // against a pattern no other test can overwrite. A var because
    // AIL_file_write takes mss.h's `void FAR *`, and a @ptrCast from a const
    // pointer to it does not compile.
    var payload = [_]u8{ 0xDE, 0xAD, 0xBE, 0xEF };
    // Per-test tmp dir, not a fixed cwd name: parallel filtered runs in one
    // tree would share the name, and a killed run leaks it into the checkout.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [256]u8 = undefined;
    const cov_path = try std.fmt.bufPrintSentinel(&path_buf, ".zig-cache{c}tmp{c}{s}{c}om_cov_test.bin", .{ std.fs.path.sep, std.fs.path.sep, &tmp.sub_path, std.fs.path.sep }, 0);
    try testing.expectEqual(@as(i32, 1), fl.AIL_file_write(cov_path, &payload, payload.len));
    try testing.expectEqual(@as(u32, payload.len), fl.AIL_file_size(cov_path));
    // Read-back: the file just written must return its own bytes. Without the
    // comparison a short, empty, or stale read would pass, and
    // AIL_file_type/ailFileRead consumers would parse whatever came back.
    const read_back = fl.AIL_file_read(cov_path, null) orelse return error.NoReadBack;
    defer mem.AIL_mem_free_lock(read_back);
    try testing.expectEqualSlices(u8, &payload, @as([*]const u8, @ptrCast(read_back))[0..payload.len]);
    // A write into a nonexistent directory must leave a message: a bare 0
    // with "No error" cannot tell a missing directory from a full disk.
    try testing.expectEqual(@as(i32, 0), fl.AIL_file_write("om_cov_missing_dir/x.bin", &payload, payload.len));
    try testing.expect(!std.mem.eql(u8, "No error", std.mem.span(fl.AIL_file_error())));
    fl.AIL_set_file_callbacks(null, null, null, null);
    fl.AIL_set_file_async_callbacks(null, null, null, null, null);

    // input: opening needs a real capture device, which a headless CI host
    // may lack. The null-handle sentinels below are asserted unconditionally;
    // when no device exists, AIL_open_input must fail cleanly (null), never
    // hand back a half-open handle. When it succeeds, state 0 starts disabled
    // and a fresh capture has buffered nothing.
    if (inp.AIL_open_input(sc())) |ip| {
        const ipt: *openmiles.Input = @ptrCast(@alignCast(ip));
        try testing.expectEqual(@as(i32, 0), inp.AIL_set_input_state(ipt, 0));
        // A fresh capture has buffered nothing: frames reported must be
        // 0, not a garbage count. The discarded return passed any count,
        // including a snapshot swap that resurfaced stale bytes.
        try testing.expectEqual(@as(u32, 0), inp.AIL_input_info(ipt));
        inp.AIL_close_input(ipt);
    } else {
        // No device on this host: the failure must be visible through the
        // shared last-error buffer, not a silent null a caller mistakes for
        // a usable capture.
        try testing.expect(!std.mem.eql(u8, "No error", std.mem.span(openmiles.lastErrorSnapshot())));
    }
    try testing.expectEqual(@as(i32, 0), inp.AIL_set_input_state(null, 1));
    try testing.expectEqual(@as(u32, 0), inp.AIL_input_info(null));
    inp.AIL_close_input(null);
}

test "coverage: midi.zig exports" {
    const mdi = md.AIL_open_midi_driver(0) orelse return error.NoMidiDriver;
    defer md.AIL_close_midi_driver(mdi);
    // XMIDI open is the same open under the legacy name: it returns the
    // driver already open, not a second one. Closing it closes `mdi` too
    // (both alias one driver), leaving the subject below freed; reopen after
    // the close-check and use the fresh handle.
    const mx = md.AIL_open_XMIDI_driver(0);
    try testing.expect(mx != null);
    if (mx) |x| md.AIL_close_XMIDI_driver(x);
    const mdi2 = md.AIL_open_midi_driver(0) orelse return error.NoMidiDriver;
    defer md.AIL_close_midi_driver(mdi2);
    const mp: *anyopaque = @ptrCast(mdi2);
    const seq = md.AIL_allocate_sequence_handle(mdi2) orelse return error.NoSequence;
    defer md.AIL_release_sequence_handle(seq);

    // A loadable SMF: format 0, one track, 96 ticks per quarter, holding a
    // tempo, a note-on/note-off pair and the end-of-track marker. tml_load
    // reports an end-of-track-only track (zero messages) as a load failure,
    // so real events are needed for init_sequence to succeed. The size-less
    // ABI also needs a real declared length: 14 + 8 + 16 bytes.
    const smf = [_]u8{
        'M', 'T', 'h', 'd', 0, 0, 0, 6, // MThd, 6-byte header
        0, 0, 0, 1, 0, 0x60, // format 0, 1 track, division 96
        'M', 'T', 'r', 'k', 0, 0, 0, 16, // MTrk, 16 bytes of events
        0, 0xFF, 0x51, 0x03, 0x07, 0xA1, 0x20, // tempo 500000 us/quarter
        0, 0x90, 0x3C, 0x64, // note on, channel 0, C4
        0x60, 0x80, 0x3C, 0x40, // +96 ticks, note off C4
        0, 0xFF, 0x2F, 0, // end of track
    };
    // The SMF above is loadable, so init must succeed: a 0 (unrecognized
    // image or load failure) would leave every sequence call below running
    // against an empty sequence and still passing.
    try testing.expectEqual(@as(i32, 1), md.AIL_init_sequence(seq, @ptrCast(@constCast(&smf)), 0));

    md.AIL_start_sequence(seq);
    md.AIL_pause_sequence(seq);
    md.AIL_resume_sequence(seq);
    md.AIL_stop_sequence(seq);
    md.AIL_end_sequence(seq);
    // stop() then end() (both mark stopped): SEQ_STOPPED (8), not SEQ_DONE (2),
    // which a loaded-never-played sequence reports instead.
    try testing.expectEqual(@as(u32, 8), md.AIL_sequence_status(seq));
    try testing.expectEqual(@as(u32, 0), md.AIL_sequence_status(null));
    md.AIL_set_sequence_volume(seq, 100, 0);
    try testing.expectEqual(@as(i32, 100), md.AIL_sequence_volume(seq));
    try testing.expectEqual(@as(i32, 0), md.AIL_sequence_volume(null));
    md.AIL_set_sequence_loop_count(seq, 3);
    try testing.expectEqual(@as(i32, 3), md.AIL_sequence_loop_count(seq));
    try testing.expectEqual(@as(i32, 0), md.AIL_sequence_loop_count(null));
    // ms_position out-params: total is the SMF duration at 120 bpm (96 ticks
    // = one quarter = 500 ms); current is 0 before any start. Same out-param
    // twice must land on the total branch last (callers pass &same).
    i32o = -777;
    md.AIL_sequence_ms_position(seq, &i32o, null);
    try testing.expectEqual(@as(i32, 500), i32o);
    i32o = -777;
    md.AIL_sequence_ms_position(seq, null, &i32o);
    try testing.expectEqual(@as(i32, 0), i32o);
    md.AIL_sequence_ms_position(seq, null, null);
    md.AIL_set_sequence_ms_position(seq, 0);
    i32o = -777;
    md.AIL_sequence_ms_position(null, &i32o, &i32o);
    try testing.expectEqual(@as(i32, -777), i32o); // null seq writes neither out-param
    // The SMF's tempo event is 500000 us/quarter = 120 bpm (read back before
    // the explicit override below).
    try testing.expectEqual(@as(i32, 120), md.AIL_sequence_tempo(seq));
    try testing.expectEqual(@as(i32, 0), md.AIL_sequence_tempo(null));
    md.AIL_set_sequence_tempo(seq, 90, 0);
    try testing.expectEqual(@as(i32, 90), md.AIL_sequence_tempo(seq));
    // The count tracks *playing* sequences process-wide (main_test pins the
    // exact rise/fall around start/release); ours was stopped+ended above and
    // contributes 0, so only a sibling test's still-playing sequence could
    // make it non-zero. The driver argument is ignored: a real handle and a
    // garbage pointer must agree with each other and with that process-wide
    // count, catching a per-driver count or a garbage dereference.
    try testing.expectEqual(md.AIL_active_sequence_count(mp), md.AIL_active_sequence_count(sc()));
    try testing.expectEqual(openmiles.getActiveSequenceCount(), md.AIL_active_sequence_count(mp));
    // Position counters advance with the earlier start/play calls in this
    // test and AIL_end_sequence does not rewind them, so pin only that a
    // null out-param leaves the other written and the pair stays in range.
    i32o = -777;
    md.AIL_sequence_position(seq, &i32o, null);
    try testing.expect(i32o >= 0 and i32o <= 4); // beat-in-measure (4/4 SMF above)
    i32o = -777;
    md.AIL_sequence_position(seq, null, &i32o);
    try testing.expect(i32o >= 0); // measure counter
    try testing.expect(i32o != -777); // written, not untouched
    md.AIL_sequence_position(seq, null, null);
    i32o = -777;
    md.AIL_sequence_position(null, &i32o, &i32o);
    try testing.expectEqual(@as(i32, -777), i32o); // null seq writes neither out-param
    md.AIL_set_sequence_user_data(seq, 0, 0xABCD);
    try testing.expectEqual(@as(u32, 0xABCD), md.AIL_sequence_user_data(seq, 0));
    try testing.expectEqual(@as(u32, 0), md.AIL_sequence_user_data(null, 0));
    // An unmapped channel is its own physical channel; mapping 0 -> 1 shows
    // through the true-channel query (distinct from the identity, so a no-op
    // map cannot pass).
    try testing.expectEqual(@as(i32, 0), md.AIL_true_sequence_channel(seq, 0));
    md.AIL_map_sequence_channel(seq, 0, 1);
    try testing.expectEqual(@as(i32, 1), md.AIL_true_sequence_channel(seq, 0));
    try testing.expectEqual(@as(i32, 5), md.AIL_true_sequence_channel(null, 5)); // null seq: identity
    // Callback registration returns the previous word: null first, then the
    // installed pointer when cleared.
    try testing.expectEqual(@as(?*anyopaque, null), md.AIL_register_sequence_callback(seq, sc()));
    try testing.expectEqual(@as(*anyopaque, sc()), md.AIL_register_sequence_callback(seq, null).?);
    try testing.expectEqual(@as(?*anyopaque, null), md.AIL_register_sequence_callback(null, null));
    md.AIL_set_XMIDI_master_volume(mdi2, 100);
    try testing.expectEqual(@as(i32, 100), md.AIL_XMIDI_master_volume(mdi2));
    try testing.expectEqual(@as(i32, 0), md.AIL_XMIDI_master_volume(null));
    // No soundfont bank is loaded on this driver, so both queries answer 0
    // (the channel-notes guard runs before any tsf call).
    try testing.expectEqual(@as(i32, 0), md.AIL_channel_notes(seq, 0));
    try testing.expectEqual(@as(i32, 0), md.AIL_channel_notes(null, 0));
    try testing.expectEqual(@as(i32, 0), md.AIL_controller_value(seq, 0, 7));
    try testing.expectEqual(@as(i32, 0), md.AIL_controller_value(null, 0, 7));
    md.AIL_send_channel_voice_message(mdi2, seq, 0x90, 60, 64);
    md.AIL_send_sysex_message(mdi2, sc());
    md.AIL_send_sysex_message(null, sc());
    // Lock hands out the first free non-drum channel and release frees
    // exactly it, so locking again returns the same channel. Channels this
    // test locked before are released above, but a sibling test's still-
    // playing sequence may hold some, so assert the exact channel the next
    // lock/release round-trip reuses rather than a fixed number.
    const locked = md.AIL_lock_channel(mdi2);
    try testing.expect(locked >= 0 and locked < 16 and locked != 9);
    // A repeat lock by the same owner is the same logical operation: it
    // returns the channel already held instead of allocating a second one,
    // which would let a retried init exhaust all 15 lockable channels.
    const locked2 = md.AIL_lock_channel(mdi2);
    try testing.expectEqual(locked, locked2);
    md.AIL_release_channel(mdi2, locked);
    try testing.expectEqual(locked, md.AIL_lock_channel(mdi2));
    md.AIL_release_channel(mdi2, locked);
    try testing.expectEqual(@as(i32, -1), md.AIL_lock_channel(null));
    // Each register_* returns its slot's previous callback: install a dummy,
    // and clearing must return it.
    try testing.expectEqual(@as(?*anyopaque, null), md.AIL_register_beat_callback(seq, sc()));
    try testing.expectEqual(@as(*anyopaque, sc()), md.AIL_register_beat_callback(seq, null).?);
    try testing.expectEqual(@as(?*anyopaque, null), md.AIL_register_event_callback(mdi2, sc()));
    try testing.expectEqual(@as(*anyopaque, sc()), md.AIL_register_event_callback(mdi2, null).?);
    try testing.expectEqual(@as(?*anyopaque, null), md.AIL_register_prefix_callback(seq, sc()));
    try testing.expectEqual(@as(*anyopaque, sc()), md.AIL_register_prefix_callback(seq, null).?);
    try testing.expectEqual(@as(?*anyopaque, null), md.AIL_register_trigger_callback(seq, sc()));
    try testing.expectEqual(@as(*anyopaque, sc()), md.AIL_register_trigger_callback(seq, null).?);
    try testing.expectEqual(@as(?*anyopaque, null), md.AIL_register_timbre_callback(mdi2, sc()));
    try testing.expectEqual(@as(*anyopaque, sc()), md.AIL_register_timbre_callback(mdi2, null).?);
    try testing.expectEqual(@as(?*anyopaque, null), md.AIL_register_beat_callback(null, null));
    try testing.expectEqual(@as(?*anyopaque, null), md.AIL_register_event_callback(null, null));
    md.AIL_branch_index(seq, 0);
    md.AIL_register_ICA_array(seq, sc());

    // Driver-handle legacy / conversion.
    try testing.expectEqual(@as(i32, 1), md.AIL_MIDI_handle_release(mp));
    try testing.expectEqual(@as(i32, 1), md.AIL_MIDI_handle_reacquire(mp));
    var hmo: *anyopaque = undefined;
    // midiOutOpen hands back the driver itself as the HMIDIOUT and 0 (success).
    try testing.expectEqual(@as(i32, 0), md.AIL_midiOutOpen(mp, &hmo, 0));
    try testing.expectEqual(mp, hmo);
    md.AIL_midiOutClose(mp);
    var out_len: u32 = scratch.len;
    var xmi_out: ?*anyopaque = null;
    try testing.expectEqual(@as(i32, 1), md.AIL_MIDI_to_XMI(@ptrCast(@constCast(&smf)), smf.len, &xmi_out, &out_len, 0));
    // The conversion is a verbatim copy, so size and bytes are both checked,
    // catching a truncation or null output.
    try testing.expectEqual(@as(u32, smf.len), out_len);
    try testing.expect(xmi_out != null);
    try testing.expectEqualSlices(u8, &smf, @as([*]const u8, @ptrCast(xmi_out.?))[0..smf.len]);
    freeLock(xmi_out);
    var lst: ?*anyopaque = null;
    var lsz: u32 = 0;
    // The listing comes from the header: format 0, one track, 96 ticks per
    // quarter note, all spelled out in the SMF above.
    try testing.expectEqual(@as(i32, 1), md.AIL_list_MIDI(@ptrCast(&smf), smf.len, &lst, &lsz, 0));
    try testing.expect(lst != null and lsz > 0);
    const listing = @as([*:0]const u8, @ptrCast(lst.?))[0..lsz];
    defer freeLock(lst);
    try testing.expect(std.mem.indexOf(u8, listing, "Format: 0") != null);
    try testing.expect(std.mem.indexOf(u8, listing, "Tracks: 1") != null);
    try testing.expect(std.mem.indexOf(u8, listing, "Division: 96") != null);
}

test "coverage: dls.zig exports" {
    const nd: ?*openmiles.MidiDriver = null;
    // Every load takes the driver first, so a null handle is refused before
    // the file is touched: the loader never reports a bank it cannot own.
    try testing.expectEqual(@as(?*anyopaque, null), dl.AIL_DLS_load_file(nd, "/nonexistent", 0));
    try testing.expectEqual(@as(?*anyopaque, null), dl.AIL_DLS_load_memory(nd, sc(), 0));
    try testing.expectEqual(@as(?*anyopaque, null), dl.DLSLoadFile(nd, "/nonexistent", 0));
    try testing.expectEqual(@as(?*anyopaque, null), dl.DLSLoadMemFile(nd, sc(), 0));
    // With no driver the caller's reverb out-params stay exactly as they
    // were, neither zeroed nor written through null.
    f32o = 2.5;
    dl.AIL_DLS_get_reverb(nd, &f32o, &f32o, &f32o);
    try testing.expectEqual(@as(f32, 2.5), f32o);
    dl.AIL_DLS_unload_file(nd, sc());
    dl.AIL_set_filter_DLS_preference(nd, "Cutoff", sc());
    dl.AIL_filter_DLS_attribute(nd, "Cutoff", sc());
    dl.AIL_DLS_unload(nd, sc());
    dl.AIL_DLS_compact(nd);
    dl.AIL_DLS_get_info(nd, sc(), @ptrCast(@alignCast(sc())));
    dl.AIL_DLS_set_reverb(nd, 1, 0.5, 0.1);
    // Null library opens a bankless device; missing library fails the open.
    // Both pinned in main_test's AIL_DLS_open test; close restores no driver.
    const dls_open = dl.AIL_DLS_open(null, null, null, 44100, 16, 2, 0);
    try testing.expect(dls_open != null);
    dl.AIL_DLS_close(dls_open, 0);
    try testing.expectEqual(@as(?*openmiles.MidiDriver, null), dl.AIL_DLS_open(null, null, "/nonexistent_om.dls", 44100, 16, 2, 0));
    try testing.expectEqual(@as(?*anyopaque, null), dl.AIL_set_DLS_processor(nd, 0, null));
    dl.DLSClose(nd, sc());
    dl.DLSCompactMemory(nd);
    dl.DLSGetInfo(nd, sc(), @ptrCast(@alignCast(sc())));
    const dls_mss = dl.DLSMSSOpen(null, null, null, 44100, 16, 2, 0);
    try testing.expect(dls_mss != null);
    // Alias shares AIL_DLS_open: same missing-library failure, pinned here
    // because main_test covers only the AIL_ name.
    try testing.expectEqual(@as(?*openmiles.MidiDriver, null), dl.DLSMSSOpen(null, null, "/nonexistent_om.dls", 44100, 16, 2, 0));
    dl.DLSClose(dls_mss, sc());
    // CPU estimate ignores its argument and reads the last digital driver:
    // with none current it is 0, whatever driver passed in.
    const prev_dig = openmiles.lastDigitalDriver();
    openmiles.setLastDigitalDriver(null);
    defer openmiles.setLastDigitalDriver(prev_dig);
    try testing.expectEqual(@as(f32, 0.0), dl.DLSMSSGetCPU(nd));
    dl.DLSSetAttribute(nd, "Cutoff", sc());
    dl.DLSUnloadAll(nd);
    dl.DLSUnloadFile(nd, sc());

    // Buffer-based DLS/XMI container ops (allocate outputs -> free).
    var a: ?*anyopaque = null;
    var b: ?*anyopaque = null;
    var c: ?*anyopaque = null;
    // A buffer with no DLS or XMI reports failure with every out-param
    // cleared, so a caller branching on the return never gets a stale pointer
    // or length from a previous call.
    a = @ptrFromInt(1);
    b = @ptrFromInt(1);
    u32o = 0xDEAD_BEEF;
    try testing.expectEqual(@as(i32, 0), dl.AIL_find_DLS(sc(), 16, &a, &u32o, &b, &u32o));
    try testing.expectEqual(@as(?*anyopaque, null), a);
    try testing.expectEqual(@as(?*anyopaque, null), b);
    try testing.expectEqual(@as(u32, 0), u32o);
    a = null;
    b = null;
    // All-zero scratch is neither XMI nor DLS, so every container op must
    // refuse (0) with its outputs cleared; `if (call != 0) free` would pass
    // either answer, including a bogus success returning uninitialized
    // pointers. Positive paths are pinned in main_test.
    u32o = 0xDEAD_BEEF;
    try testing.expectEqual(@as(i32, 0), dl.AIL_extract_DLS(sc(), 16, &a, &u32o, &b, &u32o, null));
    try testing.expectEqual(@as(?*anyopaque, null), a);
    try testing.expectEqual(@as(?*anyopaque, null), b);
    try testing.expectEqual(@as(u32, 0), u32o);
    try testing.expectEqual(@as(i32, 0), dl.AIL_extract_DLS(null, 16, &a, &u32o, &b, &u32o, null));
    c = @ptrFromInt(1);
    u32o = 0xDEAD_BEEF;
    try testing.expectEqual(@as(i32, 0), dl.AIL_merge_DLS_with_XMI(sc(), sc(), &c, &u32o));
    try testing.expectEqual(@as(?*anyopaque, null), c);
    try testing.expectEqual(@as(u32, 0), u32o);
    c = @ptrFromInt(1);
    try testing.expectEqual(@as(i32, 0), dl.AIL_list_DLS(sc(), &c, &u32o, 0, null));
    try testing.expectEqual(@as(?*anyopaque, null), c);
    c = @ptrFromInt(1);
    try testing.expectEqual(@as(i32, 0), dl.AIL_filter_DLS_with_XMI(sc(), sc(), &c, &u32o, 0, null));
    try testing.expectEqual(@as(?*anyopaque, null), c);
    c = @ptrFromInt(1);
    u32o = 0xDEAD_BEEF;
    // Compression (encoding) is unsupported outright: 0 + cleared outs.
    try testing.expectEqual(@as(i32, 0), dl.AIL_compress_DLS(sc(), "raw", &c, &u32o, null));
    try testing.expectEqual(@as(?*anyopaque, null), c);
    try testing.expectEqual(@as(u32, 0), u32o);
}

test "coverage: rib.zig exports" {
    const np: ?*openmiles.Provider = null;
    // Null provider: every query answers its empty value and every mutator is
    // a no-op; asserted so a dropped null guard fails here, not in a game.
    try testing.expectEqual(@as(i32, 0), rib.RIB_request_interface(np, "ASI codec", 0, sc()));
    // Unregistered name resolves to null (order-independent, as below).
    try testing.expectEqual(@as(?*openmiles.Provider, null), rib.RIB_find_files_provider("no_such_interface_om", "x", "x", ".", "x"));
    rib.RIB_register_interface(np, "x", 0, sc());
    rib.RIB_unregister_interface(np, "x", 0, sc());
    // RIB_error reports the shared last-error buffer: empty reads "No error",
    // a recorded failure reads back its text unmasked.
    openmiles.clearLastError();
    try testing.expectEqualStrings("No error", std.mem.span(rib.RIB_error()));
    openmiles.setLastError("om_rib_err_probe");
    try testing.expectEqualStrings("om_rib_err_probe", std.mem.span(rib.RIB_error()));
    openmiles.clearLastError();
    // find_* resolves purely by interface name (findFirstProvider), and the
    // startup provider registers "ASI codec" once any earlier test here opens
    // a driver, so that answer is order-dependent; an unregistered name pins
    // the order-independent contract.
    try testing.expectEqual(@as(?*openmiles.Provider, null), rib.RIB_find_file_provider("no_such_interface_om", "x", "x"));
    try testing.expectEqual(@as(?*openmiles.Provider, null), rib.RIB_load_provider_library("/nonexistent"));
    rib.RIB_free_provider_library(np);
    rib.RIB_free_provider_handle(np);
    try testing.expectEqual(@as(i32, 0), rib.RIB_request_interface_entry(np, "x", 0, "y", null));
    var entry: openmiles.RIB_INTERFACE_ENTRY = undefined;
    var rnext: ?*anyopaque = @ptrFromInt(7);
    try testing.expectEqual(@as(i32, 0), rib.RIB_enumerate_interface(np, "x", 0, &rnext, &entry));
    try testing.expectEqual(@as(u8, 0), rib.RIB_type_string(null, 1)[0]);
    {
        var tsv: i32 = 42;
        try testing.expectEqualStrings("42", std.mem.span(rib.RIB_type_string(&tsv, 1)));
    }
    // RIB_STRING copies bounded: a terminated caller string reads back
    // whole, an unterminated one (no NUL in the result buffer) and a null
    // inner pointer both read empty instead of scanning past the data.
    {
        const label: [*:0]const u8 = "hello";
        const boxed: ?[*:0]const u8 = label;
        try testing.expectEqualStrings("hello", std.mem.span(rib.RIB_type_string(@ptrCast(&boxed), 6)));
        var raw: [300]u8 = @splat('x');
        const raw_ptr: [*:0]const u8 = @ptrCast(&raw);
        const raw_boxed: ?[*:0]const u8 = raw_ptr;
        try testing.expectEqualStrings("", std.mem.span(rib.RIB_type_string(@ptrCast(&raw_boxed), 6)));
        const null_boxed: ?[*:0]const u8 = null;
        try testing.expectEqualStrings("", std.mem.span(rib.RIB_type_string(@ptrCast(&null_boxed), 6)));
    }
    try testing.expectEqual(@as(usize, 0), rib.RIB_provider_system_data(np, 0));
    try testing.expectEqual(@as(usize, 0), rib.RIB_provider_user_data(np, 0));
    try testing.expectEqual(@as(usize, 0), rib.RIB_provider_system_data(np, openmiles.user_data_slots));
    rib.RIB_set_provider_system_data(np, 0, 0);
    rib.RIB_set_provider_user_data(np, 0, 0);
    try testing.expectEqual(@as(?*openmiles.Provider, null), rib.RIB_find_file_dec_provider("no_such_interface_om", "x", "x", ".", "x"));
    try testing.expectEqual(@as(?*openmiles.Provider, null), rib.RIB_find_provider("no_such_interface_om", "x", "y"));
    try testing.expectEqual(@as(?*anyopaque, null), rib.AIL_ASI_provider_attribute(np, "x"));
    // Real provider: user/system slots are separate arrays, zero-initialised,
    // clamped to user_data_slots; a set past the last slot must not alias slot 0.
    const ph = rib.RIB_alloc_provider_handle(sc()) orelse return error.NoProvHandle;
    try testing.expectEqual(@as(usize, 0), rib.RIB_provider_user_data(ph, 0));
    rib.RIB_set_provider_user_data(ph, 0, 0x1111);
    rib.RIB_set_provider_system_data(ph, 0, 0x2222);
    try testing.expectEqual(@as(usize, 0x1111), rib.RIB_provider_user_data(ph, 0));
    try testing.expectEqual(@as(usize, 0x2222), rib.RIB_provider_system_data(ph, 0));
    rib.RIB_set_provider_user_data(ph, openmiles.user_data_slots, 0x3333);
    try testing.expectEqual(@as(usize, 0), rib.RIB_provider_user_data(ph, openmiles.user_data_slots));
    try testing.expectEqual(@as(usize, 0x1111), rib.RIB_provider_user_data(ph, 0));
    // Enumerate/entry on an unregistered interface reports exhaustion and
    // clears both out-params.
    var rhandle: ?*openmiles.Provider = ph;
    var enext: ?*anyopaque = null;
    try testing.expectEqual(@as(i32, 0), rib.RIB_enumerate_providers("no_such_interface_om", &enext, &rhandle));
    try testing.expectEqual(@as(?*anyopaque, null), enext);
    try testing.expectEqual(@as(?*openmiles.Provider, null), rhandle);
    try testing.expectEqual(@as(i32, 0), rib.RIB_request_interface_entry(ph, "no_such_interface_om", 0, "y", null));
    rib.RIB_free_provider_handle(@ptrCast(@alignCast(ph)));
    // Too-short / non-MZ in-memory images are refused before any temp file.
    try testing.expectEqual(@as(?*openmiles.Provider, null), rib.AIL_open_ASI_provider(sc(), 0));
    try testing.expectEqual(@as(?*openmiles.Provider, null), rib.AIL_open_ASI_provider(sc(), 16));
    // In-memory provider image: the temp-image path must create a file,
    // attempt the load (fails on a non-PE payload), and remove the image.
    {
        const mz_img = "MZ\x90\x00not-a-pe-image";
        try testing.expectEqual(@as(?*openmiles.Provider, null), rib.AIL_open_ASI_provider(@ptrCast(&mz_img), mz_img.len));
    }
    rib.AIL_close_ASI_provider(np);
    dg_request_eob();
    var asi_info: openmiles.AILSOUNDINFO = std.mem.zeroes(openmiles.AILSOUNDINFO);
    var asi_out: ?*anyopaque = null;
    var asi_sz: u32 = 999;
    // Zeroed info (no data pointer) must refuse, not hand back an empty WAV.
    try testing.expectEqual(@as(i32, 0), rib.AIL_compress_ASI(&asi_info, "wav", &asi_out, &asi_sz, null));
    try testing.expectEqual(@as(?*anyopaque, null), asi_out);
    try testing.expectEqual(@as(i32, 0), rib.AIL_decompress_ASI(null, 0, "wav", &asi_out, &asi_sz, null));
    try testing.expectEqual(@as(i32, 0), rib.AIL_decompress_ASI(sc(), 0, "wav", &asi_out, &asi_sz, null));
    // The library handle forwards the startup provider, created lazily by the
    // first driver open, so before any open it may be null: pin only that it
    // does not crash and repeats the same value (no fresh provider per call).
    // Scanning "." (no .asi plugins in cwd) registers 0, never a negative;
    // main_test pins the positive plugin-scan path.
    try testing.expectEqual(rib.RIB_provider_library_handle(), rib.RIB_provider_library_handle());
    try testing.expectEqual(@as(i32, 0), rib.RIB_load_application_providers("."));
}

fn dg_request_eob() void {
    const n: ?*openmiles.Sample = null;
    rib.AIL_request_EOB_ASI_reset(n, 0, 0);
}

test "coverage: lifecycle / driver open-close exports" {
    // Digital driver open/close + sample handle alloc/release. openDigitalDriver
    // fails only on engine init failure and both handles below only on
    // allocation, so null is a real defect; swallowing it would report green
    // with the open/close pair untested.
    const drv = dg.AIL_open_digital_driver(44100, 16, 2, 0) orelse return error.NoDriver;
    const sh = dg.AIL_allocate_sample_handle(drv) orelse return error.NoSample;
    dg.AIL_release_sample_handle(sh);
    dg.AIL_close_digital_driver(drv);

    // waveOut wrappers: MMSYSERR_NOERROR (0) and the driver out-param filled,
    // catching a waveOutOpen that returns an error code or never writes the
    // handle (the close below would then close nothing).
    var wdrv: ?*openmiles.DigitalDriver = null;
    try testing.expectEqual(@as(u32, 0), dg.AIL_waveOutOpen(&wdrv, null, 0, null));
    try testing.expect(wdrv != null);
    if (wdrv) |w| dg.AIL_waveOutClose(w);

    // WAV file write (relative scratch path; "/tmp" is not writable on Windows).
    // 8 zero bytes at DIG_F 1 (16-bit mono); success is the documented 1 and
    // the bytes on disk must be a RIFF/WAVE header, not a gap.
    const wbytes = [_]u8{ 0, 0, 0, 0, 0, 0, 0, 0 };
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [256]u8 = undefined;
    const wav_path = try std.fmt.bufPrintSentinel(&path_buf, ".zig-cache{c}tmp{c}{s}{c}om_cov.wav", .{ std.fs.path.sep, std.fs.path.sep, &tmp.sub_path, std.fs.path.sep }, 0);
    try testing.expectEqual(@as(i32, 1), dg.AIL_WAV_file_write(wav_path, @ptrCast(@constCast(&wbytes)), wbytes.len, 44100, 1));
    {
        var hdr: [4]u8 = undefined;
        const f = std.Io.Dir.cwd().openFile(openmiles.io, wav_path, .{}) catch return error.NoWavWritten;
        defer f.close(openmiles.io);
        const n = f.readPositionalAll(openmiles.io, &hdr, 0) catch return error.NoWavWritten;
        try testing.expectEqual(@as(usize, 4), n);
        try testing.expectEqualStrings("RIFF", &hdr);
    }
    // Invalid rate is refused (0) before any file is created.
    try testing.expectEqual(@as(i32, 0), dg.AIL_WAV_file_write(wav_path, @ptrCast(@constCast(&wbytes)), wbytes.len, 0, 1));

    // XMIDI driver close (open covered in midi test).
    const xm = md.AIL_open_XMIDI_driver(0) orelse return error.NoXmidi;
    md.AIL_close_XMIDI_driver(xm);

    // Quick API lifecycle + file loads. Startup is void; loading a missing
    // file must return null, not a handle holding silence callers cannot
    // tell from audio.
    qk.AIL_quick_startup(1, 0, 44100, 16, 2);
    try testing.expectEqual(@as(?*openmiles.Sample, null), qk.AIL_quick_load("/nonexistent_om"));
    try testing.expectEqual(@as(?*openmiles.Sample, null), qk.AIL_quick_load_and_play("/nonexistent_om", 1, 0));
    qk.AIL_quick_shutdown();

    // DllMain (DLL_PROCESS_ATTACH = 1) reports TRUE for every reason.
    var hinst: u8 = 0;
    try testing.expectEqual(std.os.windows.BOOL.TRUE, @import("main.zig").DllMain(@ptrCast(&hinst), 1, null));
    try testing.expectEqual(std.os.windows.BOOL.TRUE, @import("main.zig").DllMain(@ptrCast(&hinst), 0, null));

    // AIL_sprintf takes no length (SDK signature); the C implementation
    // formats into its own 4096-byte buffer and refuses output that does not
    // fit a documented 4096-byte caller buffer whole, writing nothing past
    // the NUL. The destination here is that large, as documented.
    var sbuf: [4096]u8 = undefined;
    AIL_debug_printf("coverage %d", @as(c_int, 1));
    // Variadic C exports. Assert the return: an ignored result let a
    // discarded-pointer refactor of the success path pass unnoticed.
    try testing.expectEqual(@as([*:0]u8, @ptrCast(&sbuf)), AIL_sprintf(@ptrCast(&sbuf), "coverage %d", @as(c_int, 1)));
    try testing.expectEqualStrings("coverage 1", std.mem.span(@as([*:0]u8, @ptrCast(&sbuf))));
    // Null buffer or format returns the buffer itself (null for a null
    // buffer), writing nothing, rather than crashing through either.
    try testing.expectEqual(@as(?[*:0]u8, null), AIL_sprintf(null, "x"));
    @memset(&sbuf, 'y');
    try testing.expectEqual(@as(?[*:0]u8, @ptrCast(&sbuf)), AIL_sprintf(@ptrCast(&sbuf), null));
    try testing.expectEqual(@as(u8, 'y'), sbuf[0]); // untouched
    const formatted = AIL_sprintf(@ptrCast(&sbuf), "v=%d", @as(c_int, 7));
    try testing.expectEqualStrings("v=7", std.mem.span(formatted.?));
    // An over-long format (4096+ bytes) is refused whole: empty result, and
    // the byte past the written string is untouched (no partial copy).
    @memset(&sbuf, 'x');
    const big_fmt: [5000]u8 = @splat('a');
    // Format via %s of the long string: output exceeds the ceiling.
    const refused = AIL_sprintf(@ptrCast(&sbuf), "%s", @as([*:0]const u8, @ptrCast(&big_fmt)));
    try testing.expectEqual(@as(u8, 0), sbuf[0]);
    try testing.expectEqual(@as(u8, 'x'), sbuf[1]);
    try testing.expectEqualStrings("", std.mem.span(refused.?));

    // Global teardown last.
    dg.AIL_shutdown();
}

test "coverage: v7.zig unified exports" {
    resetEnumerators();
    const v7 = @import("api/v7.zig");
    const drv = try openmiles.DigitalDriver.init(alloc, 44100, 16, 2);
    defer drv.deinit();
    const pcm7: [64]u8 align(2) = @splat(0);
    const wav7 = try openmiles.buildWavFromPcm(alloc, &pcm7, 1, 8000, 16);
    defer alloc.free(wav7);
    const s = try openmiles.Sample.init(drv);
    defer s.deinit();
    try s.loadFromMemory(wav7, false);

    // Unified 3D on the sample. Every getter mirrors the S3D field verbatim,
    // so each setter is read back with distinct values, catching a swapped
    // component or no-op setter. Velocity is asserted before the update step
    // below moves the position.
    v7.AIL_set_sample_3D_position(s, 1, 2, 3);
    v7.AIL_set_sample_3D_velocity(s, 4, 5, 6, 1);
    {
        var vx: f32 = 0;
        var vy: f32 = 0;
        var vz: f32 = 0;
        v7.AIL_sample_3D_velocity(s, &vx, &vy, &vz);
        try testing.expectEqual(@as(f32, 4), vx);
        try testing.expectEqual(@as(f32, 5), vy);
        try testing.expectEqual(@as(f32, 6), vz);
    }
    v7.AIL_set_sample_3D_velocity_vector(s, 0, 0, 0); // park: update below is then a no-op
    v7.AIL_set_sample_3D_orientation(s, 0, 0, 1, 0, 1, 0);
    v7.AIL_set_sample_3D_cone(s, 30, 90, 0.5);
    v7.AIL_set_sample_3D_distances(s, 100, 1, 7);
    v7.AIL_update_sample_3D_position(s, 0.016);
    {
        var px: f32 = 0;
        var py: f32 = 0;
        var pz: f32 = 0;
        const is3d = v7.AIL_sample_3D_position(s, &px, &py, &pz);
        try testing.expectEqual(@as(i32, 1), is3d); // cone/distances setters mark the sample 3D
        try testing.expectEqual(@as(f32, 1), px);
        try testing.expectEqual(@as(f32, 2), py);
        try testing.expectEqual(@as(f32, 3), pz);
        try testing.expectEqual(@as(i32, 0), v7.AIL_sample_3D_position(null, &px, &py, &pz));
        var ofx: f32 = 0;
        var ofy: f32 = 0;
        var ofz: f32 = 0;
        var oux: f32 = 0;
        var ouy: f32 = 0;
        var ouz: f32 = 0;
        v7.AIL_sample_3D_orientation(s, &ofx, &ofy, &ofz, &oux, &ouy, &ouz);
        try testing.expectEqual(@as(f32, 1), ofz); // forward (0,0,1)
        try testing.expectEqual(@as(f32, 1), ouy); // up (0,1,0)
        var ci: f32 = 0;
        var co: f32 = 0;
        var cv: f32 = 0;
        v7.AIL_sample_3D_cone(s, &ci, &co, &cv);
        try testing.expectEqual(@as(f32, 30), ci);
        try testing.expectEqual(@as(f32, 90), co);
        try testing.expectEqual(@as(f32, 0.5), cv);
        var dmax: f32 = 0;
        var dmin: f32 = 0;
        var atten: i32 = 0;
        v7.AIL_sample_3D_distances(s, &dmax, &dmin, &atten);
        try testing.expectEqual(@as(f32, 100), dmax);
        try testing.expectEqual(@as(f32, 1), dmin);
        try testing.expectEqual(@as(i32, 7), atten);
    }

    // Unified volume / pan / reverb / low-pass.
    v7.AIL_set_sample_volume_levels(s, 0.8, 0.6);
    {
        var left: f32 = 0;
        var right: f32 = 0;
        v7.AIL_sample_volume_levels(s, &left, &right);
        try testing.expectApproxEqAbs(@as(f32, 0.8), left, 1e-6);
        try testing.expectApproxEqAbs(@as(f32, 0.6), right, 1e-6);
    }
    // Set explicitly here: volume_levels above also feeds save_vol_f, so
    // inheriting its value would assert on another setter's field. Distinct
    // out-params catch a volume/pan swap; 0.8/0.25 also catch a quantized
    // i32 read-back (127-step would give 102/127, 32/127).
    dg.AIL_set_sample_volume_pan(s, 0.8, 0.25);
    var vp_vol: f32 = -1;
    var vp_pan: f32 = -1;
    v7.AIL_sample_volume_pan(s, &vp_vol, &vp_pan);
    try testing.expectApproxEqAbs(@as(f32, 0.8), vp_vol, 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.25), vp_pan, 1e-6);
    vp_vol = 7.0;
    vp_pan = 8.0;
    v7.AIL_sample_volume_pan(null, &vp_vol, &vp_pan);
    try testing.expectEqual(@as(f32, 7.0), vp_vol); // null writes neither
    try testing.expectEqual(@as(f32, 8.0), vp_pan);
    try testing.expectEqual(@as(f32, 1), v7.AIL_sample_low_pass_cut_off(null, 0)); // null = fully open
    v7.AIL_set_sample_low_pass_cut_off(s, 0, 8000);
    // Out-of-range 8000 is not a normalized cutoff: it pins to fully open
    // (1.0), the engine rule the bare discard here used to hide.
    try testing.expectEqual(@as(f32, 1), v7.AIL_sample_low_pass_cut_off(s, 0));
    // An in-range normalized cutoff reads back verbatim, so a setter that
    // drops the value or a constant getter fails here, not at the next call
    // site.
    v7.AIL_set_sample_low_pass_cut_off(s, 0, 0.25);
    try testing.expectApproxEqAbs(@as(f32, 0.25), v7.AIL_sample_low_pass_cut_off(s, 0), 1e-6);
    // Reverb is stored verbatim (the engine gets a clamped wet, the getter
    // returns what the app set), so dry and wet read back unchanged and
    // independently; one out-param for both would hide a swap.
    v7.AIL_set_sample_reverb_levels(s, 0.7, 0.3);
    var dry_lvl: f32 = 0;
    var wet_lvl: f32 = 0;
    v7.AIL_sample_reverb_levels(s, &dry_lvl, &wet_lvl);
    try testing.expectApproxEqAbs(@as(f32, 0.7), dry_lvl, 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.3), wet_lvl, 1e-6);
    var si: openmiles.AILSOUNDINFO = .{ .format = 0, .data_ptr = sc(), .data_len = 16, .rate = 8000, .bits = 16, .channels = 1, .samples = 0, .block_size = 0, .initial_ptr = null };
    try testing.expectEqual(@as(i32, 1), v7.AIL_set_sample_info(s, &si));
    try testing.expectEqual(@as(i32, 0), v7.AIL_set_sample_info(null, &si));
    v7.AIL_set_sample_obstruction(s, 0.5);
    try testing.expectApproxEqAbs(@as(f32, 0.5), v7.AIL_sample_obstruction(s), 1e-6);
    v7.AIL_set_sample_occlusion(s, 0.25);
    try testing.expectApproxEqAbs(@as(f32, 0.25), v7.AIL_sample_occlusion(s), 1e-6);
    v7.AIL_set_sample_exclusion(s, 0.75);
    try testing.expectApproxEqAbs(@as(f32, 0.75), v7.AIL_sample_exclusion(s), 1e-6);
    // Distinct values on the three setters, so a getter wired to a
    // neighbour's field fails the read-back.

    // Listener + master + room. Listener getters mirror the engine listener;
    // drive them through the v6 3D setters with distinct values first.
    td.AIL_set_3D_position(drv, 1, 2, 3);
    td.AIL_set_3D_velocity(drv, 0.5, 1, -1, 2);
    {
        var lx: f32 = 0;
        var ly: f32 = 0;
        var lz: f32 = 0;
        v7.AIL_listener_3D_position(drv, &lx, &ly, &lz);
        try testing.expectEqual(@as(f32, 1), lx);
        try testing.expectEqual(@as(f32, 2), ly);
        // Z is negated on the miniaudio boundary: MSS-space getters flip it back.
        try testing.expectEqual(@as(f32, 3), lz);
        var vx: f32 = 0;
        var vy: f32 = 0;
        var vz: f32 = 0;
        v7.AIL_listener_3D_velocity(drv, &vx, &vy, &vz);
        try testing.expectEqual(@as(f32, 1), vx); // 0.5 * factor 2
        try testing.expectEqual(@as(f32, 2), vy);
        try testing.expectEqual(@as(f32, -2), vz);
    }
    // Orientation was set above to forward (0,0,1), up (0,1,0): distinct
    // out-params catch a face/up swap the same-pointer call hid. Null driver
    // writes none of the six.
    var lo_fx: f32 = -1;
    var lo_fy: f32 = -1;
    var lo_fz: f32 = -1;
    var lo_ux: f32 = -1;
    var lo_uy: f32 = -1;
    var lo_uz: f32 = -1;
    v7.AIL_listener_3D_orientation(drv, &lo_fx, &lo_fy, &lo_fz, &lo_ux, &lo_uy, &lo_uz);
    try testing.expectApproxEqAbs(@as(f32, 0), lo_fx, 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0), lo_fy, 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 1), lo_fz, 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0), lo_ux, 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 1), lo_uy, 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0), lo_uz, 1e-6);
    lo_fx = 7.0;
    v7.AIL_listener_3D_orientation(null, &lo_fx, &lo_fy, &lo_fz, &lo_ux, &lo_uy, &lo_uz);
    try testing.expectEqual(@as(f32, 7.0), lo_fx);
    v7.AIL_set_listener_3D_velocity_vector(drv, 0, 0, 0);
    v7.AIL_update_listener_3D_position(drv, 0.016);
    // Master volume level is stored verbatim (no clamp), including the
    // out-of-range case the SDK documents; null reads 0.
    v7.AIL_set_digital_master_volume_level(drv, 0.9);
    try testing.expectApproxEqAbs(@as(f32, 0.9), v7.AIL_digital_master_volume_level(drv), 1e-6);
    try testing.expectEqual(@as(f32, 0), v7.AIL_digital_master_volume_level(null));
    // Master reverb fields read back verbatim and independently.
    v7.AIL_set_digital_master_reverb(drv, 0, 1.0, 0.02, 0.5);
    {
        var rt: f32 = 0;
        var rp: f32 = 0;
        var rd: f32 = 0;
        v7.AIL_digital_master_reverb(drv, 0, &rt, &rp, &rd);
        try testing.expectApproxEqAbs(@as(f32, 1.0), rt, 1e-6);
        try testing.expectApproxEqAbs(@as(f32, 0.02), rp, 1e-6);
        try testing.expectApproxEqAbs(@as(f32, 0.5), rd, 1e-6);
    }
    v7.AIL_set_digital_master_reverb_levels(drv, 0, 0.8, 0.2);
    {
        var dry: f32 = 0;
        var wet: f32 = 0;
        v7.AIL_digital_master_reverb_levels(drv, 0, &dry, &wet);
        try testing.expectApproxEqAbs(@as(f32, 0.8), dry, 1e-6);
        try testing.expectApproxEqAbs(@as(f32, 0.2), wet, 1e-6);
    }
    // Room type is stored verbatim and reads back (setting it also reseeds
    // the master reverb from the EAX preset, asserted in main_test).
    v7.AIL_set_room_type(drv, 0, 3);
    try testing.expectEqual(@as(i32, 3), v7.AIL_room_type(drv, 0));
    try testing.expectEqual(@as(i32, 0), v7.AIL_room_type(null, 0));

    // Redbook + quick + bridges + stubs. A null open fails the test (as at
    // the two sibling opens above): wrapping these asserts in `if (h)` would
    // let an always-null AIL_redbook_open pass with every volume assert
    // skipped.
    const hh = rb.AIL_redbook_open(0) orelse return error.NoRedbook;
    defer rb.AIL_redbook_close(hh);
    // set_volume_level returns the PREVIOUS level: default 127/127 = 1.0,
    // then the just-set 0.5 (stored quantized to 64/127).
    try testing.expectApproxEqAbs(@as(f32, 1.0), v7.AIL_redbook_set_volume_level(hh, 0.5), 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 64.0 / 127.0), v7.AIL_redbook_volume_level(hh), 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 64.0 / 127.0), v7.AIL_redbook_set_volume_level(hh, 0.5), 1e-6);
    try testing.expectEqual(@as(f32, 0), v7.AIL_redbook_volume_level(null));
    try testing.expectEqual(@as(f32, 0), v7.AIL_redbook_set_volume_level(null, 0.5));
    v7.AIL_quick_set_low_pass_cut_off(s, 0, 0.25);
    try testing.expectApproxEqAbs(@as(f32, 0.25), v7.AIL_sample_low_pass_cut_off(s, 0), 1e-6);
    v7.AIL_quick_set_reverb_levels(s, 0.7, 0.3);
    {
        var qd: f32 = 0;
        var qw: f32 = 0;
        v7.AIL_sample_reverb_levels(s, &qd, &qw);
        try testing.expectApproxEqAbs(@as(f32, 0.7), qd, 1e-6);
        try testing.expectApproxEqAbs(@as(f32, 0.3), qw, 1e-6);
    }
    // A stream IS a Sample: the bridge is the identity. Null bridges to null.
    try testing.expectEqual(@as(*anyopaque, @ptrCast(s)), v7.AIL_stream_sample_handle(s).?);
    try testing.expectEqual(@as(?*anyopaque, null), v7.AIL_stream_sample_handle(null));
    try testing.expectEqual(@as(?*anyopaque, null), v7.AIL_DLS_sample_handle(null));
    // An unknown filter name fails with a cleared out-param. The built-in
    // name's success arm is established deterministically here rather than
    // inherited from suite order: startup() publishes the provider this
    // lookup resolves, and balancing the use count keeps sibling tests'
    // expected global state. Gating the success asserts on whatever an
    // earlier test left behind let a filtered run pass the lookup with
    // the success path never executed.
    {
        // Publish the startup provider without touching the AIL use
        // count: AIL_startup/AIL_shutdown here would tear the whole
        // engine down mid-test (the last-use shutdown frees driver
        // state `s` still uses below), which is exactly the order
        // dependence this block removes. openmiles.startup() is the
        // idempotent half the lookup actually needs.
        openmiles.startup();
        try testing.expect(openmiles.startupProvider() != null);
        var fp: ?*openmiles.Provider = @ptrCast(@alignCast(sc()));
        try testing.expectEqual(@as(i32, 0), v7.AIL_find_filter("no_such_filter_om", &fp));
        try testing.expectEqual(@as(?*openmiles.Provider, null), fp);
        try testing.expectEqual(@as(i32, 1), v7.AIL_find_filter(openmiles.builtin_filter_name, &fp));
        try testing.expectEqual(openmiles.startupProvider(), fp);
        // Identity is textkey-folded (case plus NFC), as bank/event names:
        // a differently cased spelling of the enumerated name finds it too.
        try testing.expectEqual(@as(i32, 1), v7.AIL_find_filter("openmiles low-pass filter", &fp));
        try testing.expectEqual(openmiles.startupProvider(), fp);
        // Null out-param: still reports found without writing anywhere.
        try testing.expectEqual(@as(i32, 1), v7.AIL_find_filter(openmiles.builtin_filter_name, null));
    }
    // No sample is playing on the primary driver in this test (drv is not
    // the primary and s was never started): 0 either way.
    try testing.expectEqual(@as(i32, 0), v7.AIL_background_CPU_percent());
    // Processor getters hand back what the setters stored (null when unset).
    try testing.expectEqual(@as(?*anyopaque, null), v7.AIL_sample_processor(s, 0));
    try testing.expectEqual(@as(?*anyopaque, null), v7.AIL_sample_processor(null, 0));
    // Setters return the previous processor: null on first install, the
    // installed pointer when cleared, catching a setter that stores without
    // reporting or reports the new value.
    try testing.expectEqual(@as(?*anyopaque, null), dg.AIL_set_sample_processor(s, 0, sc()));
    try testing.expectEqual(@as(*anyopaque, sc()), v7.AIL_sample_processor(s, 0).?);
    try testing.expectEqual(@as(*anyopaque, sc()), dg.AIL_set_sample_processor(s, 0, null).?);
    try testing.expectEqual(@as(?*anyopaque, null), v7.AIL_digital_driver_processor(drv, 0));
    try testing.expectEqual(@as(?*anyopaque, null), dg.AIL_set_digital_driver_processor(drv, 0, sc()));
    try testing.expectEqual(@as(*anyopaque, sc()), v7.AIL_digital_driver_processor(drv, 0).?);
    try testing.expectEqual(@as(*anyopaque, sc()), dg.AIL_set_digital_driver_processor(drv, 0, null).?);
    v7.AIL_sample_stage_attribute(s, "x", sc());
    v7.AIL_set_sample_stage_preference(s, "x", sc());
    // Stage attributes enumerate as empty (next cleared, 0), catching an
    // always-1 stub that sends a following caller into an endless walk.
    next = sc();
    try testing.expectEqual(@as(i32, 0), v7.AIL_enumerate_sample_stage_attributes(s, &next, sc()));
    try testing.expectEqual(@as(?*anyopaque, null), next);
    // Null src/dst: the getter must write nothing (its guard returns before
    // any store); f32o sentinel survives. The setter's null-args reset is
    // already pinned in main_test's channel-levels round-trip.
    f32o = 2.5;
    v7.AIL_sample_channel_levels(s, null, null, &f32o, 0);
    try testing.expectEqual(@as(f32, 2.5), f32o);
    v7.AIL_set_sample_channel_levels(s, null, null, &f32o, 0);
    // Speaker/receiver getters return driver-owned storage (non-null) and
    // report counts; discarding them let an always-null stub pass. The deep
    // round-trips are pinned in main_test; here the non-null/count contract
    // plus the null-driver sentinels are asserted.
    i32o = -777;
    // Global receiver state is left at the count main_test's round-trip
    // test installed; this test must not leak its own count into siblings.
    // Record the incoming count, round-trip one spec through it, then the
    // null-driver sentinel leaves the count untouched.
    try testing.expect(v7.AIL_listener_relative_receiver_array(drv, &i32o) != null);
    const recv_before = i32o;
    // The count is a real count of installed specs, not a sentinel or a
    // clamped ceiling: a getter returning -777, 999, or the 32-cap
    // regardless of state would pass a range check.
    i32o = -777;
    try testing.expect(v7.AIL_listener_relative_receiver_array(drv, &i32o) != null);
    try testing.expectEqual(recv_before, i32o);
    try testing.expect(recv_before >= 0 and recv_before <= 32);
    var recv_spec = [_]v7.MSS_RECEIVER_LIST{.{ .direction = .{ .x = 0.25, .y = 0, .z = 0 }, .n_speakers_affected = 5 }};
    v7.AIL_set_listener_relative_receiver_array(drv, &recv_spec, 1);
    const recv_arr: [*]v7.MSS_RECEIVER_LIST = @ptrCast(@alignCast(v7.AIL_listener_relative_receiver_array(drv, &i32o).?));
    try testing.expectEqual(@as(i32, 1), i32o);
    try testing.expectApproxEqAbs(@as(f32, 0.25), recv_arr[0].direction.x, 1e-6);
    try testing.expectEqual(@as(i32, 5), recv_arr[0].n_speakers_affected);
    v7.AIL_set_listener_relative_receiver_array(drv, null, 0);
    // Cleared count is a real 0 store, not a stale count the getter left
    // alone: poison the out-param first so a no-op getter fails here.
    i32o = -777;
    try testing.expect(v7.AIL_listener_relative_receiver_array(drv, &i32o) != null);
    try testing.expectEqual(@as(i32, 0), i32o);
    try testing.expectEqual(@as(?*anyopaque, null), v7.AIL_listener_relative_receiver_array(null, &i32o));
    try testing.expectEqual(@as(i32, 0), i32o);
    i32o = -777;
    // Null out-param skips the count store but still returns the array.
    try testing.expect(v7.AIL_listener_relative_receiver_array(drv, null) != null);
    try testing.expectEqual(@as(i32, -777), i32o); // null out-param writes nothing
    i32o = -777;
    var phys: i32 = -777;
    var logical_c: i32 = -777;
    var falloff: f32 = -777;
    try testing.expect(v7.AIL_speaker_configuration(drv, &phys, &logical_c, &falloff, sc()) != null);
    try testing.expectEqual(@as(i32, 2), phys);
    try testing.expectEqual(@as(i32, 2), logical_c);
    // falloff_power is global state main_test round-trips (0.9 at its end);
    // a stub that never stores it reads the leftover. Pin the round-trip
    // here and restore the power this test found.
    const falloff_before = falloff;
    v7.AIL_set_speaker_configuration(drv, null, 0, 0.42);
    // Poison falloff first: the getter must store the new power, not leave
    // the caller's sentinel (or a previous test's leftover) in place.
    falloff = -777;
    try testing.expect(v7.AIL_speaker_configuration(drv, &phys, &logical_c, &falloff, sc()) != null);
    try testing.expectApproxEqAbs(@as(f32, 0.42), falloff, 1e-6);
    v7.AIL_set_speaker_configuration(drv, null, 0, falloff_before);
    // Null driver: NULL return and every out-param untouched (the setter
    // must not zero or store through them), so stale values survive.
    phys = -777;
    logical_c = -777;
    falloff = -777;
    try testing.expectEqual(@as(?*v7.MSSVECTOR3D, null), v7.AIL_speaker_configuration(null, &phys, &logical_c, &falloff, sc()));
    try testing.expectEqual(@as(i32, -777), phys);
    try testing.expectEqual(@as(i32, -777), logical_c);
    try testing.expectEqual(@as(f32, -777), falloff);
    v7.AIL_set_speaker_configuration(drv, null, 2, 1);
    // Stereo driver: the reverb-levels getter reports the logical channel
    // count (2), null driver reports 0.
    try testing.expectEqual(@as(i32, 2), v7.AIL_speaker_reverb_levels(drv, null, null, null));
    try testing.expectEqual(@as(i32, 0), v7.AIL_speaker_reverb_levels(null, null, null, null));
    v7.AIL_set_speaker_reverb_levels(drv, &f32o, &f32o, null, 0);
    // 3D levels: unmodelled -> 0 and doppler shift pinned to 1.0 (no pitch
    // shift), driver or not.
    f32o = -1;
    try testing.expectEqual(@as(i32, 0), v7.AIL_calculate_3D_channel_levels(drv, &f32o, sc(), sc(), sc(), sc(), 0, 0, 0, 0, 0, sc(), sc(), sc(), 1, sc(), &f32o));
    try testing.expectEqual(@as(f32, 1.0), f32o);
    try testing.expectEqual(@as(i32, 0), v7.AIL_calculate_3D_channel_levels(null, &f32o, sc(), sc(), sc(), sc(), 0, 0, 0, 0, 0, sc(), sc(), sc(), 1, sc(), &f32o));
    // No output-filter driver is opened in this build.
    try testing.expectEqual(@as(?*anyopaque, null), v7.AIL_digital_output_filter(drv));
    try testing.expectEqual(@as(?*anyopaque, null), v7.AIL_digital_output_filter(null));
    v7.AIL_output_filter_driver_attribute(null, "x", sc());
    v7.AIL_set_output_filter_driver_preference(null, "x", sc());
    // Output-filter attributes enumerate as empty (next cleared, 0), same
    // contract as the stage walk above.
    next = sc();
    try testing.expectEqual(@as(i32, 0), v7.AIL_enumerate_output_filter_driver_attributes(null, &next, sc()));
    try testing.expectEqual(@as(?*anyopaque, null), next);
    next = sc();
    try testing.expectEqual(@as(i32, 0), v7.AIL_enumerate_output_filter_sample_attributes(null, &next, sc()));
    try testing.expectEqual(@as(?*anyopaque, null), next);
    // Zero-size MP3 image leaves the state zeroed and no frame to enumerate;
    // a null state enumerates nothing. The valid-frame walk is in main_test.
    {
        var es: openmiles.mp3.MP3_INFO = .{};
        v7.AIL_inspect_MP3(&es, sc(), 0);
        try testing.expectEqual(@as(i32, 0), es.MP3_image_size);
        try testing.expectEqual(@as(i32, 0), v7.AIL_enumerate_MP3_frames(&es));
        try testing.expectEqual(@as(i32, 0), v7.AIL_enumerate_MP3_frames(null));
    }
    try testing.expectEqual(@as(?*anyopaque, null), v7.RIB_load_static_provider_library(null, "x"));
    try testing.expectEqual(@as(i32, 0), v7.RIB_MAIN(null, "x"));
}

test "AIL_destroy_wave_synthesizer releases the device it takes" {
    // The synthesizer is built through the same path as a game's DLS device,
    // and destroy must undo the open's registration: a teardown that only
    // clears the "current driver" slot leaves the device, its soundfont
    // borrow and its sequences alive past the close.
    defer openmiles.closeAllDrivers();
    openmiles.setLastMidiDriver(null);
    _ = openmiles.openMidiDriver() orelse return error.NoDriver;
    const before = openmiles.liveMidiDriverCount();
    const synth = openmiles.MidiDriver.init(openmiles.global_allocator.*) catch return error.NoDriver;
    try testing.expectEqual(before + 1, openmiles.liveMidiDriverCount());
    md.AIL_destroy_wave_synthesizer(synth);
    try testing.expectEqual(before, openmiles.liveMidiDriverCount());
    try testing.expect(openmiles.lastMidiDriver() == null);
}
