//! Fuzz / robustness suite.
//!
//! Each test drives an API or parser with thousands of pseudo-random and
//! adversarial inputs (truncated headers, lying length fields, huge/zero sizes)
//! from a fixed-seed PRNG so failures reproduce. With safety checks on (the
//! default, or -Dsanitize), out-of-bounds access, integer overflow and
//! unreachable panic, so a green run means every fuzzed surface handled the
//! garbage without UB.
//!
//! Pure parsers (slice-bounded) and the streaming source are fuzzed directly;
//! the C-ABI sample/sequence entry points are fuzzed against a device-less
//! engine (miniaudio initializes with "No Device").

const std = @import("std");
const testing = std.testing;
const openmiles = @import("openmiles");
// C-ABI export modules, reachable because the test build shares the openmiles
// module with the api wrappers (see test_root.zig).
const api_digital = @import("api/digital.zig");
const api_memory = @import("api/memory.zig");
const api_redbook = @import("api/redbook.zig");
const api_quick = @import("api/quick.zig");
const api_dls = @import("api/dls.zig");
const api_midi = @import("api/midi.zig");
const api_3d = @import("api/3d.zig");
const api_timer = @import("api/timer.zig");
const api_v8 = @import("api/v8.zig");
const api_v7 = @import("api/v7.zig");
const api_stream = @import("api/stream.zig");
const api_miles = @import("api/miles.zig");

fn freeLock(p: ?*anyopaque) void {
    if (p) |ptr| api_memory.AIL_mem_free_lock(ptr);
}

fn dummyTimerCb(_: u32) callconv(.winapi) void {}

const ITERS = 3000;

fn randBytes(rand: std.Random, buf: []u8, len: usize) []u8 {
    const n = @min(len, buf.len);
    rand.bytes(buf[0..n]);
    return buf[0..n];
}

// --- Pure container/parsers -------------------------------------------------

test "fuzz dls_container.findDls/findXmi/xmiImageSize" {
    var prng = std.Random.DefaultPrng.init(0xC0FFEE01);
    const rand = prng.random();
    var buf: [8192]u8 = undefined;
    var i: usize = 0;
    while (i < ITERS) : (i += 1) {
        const len = rand.intRangeAtMost(usize, 0, buf.len);
        const data = randBytes(rand, &buf, len);
        // Occasionally plant a real signature to exercise the parse branches.
        if (data.len >= 12 and rand.boolean()) {
            const sig = if (rand.boolean()) "RIFF" else "FORM";
            @memcpy(data[0..4], sig);
        }
        _ = openmiles.dls_container.findDls(data);
        _ = openmiles.dls_container.findXmi(data);
        _ = openmiles.dls_container.xmiImageSize(data);
    }
}

test "fuzz xmidiToSmf with random and truncated data" {
    var prng = std.Random.DefaultPrng.init(0xC0FFEE02);
    const rand = prng.random();
    var buf: [4096]u8 = undefined;
    var i: usize = 0;
    while (i < ITERS) : (i += 1) {
        const len = rand.intRangeAtMost(usize, 0, buf.len);
        const data = randBytes(rand, &buf, len);
        if (data.len >= 12 and rand.boolean()) {
            @memcpy(data[0..4], "FORM");
            if (rand.boolean()) @memcpy(data[8..12], "XDIR") else @memcpy(data[8..12], "XMID");
        }
        const seq = rand.intRangeAtMost(usize, 0, 4);
        // May succeed or error; on success the result must be freed (no leak).
        if (openmiles.xmidiToSmf(testing.allocator, data, seq)) |smf| {
            testing.allocator.free(smf);
        } else |_| {}
    }
}

test "fuzz WAV PCM/ADPCM encoders with random params" {
    var prng = std.Random.DefaultPrng.init(0xC0FFEE03);
    const rand = prng.random();
    var pcm: [2048]u8 = undefined;
    var i: usize = 0;
    while (i < ITERS) : (i += 1) {
        const len = rand.intRangeAtMost(usize, 0, pcm.len);
        _ = randBytes(rand, &pcm, len);
        // Adversarial channels/rate (incl. values that overflow naive size math).
        const channels = if (rand.boolean()) rand.intRangeAtMost(u16, 0, 8) else rand.int(u16);
        const rate = if (rand.boolean()) rand.intRangeAtMost(u32, 0, 192000) else rand.int(u32);
        const bits: u16 = if (rand.boolean()) 8 else 16;
        if (openmiles.buildWavFromPcm(testing.allocator, pcm[0..len], channels, rate, bits)) |w| {
            testing.allocator.free(w);
        } else |_| {}

        // ADPCM: pcm reinterpreted as i16 samples; bound total_per_ch to the buffer.
        const ch_a = if (rand.boolean()) rand.intRangeAtMost(u16, 0, 4) else rand.int(u16);
        const samples_i16 = len / 2;
        const max_per_ch = if (ch_a == 0) 0 else samples_i16 / ch_a;
        const total_per_ch = if (max_per_ch == 0) 0 else rand.intRangeAtMost(usize, 0, max_per_ch);
        const pcm16: [*]const i16 = @ptrCast(@alignCast(&pcm));
        if (openmiles.buildAdpcmWav(testing.allocator, pcm16, total_per_ch, ch_a, rate)) |w| {
            testing.allocator.free(w);
        } else |_| {}
    }
}

test "fuzz AIL_compress/decompress_ADPCM with adversarial AILSOUNDINFO" {
    var prng = std.Random.DefaultPrng.init(0xC0FFEE14);
    const rand = prng.random();
    var buf: [2048]u8 = undefined;
    var i: usize = 0;
    while (i < ITERS) : (i += 1) {
        const len = rand.intRangeAtMost(u32, 0, buf.len);
        _ = randBytes(rand, &buf, len);
        // data_len matches the real buffer (the API trusts the ptr/len pair);
        // format/rate/bits/channels are adversarial.
        var info = openmiles.AILSOUNDINFO{
            .format = rand.int(i32),
            .data_ptr = &buf,
            .data_len = len,
            .rate = if (rand.boolean()) rand.intRangeAtMost(u32, 0, 192000) else rand.int(u32),
            .bits = if (rand.boolean()) 16 else rand.int(i32),
            .channels = if (rand.boolean()) rand.intRangeAtMost(i32, 1, 2) else rand.int(i32),
            .samples = rand.int(u32),
            .block_size = rand.int(u32),
            .initial_ptr = null,
        };
        var out: *anyopaque = undefined;
        var osz: u32 = 0;
        if (api_digital.AIL_compress_ADPCM(&info, &out, &osz) != 0) freeLock(out);
        osz = 0;
        // decompress: feed a (sometimes RIFF-headed) buffer back through.
        if (len >= 16 and rand.boolean()) @memcpy(buf[0..4], "RIFF");
        info.data_ptr = &buf;
        info.data_len = len;
        if (api_digital.AIL_decompress_ADPCM(&info, &out, &osz) != 0) freeLock(out);
    }
}

test "lying chunk sizes do not overflow the cursor" {
    // FORM with a 0xFFFFFFFF body size (would overflow `8 + size` on 32-bit).
    var form = [_]u8{ 'F', 'O', 'R', 'M', 0xFF, 0xFF, 0xFF, 0xFF } ++ [_]u8{ 'X', 'D', 'I', 'R' } ++ @as([16]u8, @splat(0));
    const fsz = openmiles.dls_container.xmiImageSize(&form);
    try testing.expect(fsz <= form.len);

    // MThd claiming a huge header length and track count.
    var mthd = [_]u8{ 'M', 'T', 'h', 'd', 0xFF, 0xFF, 0xFF, 0xFF, 0x00, 0x01, 0xFF, 0xFF, 0x01, 0xE0 } ++ @as([16]u8, @splat(0));
    const msz = openmiles.dls_container.xmiImageSize(&mthd);
    try testing.expect(msz <= mthd.len);

    // xmidiToSmf must reject (not hang/crash) a FORM/XDIR with a lying size.
    if (openmiles.xmidiToSmf(testing.allocator, &form, 0)) |smf| {
        testing.allocator.free(smf);
    } else |_| {}

    // xmiImageSizePtr (length-less pointer API) must likewise reject absurd
    // declared extents instead of reading gigabytes past the image.
    const pform: [*]const u8 = @ptrCast(&form);
    try testing.expectEqual(@as(usize, 0), openmiles.dls_container.xmiImageSizePtr(pform));
    const pmthd: [*]const u8 = @ptrCast(&mthd);
    try testing.expectEqual(@as(usize, 0), openmiles.dls_container.xmiImageSizePtr(pmthd));

    // A well-formed XDIR whose CAT group claims an absurd size is rejected too:
    // end lands exactly on the CAT header (all reads stay inside this array).
    var cat_huge = [_]u8{ 'F', 'O', 'R', 'M', 0, 0, 0, 20 } ++ // body 20 -> first group ends at 28
        [_]u8{ 'X', 'D', 'I', 'R' } ++ @as([16]u8, @splat(0)) ++ // pad first group out to offset 28
        [_]u8{ 'C', 'A', 'T', ' ', 0xFF, 0xFF, 0xFF, 0xFF } ++ // claimed CAT body: absurd
        [_]u8{ 'X', 'M', 'I', 'D' };
    try testing.expectEqual(@as(usize, 0), openmiles.dls_container.xmiImageSizePtr(@ptrCast(&cat_huge)));

    // Pointer SMF walker: a non-MTrk first chunk measures no image, so it
    // answers 0 like smfImageSize, not the header extent. Two tracks declared;
    // first chunk name is wrong.
    var bad_track = [_]u8{
        'M', 'T', 'h', 'd', 0, 0, 0, 6, 0, 1, 0, 2, 0x01, 0xE0, //
        'X', 'X', 'X', 'X', 0, 0, 0, 4, 1, 2, 3, 4,
    };
    try testing.expectEqual(@as(usize, 0), openmiles.dls_container.xmiImageSize(&bad_track));
    try testing.expectEqual(@as(usize, 0), openmiles.dls_container.xmiImageSizePtr(@ptrCast(&bad_track)));
}

// --- Double-buffer streaming source ----------------------------------------

test "fuzz StreamSource random feeds and reads" {
    var prng = std.Random.DefaultPrng.init(0xC0FFEE04);
    const rand = prng.random();
    var src_buf: [4096]u8 = undefined;
    rand.bytes(&src_buf);
    var out: [2048]u8 = undefined;

    var trial: usize = 0;
    while (trial < 200) : (trial += 1) {
        const bits: u16 = if (rand.boolean()) 8 else 16;
        const channels = rand.intRangeAtMost(u16, 1, 2);
        var ss: openmiles.StreamSource = undefined;
        try ss.init(bits, channels, rand.intRangeAtMost(u32, 1, 96000), null, null);
        defer ss.deinit();

        var step: usize = 0;
        while (step < 30) : (step += 1) {
            switch (rand.intRangeAtMost(u8, 0, 3)) {
                0 => {
                    const idx = rand.intRangeAtMost(usize, 0, 3); // includes out-of-range >1
                    const off = rand.intRangeAtMost(usize, 0, src_buf.len);
                    const blen = rand.intRangeAtMost(usize, 0, src_buf.len - off);
                    _ = ss.loadBuffer(idx, src_buf[off..].ptr, blen);
                },
                1 => {
                    const want = rand.intRangeAtMost(u64, 0, out.len / 4);
                    var read: u64 = 0;
                    _ = openmiles.ma.ma_data_source_read_pcm_frames(&ss.base, &out, want, &read);
                },
                2 => _ = ss.bufferReady(),
                3 => {
                    var a: u32 = 0;
                    var b: u32 = 0;
                    var c: u32 = 0;
                    var d: u32 = 0;
                    ss.bufferInfo(&a, &b, &c, &d);
                },
                else => unreachable,
            }
        }
    }
}

// --- C-ABI sample/sequence entry points (device-less engine) ---------------

test "fuzz AIL sample buffer/address APIs with garbage" {
    var prng = std.Random.DefaultPrng.init(0xC0FFEE05);
    const rand = prng.random();
    const driver = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer driver.deinit();

    var buf: [2048]u8 = undefined;
    var i: usize = 0;
    while (i < 400) : (i += 1) {
        const s = openmiles.Sample.init(driver) catch continue;
        defer s.deinit();
        const len = rand.intRangeAtMost(usize, 0, buf.len);
        _ = randBytes(rand, &buf, len);

        // Random raw PCM format then feed buffers (exercises StreamSource path).
        s.setType(rand.intRangeAtMost(u32, 0, 3), 0);
        const nbuf = rand.intRangeAtMost(usize, 0, 3);
        var k: usize = 0;
        while (k < nbuf) : (k += 1) {
            s.loadStreamBuffer(rand.intRangeAtMost(usize, 0, 1), &buf, @intCast(len)) catch {};
        }
        // Also exercise the whole-image decode path with garbage.
        if (len > 0) s.setAddress(&buf, @intCast(len)) catch {};
        _ = s.status();
    }
}

const adv_i32 = [_]i32{ std.math.minInt(i32), -1_000_000, -1, 0, 1, 127, 44100, 1_000_000, std.math.maxInt(i32) };
const adv_f32 = [_]f32{ std.math.nan(f32), std.math.inf(f32), -std.math.inf(f32), -1.0e30, -1.0, 0.0, 1.0e-30, 1.0, 1.0e30 };

test "fuzz Sample scalar setters with adversarial values" {
    var prng = std.Random.DefaultPrng.init(0xC0FFEE07);
    const rand = prng.random();
    const driver = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer driver.deinit();

    // A small valid 16-bit mono WAV so the sample is fully initialized.
    const pcm: [256]u8 = @splat(0);
    const wav = try openmiles.buildWavFromPcm(testing.allocator, &pcm, 1, 8000, 16);
    defer testing.allocator.free(wav);

    var i: usize = 0;
    while (i < ITERS) : (i += 1) {
        const s = openmiles.Sample.init(driver) catch continue;
        defer s.deinit();
        s.loadFromMemory(wav, false) catch continue;

        const iv = adv_i32[rand.intRangeLessThan(usize, 0, adv_i32.len)];
        const f1 = adv_f32[rand.intRangeLessThan(usize, 0, adv_f32.len)];
        const f2 = adv_f32[rand.intRangeLessThan(usize, 0, adv_f32.len)];
        const f3 = adv_f32[rand.intRangeLessThan(usize, 0, adv_f32.len)];
        switch (rand.intRangeAtMost(u8, 0, 7)) {
            0 => s.setVolume(iv),
            1 => s.setPan(iv),
            2 => s.setPlaybackRate(iv),
            3 => s.setLoopCount(iv),
            4 => s.setMsPosition(iv),
            5 => s.setPosition(@bitCast(iv)),
            6 => s.setLoopBlock(iv, adv_i32[rand.intRangeLessThan(usize, 0, adv_i32.len)]),
            7 => s.setReverb(f1, f2, f3),
            else => unreachable,
        }
    }
}

test "fuzz lifecycle (startup/shutdown/close/unload) with adversarial args" {
    var prng = std.Random.DefaultPrng.init(0xC0FFEE62);
    const rand = prng.random();

    var i: usize = 0;
    while (i < 64) : (i += 1) {
        // Paired quick start/shutdown with adversarial format args (0 rate/bits/
        // channels must not divide-by-zero or crash the device setup).
        const rate: u32 = @bitCast(adv_i32[rand.intRangeLessThan(usize, 0, adv_i32.len)]);
        const bits = adv_i32[rand.intRangeLessThan(usize, 0, adv_i32.len)];
        const ch = adv_i32[rand.intRangeLessThan(usize, 0, adv_i32.len)];
        api_quick.AIL_quick_startup(@intFromBool(rand.boolean()), @intFromBool(rand.boolean()), rate, bits, ch);
        api_quick.AIL_quick_shutdown();

        // Global startup/shutdown must survive repeated cycles.
        _ = api_digital.AIL_startup();
        api_digital.AIL_shutdown();
        api_timer.AIL_release_all_timers();

        // close_*(null) is a guarded no-op; DLS unload only pointer-compares the
        // bank, so a non-matching garbage handle is a safe no-op too.
        api_digital.AIL_close_digital_driver(null);
        api_midi.AIL_close_midi_driver(null);
        const md = openmiles.MidiDriver.init(testing.allocator) catch continue;
        defer md.deinit();
        const garbage: *anyopaque = @ptrFromInt(@as(usize, 0x1000) + @as(usize, @intCast(i)) * 8);
        api_dls.AIL_DLS_unload(md, garbage);
        api_dls.AIL_DLS_unload_file(md, garbage);
    }
}

test "fuzz AIL_next_event_step with tight output buffers (scratch bounds)" {
    var prng = std.Random.DefaultPrng.init(0xC0FFEE61);
    const rand = prng.random();
    const ssz = @sizeOf(openmiles.event.EVENT_STEP_INFO);

    // Adversarial NUL-terminated "event strings" with output buffers of ssz
    // (zero scratch) to ssz+32 (tiny scratch), allocated at the exact reported
    // size so a write past `wlimit` is an overrun the test allocator catches.
    var i: usize = 0;
    while (i < ITERS) : (i += 1) {
        var ev: [128]u8 = undefined;
        const evlen = rand.intRangeLessThan(usize, 1, ev.len);
        rand.bytes(ev[0..evlen]);
        // Bias the first byte toward a valid step type digit ('0'..'9').
        if (rand.boolean()) ev[0] = '0' + rand.intRangeAtMost(u8, 0, 9);
        ev[evlen] = 0; // NUL-terminate

        const extra = rand.intRangeAtMost(usize, 0, 32);
        const buf = testing.allocator.alignedAlloc(u8, .of(openmiles.event.EVENT_STEP_INFO), ssz + extra) catch continue;
        defer testing.allocator.free(buf);

        var sout: ?*openmiles.event.EVENT_STEP_INFO = null;
        var cur: ?*const anyopaque = @ptrCast(&ev);
        var guard: u32 = 0;
        while (cur != null and guard < 32) : (guard += 1) {
            cur = api_v8.AIL_next_event_step(cur, &sout, buf.ptr, @intCast(buf.len));
        }
    }
}

test "fuzz AIL_mem_* in-memory IO with adversarial sizes/positions" {
    var prng = std.Random.DefaultPrng.init(0xC0FFEE60);
    const rand = prng.random();
    var scratch: [512]u8 = undefined;

    // (1) Growable write stream: hammer write/seek/printc/prints/read with
    // adversarial counts and positions, then close (freeing the malloc'd copy).
    var i: usize = 0;
    while (i < ITERS) : (i += 1) {
        const mem = api_v8.AIL_mem_create() orelse continue;
        var ops: usize = 0;
        while (ops < 8) : (ops += 1) {
            // read/write counts are src/dst capacities, bound to scratch (more
            // would be the harness lying about its own buffer); -1/0 exercise
            // the early-out branches.
            const cap_n = rand.intRangeAtMost(i32, -1, @intCast(scratch.len));
            // seek positions are fully adversarial: the impl must clamp them.
            const seek_n = adv_i32[rand.intRangeLessThan(usize, 0, adv_i32.len)];
            switch (rand.intRangeAtMost(u8, 0, 5)) {
                0 => _ = api_v8.AIL_mem_write(mem, &scratch, cap_n),
                1 => _ = api_v8.AIL_mem_read(mem, &scratch, cap_n),
                2 => _ = api_v8.AIL_mem_seek(mem, seek_n),
                3 => _ = api_v8.AIL_mem_printc(mem, seek_n),
                4 => {
                    scratch[rand.intRangeLessThan(usize, 0, scratch.len)] = 0; // ensure a NUL
                    _ = api_v8.AIL_mem_prints(mem, &scratch);
                },
                5 => {
                    _ = api_v8.AIL_mem_pos(mem);
                    _ = api_v8.AIL_mem_size(mem);
                    _ = api_v8.AIL_mem_error(mem);
                },
                else => unreachable,
            }
        }
        var data: ?*anyopaque = null;
        var size: u32 = 0;
        _ = api_v8.AIL_mem_close(mem, &data, &size);
        if (data) |d| std.c.free(d); // AIL_mem_close hands back a malloc'd copy
    }

    // (2) Read-only view over a fixed buffer: seek/read past the end must clamp.
    var view: [256]u8 = undefined;
    rand.bytes(&view);
    var j: usize = 0;
    while (j < ITERS) : (j += 1) {
        // Size stays within the real buffer (AIL_mem_open trusts it); the
        // seek/read positions, which our code must clamp, are adversarial.
        const sz: i32 = @intCast(rand.intRangeAtMost(usize, 0, view.len));
        const mem = api_v8.AIL_mem_open(&view, sz) orelse continue;
        _ = api_v8.AIL_mem_seek(mem, adv_i32[rand.intRangeLessThan(usize, 0, adv_i32.len)]);
        _ = api_v8.AIL_mem_read(mem, &scratch, adv_i32[rand.intRangeLessThan(usize, 0, adv_i32.len)]);
        _ = api_v8.AIL_mem_write(mem, &scratch, 8); // read-only: must be a no-op
        _ = api_v8.AIL_mem_close(mem, null, null);
    }
}

test "fuzz 6.5/6.6 stream + DLS reverb-level setters with adversarial floats" {
    var prng = std.Random.DefaultPrng.init(0xC0FFEE5A);
    const rand = prng.random();
    const driver = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer driver.deinit();
    const md = try openmiles.MidiDriver.init(testing.allocator);
    defer md.deinit();
    const pcm: [256]u8 = @splat(0);
    const wav = try openmiles.buildWavFromPcm(testing.allocator, &pcm, 1, 8000, 16);
    defer testing.allocator.free(wav);

    var i: usize = 0;
    while (i < ITERS) : (i += 1) {
        const s = openmiles.Sample.init(driver) catch continue;
        defer s.deinit();
        s.loadFromMemory(wav, false) catch continue;
        const a = adv_f32[rand.intRangeLessThan(usize, 0, adv_f32.len)];
        const b = adv_f32[rand.intRangeLessThan(usize, 0, adv_f32.len)];
        var o1: f32 = 0;
        var o2: f32 = 0;
        switch (rand.intRangeAtMost(u8, 0, 10)) {
            0 => api_stream.AIL_set_stream_volume_levels(s, a, b),
            1 => api_stream.AIL_stream_volume_levels(s, &o1, &o2),
            2 => api_stream.AIL_set_stream_reverb_levels(s, a, b),
            3 => api_stream.AIL_set_stream_low_pass_cut_off(s, a),
            4 => api_stream.AIL_set_stream_volume_pan(s, a, b),
            5 => api_dls.AIL_DLS_set_reverb_levels(md, a, b),
            6 => api_dls.AIL_DLS_get_reverb_levels(md, &o1, &o2),
            7 => api_stream.AIL_stream_reverb_levels(s, &o1, &o2),
            8 => o1 = api_stream.AIL_stream_low_pass_cut_off(s),
            9 => api_stream.AIL_stream_volume_pan(s, &o1, &o2),
            10 => api_v7.AIL_set_digital_master_room_type(driver, adv_i32[rand.intRangeLessThan(usize, 0, adv_i32.len)]),
            else => unreachable,
        }
    }
}

test "fuzz Sample3D spatial setters with adversarial floats" {
    var prng = std.Random.DefaultPrng.init(0xC0FFEE08);
    const rand = prng.random();
    const driver = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer driver.deinit();

    var i: usize = 0;
    while (i < 1500) : (i += 1) {
        const s = openmiles.Sample3D.init(driver) catch continue;
        defer s.deinit();
        const f1 = adv_f32[rand.intRangeLessThan(usize, 0, adv_f32.len)];
        const f2 = adv_f32[rand.intRangeLessThan(usize, 0, adv_f32.len)];
        const f3 = adv_f32[rand.intRangeLessThan(usize, 0, adv_f32.len)];
        const iv = adv_i32[rand.intRangeLessThan(usize, 0, adv_i32.len)];
        switch (rand.intRangeAtMost(u8, 0, 4)) {
            0 => s.setPosition(f1, f2, f3),
            1 => s.setVolume(iv),
            2 => s.setMsPosition(iv),
            3 => s.setPlaybackRate(iv),
            4 => s.setLoopBlock(iv, iv),
            else => unreachable,
        }
    }
}

test "fuzz Sequence control with adversarial values" {
    var prng = std.Random.DefaultPrng.init(0xC0FFEE09);
    const rand = prng.random();
    const mdi = try openmiles.MidiDriver.init(testing.allocator);
    defer mdi.deinit();

    var i: usize = 0;
    while (i < 1500) : (i += 1) {
        const seq = openmiles.Sequence.init(mdi) catch continue;
        defer seq.deinit();
        const iv = adv_i32[rand.intRangeLessThan(usize, 0, adv_i32.len)];
        const iv2 = adv_i32[rand.intRangeLessThan(usize, 0, adv_i32.len)];
        switch (rand.intRangeAtMost(u8, 0, 4)) {
            0 => seq.setVolume(iv, iv2),
            1 => seq.startTempoFade(iv, iv2),
            2 => seq.setLoopCount(iv),
            3 => seq.setMsPosition(iv),
            4 => _ = seq.status(),
            else => unreachable,
        }
    }
}

test "fuzz Filter cutoff/order with adversarial values" {
    var prng = std.Random.DefaultPrng.init(0xC0FFEE0A);
    const rand = prng.random();
    const driver = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer driver.deinit();
    const provider = try openmiles.Provider.init(testing.allocator);
    defer provider.deinit();
    const filter = try openmiles.Filter.init(provider, driver);
    defer filter.deinit();

    var i: usize = 0;
    while (i < ITERS) : (i += 1) {
        const f = adv_f32[rand.intRangeLessThan(usize, 0, adv_f32.len)];
        switch (rand.intRangeAtMost(u8, 0, 3)) {
            0 => filter.setAttribute("Cutoff", f),
            1 => filter.setAttribute("Order", f),
            2 => filter.setCutoff(@floatCast(f)),
            3 => _ = filter.getAttribute(if (rand.boolean()) "Order" else "Cutoff"),
            else => unreachable,
        }
    }
}

test "fuzz Sample3D effect setters with adversarial floats" {
    var prng = std.Random.DefaultPrng.init(0xC0FFEE0B);
    const rand = prng.random();
    const driver = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer driver.deinit();

    var i: usize = 0;
    while (i < 1500) : (i += 1) {
        const s = openmiles.Sample3D.init(driver) catch continue;
        defer s.deinit();
        const a = adv_f32[rand.intRangeLessThan(usize, 0, adv_f32.len)];
        const b = adv_f32[rand.intRangeLessThan(usize, 0, adv_f32.len)];
        const c = adv_f32[rand.intRangeLessThan(usize, 0, adv_f32.len)];
        switch (rand.intRangeAtMost(u8, 0, 5)) {
            0 => s.setObstruction(a),
            1 => s.setOcclusion(a),
            2 => s.setMinMaxDistance(a, b),
            3 => s.setVelocity(a, b, c),
            4 => s.setOrientation(a, b, c, a, b, c),
            5 => s.applyCone(),
            else => unreachable,
        }
    }
}

test "fuzz AIL_WAV_info chunk walk (C-ABI export)" {
    var prng = std.Random.DefaultPrng.init(0xC0FFEE0C);
    const rand = prng.random();
    var buf: [1024]u8 = undefined;
    var info: openmiles.AILSOUNDINFO = undefined;
    var i: usize = 0;
    while (i < ITERS) : (i += 1) {
        rand.bytes(&buf);
        // Self-consistent RIFF/WAVE shell (the size-less API trusts the declared
        // RIFF size as its bound); chunk bytes stay random to fuzz the walk.
        @memcpy(buf[0..4], "RIFF");
        const body = rand.intRangeAtMost(u32, 0, @as(u32, buf.len - 8));
        std.mem.writeInt(u32, buf[4..8][0..4], body, .little);
        @memcpy(buf[8..12], "WAVE");
        if (rand.boolean()) @memcpy(buf[12..16], "fmt ");
        _ = api_digital.AIL_WAV_info(&buf, &info);
    }
}

test "fuzz AIL_redbook drive/track ops (C-ABI export)" {
    var prng = std.Random.DefaultPrng.init(0xC0FFEE0D);
    const rand = prng.random();
    var i: usize = 0;
    while (i < 500) : (i += 1) {
        const drive = adv_i32[rand.intRangeLessThan(usize, 0, adv_i32.len)];
        const rb = api_redbook.AIL_redbook_open_drive(drive) orelse continue;
        defer api_redbook.AIL_redbook_close(rb);
        const t1: u32 = @bitCast(adv_i32[rand.intRangeLessThan(usize, 0, adv_i32.len)]);
        const t2: u32 = @bitCast(adv_i32[rand.intRangeLessThan(usize, 0, adv_i32.len)]);
        switch (rand.intRangeAtMost(u8, 0, 4)) {
            0 => _ = api_redbook.AIL_redbook_play(rb, t1, t2),
            1 => _ = api_redbook.AIL_redbook_track_info(rb, t1, null, null),
            2 => _ = api_redbook.AIL_redbook_set_volume(rb, @bitCast(t1)),
            3 => _ = api_redbook.AIL_redbook_status(rb),
            4 => _ = api_redbook.AIL_redbook_position(rb),
            else => unreachable,
        }
    }
}

test "fuzz AIL_quick API with garbage data and adversarial scalars" {
    var prng = std.Random.DefaultPrng.init(0xC0FFEE0E);
    const rand = prng.random();
    var buf: [2048]u8 = undefined;
    var i: usize = 0;
    while (i < 600) : (i += 1) {
        const len = rand.intRangeAtMost(usize, 0, buf.len);
        _ = randBytes(rand, &buf, len);
        // Occasionally a valid-ish WAV header to reach the load path.
        if (len >= 16 and rand.boolean()) {
            @memcpy(buf[0..4], "RIFF");
            std.mem.writeInt(u32, buf[4..8][0..4], @intCast(if (len >= 8) len - 8 else 0), .little);
            @memcpy(buf[8..12], "WAVE");
        }
        const s = api_quick.AIL_quick_load_mem(&buf, @intCast(len)) orelse continue;
        defer api_quick.AIL_quick_unload(s);
        const iv = adv_i32[rand.intRangeLessThan(usize, 0, adv_i32.len)];
        const f1 = adv_f32[rand.intRangeLessThan(usize, 0, adv_f32.len)];
        switch (rand.intRangeAtMost(u8, 0, 6)) {
            0 => _ = api_quick.AIL_quick_play(s, iv),
            1 => api_quick.AIL_quick_set_volume(s, iv, 127),
            2 => api_quick.AIL_quick_set_speed(s, iv),
            3 => api_quick.AIL_quick_set_ms_position(s, iv),
            4 => api_quick.AIL_quick_set_reverb(s, f1, f1, f1),
            5 => _ = api_quick.AIL_quick_ms_position(s),
            6 => _ = api_quick.AIL_quick_ms_length(s),
            else => unreachable,
        }
    }
}

test "fuzz AIL digital sample seek/position exports with adversarial values" {
    var prng = std.Random.DefaultPrng.init(0xC0FFEE0F);
    const rand = prng.random();
    const driver = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer driver.deinit();
    const pcm: [256]u8 = @splat(0);
    const wav = try openmiles.buildWavFromPcm(testing.allocator, &pcm, 1, 8000, 16);
    defer testing.allocator.free(wav);

    var i: usize = 0;
    while (i < ITERS) : (i += 1) {
        const s = openmiles.Sample.init(driver) catch continue;
        defer s.deinit();
        s.loadFromMemory(wav, false) catch continue;
        const iv = adv_i32[rand.intRangeLessThan(usize, 0, adv_i32.len)];
        switch (rand.intRangeAtMost(u8, 0, 5)) {
            0 => api_digital.AIL_set_sample_ms_position(s, iv),
            1 => api_digital.AIL_set_sample_position(s, @bitCast(iv)),
            2 => api_digital.AIL_set_sample_playback_rate(s, iv),
            3 => api_digital.AIL_set_sample_volume(s, iv),
            4 => api_digital.AIL_set_sample_pan(s, iv),
            5 => api_digital.AIL_set_sample_loop_count(s, iv),
            else => unreachable,
        }
    }
}

test "fuzz DLS container exports (find/extract/merge/list/filter)" {
    var prng = std.Random.DefaultPrng.init(0xC0FFEE10);
    const rand = prng.random();
    var buf: [4096]u8 = undefined;
    var i: usize = 0;
    while (i < ITERS) : (i += 1) {
        const len = rand.intRangeAtMost(usize, 0, buf.len);
        const data = randBytes(rand, &buf, len);
        // Plant RIFF/DLS or FORM signatures to reach the real split branches.
        if (data.len >= 12 and rand.boolean()) {
            @memcpy(data[0..4], "RIFF");
            @memcpy(data[8..12], "DLS ");
            std.mem.writeInt(u32, data[4..8][0..4], @intCast(if (len >= 8) len - 8 else 0), .little);
        }

        // find_DLS returns interior pointers (do not free).
        var xo: ?*anyopaque = null;
        var xl: u32 = 0;
        var do_: ?*anyopaque = null;
        var dl: u32 = 0;
        _ = api_dls.AIL_find_DLS(data.ptr, @intCast(len), &xo, &xl, &do_, &dl);

        // extract_DLS allocates copies (free with AIL_mem_free_lock).
        var exo: ?*anyopaque = null;
        var exl: u32 = 0;
        var edo: ?*anyopaque = null;
        var edl: u32 = 0;
        _ = api_dls.AIL_extract_DLS(data.ptr, @intCast(len), &exo, &exl, &edo, &edl, null);
        freeLock(exo);
        freeLock(edo);

        // list_DLS allocates a text buffer.
        var lst: ?*anyopaque = null;
        var lsz: u32 = 0;
        _ = api_dls.AIL_list_DLS(data.ptr, &lst, &lsz, 0, null);
        freeLock(lst);

        // merge/filter: split the buffer into two halves as xmi/dls inputs.
        if (len >= 24) {
            const half = len / 2;
            var mo: ?*anyopaque = null;
            var ml: u32 = 0;
            _ = api_dls.AIL_merge_DLS_with_XMI(data.ptr, data[half..].ptr, &mo, &ml);
            freeLock(mo);
            var fo: ?*anyopaque = null;
            var fl: u32 = 0;
            _ = api_dls.AIL_filter_DLS_with_XMI(data.ptr, data[half..].ptr, &fo, &fl, 0, null);
            freeLock(fo);
        }
    }
}

test "fuzz AIL_MIDI_to_XMI with random data" {
    var prng = std.Random.DefaultPrng.init(0xC0FFEE11);
    const rand = prng.random();
    var buf: [2048]u8 = undefined;
    var i: usize = 0;
    while (i < ITERS) : (i += 1) {
        const len = rand.intRangeAtMost(usize, 0, buf.len);
        _ = randBytes(rand, &buf, len);
        if (len >= 4 and rand.boolean()) @memcpy(buf[0..4], "MThd");
        var out_ptr: ?*anyopaque = null; // function allocates; we free
        var out_len: u32 = 0;
        _ = api_midi.AIL_MIDI_to_XMI(&buf, @intCast(len), &out_ptr, &out_len, 0);
        if (out_ptr) |p| std.c.free(p);
    }
}

test "fuzz AIL_set_3D_sample_info with adversarial AILSOUNDINFO" {
    var prng = std.Random.DefaultPrng.init(0xC0FFEE15);
    const rand = prng.random();
    const driver = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer driver.deinit();
    var buf: [1024]u8 = undefined;
    var i: usize = 0;
    while (i < 600) : (i += 1) {
        const s = openmiles.Sample3D.init(driver) catch continue;
        defer s.deinit();
        const len = rand.intRangeAtMost(u32, 1, buf.len);
        _ = randBytes(rand, &buf, len);
        var info = openmiles.AILSOUNDINFO{
            .format = rand.int(i32),
            .data_ptr = &buf,
            .data_len = len,
            .rate = if (rand.boolean()) 44100 else rand.int(u32),
            .bits = rand.int(i32), // adversarial
            .channels = rand.int(i32), // adversarial
            .samples = rand.int(u32),
            .block_size = rand.int(u32),
            .initial_ptr = null,
        };
        _ = api_3d.AIL_set_3D_sample_info(@ptrCast(s), &info);
    }
}

test "fuzz 3D spatial exports with adversarial floats (C-ABI)" {
    var prng = std.Random.DefaultPrng.init(0xC0FFEE12);
    const rand = prng.random();
    const driver = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer driver.deinit();

    var i: usize = 0;
    while (i < 1500) : (i += 1) {
        const s = openmiles.Sample3D.init(driver) catch continue;
        defer s.deinit();
        const obj: *anyopaque = @ptrCast(s);
        const a = adv_f32[rand.intRangeLessThan(usize, 0, adv_f32.len)];
        const b = adv_f32[rand.intRangeLessThan(usize, 0, adv_f32.len)];
        const c = adv_f32[rand.intRangeLessThan(usize, 0, adv_f32.len)];
        const iv = adv_i32[rand.intRangeLessThan(usize, 0, adv_i32.len)];
        switch (rand.intRangeAtMost(u8, 0, 6)) {
            0 => api_3d.AIL_set_3D_position(obj, a, b, c),
            1 => api_3d.AIL_set_3D_velocity(obj, a, b, c, a),
            2 => api_3d.AIL_set_3D_orientation(obj, a, b, c, a, b, c),
            3 => api_3d.AIL_set_3D_sample_distances(obj, a, b),
            4 => api_3d.AIL_set_3D_sample_cone(obj, a, b, iv),
            5 => api_3d.AIL_set_3D_sample_exclusion(obj, a),
            6 => _ = api_3d.AIL_3D_sample_exclusion(obj),
            else => unreachable,
        }
    }
}

test "fuzz timer config with adversarial periods" {
    var prng = std.Random.DefaultPrng.init(0xC0FFEE13);
    const rand = prng.random();
    var i: usize = 0;
    while (i < 500) : (i += 1) {
        const timer = api_timer.AIL_register_timer(dummyTimerCb) orelse continue;
        const t: *openmiles.Timer = @ptrCast(@alignCast(timer));
        defer api_timer.AIL_release_timer_handle(t);
        const v: u32 = @bitCast(adv_i32[rand.intRangeLessThan(usize, 0, adv_i32.len)]);
        // Includes 0 -> exercises any divide-by-zero in frequency->period.
        if (rand.boolean()) api_timer.AIL_set_timer_frequency(t, v) else api_timer.AIL_set_timer_period(t, v);
    }
}

test "fuzz AIL_init_sequence with random MIDI/XMI data" {
    var prng = std.Random.DefaultPrng.init(0xC0FFEE06);
    const rand = prng.random();
    const mdi = try openmiles.MidiDriver.init(testing.allocator);
    defer mdi.deinit();

    var buf: [4096]u8 = undefined;
    var i: usize = 0;
    while (i < 500) : (i += 1) {
        const seq = openmiles.Sequence.init(mdi) catch continue;
        defer seq.deinit();
        const len = rand.intRangeAtMost(usize, 0, buf.len);
        _ = randBytes(rand, &buf, len);
        if (rand.boolean() and len >= 4) @memcpy(buf[0..4], "MThd");
        seq.loadMidi(buf[0..len], rand.intRangeAtMost(usize, 0, 3)) catch {};
        _ = seq.status();
    }
}

test "fuzz v8 AIL_mem in-memory stream ops" {
    var prng = std.Random.DefaultPrng.init(0xC0FFEE20);
    const rand = prng.random();
    var payload: [4096]u8 = undefined;
    rand.bytes(&payload);
    var io_buf: [2048]u8 = undefined;
    var trial: usize = 0;
    while (trial < 300) : (trial += 1) {
        _ = rand.intRangeAtMost(i32, 0, 1024);
        const m = api_v8.AIL_mem_create() orelse continue;
        defer _ = api_v8.AIL_mem_close(m, null, null);
        var step: usize = 0;
        while (step < 40) : (step += 1) {
            switch (rand.intRangeAtMost(u8, 0, 5)) {
                0 => {
                    const off = rand.intRangeAtMost(usize, 0, payload.len);
                    const n = rand.intRangeAtMost(i32, -8, @intCast(payload.len - off));
                    _ = api_v8.AIL_mem_write(m, payload[off..].ptr, n);
                },
                1 => {
                    const n = rand.intRangeAtMost(i32, -8, @intCast(io_buf.len));
                    _ = api_v8.AIL_mem_read(m, &io_buf, n);
                },
                2 => _ = api_v8.AIL_mem_seek(m, rand.intRangeAtMost(i32, -100, 2000)),
                3 => _ = api_v8.AIL_mem_pos(m),
                4 => _ = api_v8.AIL_mem_size(m),
                5 => _ = api_v8.AIL_mem_printc(m, rand.int(i32)),
                else => unreachable,
            }
        }
    }
    // create_from_existing / open views over random data.
    var v: usize = 0;
    while (v < 200) : (v += 1) {
        const sz = rand.intRangeAtMost(i32, 0, @intCast(payload.len));
        const m = api_v8.AIL_mem_open(&payload, sz) orelse continue;
        defer _ = api_v8.AIL_mem_close(m, null, null);
        _ = api_v8.AIL_mem_read(m, &io_buf, rand.intRangeAtMost(i32, 0, @intCast(io_buf.len)));
        _ = api_v8.AIL_mem_write(m, &io_buf, 4); // read-only: must reject, not crash
    }
}

test "fuzz v8 case-insensitive compares with random NUL-terminated buffers" {
    var prng = std.Random.DefaultPrng.init(0xC0FFEE21);
    const rand = prng.random();
    var a: [64]u8 = undefined;
    var b: [64]u8 = undefined;
    var i: usize = 0;
    while (i < ITERS) : (i += 1) {
        rand.bytes(&a);
        rand.bytes(&b);
        // Ensure NUL somewhere so the C-string walk terminates within the buffer.
        a[rand.intRangeAtMost(usize, 0, a.len - 1)] = 0;
        a[a.len - 1] = 0;
        b[rand.intRangeAtMost(usize, 0, b.len - 1)] = 0;
        b[b.len - 1] = 0;
        _ = api_v8.AIL_stricmp(&a, &b);
        _ = api_v8.AIL_strnicmp(&a, &b, rand.int(u32));
        var fbuf: [40]u8 = undefined;
        _ = api_v8.AIL_ftoa(@bitCast(rand.int(u32)), &fbuf);
    }
}

test "fuzz v7/v8 unified sample setters with adversarial floats" {
    var prng = std.Random.DefaultPrng.init(0xC0FFEE22);
    const rand = prng.random();
    const driver = try openmiles.DigitalDriver.init(testing.allocator, 44100, 16, 2);
    defer driver.deinit();
    const pcm: [256]u8 = @splat(0);
    const wav = try openmiles.buildWavFromPcm(testing.allocator, &pcm, 1, 8000, 16);
    defer testing.allocator.free(wav);
    const advf = [_]f32{ std.math.nan(f32), std.math.inf(f32), -std.math.inf(f32), -1.0e30, -1, 0, 1, 1.0e30 };

    var i: usize = 0;
    while (i < 2000) : (i += 1) {
        const s = openmiles.Sample.init(driver) catch continue;
        defer s.deinit();
        s.loadFromMemory(wav, false) catch continue;
        const a = advf[rand.intRangeLessThan(usize, 0, advf.len)];
        const b = advf[rand.intRangeLessThan(usize, 0, advf.len)];
        const c = advf[rand.intRangeLessThan(usize, 0, advf.len)];
        switch (rand.intRangeAtMost(u8, 0, 12)) {
            0 => api_v7.AIL_set_sample_volume_levels(s, a, b),
            1 => api_v7.AIL_set_sample_reverb_levels(s, a, b),
            2 => api_v7.AIL_set_sample_low_pass_cut_off(s, 0, a),
            3 => api_v7.AIL_set_sample_3D_position(s, a, b, c),
            4 => api_v7.AIL_set_sample_3D_cone(s, a, b, c),
            5 => api_v7.AIL_set_sample_3D_distances(s, a, b, 0),
            6 => api_v7.AIL_set_sample_obstruction(s, a),
            7 => api_v8.AIL_set_sample_51_volume_levels(s, a, b, c, a, b, c),
            8 => api_v8.AIL_set_sample_51_volume_pan(s, a, b, c, a, b),
            9 => api_v8.AIL_set_sample_playback_rate_factor(s, a),
            10 => api_v7.AIL_set_sample_3D_orientation(s, a, b, c, c, b, a),
            11 => api_v7.AIL_set_sample_3D_velocity(s, a, b, c, a),
            12 => api_v7.AIL_set_digital_master_reverb(driver, 0, a, b, c),
            else => unreachable,
        }
    }
}

test "fuzz SoundBank loader with random and mutated banks" {
    var prng = std.Random.DefaultPrng.init(0xC0FFEE23);
    const rand = prng.random();
    var buf: [1024]u8 = undefined;
    const tag: u32 = (@as(u32, 'B') << 24) | (@as(u32, 'A') << 16) | (@as(u32, 'N') << 8) | 'K';
    var i: usize = 0;
    while (i < ITERS) : (i += 1) {
        const len = rand.intRangeAtMost(usize, 0, buf.len);
        rand.bytes(buf[0..len]);
        // Often plant a valid-ish header so the parser walks deeper.
        if (len >= 60 and rand.boolean()) {
            std.mem.writeInt(u32, buf[0..4], tag, .little);
            std.mem.writeInt(i32, buf[4..8], 8, .little);
            std.mem.writeInt(i32, buf[8..12], @intCast(rand.intRangeAtMost(usize, 0, len)), .little);
            // random counts/offsets already from rand.bytes
        }
        if (openmiles.soundbank.loadFromMemory(testing.allocator, "fuzz.bank", buf[0..len])) |bank| {
            // If it loaded, exercise the accessors on adversarial indices.
            _ = bank.name();
            _ = bank.metaSize();
            inline for (.{ openmiles.soundbank.AssetKind.events, .environments, .presets, .sounds }) |k| {
                var j: u32 = 0;
                const cnt = bank.assetCount(k);
                while (j < @min(cnt, 64)) : (j += 1) _ = bank.assetName(k, j);
                _ = bank.assetName(k, rand.int(u32));
            }
            bank.deinit();
        } else |_| {}
    }
}

test "fuzz MP3 inspect + enumerateFrames with random and mutated frame data" {
    var prng = std.Random.DefaultPrng.init(0xC0FFEE24);
    const rand = prng.random();
    var buf: [4096]u8 = undefined;
    var i: usize = 0;
    while (i < ITERS) : (i += 1) {
        const len = rand.intRangeAtMost(usize, 0, buf.len);
        const data = randBytes(rand, &buf, len);
        // Plant the structures that drive the parser into its deep branches:
        // an ID3v2 header (with a synchsafe size), MPEG frame syncs, and the
        // Xing/Info VBR tag plus a trailing ID3v1 "TAG".
        if (data.len >= 10 and rand.boolean()) {
            @memcpy(data[0..3], "ID3");
            data[3] = rand.int(u8) % 0xff; // version major < 0xff
            data[4] = rand.int(u8) % 0xff;
            data[5] = rand.int(u8); // flags (bit 0x10 toggles a 10-byte footer)
            // synchsafe 28-bit size; keep small so the skip lands inside the buf
            data[6] = 0;
            data[7] = 0;
            data[8] = 0;
            data[9] = @intCast(rand.intRangeAtMost(usize, 0, 0x7f));
        }
        // Scatter a few 11-bit frame syncs so enumerateFrames finds candidates.
        var planted: usize = 0;
        while (planted < 4 and data.len >= 2) : (planted += 1) {
            const at = rand.intRangeAtMost(usize, 0, data.len - 2);
            data[at] = 0xFF;
            data[at + 1] = 0xE0 | (rand.int(u8) & 0x1f);
        }
        // Occasionally drop a Xing/Info VBR tag and a trailing ID3v1 tag.
        if (data.len >= 16 and rand.boolean()) {
            const at = rand.intRangeAtMost(usize, 0, data.len - 4);
            @memcpy(data[at .. at + 4], if (rand.boolean()) "Xing" else "Info");
        }
        if (data.len >= 128 and rand.boolean()) {
            @memcpy(data[data.len - 128 .. data.len - 125], "TAG");
        }

        var es: openmiles.mp3.MP3_INFO = .{};
        // image_size is i32 in the SDK ABI; adversarial sizes stay within the
        // real buffer so the pointer stays valid.
        const sz: i32 = if (rand.boolean()) @intCast(data.len) else rand.intRangeAtMost(i32, 0, @intCast(data.len));
        if (sz <= 0) continue;
        openmiles.mp3.inspect(&es, @ptrCast(data.ptr), sz);
        // Walk every frame. Each call strictly advances ptr/bytes_left, so this
        // terminates; the cap is a watchdog against regressions.
        var frames: usize = 0;
        while (frames < 100_000 and openmiles.mp3.enumerateFrames(&es) != 0) : (frames += 1) {}
    }
}

test "fuzz detectAudioSize/detectMidiSize with adversarial headers" {
    // These walk a raw, length-less pointer up to streaming_sentinel_size, so the
    // backing buffer must be at least that large.
    const cap: usize = 16 * 1024 * 1024;
    const region = try testing.allocator.alloc(u8, cap + 16);
    defer testing.allocator.free(region);
    @memset(region, 0);

    var prng = std.Random.DefaultPrng.init(0xC0FFEE25);
    const rand = prng.random();
    var i: usize = 0;
    while (i < 2000) : (i += 1) {
        // Randomize only the header window; the zeroed tail bounds the MIDI walk.
        rand.bytes(region[0..256]);
        switch (rand.intRangeAtMost(u8, 0, 6)) {
            0 => @memcpy(region[0..4], "RIFF"),
            1 => @memcpy(region[0..4], "FORM"),
            2 => @memcpy(region[0..4], "MThd"),
            3 => @memcpy(region[0..4], "OggS"),
            4 => @memcpy(region[0..4], "fLaC"),
            5 => @memcpy(region[0..3], "ID3"),
            else => {}, // leave random (often hits the 0xFFEx mp3-sync branch)
        }
        _ = openmiles.detectAudioSize(@ptrCast(region.ptr));
        _ = openmiles.detectMidiSize(@ptrCast(region.ptr));
    }
}

// --- Miles label grammar ------------------------------------------------------

/// A NUL-terminated string drawn from the bytes the Miles label grammar sees:
/// '*' and '?' globs, the ':' ',' and whitespace separators of a limits entry
/// and a label list, digits (a cap count), ASCII case pairs (matching is
/// case-insensitive), and multi-byte UTF-8 lead/continuation bytes ('?'
/// matches one character, which is more than one byte).
fn randLabelStr(rand: std.Random, buf: []u8) [:0]const u8 {
    const alphabet = "*?:, \t019aAbB\xC3\xA9\x80\xFF";
    const n = rand.intRangeAtMost(usize, 1, buf.len - 2);
    // A list of only separators carries no label, so a label always leads:
    // the '*' assertion below tests matching, not a list that tokenizes to
    // nothing.
    buf[0] = 'x';
    for (buf[1..n]) |*b| b.* = alphabet[rand.intRangeAtMost(usize, 0, alphabet.len - 1)];
    buf[n] = 0;
    return buf[0..n :0];
}

/// Every instance the enumeration reports for `labels`, counted through the
/// public C entry point (MSS_FIRST restarts the walk).
fn countMilesInstances(labels: ?[*:0]const u8) u64 {
    var next: ?*anyopaque = @ptrFromInt(std.math.maxInt(usize));
    var info: api_miles.MILESEVENTSOUNDINFO = undefined;
    var n: u64 = 0;
    while (api_miles.MilesEnumerateSoundInstances(null, &next, 0, labels, 0, &info) != 0) n += 1;
    return n;
}

test "fuzz Miles label caps, glob queries, and instance eviction" {
    var prng = std.Random.DefaultPrng.init(0xC0FFEE27);
    const rand = prng.random();
    var sbuf: [64]u8 = undefined;
    var nbuf: [64]u8 = undefined;
    var lbuf: [64]u8 = undefined;
    var qbuf: [64]u8 = undefined;
    defer api_miles.MilesClearEventQueue();
    api_miles.MilesClearEventQueue();

    var i: usize = 0;
    while (i < 500) : (i += 1) {
        // A cap table from a fuzzed "label count:label count" string: missing
        // counts, empty entries, overflow, and NUL-free garbage must leave the
        // table and the instances consistent.
        _ = api_miles.MilesSetSoundLabelLimits(null, randLabelStr(rand, &sbuf).ptr);
        // Starts and stops interleave. A stop swap-removes, so array order
        // drifts from the instance-id order a cap eviction sorts by, where a
        // stale index would corrupt the array.
        const n = rand.intRangeAtMost(usize, 1, 6);
        var k: usize = 0;
        while (k < n) : (k += 1) {
            const labels = randLabelStr(rand, &lbuf);
            const name = randLabelStr(rand, &nbuf);
            _ = api_miles.MilesStartSoundInstance(null, name.ptr, 0, 0, labels.ptr, null, 0, 0);
            if (rand.boolean()) _ = api_miles.MilesStopSoundInstances(labels.ptr, 0);
        }

        // A pause/suspend count and an enumeration walk share one predicate;
        // they must report the same instances.
        const query = randLabelStr(rand, &qbuf);
        const paused = api_miles.MilesPauseSoundInstances(query.ptr, 0);
        try testing.expectEqual(paused, countMilesInstances(query.ptr));
        try testing.expectEqual(paused, api_miles.MilesResumeSoundInstances(query.ptr, 0));
        // '*' globs onto every non-empty label, and the harness starts
        // instances only with non-empty labels.
        try testing.expectEqual(countMilesInstances(null), countMilesInstances("*"));
    }

    // Starting under a cap never leaves more instances with the capped label
    // than the cap, however earlier stops shuffled the array.
    _ = api_miles.MilesSetSoundLabelLimits(null, "music 2:sfx 1");
    const cap: u64 = 2;
    i = 0;
    while (i < 200) : (i += 1) {
        const labels = if (rand.boolean()) "music,amb" else "music";
        _ = api_miles.MilesStartSoundInstance(null, "sfx_0", 0, 0, labels.ptr, null, 0, 0);
        try testing.expect(countMilesInstances("music") <= cap);
        // A stop on an unrelated query shuffles the array without changing
        // the count, so the next eviction sees an order it did not record.
        _ = api_miles.MilesStopSoundInstances("amb", 0);
    }
    try testing.expectEqual(countMilesInstances(null), api_miles.MilesStopSoundInstances(null, 0));
    try testing.expectEqual(@as(u64, 0), countMilesInstances(null));
}

test "fuzz: a cap evicted from a shuffled list keeps the newest instances" {
    api_miles.MilesClearEventQueue();
    defer api_miles.MilesClearEventQueue();

    // No cap while the list is built, so all four instances carry the label.
    _ = api_miles.MilesSetSoundLabelLimits(null, "");
    _ = api_miles.MilesStartSoundInstance(null, "s1", 0, 0, "music,one", null, 0, 0);
    _ = api_miles.MilesStartSoundInstance(null, "s2", 0, 0, "music,two", null, 0, 0);
    _ = api_miles.MilesStartSoundInstance(null, "s3", 0, 0, "music,three", null, 0, 0);
    // Stopping the first entry moves the last into its slot, so list order
    // (s3, s2) no longer tracks instance_id. The eviction sorts matches by id;
    // removing them by recorded index named a slot past the end on the second
    // removal.
    try testing.expectEqual(@as(u64, 1), api_miles.MilesStopSoundInstances("one", 0));
    _ = api_miles.MilesSetSoundLabelLimits(null, "music 1");
    _ = api_miles.MilesStartSoundInstance(null, "s4", 0, 0, "music,four", null, 0, 0);

    try testing.expectEqual(@as(u64, 1), countMilesInstances("music"));
    // Both capped instances go; only the sound just started remains.
    try testing.expectEqual(@as(u64, 1), countMilesInstances(null));
    var next: ?*anyopaque = @ptrFromInt(std.math.maxInt(usize));
    var info: api_miles.MILESEVENTSOUNDINFO = undefined;
    while (api_miles.MilesEnumerateSoundInstances(null, &next, 0, "*", 0, &info) != 0) {
        try testing.expect(std.mem.eql(u8, std.mem.span(info.UsedSound.?), "s4"));
    }
}

test "boundedMemSeek clamps extreme decoder offsets instead of overflowing" {
    // A decoder (miniaudio probing a hostile file) can seek by any i64.
    // cursor+offset near i64 bounds must reject, not wrap into range or
    // panic on overflow in a safe build.
    const ma = openmiles.ma;
    var ctx = openmiles.Sample.BoundedMemCtx{ .base = "", .size = 1024, .cursor = 512 };
    var decoder: ma.ma_decoder = undefined;
    decoder.pUserData = @ptrCast(&ctx);
    const origins = [_]ma.ma_seek_origin{ @as(ma.ma_seek_origin, 0), @as(ma.ma_seek_origin, 1), @as(ma.ma_seek_origin, 2) };
    const offsets = [_]i64{ std.math.maxInt(i64), std.math.minInt(i64), -1, 0, 1, 512, 513, -512, -513 };
    for (origins) |origin| {
        for (offsets) |off| {
            ctx.cursor = 512;
            _ = openmiles.Sample.boundedMemSeek(&decoder, off, origin);
            try testing.expect(ctx.cursor <= ctx.size);
        }
    }
    ctx.cursor = 512;
    // The old plain add overflowed (panic) at maxInt from current/end.
    try testing.expectEqual(ma.MA_INVALID_ARGS, openmiles.Sample.boundedMemSeek(&decoder, std.math.maxInt(i64), @as(ma.ma_seek_origin, 1)));
    try testing.expectEqual(ma.MA_INVALID_ARGS, openmiles.Sample.boundedMemSeek(&decoder, std.math.maxInt(i64), @as(ma.ma_seek_origin, 2)));
    try testing.expectEqual(ma.MA_SUCCESS, openmiles.Sample.boundedMemSeek(&decoder, 100, @as(ma.ma_seek_origin, 1)));
    try testing.expectEqual(@as(usize, 612), ctx.cursor);
}
