//! Digital engine: DigitalDriver, Sample/Sample3D, mix buses and effects.

const std = @import("std");
const root = @import("../root.zig");
const ma = root.ma;
const log = root.log;
const fs_compat = root.fs_compat;
const io = root.io;

const deg2rad = root.deg2rad;
/// Finite-degree -> radian saturation for a cone angle. An angle
/// far past 360 degrees is a full cone at every miniaudio
/// comparison, so saturating at 1.0e6 degrees preserves the
/// audible cone while keeping the radian value handed to
/// ma_sound_set_cone bounded; an unbounded angle (up to f32max
/// degrees, ~5.9e36 rad -- the product itself stays finite)
/// pushes cos() precision in the spatializer into noise
/// (full-volume for a huge cone, a 0-degree cone when negated).
/// Non-finite input is the caller's keep-previous case and
/// never reaches here; the finite guard is belt-and-braces.
pub fn coneRadFromDeg(deg: f32) f32 {
    if (!std.math.isFinite(deg)) return 360.0 * deg2rad;
    return std.math.clamp(deg, -1.0e6, 1.0e6) * deg2rad;
}
/// Saturate an already-radians cone angle the same way, for
/// Sample3D's radian-native fields, so no degree round-trip is needed.
pub fn satConeRad(rad: f32) f32 {
    if (!std.math.isFinite(rad)) return 360.0 * deg2rad;
    return std.math.clamp(rad, -1.0e6 * deg2rad, 1.0e6 * deg2rad);
}
/// Inverse of coneRadFromDeg for the 3D getter: finite by construction
/// (2*pi rad -> 360 deg), but a stored radian value is external state, so
/// saturate it the same way rather than handing back Inf/NaN degrees.
pub fn coneDegFromRad(rad: f32) f32 {
    if (!std.math.isFinite(rad)) return 360.0;
    return std.math.clamp(rad / deg2rad, -1.0e6, 1.0e6);
}
const audio_detect = @import("audio_detect.zig");
const audio_encoding = @import("audio_encoding.zig");
const buildWavFromPcm = audio_encoding.buildWavFromPcm;
const StreamSource = @import("stream_buffer.zig").StreamSource;
const speaker = @import("../utils/speaker.zig");

/// MSS SPEED_OF_SOUND from wavefile.cpp (0.355 m/ms) — used so miniaudio's
/// Doppler scale matches Miles for the same raw game velocities.
const mss_speed_of_sound: f32 = 0.355;

/// MSS S3D falloff graph point (MSSGRAPHPOINT in the SDK's mss.h): a
/// distance/value point plus in/out tangents. Layout must stay identical to the
/// SDK struct so a caller's `MSSGRAPHPOINT*` can be `@memcpy`'d in verbatim.
pub const FalloffGraphPoint = extern struct { x: f32, y: f32, itx: f32, ity: f32, otx: f32, oty: f32, itype: i32, otype: i32 };
/// MILES_MAX_FALLOFF_GRAPH_POINTS (the SDK's mss.h). A pointcount above this is rejected.
pub const max_falloff_points: usize = 5;
/// The four S3D falloff graphs a sample carries: volume, exclusion, lowpass, spread.
pub const FalloffKind = enum(usize) { volume = 0, exclusion = 1, lowpass = 2, spread = 3 };
/// Width of the per-sample falloff arrays. Taken from the enum so a new
/// variant widens the storage instead of writing past the last kind.
pub const falloff_kind_count: usize = @typeInfo(FalloffKind).@"enum".field_names.len;
comptime {
    const info = @typeInfo(FalloffKind).@"enum";
    for (info.field_names, info.field_values, 0..) |name, value, i| {
        if (value != i) @compileError("FalloffKind values must be dense from 0: " ++ name);
    }
}

/// Invoke one AILSAMPLECB slot (void callback(HSAMPLE)), or do nothing when
/// the slot is empty. The load is atomic: the audio thread fires these while
/// the game thread swaps the pointer, and a plain read can tear it.
pub fn fireSampleCallback(slot: *const std.atomic.Value(usize), sample: *anyopaque) void {
    const raw = slot.load(.acquire);
    if (raw == 0) return;
    const cb: *const fn (?*anyopaque) callconv(.winapi) void = @ptrFromInt(raw);
    cb(sample);
}

const satU64 = root.satU64;

/// Map a non-finite app-supplied float to 0. A NaN axis survives every
/// comparison downstream as false and would keep a position or a Doppler
/// computation NaN for the life of the sound; an infinite axis is equally
/// unusable as a velocity or gain.
fn finiteOrZero(v: f32) f32 {
    return if (std.math.isFinite(v)) v else 0.0;
}

/// Saturate a computed f32 to the finite range, sign preserved (NaN -> 0).
/// A product of two finite values (rate ratio times rate factor, the two
/// 3D doppler factors, velocity times dt) can overflow f32 to infinity;
/// stored or pushed to miniaudio verbatim, that infinity then poisons
/// every later computation on the value for the life of the sample.
fn finiteSaturated(v: f32) f32 {
    if (std.math.isNan(v)) return 0.0;
    if (std.math.isInf(v)) return if (v > 0) std.math.floatMax(f32) else -std.math.floatMax(f32);
    return v;
}

/// Normalize a 3-vector in place, matching MSS RAD_vector_normalize (m3d.cpp):
/// a vector shorter than 1e-4 is left unchanged (avoids divide-by-zero).
fn normalize3(v: *[3]f32) void {
    // Widen to f64 first: squaring 1.5e38 overflows f32 to Inf, and Inf/Inf
    // then zeroed a valid direction. Non-finite components have no
    // direction at all, so they collapse to the zero vector (left unchanged by
    // the epsilon guard below, like a sub-epsilon input).
    for (v) |*c| c.* = finiteOrZero(c.*);
    const x: f64 = v[0];
    const y: f64 = v[1];
    const z: f64 = v[2];
    const len = @sqrt(x * x + y * y + z * z);
    if (len > root.mss_epsilon) {
        v[0] = @floatCast(x / len);
        v[1] = @floatCast(y / len);
        v[2] = @floatCast(z / len);
    }
}

/// Translate an MSS loop count into miniaudio's looping flag: only 0 (infinite)
/// turns it on. Finite repeats are counted by the EOS bridge, which seeks and
/// restarts.
fn applyLoopCount(sound: *ma.ma_sound, count: i32) void {
    ma.ma_sound_set_looping(sound, if (count == 0) ma.MA_TRUE else ma.MA_FALSE);
}

/// Loop restart for the end-of-sound bridge, shared by Sample and Sample3D.
/// Atomic because the audio thread runs the bridge while a game thread may
/// restart the sample, and a plain read-modify-write would drop one of the two
/// updates. `loops_remaining` at or below zero means infinite (0 = documented
/// infinite, negative = treated the same) and is never decremented. Returns
/// false when the count reached zero, i.e. this was the last iteration and the
/// caller must fire its end callbacks.
fn restartLoopOnEnd(self: anytype) bool {
    const remaining = self.loops_remaining.load(.acquire);
    // The last pass spends the final count, so a poll of the getter after
    // playback ends reads 0 (no loops left) rather than the 1 it started from.
    if (remaining == 1) {
        self.loops_remaining.store(0, .release);
        return false;
    }
    if (remaining > 1) _ = self.loops_remaining.fetchSub(1, .acq_rel);
    // A restart that fails must read as the end of the sound, not as another
    // pass: applyLoopBlock only checks that the block spans a frame, never that
    // the start frame is inside the decoded image, so a game can name a loop
    // start past the end of the file and have the seek rejected here. Reporting
    // success would leave the sample SMP_PLAYING forever with no end callback,
    // and an infinite loop count would spin this pair for the life of the
    // process. Falling through as the last iteration spends the remaining count
    // and fires the end callbacks, which is what a sound that cannot restart is.
    const seek_result = ma.ma_sound_seek_to_pcm_frame(&self.sound, self.loop_start_frame);
    if (seek_result != ma.MA_SUCCESS) {
        log("restartLoopOnEnd: seek to loop frame {d} failed ({d}: {s}); the sound ends here\n", .{ self.loop_start_frame, seek_result, root.maResultDescription(seek_result) });
        self.loops_remaining.store(0, .release);
        return false;
    }
    const start_result = ma.ma_sound_start(&self.sound);
    if (start_result != ma.MA_SUCCESS) {
        log("restartLoopOnEnd: restarting at loop frame {d} failed ({d}: {s}); the sound ends here\n", .{ self.loop_start_frame, start_result, root.maResultDescription(start_result) });
        self.loops_remaining.store(0, .release);
        return false;
    }
    return true;
}

/// The frame a loop block's byte offset names. Miles counts the offsets in the
/// sample's own data, so for IMA ADPCM they are bytes of compressed blocks:
/// Miles 6.0i loops at the start of the block the offset falls in (measured:
/// NOLF's crane, LIFT3.wav, given 3709..9535 bytes of 512-byte blocks, loops
/// frames 7119..18306). Dividing by the decoded frame size instead put the
/// loop at a quarter of the offset or less -- a 66 ms stretch near the start,
/// played over and over.
fn loopFrameOfByte(self: anytype, bytes: u64, bpf: u32) u64 {
    if (@hasField(@TypeOf(self.*), "src_adpcm_block_align")) {
        if (self.src_adpcm_block_align > 0)
            return (bytes / self.src_adpcm_block_align) *| @as(u64, self.src_adpcm_frames_per_block);
    }
    // bpf==0 (e.g. pcm_format bits<8 before load) would panic on division;
    // the caller guards too, but keep this leaf total for direct users.
    if (bpf == 0) return 0;
    return bytes / @as(u64, bpf);
}

/// The byte offset a loop frame stands for, the inverse of loopFrameOfByte.
pub fn loopByteOfFrame(self: anytype, frame: u64, bpf: u64) u64 {
    if (@hasField(@TypeOf(self.*), "src_adpcm_block_align")) {
        if (self.src_adpcm_block_align > 0 and self.src_adpcm_frames_per_block > 0)
            return frame / self.src_adpcm_frames_per_block *| self.src_adpcm_block_align;
    }
    return frame *| bpf;
}

/// Translate an MSS byte-offset loop block into miniaudio frame ranges. Works on
/// any sample type exposing `bytesPerFrame`, `loop_start_frame`, `loop_end_frame`
/// and `decoder` (Sample and Sample3D share the exact same logic).
fn applyLoopBlock(self: anytype, start_bytes: i32, end_bytes: i32) void {
    const bpf = self.bytesPerFrame();
    if (start_bytes >= 0 and bpf > 0) {
        self.loop_start_frame = loopFrameOfByte(self, @intCast(start_bytes), bpf);
    } else {
        self.loop_start_frame = 0;
    }
    if (end_bytes > 0 and bpf > 0) {
        const end_frame: u64 = loopFrameOfByte(self, @intCast(end_bytes), bpf);
        // A block that does not span at least one whole frame once converted
        // (start == end after the byte-to-frame divide, or a caller passing the
        // arguments the wrong way round) leaves miniaudio a loop point that can
        // never be crossed, and truncating the range to it cuts the sample off
        // at the loop start. Play it through instead: an unlooping voice is the
        // only reading of a zero-length loop block that is not a shorter sound.
        if (end_frame <= self.loop_start_frame) {
            root.log("Sample: loop block ({d}..{d} bytes) is empty at {d} bytes per frame; the sample plays without a loop\n", .{ start_bytes, end_bytes, bpf });
            self.loop_end_frame = 0;
            if (self.decoder) |d| {
                const range_result = ma.ma_data_source_set_range_in_pcm_frames(d, 0, std.math.maxInt(u64));
                if (range_result != ma.MA_SUCCESS) {
                    root.log("Sample: clearing the loop range failed ({d}: {s}); the previous range stands\n", .{ range_result, root.maResultDescription(range_result) });
                }
                const loop_result = ma.ma_data_source_set_loop_point_in_pcm_frames(d, 0, std.math.maxInt(u64));
                if (loop_result != ma.MA_SUCCESS) {
                    root.log("Sample: clearing the loop point failed ({d}: {s}); the previous loop point stands\n", .{ loop_result, root.maResultDescription(loop_result) });
                }
            }
            return;
        }
        self.loop_end_frame = end_frame;
        if (self.decoder) |d| {
            const range_result = ma.ma_data_source_set_range_in_pcm_frames(d, 0, self.loop_end_frame);
            if (range_result != ma.MA_SUCCESS) {
                root.log("Sample: setting the loop range to {d} frames failed ({d}: {s}); the previous range stands\n", .{ self.loop_end_frame, range_result, root.maResultDescription(range_result) });
            }
            // An infinite loop count is miniaudio's own, and it seeks to the
            // data source's loop point, which defaults to frame 0. Without this
            // the pre-roll before loop_start_frame is replayed on every pass.
            const loop_result = ma.ma_data_source_set_loop_point_in_pcm_frames(d, self.loop_start_frame, self.loop_end_frame);
            if (loop_result != ma.MA_SUCCESS) {
                root.log("Sample: setting the loop point {d}..{d} failed ({d}: {s}); an infinite loop restarts at frame 0\n", .{ self.loop_start_frame, self.loop_end_frame, loop_result, root.maResultDescription(loop_result) });
            }
        }
    } else {
        self.loop_end_frame = 0;
        if (self.decoder) |d| {
            const range_result = ma.ma_data_source_set_range_in_pcm_frames(d, 0, std.math.maxInt(u64));
            if (range_result != ma.MA_SUCCESS) {
                root.log("Sample: clearing the loop range failed ({d}: {s}); the previous range stands\n", .{ range_result, root.maResultDescription(range_result) });
            }
            const loop_result = ma.ma_data_source_set_loop_point_in_pcm_frames(d, 0, std.math.maxInt(u64));
            if (loop_result != ma.MA_SUCCESS) {
                root.log("Sample: clearing the loop point failed ({d}: {s}); the previous loop point stands\n", .{ loop_result, root.maResultDescription(loop_result) });
            }
        }
    }
}

/// Rate factor for sample types that carry no v7 playback-rate factor: the 3D
/// handles, whose datarate is the effective rate unscaled.
const no_rate_factor: f32 = 1.0;

/// Byte playback position, shared by Sample.getPosition and Sample3D.getOffset.
/// Works on any sample type exposing `is_initialized`, `sound` and
/// `bytesPerFrame`.
fn bytePosition(self: anytype) u32 {
    if (!self.is_initialized) return 0;
    var cursor: u64 = 0;
    const cursor_result = ma.ma_sound_get_cursor_in_pcm_frames(&self.sound, &cursor);
    if (cursor_result != ma.MA_SUCCESS) {
        log("sample position query failed ({d}: {s}); reporting 0\n", .{ cursor_result, root.maResultDescription(cursor_result) });
        return 0;
    }
    const bpf = self.bytesPerFrame();
    // Saturating multiply, as in Sample3D.getLength: the clamp after the fact
    // does not protect the multiply, which panics in a checked build when the
    // product wraps before @min sees it.
    return @as(u32, @intCast(@min(cursor *| @as(u64, bpf), std.math.maxInt(u32))));
}

/// Seek to a byte position. The SDK (AIL_API_set_sample_position) rounds the
/// offset to the nearest granularity (= bytes-per-frame) boundary, not floors.
fn seekBytePosition(self: anytype, pos: u32) void {
    if (!self.is_initialized) return;
    const bpf = self.bytesPerFrame();
    const frame: u64 = if (bpf > 0) (@as(u64, pos) + bpf / 2) / bpf else 0;
    const seek_result = ma.ma_sound_seek_to_pcm_frame(&self.sound, frame);
    if (seek_result != ma.MA_SUCCESS) {
        log("sample seek to byte {d} (frame {d}) failed ({d}: {s}); playback position is unchanged\n", .{ pos, frame, seek_result, root.maResultDescription(seek_result) });
    }
}

/// Millisecond position, shared by both sample types. The SDK's datarate is the
/// effective playback rate (an explicitly set target rate overrides the decoder
/// native rate) times the v7 rate factor, which only 2D samples carry, so 3D
/// passes `no_rate_factor`. f64 for the position math: a 64-bit frame counter
/// loses whole frames in f32 past 2^24 (about six minutes at 44.1 kHz), which
/// shows up as a jittery ms position and a broken seek round trip.
fn msPosition(self: anytype, rate_factor: f32) Sample.MsPosition {
    var pos = Sample.MsPosition{ .total = 0, .current = 0 };
    if (self.is_initialized) {
        if (self.decoder) |decoder| {
            var cursor: u64 = 0;
            const cursor_result = ma.ma_sound_get_cursor_in_pcm_frames(&self.sound, &cursor);
            if (cursor_result != ma.MA_SUCCESS) {
                log("sample ms position query failed ({d}: {s}); reporting 0\n", .{ cursor_result, root.maResultDescription(cursor_result) });
                return pos;
            }
            const native = @as(f64, @floatFromInt(decoder.outputSampleRate));
            const base: f64 = if (self.target_rate) |tr| @as(f64, tr) else native;
            const effective = base * @as(f64, rate_factor);
            // Multiply before dividing: routing through a pre-rounded
            // `1000/rate` (in f32 the error is ~1e-9 ms/frame) drifts about
            // a millisecond per billion frames.
            if (effective > 0) {
                // Round to nearest, not truncate: frame 7999 at 8000 Hz is
                // 999.875 ms, and truncating reports 999 then seeking back
                // lands 7 frames early. Matches seekBytePosition's rounding.
                pos.current = root.satI32(@round(@as(f64, @floatFromInt(cursor)) * 1000.0 / effective));
                pos.total = root.satI32(@round(@as(f64, @floatFromInt(self.cached_length_frames)) * 1000.0 / effective));
            }
        }
    }
    return pos;
}

/// Seek to a millisecond position. Negative values clamp to the start (satU64
/// maps <0/NaN to 0). f64 so a large ms value keeps whole-frame accuracy (f32
/// spacing is already 256 at a one-day offset).
fn seekMsPosition(self: anytype, ms: i32, rate_factor: f32) void {
    if (!self.is_initialized) return;
    const decoder = self.decoder orelse return;
    const native = @as(f64, @floatFromInt(decoder.outputSampleRate));
    const base: f64 = if (self.target_rate) |tr| @as(f64, tr) else native;
    const effective = base * @as(f64, rate_factor);
    const frame = satU64(@round(@as(f64, @floatFromInt(ms)) * effective / 1000.0));
    const seek_result = ma.ma_sound_seek_to_pcm_frame(&self.sound, frame);
    if (seek_result != ma.MA_SUCCESS) {
        log("sample seek to {d} ms (frame {d}) failed ({d}: {s}); playback position is unchanged\n", .{ ms, frame, seek_result, root.maResultDescription(seek_result) });
    }
}

/// Tear down a loaded sound and its backing allocations, shared by Sample
/// (after its reverb/filter rewiring) and Sample3D.
fn cleanupLoadedSound(self: anytype) void {
    if (self.is_initialized) {
        ma.ma_sound_uninit(&self.sound);
        self.is_initialized = false;
    }
    if (@hasField(@TypeOf(self.*), "stream_active")) {
        if (self.stream_active) {
            self.stream_src.deinit();
            self.stream_active = false;
        }
    }
    if (self.decoder) |d| {
        _ = ma.ma_decoder_uninit(d);
        self.driver.allocator.destroy(d);
        self.decoder = null;
    }
    if (self.bounded_mem_ctx) |ctx| {
        self.driver.allocator.destroy(ctx);
        self.bounded_mem_ctx = null;
    }
    if (self.owned_buffer) |buf| {
        self.driver.allocator.free(buf);
        self.owned_buffer = null;
    }
}

/// Engine PCM frames for an absolute point on the engine clock expressed in
/// mixer milliseconds, the unit the AIL_* time calls (AIL_sample_mixed_ms,
/// AIL_ms_count) speak. miniaudio schedules in frames, so a millisecond value
/// handed to it unscaled started the sound tens of thousands of times too
/// early. An engine with no output rate cannot place a frame, so it schedules
/// nothing.
pub fn mixTimeMsToFrames(mix_ms: u64, sample_rate: u32) u64 {
    if (sample_rate == 0) return 0;
    const rate: u64 = sample_rate;
    return @min(mix_ms, std.math.maxInt(u64) / rate) * rate / 1000;
}

/// PCM frames elapsed on the engine clock. A relative playback delay is
/// measured from here, in frames: routing it through the whole-millisecond
/// reading below quantizes the start point to a millisecond and can place it
/// up to one millisecond in the past, so the voice plays at once instead of
/// waiting out its delay.
///
/// Under a virtual clock the engine counter is not usable: the audio thread
/// that advances it runs on wall time, so a delay scheduled from it is the one
/// playback deadline a step sequence cannot reproduce (the same steps place the
/// voice at a different point on every run). The stepped library clock is read
/// instead, counted from the first reading, so the frames a delay is added to
/// are a function of the steps alone.
pub fn engineTimeFrames(self: *DigitalDriver) u64 {
    if (!root.clock.isVirtual()) return ma.ma_engine_get_time_in_pcm_frames(&self.engine);
    // A clock installed at the epoch reads 0, so a sentinel reading could not
    // stand for "no base captured yet"; CapturedOnceI64 carries that in its
    // own state word and returns the origin in force either way.
    const base: i64 = self.virtual_base_ns.read() orelse self.virtual_base_ns.capture(root.nowNs());
    const elapsed_ns: i64 = @max(0, root.nowNs() - base);
    const rate: i96 = self.engine_sample_rate;
    if (rate == 0) return 0;
    const frames: i96 = @divTrunc(@as(i96, elapsed_ns) * rate, std.time.ns_per_s);
    return @intCast(@max(0, frames));
}

/// The frame an AIL_set_sample_playback_delay of `delay_ms` lands on: that many
/// milliseconds after `now_frames` on the engine clock. Converted from the
/// frame counter directly, so the start keeps the engine's own resolution; a
/// detour through mixTimeMsToFrames and back rounds it down to a whole
/// millisecond, which at 44.1 kHz is up to 44 frames of the delay handed back.
pub fn mixDelayToFrames(now_frames: u64, delay_ms: i32, sample_rate: u32) u64 {
    const delay_ns: i96 = @as(i96, @max(delay_ms, 0)) * std.time.ns_per_ms;
    return now_frames +| @as(u64, @intCast(@divTrunc(delay_ns * @as(i96, sample_rate), std.time.ns_per_s)));
}

/// A peak soft-limiter as a custom miniaudio node: passes audio below the knee
/// untouched and saturates peaks toward unity so a bus can't clip.
pub const LimiterNode = extern struct {
    base: ma.ma_node_base,

    const knee: f32 = 0.7;
    /// tanh(8) is 0.9999998, so the shaped output has already reached 1.0 in f32
    /// by there: input past this point can saturate instead of being tabulated.
    const clip_max: f32 = 8.0;
    const clip_table_bits: comptime_int = 10;
    const clip_table_len: usize = 1 << clip_table_bits;
    /// tanh sampled over [0, clip_max]. softClip runs on the audio thread for
    /// every sample above the knee, where the libm call was the entire cost of
    /// the node; the curve is smooth enough that linear interpolation across
    /// these intervals stays far below an f32 ULP of the shaped output.
    const clip_table: [clip_table_len + 1]f32 = blk: {
        @setEvalBranchQuota(1_000_000);
        var t: [clip_table_len + 1]f32 = undefined;
        for (0..clip_table_len + 1) |i| {
            // tanh via its exponential form: std.math.tanh is not comptime-
            // evaluable, so the table could not be built as a constant.
            const x: f64 = @as(f64, @floatFromInt(i)) * clip_max / clip_table_len;
            const e2x = std.math.pow(f64, std.math.e, 2.0 * x);
            t[i] = @floatCast((e2x - 1.0) / (e2x + 1.0));
        }
        break :blk t;
    };

    /// tanh over [0, clip_max], interpolated from clip_table. Saturates to 1.0
    /// above the table and passes NaN through, so a non-finite input still
    /// reaches the output as non-finite instead of becoming full scale.
    fn tanhClip(over: f32) f32 {
        if (!(over <= clip_max)) return if (over > clip_max) 1.0 else std.math.nan(f32);
        // clip_table_len/clip_max == 128 exactly (1024/8, both powers of two),
        // so this multiply is bit-identical to the divide form and drops the
        // per-sample divide from the limiter's audio-thread loop.
        const pos = over * 128.0;
        const idx: usize = @intFromFloat(@min(pos, 1023.0));
        const frac = pos - @as(f32, @floatFromInt(idx));
        const lo = clip_table[idx];
        return lo + (clip_table[idx + 1] - lo) * frac;
    }

    /// 1/(1-knee) as a comptime constant: softClip's per-sample divide by
    /// (1-knee) becomes a multiply by its exact reciprocal literal. The
    /// literal is the f32 nearest 10/3, so over computed here can differ by
    /// 1 ulp from the divide form; tanhClip's interpolation already differs
    /// from libm tanh by far more (test bounds 1e-5), and nothing compares
    /// this curve bit-for-bit.
    const inv_span: f32 = 1.0 / (1.0 - knee);

    pub fn softClip(x: f32) f32 {
        // One test covers both: NaN fails both comparisons and falls
        // through, exactly as the knee test plus the explicit NaN guard did.
        if (x >= -knee and x <= knee) return x;
        const a = @abs(x);
        const over = (a - knee) * inv_span;
        const shaped = knee + (1.0 - knee) * tanhClip(over);
        // `x < 0` is false for NaN, so NaN returns shaped = knee + span *
        // tanhClip(NaN). tanhClip passes NaN through (`!(over <= clip_max)`
        // with over NaN, and `over > clip_max` false), so shaped is NaN and
        // the result is NaN without a sign -- the same non-finite value the
        // explicit guard returned (x itself, NaN).
        return if (x < 0) -shaped else shaped;
    }
    fn process(_: ?*ma.ma_node, ppIn: [*c][*c]const f32, pInCount: [*c]u32, ppOut: [*c][*c]f32, pOutCount: [*c]u32) callconv(.c) void {
        const n = @min(pInCount.*, pOutCount.*);
        const in = ppIn[0];
        const out = ppOut[0];
        // Loop over the frame count, stepping both channels in one iteration:
        // the per-sample form compared `i < n * 2` on every sample, where
        // this halves the compares and reuses softClip's call frame for the
        // pair. Same samples, same order, same values.
        var f: usize = 0;
        const nf: usize = n;
        while (f < nf) : (f += 1) {
            out[f * 2] = softClip(in[f * 2]);
            out[f * 2 + 1] = softClip(in[f * 2 + 1]);
        }
        pInCount.* = n;
        pOutCount.* = n;
    }
    const vtable = ma.ma_node_vtable{
        .onProcess = &process,
        .onGetRequiredInputFrameCount = null,
        .inputBusCount = 1,
        .outputBusCount = 1,
        .flags = 0,
    };
};

/// A peak compressor as a custom miniaudio node: smoothly reduces gain on signal
/// above the threshold by the given ratio (envelope follower with fast attack /
/// slow release).
pub const CompressorNode = extern struct {
    base: ma.ma_node_base,
    env: f32 = 1.0,

    const threshold: f32 = 0.5;
    const ratio: f32 = 4.0;
    const attack: f32 = 0.25; // per-sample smoothing toward a lower gain
    const release: f32 = 0.0015; // slower recovery
    pub fn process(node: ?*ma.ma_node, ppIn: [*c][*c]const f32, pInCount: [*c]u32, ppOut: [*c][*c]f32, pOutCount: [*c]u32) callconv(.c) void {
        const self: *CompressorNode = @ptrCast(@alignCast(node.?));
        const n = @min(pInCount.*, pOutCount.*);
        const in = ppIn[0];
        const out = ppOut[0];
        // The envelope lives in a local for the whole block and is written back
        // once. Read and written through `self` per frame, it is a load the
        // compiler cannot hoist across the writes to `out` (which may alias the
        // node), so every frame paid a dependent load on the audio thread.
        var env: f32 = self.env;
        // A poisoned envelope from an earlier block would multiply every
        // later frame by NaN for the life of the bus: restart at unity.
        if (!std.math.isFinite(env) or env <= 0) env = 1.0;
        var f: usize = 0;
        while (f < n) : (f += 1) {
            const l = in[f * 2];
            const r = in[f * 2 + 1];
            // Quiet-or-NaN frame at unity envelope: target = 1, coef = release,
            // env += (1 - env) * release is still an update unless env == 1,
            // where it adds exactly 0.0 * release = +0.0 (env stays +1.0;
            // 1.0 + 0.0 == 1.0) and l * 1.0 == l bit for bit, -0.0 * 1.0 == -0.0
            // included. @max absorbs a NaN operand (NaN peak reads as the other
            // channel), so no per-sample isFinite check is owed here beyond the
            // peak test the block already made. Silence between peaks is the
            // common case on a bus, and it need not pay the envelope smoothing
            // or the two unity multiplies per frame.
            const peak = @max(@abs(l), @abs(r));
            if (env == 1.0 and !(peak > threshold)) {
                out[f * 2] = l;
                out[f * 2 + 1] = r;
                continue;
            }
            var target: f32 = 1.0;
            // A non-finite peak (Inf from a crafted stream) made the target
            // Inf/Inf = NaN, and one NaN step pinned env at NaN forever after.
            // A NaN sample already fails `peak > threshold`, so only Inf needs
            // the guard: treat it as the loudest finite peak instead.
            if (peak > threshold) {
                target = if (std.math.isInf(peak)) 1.0 / ratio else (threshold + (peak - threshold) / ratio) / peak;
            }
            const coef: f32 = if (target < env) attack else release;
            env += (target - env) * coef;
            out[f * 2] = l * env;
            out[f * 2 + 1] = r * env;
        }
        self.env = env;
        pInCount.* = n;
        pOutCount.* = n;
    }
    const vtable = ma.ma_node_vtable{
        .onProcess = &process,
        .onGetRequiredInputFrameCount = null,
        .inputBusCount = 1,
        .outputBusCount = 1,
        .flags = 0,
    };
};

/// A v9 mixer bus: a miniaudio sound group that samples route their output to,
/// so a submix can be controlled (volume) independently of the master.
pub const MixBus = struct {
    group: ma.ma_sound_group,
    index: i32,
    driver: *DigitalDriver,
    limiter: ?*LimiterNode = null,
    compressor: ?*CompressorNode = null,

    pub fn setVolume(self: *MixBus, vol: f32) void {
        ma.ma_sound_group_set_volume(&self.group, vol);
    }

    /// Insert the node into the bus's single effect slot, wiring it between the
    /// bus and the engine endpoint. No-op when the slot is already occupied.
    fn installEffect(self: *MixBus, comptime Node: type, slot: *?*Node) void {
        if (slot.* != null) return;
        const eng = &self.driver.engine;
        const node = self.driver.allocator.create(Node) catch |err| {
            // No error channel on this void API; say why the effect is absent
            // or a later query will lie.
            log("MixBus: {s} node allocation failed ({any})\n", .{ @typeName(Node), err });
            return;
        };
        var chans = [_]u32{2};
        var cfg = ma.ma_node_config_init();
        cfg.vtable = &Node.vtable;
        cfg.inputBusCount = 1;
        cfg.outputBusCount = 1;
        cfg.pInputChannels = &chans;
        cfg.pOutputChannels = &chans;
        const init_result = ma.ma_node_init(ma.ma_engine_get_node_graph(eng), &cfg, null, @ptrCast(node));
        if (init_result != ma.MA_SUCCESS) {
            // Same reasoning as the allocation failure above: the slot stays
            // empty, so a later query reports the effect as off with no reason
            // anywhere for the operator to find.
            log("MixBus: {s} node init failed with {d} ({s})\n", .{ @typeName(Node), init_result, root.maResultDescription(init_result) });
            self.driver.allocator.destroy(node);
            return;
        }
        // A bus that never reaches the endpoint is silent, so a failed attach
        // says so rather than leaving the node initialized and unwired.
        const attach_endpoint = ma.ma_node_attach_output_bus(@ptrCast(node), 0, ma.ma_engine_get_endpoint(eng), 0);
        if (attach_endpoint != ma.MA_SUCCESS) {
            log("MixBus: {s} node could not attach to the endpoint ({d}); the effect is removed\n", .{ @typeName(Node), attach_endpoint });
            ma.ma_node_uninit(@ptrCast(node), null);
            self.driver.allocator.destroy(node);
            return;
        }
        // The group's own attach is the one that decides whether the bus is
        // heard at all. Left unchecked, a failure here silences the bus and
        // still records the effect in the slot, so every later query reports a
        // filtered bus that is producing nothing. Undo and leave the slot
        // empty, which the queries already read as "effect off".
        const attach_group = ma.ma_node_attach_output_bus(@ptrCast(&self.group.engineNode), 0, @ptrCast(node), 0);
        if (attach_group != ma.MA_SUCCESS) {
            log("MixBus: {s} node could not take the bus's output ({d}); the effect is removed\n", .{ @typeName(Node), attach_group });
            _ = ma.ma_node_attach_output_bus(@ptrCast(&self.group.engineNode), 0, ma.ma_engine_get_endpoint(eng), 0);
            ma.ma_node_uninit(@ptrCast(node), null);
            self.driver.allocator.destroy(node);
            return;
        }
        slot.* = node;
    }

    /// Route the bus straight back to the endpoint, then free the node.
    fn removeEffect(self: *MixBus, comptime Node: type, slot: *?*Node) void {
        const node = slot.* orelse return;
        // This attach decides whether the bus is heard at all once the effect
        // is freed. Leaving it unchecked freed a node the group still pointed
        // at: every lookups path then reported "effect off" while the audio
        // thread walked a freed node, and the bus went silent if it survived.
        // Keep the effect installed instead: the bus stays heard through it,
        // and a later removal retries the reattach.
        const reattach = ma.ma_node_attach_output_bus(@ptrCast(&self.group.engineNode), 0, ma.ma_engine_get_endpoint(&self.driver.engine), 0);
        if (reattach != ma.MA_SUCCESS) {
            log("MixBus: {s} node removal failed to reattach the bus to the endpoint ({d}: {s}); the effect stays installed so the bus is not left wired to a freed node\n", .{ @typeName(Node), reattach, root.maResultDescription(reattach) });
            return;
        }
        ma.ma_node_uninit(@ptrCast(node), null);
        self.driver.allocator.destroy(node);
        slot.* = null;
    }

    /// Insert (on) or remove (off) a peak limiter between this bus and the
    /// engine endpoint.
    pub fn enableLimiter(self: *MixBus, on: bool) void {
        if (!on) {
            self.removeEffect(LimiterNode, &self.limiter);
            return;
        }
        // One effect node per bus: tear down a compressor first, else both
        // would attach to the same insert point and the second attach would
        // orphan (and leak) the first while corrupting the bus routing.
        if (self.compressor != null) self.removeEffect(CompressorNode, &self.compressor);
        self.installEffect(LimiterNode, &self.limiter);
    }

    /// Install (or, with on=false, remove) a compressor between this bus and the
    /// engine endpoint. One effect node per bus; installing replaces any
    /// existing limiter on the slot.
    pub fn installCompressor(self: *MixBus, on: bool) void {
        if (!on) {
            self.removeEffect(CompressorNode, &self.compressor);
            return;
        }
        if (self.limiter != null) self.removeEffect(LimiterNode, &self.limiter);
        self.installEffect(CompressorNode, &self.compressor);
    }

    /// Route a sample's output through this bus instead of straight to the
    /// engine endpoint. Returns true on success.
    pub fn route(self: *MixBus, s: *Sample) bool {
        if (!s.is_initialized) return false;
        return ma.ma_node_attach_output_bus(
            @ptrCast(&s.sound.engineNode),
            0,
            @ptrCast(&self.group.engineNode),
            0,
        ) == ma.MA_SUCCESS;
    }
};

pub const SampleStatus = enum(u32) {
    free = 1, // SMP_FREE
    done = 2, // SMP_DONE
    playing = 4, // SMP_PLAYING
    stopped = 8, // SMP_STOPPED
    playing_but_released = 16, // SMP_PLAYINGBUTRELEASED
};

/// DIG_F_* format codes (mss.h): the low bits of a format word name the raw
/// PCM layout, the masks above 3 are the flags a caller ORs into the same
/// word. One place names them all, so a second spelling of a bit cannot drift
/// from the first: `multi_channel` (16) packs the channel count in the high
/// 16 bits (8.0+ only; pre-8.0 bit 16 meant `using_asi`).
pub const DigFormat = enum(u32) {
    mono_8 = 0, // DIG_F_MONO_8
    mono_16 = 1, // DIG_F_MONO_16
    stereo_8 = 2, // DIG_F_STEREO_8
    stereo_16 = 3, // DIG_F_STEREO_16
    _,
};

pub const dig_f_16bits_mask: u32 = 1; // DIG_F_16BITS_MASK
pub const dig_f_stereo_mask: u32 = 2; // DIG_F_STEREO_MASK
pub const dig_f_using_asi_mask: u32 = 16; // DIG_F_USING_ASI (pre-8.0)
pub const dig_f_multichannel_mask: u32 = 16; // DIG_F_MULTICHANNEL_MASK (8.0+)

/// QSTAT_* codes AIL_quick_status reports (its own enum, not SMP_*).
pub const QuickStatus = enum(u32) {
    done = 1, // QSTAT_DONE
    loaded = 2, // QSTAT_LOADED
    playing = 3, // QSTAT_PLAYING
    _,
};

/// Deepest system-state stack AIL_system_state_level can report: the depth
/// crosses into the API's u8 at the 256th level. The stack is capped here and
/// its capacity reserved at init so a push inside the cap cannot fail to grow.
pub const max_system_state_level: usize = 255;

/// Most mixer buses one driver holds. Each bus is a miniaudio sound group in
/// the engine's node graph, and the only release is freeAllBusses, so this
/// cap is what bounds the graph against a caller that allocates in a loop.
pub const max_mixer_buses: usize = 64;

/// A 64-bit reading, captured exactly once, on targets whose atomics are not
/// 64 bits wide. `std.atomic.Value(i64)` is not lock-free on x86, and
/// `@atomicLoad` on it does not compile for x86-windows, the target the DLL
/// ships for, so a 64-bit atomic field breaks that build outright. The value
/// is two 32-bit halves behind a state word instead.
///
/// The state word is what makes this exactly-once and not merely lock-free:
/// two callers racing the first read must not each write a different origin.
/// The writer claims the value with a compare-exchange out of state 0, so only
/// one of them owns the halves; the loser's read spins through state 1 and
/// then sees the winner's number. State 2 is stored with .release after both
/// halves, and the reader's .acquire load of it is what makes that pair
/// visible, so no reader can observe one half from the winning write and the
/// other from before it.
const CapturedOnceI64 = struct {
    /// 0 nothing captured, 1 a caller owns the capture, 2 both halves written.
    state: std.atomic.Value(u32) = .init(0),
    lo: std.atomic.Value(u32) = .init(0),
    hi: std.atomic.Value(u32) = .init(0),

    /// The captured value, or null while nothing has been captured. A caller
    /// that reads null and then calls capture is one caller among any number
    /// racing it; capture resolves the race, it does not create it.
    fn read(self: *const CapturedOnceI64) ?i64 {
        while (true) {
            switch (self.state.load(.acquire)) {
                0 => return null,
                2 => break,
                else => std.atomic.spinLoopHint(),
            }
        }
        const bits = (@as(u64, self.hi.load(.monotonic)) << 32) | @as(u64, self.lo.load(.monotonic));
        return @bitCast(bits);
    }

    /// Capture `v` unless some caller already has, and return the value in
    /// force afterwards, so a caller that lost the race measures from the
    /// origin that won rather than from the one it proposed.
    fn capture(self: *CapturedOnceI64, v: i64) i64 {
        if (self.state.cmpxchgStrong(0, 1, .acquire, .monotonic) == null) {
            const bits: u64 = @bitCast(v);
            self.lo.store(@truncate(bits), .monotonic);
            self.hi.store(@truncate(bits >> 32), .monotonic);
            self.state.store(2, .release);
            return v;
        }
        return self.read() orelse v;
    }
};

pub const DigitalDriver = struct {
    engine: ma.ma_engine,
    allocator: std.mem.Allocator,
    // Outstanding opens of this driver. AIL_open_digital_driver and
    // AIL_waveOutOpen are two names for the same process-wide device, so a game
    // may hold the same handle through both and release it through both; the
    // driver lives until the last one does. Counting opens is what makes the
    // two close paths symmetric, instead of each one tearing down a device the
    // other still owns.
    refs: std.atomic.Value(usize) = std.atomic.Value(usize).init(1),
    providers: std.ArrayListUnmanaged(*root.Provider),
    timers: std.ArrayListUnmanaged(*root.Timer),
    samples: std.ArrayListUnmanaged(*Sample),
    // Miles 6's master volume, 0..127 as given; each sample's level scales it
    // to 0..128 (root.v6Scale128) on use, so the scaled form is not stored twice.
    v6_master_volume: i32 = 127,
    // v9 system-state stack: saved master-volume per push level. The depth is
    // the level count, and pop restores the volume its own push saved, so the
    // two have to stay in step. Growth is reserved up front (see init) and the
    // depth capped at max_system_state_level, which leaves no way for a push to
    // be recorded without a saved value or for a pop to reach a value no push
    // put there.
    system_state_stack: std.ArrayListUnmanaged(f32) = .empty,
    // v9 bus mixer: submix groups samples can be routed to.
    buses: std.ArrayListUnmanaged(*MixBus) = .empty,
    // Per-mix callback (AILMIXERCB) invoked from the engine's process hook.
    mix_callback: ?*const fn (?*DigitalDriver) callconv(.winapi) void = null,
    // Engine channel count captured once at init: ma_engine_get_channels
    // walks the node graph (bus count check + bus lookup) per call, and
    // mixDispatch ran it per mixed block on the audio thread.
    engine_channels: u32 = 2,
    // Engine sample rate captured at the same moment, for the same reason:
    // ma_engine_get_sample_rate is a pointer chase through the device with a
    // fallback recompute, and the per-call readers (rate reads below,
    // setVolumePanF's channel test, reverb's node rebuild, low-pass) ran it
    // on every call. The engine's rate is fixed at init, never changed.
    engine_sample_rate: u32 = 44100,
    samples_3d: std.ArrayListUnmanaged(*Sample3D) = .empty,
    // Monotonic reading (ns) of the last AIL_serve, so the sources that asked
    // for automatic 3D dead reckoning advance by the time the frame took. ns,
    // not ms: a game serving at 240 Hz produces a 4.17 ms frame, and a ms-truncated
    // delta drops every serve but the one that happens to cross a ms boundary.
    last_serve_ns: i64 = 0,
    // Whether last_serve_ns holds a reading yet. The clock origin is a valid
    // ns value (a virtual clock installed at 0 reads 0), so the first serve is
    // marked by a flag rather than by a sentinel reading.
    serve_started: bool = false,
    // Origin of the virtual engine clock (see engineTimeFrames): the library
    // reading captured on first use under a virtual clock, which every later
    // reading is measured from.
    virtual_base_ns: CapturedOnceI64 = .{},
    rolloff_factor: f32 = 1.0,
    doppler_factor: f32 = 1.0,
    distance_factor: f32 = 1.0,
    room_type: i32 = 0,
    speaker_type: i32 = 0,
    // MSS v7 unified-API master-reverb / room state (stored; queried back).
    v7_master_reverb_decay: f32 = 0.0,
    v7_master_reverb_predelay: f32 = 0.0,
    v7_master_reverb_damping: f32 = 0.0,
    v7_master_reverb_dry: f32 = 1.0,
    // SDK genericdig.cpp inits reverb[0].master_wet = 1.0F (a NEUTRAL multiplier
    // for per-sample wet sends -- not added reverb, since samples default to
    // wet_level 0). Defaulting it to 0 would zero all sample reverb.
    v7_master_reverb_wet: f32 = 1.0,
    v7_room_type: i32 = 0,
    // DSP processor callbacks [input_stage, output_stage]. Stored for query
    // round-tripping; not invoked (miniaudio manages its own processing graph).
    driver_processors: [2]usize = .{ 0, 0 },
    // Filters opened against this driver (tracked for cleanup on driver close).
    filters: std.ArrayListUnmanaged(*root.Filter) = .empty,

    pub fn init(allocator: std.mem.Allocator, frequency: u32, _: i32, channels: u32) !*DigitalDriver {
        log("DigitalDriver.init called: freq={d}, channels={d}\n", .{ frequency, channels });
        const self = try allocator.create(DigitalDriver);
        log("DigitalDriver.init: self={*}\n", .{@as(*anyopaque, self)});
        self.* = .{
            .engine = undefined,
            .allocator = allocator,
            .providers = .empty,
            .timers = .empty,
            .samples = .empty,
            .samples_3d = .empty,
        };
        // Reserve the whole system-state stack here rather than growing it on
        // the first push. A push that cannot grow the stack raises the level
        // count by one less than the push itself, and the next pop then restores
        // the volume an earlier level saved. Reserving up front makes every push
        // inside the cap infallible, so the count and the saved values cannot
        // come apart.
        // The serve baseline is not seeded here: serve() takes its first
        // reading itself (serve_started), so the opening frame advances every
        // auto-updating 3D source by its own duration rather than by the whole
        // process uptime.
        self.system_state_stack.ensureTotalCapacity(allocator, max_system_state_level) catch |err| {
            log("DigitalDriver.init: system-state stack reservation failed ({any})\n", .{err});
            allocator.destroy(self);
            return error.OutOfMemory;
        };
        // Every failure below frees `self`, and the reservation it holds would
        // go with it: the struct the list lived in is gone, so the capacity
        // stays allocated for the life of the process. ma_engine_init fails
        // whenever the backend cannot hand over a device, which a game that
        // probes for audio retries.
        errdefer self.system_state_stack.deinit(allocator);
        var config = ma.ma_engine_config_init();
        if (@import("builtin").is_test) {
            config.noDevice = ma.MA_TRUE;
        }
        // Clamp to miniaudio's supported ranges; insane values (e.g. a 2-billion
        // channel count from a bogus AIL_quick_startup call) otherwise abort
        // inside ma_engine_init. The ceilings are miniaudio's own constants, so
        // a vendored-header bump moves them with the library instead of leaving
        // literals behind.
        config.sampleRate = if (frequency == 0) 44100 else @min(frequency, @as(u32, @intCast(ma.ma_standard_sample_rate_max)));
        config.channels = if (channels == 0) 2 else @min(channels, @as(u32, @intCast(ma.MA_MAX_CHANNELS)));
        // Each sound is resampled to the mix rate on its own, by the resampler
        // miniaudio also uses for pitch and Doppler. miniaudio switches that
        // one's low-pass filter off (lpfOrder 0, ma_engine_config_init), so
        // upsampling a 22050 Hz sound to a 44100 Hz mix by bare linear
        // interpolation left its mirror image at 11-22 kHz, 30-45 dB down;
        // with the filter on the image goes and a 44100 Hz sound (speech)
        // keeps its whole range. Real Miles 6 avoids the image by mixing at
        // the rate the game opens it at, 22050 Hz for NOLF, which drops that
        // range too.
        config.pitchResampling = ma.ma_resampler_config_init(ma.ma_format_f32, 0, 0, 0, ma.ma_resample_algorithm_linear);
        config.pitchResampling.linear.lpfOrder = ma.MA_MAX_FILTER_ORDER;
        config.onProcess = &mixDispatch; // drives AIL_register_mix_callback
        config.pProcessUserData = self;
        // Seed from the config so a block mixed during init already reads
        // the right count; refreshed from the live engine below.
        self.engine_channels = config.channels;
        self.engine_sample_rate = config.sampleRate;
        const result = ma.ma_engine_init(&config, &self.engine);
        if (result != ma.MA_SUCCESS) {
            log("ma_engine_init failed: {d} ({s})\n", .{ result, root.maResultDescription(result) });
            allocator.destroy(self);
            return error.EngineInitFailed;
        }
        // Both pointers have to be checked: ma_engine_init reports success on a
        // machine with no output device, leaving pDevice set and pContext null,
        // and reading the backend out of it then crashes the process on what is
        // only a diagnostic line.
        if (self.engine.pDevice) |device| {
            if (device.*.pContext != null) {
                log("ma_engine_init success. Backend: {s}\n", .{ma.ma_get_backend_name(device.*.pContext.*.backend)});
            } else {
                log("ma_engine_init success. (No Device)\n", .{});
            }
        } else {
            log("ma_engine_init success. (No Device)\n", .{});
        }
        // Cache the fixed engine channel count and rate for the audio-thread
        // hook and the getters: set once here, read per block/call, never
        // recomputed. get_sample_rate falls back to the device rate when the
        // engine has none, so reading the live engine keeps that fallback.
        self.engine_channels = ma.ma_engine_get_channels(&self.engine);
        self.engine_sample_rate = ma.ma_engine_get_sample_rate(&self.engine);

        // MSS computes Doppler with SPEED_OF_SOUND = 0.355 m/ms (wavefile.cpp),
        // comparing it directly to the raw game-supplied velocities (distance_
        // factor / doppler_factor both default to 1). miniaudio defaults to
        // 343.3 m/s, so the SAME velocity would yield a ~1000x weaker pitch
        // shift. Match MSS's constant so Doppler is at the right scale (first
        // order it then equals MSS's c/(c+v); the OpenAL form diverges only
        // near the speed of sound, where both clamp).
        if (ma.ma_engine_get_listener_count(&self.engine) > 0) {
            ma.ma_spatializer_listener_set_speed_of_sound(&self.engine.listeners[0], mss_speed_of_sound);
        }

        // Track the handle before publishing it: a driver missing from the
        // table is misclassified as a Sample3D by the 3D setters, which would
        // write a listener position through the wrong layout.
        if (!root.registerDriver(self)) {
            ma.ma_engine_uninit(&self.engine);
            allocator.destroy(self);
            return error.DriverHandleUntrackable;
        }
        root.setLastDigitalDriver(self);
        return self;
    }

    /// One mixed sample held to full scale, as Miles 6 saturates its mix:
    /// the build buffer's 32-bit sums go to the output through `packssdw`
    /// (or compares against 0x7FFF / -0x8000), a hard clip with no soft knee.
    /// NaN becomes silence, not full scale.
    pub fn clipToFullScale(x: f32) f32 {
        // The clamp is branchless; the guard tests the input, because Zig's
        // @min/@max resolve a NaN operand to the other operand (so a NaN
        // input would clamp to a bound), while the branched form mapped
        // NaN to silence. Finite x and +/-Inf clamp identically either way.
        const clamped = @max(-1.0, @min(1.0, x));
        return if (x == x) clamped else 0.0;
    }

    /// Engine onProcess hook: fires once per mixed block on the audio thread.
    /// The engine mixes in f32 and hands the device the block as it is: sounds
    /// that sum past full scale (1.10 measured in a game) reached a float
    /// device unclipped, to be clipped -- or not -- by whatever sits after it,
    /// and an integer device's conversion clipped them only on that path. The
    /// block is clipped here, before it leaves the mixer, whatever the format.
    pub fn mixDispatch(user: ?*anyopaque, frames: [*c]f32, frame_count: u64) callconv(.c) void {
        const self: *DigitalDriver = @ptrCast(@alignCast(user orelse return));
        if (frames != null and frame_count > 0) {
            const total: usize = @intCast(frame_count * self.engine_channels);
            for (frames[0..total]) |*v| v.* = clipToFullScale(v.*);
        }
        // Read on the audio thread; written on the app thread via
        // AIL_register_mix_callback. Atomic to avoid a torn/half-published pointer.
        if (@atomicLoad(?*const fn (?*DigitalDriver) callconv(.winapi) void, &self.mix_callback, .acquire)) |cb| cb(self);
    }

    /// Allocate a new mixer bus (a miniaudio sound group) samples can route to.
    /// The count is capped at max_mixer_buses: no per-bus release exists
    /// (only freeAllBusses), so an uncapped allocate in a loop would hold one
    /// node-graph group per call for the life of the driver.
    pub fn allocateBus(self: *DigitalDriver) ?*MixBus {
        if (self.buses.items.len >= max_mixer_buses) {
            log("allocateBus: bus cap ({d}) reached; no mixer bus was created\n", .{max_mixer_buses});
            return null;
        }
        // AIL_allocate_bus reports only "no bus". Three different failures
        // reach it, so each says which one, naming the bus index the driver
        // would have given it.
        const bus = self.allocator.create(MixBus) catch |err| {
            log("allocateBus: bus {d} could not be allocated ({any}); no mixer bus was created\n", .{ self.buses.items.len, err });
            return null;
        };
        bus.* = .{ .group = undefined, .index = @intCast(self.buses.items.len), .driver = self };
        const init_result = ma.ma_sound_group_init(&self.engine, 0, null, &bus.group);
        if (init_result != ma.MA_SUCCESS) {
            log("allocateBus: bus {d} sound group init failed ({d}: {s})\n", .{ bus.index, init_result, root.maResultDescription(init_result) });
            self.allocator.destroy(bus);
            return null;
        }
        self.buses.append(self.allocator, bus) catch |err| {
            log("allocateBus: bus {d} could not be added to the driver's bus list ({any}); no mixer bus was created\n", .{ bus.index, err });
            ma.ma_sound_group_uninit(&bus.group);
            self.allocator.destroy(bus);
            return null;
        };
        return bus;
    }

    pub fn busAt(self: *DigitalDriver, index: i32) ?*MixBus {
        if (index < 0 or index >= self.buses.items.len) return null;
        return self.buses.items[@intCast(index)];
    }

    pub fn freeAllBusses(self: *DigitalDriver) void {
        for (self.buses.items) |bus| {
            bus.enableLimiter(false); // detach + free any effect nodes first
            bus.installCompressor(false);
            ma.ma_sound_group_uninit(&bus.group);
            self.allocator.destroy(bus);
        }
        self.buses.clearRetainingCapacity();
    }

    /// Unconditional teardown, ignoring outstanding opens. Shutdown uses it:
    /// the process is going away, so an open the game never closed is not a
    /// reason to leave an audio device running.
    pub fn deinit(self: *DigitalDriver) void {
        root.clearLastDigitalDriver(self);
        root.unregisterDriver(self);
        self.freeAllBusses();
        self.buses.deinit(self.allocator);
        self.system_state_stack.deinit(self.allocator);
        for (self.providers.items) |p| {
            p.deinit();
        }
        self.providers.deinit(self.allocator);
        for (self.timers.items) |t| {
            t.deinit();
        }
        self.timers.deinit(self.allocator);
        // Free any filters that weren't explicitly closed by the game. Mark
        // driver_is_dead so Filter.deinit skips engine-graph touches (the
        // engine is about to be torn down) and skips updating this list.
        for (self.filters.items) |f| {
            f.driver_is_dead = true;
            f.deinit();
        }
        self.filters.deinit(self.allocator);
        // Tear down all samples before the engine (miniaudio requires this order).
        // Mark driver_is_dead so deinit() skips the swapRemove on these lists.
        for (self.samples.items) |s| {
            s.driver_is_dead = true;
            s.deinit();
        }
        self.samples.deinit(self.allocator);
        for (self.samples_3d.items) |s| {
            s.driver_is_dead = true;
            s.deinit();
        }
        self.samples_3d.deinit(self.allocator);
        ma.ma_engine_uninit(&self.engine);
        self.allocator.destroy(self);
    }

    pub fn loadAllAsi(self: *DigitalDriver, redist_dir: []const u8) void {
        const alloc = self.allocator;
        const names = root.sortedPluginNames(alloc, redist_dir) catch |err| {
            log("loadAllAsi: failed to open directory '{s}': {any}\n", .{ redist_dir, err });
            return;
        };
        defer root.freePluginNames(alloc, &names);
        for (names.items) |name| {
            const full_path = std.fs.path.join(alloc, &.{ redist_dir, name }) catch |err| {
                log("loadAllAsi: cannot build a path for '{s}' in '{s}' ({any})\n", .{ name, redist_dir, err });
                continue;
            };
            // Scoped so the path is released at the end of this entry rather than
            // at the end of the scan: a defer directly in the loop body is scoped
            // to the function, so a directory of N plugins held N path copies.
            {
                defer alloc.free(full_path);
                // One copy of a plugin per process: a rescan (a second
                // AIL_set_redist_directory, a re-open) must not load the same module
                // again and leave both copies in self.providers, and a redist
                // directory that startup already scanned must not pull in a second
                // copy beside the one the application list holds.
                var resolved_buf: [std.fs.max_path_bytes]u8 = undefined;
                const resolved = fs_compat.maybeResolveCaseInsensitivePath(full_path, &resolved_buf) orelse full_path;
                if (root.isPluginLoadedAnywhere(self.providers.items, resolved)) continue;
                const p = root.Provider.load(alloc, full_path) catch |err| {
                    log("loadAllAsi: failed to load plugin '{s}': {any}\n", .{ name, err });
                    continue;
                };
                // Identity is re-checked under the lock that guards both plugin
                // lists, so a scan running alongside this one that registered the
                // same module in between is not answered with a second copy of it.
                // adoptPlugin unloads + logs on its own failure; name the plugin
                // here too, since the scan loop is the operator's context.
                if (!root.adoptPlugin(p, &self.providers)) {
                    log("loadAllAsi: plugin '{s}' was not adopted; its codecs are unavailable from this driver\n", .{name});
                }
            }
        }
    }

    pub fn setMasterVolume(self: *DigitalDriver, volume: f32) void {
        log("DigitalDriver.setMasterVolume: f32={d}\n", .{volume});
        // A non-finite master volume would silence (or blast) every voice for
        // the driver's life; keep the current volume instead.
        if (!std.math.isFinite(volume)) return;
        const volume_result = ma.ma_engine_set_volume(&self.engine, volume);
        if (volume_result != ma.MA_SUCCESS) {
            log("DigitalDriver.setMasterVolume: setting master volume {d} failed ({d}: {s})\n", .{ volume, volume_result, root.maResultDescription(volume_result) });
        }
    }

    pub fn getMasterVolume(self: *DigitalDriver) f32 {
        return ma.ma_engine_get_volume(&self.engine);
    }

    /// MSS scales the Doppler velocity by distance_factor * doppler_factor
    /// (wavefile.cpp: `velocity *= D3D->distance_factor * D3D->doppler_factor`).
    /// miniaudio's per-sound doppler factor multiplies the velocity the same
    /// way, so feeding it the product reproduces both knobs.
    pub fn effectiveDoppler(self: *const DigitalDriver) f32 {
        // Both factors are finite (their setters reject non-finite values),
        // but the product of two large ones overflows f32: saturate at the
        // composition point, as the stored factors themselves stay verbatim
        // for their getters.
        return finiteSaturated(self.distance_factor * self.doppler_factor);
    }

    /// AIL_serve: advance every source that asked for automatic 3D position
    /// updating by the time since the previous serve. A source the app drives by
    /// hand (AIL_update_3D_position) is not touched here, so the two ways of
    /// moving a source never both apply to it.
    pub fn serve(self: *DigitalDriver) void {
        const now = root.nowNs();
        // The first serve after the driver opened has no previous frame to
        // measure against, so the process uptime that preceded it is not a
        // frame time: integrating it would teleport every moving source by
        // velocity * uptime on the frame the driver is first served.
        if (!self.serve_started) {
            self.serve_started = true;
            self.last_serve_ns = now;
            return;
        }
        const dt: f32 = @floatCast(@as(f64, @floatFromInt(@max(0, now - self.last_serve_ns))) / std.time.ns_per_ms);
        self.last_serve_ns = now;
        // Elapsed is non-negative and bounded by the i64 cast to f32, so dt
        // is finite for the whole frame; the auto step needs no per-sample
        // finite check (the public updatePosition still guards its callers).
        for (self.samples_3d.items) |s| s.updatePositionAuto(dt);
    }

    /// Count playing samples, stopping once `cap` have been seen. Pass
    /// `std.math.maxInt(u32)` for the exact total. A caller whose result
    /// saturates below the real total (AIL_digital_CPU_percent divides by a
    /// nominal 32-voice budget and clamps at 100) gains nothing from the tail
    /// of the list, and a per-frame poll of a driver holding hundreds of
    /// stopped handles should not walk handles the answer ignores.
    fn countPlaying(list: anytype, cap: u32, count: *u32) void {
        for (list) |s| {
            if (s.status() == .playing) {
                count.* += 1;
                if (count.* >= cap) return;
            }
        }
    }

    pub fn getActiveSampleCount(self: *DigitalDriver, cap: u32) u32 {
        if (cap == 0) return 0;
        var count: u32 = 0;
        countPlaying(self.samples.items, cap, &count);
        return count;
    }

    pub fn get3DActiveSampleCount(self: *DigitalDriver, cap: u32) u32 {
        if (cap == 0) return 0;
        var count: u32 = 0;
        countPlaying(self.samples_3d.items, cap, &count);
        return count;
    }

    /// Combined playing count across both handle lists, capped once:
    /// saturates at `cap` and stops walking as soon as the budget is spent.
    /// Callers that scale the sum by one budget (the CPU-percent polls) gain
    /// nothing from counting each list up to the budget separately --
    /// 32 playing 2D samples already saturate a 32-voice budget, so the
    /// 3D list the old pair of calls walked next could only repeat the
    /// answer. The walk order (2D then 3D, each as stored) and the
    /// saturated result match the pair of capped counts added together.
    pub fn getActiveSampleCountCombined(self: *DigitalDriver, cap: u32) u32 {
        if (cap == 0) return 0;
        var count: u32 = 0;
        countPlaying(self.samples.items, cap, &count);
        if (count >= cap) return cap;
        countPlaying(self.samples_3d.items, cap, &count);
        return count;
    }

    /// CPU-percent estimate both polls report: playing count over the
    /// nominal 32-voice budget, truncated to an integer percent and
    /// capped at 100. Integer arithmetic keeps the result independent of
    /// float rounding and immune to `@intFromFloat` on a non-finite pct.
    pub fn cpuPercent(self: *DigitalDriver) i32 {
        const active = self.getActiveSampleCountCombined(32);
        return @intCast(@min(@as(u64, active) * 100 / 32, 100));
    }

    // Z is negated on the miniaudio boundary; see Sample3D.setPosition.
    pub fn setListenerPosition(self: *DigitalDriver, x: f32, y: f32, z: f32) void {
        ma.ma_engine_listener_set_position(&self.engine, 0, finiteOrZero(x), finiteOrZero(y), -finiteOrZero(z));
    }

    pub fn setListenerVelocity(self: *DigitalDriver, x: f32, y: f32, z: f32) void {
        ma.ma_engine_listener_set_velocity(&self.engine, 0, finiteOrZero(x), finiteOrZero(y), -finiteOrZero(z));
    }

    pub fn setListenerDirection(self: *DigitalDriver, fx: f32, fy: f32, fz: f32) void {
        // SDK (m3d.cpp) normalizes the listener face on orientation set, so the
        // getter round-trips a unit vector regardless of the input magnitude.
        var v = [3]f32{ fx, fy, fz };
        normalize3(&v);
        ma.ma_engine_listener_set_direction(&self.engine, 0, v[0], v[1], -v[2]);
    }

    pub fn setListenerWorldUp(self: *DigitalDriver, ux: f32, uy: f32, uz: f32) void {
        var v = [3]f32{ ux, uy, uz }; // SDK normalizes the listener up vector too
        normalize3(&v);
        ma.ma_engine_listener_set_world_up(&self.engine, 0, v[0], v[1], -v[2]);
    }

    // Every listener getter undoes the negation its setter applied.
    fn fromMSS(v: ma.ma_vec3f) ma.ma_vec3f {
        return .{ .x = v.x, .y = v.y, .z = -v.z };
    }

    pub fn getListenerPosition(self: *DigitalDriver) ma.ma_vec3f {
        return fromMSS(ma.ma_engine_listener_get_position(&self.engine, 0));
    }

    pub fn getListenerVelocity(self: *DigitalDriver) ma.ma_vec3f {
        return fromMSS(ma.ma_engine_listener_get_velocity(&self.engine, 0));
    }

    pub fn getListenerDirection(self: *DigitalDriver) ma.ma_vec3f {
        return fromMSS(ma.ma_engine_listener_get_direction(&self.engine, 0));
    }

    pub fn getListenerWorldUp(self: *DigitalDriver) ma.ma_vec3f {
        return fromMSS(ma.ma_engine_listener_get_world_up(&self.engine, 0));
    }

};

pub const SamplePcmFormat = struct {
    channels: u16,
    bits: u16,
};

/// The two source-format facts a WAV load derives from its `fmt ` chunk:
/// bytes-per-frame (`AIL_sample_granularity`'s basis) and, for IMA ADPCM, the
/// block size and frames per block a byte position converts through. One walk
/// for both: a loader that asked each helper separately re-walked the chunk
/// list and re-read the same six fmt bytes for every sample loaded. `bpf` is
/// null exactly where the old per-frame helper answered null (not a WAV, no
/// readable fmt, a zero channel or bit count); `adpcm` is null for any other
/// format or a block no larger than its per-channel headers.
const WavSourceFormat = struct { bpf: ?u32, adpcm: ?[2]u32 };

fn wavSourceFormat(data: []const u8) WavSourceFormat {
    var out: WavSourceFormat = .{ .bpf = null, .adpcm = null };
    if (data.len < 44) return out;
    if (!std.mem.eql(u8, data[0..4], "RIFF") or !std.mem.eql(u8, data[8..12], "WAVE")) return out;
    var off: usize = 12;
    while (off + 8 <= data.len) {
        const tag = data[off .. off + 4];
        const csize = std.mem.readInt(u32, data[off + 4 .. off + 8][0..4], .little);
        off += 8;
        if (std.mem.eql(u8, tag, "fmt ") and csize >= 16 and off + 16 <= data.len) {
            const format_tag = std.mem.readInt(u16, data[off .. off + 2][0..2], .little);
            const channels = std.mem.readInt(u16, data[off + 2 .. off + 4][0..2], .little);
            const bits = std.mem.readInt(u16, data[off + 14 .. off + 16][0..2], .little);
            // Sub-byte bits (e.g. 4) floor to 0 bytes/sample: keep bpf null
            // (the "no readable fmt" answer) rather than a present 0 that
            // src_bpf then stores as a known frame size.
            if (channels != 0 and bits >= 8) {
                out.bpf = @as(u32, channels) * (@as(u32, bits) / 8);
            }
            if (format_tag == 0x11 and channels != 0) {
                const block_align: u32 = std.mem.readInt(u16, data[off + 12 .. off + 14][0..2], .little);
                if (block_align > 4 * @as(u32, channels)) {
                    // 4 header bytes per channel (the first sample among them), then
                    // two 4-bit samples per byte.
                    out.adpcm = .{ block_align, (block_align - 4 * @as(u32, channels)) * 2 / @as(u32, channels) + 1 };
                }
            }
            return out;
        }
        const next = off +| csize +| (csize & 1);
        if (next <= off) return out;
        off = next;
    }
    return out;
}

/// The rate AIL_init_sample seeds a fresh sample with, before any file is
/// loaded. Not 44100: an unloaded sample has no file rate to report, and the
/// SDK reports the seed.
pub const init_sample_default_rate: i32 = 11025;

/// The rate a getter reports for a sample: the app-set rate, then the loaded
/// decoder's native rate, then the AIL_init_sample seed. A Sample and a
/// Sample3D differ only in their fields, so the rule is stated once here and
/// each type forwards to it.
fn resolvePlaybackRate(target_rate: ?f32, decoder: ?*ma.ma_decoder) i32 {
    if (target_rate) |tr| return root.satI32(tr);
    // outputSampleRate is a u32 file-header value that can exceed i32.
    if (decoder) |d| return std.math.cast(i32, d.outputSampleRate) orelse std.math.maxInt(i32);
    return init_sample_default_rate;
}

/// The reflection delay the 6.5/6.6 dry/wet reverb setters drive the engine
/// with when the handle carries none: a delay of zero or less drops the reverb
/// node outright, so the SDK's own default stands in for it.
pub const default_reverb_reflect_time: f32 = 0.05;

pub const Sample = struct {
    driver: *DigitalDriver,
    // Slot this handle occupies in driver.samples, so freeing it unlinks in
    // O(1) instead of scanning every handle the driver still holds. Kept
    // current by reindex on every swapRemove, so a stale value can only come
    // from a driver torn down under the handle, which skips the unlink.
    list_index: usize = 0,
    sound: ma.ma_sound,
    decoder: ?*ma.ma_decoder = null,
    is_initialized: bool = false,
    is_done: std.atomic.Value(bool) = .init(false), // true when all loops exhausted (avoids false .done from ma_sound_at_end)
    is_paused: bool = false, // MSS: paused samples still report SMP_PLAYING (4)
    // The SDK inits a sample to SMP_DONE and only reports SMP_STOPPED after an
    // explicit AIL_stop_sample. This flag distinguishes "never played / done"
    // (SMP_DONE) from "explicitly stopped" (SMP_STOPPED).
    was_stopped: bool = false,
    // Whether the sample has ever been started. The Quick API uses this to tell
    // QSTAT_LOADED (loaded, never played) from QSTAT_DONE (played and finished),
    // since both map to SMP_DONE at the sample level.
    has_played: bool = false,
    volume: f32 = 1.0,
    original_volume: i32 = 127,
    pan: f32 = 0.0, // value handed to miniaudio's balance panner
    original_pan: i32 = 64, // the 0..127 pan the app set (64 = center), for the getter
    // Exact float volume/pan (0..1) the app set via the F32 API (SDK keeps
    // save_volume/save_pan as floats). The F32 getters return these so the
    // round-trip is exact, not quantized through the i32 0..127 fields.
    save_vol_f: f32 = 1.0,
    save_pan_f: f32 = 0.5,
    // 5.1 volume/pan params the app set (AIL_set_sample_51_volume_pan), returned
    // verbatim by its getter. Defaults per wavefile.cpp (save_fb_pan/center/low).
    v51_fb_pan: f32 = 0.5,
    v51_center_level: f32 = 1.0,
    v51_sub_level: f32 = 1.0,
    // MSS low-pass cutoff is normalized 0..1 (1.0 = fully open / no filtering),
    // not Hz. Stored so the getter round-trips even with no filter attached;
    // applied to the attached filter as cutoff*Nyquist Hz. Default 1.0 matches
    // MSS (S->low_pass_cutoff defaults to 1.0F, wavefile.cpp).
    low_pass_cutoff_norm: f32 = 1.0,
    pitch: f32 = 1.0,
    target_rate: ?f32 = null,
    loop_count: i32 = 1,
    loops_remaining: std.atomic.Value(i32) = .init(1),
    loop_start_frame: u64 = 0,
    loop_end_frame: u64 = 0, // 0 = play to end of file
    owned_buffer: ?[]u8 = null,
    driver_is_dead: bool = false,
    eos_callback: std.atomic.Value(usize) = .init(0),
    eob_callback: std.atomic.Value(usize) = .init(0),
    sob_callback: std.atomic.Value(usize) = .init(0),
    pcm_format: ?SamplePcmFormat = null,
    // AILSOUNDINFO channel_mask: ~0U means "default mapping" (standard mono/
    // stereo WAVs); an explicit speaker mask only comes from WAVEFORMATEXTENSIBLE
    // or AIL_set_sample_info. AIL_sample_channel_count returns this verbatim.
    channel_mask: u32 = ~@as(u32, 0),
    // Streaming double-buffer ring count set via AIL_set_sample_buffer_count
    // Ring-buffer count (valid 2..8). SDK AIL_init_sample sets this to 2 via
    // AIL_set_sample_buffer_count(S,2), so 2 is the default for any live sample.
    n_buffers: i32 = 2,
    // Ring head: the slot AIL_load_sample_buffer(MSS_BUFFER_HEAD) resolves to.
    stream_head: i32 = 0,
    // Slot most recently resolved by AIL_load_sample_buffer, or the slot that
    // last drained a stream buffer.
    last_loaded_buffer: std.atomic.Value(i32) = .init(0),
    user_data: [root.user_data_slots]u32 = @splat(0),
    // Bounded memory context for streaming formats loaded from raw pointers (freed on deinit)
    bounded_mem_ctx: ?*BoundedMemCtx = null,
    // Filter attached to this sample (set by AIL_set_sample_filter)
    attached_filter: ?*root.Filter = null,
    // DSP processor callbacks [input_stage, output_stage]. Stored but not
    // actively invoked (miniaudio manages its own processing graph).
    sample_processors: [2]usize = .{ 0, 0 },
    // ADPCM block size hint (stored for round-tripping; miniaudio handles decoding).
    adpcm_block_size: u32 = 0,
    // Double-buffered streaming (MSS AIL_load_sample_buffer ping-pong). When
    // active, `sound` is driven by `stream_src` instead of a decoder.
    stream_src: StreamSource = undefined,
    stream_active: bool = false,
    cached_length_frames: u64 = 0,
    // Source-format bytes-per-frame parsed from the loaded WAV header (channels *
    // bits/8). 0 = unknown (non-WAV / raw): AIL_sample_granularity then falls back
    // to the decoder-output frame size. The SDK's SS_granularity is the SOURCE
    // sample format, not whatever miniaudio decodes to, so this keeps granularity
    // stable and faithful (e.g. mono-8 -> 1, not the decoder's promoted size).
    src_bpf: u32 = 0,
    // An IMA ADPCM source's block size and frames per block (0 for any other
    // format): Miles' loop block offsets are bytes of these blocks.
    src_adpcm_block_align: u32 = 0,
    src_adpcm_frames_per_block: u32 = 0,
    reverb_node: ?*ma.ma_delay_node = null,
    reverb_room_type: f32 = 0.0,
    reverb_level: f32 = 0.0, // wet level
    reverb_dry_level: f32 = 1.0, // dry level (independent of wet; SDK default 1.0)
    reverb_reflect_time: f32 = 0.0,
    // Delay the live delay node was built with. miniaudio takes the delay only
    // at node creation, so this is what a new reflect_time is compared against
    // to decide whether the node has to be rebuilt.
    reverb_delay_frames: u32 = 0,
    // MSS v7 unified-API attenuation hints (stored; queried back).
    v7_obstruction: f32 = 0.0,
    v7_occlusion: f32 = 0.0,
    v7_exclusion: f32 = 0.0,
    v7_rate_factor: f32 = 1.0,
    // v7 unified-API 3D orientation (HSAMPLE). The SDK (m3d.cpp) normalizes both
    // face and up on set and returns the stored vectors; default face = +X,
    // up = +Y (wavefile.cpp). Stored here so the getter round-trips faithfully.
    s3d_face: [3]f32 = .{ 1, 0, 0 },
    s3d_up: [3]f32 = .{ 0, 1, 0 },
    // HSAMPLE.is_3D: set TRUE when a 3D position/segment is specified, cleared on
    // re-init. AIL_sample_3D_position and AIL_set_sample_is_3D return it (S32).
    is_3D: i32 = 0,
    // HSAMPLE.S3D.auto_3D_atten: stored by AIL_set_sample_3D_distances, returned
    // by AIL_sample_3D_distances.
    s3d_auto_atten: i32 = 0,
    // HSAMPLE.S3D.max_dist / min_dist: the source of truth for the 3D distance
    // getter (the SDK stores these in the S3D struct regardless of whether the
    // voice is initialized; miniaudio's get_*_distance is only valid once the
    // ma_sound exists, so a field round-trips uninitialized samples too).
    // Defaults match wavefile.cpp AIL_init_sample: max 200.0, min 1.0.
    s3d_max_dist: f32 = 200.0,
    s3d_min_dist: f32 = 1.0,
    // HSAMPLE.S3D.position / velocity in MSS (left-handed +Z) space -- the source
    // of truth for the AIL_sample_3D_position/velocity getters (the SDK returns
    // S3D.position/velocity verbatim regardless of init state; the ma_sound copy
    // carries the negated Z for miniaudio's right-handed space).
    s3d_pos: [3]f32 = .{ 0, 0, 0 },
    s3d_vel: [3]f32 = .{ 0, 0, 0 },
    // HSAMPLE.S3D cone, in degrees / linear gain -- the source of truth for the
    // AIL_sample_3D_cone getter (the SDK stores DEGS_TO_DIAMS internally and the
    // getter returns DIAMS_TO_DEGS, i.e. the original degrees; outer_volume is
    // stored verbatim). Defaults match wavefile.cpp AIL_init_sample: 360/360/1.0.
    s3d_cone_inner_deg: f32 = 360.0,
    s3d_cone_outer_deg: f32 = 360.0,
    s3d_cone_outer_vol: f32 = 1.0,
    // HSAMPLE.S3D.falloff_function: per-sample 3D falloff callback. Stored and
    // returned by AIL_register_falloff_function_callback (null = engine default).
    falloff_cb: ?*anyopaque = null,
    // v9 sample attributes (synchronized control / buses / system levels).
    v9_id: i32 = 0,
    v9_bus: i32 = 0,
    v9_level_mask: u8 = 0xFF,
    // S3D falloff graphs (volume, exclusion, lowpass, spread). Stored verbatim
    // per AIL_set_sample_3D_*_falloff; count 0 = no graph. Mirrors HSAMPLE.S3D.
    falloff_count: [falloff_kind_count]u8 = @splat(0),
    falloff_graph: [falloff_kind_count][max_falloff_points]FalloffGraphPoint = undefined,
    // AIL_schedule_start_sample's mix timestamp, in mixer milliseconds, and the
    // absolute engine PCM frame the voice is scheduled to start at (0 =
    // unscheduled, i.e. the next mixed buffer). AIL_set_sample_playback_delay
    // places the same kind of frame ahead of "now" at each start.
    v9_schedule_time: u64 = 0,
    scheduled_start_frames: u64 = 0,
    v9_playback_delay: i32 = 0, // ms before playback starts (AIL_set_sample_playback_delay)
    // 5.1 levels in SDK order: f_left, f_right, b_left, b_right, center, sub.
    v51_levels: [6]f32 = @splat(1.0),
    // Per-driver-channel speaker scale factors (HSAMPLE.speaker_levels), indexed
    // by output channel 0..max_logical_channels-1. Set/read by
    // AIL_*_sample_speaker_scale_factors.
    speaker_levels: [speaker.max_logical_channels]f32 = @splat(1.0),
    // user_channel_levels[dest_chan][src_chan] mixing matrix (wavefile.cpp). Set
    // via AIL_set_sample_channel_levels; read via AIL_sample_channel_levels. When
    // not explicitly set, the getter synthesizes the default mono/stereo routing.
    // Width is speaker.max_logical_channels, the cap the v7 routing applies.
    user_channel_levels: [speaker.max_logical_channels][speaker.max_logical_channels]f32 = @splat(@splat(0)),
    user_channel_levels_set: bool = false,

    /// Fire the app's EOB then EOS callback (AILSAMPLECB: void callback(HSAMPLE S),
    /// single arg; the app queries buffer state separately). EOB first so
    /// double-buffer streaming games can refill before seeing end-of-sample.
    fn fireEobThenEosCallbacks(self: *Sample) void {
        fireSampleCallback(&self.eob_callback, self);
        fireSampleCallback(&self.eos_callback, self);
    }

    fn eosCallbackBridge(pUserData: ?*anyopaque, pSound: ?*ma.ma_sound) callconv(.c) void {
        _ = pSound;
        const self: *Sample = @ptrCast(@alignCast(pUserData.?));
        // All looping is handled manually here (miniaudio looping is disabled).
        if (restartLoopOnEnd(self)) return;
        self.is_done.store(true, .release);
        self.fireEobThenEosCallbacks();
    }

    pub fn init(driver: *DigitalDriver) !*Sample {
        const self = try driver.allocator.create(Sample);
        errdefer driver.allocator.destroy(self);
        self.* = .{
            .driver = driver,
            .sound = undefined,
            .decoder = null,
            .owned_buffer = null,
        };
        // Stamp list_index only after append lands it: append can fail after
        // create, and the handle returned by a later init must not inherit a
        // slot number an earlier failed init already claimed.
        try driver.samples.append(driver.allocator, self);
        self.list_index = driver.samples.items.len - 1;
        log("Sample.init: s={*}\n", .{self});
        return self;
    }

    pub fn deinit(self: *Sample) void {
        log("Sample.deinit: s={*}\n", .{self});
        if (!self.driver_is_dead) {
            const index = self.list_index;
            root.removeAt(&self.driver.samples, index, struct {
                fn fixup(moved: *Sample, at: usize) void {
                    moved.list_index = at;
                }
            }.fixup);
        }
        // Detach from any attached Filter first — Filter's attached_samples
        // list would otherwise hold a dangling pointer after we're freed.
        // The detach result is deliberately not acted on here: the sample is
        // being destroyed and its sound uninitialised below, so the filter's
        // dangling back-reference is cleared by destroying the sound, and
        // detachSample already logged any reroute failure.
        if (self.attached_filter) |f| {
            _ = f.detachSample(self);
        }
        self.cleanupPlaybackState();
        self.driver.allocator.destroy(self);
    }

    /// Release everything the current playback mount owns. Every load path
    /// (loadFromFile, loadFromMemory, loadFromOwnedMemory, loadFromBounded-
    /// Pointer, loadStreamBuffer) and reset() runs this before mounting the
    /// next source, so the reverb node is released here too: a sample given
    /// reverb and then reloaded would otherwise keep the delay node allocated
    /// and still wired to the engine, leaking one node per reload for as long
    /// as the game keeps streaming. removeReverb rewires the sound back to the
    /// endpoint first, so it must run before the sound is uninitialised.
    fn cleanupPlaybackState(self: *Sample) void {
        const had_reverb = self.reverb_node != null;
        self.removeReverb();
        // The sound's output bus is single-slot, so a sample that carries both a
        // filter and a reverb node was routed through whichever was installed
        // last. removeReverb puts it on the endpoint, which would dry out the
        // filter, so hand the slot back to the filter that still lists this
        // sample on both sides.
        if (had_reverb) {
            if (self.attached_filter) |f| {
                // Only re-attach after a detach that actually rerouted:
                // attachSample would otherwise rewire a sample that never
                // left the filter, and the detach's own log would read as a
                // detach the caller then undid anyway.
                if (f.detachSample(self)) f.attachSample(self);
            }
        }
        cleanupLoadedSound(self);
    }

    // Sibling: Sample3D.finishDecoderLoad re-applies all stored spatial
    // settings on a fresh sound. HSAMPLE v7/v8/v9 setters store S3D state
    // and push to ma only when already initialized, so state set before a
    // load (enable3D, set_sample_3D_distances/cone, volume falloff graph)
    // must land here or it is dropped on the NO_SPATIALIZATION sound.
    fn applyS3DState(self: *Sample) void {
        const vol_n = self.falloff_count[@intFromEnum(FalloffKind.volume)];
        var near = self.s3d_min_dist;
        var far = self.s3d_max_dist;
        if (vol_n > 0) {
            const pts = &self.falloff_graph[@intFromEnum(FalloffKind.volume)];
            const gn = pts[0].x;
            const gf = pts[vol_n - 1].x;
            // isFinite, not just not-NaN: an infinite endpoint passes
            // `gf > gn` but has no distance meaning, and pushing it to
            // miniaudio left the attenuation range infinite.
            if (gf > gn and std.math.isFinite(gn) and std.math.isFinite(gf)) {
                near = gn;
                far = gf;
            }
        }
        ma.ma_sound_set_min_distance(&self.sound, near);
        ma.ma_sound_set_max_distance(&self.sound, far);
        ma.ma_sound_set_position(&self.sound, self.s3d_pos[0], self.s3d_pos[1], -self.s3d_pos[2]);
        ma.ma_sound_set_velocity(&self.sound, self.s3d_vel[0], self.s3d_vel[1], -self.s3d_vel[2]);
        ma.ma_sound_set_direction(&self.sound, self.s3d_face[0], self.s3d_face[1], -self.s3d_face[2]);
        ma.ma_sound_set_cone(&self.sound, coneRadFromDeg(self.s3d_cone_inner_deg), coneRadFromDeg(self.s3d_cone_outer_deg), root.clampUnit(self.s3d_cone_outer_vol));
        ma.ma_sound_set_spatialization_enabled(&self.sound, if (self.is_3D != 0) ma.MA_TRUE else ma.MA_FALSE);
    }

    /// Shared post-init tail of every decoder-backed Sample load: adopt the
    /// decoder, cache the length, apply stored rate/volume/pan state, register
    /// the EOS bridge, and re-apply any loop range. No fallible step here;
    /// callers assign their ownership fields (owned buffer/bounded ctx) first.
    fn finishDecoderLoad(self: *Sample, decoder: *ma.ma_decoder) void {
        self.decoder = decoder;
        self.is_initialized = true;
        self.is_done.store(false, .release);
        self.is_paused = false;
        // A failed query leaves the previous load's frame count in place, so
        // AIL_sample_length would answer with a plausible number for a sound it
        // never measured. Say so and drop it to 0, which reads as unknown.
        const len_result = ma.ma_sound_get_length_in_pcm_frames(&self.sound, &self.cached_length_frames);
        if (len_result != ma.MA_SUCCESS) {
            log("Sample: measuring the sample length failed ({d}: {s}); AIL_sample_length reports 0\n", .{ len_result, root.maResultDescription(len_result) });
            self.cached_length_frames = 0;
        }

        if (self.target_rate) |tr| {
            const native_rate = @as(f32, @floatFromInt(decoder.outputSampleRate));
            // Same composition applyEffectivePitch applies: a reload must not
            // drop the v7 rate factor the app set on the previous source.
            if (native_rate > 0) self.pitch = finiteSaturated((tr / native_rate) * self.v7_rate_factor);
        } else if (self.v7_rate_factor != 1.0) {
            const native_rate = @as(f32, @floatFromInt(decoder.outputSampleRate));
            if (native_rate > 0) self.pitch = self.v7_rate_factor;
        }

        ma.ma_sound_set_volume(&self.sound, self.volume);
        ma.ma_sound_set_pan(&self.sound, self.pan);
        ma.ma_sound_set_pitch(&self.sound, self.pitch);
        // Disable miniaudio looping on load; start() re-enables it for infinite
        // loops (count == 0). Finite loop counting is handled by the EOS bridge.
        ma.ma_sound_set_looping(&self.sound, 0);
        _ = ma.ma_sound_set_end_callback(&self.sound, Sample.eosCallbackBridge, self);
        self.applyS3DState();
        if (self.loop_end_frame > 0) {
            const range_result = ma.ma_data_source_set_range_in_pcm_frames(decoder, 0, self.loop_end_frame);
            if (range_result != ma.MA_SUCCESS) {
                log("Sample: setting the loop range to {d} frames on load failed ({d}: {s}); the sample plays its full length\n", .{ self.loop_end_frame, range_result, root.maResultDescription(range_result) });
            }
        }
    }

    pub fn loadFromOwnedMemory(self: *Sample, data: []u8) !void {
        self.cleanupPlaybackState();
        // Ownership transfers only on success: a failed init leaves no sound
        // owning `data`, so free it here. Every caller (loadFromFile, the
        // PCM wrap, the quick/stream loads) then has one owner on both paths
        // instead of each repeating the free on its own error arm.
        errdefer self.driver.allocator.free(data);

        const decoder = try self.driver.allocator.create(ma.ma_decoder);
        errdefer self.driver.allocator.destroy(decoder);
        var result = ma.ma_decoder_init_memory(data.ptr, data.len, null, decoder);
        if (result != ma.MA_SUCCESS) return error.DecoderInitFailed;

        result = ma.ma_sound_init_from_data_source(&self.driver.engine, @ptrCast(decoder), ma.MA_SOUND_FLAG_NO_SPATIALIZATION, null, &self.sound);
        if (result != ma.MA_SUCCESS) {
            _ = ma.ma_decoder_uninit(decoder);
            return error.SoundInitFailed;
        }
        // Take ownership only after all fallible steps succeed; the errdefer
        // above owns `data` on every failure before this line.
        self.owned_buffer = data;
        // Every load path has to refresh this: AIL_set_sample_file and
        // AIL_set_sample_address land here, so leaving the previous load's
        // source frame size in place would make AIL_sample_granularity report
        // the old file's bytes-per-frame (loadFromBoundedPointer clears it for
        // the same reason).
        const src_fmt = wavSourceFormat(data);
        self.src_bpf = src_fmt.bpf orelse 0;
        self.setAdpcmBlocks(src_fmt);
        self.finishDecoderLoad(decoder);

        log("Sample.loadFromOwnedMemory success: s={*}, vol={d}, pan={d}, pitch={d}, loop={d}\n", .{ self, self.volume, self.pan, self.pitch, self.loop_count });
    }

    /// Context for bounded memory read/seek callbacks used by ma_decoder_init.
    /// Allows miniaudio to read from a raw pointer without creating an unsafe
    /// Zig slice that may extend past the real allocation.
    pub const BoundedMemCtx = struct {
        base: [*]const u8,
        size: usize,
        cursor: usize,
    };

    pub fn boundedMemRead(pDecoder: [*c]ma.ma_decoder, pBufferOut: ?*anyopaque, bytesToRead: usize, pBytesRead: ?*usize) callconv(.c) ma.ma_result {
        const user_data = pDecoder.*.pUserData orelse {
            if (pBytesRead) |br| br.* = 0;
            return ma.MA_INVALID_ARGS;
        };
        const ctx: *BoundedMemCtx = @ptrCast(@alignCast(user_data));
        if (ctx.cursor >= ctx.size) {
            if (pBytesRead) |br| br.* = 0;
            return ma.MA_AT_END;
        }
        const available = ctx.size - ctx.cursor;
        const to_read = @min(bytesToRead, available);
        const dst: [*]u8 = @ptrCast(pBufferOut.?);
        @memcpy(dst[0..to_read], ctx.base[ctx.cursor..][0..to_read]);
        ctx.cursor += to_read;
        if (pBytesRead) |br| br.* = to_read;
        return if (to_read < bytesToRead) ma.MA_AT_END else ma.MA_SUCCESS;
    }

    pub fn boundedMemSeek(pDecoder: [*c]ma.ma_decoder, byteOffset: ma.ma_int64, origin: ma.ma_seek_origin) callconv(.c) ma.ma_result {
        const user_data = pDecoder.*.pUserData orelse return ma.MA_INVALID_ARGS;
        const ctx: *BoundedMemCtx = @ptrCast(@alignCast(user_data));
        const new_pos: i64 = switch (origin) {
            ma.ma_seek_origin_start => byteOffset,
            ma.ma_seek_origin_current => @as(i64, @intCast(ctx.cursor)) + byteOffset,
            ma.ma_seek_origin_end => @as(i64, @intCast(ctx.size)) + byteOffset,
            else => return ma.MA_INVALID_ARGS,
        };
        if (new_pos < 0 or new_pos > @as(i64, @intCast(ctx.size))) return ma.MA_INVALID_ARGS;
        ctx.cursor = @intCast(new_pos);
        return ma.MA_SUCCESS;
    }

    pub fn loadFromUnownedMemoryUnknownSize(self: *Sample, data_ptr: [*]const u8) !void {
        // The sentinel is a bound for the callback reader, never a length:
        // a sized extent that happens to equal it (a header claiming exactly
        // that many bytes) must not take the streaming path, and a streaming
        // format must never be sliced to the sentinel.
        switch (audio_detect.detectImageClass(data_ptr) orelse {
            // Format unrecognized. With only a bare pointer there is no size to
            // bound reads by, and miniaudio's format probing would over-read any
            // buffer smaller than its detection window. Refuse — matching MSS,
            // which fails set_sample_file on data it can't identify.
            log("Sample.loadFromUnownedMemoryUnknownSize: unrecognized format, refusing\n", .{});
            return error.UnsupportedAudioFormat;
        }) {
            .sized => |detected| {
                log("Sample.loadFromUnownedMemoryUnknownSize detected size: {d}\n", .{detected});
                try self.loadFromMemory(data_ptr[0..detected], false);
            },
            // Streaming formats (OGG/MP3/FLAC): the sentinel is not a real
            // length, so a fake slice that large could run past the caller's
            // allocation. Read through bounded callbacks instead (mirrors
            // Sample3D.loadFromUnownedPointer).
            .streaming => try self.loadFromBoundedPointer(data_ptr, audio_detect.streaming_sentinel_size),
        }
    }

    /// Load audio from a raw pointer using custom ma_decoder read/seek callbacks.
    /// This avoids creating a Zig slice of unknown length — miniaudio reads through
    /// callbacks that bounds-check against `max_size`, returning EOF if exceeded.
    pub fn loadFromBoundedPointer(self: *Sample, data_ptr: [*]const u8, max_size: usize) !void {
        self.cleanupPlaybackState();
        log("Sample.loadFromBoundedPointer mounting bounded stream (max_size={d})\n", .{max_size});

        // Allocate the bounded context alongside the decoder so it persists for playback
        const ctx = try self.driver.allocator.create(BoundedMemCtx);
        errdefer self.driver.allocator.destroy(ctx);
        ctx.* = .{ .base = data_ptr, .size = max_size, .cursor = 0 };

        const decoder = try self.driver.allocator.create(ma.ma_decoder);
        errdefer self.driver.allocator.destroy(decoder);
        var result = ma.ma_decoder_init(boundedMemRead, boundedMemSeek, @ptrCast(ctx), null, decoder);
        if (result != ma.MA_SUCCESS) {
            // ctx/decoder are freed by their errdefers on this error return.
            return error.DecoderInitFailed;
        }

        result = ma.ma_sound_init_from_data_source(&self.driver.engine, @ptrCast(decoder), ma.MA_SOUND_FLAG_NO_SPATIALIZATION, null, &self.sound);
        if (result != ma.MA_SUCCESS) {
            _ = ma.ma_decoder_uninit(decoder);
            // decoder allocation and ctx are freed by their errdefers.
            return error.SoundInitFailed;
        }
        self.bounded_mem_ctx = ctx;
        // Bounded mounts serve non-WAV streaming formats only; clear any
        // source-format hint left by a previous load (loadFromMemory would
        // recompute it; there is no WAV header to parse here).
        self.src_bpf = 0;
        self.setAdpcmBlocks(wavSourceFormat(&.{}));
        self.finishDecoderLoad(decoder);

        log("Sample.loadFromBoundedPointer success: s={*}, vol={d}, pan={d}, pitch={d}, loop={d}\n", .{ self, self.volume, self.pan, self.pitch, self.loop_count });
    }

    pub fn loadFromMemory(self: *Sample, data: []const u8, copy_data: bool) !void {
        self.cleanupPlaybackState();
        log("Sample.loadFromMemory mounting buffer of size: {d}\n", .{data.len});

        var internal_data = data;
        var owned_copy: ?[]u8 = null;
        if (copy_data) {
            owned_copy = try self.driver.allocator.dupe(u8, data);
            internal_data = owned_copy.?;
        }
        // Free the copy if any subsequent step fails — but DON'T assign
        // self.owned_buffer until the whole init succeeds, or we risk a
        // double-free when the caller retries or deinit runs.
        errdefer if (owned_copy) |c| self.driver.allocator.free(c);

        const decoder = try self.driver.allocator.create(ma.ma_decoder);
        errdefer self.driver.allocator.destroy(decoder);
        var result = ma.ma_decoder_init_memory(internal_data.ptr, internal_data.len, null, decoder);
        if (result != ma.MA_SUCCESS) return error.DecoderInitFailed;

        result = ma.ma_sound_init_from_data_source(&self.driver.engine, @ptrCast(decoder), ma.MA_SOUND_FLAG_NO_SPATIALIZATION, null, &self.sound);
        if (result != ma.MA_SUCCESS) {
            _ = ma.ma_decoder_uninit(decoder);
            return error.SoundInitFailed;
        }
        self.owned_buffer = owned_copy;
        const src_fmt = wavSourceFormat(internal_data);
        self.src_bpf = src_fmt.bpf orelse 0;
        self.setAdpcmBlocks(src_fmt);
        self.finishDecoderLoad(decoder);

        log("Sample.loadFromMemory success: s={*}, vol={d}, pan={d}, pitch={d}, loop={d}\n", .{ self, self.volume, self.pan, self.pitch, self.loop_count });
    }

    pub fn loadFromFile(self: *Sample, path: []const u8) !void {
        // Read file into memory so owned_buffer is set (required for AIL_quick_copy)
        // Each failure reports what actually happened: a denied or malformed
        // name, a stat that would not answer, and a length this loader refuses
        // all collapsed into FileNotFound, which sends an operator hunting for
        // a file that was there all along.
        const file = fs_compat.openFile(io, path, .{}) catch |err| switch (err) {
            error.FileNotFound => return error.FileNotFound,
            else => return error.FileOpenFailed,
        };
        defer file.close(io);
        const file_len = file.length(io) catch |err| {
            log("Sample.loadFromFile: cannot stat '{s}' ({any})\n", .{ path, err });
            return error.UnknownSize;
        };
        if (file_len == 0 or file_len > root.max_file_load_bytes) return error.BadSize;
        const size: usize = @intCast(file_len);
        const buf = self.driver.allocator.alloc(u8, size) catch |err| {
            log("Sample.loadFromFile: cannot allocate {d} bytes for '{s}' ({any})\n", .{ size, path, err });
            return error.OutOfMemory;
        };
        errdefer self.driver.allocator.free(buf);
        // Through the injected length, so a fault schedule that models a write
        // that never finished reaches this load path as well.
        const n = file.readPositionalAll(io, buf[0..fs_compat.readLength(path, size)], 0) catch |err| {
            log("Sample.loadFromFile: cannot read '{s}' ({any})\n", .{ path, err });
            return error.ReadFailed;
        };
        // A short read means the file shrank or became unreadable mid-load; the
        // truncated image would decode as garbage (or fail confusingly inside
        // miniaudio), so refuse it like readWholeFile does.
        if (n < size) {
            log("Sample.loadFromFile: '{s}' ended after {d} of {d} bytes; refusing the truncated image\n", .{ path, n, size });
            return error.ReadFailed;
        }
        // loadFromOwnedMemory takes ownership of buf directly, avoiding a redundant copy
        try self.loadFromOwnedMemory(buf);
    }

    pub fn load(self: *Sample, data: *anyopaque, size: i32) !void {
        const raw: [*]const u8 = @ptrCast(data);
        if (size > 0) {
            // The same bound every file load carries: a caller-supplied length
            // past it slices (and hands the decoder) far more than any image
            // this loader accepts from disk, so refuse it as such a load fails.
            if (@as(u64, @intCast(size)) > root.max_file_load_bytes) return error.BadSize;
            try self.loadFromMemory(raw[0..@intCast(size)], false);
        } else {
            // Size unknown — detect from header or use bounded pointer for safety
            try self.loadFromUnownedMemoryUnknownSize(raw);
        }
    }

    pub fn setAddress(self: *Sample, data: *anyopaque, size: u32) !void {
        // Refuse past the file-load bound before slicing: a lying length
        // would otherwise wrap a PCM image (or hand the decoder a slice) of
        // arbitrary size over a pointer of unknown extent.
        if (@as(u64, size) > root.max_file_load_bytes) return error.BadSize;
        const raw: []const u8 = @as([*]const u8, @ptrCast(data))[0..@intCast(size)];
        if (self.pcm_format) |fmt| {
            // Without an app-set rate the PCM is wrapped at the same seed rate
            // AIL_sample_playback_rate reports, so the WAV's header rate and
            // the getter's answer cannot disagree.
            const rate: u32 = if (self.target_rate) |r| root.satU32(@floatCast(r)) else @intCast(init_sample_default_rate);
            const wav = try buildWavFromPcm(self.driver.allocator, raw, fmt.channels, rate, fmt.bits);
            // No errdefer free: loadFromOwnedMemory owns the image on failure too.
            try self.loadFromOwnedMemory(wav);
        } else {
            try self.loadFromMemory(raw, false);
        }
    }

    /// DIG_F_MONO_8=0, DIG_F_MONO_16=1, DIG_F_STEREO_8=2, DIG_F_STEREO_16=3
    pub fn setType(self: *Sample, format: u32, _: u32) void {
        const channels: u16 = if ((format & dig_f_stereo_mask) == 0) 1 else 2;
        const bits: u16 = if ((format & dig_f_16bits_mask) == 0) 8 else 16;
        self.pcm_format = .{ .channels = channels, .bits = bits };
    }

    /// Bridge a StreamSource buffer-drain into the sample's registered EOB
    /// callback. `ctx` is the owning Sample. Runs outside the stream lock.
    fn streamEobBridge(ctx: ?*anyopaque, buf_index: i32, _: u32, _: ?*anyopaque) void {
        const self: *Sample = @ptrCast(@alignCast(ctx.?));
        self.last_loaded_buffer.store(buf_index, .release);
        fireSampleCallback(&self.eob_callback, self);
    }

    /// Feed one buffer into the MSS double-buffer stream (zero-copy: the app
    /// retains ownership until its EOB fires). Lazily builds the streaming
    /// `ma_sound` on first call, using the format from `AIL_set_sample_type`.
    /// A zero `len` submits an end-of-stream marker.
    pub fn loadStreamBuffer(self: *Sample, index: usize, data: ?*anyopaque, len: u32) !void {
        // The slot stores (pointer, length) for the audio thread to drain, so
        // a length past the file-load bound would be read back on that thread
        // far past the caller's buffer. Refuse before anything is submitted.
        if (@as(u64, len) > root.max_file_load_bytes) return error.BadSize;
        if (!self.stream_active) {
            // Tear down any prior decoder-based playback before switching modes.
            self.cleanupPlaybackState();
            const fmt = self.pcm_format orelse SamplePcmFormat{ .channels = 2, .bits = 16 };
            // Same seed rate as setAddress, so the transport's rate and the
            // playback-rate getter agree when the app set none.
            const rate: u32 = if (self.target_rate) |r| root.satU32(@floatCast(r)) else @intCast(init_sample_default_rate);
            try self.stream_src.init(fmt.bits, fmt.channels, rate, streamEobBridge, self);
            // Size the transport's ring to the configured buffer count so every
            // slot AIL_load_sample_buffer accepts is actually storable.
            self.stream_src.slot_count =
                @intCast(@min(@max(self.n_buffers, 2), StreamSource.max_slots));

            const res = ma.ma_sound_init_from_data_source(&self.driver.engine, @ptrCast(&self.stream_src.base), ma.MA_SOUND_FLAG_NO_SPATIALIZATION, null, &self.sound);
            if (res != ma.MA_SUCCESS) {
                // No ma_sound owns the source, so it is safe (and required) to
                // tear it down here: a failed init must not leave stream_active
                // set over a source nothing reads. The cleanup is scoped to
                // this init failure, not an errdefer over the whole function:
                // a later error return (a refused repeat submission) happens
                // after the ma_sound is live, and unwinding the source under
                // it would silence the accepted buffers it is still draining.
                self.stream_src.deinit();
                self.stream_active = false;
                self.is_initialized = false;
                log("Sample.loadStreamBuffer: ma_sound_init_from_data_source failed ({d}: {s})\n", .{ res, root.maResultDescription(res) });
                return error.SoundInitFailed;
            }
            self.stream_active = true;
            self.is_initialized = true;
            self.is_done.store(false, .release);
            ma.ma_sound_set_volume(&self.sound, self.volume);
            ma.ma_sound_set_pan(&self.sound, self.pan);
            ma.ma_sound_set_pitch(&self.sound, self.pitch);
            ma.ma_sound_set_looping(&self.sound, 0);
            _ = ma.ma_sound_set_end_callback(&self.sound, Sample.eosCallbackBridge, self);
            self.applyS3DState();
        }
        if (!self.stream_src.loadBuffer(index, data, @intCast(len))) return error.BufferSlotOccupied;
    }

    /// Index of a free stream buffer slot (0..slot_count-1), or -1 when the
    /// ring is full. AIL_set_sample_buffer_count sizes the ring 2..8.
    pub fn streamBufferReady(self: *Sample) i32 {
        if (!self.stream_active) return -1;
        return self.stream_src.bufferReady();
    }

    pub fn reset(self: *Sample) void {
        self.removeReverb();
        if (self.is_initialized) _ = ma.ma_sound_stop(&self.sound);
        self.cleanupPlaybackState();
        self.volume = 1.0;
        self.original_volume = 127;
        self.save_vol_f = 1.0;
        self.pan = 0.0;
        self.original_pan = 64;
        self.save_pan_f = 0.5;
        self.pitch = 1.0;
        self.target_rate = null;
        self.loop_count = 1;
        self.loops_remaining.store(1, .release);
        self.loop_start_frame = 0;
        self.loop_end_frame = 0;
        self.is_done.store(false, .release);
        self.is_paused = false;
        // Re-init returns the sample to the fresh SMP_DONE / never-played state.
        self.was_stopped = false;
        self.has_played = false;
        self.eos_callback.store(0, .release);
        self.eob_callback.store(0, .release);
        self.sob_callback.store(0, .release);
        self.sample_processors = .{ 0, 0 };
        self.pcm_format = null;
        self.channel_mask = ~@as(u32, 0);
        self.n_buffers = 2; // AIL_init_sample sets the ring count to 2 (wavefile.cpp)
        self.stream_head = 0;
        self.speaker_levels = @splat(1.0);
        self.user_channel_levels_set = false;
        self.falloff_count = @splat(0);
        self.s3d_face = .{ 1, 0, 0 };
        self.s3d_up = .{ 0, 1, 0 };
        self.is_3D = 0; // AIL_init_sample clears 3D state (wavefile.cpp)
        self.s3d_auto_atten = 0;
        self.s3d_max_dist = 200.0; // wavefile.cpp AIL_init_sample defaults
        self.s3d_min_dist = 1.0;
        self.s3d_pos = .{ 0, 0, 0 };
        self.s3d_vel = .{ 0, 0, 0 };
        self.s3d_cone_inner_deg = 360.0; // wavefile.cpp AIL_init_sample defaults
        self.s3d_cone_outer_deg = 360.0;
        self.s3d_cone_outer_vol = 1.0;
        self.falloff_cb = null;
        self.last_loaded_buffer.store(0, .release);
        // user_data is deliberately kept: Miles 6.0i's AIL_init_sample leaves
        // the handle's user data alone, and games rely on it. NOLF's LithTech
        // engine stores its voice record in slot 2 once, when it allocates the
        // handle, re-inits the handle for every sound, and reads slot 2 back to
        // return the voice to its pool when the sound ends; cleared, every
        // voice is lost after one use and sound stops once all are spent.
        // SDK wavefile.cpp AIL_init_sample also resets the level / reverb / filter
        // / occlusion state of a reused handle to its defaults:
        //   set_sample_volume_levels(1,1); low_pass_cutoff[*]=1; dry_level=1;
        //   wet_level=0; exclusion=obstruction=occlusion=0.
        // The v9 level mask is not in that list: AIL_API_init_sample predates it,
        // so a reused handle keeps whatever AIL_set_sample_level_mask left.
        self.v51_levels = @splat(1.0); // volume_levels(1,1) -> front/back 1.0
        self.v51_fb_pan = 0.5;
        self.v51_center_level = 1.0;
        self.v51_sub_level = 1.0;
        self.low_pass_cutoff_norm = 1.0; // fully open (no filtering)
        self.reverb_dry_level = 1.0;
        self.reverb_level = 0.0; // wet
        self.reverb_room_type = 0.0;
        // removeReverb above dropped the delay node, and the reflection time is
        // the delay it was built with: leaving it set made AIL_sample_reverb
        // report the previous sample's value and made setReverbLevels reuse it
        // instead of default_reverb_reflect_time. reverb_delay_frames is that
        // same built delay in frames, compared against the next reflect_time
        // to decide whether the node needs rebuilding, so it goes with it.
        self.reverb_reflect_time = 0.0;
        self.reverb_delay_frames = 0;
        self.v7_obstruction = 0.0;
        self.v7_occlusion = 0.0;
        self.v7_exclusion = 0.0;
        // target_rate is cleared above, so the rate factor has to go with it:
        // leaving it set would make a later setPlaybackRate compose against a
        // factor the reused handle no longer reports.
        self.v7_rate_factor = 1.0;
        // NB: src_bpf is a property of the loaded source data, not a parameter --
        // AIL_init_sample does not reload, so it is left intact (recomputed only
        // on the next load).
        // SDK sets adpcm.blocksize = 256 on init; our 0 sentinel means "derive
        // granularity from bytes-per-frame" (the right default for a fresh/PCM
        // sample). Clearing it prevents a reused ADPCM handle from reporting a
        // stale block size via AIL_sample_granularity.
        self.adpcm_block_size = 0;
    }

    /// Store an S3D falloff graph (AIL_set_sample_3D_*_falloff). Mirrors the SDK:
    /// pointcount above MILES_MAX_FALLOFF_GRAPH_POINTS is rejected (no change);
    /// 0 clears the graph; otherwise the points are copied in verbatim.
    pub fn setFalloff(self: *Sample, kind: FalloffKind, graph: ?[*]const FalloffGraphPoint, pointcount: i32) void {
        if (pointcount < 0 or pointcount > max_falloff_points) return;
        const idx = @intFromEnum(kind);
        const n: u8 = @intCast(pointcount);
        self.falloff_count[idx] = n;
        if (n > 0) {
            const pts = graph orelse {
                self.falloff_count[idx] = 0; // null graph with a positive count = no graph
                return;
            };
            @memcpy(self.falloff_graph[idx][0..n], pts[0..n]);
        }
    }

    /// Set the unified-API (HSAMPLE) 3D orientation. Normalizes face and up like
    /// the SDK and stores them; also pushes the (z-negated) face direction to
    /// miniaudio for cone attenuation. The up vector has no miniaudio analogue
    /// for a sound, but is retained so the getter round-trips faithfully.
    pub fn setOrientation(self: *Sample, fx: f32, fy: f32, fz: f32, ux: f32, uy: f32, uz: f32) void {
        self.s3d_face = .{ fx, fy, fz };
        self.s3d_up = .{ ux, uy, uz };
        normalize3(&self.s3d_face);
        normalize3(&self.s3d_up);
        if (self.is_initialized) {
            ma.ma_sound_set_direction(&self.sound, self.s3d_face[0], self.s3d_face[1], -self.s3d_face[2]);
        }
    }

    pub fn start(self: *Sample) void {
        log("Sample.start: s={*}\n", .{self});
        self.loops_remaining.store(self.loop_count, .release);
        self.is_done.store(false, .release);
        self.is_paused = false;
        self.was_stopped = false;
        self.has_played = true;
        self.scheduled_start_frames = 0;
        // The reported schedule goes with the voice schedule above: a plain
        // start after AIL_schedule_start_sample otherwise left
        // AIL_sample_schedule_time reporting a start the voice no longer
        // waits for. AIL_schedule_start_sample sets it again right after.
        self.v9_schedule_time = 0;
        if (self.is_initialized) {
            applyLoopCount(&self.sound, self.loop_count);
            // A start is immediate unless AIL_schedule_start_sample re-schedules
            // it right after this call. miniaudio keeps a start time set on a
            // previous start, so a plain restart would inherit that stale
            // schedule and wait for a point in the engine's past.
            ma.ma_sound_reset_start_time(&self.sound);
            // AIL_set_sample_playback_delay: the voice waits until the engine
            // clock has advanced past now + delay. Without this the delay was
            // stored and read back but never applied, and a game staggering
            // sounds by a few hundred ms heard them all at once. The delay is a
            // sample attribute, so every start honours it; AIL_schedule_start_
            // sample, called after this, overrides with its absolute point.
            if (self.v9_playback_delay > 0) {
                self.scheduled_start_frames = mixDelayToFrames(
                    engineTimeFrames(self.driver),
                    self.v9_playback_delay,
                    self.driver.engine_sample_rate,
                );
                ma.ma_sound_set_start_time_in_pcm_frames(&self.sound, self.scheduled_start_frames);
            }
            // SDK wavefile.cpp AIL_API_start_sample rewinds to the beginning
            // (buf[tail].pos = 0) before playing -- it does NOT resume from the
            // current position. Continuing from where a sample was stopped is
            // AIL_resume_sample's role (Sample.resumePlayback).
            const seek_result = ma.ma_sound_seek_to_pcm_frame(&self.sound, 0);
            if (seek_result != ma.MA_SUCCESS) {
                log("Sample.start: rewinding to frame 0 failed ({d}: {s}); the sample starts from its current position\n", .{ seek_result, root.maResultDescription(seek_result) });
            }
            const res = ma.ma_sound_start(&self.sound);
            if (res != ma.MA_SUCCESS) {
                log("Sample.start: ma_sound_start failed ({d}: {s}); the sample stays silent\n", .{ res, root.maResultDescription(res) });
                self.is_done.store(true, .release);
                self.has_played = false;
                return;
            }
        }
        fireSampleCallback(&self.sob_callback, self);
    }

    /// AIL_schedule_start_sample: begin playback at an absolute point on the
    /// engine clock, given in mixer milliseconds.
    pub fn setScheduledStartMs(self: *Sample, mix_ms: u64) void {
        self.scheduled_start_frames = mixTimeMsToFrames(mix_ms, self.driver.engine_sample_rate);
        if (self.is_initialized) ma.ma_sound_set_start_time_in_pcm_frames(&self.sound, self.scheduled_start_frames);
    }

    pub fn stop(self: *Sample) void {
        log("Sample.stop: s={*}\n", .{self});
        // SDK wavefile.cpp AIL_API_stop_sample: no-op unless the sample is
        // currently SMP_PLAYING -- a DONE / STOPPED / never-started sample keeps
        // its status. Only a playing sample transitions to SMP_STOPPED.
        if (self.status() != .playing) return;
        if (self.is_initialized) {
            // SDK stop_sample does NOT rewind -- it stops in place so that
            // AIL_resume_sample continues from the stop point. (A subsequent
            // AIL_start_sample is what rewinds to the beginning.) A failed
            // stop leaves the voice playing: reporting SMP_STOPPED would lie
            // the same way pause() refuses to record a failed stop.
            const stop_result = ma.ma_sound_stop(&self.sound);
            if (stop_result != ma.MA_SUCCESS) {
                log("Sample.stop: ma_sound_stop failed ({d}: {s}); the sample keeps playing and stays SMP_PLAYING\n", .{ stop_result, root.maResultDescription(stop_result) });
                return;
            }
        }
        self.is_done.store(false, .release);
        self.is_paused = false;
        self.was_stopped = true;
    }

    pub fn end(self: *Sample) void {
        // SDK wavefile.cpp AIL_API_end_sample: stop the voice, mark it SMP_DONE,
        // and -- only if it was not ALREADY done -- fire the EOB then EOS
        // callbacks once. It does not rewind (position is left at the stop point;
        // a later AIL_start_sample is what rewinds).
        const already_done = self.status() == .done;
        if (self.is_initialized) {
            // Marking DONE (and firing EOS) on a voice that is still playing
            // would report the end of a sound the operator can still hear.
            const stop_result = ma.ma_sound_stop(&self.sound);
            if (stop_result != ma.MA_SUCCESS) {
                log("Sample.end: ma_sound_stop failed ({d}: {s}); the sample is not marked done and keeps playing\n", .{ stop_result, root.maResultDescription(stop_result) });
                return;
            }
        }
        self.is_done.store(true, .release);
        if (already_done) return;
        self.fireEobThenEosCallbacks();
    }

    pub fn pause(self: *Sample) void {
        log("Sample.pause: s={*}\n", .{self});
        if (self.is_initialized and !self.is_paused and ma.ma_sound_is_playing(&self.sound) != 0) {
            // Setting is_paused on a failed stop would report a still-playing
            // voice as paused; only record the pause when the stop landed.
            const stop_result = ma.ma_sound_stop(&self.sound);
            if (stop_result != ma.MA_SUCCESS) {
                log("Sample.pause: ma_sound_stop failed ({d}: {s}); the sample keeps playing\n", .{ stop_result, root.maResultDescription(stop_result) });
                return;
            }
            self.is_paused = true;
        }
    }

    pub fn resumePlayback(self: *Sample) void {
        log("Sample.resume: s={*}\n", .{self});
        if (self.is_initialized) {
            // In legacy MSS, AIL_resume_sample can be used to start a newly loaded
            // sample as well as unpause, though it does not reset loop state.
            // A failed start must not clear the paused/done flags below: that
            // would report a silent voice as playing.
            const start_result = ma.ma_sound_start(&self.sound);
            if (start_result != ma.MA_SUCCESS) {
                log("Sample.resumePlayback: ma_sound_start failed ({d}: {s}); the sample state is unchanged\n", .{ start_result, root.maResultDescription(start_result) });
                return;
            }
            self.is_paused = false;
            // Resuming a sample that had finished restarts the voice, so the
            // SMP_DONE left by AIL_end_sample (or by reaching the end) no longer
            // describes it: leaving it set would report a playing voice as done
            // until it finished a second time.
            self.is_done.store(false, .release);
        }
    }

    pub fn status(self: *Sample) SampleStatus {
        if (self.is_done.load(.acquire)) return .done;
        if (self.is_paused) return .playing; // MSS: paused samples report SMP_PLAYING
        if (self.is_initialized and ma.ma_sound_is_playing(&self.sound) != 0) return .playing;
        // Never played, or finished playing -> SMP_DONE; only after an explicit
        // AIL_stop_sample -> SMP_STOPPED (the SDK inits samples to SMP_DONE).
        // The ma_sound_at_end probe the not-playing branch used to make only
        // ever returned .done here -- the same value this fallthrough returns
        // for every !was_stopped voice, playing-at-end included -- so it was
        // dead work on every non-playing handle in the per-frame
        // active-sample/CPU-percent walk, which visits every handle.
        return if (self.was_stopped) .stopped else .done;
    }

    pub fn setVolume(self: *Sample, volume: i32) void {
        // The getters (AIL_sample_volume / AIL_stream_volume) report the 0..127
        // domain, so the stored value is clamped: an out-of-range app value would
        // otherwise be handed straight back to a UI slider or persisted verbatim.
        self.original_volume = std.math.clamp(volume, 0, 127);
        self.save_vol_f = @as(f32, @floatFromInt(self.original_volume)) / 127.0;
        if (root.mss_version < 65) {
            // Miles 6: (sample * master) >> 7 over 128, in integers (see
            // root.v6Scale128). The engine volume carries master / 128, so the
            // sample's own gain is the level over that.
            const m = root.v6Scale128(self.driver.v6_master_volume);
            const level = (root.v6Scale128(volume) * m) >> 7;
            self.volume = if (m > 0) @as(f32, @floatFromInt(level)) / @as(f32, @floatFromInt(m)) else 0.0;
        } else {
            self.volume = root.mssVolumeToGain(volume);
        }
        log("Sample.setVolume: s={*}, i32={d}, gain={d}\n", .{ self, volume, self.volume });
        if (self.is_initialized) ma.ma_sound_set_volume(&self.sound, self.volume);
    }

    // NOTE: the legacy 0..127 setPan uses a linear balance ((pan-64)/64), whereas
    // the v7 float AIL_set_sample_volume_pan uses MSS's 0.3-power constant-power
    // law (verified against wavefile.cpp). The pan law lives in the mixer
    // (left/right_volume = gain*pow(ratio,0.3)), so the integer path arguably
    // should use the same curve — but the pre-v7 source isn't in the SDK dump to
    // confirm, and changing this core path on inference is risky. Left as linear
    // pending old-MSS source; do not "fix" without it.
    pub fn setPan(self: *Sample, pan: i32) void {
        self.original_pan = std.math.clamp(pan, 0, 127);
        self.save_pan_f = @as(f32, @floatFromInt(self.original_pan)) / 127.0;
        if (root.mss_version < 65) {
            // Miles 6.0i, measured: the far side's gain is its distance from
            // that edge over 64.5 -- right = pan * 2 / 129 left of centre,
            // left = (127 - pan) * 2 / 129 right of it -- and 64 is full on
            // both. As a balance (miniaudio keeps the near side at full).
            const p: f32 = @floatFromInt(self.original_pan);
            self.pan = if (self.original_pan < 64) p * 2.0 / 129.0 - 1.0 else if (self.original_pan > 64) 1.0 - (127.0 - p) * 2.0 / 129.0 else 0.0;
        } else {
            self.pan = std.math.clamp((@as(f32, @floatFromInt(pan)) - 64.0) / 64.0, -1.0, 1.0);
        }
        log("Sample.setPan: s={*}, i32={d}, f32={d}\n", .{ self, pan, self.pan });
        if (self.is_initialized) ma.ma_sound_set_pan(&self.sound, self.pan);
    }

    // The combined AIL_set_sample_volume_pan / AIL_set_stream_volume_pan take F32
    // volume and pan in 0.0..1.0 (0.5 = centre), unlike the separate S32 0..127
    // setters. Map linearly onto the same engine path so the perceptual volume
    // curve and pan handling stay consistent.
    pub fn setVolumePanF(self: *Sample, volume: f32, pan: f32) void {
        // NaN fails safe (silence, centre): clamp() would map NaN to the upper
        // bound (@min/@max skip NaN), i.e. garbage input -> full volume.
        const v = root.clampUnitOr(volume, 0.0);
        const p = root.clampUnitOr(pan, 0.5);
        self.original_volume = root.unitToMidi127(v);
        self.original_pan = root.unitToMidi127(p);
        // SDK AIL_API_set_sample_volume_pan stores save_volume = pow(volume,10/6)
        // and save_pan = pan VERBATIM (no clamp); the getter returns
        // pow(save_volume,6/10) == volume (for volume>=0) and save_pan as-is.
        // Store the raw inputs so the F32 getter round-trips exactly -- only the
        // gain/i32 math below uses the clamped v/p (real pow domain + valid mix).
        // Non-finite inputs store the same fallback the clamped math used:
        // storing NaN/Inf verbatim made the getter return a value no
        // comparison can use while the engine played the clamped one, so the
        // two representations of one setting disagreed for the sample's life.
        self.save_vol_f = if (std.math.isFinite(volume)) volume else v;
        self.save_pan_f = if (std.math.isFinite(pan)) pan else p;
        // Exact MSS law (AIL_API_set_sample_volume_pan, wavefile.cpp):
        //   gain  = volume^(10/6)            (0.5 -> -10 dB)
        //   left  = gain * (1-pan)^0.3       right = gain * pan^0.3
        //   (pan==0.5 center uses 0.5^0.3 = 0.812252196)
        const gain = std.math.pow(f32, v, 10.0 / 6.0);
        // Per-channel pan ratios (gain-independent, so the pan position survives
        // even at zero volume, as MSS keeps save_pan separate from the gains).
        const lr_left: f32 = if (p == 0.5) 0.812252196 else std.math.pow(f32, 1.0 - p, 0.3);
        const lr_right: f32 = if (p == 0.5) 0.812252196 else std.math.pow(f32, p, 0.3);
        // SDK: a 4+ channel output applies an extra 0.812252196 front/back balance
        // factor to the front L/R gains (wavefile.cpp); a stereo output does not.
        const fb: f32 = if (self.driver.engine_channels >= 4) 0.812252196 else 1.0;
        // Reproduce gain*lr_left / gain*lr_right through miniaudio's balance panner
        // (out_left = vol*(pan<=0?1:1-pan), out_right = vol*(pan>=0?1:1+pan)).
        const vol = gain * @max(lr_left, lr_right) * fb;
        var pan_bal: f32 = 0.0;
        if (lr_left >= lr_right) {
            if (lr_left > 0.0) pan_bal = (lr_right / lr_left) - 1.0; // in [-1, 0]
        } else {
            if (lr_right > 0.0) pan_bal = 1.0 - (lr_left / lr_right); // in [0, 1]
        }
        // Mirror AIL_API_set_sample_volume_pan's channel bookkeeping (wavefile.cpp)
        // so the volume_pan/levels getters report consistent values.
        // left_volume/right_volume = gain*pan-ratio*fb; back mirrors front;
        // center = (L+R)/2; low = center; fb_pan/center/low save = neutral.
        const lvol = gain * lr_left * fb;
        const rvol = gain * lr_right * fb;
        self.v51_levels[0] = lvol; // f_left
        self.v51_levels[1] = rvol; // f_right
        self.v51_levels[2] = lvol; // b_left = left
        self.v51_levels[3] = rvol; // b_right = right
        self.v51_levels[4] = (lvol + rvol) / 2.0; // center
        self.v51_levels[5] = self.v51_levels[4]; // low = center
        self.v51_fb_pan = 0.5;
        self.v51_center_level = 1.0;
        self.v51_sub_level = 1.0;
        self.volume = vol;
        self.pan = pan_bal;
        if (self.is_initialized) {
            ma.ma_sound_set_volume(&self.sound, vol);
            ma.ma_sound_set_pan(&self.sound, pan_bal);
        }
    }

    /// AIL_API_set_sample_volume_levels (wavefile.cpp): store the linear L/R
    /// scalars verbatim (front pair of v51_levels), reconstruct save_pan/
    /// save_volume for the volume_pan getter, and drive the stereo engine.
    pub fn setVolumeLevels(self: *Sample, left: f32, right: f32) void {
        var save_pan: f32 = 0.5;
        var save_volume: f32 = 0;
        if (left > root.mss_epsilon) {
            const rl = right / left;
            const ratio = std.math.pow(f32, rl, 10.0 / 3.0);
            if (std.math.isInf(ratio) and rl > 0) {
                // right/left^10/3 overflowed: the exact limit of
                // ratio/(ratio+1) is 1 and pow(pan,-0.3) -> 1, so pin both.
                save_pan = 1.0;
                save_volume = right;
            } else if (!std.math.isNan(ratio)) {
                save_pan = ratio / (ratio + 1);
                save_volume = if (save_pan < root.mss_epsilon) left else right * std.math.pow(f32, save_pan, -0.3);
            }
            // NaN ratio (non-finite input levels): keep the neutral defaults.
        } else if (right > root.mss_epsilon) {
            save_pan = 1.0;
            save_volume = right;
        }
        const center_level: f32 = if (std.math.isFinite(save_volume)) save_volume else blk: {
            const p = @max(left, right);
            break :blk root.clampUnitOr(p, 0.0);
        };
        self.v51_levels = .{ left, right, left, right, center_level, center_level };
        self.v51_fb_pan = 0.5;
        // NaN fails safe (silence, centre): clamp() maps NaN to the upper bound
        // (@min/@max skip NaN), i.e. garbage input -> full volume. Same guard
        // setVolumePanF applies for the same reason.
        const peak = @max(left, right);
        const vol = root.clampUnitOr(peak, 0.0);
        self.setVolume(root.unitToMidi127(vol)); // rounded: 0.5 -> 64, not truncated 63
        const sum = left + right;
        if (sum > root.mss_epsilon) {
            // Two infinite levels sum to Inf and their ratio is NaN, which
            // clamp() would hand to setPan as the upper bound: garbage in, hard
            // right. Centre is the neutral answer setVolumePanF uses for the
            // same input.
            const balance = right / sum;
            self.setPan(root.unitToMidi127(root.clampUnitOr(balance, 0.5)));
        }
        // setVolume/setPan clobbered save_*; overwrite with the exact reconstruction.
        // A non-finite save_volume (an Inf level) would store Inf here and the
        // float getter would hand it back verbatim while the engine played the
        // clamped peak: fall back to that clamped peak, as setVolumePanF does.
        self.save_pan_f = root.clampUnitOr(save_pan, 0.5);
        self.save_vol_f = if (std.math.isFinite(save_volume)) std.math.pow(f32, @max(save_volume, 0.0), 6.0 / 10.0) else vol;
        // The 0..127 getters read original_*; the float getters read save_*.
        // Both views of one setting must move together, as the 5.1 twin does.
        // save_* are already unit-clamped above, so no NaN can reach these.
        self.original_pan = root.unitToMidi127(self.save_pan_f);
        self.original_volume = root.unitToMidi127(root.clampUnitOr(self.save_vol_f, 0.0));
    }

    /// The 6.5/6.6 dry/wet reverb pair (AIL_set_sample_reverb_levels and its
    /// stream form). The SDK stores both verbatim and independently, so they
    /// need not sum to 1, and the getter hands them back as stored. The engine
    /// is driven with the wet clamped to 0..1, and the stored wet is put back
    /// afterwards so the getter still reads what the app wrote.
    pub fn setReverbLevels(self: *Sample, dry_level: f32, wet_level: f32) void {
        self.reverb_dry_level = dry_level;
        // NaN wet is 0, not clamp()'s upper bound (full wet): a NaN level
        // would otherwise come out at maximum wet send. The stored field
        // keeps the verbatim value for the getter, as before.
        self.setReverb(self.reverb_room_type, root.clampUnitOr(wet_level, 0.0), if (self.reverb_reflect_time > 0) self.reverb_reflect_time else default_reverb_reflect_time);
        self.reverb_level = wet_level; // verbatim for the getter (engine used the clamped value)
    }

    /// Set reverb parameters for this sample. Creates or updates a ma_delay_node
    /// inserted between the sample's sound and the engine endpoint.
    pub fn setReverb(self: *Sample, room_type: f32, level: f32, reflect_time: f32) void {
        self.reverb_room_type = room_type;
        self.reverb_level = level;
        self.reverb_reflect_time = reflect_time;
        log("Sample.setReverb: s={*}, room={d}, level={d}, time={d}\n", .{ self, room_type, level, reflect_time });

        // `!(x > 0.001)` rejects NaN as well as non-positive values.
        if (!(level > 0.001) or !(reflect_time > 0.001)) {
            self.removeReverb();
            return;
        }
        if (!self.is_initialized) return;

        const sample_rate = self.driver.engine_sample_rate;
        const channels = self.driver.engine_channels;
        // Clamp the reflection delay to a sane span (<=1s) so huge/Inf inputs
        // can't overflow the @intFromFloat conversion or exceed the delay node.
        const max_delay: u64 = @as(u64, sample_rate);
        const delay_frames: u32 = @intCast(@max(@as(u64, 1), @min(satU64(@floatCast(reflect_time * @as(f32, @floatFromInt(sample_rate)))), max_delay)));
        // Map room_type to decay: higher room_type = longer decay tail.
        // Clamp below too: a negative decay inverts the feedback phase.
        // NaN decay is 0 (dry-ish echo), never the clamp's upper bound:
        // std.math.clamp maps NaN to hi (0.95), so a NaN room_type would
        // otherwise build the longest possible feedback tail. +Inf still
        // clamps to 0.95, -Inf to 0.
        const decay: f32 = if (std.math.isNan(room_type)) 0.0 else std.math.clamp(room_type * 0.15, 0.0, 0.95);

        // miniaudio's delay node takes its delay at creation and has no runtime
        // setter, so a node that already exists cannot absorb a new
        // reflect_time. Update the live node in place only when the delay is
        // unchanged, and rebuild it when it is not: otherwise delay_frames is
        // computed and dropped, the echo keeps the reflection time it was first
        // given, and AIL_sample_reverb reports the new one. removeReverb
        // preserves playback across the rewire, so the rebuilt node comes back
        // with the voice still running.
        // The stored level is unclamped so the getter reports what was set, but
        // the node gain is a unity-scaled mix: a level above 1 (or an Inf) would
        // make the wet path louder than the dry one it is mixed against.
        // NaN wet is 0 (no wet send), never clamp()'s upper bound of 1.
        const wet: f32 = root.clampUnitOr(level, 0.0);
        const dry: f32 = root.clampUnitOr(self.reverb_dry_level, 1.0);
        const rebuild_delay = self.reverb_node != null and self.reverb_delay_frames != delay_frames;
        if (rebuild_delay) {
            self.removeReverb();
            // removeReverb bails with the node still installed when its
            // reattach to the endpoint fails, and the slot still holds that
            // node. Creating a second one would overwrite the slot and
            // orphan the first for the life of the sample, so update the
            // surviving node in place and leave the delay as it is.
            if (self.reverb_node != null) {
                const surviving = self.reverb_node.?;
                ma.ma_delay_node_set_wet(surviving, wet);
                ma.ma_delay_node_set_dry(surviving, dry);
                ma.ma_delay_node_set_decay(surviving, decay);
                return;
            }
        }

        if (self.reverb_node) |node| {
            ma.ma_delay_node_set_wet(node, wet);
            // Drive the node dry from the independently-stored dry level (set via
            // AIL_set_sample_reverb_levels; SDK default 1.0) so that control
            // actually reaches the audio, instead of a fixed wet-derived value.
            ma.ma_delay_node_set_dry(node, dry);
            ma.ma_delay_node_set_decay(node, decay);
        } else {
            const node = self.driver.allocator.create(ma.ma_delay_node) catch |err| {
                log("Sample.setReverb: failed to allocate delay node ({any})\n", .{err});
                return;
            };
            const config = ma.ma_delay_node_config_init(channels, sample_rate, delay_frames, decay);
            const result = ma.ma_delay_node_init(@ptrCast(&self.driver.engine), &config, null, node);
            if (result != ma.MA_SUCCESS) {
                log("Sample.setReverb: delay node init failed: {d} ({s})\n", .{ result, root.maResultDescription(result) });
                self.driver.allocator.destroy(node);
                return;
            }
            // Wire: sound → delay_node → endpoint. Both attaches report: a
            // sound left with no output bus goes silent, and a node that never
            // reached the endpoint feeds nothing, so either one left unwired
            // would leave AIL_sample_reverb reporting a reverb that no audio
            // passes through. A failed attach puts the sound back on the
            // endpoint and drops the node, so the sample is dry and honest.
            const endpoint = ma.ma_engine_get_endpoint(&self.driver.engine);
            const attach_node = ma.ma_node_attach_output_bus(@ptrCast(node), 0, endpoint, 0);
            const attach_sound = if (attach_node == ma.MA_SUCCESS)
                ma.ma_node_attach_output_bus(@ptrCast(&self.sound), 0, @ptrCast(node), 0)
            else
                attach_node;
            if (attach_sound != ma.MA_SUCCESS) {
                log("Sample.setReverb: wiring the delay node failed: {d} ({s}); the sample stays dry\n", .{ attach_sound, root.maResultDescription(attach_sound) });
                if (self.is_initialized) {
                    _ = ma.ma_node_attach_output_bus(@ptrCast(&self.sound), 0, endpoint, 0);
                }
                ma.ma_node_uninit(@ptrCast(node), null);
                self.driver.allocator.destroy(node);
                return;
            }
            ma.ma_delay_node_set_wet(node, wet);
            ma.ma_delay_node_set_dry(node, dry);
            self.reverb_node = node;
            self.reverb_delay_frames = delay_frames;
        }
    }

    /// Remove reverb from this sample, re-routing sound directly to the endpoint.
    fn removeReverb(self: *Sample) void {
        if (self.reverb_node) |node| {
            // Stop the sound before rewiring so the audio thread doesn't walk
            // through a node that's about to be freed.
            const was_playing = self.is_initialized and (ma.ma_sound_is_playing(&self.sound) != 0);
            if (was_playing) _ = ma.ma_sound_stop(&self.sound);
            if (self.is_initialized) {
                // Rewiring the sound back to the endpoint is what lets the
                // node be freed at all. Unchecked, a failure here freed a
                // node the sound still pointed at, and every later query
                // reported "no reverb" on a sample wired through freed
                // memory. Bail with the effect still installed (and playing
                // again if it was) so a later removal retries the reattach.
                const reattach = ma.ma_node_attach_output_bus(
                    @ptrCast(&self.sound),
                    0,
                    ma.ma_engine_get_endpoint(&self.driver.engine),
                    0,
                );
                if (reattach != ma.MA_SUCCESS) {
                    log("Sample.removeReverb: reattaching the sound to the endpoint failed ({d}: {s}); the reverb stays installed so the sound is not left wired to a freed node\n", .{ reattach, root.maResultDescription(reattach) });
                    if (was_playing) _ = ma.ma_sound_start(&self.sound);
                    return;
                }
            }
            _ = ma.ma_node_detach_output_bus(@ptrCast(node), 0);
            ma.ma_delay_node_uninit(node, null);
            self.driver.allocator.destroy(node);
            self.reverb_node = null;
            if (was_playing) _ = ma.ma_sound_start(&self.sound);
        }
    }

    pub fn getReverb(self: *const Sample) struct { room_type: f32, level: f32, reflect_time: f32 } {
        return .{
            .room_type = self.reverb_room_type,
            .level = self.reverb_level,
            .reflect_time = self.reverb_reflect_time,
        };
    }

    fn nativeRate(self: *const Sample) f32 {
        if (self.decoder) |d| return @floatFromInt(d.outputSampleRate);
        return @floatFromInt(self.driver.engine_sample_rate);
    }

    /// Effective pitch = (playback_rate / native) * playback_rate_factor, matching
    /// MSS's effective rate = original_playback_rate * playback_rate_factor. The
    /// rate and the factor compose rather than overwriting each other.
    pub fn applyEffectivePitch(self: *Sample) void {
        if (!self.is_initialized or self.decoder == null) return;
        const native = self.nativeRate();
        const base = self.target_rate orelse native;
        // The ratio and the factor are each finite, but their product can
        // overflow f32 (a 2x rate with a 3e38 factor): saturate the pitch,
        // while the stored factor still round-trips verbatim.
        self.pitch = finiteSaturated(if (native > 0) (base / native) * self.v7_rate_factor else self.v7_rate_factor);
        ma.ma_sound_set_pitch(&self.sound, self.pitch);
    }

    /// See resolvePlaybackRate.
    pub fn playbackRate(self: *Sample) i32 {
        return resolvePlaybackRate(self.target_rate, self.decoder);
    }

    pub fn setPlaybackRate(self: *Sample, rate: i32) void {
        // SDK (AIL_API_set_sample_playback_rate): a rate <= 0 is ignored, the
        // current rate is left unchanged.
        if (rate <= 0) return;
        self.target_rate = @floatFromInt(rate);
        self.applyEffectivePitch();
    }

    /// Set the low-pass cutoff using MSS's normalized 0..1 convention (1.0 =
    /// fully open). Stored for round-tripping; converted to the attached
    /// filter's Hz domain as cutoff*Nyquist when a filter is present.
    pub fn setLowPassNormalized(self: *Sample, norm: f32) void {
        // MSS (update_low_pass_coef): cutoff < 0 or >= 0.999 means fully open
        // (stored back as 1.0); otherwise the value is kept as-is.
        const eff: f32 = if (!(norm >= 0.0) or norm >= 0.999) 1.0 else norm;
        self.low_pass_cutoff_norm = eff;
        const f = self.attached_filter orelse return;
        const rate = self.driver.engine_sample_rate;
        const nyquist = @as(f64, @floatFromInt(rate)) / 2.0;
        f.setCutoff(@as(f64, eff) * nyquist);
    }

    pub fn setLoopCount(self: *Sample, count: i32) void {
        self.loop_count = count;
        self.loops_remaining.store(count, .release);
        log("Sample.setLoopCount: s={*}, count={d}\n", .{ self, count });
        // MSS uses 0 for infinite looping.
        if (self.is_initialized) {
            applyLoopCount(&self.sound, count);
        }
    }

    /// Channels the decoder outputs, or the format the app declared, defaulting
    /// to 2. Read by the v9 per-channel level getters.
    pub fn channelCount(self: *const Sample) u32 {
        if (self.decoder) |d| return @max(1, @as(u32, @intCast(d.outputChannels)));
        if (self.pcm_format) |fmt| return @max(1, fmt.channels);
        return 2;
    }

    pub fn bytesPerFrame(self: *const Sample) u32 {
        if (self.decoder) |d| {
            const bps = ma.ma_get_bytes_per_sample(d.outputFormat);
            // bps==0 for an unknown/unsupported format: fall back to the
            // 16-bit assumption below rather than reporting a 0-byte frame
            // that divides by zero in every byte<->frame conversion.
            if (bps > 0) return bps * @max(1, @as(u32, @intCast(d.outputChannels)));
        }
        // Fallback: use pcm_format if known, else assume 16-bit stereo
        if (self.pcm_format) |fmt| {
            const bpf = @as(u32, fmt.channels) * (@as(u32, fmt.bits) / 8);
            if (bpf > 0) return bpf;
        }
        return 4;
    }

    pub fn setLoopBlock(self: *Sample, start_bytes: i32, end_bytes: i32) void {
        applyLoopBlock(self, start_bytes, end_bytes);
    }

    fn setAdpcmBlocks(self: *Sample, src_fmt: WavSourceFormat) void {
        const blocks = src_fmt.adpcm orelse [2]u32{ 0, 0 };
        self.src_adpcm_block_align = blocks[0];
        self.src_adpcm_frames_per_block = blocks[1];
    }

    pub fn getPosition(self: *Sample) u32 {
        return bytePosition(self);
    }

    pub fn setPosition(self: *Sample, pos: u32) void {
        seekBytePosition(self, pos);
    }

    pub const MsPosition = struct { total: i32, current: i32 };

    pub fn getMsPosition(self: *Sample) MsPosition {
        return msPosition(self, self.v7_rate_factor);
    }

    pub fn setMsPosition(self: *Sample, ms: i32) void {
        seekMsPosition(self, ms, self.v7_rate_factor);
    }
};

pub const Sample3D = struct {
    driver: *DigitalDriver,
    // Slot this handle occupies in driver.samples_3d; see Sample.list_index.
    list_index: usize = 0,
    sound: ma.ma_sound,
    decoder: ?*ma.ma_decoder = null,
    owned_buffer: ?[]u8 = null,
    is_initialized: bool = false,
    is_done: std.atomic.Value(bool) = .init(false),
    is_paused: bool = false,
    was_stopped: bool = false, // SMP_STOPPED only after explicit stop (else SMP_DONE)
    driver_is_dead: bool = false,
    volume: f32 = 1.0,
    original_volume: i32 = 127,
    pitch: f32 = 1.0,
    target_rate: ?f32 = null,
    loop_count: i32 = 1,
    loops_remaining: std.atomic.Value(i32) = .init(1),
    loop_start_frame: u64 = 0,
    loop_end_frame: u64 = 0,
    eos_callback: std.atomic.Value(usize) = .init(0),
    obstruction: f32 = 0.0,
    occlusion: f32 = 0.0,
    exclusion: f32 = 0.0,
    effects_level: f32 = 0.0,
    auto_update: bool = false,
    velocity_x: f32 = 0.0,
    velocity_y: f32 = 0.0,
    velocity_z: f32 = 0.0,
    pos_x: f32 = 0.0,
    pos_y: f32 = 0.0,
    pos_z: f32 = 0.0,
    min_distance: f32 = 1.0,
    max_distance: f32 = 200.0, // MSS default (wavefile.cpp: min_dist=1, max_dist=200)
    cone_inner_rad: f32 = 360.0 * deg2rad,
    cone_outer_rad: f32 = 360.0 * deg2rad,
    cone_outer_volume: f32 = 1.0,
    // MSS default orientation (wavefile.cpp): face = +X (1,0,0), up = +Y (0,1,0).
    orient_fx: f32 = 1.0,
    orient_fy: f32 = 0.0,
    orient_fz: f32 = 0.0,
    orient_ux: f32 = 0.0,
    orient_uy: f32 = 1.0,
    orient_uz: f32 = 0.0,
    user_data: [root.user_data_slots]u32 = @splat(0),
    bounded_mem_ctx: ?*Sample.BoundedMemCtx = null,
    cached_length_frames: u64 = 0,

    fn eosCallbackBridge(pUserData: ?*anyopaque, pSound: ?*ma.ma_sound) callconv(.c) void {
        _ = pSound;
        const self: *Sample3D = @ptrCast(@alignCast(pUserData.?));
        if (restartLoopOnEnd(self)) return;
        self.is_done.store(true, .release);
        fireSampleCallback(&self.eos_callback, self);
    }

    pub fn bytesPerFrame(self: *const Sample3D) u32 {
        if (self.decoder) |d| {
            const bps = ma.ma_get_bytes_per_sample(d.outputFormat);
            if (bps > 0) return bps * @max(1, @as(u32, @intCast(d.outputChannels)));
        }
        return 4;
    }

    pub fn setLoopBlock(self: *Sample3D, start_bytes: i32, end_bytes: i32) void {
        applyLoopBlock(self, start_bytes, end_bytes);
    }

    pub fn init(driver: *DigitalDriver) !*Sample3D {
        const self = try driver.allocator.create(Sample3D);
        errdefer driver.allocator.destroy(self);
        self.* = .{ .driver = driver, .sound = undefined };
        // Same ordering as Sample.init: the slot is claimed only once append
        // has put the handle in it.
        try driver.samples_3d.append(driver.allocator, self);
        self.list_index = driver.samples_3d.items.len - 1;
        return self;
    }

    pub fn deinit(self: *Sample3D) void {
        if (!self.driver_is_dead) {
            const index = self.list_index;
            root.removeAt(&self.driver.samples_3d, index, struct {
                fn fixup(moved: *Sample3D, at: usize) void {
                    moved.list_index = at;
                }
            }.fixup);
        }
        self.cleanupPlaybackState();
        self.driver.allocator.destroy(self);
    }

    fn cleanupPlaybackState(self: *Sample3D) void {
        cleanupLoadedSound(self);
    }

    /// Shared post-init tail of every decoder-backed Sample3D load: adopt the
    /// decoder, cache the length, apply stored rate/volume state, register the
    /// EOS bridge, and re-apply all stored spatial settings (they may have been
    /// set before audio loaded). No fallible step here; callers assign their
    /// ownership fields first.
    fn finishDecoderLoad(self: *Sample3D, decoder: *ma.ma_decoder) void {
        self.decoder = decoder;
        self.is_initialized = true;
        self.is_done.store(false, .release);
        self.is_paused = false;
        // As in Sample.finishDecoderLoad: a failed query would leave the
        // previous load's frame count behind as the answer for this one.
        const len_result = ma.ma_sound_get_length_in_pcm_frames(&self.sound, &self.cached_length_frames);
        if (len_result != ma.MA_SUCCESS) {
            log("Sample3D: measuring the sample length failed ({d}: {s}); AIL_sample_length reports 0\n", .{ len_result, root.maResultDescription(len_result) });
            self.cached_length_frames = 0;
        }

        if (self.target_rate) |tr| {
            const native_rate = @as(f32, @floatFromInt(decoder.outputSampleRate));
            if (native_rate > 0) self.pitch = tr / native_rate;
        }

        self.applyVolume();
        ma.ma_sound_set_pitch(&self.sound, self.pitch);
        // Disable miniaudio looping on load; start() re-enables it for infinite
        // loops. Finite loop counting is handled by the EOS bridge.
        ma.ma_sound_set_looping(&self.sound, 0);
        _ = ma.ma_sound_set_end_callback(&self.sound, Sample3D.eosCallbackBridge, self);
        if (self.driver.rolloff_factor != 1.0) ma.ma_sound_set_rolloff(&self.sound, self.driver.rolloff_factor);
        if (self.driver.effectiveDoppler() != 1.0) ma.ma_sound_set_doppler_factor(&self.sound, self.driver.effectiveDoppler());
        ma.ma_sound_set_position(&self.sound, self.pos_x, self.pos_y, -self.pos_z);
        ma.ma_sound_set_velocity(&self.sound, self.velocity_x, self.velocity_y, -self.velocity_z);
        ma.ma_sound_set_min_distance(&self.sound, self.min_distance);
        ma.ma_sound_set_max_distance(&self.sound, self.max_distance);
        self.applyCone();
        ma.ma_sound_set_direction(&self.sound, self.orient_fx, self.orient_fy, -self.orient_fz);
        if (self.loop_end_frame > 0) {
            const range_result = ma.ma_data_source_set_range_in_pcm_frames(decoder, 0, self.loop_end_frame);
            if (range_result != ma.MA_SUCCESS) {
                log("Sample3D: setting the loop range to {d} frames on load failed ({d}: {s}); the sample plays its full length\n", .{ self.loop_end_frame, range_result, root.maResultDescription(range_result) });
            }
        }
    }

    pub fn loadFromOwnedMemory(self: *Sample3D, data: []u8) !void {
        self.cleanupPlaybackState();
        // Ownership transfers only on success (see Sample.loadFromOwnedMemory):
        // a failed init frees the image here so no caller can strand it.
        errdefer self.driver.allocator.free(data);

        const decoder = try self.driver.allocator.create(ma.ma_decoder);
        errdefer self.driver.allocator.destroy(decoder);
        var result = ma.ma_decoder_init_memory(data.ptr, data.len, null, decoder);
        if (result != ma.MA_SUCCESS) return error.DecoderInitFailed;

        result = ma.ma_sound_init_from_data_source(&self.driver.engine, @ptrCast(decoder), 0, null, &self.sound);
        if (result != ma.MA_SUCCESS) {
            _ = ma.ma_decoder_uninit(decoder);
            return error.SoundInitFailed;
        }
        // Take ownership only after all fallible steps succeed (see Sample.loadFromOwnedMemory).
        self.owned_buffer = data;
        self.finishDecoderLoad(decoder);
    }

    pub fn loadFromMemory(self: *Sample3D, data: []const u8, copy_data: bool) !void {
        self.cleanupPlaybackState();

        var internal_data = data;
        var owned_copy: ?[]u8 = null;
        if (copy_data) {
            owned_copy = try self.driver.allocator.dupe(u8, data);
            internal_data = owned_copy.?;
        }
        errdefer if (owned_copy) |c| self.driver.allocator.free(c);

        const decoder = try self.driver.allocator.create(ma.ma_decoder);
        errdefer self.driver.allocator.destroy(decoder);
        var result = ma.ma_decoder_init_memory(internal_data.ptr, internal_data.len, null, decoder);
        if (result != ma.MA_SUCCESS) return error.DecoderInitFailed;

        // Spatialization enabled by default (no MA_SOUND_FLAG_NO_SPATIALIZATION)
        result = ma.ma_sound_init_from_data_source(&self.driver.engine, @ptrCast(decoder), 0, null, &self.sound);
        if (result != ma.MA_SUCCESS) {
            _ = ma.ma_decoder_uninit(decoder);
            return error.SoundInitFailed;
        }
        self.owned_buffer = owned_copy;
        self.finishDecoderLoad(decoder);
    }

    fn loadFromBoundedPointer(self: *Sample3D, data_ptr: [*]const u8, max_size: usize) !void {
        self.cleanupPlaybackState();

        const ctx = try self.driver.allocator.create(Sample.BoundedMemCtx);
        errdefer self.driver.allocator.destroy(ctx);
        ctx.* = .{ .base = data_ptr, .size = max_size, .cursor = 0 };

        const decoder = try self.driver.allocator.create(ma.ma_decoder);
        errdefer self.driver.allocator.destroy(decoder);
        var result = ma.ma_decoder_init(Sample.boundedMemRead, Sample.boundedMemSeek, @ptrCast(ctx), null, decoder);
        if (result != ma.MA_SUCCESS) {
            // ctx/decoder are freed by their errdefers on this error return.
            return error.DecoderInitFailed;
        }

        result = ma.ma_sound_init_from_data_source(&self.driver.engine, @ptrCast(decoder), 0, null, &self.sound);
        if (result != ma.MA_SUCCESS) {
            _ = ma.ma_decoder_uninit(decoder);
            // decoder allocation and ctx are freed by their errdefers.
            return error.SoundInitFailed;
        }
        self.bounded_mem_ctx = ctx;
        self.finishDecoderLoad(decoder);
    }

    pub fn loadFromUnownedPointer(self: *Sample3D, data_ptr: [*]const u8) !void {
        switch (audio_detect.detectImageClass(data_ptr) orelse {
            // Unrecognized format: cannot bound reads from a bare pointer
            // (see Sample.loadFromUnownedMemoryUnknownSize). Refuse.
            return error.UnsupportedAudioFormat;
        }) {
            .sized => |detected| try self.loadFromMemory(data_ptr[0..detected], true),
            .streaming => try self.loadFromBoundedPointer(data_ptr, audio_detect.streaming_sentinel_size),
        }
    }

    pub fn loadFromPcm(self: *Sample3D, pcm_data: []const u8, channels: u16, rate: u32, bits: u16) !void {
        // Build a temp WAV; loadFromOwnedMemory will take ownership of the buffer
        const wav = try buildWavFromPcm(self.driver.allocator, pcm_data, channels, rate, bits);
        // No errdefer free: loadFromOwnedMemory owns the image on failure too.
        try self.loadFromOwnedMemory(wav);
    }

    pub fn start(self: *Sample3D) void {
        self.loops_remaining.store(self.loop_count, .release);
        self.is_done.store(false, .release);
        self.is_paused = false;
        self.was_stopped = false;
        if (self.is_initialized) {
            applyLoopCount(&self.sound, self.loop_count);
            // SDK AIL_API_start_3D_sample rewinds to the beginning before playing
            // (AIL_resume_3D_sample is what continues from the current position).
            // A failed rewind or start leaves the voice silent while status()
            // reads the flags above as a started sample, so each says so: the
            // seek failure still tries the start (the 2D path does the same),
            // and the start failure is the one that explains the silence.
            const seek_result = ma.ma_sound_seek_to_pcm_frame(&self.sound, 0);
            if (seek_result != ma.MA_SUCCESS) {
                log("Sample3D.start: rewinding to frame 0 failed ({d}: {s}); the sample starts from its current position\n", .{ seek_result, root.maResultDescription(seek_result) });
            }
            const start_result = ma.ma_sound_start(&self.sound);
            if (start_result != ma.MA_SUCCESS) {
                log("Sample3D.start: ma_sound_start failed ({d}: {s}); the sample stays silent\n", .{ start_result, root.maResultDescription(start_result) });
                self.is_done.store(true, .release);
            }
        }
    }

    pub fn stop(self: *Sample3D) void {
        // Match the 2D AIL_API_stop_sample contract: a no-op unless currently
        // SMP_PLAYING (DONE/STOPPED/never-started keep their status), and it
        // stops in place WITHOUT rewinding so AIL_resume_3D_sample continues
        // from the stop point. (A later AIL_start_3D_sample is what rewinds.)
        if (self.status() != .playing) return;
        if (self.is_initialized) {
            const stop_result = ma.ma_sound_stop(&self.sound);
            if (stop_result != ma.MA_SUCCESS) {
                log("Sample3D.stop: ma_sound_stop failed ({d}: {s}); the sample keeps playing and stays SMP_PLAYING\n", .{ stop_result, root.maResultDescription(stop_result) });
                return;
            }
        }
        self.is_done.store(false, .release);
        self.is_paused = false;
        self.was_stopped = true;
    }

    pub fn end(self: *Sample3D) void {
        // SDK AIL_API_end_sample (the 3D handle is an HSAMPLE): stop, mark
        // SMP_DONE, and fire the EOS callback once -- only if it was not already
        // done. No rewind (a later AIL_start_3D_sample is what rewinds).
        const already_done = self.status() == .done;
        if (self.is_initialized) {
            const stop_result = ma.ma_sound_stop(&self.sound);
            if (stop_result != ma.MA_SUCCESS) {
                log("Sample3D.end: ma_sound_stop failed ({d}: {s}); the sample is not marked done and keeps playing\n", .{ stop_result, root.maResultDescription(stop_result) });
                return;
            }
        }
        self.is_done.store(true, .release);
        if (already_done) return;
        fireSampleCallback(&self.eos_callback, self);
    }

    pub fn pause(self: *Sample3D) void {
        if (self.is_initialized and !self.is_paused and ma.ma_sound_is_playing(&self.sound) != 0) {
            // Setting is_paused on a failed stop would report a still-playing
            // voice as paused (SMP_STOPPED); only record it when the stop landed.
            const stop_result = ma.ma_sound_stop(&self.sound);
            if (stop_result != ma.MA_SUCCESS) {
                log("Sample3D.pause: ma_sound_stop failed ({d}: {s}); the sample keeps playing\n", .{ stop_result, root.maResultDescription(stop_result) });
                return;
            }
            self.is_paused = true;
        }
    }

    pub fn resumePlayback(self: *Sample3D) void {
        if (self.is_initialized and self.is_paused) {
            // Clearing is_paused on a failed start would report a stopped
            // voice as playing; only clear it when the voice actually starts.
            const start_result = ma.ma_sound_start(&self.sound);
            if (start_result != ma.MA_SUCCESS) {
                log("Sample3D.resumePlayback: ma_sound_start failed ({d}: {s}); the sample stays paused\n", .{ start_result, root.maResultDescription(start_result) });
                return;
            }
            self.is_paused = false;
        }
    }

    pub fn status(self: *Sample3D) SampleStatus {
        if (self.is_done.load(.acquire)) return .done;
        // Paused 3D samples report SMP_STOPPED (8), unlike 2D where paused reports SMP_PLAYING (4).
        if (self.is_paused) return .stopped;
        if (self.is_initialized and ma.ma_sound_is_playing(&self.sound) != 0) return .playing;
        // Never played / finished -> SMP_DONE; only explicit stop -> SMP_STOPPED.
        // Same dead at-end probe as Sample.status: its .done matched this
        // fallthrough for every !was_stopped voice, so dropping it changes
        // no status and removes a miniaudio walk from every non-playing
        // handle the active-sample poll visits.
        return if (self.was_stopped) .stopped else .done;
    }

    pub fn applyCone(self: *Sample3D) void {
        if (self.is_initialized) {
            ma.ma_sound_set_cone(&self.sound, satConeRad(self.cone_inner_rad), satConeRad(self.cone_outer_rad), self.cone_outer_volume);
        }
    }

    fn applyVolume(self: *Sample3D) void {
        if (self.is_initialized) {
            // MSS software 3D (m3d.cpp): obstruction has NO mix effect (it is only
            // volume-attenuated on EAX hardware, which we don't emulate); occlusion
            // drives a low-pass cutoff, not volume. The legacy H3DSAMPLE path has
            // no per-voice filter, so occlusion is approximated as a loudness
            // reduction here. Obstruction is intentionally omitted.
            // occlusion is stored verbatim (SDK m3d.cpp); clamp to [0,1] only
            // here, for the loudness-reduction approximation, so the getter can
            // still hand back out-of-range values faithfully.
            const occ = @min(1.0, @max(0.0, self.occlusion));
            const eff = self.volume * (1.0 - occ);
            ma.ma_sound_set_volume(&self.sound, @max(0.0, eff));
        }
    }

    pub fn setVolume(self: *Sample3D, volume: i32) void {
        // Clamped for the same reason as Sample.setVolume: AIL_3D_sample_volume
        // reports this field in the 0..127 domain.
        self.original_volume = std.math.clamp(volume, 0, 127);
        self.volume = root.mssVolumeToGain(volume);
        self.applyVolume();
    }

    pub fn setObstruction(self: *Sample3D, val: f32) void {
        // SDK m3d.cpp AIL_API_set_sample_obstruction: stores verbatim, no clamp
        // (and software 3D applies no mix effect for obstruction anyway).
        self.obstruction = val;
    }

    pub fn setOcclusion(self: *Sample3D, val: f32) void {
        // SDK stores verbatim; the mix-side clamp lives in applyVolume().
        self.occlusion = val;
        self.applyVolume();
    }

    pub fn setLoopCount(self: *Sample3D, count: i32) void {
        self.loop_count = count;
        self.loops_remaining.store(count, .release);
        if (self.is_initialized) {
            applyLoopCount(&self.sound, count);
        }
    }

    /// See resolvePlaybackRate.
    pub fn playbackRate(self: *Sample3D) i32 {
        return resolvePlaybackRate(self.target_rate, self.decoder);
    }

    pub fn setPlaybackRate(self: *Sample3D, rate: i32) void {
        // SDK: a rate <= 0 is ignored, the current rate is left unchanged
        // (matches the 2D Sample.setPlaybackRate guard).
        if (rate <= 0) return;
        const tr = @as(f32, @floatFromInt(rate));
        self.target_rate = tr;
        if (self.is_initialized) {
            if (self.decoder) |d| {
                const native_rate = @as(f32, @floatFromInt(d.outputSampleRate));
                if (native_rate > 0) self.pitch = tr / native_rate;
                ma.ma_sound_set_pitch(&self.sound, self.pitch);
            }
        }
    }

    pub fn getOffset(self: *Sample3D) u32 {
        return bytePosition(self);
    }

    pub fn setOffset(self: *Sample3D, pos: u32) void {
        seekBytePosition(self, pos);
    }

    pub fn getLength(self: *Sample3D) u32 {
        if (self.is_initialized) {
            const bpf = self.bytesPerFrame();
            // Saturating multiply: cached_length_frames is header-derived and
            // could overflow u64 before the clamp.
            return @as(u32, @intCast(@min(self.cached_length_frames *| @as(u64, bpf), std.math.maxInt(u32))));
        }
        return 0;
    }

    pub fn getMsPosition(self: *Sample3D) Sample.MsPosition {
        return msPosition(self, no_rate_factor);
    }

    pub fn setMsPosition(self: *Sample3D, ms: i32) void {
        seekMsPosition(self, ms, no_rate_factor);
    }

    pub fn setMinMaxDistance(self: *Sample3D, min_dist: f32, max_dist: f32) void {
        // Match the SDK (m3d.cpp): swap so min <= max. miniaudio's distance
        // attenuation is undefined when min_distance > max_distance.
        // A non-finite axis has no such order: NaN fails `lo > hi` both ways,
        // so it stored verbatim, reached ma_sound_set_{min,max}_distance, and
        // the getters handed it back forever. Keep the current bound per axis.
        var lo = if (std.math.isFinite(min_dist)) min_dist else self.min_distance;
        var hi = if (std.math.isFinite(max_dist)) max_dist else self.max_distance;
        if (lo > hi) std.mem.swap(f32, &lo, &hi);
        self.min_distance = lo;
        self.max_distance = hi;
        if (self.is_initialized) {
            ma.ma_sound_set_min_distance(&self.sound, lo);
            ma.ma_sound_set_max_distance(&self.sound, hi);
        }
    }

    // 3D coordinate handedness: MSS is LEFT-handed (forward=+Z, up=+Y, right =
    // up x forward = +X; confirmed by the SDK defaults listen_face=(0,0,1),
    // listen_up=(0,1,0), listen_cross=(1,0,0) in genericdig.cpp). miniaudio is
    // RIGHT-handed (forward=-Z). We negate Z on every coordinate crossing the
    // miniaudio boundary (sample + listener; position/velocity/direction; set,
    // and the listener getters) so the spatializer reproduces MSS geometry,
    // while stored values and getters stay in MSS space.
    pub fn setPosition(self: *Sample3D, x: f32, y: f32, z: f32) void {
        // Like setVelocity: a non-finite axis would stick in the stored
        // position and poison every later dead-reckoning step. Zero it.
        self.pos_x = finiteOrZero(x);
        self.pos_y = finiteOrZero(y);
        self.pos_z = finiteOrZero(z);
        if (self.is_initialized) {
            ma.ma_sound_set_position(&self.sound, self.pos_x, self.pos_y, -self.pos_z);
        }
    }

    /// Whether the auto-tick serve() step has work for this source.
    /// Free function on primitive args: serve() runs it per 3D sample per
    /// frame, so the predicate must not need the compiler to prove Sample3D
    /// field stability mid-loop.
    fn autoUpdateActive(auto: bool, vx: f32, vy: f32, vz: f32) bool {
        return auto and !(vx == 0 and vy == 0 and vz == 0);
    }

    /// Explicit dead-reckoning step for AIL_3D_update_position: advance the
    /// position by velocity over `dt_ms` milliseconds. Both this and the auto-tick
    /// updatePosition skip a sample at rest; only the auto-tick one also consults
    /// the `auto_update` flag, which an explicit update deliberately bypasses.
    pub fn updatePositionExplicit(self: *Sample3D, dt_ms: f32) void {
        // early-out when velocity is ~0, mirroring AIL_API_update_listener_3D_position.
        const eps: f32 = root.mss_epsilon;
        if (@abs(self.velocity_x) < eps and @abs(self.velocity_y) < eps and @abs(self.velocity_z) < eps) return;
        self.advancePosition(dt_ms);
    }
    pub fn setVelocity(self: *Sample3D, x: f32, y: f32, z: f32) void {
        // AIL_set_3D_velocity multiplies each axis by an app-supplied factor, so
        // a NaN or infinite component reaches this setter. Storing one poisons
        // dead reckoning (pos += velocity * dt) and the Doppler computation
        // forever, since none of them re-check. Zero is the still source.
        const vx = finiteOrZero(x);
        const vy = finiteOrZero(y);
        const vz = finiteOrZero(z);
        self.velocity_x = vx;
        self.velocity_y = vy;
        self.velocity_z = vz;
        if (self.is_initialized) {
            ma.ma_sound_set_velocity(&self.sound, vx, vy, -vz);
        }
    }

    pub fn updatePosition(self: *Sample3D, dt_ms: f32) void {
        if (!autoUpdateActive(self.auto_update, self.velocity_x, self.velocity_y, self.velocity_z)) return;
        self.advancePosition(dt_ms);
    }

    /// serve() auto-tick: dt is frame-finite by construction (see serve), so
    /// it skips advancePosition's per-sample finite guard.
    fn updatePositionAuto(self: *Sample3D, dt_ms: f32) void {
        if (!autoUpdateActive(self.auto_update, self.velocity_x, self.velocity_y, self.velocity_z)) return;
        self.advancePositionUnchecked(dt_ms);
    }

    /// One dead-reckoning step shared by the explicit and auto-tick updates.
    /// SDK m3d.cpp: velocity is per-millisecond, so position advances by
    /// velocity * dt_ms directly (NOT dt/1000). This is a geometric op on the
    /// object: the stored position moves even before a sound is loaded, and
    /// only the ma_sound push waits for initialization.
    fn advancePosition(self: *Sample3D, dt_ms: f32) void {
        if (!std.math.isFinite(dt_ms)) return; // NaN/Inf guard
        self.advancePositionUnchecked(dt_ms);
    }

    fn advancePositionUnchecked(self: *Sample3D, dt_ms: f32) void {
        // Saturate each axis: finite velocity times finite dt can overflow
        // f32, and an infinite stored position poisons every later step.
        self.pos_x = finiteSaturated(self.pos_x + self.velocity_x * dt_ms);
        self.pos_y = finiteSaturated(self.pos_y + self.velocity_y * dt_ms);
        self.pos_z = finiteSaturated(self.pos_z + self.velocity_z * dt_ms);
        if (self.is_initialized) {
            ma.ma_sound_set_position(&self.sound, self.pos_x, self.pos_y, -self.pos_z);
        }
    }
    pub fn setOrientation(self: *Sample3D, fx: f32, fy: f32, fz: f32, ux: f32, uy: f32, uz: f32) void {
        // SDK (m3d.cpp) normalizes face & up before storing; the getter returns
        // the stored unit vectors. (Zero-length vectors are left unchanged.)
        var face = [3]f32{ fx, fy, fz };
        var up = [3]f32{ ux, uy, uz };
        normalize3(&face);
        normalize3(&up);
        self.orient_fx = face[0];
        self.orient_fy = face[1];
        self.orient_fz = face[2];
        self.orient_ux = up[0];
        self.orient_uy = up[1];
        self.orient_uz = up[2];
        if (self.is_initialized) {
            ma.ma_sound_set_direction(&self.sound, face[0], face[1], -face[2]);
        }
    }
};

// --- Callback ABI regression tests -------------------------------------------
// These register REAL stdcall callbacks (not null) and drive the bridges that
// invoke them, asserting the single-arg HSAMPLE signature that the SDK mandates
// (AILSAMPLECB = void(HSAMPLE)). A wrong arity here corrupts the mixer-thread
// stack at runtime, a class of bug synthetic null-callback fuzzing cannot see.
const CbProbe = struct {
    var eob_hs: ?*anyopaque = null;
    var eos_hs: ?*anyopaque = null;
    var eob_calls: u32 = 0;
    var eos_calls: u32 = 0;
    fn reset() void {
        eob_hs = null;
        eos_hs = null;
        eob_calls = 0;
        eos_calls = 0;
    }
    fn onEob(s: ?*anyopaque) callconv(.winapi) void {
        eob_hs = s;
        eob_calls += 1;
    }
    fn onEos(s: ?*anyopaque) callconv(.winapi) void {
        eos_hs = s;
        eos_calls += 1;
    }
};

test "the first AIL_serve advances 3D sources by one frame, not by process uptime" {
    const drv = try DigitalDriver.init(std.testing.allocator, 44100, 16, 2);
    defer drv.deinit();
    const s3d = try Sample3D.init(drv);
    defer s3d.deinit();
    s3d.setVelocity(1.0, 0, 0);
    s3d.auto_update = true;

    drv.serve();
    // The dead-reckoning step is velocity * dt, so an unbounded dt (the epoch
    // as baseline) put the source thousands of seconds away on the first frame.
    // Exactly 0, not merely "< 1000": the first serve has no previous frame
    // to measure against and must not integrate at all, so any nonzero step
    // (e.g. a 999-unit leak from a clamped-but-still-applied dt) is the bug.
    try std.testing.expectEqual(@as(f32, 0.0), s3d.pos_x);
    try std.testing.expectEqual(@as(f32, 0.0), s3d.pos_y);
    try std.testing.expectEqual(@as(f32, 0.0), s3d.pos_z);
}

test "effectiveDoppler saturates a product of two finite factors" {
    const drv = try DigitalDriver.init(std.testing.allocator, 44100, 16, 2);
    defer drv.deinit();
    // Both setters accept any finite factor; 1e30 * 1e30 overflows f32. The
    // product is pushed to miniaudio verbatim, so an infinite doppler factor
    // left the driver's life instead of the largest finite one.
    drv.distance_factor = 1.0e30;
    drv.doppler_factor = 1.0e30;
    try std.testing.expectEqual(std.math.floatMax(f32), drv.effectiveDoppler());
    drv.doppler_factor = -1.0e30;
    try std.testing.expectEqual(-std.math.floatMax(f32), drv.effectiveDoppler());
    // Ordinary products are untouched.
    drv.distance_factor = 2.0;
    drv.doppler_factor = 3.0;
    try std.testing.expectEqual(@as(f32, 6.0), drv.effectiveDoppler());
}

test "dead reckoning saturates instead of storing an infinite position" {
    const drv = try DigitalDriver.init(std.testing.allocator, 44100, 16, 2);
    defer drv.deinit();
    const s3d = try Sample3D.init(drv);
    defer s3d.deinit();
    // Finite velocity times finite dt can still overflow f32; the stored
    // position must stay finite (saturated, sign preserved), because an
    // infinite axis poisons every later step and the getters report it.
    s3d.setVelocity(1.0e30, -1.0e30, 0);
    s3d.updatePositionExplicit(1.0e30);
    try std.testing.expectEqual(std.math.floatMax(f32), s3d.pos_x);
    try std.testing.expectEqual(-std.math.floatMax(f32), s3d.pos_y);
    try std.testing.expectEqual(@as(f32, 0.0), s3d.pos_z);
    // A further step in the opposite direction recovers instead of staying
    // pinned at infinity.
    s3d.setVelocity(-1.0e30, 1.0e30, 0);
    s3d.updatePositionExplicit(1.0e30);
    try std.testing.expect(std.math.isFinite(s3d.pos_x));
    try std.testing.expect(std.math.isFinite(s3d.pos_y));
}

test "the virtual clock origin is captured once, and keeps all 64 bits" {
    // The value is stored as two 32-bit halves because a 64-bit atomic does
    // not compile for the x86 target the DLL ships for, so a wide reading, a
    // first read that captures, and a second read that must not recapture are
    // all behaviours the split can lose and have to be checked for.
    var c: CapturedOnceI64 = .{};
    try std.testing.expectEqual(@as(?i64, null), c.read());

    const wide: i64 = @bitCast(@as(u64, 0x1234_5678_9abc_def0));
    try std.testing.expectEqual(wide, c.capture(wide));
    try std.testing.expectEqual(wide, c.read());
    // A later caller proposing a different origin gets the first one back, so
    // two threads racing here cannot measure elapsed from different bases.
    try std.testing.expectEqual(wide, c.capture(1));

    // A value whose halves differ in sign is the case a 32-bit-wide atomic
    // would silently flatten.
    var neg: CapturedOnceI64 = .{};
    try std.testing.expectEqual(@as(i64, -2), neg.capture(-2));
    try std.testing.expectEqual(@as(i64, -2), neg.read());
}

test "mixer milliseconds convert to engine frames at the engine rate" {
    // 1 s of mixer time is the engine's own frame count, not one frame.
    try std.testing.expectEqual(@as(u64, 44_100), mixTimeMsToFrames(1_000, 44_100));
    try std.testing.expectEqual(@as(u64, 0), mixTimeMsToFrames(0, 48_000));
    // Sub-millisecond remainders truncate downward rather than over-shooting
    // into the next millisecond.
    try std.testing.expectEqual(@as(u64, 1), mixTimeMsToFrames(1, 1_000));
    // A far-future timestamp saturates instead of wrapping into the past,
    // which would start the sound immediately.
    try std.testing.expect(mixTimeMsToFrames(std.math.maxInt(u64), 44_100) > 0);
    // No output rate: nothing to schedule against.
    try std.testing.expectEqual(@as(u64, 0), mixTimeMsToFrames(1_000, 0));
}

test "a playback delay keeps the engine's frame resolution, not the millisecond one" {
    // 250 ms at 44100 is 11025 frames. Measured from a frame counter that is not
    // on a millisecond boundary, the delay is added to that exact frame: going
    // through mixTimeMsToFrames and back first rounds the start down to a whole
    // millisecond, and a start point already in the past plays the voice at once
    // instead of holding it.
    try std.testing.expectEqual(@as(u64, 11_025), mixDelayToFrames(0, 250, 44_100));
    try std.testing.expectEqual(@as(u64, 11_026), mixDelayToFrames(1, 250, 44_100));
    // 48001 frames is one past a whole millisecond at 48 kHz and 441 ms is
    // 21168 frames, so a millisecond round trip would land on 69168 here.
    try std.testing.expectEqual(@as(u64, 69_169), mixDelayToFrames(48_001, 441, 48_000));
    // A zero or negative delay is the caller's "start now".
    try std.testing.expectEqual(@as(u64, 7), mixDelayToFrames(7, 0, 44_100));
    try std.testing.expectEqual(@as(u64, 7), mixDelayToFrames(7, -5, 44_100));
}

test "EOB/EOS callbacks fire with single HSAMPLE arg" {
    const s = try std.testing.allocator.create(Sample);
    defer std.testing.allocator.destroy(s);
    s.* = undefined;
    s.loops_remaining.store(1, .release);
    s.is_done.store(false, .release);
    s.eob_callback = .init(@intFromPtr(&CbProbe.onEob));
    s.eos_callback = .init(@intFromPtr(&CbProbe.onEos));
    s.sob_callback = .init(0);
    CbProbe.reset();
    // Final-loop completion path: must fire EOB then EOS, each with HSAMPLE only.
    Sample.eosCallbackBridge(s, null);
    try std.testing.expect(s.is_done.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), CbProbe.eob_calls);
    try std.testing.expectEqual(@as(u32, 1), CbProbe.eos_calls);
    try std.testing.expectEqual(@as(?*anyopaque, @ptrCast(s)), CbProbe.eob_hs);
    try std.testing.expectEqual(@as(?*anyopaque, @ptrCast(s)), CbProbe.eos_hs);
}

test "EOB stream bridge fires with single HSAMPLE arg" {
    const s = try std.testing.allocator.create(Sample);
    defer std.testing.allocator.destroy(s);
    s.* = undefined;
    s.eob_callback = .init(@intFromPtr(&CbProbe.onEob));
    s.last_loaded_buffer = .init(0);
    CbProbe.reset();
    // Buffer-drain bridge passes through buf_index/len/addr but the app callback
    // receives only HSAMPLE.
    Sample.streamEobBridge(@ptrCast(s), 1, 4096, null);
    try std.testing.expectEqual(@as(i32, 1), s.last_loaded_buffer.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), CbProbe.eob_calls);
    try std.testing.expectEqual(@as(?*anyopaque, @ptrCast(s)), CbProbe.eob_hs);
}

test "the end-of-sound bridge restarts a looping sample and clears the done flag" {
    const allocator = std.testing.allocator;
    const drv = try DigitalDriver.init(allocator, 44100, 16, 2);
    defer drv.deinit();
    const s = try Sample.init(drv);
    defer s.deinit();

    const pcm = try allocator.alloc(u8, 4410 * 2);
    defer allocator.free(pcm);
    @memset(pcm, 0);
    const wav = try buildWavFromPcm(allocator, pcm, 1, 44100, 16);
    defer allocator.free(wav);
    try s.loadFromMemory(wav, true);

    // 0 is MSS's infinite loop count, so loops_remaining is never decremented.
    // A restart that succeeded returns before the end callbacks, which is what
    // separates a looping sample from one that has played out; the failure arms
    // of restartLoopOnEnd take the same early return as the last iteration, so
    // the callbacks are what distinguishes them.
    s.setLoopCount(0);
    s.setLoopBlock(100, 4000);
    s.eob_callback = .init(@intFromPtr(&CbProbe.onEob));
    s.eos_callback = .init(@intFromPtr(&CbProbe.onEos));
    s.sob_callback = .init(0);
    CbProbe.reset();

    Sample.eosCallbackBridge(s, null);
    try std.testing.expectEqual(@as(u32, 0), CbProbe.eob_calls);
    try std.testing.expectEqual(@as(u32, 0), CbProbe.eos_calls);
    try std.testing.expectEqual(@as(i32, 0), s.loops_remaining.load(.acquire));

    // The last finite iteration takes the other arm: the count is spent, the
    // sound is done, and the end callbacks fire.
    s.setLoopCount(1);
    s.is_done.store(false, .release);
    CbProbe.reset();
    Sample.eosCallbackBridge(s, null);
    try std.testing.expect(s.is_done.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), CbProbe.eob_calls);
    try std.testing.expectEqual(@as(u32, 1), CbProbe.eos_calls);
}

test "3D state set before load lands on the loaded sound" {
    const allocator = std.testing.allocator;
    const drv = try DigitalDriver.init(allocator, 44100, 16, 2);
    defer drv.deinit();
    const s = try Sample.init(drv);
    defer s.deinit();
    s.is_3D = 1;
    s.s3d_pos = .{ 11, 22, 33 };
    s.s3d_vel = .{ 2, 3, 4 };
    s.s3d_face = .{ 0, 0, 1 };
    s.s3d_min_dist = 5.0;
    s.s3d_max_dist = 100.0;
    s.s3d_cone_inner_deg = 90.0;
    s.s3d_cone_outer_deg = 180.0;
    s.s3d_cone_outer_vol = 0.5;
    const pcm = try allocator.alloc(u8, 64);
    defer allocator.free(pcm);
    @memset(pcm, 0);
    const wav = try buildWavFromPcm(allocator, pcm, 1, 44100, 16);
    defer allocator.free(wav);
    try s.loadFromMemory(wav, true);
    try std.testing.expectEqual(@as(u32, 1), ma.ma_sound_is_spatialization_enabled(&s.sound));
    const pos = ma.ma_sound_get_position(&s.sound);
    try std.testing.expect(@abs(pos.x - 11) < 0.01 and @abs(pos.y - 22) < 0.01 and @abs(pos.z - (-33)) < 0.01);
    const vel = ma.ma_sound_get_velocity(&s.sound);
    try std.testing.expect(@abs(vel.x - 2) < 0.01 and @abs(vel.y - 3) < 0.01 and @abs(vel.z - (-4)) < 0.01);
    const dir = ma.ma_sound_get_direction(&s.sound);
    try std.testing.expect(@abs(dir.x) < 0.01 and @abs(dir.y) < 0.01 and @abs(dir.z - (-1)) < 0.01);
    try std.testing.expect(@abs(ma.ma_sound_get_min_distance(&s.sound) - 5.0) < 0.01);
    try std.testing.expect(@abs(ma.ma_sound_get_max_distance(&s.sound) - 100.0) < 0.01);
    var cone_in: f32 = 0;
    var cone_out: f32 = 0;
    var cone_vol: f32 = 0;
    ma.ma_sound_get_cone(&s.sound, &cone_in, &cone_out, &cone_vol);
    try std.testing.expect(@abs(cone_in - 90.0 * deg2rad) < 0.01);
    try std.testing.expect(@abs(cone_out - 180.0 * deg2rad) < 0.01);
    try std.testing.expect(@abs(cone_vol - 0.5) < 0.01);
}
