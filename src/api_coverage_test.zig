//! API coverage smoke test.
//!
//! Invokes the exported C-ABI functions of the api modules imported below at
//! least once, so they are verified to link, be reachable, and survive a
//! benign/null call without crashing. Deep behavior + adversarial input is
//! covered by fuzz_test.zig and main_test.zig; scripts/check_exports.py and
//! main_test.zig carry the rest of the export table.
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
extern fn AIL_sprintf(buf: [*:0]u8, fmt: [*:0]const u8, ...) callconv(.c) [*:0]u8;

// Crash-verification smoke test: use a plain allocator (no leak abort). Leak
// checking of the parsing paths is done in fuzz_test.zig with testing.allocator.
const alloc = std.heap.page_allocator;

// Module-level scratch shared by the whole file: one buffer, one set of
// out-params, one enumeration cursor. Tests below run in declaration order, so
// this is deterministic, not racy, but a cursor left over from an earlier test
// makes a test's first enumerate call start mid-list. resetEnumerators() gives
// every test the same starting enumeration state.
var scratch: [512]u8 align(64) = @splat(0);
var u32o: u32 = 0;
var i32o: i32 = 0;
var f32o: f32 = 0;
var pp: ?*anyopaque = null;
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
    // Lifecycle / globals.
    _ = dg.AIL_startup();
    _ = dg.AIL_last_error();
    _ = dg.AIL_get_preference(0);
    // The preference table is a process global that outlives this test, and
    // main_test asserts shipped defaults against it, so put back what was
    // there before writing a value the exporter would not be called with.
    const old_pref = dg.AIL_set_preference(0, 0);
    defer _ = dg.AIL_set_preference(0, old_pref);
    _ = dg.AIL_ms_count();
    _ = dg.AIL_us_count();
    dg.AIL_delay(0);
    dg.AIL_lock();
    dg.AIL_unlock();
    dg.AIL_lock_mutex();
    dg.AIL_unlock_mutex();
    _ = dg.AIL_background();
    _ = dg.AIL_MMX_available();
    _ = dg.AIL_HWND();
    dg.AIL_set_error("x");
    dg.AIL_serve();
    _ = dg.AIL_set_redist_directory("x");
    // Reset: this global outlives the test binary's other files, and main_test
    // asserts a cleared directory reads back empty ("getRedistDirectory is
    // empty when none is set").
    openmiles.setRedistDirectory("");

    // A real device-less driver + initialized sample + filter for the params
    // that get dereferenced.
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
    // Filter.init appends to the driver and builds a miniaudio node, so a null
    // here is a real failure; skipping the filter block silently would drop
    // every filter export from this file's coverage.
    const filt = flt.AIL_open_filter(myprov, drv) orelse return error.NoFilter;

    // Driver-level.
    _ = dg.AIL_primary_digital_driver(drv);
    _ = dg.AIL_digital_CPU_percent(drv);
    _ = dg.AIL_digital_latency(drv);
    var cfgbuf: [64]u8 = undefined;
    dg.AIL_digital_configuration(drv, &i32o, &i32o, &cfgbuf);
    _ = dg.AIL_digital_master_volume(drv);
    dg.AIL_set_digital_master_volume(drv, 64);
    _ = dg.AIL_active_sample_count(drv);
    _ = dg.AIL_sample_granularity(s);
    _ = dg.AIL_minimum_sample_buffer_size(drv, 44100, 0);
    dg.AIL_get_DirectSound_info(null, null, null);
    _ = dg.AIL_set_DirectSound_HWND(drv, sc());
    _ = dg.AIL_set_digital_driver_processor(drv, 0, null);
    _ = dg.AIL_process_digital_audio(sc(), 0, 0, 0, 0, null);
    _ = dg.AIL_size_processed_digital_audio(44100, 1, 1, sc());
    _ = dg.AIL_digital_handle_release(drv);
    _ = dg.AIL_digital_handle_reacquire(drv);

    // Sample-level (real handle).
    dg.AIL_init_sample(s);
    dg.AIL_set_sample_type(s, 1, 0);
    _ = dg.AIL_sample_status(s);
    _ = dg.AIL_sample_volume(s);
    _ = dg.AIL_sample_pan(s);
    _ = dg.AIL_sample_playback_rate(s);
    _ = dg.AIL_sample_loop_count(s);
    _ = dg.AIL_sample_position(s);
    dg.AIL_set_sample_volume(s, 64);
    dg.AIL_set_sample_pan(s, 64);
    dg.AIL_set_sample_volume_pan(s, 64, 64);
    dg.AIL_set_sample_playback_rate(s, 22050);
    dg.AIL_set_sample_loop_count(s, 1);
    dg.AIL_set_sample_position(s, 0);
    dg.AIL_set_sample_ms_position(s, 0);
    dg.AIL_sample_ms_position(s, &i32o, &i32o);
    _ = dg.AIL_sample_user_data(s, 0);
    dg.AIL_set_sample_user_data(s, 0, 0);
    dg.AIL_sample_reverb(s, &f32o, &f32o, &f32o);
    dg.AIL_set_sample_reverb(s, 1, 0.5, 0.1);
    dg.AIL_set_sample_loop_block(s, 0, -1);
    dg.AIL_set_sample_adpcm_block_size(s, 512);
    _ = dg.AIL_sample_buffer_ready(s);
    _ = dg.AIL_sample_buffer_info(s, 0, &u32o, &u32o, &i32o, &i32o);
    _ = dg.AIL_register_EOB_callback(s, null);
    _ = dg.AIL_register_SOB_callback(s, null);
    _ = dg.AIL_register_EOS_callback(s, null);
    _ = dg.AIL_set_sample_processor(s, 0, null);
    dg.AIL_start_sample(s);
    dg.AIL_pause_sample(s);
    dg.AIL_resume_sample(s);
    dg.AIL_stop_sample(s);
    dg.AIL_end_sample(s);
    dg.AIL_set_sample_address(s, sc(), 0);
    // Both take the complete WAV image built above, so a 0 here means the load
    // failed and the calls that follow would run against an empty sample.
    try testing.expectEqual(@as(i32, 1), dg.AIL_set_sample_file(s, @ptrCast(wav.ptr), -1));
    try testing.expectEqual(@as(i32, 1), dg.AIL_set_named_sample_file(s, "wav", @ptrCast(wav.ptr), @intCast(wav.len), 0));
    _ = dg.AIL_load_sample_buffer(s, 0, sc(), 0);
    flt.AIL_filter_sample_attribute(s, "Cutoff", sc());
    flt.AIL_set_filter_sample_preference(s, "Cutoff", sc());

    // Filter-level (real filter handle).
    resetEnumerators();
    flt.AIL_filter_attribute(filt, "Cutoff", sc());
    flt.AIL_set_filter_attribute(filt, "Cutoff", sc());
    flt.AIL_set_filter_preference(filt, "Cutoff", sc());
    _ = flt.AIL_enumerate_filter_attributes(filt, &next, &namep);
    next = null;
    _ = flt.AIL_enumerate_filter_sample_attributes(filt, &next, &namep);
    flt.AIL_set_sample_filter(s, filt, 0);
    flt.AIL_close_filter(filt);
    next = null;
    _ = flt.AIL_enumerate_filters(&next, &prov, &namep);

    // Allocators / misc.
    const m = mem.AIL_mem_alloc_lock(16);
    if (m) |mp| mem.AIL_mem_free_lock(mp);
    _ = mem.AIL_mem_use_malloc(null);
    _ = mem.AIL_mem_use_free(null);
    mem.AIL_set_mem_callbacks(null, null);
    // Dropping this handle on the floor leaked a driver-owned Sample per run;
    // assert the allocation happened and hand it back.
    const fs = dg.AIL_allocate_file_sample(drv, @ptrCast(wav.ptr), 0) orelse return error.NoFileSample;
    try testing.expect(fs.is_initialized);
    fs.deinit();

    // WAV info / encoders.
    var info: openmiles.AILSOUNDINFO = undefined;
    // The image above was written by buildWavFromPcm, so every field the
    // header carries is known: an unparsed header reads as zeroes and would
    // pass a bare "did not crash" check.
    try testing.expectEqual(@as(i32, 1), dg.AIL_WAV_info(@ptrCast(wav.ptr), &info));
    try testing.expectEqual(@as(u32, 8000), info.rate);
    try testing.expectEqual(@as(i32, 16), info.bits);
    try testing.expectEqual(@as(i32, 1), info.channels);
    try testing.expectEqual(@as(u32, pcm.len), info.data_len);
    info = .{ .format = 0, .data_ptr = @ptrCast(&pcm), .data_len = pcm.len, .rate = 8000, .bits = 16, .channels = 1, .samples = 0, .block_size = 0, .initial_ptr = null };
    var outp: *anyopaque = undefined;
    if (dg.AIL_compress_ADPCM(&info, &outp, &u32o) != 0) mem.AIL_mem_free_lock(outp);
    if (dg.AIL_decompress_ADPCM(&info, &outp, &u32o) != 0) mem.AIL_mem_free_lock(outp);

    // Wave synth.
    const synth = dg.AIL_create_wave_synthesizer(drv, null, null, 0);
    if (synth) |sy| dg.AIL_destroy_wave_synthesizer(sy);

    _ = dg.AIL_set_sample_processor(s, 1, null);
}

test "coverage: 3d.zig exports" {
    resetEnumerators();
    const drv = try openmiles.DigitalDriver.init(alloc, 44100, 16, 2);
    defer drv.deinit();
    const dp: *anyopaque = @ptrCast(drv); // our 3D provider handle IS the driver
    // A real WAV image for the size-less set_3D_sample_file (it reads up to the
    // streaming sentinel from the pointer, so a tiny scratch would overread).
    const pcm3: [64]u8 align(2) = @splat(0);
    const wav3 = try openmiles.buildWavFromPcm(alloc, &pcm3, 1, 8000, 16);
    defer alloc.free(wav3);

    _ = td.AIL_enumerate_3D_providers(&next, &prov, &namep);
    _ = td.AIL_open_3D_provider(dp);
    td.AIL_close_3D_provider(dp);
    const lis = td.AIL_open_3D_listener(dp);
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
    // the 1.0 default, so the value must be read back as 0.0.
    try testing.expectEqual(@as(f32, 0.0), td.AIL_3D_distance_factor(null));
    try testing.expectEqual(@as(f32, 0.0), td.AIL_3D_doppler_factor(null));
    try testing.expectEqual(@as(f32, 0.0), td.AIL_3D_rolloff_factor(null));
    _ = td.AIL_active_3D_sample_count(drv);
    td.AIL_3D_provider_attribute(dp, "x", sc());
    var max_samples: i32 = 1;
    td.AIL_3D_provider_attribute(dp, "Maximum supported samples", @ptrCast(&max_samples));
    try testing.expectEqual(td.max_3d_samples, max_samples);
    var eax_env: i32 = 0;
    td.AIL_3D_provider_attribute(dp, "EAX environment selection", @ptrCast(&eax_env));
    try testing.expectEqual(@as(i32, -1), eax_env);
    _ = td.AIL_set_3D_provider_preference(dp, "x", sc());
    next = null;
    _ = td.AIL_enumerate_3D_provider_attributes(dp, &next, &namep);

    // Sample3D object (real handle `s3`).
    const s3 = td.AIL_allocate_3D_sample_handle(drv) orelse return error.No3D;
    defer td.AIL_release_3D_sample_handle(s3);
    _ = td.AIL_set_3D_sample_file(s3, @ptrCast(wav3.ptr));
    td.AIL_set_3D_position(s3, 0, 0, 0);
    td.AIL_set_3D_velocity(s3, 0, 0, 0, 1);
    td.AIL_set_3D_orientation(s3, 0, 0, 1, 0, 1, 0);
    td.AIL_set_3D_velocity_vector(s3, 0, 0, 0);
    td.AIL_set_3D_sample_distances(s3, 100, 1);
    td.AIL_start_3D_sample(s3);
    td.AIL_stop_3D_sample(s3);
    td.AIL_resume_3D_sample(s3);
    td.AIL_end_3D_sample(s3);
    _ = td.AIL_3D_sample_status(s3);
    _ = td.AIL_3D_sample_volume(s3);
    td.AIL_set_3D_sample_volume(s3, 64);
    _ = td.AIL_3D_sample_loop_count(s3);
    td.AIL_set_3D_sample_loop_count(s3, 1);
    _ = td.AIL_3D_sample_playback_rate(s3);
    td.AIL_set_3D_sample_playback_rate(s3, 22050);
    _ = td.AIL_3D_sample_offset(s3);
    td.AIL_set_3D_sample_offset(s3, 0);
    _ = td.AIL_3D_sample_length(s3);
    td.AIL_3D_sample_ms_position(s3, &i32o, &i32o);
    td.AIL_set_3D_sample_ms_position(s3, 0);
    _ = td.AIL_register_3D_EOS_callback(s3, null);
    _ = td.AIL_3D_user_data(s3, 0);
    td.AIL_set_3D_user_data(s3, 0, 0);
    td.AIL_set_3D_sample_loop_block(s3, 0, -1);
    td.AIL_set_3D_sample_cone(s3, 0, 360, 64);
    // The cone is stored in radians and handed back in degrees, so the round
    // trip exercises the conversion on both sides. Distinct angles catch a
    // getter that swapped the two; the volume out-param is 0..127 while the
    // field holds 0..1, so it catches a missing rescale.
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
    td.AIL_auto_update_3D_position(s3, 1);
    td.AIL_update_3D_position(s3, 0.016);
    td.AIL_3D_orientation(s3, &f32o, &f32o, &f32o, &f32o, &f32o, &f32o);
    td.AIL_3D_position(s3, &f32o, &f32o, &f32o);
    td.AIL_3D_velocity(s3, &f32o, &f32o, &f32o);
    td.AIL_3D_sample_distances(@ptrCast(@alignCast(s3)), &f32o, &f32o);
    next = null;
    _ = td.AIL_enumerate_3D_sample_attributes(s3, &next, &namep);
    var sinfo: openmiles.AILSOUNDINFO = .{ .format = 0, .data_ptr = sc(), .data_len = 16, .rate = 8000, .bits = 16, .channels = 1, .samples = 0, .block_size = 0, .initial_ptr = null };
    _ = td.AIL_set_3D_sample_info(s3, &sinfo);
}

test "coverage: stream.zig exports" {
    const drv = try openmiles.DigitalDriver.init(alloc, 44100, 16, 2);
    defer drv.deinit();
    // Null filename + null stream_mem is refused, not a silent empty stream.
    try testing.expectEqual(@as(?*openmiles.Sample, null), st.AIL_open_stream(drv, null, 0));
    try testing.expectEqual(@as(?*openmiles.Sample, null), st.AIL_open_stream(null, null, 0));
    // A missing backing file must also refuse rather than hand back an
    // uninitialized handle callers then start/pause/read position from.
    try testing.expectEqual(@as(?*openmiles.Sample, null), st.AIL_open_stream(drv, "/nonexistent_om_stream.wav", 0));
    const n: ?*openmiles.Sample = null;
    st.AIL_close_stream(n);
    st.AIL_start_stream(n);
    st.AIL_pause_stream(n, 1);
    st.AIL_set_stream_volume(n, 64);
    st.AIL_set_stream_loop_count(n, 1);
    // Null-handle getters have documented SDK sentinels (-1 status/loop/
    // position/service, 0 scalars, null callbacks/processors); discarding
    // them passed a guard that returned 0 for status or crashed on write.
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
    // getters (volume/pan/loop/user-data/reverb are stored fields; a setter
    // wired to the wrong field or a no-op passed the null-only version).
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
    // Every one of these is a null handle, so each must answer with the value
    // its SDK signature promises instead of writing through the handle; a
    // dropped guard here would read through null and take the test binary down
    // rather than fail an assertion, so the return values are what is checked.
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
    // load_mem with a too-short/garbage buffer (no driver open) -> null, and
    // the same buffer with a stated length is rejected on its content rather
    // than accepted as silence.
    try testing.expectEqual(@as(?*openmiles.Sample, null), qk.AIL_quick_load_mem(sc(), 0));
    try testing.expectEqual(@as(?*openmiles.Sample, null), qk.AIL_quick_load_mem(sc(), 16));
}

test "coverage: redbook.zig exports" {
    // Redbook.init only fails on allocation failure, so a null here means the
    // allocator is broken; a bare `return` would report a green run with every
    // redbook export below untested.
    const h = rb.AIL_redbook_open_drive(0) orelse return error.NoRedbook;
    defer rb.AIL_redbook_close(h);
    _ = rb.AIL_redbook_play(h, 1, 2);
    _ = rb.AIL_redbook_stop(h);
    _ = rb.AIL_redbook_pause(h);
    _ = rb.AIL_redbook_resume(h);
    _ = rb.AIL_redbook_status(h);
    _ = rb.AIL_redbook_tracks(h);
    rb.AIL_redbook_eject(h);
    rb.AIL_redbook_retract(h);
    _ = rb.AIL_redbook_id(h);
    _ = rb.AIL_redbook_position(h);
    _ = rb.AIL_redbook_track(h);
    // Track info has no drive to read, so both out-params must be zeroed
    // rather than left holding whatever the caller had in them.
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
    const h2 = rb.AIL_redbook_open(0);
    if (h2) |hh| {
        defer rb.AIL_redbook_close(hh);
        try testing.expectEqual(@as(u32, 0), rb.AIL_redbook_status(hh));
        try testing.expectEqual(@as(u32, 0), rb.AIL_redbook_tracks(hh));
        try testing.expectEqual(@as(u32, 0), rb.AIL_redbook_position(hh));
        // The null-handle path reports the error status and zero counts rather
        // than dereferencing the missing drive.
        try testing.expectEqual(openmiles.redbook_status_error, rb.AIL_redbook_status(null));
        try testing.expectEqual(@as(u32, 0), rb.AIL_redbook_tracks(null));
        try testing.expectEqual(@as(i32, 0), rb.AIL_redbook_set_volume(null, 64));
    }
}

test "coverage: timer.zig exports" {
    const t = tm.AIL_register_timer(dummyTimerCb) orelse return error.NoTimer;
    const tt: *openmiles.Timer = @ptrCast(@alignCast(t));
    // Period conversions pinned exactly: frequency 60 Hz -> 1e6/60 us,
    // period verbatim, PIT divisor 1 -> 1e6/1193180 us (truncates to 0, then
    // the engine floor of 1 us applies). A swapped conversion (e.g. freq
    // treated as period) passed the discard version.
    tm.AIL_set_timer_frequency(tt, 60);
    try testing.expectEqual(@as(u32, 1_000_000 / 60), tt.getPeriodUs());
    tm.AIL_set_timer_frequency(tt, 0);
    try testing.expectEqual(@as(u32, 1_000_000 / 60), tt.getPeriodUs());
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
    // A missing file is the negative path every one of these has to answer
    // without inventing a result: size 0, read null, write into a directory
    // that does not exist -> 0 with a named file error. Asserting that is the
    // point of the call; discarding the return leaves the guards unverified.
    _ = fl.AIL_file_error();
    try testing.expectEqual(@as(u32, 0), fl.AIL_file_size("/nonexistent_om_test"));
    try testing.expect(fl.AIL_file_type(sc(), 16) == 0); // all-zero scratch: unknown
    try testing.expect(fl.AIL_file_read("/nonexistent_om_test", null) == null);
    // Bytes this test owns, not the shared scratch buffer: the read-back below
    // can only be compared against a pattern no other test can overwrite. A
    // var, because AIL_file_write takes the `void FAR *` mss.h declares and a
    // @ptrCast off a const pointer to it does not compile.
    var payload = [_]u8{ 0xDE, 0xAD, 0xBE, 0xEF };
    try testing.expectEqual(@as(i32, 1), fl.AIL_file_write("om_cov_test.bin", &payload, payload.len));
    try testing.expectEqual(@as(u32, payload.len), fl.AIL_file_size("om_cov_test.bin"));
    // The read-back path: the file just written must hand back its own bytes.
    // Without the comparison a read that returned a short, empty, or stale
    // buffer would still pass, and AIL_file_type/ailFileRead consumers would
    // parse whatever came back.
    const read_back = fl.AIL_file_read("om_cov_test.bin", null) orelse return error.NoReadBack;
    defer mem.AIL_mem_free_lock(read_back);
    try testing.expectEqualSlices(u8, &payload, @as([*]const u8, @ptrCast(read_back))[0..payload.len]);
    // A write into a nonexistent directory is the one failure that must leave a
    // message behind: a bare 0 with "No error" leaves the caller no way to tell
    // a missing directory from a full disk.
    try testing.expectEqual(@as(i32, 0), fl.AIL_file_write("om_cov_missing_dir/x.bin", &payload, payload.len));
    try testing.expect(!std.mem.eql(u8, "No error", std.mem.span(fl.AIL_file_error())));
    defer std.Io.Dir.cwd().deleteFile(openmiles.io, "om_cov_test.bin") catch {};
    fl.AIL_set_file_callbacks(null, null, null, null);
    fl.AIL_set_file_async_callbacks(null, null, null, null, null);

    // input: device-less; open may fail gracefully.
    const ip = inp.AIL_open_input(sc());
    if (ip) |p| {
        const ipt: *openmiles.Input = @ptrCast(@alignCast(p));
        _ = inp.AIL_set_input_state(ipt, 0);
        _ = inp.AIL_input_info(ipt);
        inp.AIL_close_input(ipt);
    }
}

test "coverage: midi.zig exports" {
    const mdi = md.AIL_open_midi_driver(0) orelse return error.NoMidiDriver;
    defer md.AIL_close_midi_driver(mdi);
    const mp: *anyopaque = @ptrCast(mdi);
    _ = md.AIL_open_XMIDI_driver(0);
    const seq = md.AIL_allocate_sequence_handle(mdi) orelse return error.NoSequence;
    defer md.AIL_release_sequence_handle(seq);

    // A loadable SMF: format 0, one track, 96 ticks per quarter, holding a
    // tempo, a note-on/note-off pair and the end-of-track marker. An
    // end-of-track-only track parses to zero messages, and tml_load reports
    // that as a load failure, so the track has to carry real events for
    // init_sequence to succeed. The size-less ABI also needs a real declared
    // length here: 14 + 8 + 16 bytes.
    const smf = [_]u8{
        'M', 'T', 'h', 'd', 0, 0, 0, 6, // MThd, 6-byte header
        0, 0, 0, 1, 0, 0x60, // format 0, 1 track, division 96
        'M', 'T', 'r', 'k', 0, 0, 0, 16, // MTrk, 16 bytes of events
        0, 0xFF, 0x51, 0x03, 0x07, 0xA1, 0x20, // tempo 500000 us/quarter
        0, 0x90, 0x3C, 0x64, // note on, channel 0, C4
        0x60, 0x80, 0x3C, 0x40, // +96 ticks, note off C4
        0, 0xFF, 0x2F, 0, // end of track
    };
    // The SMF above is loadable, so init must report success: a bare 0
    // (unrecognized image, or a load failure) would leave every sequence call
    // below running against an empty sequence and still pass.
    try testing.expectEqual(@as(i32, 1), md.AIL_init_sequence(seq, @ptrCast(@constCast(&smf)), 0));

    md.AIL_start_sequence(seq);
    md.AIL_pause_sequence(seq);
    md.AIL_resume_sequence(seq);
    md.AIL_stop_sequence(seq);
    md.AIL_end_sequence(seq);
    _ = md.AIL_sequence_status(seq);
    md.AIL_set_sequence_volume(seq, 64, 0);
    md.AIL_set_sequence_loop_count(seq, 1);
    md.AIL_sequence_ms_position(seq, &i32o, &i32o);
    md.AIL_set_sequence_ms_position(seq, 0);
    _ = md.AIL_sequence_loop_count(seq);
    _ = md.AIL_sequence_volume(seq);
    _ = md.AIL_sequence_tempo(seq);
    md.AIL_set_sequence_tempo(seq, 120, 0);
    _ = md.AIL_active_sequence_count(mp);
    md.AIL_sequence_position(seq, &i32o, &i32o);
    _ = md.AIL_sequence_user_data(seq, 0);
    md.AIL_set_sequence_user_data(seq, 0, 0);
    _ = md.AIL_true_sequence_channel(seq, 0);
    md.AIL_map_sequence_channel(seq, 0, 1);
    _ = md.AIL_register_sequence_callback(seq, null);
    _ = md.AIL_XMIDI_master_volume(mdi);
    md.AIL_set_XMIDI_master_volume(mdi, 64);
    _ = md.AIL_channel_notes(seq, 0);
    _ = md.AIL_controller_value(seq, 0, 7);
    md.AIL_send_channel_voice_message(mdi, seq, 0x90, 60, 64);
    md.AIL_send_sysex_message(mdi, sc());
    _ = md.AIL_lock_channel(mdi);
    md.AIL_release_channel(mdi, 0);
    _ = md.AIL_register_beat_callback(seq, null);
    _ = md.AIL_register_event_callback(mdi, null);
    _ = md.AIL_register_prefix_callback(seq, null);
    _ = md.AIL_register_trigger_callback(seq, null);
    _ = md.AIL_register_timbre_callback(mdi, null);
    md.AIL_branch_index(seq, 0);
    md.AIL_register_ICA_array(seq, sc());

    // Driver-handle legacy / conversion.
    _ = md.AIL_MIDI_handle_release(mp);
    _ = md.AIL_MIDI_handle_reacquire(mp);
    var hmo: *anyopaque = undefined;
    _ = md.AIL_midiOutOpen(mp, &hmo, 0);
    md.AIL_midiOutClose(mp);
    var out_len: u32 = scratch.len;
    var xmi_out: ?*anyopaque = null;
    try testing.expectEqual(@as(i32, 1), md.AIL_MIDI_to_XMI(@ptrCast(@constCast(&smf)), smf.len, &xmi_out, &out_len, 0));
    // The conversion is a verbatim copy, so the reported size and the bytes
    // themselves are both known: a truncation or a null output would otherwise
    // go unnoticed.
    try testing.expectEqual(@as(u32, smf.len), out_len);
    try testing.expect(xmi_out != null);
    try testing.expectEqualSlices(u8, &smf, @as([*]const u8, @ptrCast(xmi_out.?))[0..smf.len]);
    freeLock(xmi_out);
    var lst: ?*anyopaque = null;
    var lsz: u32 = 0;
    // The listing is built from the header: format 0, one track, 96 ticks per
    // quarter note, all three of which are spelled out in the SMF above.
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
    // Every load takes the driver first, so a null handle is refused before the
    // file is touched: the loader never reports a bank it cannot own.
    try testing.expectEqual(@as(?*anyopaque, null), dl.AIL_DLS_load_file(nd, "/nonexistent", 0));
    try testing.expectEqual(@as(?*anyopaque, null), dl.AIL_DLS_load_memory(nd, sc(), 0));
    try testing.expectEqual(@as(?*anyopaque, null), dl.DLSLoadFile(nd, "/nonexistent", 0));
    try testing.expectEqual(@as(?*anyopaque, null), dl.DLSLoadMemFile(nd, sc(), 0));
    // The reverb out-params are the caller's to fill; with no driver they must
    // be left exactly as they were rather than zeroed or written through null.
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
    _ = dl.AIL_DLS_open(null, null, null, 44100, 16, 2, 0);
    dl.AIL_DLS_close(nd, 0);
    try testing.expectEqual(@as(?*anyopaque, null), dl.AIL_set_DLS_processor(nd, 0, null));
    dl.DLSClose(nd, sc());
    dl.DLSCompactMemory(nd);
    dl.DLSGetInfo(nd, sc(), @ptrCast(@alignCast(sc())));
    _ = dl.DLSMSSOpen(null, null, null, 44100, 16, 2, 0);
    _ = dl.DLSMSSGetCPU(nd);
    dl.DLSSetAttribute(nd, "Cutoff", sc());
    dl.DLSUnloadAll(nd);
    dl.DLSUnloadFile(nd, sc());

    // Buffer-based DLS/XMI container ops (allocate outputs -> free).
    var a: ?*anyopaque = null;
    var b: ?*anyopaque = null;
    var c: ?*anyopaque = null;
    // A buffer with no DLS or XMI in it reports failure with every out-param
    // cleared, so a caller branching on the return cannot be handed a stale
    // pointer or a length from a previous call.
    a = @ptrFromInt(1);
    b = @ptrFromInt(1);
    u32o = 0xDEAD_BEEF;
    try testing.expectEqual(@as(i32, 0), dl.AIL_find_DLS(sc(), 16, &a, &u32o, &b, &u32o));
    try testing.expectEqual(@as(?*anyopaque, null), a);
    try testing.expectEqual(@as(?*anyopaque, null), b);
    try testing.expectEqual(@as(u32, 0), u32o);
    a = null;
    b = null;
    if (dl.AIL_extract_DLS(sc(), 16, &a, &u32o, &b, &u32o, null) != 0) {
        freeLock(a);
        freeLock(b);
    }
    c = null;
    if (dl.AIL_merge_DLS_with_XMI(sc(), sc(), &c, &u32o) != 0) freeLock(c);
    c = null;
    if (dl.AIL_list_DLS(sc(), &c, &u32o, 0, null) != 0) freeLock(c);
    c = null;
    if (dl.AIL_filter_DLS_with_XMI(sc(), sc(), &c, &u32o, 0, null) != 0) freeLock(c);
    c = null;
    if (dl.AIL_compress_DLS(sc(), "raw", &c, &u32o, null) != 0) freeLock(c);
}

test "coverage: rib.zig exports" {
    const np: ?*openmiles.Provider = null;
    // Null provider: every query answers its empty value and every mutator is
    // a no-op; discarding these let a dropped null guard pass until a game
    // dereferenced the handle.
    try testing.expectEqual(@as(i32, 0), rib.RIB_request_interface(np, "ASI codec", 0, sc()));
    _ = rib.RIB_find_files_provider("ASI codec", "x", "x", ".", "x");
    rib.RIB_register_interface(np, "x", 0, sc());
    rib.RIB_unregister_interface(np, "x", 0, sc());
    try testing.expectEqualStrings("No error", std.mem.span(rib.RIB_error()));
    // find_* resolves purely by interface name (findFirstProvider): the
    // startup provider registers "ASI codec" as soon as any earlier test in
    // this binary opens a driver, so the answer is order-dependent. Pin the
    // order-independent contract with an unregistered name instead.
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
    try testing.expectEqual(@as(usize, 0), rib.RIB_provider_system_data(np, 0));
    try testing.expectEqual(@as(usize, 0), rib.RIB_provider_user_data(np, 0));
    try testing.expectEqual(@as(usize, 0), rib.RIB_provider_system_data(np, openmiles.user_data_slots));
    rib.RIB_set_provider_system_data(np, 0, 0);
    rib.RIB_set_provider_user_data(np, 0, 0);
    _ = rib.RIB_find_file_dec_provider("ASI codec", "x", "x", ".", "x");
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
    // In-memory provider image: the temp-image path must create a file, attempt
    // the load (fails on a non-PE payload), and clean the image up.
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
    // Library handle forwards the startup provider; a fresh process's
    // startup provider is created lazily by the first driver open, so before
    // any open it may legitimately be null — pin only that it does not crash
    // and returns the same value on a repeat call (no fresh provider per
    // call). Scanning "." (no .asi plugins in cwd) registers 0 and never a
    // negative; main_test pins the positive plugin-scan path.
    try testing.expectEqual(rib.RIB_provider_library_handle(), rib.RIB_provider_library_handle());
    try testing.expectEqual(@as(i32, 0), rib.RIB_load_application_providers("."));
}

fn dg_request_eob() void {
    const n: ?*openmiles.Sample = null;
    rib.AIL_request_EOB_ASI_reset(n, 0, 0);
}

test "coverage: lifecycle / driver open-close exports" {
    // Digital driver open/close + sample handle alloc/release. openDigitalDriver
    // only fails on an engine init failure, and both handles below only fail on
    // allocation, so a null here is a real defect: swallowing it would report a
    // green run with the whole open/close pair untested.
    const drv = dg.AIL_open_digital_driver(44100, 16, 2, 0) orelse return error.NoDriver;
    const sh = dg.AIL_allocate_sample_handle(drv) orelse return error.NoSample;
    dg.AIL_release_sample_handle(sh);
    dg.AIL_close_digital_driver(drv);

    // waveOut wrappers: MMSYSERR_NOERROR (0) and the driver out-param filled.
    // Discarding both let a waveOutOpen that returned an error code (or never
    // wrote the handle) pass; the close below then closed nothing.
    var wdrv: ?*openmiles.DigitalDriver = null;
    try testing.expectEqual(@as(u32, 0), dg.AIL_waveOutOpen(&wdrv, null, 0, null));
    try testing.expect(wdrv != null);
    if (wdrv) |w| dg.AIL_waveOutClose(w);

    // WAV file write (relative scratch path; "/tmp" is not writable on Windows).
    // 8 zero bytes at DIG_F 1 (16-bit mono); success is the documented 1 and
    // the bytes on disk must be a RIFF/WAVE header, not a gap.
    const wbytes = [_]u8{ 0, 0, 0, 0, 0, 0, 0, 0 };
    try testing.expectEqual(@as(i32, 1), dg.AIL_WAV_file_write("om_cov.wav", @ptrCast(@constCast(&wbytes)), wbytes.len, 44100, 1));
    defer std.Io.Dir.cwd().deleteFile(openmiles.io, "om_cov.wav") catch {};
    {
        var hdr: [4]u8 = undefined;
        const f = std.Io.Dir.cwd().openFile(openmiles.io, "om_cov.wav", .{}) catch return error.NoWavWritten;
        defer f.close(openmiles.io);
        const n = f.readPositionalAll(openmiles.io, &hdr, 0) catch return error.NoWavWritten;
        try testing.expectEqual(@as(usize, 4), n);
        try testing.expectEqualStrings("RIFF", &hdr);
    }
    // Invalid rate is refused (0) before any file is created.
    try testing.expectEqual(@as(i32, 0), dg.AIL_WAV_file_write("om_cov.wav", @ptrCast(@constCast(&wbytes)), wbytes.len, 0, 1));

    // XMIDI driver close (open covered in midi test).
    const xm = md.AIL_open_XMIDI_driver(0);
    if (xm) |x| md.AIL_close_XMIDI_driver(x);

    // Quick API lifecycle + file loads (nonexistent -> graceful null). The
    // startup is void; a load of a missing file must answer null rather than
    // a handle holding silence callers cannot tell apart from audio.
    qk.AIL_quick_startup(1, 0, 44100, 16, 2);
    try testing.expectEqual(@as(?*openmiles.Sample, null), qk.AIL_quick_load("/nonexistent_om"));
    try testing.expectEqual(@as(?*openmiles.Sample, null), qk.AIL_quick_load_and_play("/nonexistent_om", 1, 0));
    qk.AIL_quick_shutdown();

    // DllMain (DLL_PROCESS_ATTACH = 1).
    var hinst: u8 = 0;
    _ = @import("main.zig").DllMain(@ptrCast(&hinst), 1, null);

    // Variadic C exports.
    AIL_debug_printf("coverage %d", @as(c_int, 1));
    // AIL_sprintf carries no length (the SDK signature), and the C
    // implementation bounds the write at 4096 bytes, so the destination has to
    // be that large; a short buffer here would overrun the stack frame.
    var sbuf: [4096]u8 = undefined;
    const formatted = AIL_sprintf(@ptrCast(&sbuf), "v=%d", @as(c_int, 7));
    try testing.expectEqualStrings("v=7", std.mem.span(formatted));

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

    // Unified 3D on the sample.
    v7.AIL_set_sample_3D_position(s, 1, 2, 3);
    v7.AIL_set_sample_3D_velocity(s, 0, 0, 0, 1);
    v7.AIL_set_sample_3D_velocity_vector(s, 0, 0, 0);
    v7.AIL_set_sample_3D_orientation(s, 0, 0, 1, 0, 1, 0);
    v7.AIL_set_sample_3D_cone(s, 0, 360, 0.5);
    v7.AIL_set_sample_3D_distances(s, 100, 1, 0);
    v7.AIL_update_sample_3D_position(s, 0.016);
    _ = v7.AIL_sample_3D_position(s, &f32o, &f32o, &f32o);
    v7.AIL_sample_3D_velocity(s, &f32o, &f32o, &f32o);
    v7.AIL_sample_3D_orientation(s, &f32o, &f32o, &f32o, &f32o, &f32o, &f32o);
    v7.AIL_sample_3D_cone(s, &f32o, &f32o, &f32o);
    v7.AIL_sample_3D_distances(s, &f32o, &f32o, &i32o);

    // Unified volume / pan / reverb / low-pass.
    v7.AIL_set_sample_volume_levels(s, 0.8, 0.6);
    v7.AIL_sample_volume_levels(s, &f32o, &f32o);
    v7.AIL_sample_volume_pan(s, &f32o, &f32o);
    v7.AIL_set_sample_low_pass_cut_off(s, 0, 8000);
    _ = v7.AIL_sample_low_pass_cut_off(s, 0);
    // A normalized cutoff in range reads back verbatim, so a setter that drops
    // the value or a getter that answers a constant fails here rather than at
    // the next call site. 8000 above is out of the 0..1 range and pins to fully
    // open, which is a separate rule and left to the engine tests.
    v7.AIL_set_sample_low_pass_cut_off(s, 0, 0.25);
    try testing.expectApproxEqAbs(@as(f32, 0.25), v7.AIL_sample_low_pass_cut_off(s, 0), 1e-6);
    // Reverb is stored verbatim (the engine is driven with a clamped wet, but
    // the getter returns what the app set), so dry and wet come back unchanged
    // and independently. One out-param for both would hide a swap.
    v7.AIL_set_sample_reverb_levels(s, 0.7, 0.3);
    var dry_lvl: f32 = 0;
    var wet_lvl: f32 = 0;
    v7.AIL_sample_reverb_levels(s, &dry_lvl, &wet_lvl);
    try testing.expectApproxEqAbs(@as(f32, 0.7), dry_lvl, 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.3), wet_lvl, 1e-6);
    var si: openmiles.AILSOUNDINFO = .{ .format = 0, .data_ptr = sc(), .data_len = 16, .rate = 8000, .bits = 16, .channels = 1, .samples = 0, .block_size = 0, .initial_ptr = null };
    _ = v7.AIL_set_sample_info(s, &si);
    v7.AIL_set_sample_obstruction(s, 0.5);
    try testing.expectApproxEqAbs(@as(f32, 0.5), v7.AIL_sample_obstruction(s), 1e-6);
    v7.AIL_set_sample_occlusion(s, 0.25);
    try testing.expectApproxEqAbs(@as(f32, 0.25), v7.AIL_sample_occlusion(s), 1e-6);
    v7.AIL_set_sample_exclusion(s, 0.75);
    try testing.expectApproxEqAbs(@as(f32, 0.75), v7.AIL_sample_exclusion(s), 1e-6);
    // Distinct values on the three setters: read each one back and a getter
    // wired to a neighbour's field shows up as a cross-check failure.

    // Listener + master + room.
    v7.AIL_listener_3D_position(drv, &f32o, &f32o, &f32o);
    v7.AIL_listener_3D_velocity(drv, &f32o, &f32o, &f32o);
    v7.AIL_listener_3D_orientation(drv, &f32o, &f32o, &f32o, &f32o, &f32o, &f32o);
    v7.AIL_set_listener_3D_velocity_vector(drv, 0, 0, 0);
    v7.AIL_update_listener_3D_position(drv, 0.016);
    _ = v7.AIL_digital_master_volume_level(drv);
    v7.AIL_set_digital_master_volume_level(drv, 0.9);
    v7.AIL_set_digital_master_reverb(drv, 0, 1.0, 0.02, 0.5);
    v7.AIL_digital_master_reverb(drv, 0, &f32o, &f32o, &f32o);
    v7.AIL_set_digital_master_reverb_levels(drv, 0, 0.8, 0.2);
    v7.AIL_digital_master_reverb_levels(drv, 0, &f32o, &f32o);
    v7.AIL_set_room_type(drv, 0, 3);
    _ = v7.AIL_room_type(drv, 0);

    // Redbook + quick + bridges + stubs.
    const h = rb.AIL_redbook_open_drive(0);
    if (h) |hh| {
        _ = v7.AIL_redbook_set_volume_level(hh, 0.5);
        _ = v7.AIL_redbook_volume_level(hh);
        rb.AIL_redbook_close(hh);
    }
    v7.AIL_quick_set_low_pass_cut_off(s, 0, 8000);
    v7.AIL_quick_set_reverb_levels(s, 0.7, 0.3);
    _ = v7.AIL_stream_sample_handle(s);
    _ = v7.AIL_DLS_sample_handle(null);
    _ = v7.AIL_find_filter("x", &prov);
    _ = v7.AIL_background_CPU_percent();
    _ = v7.AIL_sample_processor(s, 0);
    _ = v7.AIL_digital_driver_processor(drv, 0);
    v7.AIL_sample_stage_attribute(s, "x", sc());
    v7.AIL_set_sample_stage_preference(s, "x", sc());
    _ = v7.AIL_enumerate_sample_stage_attributes(s, &next, sc());
    v7.AIL_sample_channel_levels(s, null, null, &f32o, 0);
    v7.AIL_set_sample_channel_levels(s, null, null, &f32o, 0);
    _ = v7.AIL_listener_relative_receiver_array(drv, &i32o);
    v7.AIL_set_listener_relative_receiver_array(drv, null, 0);
    _ = v7.AIL_speaker_configuration(drv, &i32o, &i32o, &f32o, sc());
    v7.AIL_set_speaker_configuration(drv, null, 2, 1);
    _ = v7.AIL_speaker_reverb_levels(drv, null, null, null);
    v7.AIL_set_speaker_reverb_levels(drv, &f32o, &f32o, null, 0);
    _ = v7.AIL_calculate_3D_channel_levels(drv, &f32o, sc(), sc(), sc(), sc(), 0, 0, 0, 0, 0, sc(), sc(), sc(), 1, sc(), &f32o);
    _ = v7.AIL_digital_output_filter(drv);
    v7.AIL_output_filter_driver_attribute(null, "x", sc());
    v7.AIL_set_output_filter_driver_preference(null, "x", sc());
    _ = v7.AIL_enumerate_output_filter_driver_attributes(null, &next, sc());
    _ = v7.AIL_enumerate_output_filter_sample_attributes(null, &next, sc());
    v7.AIL_inspect_MP3(sc(), sc(), 0);
    _ = v7.AIL_enumerate_MP3_frames(sc());
    _ = v7.RIB_load_static_provider_library(null, "x");
    _ = v7.RIB_MAIN(null, "x");
}

test "AIL_destroy_wave_synthesizer releases the device it takes" {
    // The synthesizer is built through the same path a game's DLS device is,
    // and its destroy has to answer the registration the open made: a teardown
    // that only cleared the "current driver" slot left the device, its
    // soundfont borrow and its sequences alive past the close.
    defer openmiles.closeAllDrivers();
    openmiles.setLastMidiDriver(null);
    _ = openmiles.openMidiDriver() orelse return error.NoDriver;
    const before = openmiles.liveMidiDriverCount();
    const synth = openmiles.MidiDriver.init(openmiles.global_allocator) catch return error.NoDriver;
    try testing.expectEqual(before + 1, openmiles.liveMidiDriverCount());
    dg.AIL_destroy_wave_synthesizer(synth);
    try testing.expectEqual(before, openmiles.liveMidiDriverCount());
    try testing.expect(openmiles.lastMidiDriver() == null);
}
