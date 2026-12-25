//! Digital engine: DigitalDriver, Sample/Sample3D, mix buses and effects.

const std = @import("std");
const root = @import("../root.zig");
const ma = @import("ma_c");
const log = @import("../utils/logger.zig").log;
const io: std.Io = std.Io.Threaded.global_single_threaded.io();
const handle_registry = @import("../utils/handle_registry.zig");

// Leaf imports taken by path, not through the root hub (root.zig's
// limits.zig/speaker.zig pattern): these leaves import only std and their
// siblings, so naming them directly keeps this file's hub edge to the
// shared state it genuinely needs (registries, allocator, io).
const fs_compat = @import("../utils/fs_compat.zig");
const removeAt = @import("../utils/list.zig").removeAt;
const maResultDescription = @import("../utils/ma_result.zig").maResultDescription;
const limits = @import("../utils/limits.zig");
const soundinfo = @import("../utils/soundinfo.zig");
const atomic64 = @import("../utils/atomic64.zig");
const clock = @import("../utils/clock.zig");
const mss_version: u16 = @import("build_options").mss_version;
// Sibling/owner types taken from their owners, not through the root hub
// (filter.zig pattern): Provider is rib/provider.zig's, Filter is
// engine/filter.zig's (which already imports this file for the driver
// it attaches to, so the edge mirrors it and does not widen the hub).
const rib_provider = @import("../rib/provider.zig");
const filter_mod = @import("filter.zig");

const mss_math = @import("../utils/mss_math.zig");
const saturate = @import("../utils/saturate.zig");
const deg2rad = mss_math.deg2rad;
/// Cone angle degrees -> radians, saturated at +-1.0e6 degrees. Any angle far
/// past 360 is a full cone to miniaudio, so this keeps the audible cone while
/// bounding the radians passed to ma_sound_set_cone; an unbounded angle (up to
/// f32max degrees, ~5.9e36 rad, still finite) turns the spatializer's cos()
/// into noise (full volume for a huge cone, a 0-degree cone when negated).
/// Callers keep the previous value on non-finite input; the guard here is
/// redundant.
pub fn coneRadFromDeg(deg: f32) f32 {
    if (!std.math.isFinite(deg)) return 360.0 * deg2rad;
    return std.math.clamp(deg, -1.0e6, 1.0e6) * deg2rad;
}
/// Apply coneRadFromDeg's saturation directly to Sample3D's radian fields.
pub fn satConeRad(rad: f32) f32 {
    if (!std.math.isFinite(rad)) return 360.0 * deg2rad;
    return std.math.clamp(rad, -1.0e6 * deg2rad, 1.0e6 * deg2rad);
}
/// Invert coneRadFromDeg for the 3D getter, saturating external radian state
/// to avoid Inf/NaN degrees.
pub fn coneDegFromRad(rad: f32) f32 {
    if (!std.math.isFinite(rad)) return 360.0;
    return std.math.clamp(rad / deg2rad, -1.0e6, 1.0e6);
}
const audio_detect = @import("audio_detect.zig");
const audio_encoding = @import("audio_encoding.zig");
const buildWavFromPcm = audio_encoding.buildWavFromPcm;
const StreamSource = @import("stream_buffer.zig").StreamSource;
const speaker = @import("../utils/speaker.zig");

/// MSS SPEED_OF_SOUND from wavefile.cpp (0.355 m/ms), so miniaudio's Doppler
/// scale matches Miles for the same raw game velocities.
const mss_speed_of_sound: f32 = 0.355;

/// MSS S3D falloff graph point (MSSGRAPHPOINT, SDK mss.h): distance/value plus
/// in/out tangents. Layout must match the SDK struct so a caller's
/// `MSSGRAPHPOINT*` can be `@memcpy`'d verbatim.
pub const FalloffGraphPoint = extern struct { x: f32, y: f32, itx: f32, ity: f32, otx: f32, oty: f32, itype: i32, otype: i32 };
/// MILES_MAX_FALLOFF_GRAPH_POINTS (SDK mss.h). A larger pointcount is rejected.
pub const max_falloff_points: usize = 5;
/// The four S3D falloff graphs a sample carries: volume, exclusion, lowpass, spread.
pub const FalloffKind = enum(usize) { volume = 0, exclusion = 1, lowpass = 2, spread = 3 };
/// Derive per-sample falloff array width from the enum so variants widen storage.
const falloff_kind_count: usize = @typeInfo(FalloffKind).@"enum".field_names.len;
comptime {
    const info = @typeInfo(FalloffKind).@"enum";
    for (info.field_names, info.field_values, 0..) |name, value, i| {
        if (value != i) @compileError("FalloffKind values must be dense from 0: " ++ name);
    }
}

/// Invoke one AILSAMPLECB slot (void callback(HSAMPLE)) if set. Atomic load:
/// the audio thread fires these while the game thread swaps the pointer.
pub fn fireSampleCallback(slot: *const std.atomic.Value(usize), sample: *anyopaque) void {
    const raw = slot.load(.acquire);
    if (raw == 0) return;
    const cb: *const fn (?*anyopaque) callconv(.winapi) void = @ptrFromInt(raw);
    cb(sample);
}

const satU64 = saturate.satU64;

/// Map a non-finite app-supplied float to 0. A NaN axis fails every comparison
/// and keeps a position or Doppler computation NaN for the sound's life; an
/// infinite one is equally unusable as a velocity or gain.
fn finiteOrZero(v: f32) f32 {
    return if (std.math.isFinite(v)) v else 0.0;
}

/// Saturate a computed f32 to the finite range, sign preserved (NaN -> 0).
/// A product of finite values (rate ratio * rate factor, the two 3D doppler
/// factors, velocity * dt) can overflow to infinity, which would poison every
/// later computation on it for the sample's life.
pub fn finiteSaturated(v: f32) f32 {
    if (std.math.isNan(v)) return 0.0;
    if (std.math.isInf(v)) return if (v > 0) std.math.floatMax(f32) else -std.math.floatMax(f32);
    return v;
}

/// Normalize a 3-vector in place, matching MSS RAD_vector_normalize (m3d.cpp):
/// a vector shorter than 1e-4 is left unchanged (avoids divide-by-zero).
fn normalize3(v: *[3]f32) void {
    // f64: squaring 1.5e38 overflows f32, and Inf/Inf zeroed a valid
    // direction. Non-finite components become 0 (no direction), which the
    // epsilon guard then leaves unchanged.
    for (v) |*c| c.* = finiteOrZero(c.*);
    const x: f64 = v[0];
    const y: f64 = v[1];
    const z: f64 = v[2];
    const len = @sqrt(x * x + y * y + z * z);
    if (len > mss_math.mss_epsilon) {
        v[0] = @floatCast(x / len);
        v[1] = @floatCast(y / len);
        v[2] = @floatCast(z / len);
    }
}

/// MSS loop count -> miniaudio looping flag: only 0 (infinite) sets it. The EOS
/// bridge counts finite repeats, seeking and restarting.
fn applyLoopCount(sound: *ma.ma_sound, count: i32) void {
    ma.ma_sound_set_looping(sound, if (count == 0) ma.MA_TRUE else ma.MA_FALSE);
}

/// Claim one end-of-play delivery for Sample and Sample3D. The bridge fires
/// from miniaudio's processing step, which re-fires on every step while the
/// sound reports at-end (atEnd clears only in ma_sound_start): a duplicate
/// delivery of the same end must neither spend a second loop nor re-fire
/// EOB/EOS. `eos_claim` is the claim token, armed false by start() for each
/// play; the CAS below is the single winner, taken before any spend, so the
/// loser returns without touching the count or the sound. Returns false when
/// an earlier delivery already claimed this end.
/// The field is touched only by address here, so a fabricated handle in a
/// test (a bare allocation) cannot fault on an uninitialized field value.
fn claimEosDelivery(self: anytype) bool {
    return self.eos_claim.cmpxchgStrong(false, true, .acq_rel, .acquire) == null;
}

/// End-of-sound loop restart for Sample and Sample3D. Atomic: the audio thread
/// runs the bridge while a game thread may restart the sample. `loops_remaining`
/// <= 0 means infinite (0 documented, negative treated the same) and is never
/// decremented. Returns false on the last iteration; the caller then fires its
/// end callbacks. The caller claims the delivery first (claimEosDelivery), so
/// the loop spend below runs at most once per end: a duplicate delivery that
/// read the same `remaining` cannot spend a second loop or restart a second
/// time. Infinite and last-pass ends need the claim too: a restart failure
/// spends the count, and a retried delivery would restart on it.
fn restartLoopOnEnd(self: anytype) bool {
    const remaining = self.loops_remaining.load(.acquire);
    // The last pass spends the final count: the getter reads 0 after playback
    // ends, not 1.
    if (remaining == 1) {
        self.loops_remaining.store(0, .release);
        return false;
    }
    if (remaining > 1) _ = self.loops_remaining.fetchSub(1, .acq_rel);
    // A failed restart ends the sound (count spent, end callbacks fire).
    // applyLoopBlock never checks the start frame is inside the decoded image,
    // so a loop start past EOF gets its seek rejected here; reporting success
    // would leave the sample SMP_PLAYING forever with no end callback, and an
    // infinite count would spin this for the life of the process.
    const seek_result = ma.ma_sound_seek_to_pcm_frame(&self.sound, self.loop_start_frame);
    if (seek_result != ma.MA_SUCCESS) {
        log("restartLoopOnEnd: seek to loop frame {d} failed ({d}: {s}); the sound ends here\n", .{ self.loop_start_frame, seek_result, maResultDescription(seek_result) });
        self.loops_remaining.store(0, .release);
        return false;
    }
    const start_result = ma.ma_sound_start(&self.sound);
    if (start_result != ma.MA_SUCCESS) {
        log("restartLoopOnEnd: restarting at loop frame {d} failed ({d}: {s}); the sound ends here\n", .{ self.loop_start_frame, start_result, maResultDescription(start_result) });
        self.loops_remaining.store(0, .release);
        return false;
    }
    return true;
}

/// The frame a loop block byte offset names. Offsets count the sample's own
/// data, so for IMA ADPCM they are compressed-block bytes: Miles 6.0i loops at
/// the start of the block the offset falls in (measured: NOLF's crane,
/// LIFT3.wav, 3709..9535 bytes of 512-byte blocks, loops frames 7119..18306).
/// Dividing by the decoded frame size put the loop at a quarter of the offset
/// or less, replaying a 66 ms stretch near the start.
fn loopFrameOfByte(self: anytype, bytes: u64, bpf: u32) u64 {
    if (@hasField(@TypeOf(self.*), "src_adpcm_block_align")) {
        if (self.src_adpcm_block_align > 0)
            return @divFloor(bytes, @as(u64, self.src_adpcm_block_align)) *| @as(u64, self.src_adpcm_frames_per_block);
    }
    // bpf==0 (e.g. pcm_format bits<8 before load) would divide by zero; the
    // caller guards too, but this leaf stays total.
    if (bpf == 0) return 0;
    return @divFloor(bytes, @as(u64, bpf));
}

/// The byte offset a loop frame stands for, the inverse of loopFrameOfByte.
/// Name the division: normalized block index, floored, like loopFrameOfByte.
pub fn loopByteOfFrame(self: anytype, frame: u64, bpf: u64) u64 {
    if (@hasField(@TypeOf(self.*), "src_adpcm_block_align")) {
        if (self.src_adpcm_block_align > 0 and self.src_adpcm_frames_per_block > 0)
            return @divFloor(frame, @as(u64, self.src_adpcm_frames_per_block)) *| self.src_adpcm_block_align;
    }
    return frame *| bpf;
}

/// MSS byte-offset loop block -> miniaudio frame ranges, for any type exposing
/// `bytesPerFrame`, `loop_start_frame`, `loop_end_frame` and `decoder` (Sample,
/// Sample3D).
fn applyLoopBlock(self: anytype, start_bytes: i32, end_bytes: i32) void {
    const bpf = self.bytesPerFrame();
    if (start_bytes >= 0 and bpf > 0) {
        self.loop_start_frame = loopFrameOfByte(self, @intCast(start_bytes), bpf);
    } else {
        self.loop_start_frame = 0;
    }
    if (end_bytes > 0 and bpf > 0) {
        const end_frame: u64 = loopFrameOfByte(self, @intCast(end_bytes), bpf);
        // A block spanning no whole frame (start == end after the divide, or
        // swapped arguments) gives miniaudio an uncrossable loop point and
        // truncating the range cuts the sample at the loop start. Play it
        // through unlooped instead.
        if (end_frame <= self.loop_start_frame) {
            log("Sample: loop block ({d}..{d} bytes) is empty at {d} bytes per frame; the sample plays without a loop\n", .{ start_bytes, end_bytes, bpf });
            self.loop_end_frame = 0;
            clearLoopRange(self);
            return;
        }
        self.loop_end_frame = end_frame;
        if (self.decoder) |d| {
            const range_result = ma.ma_data_source_set_range_in_pcm_frames(d, 0, self.loop_end_frame);
            if (range_result != ma.MA_SUCCESS) {
                log("Sample: setting the loop range to {d} frames failed ({d}: {s}); the previous range stands\n", .{ self.loop_end_frame, range_result, maResultDescription(range_result) });
            }
            // miniaudio's infinite loop seeks to the data source loop point
            // (default frame 0); without this the pre-roll before
            // loop_start_frame replays every pass.
            const loop_result = ma.ma_data_source_set_loop_point_in_pcm_frames(d, self.loop_start_frame, self.loop_end_frame);
            if (loop_result != ma.MA_SUCCESS) {
                log("Sample: setting the loop point {d}..{d} failed ({d}: {s}); an infinite loop restarts at frame 0\n", .{ self.loop_start_frame, self.loop_end_frame, loop_result, maResultDescription(loop_result) });
            }
        }
    } else {
        self.loop_end_frame = 0;
        clearLoopRange(self);
    }
}

/// Clear the decoder's loop range and loop point, so the whole source plays
/// unlooped. Shared by both no-loop arms of `applyLoopBlock`.
fn clearLoopRange(self: anytype) void {
    if (self.decoder) |d| {
        const range_result = ma.ma_data_source_set_range_in_pcm_frames(d, 0, std.math.maxInt(u64));
        if (range_result != ma.MA_SUCCESS) {
            log("Sample: clearing the loop range failed ({d}: {s}); the previous range stands\n", .{ range_result, maResultDescription(range_result) });
        }
        const loop_result = ma.ma_data_source_set_loop_point_in_pcm_frames(d, 0, std.math.maxInt(u64));
        if (loop_result != ma.MA_SUCCESS) {
            log("Sample: clearing the loop point failed ({d}: {s}); the previous loop point stands\n", .{ loop_result, maResultDescription(loop_result) });
        }
    }
}

/// Rate factor for types without a v7 playback-rate factor (3D handles, whose
/// datarate is the unscaled effective rate).
const no_rate_factor: f32 = 1.0;

/// Byte playback position for Sample.getPosition and Sample3D.getOffset, on
/// any type exposing `is_initialized`, `sound` and `bytesPerFrame`.
fn bytePosition(self: anytype) u32 {
    if (!self.is_initialized) return 0;
    var cursor: u64 = 0;
    const cursor_result = ma.ma_sound_get_cursor_in_pcm_frames(&self.sound, &cursor);
    if (cursor_result != ma.MA_SUCCESS) {
        log("sample position query failed ({d}: {s}); reporting 0\n", .{ cursor_result, maResultDescription(cursor_result) });
        return 0;
    }
    const bpf = self.bytesPerFrame();
    // Saturating multiply, as in Sample3D.getLength: @min cannot stop a
    // checked-build overflow panic in the multiply itself.
    return @as(u32, @intCast(@min(cursor *| @as(u64, bpf), std.math.maxInt(u32))));
}

/// Seek to a byte position, rounded (not floored) to the nearest
/// bytes-per-frame boundary like the SDK's AIL_API_set_sample_position.
fn seekBytePosition(self: anytype, pos: u32) void {
    if (!self.is_initialized) return;
    const bpf = self.bytesPerFrame();
    // Rounded to nearest: (pos + bpf/2) floored by bpf (bpf/2 floors for odd bpf).
    const frame: u64 = if (bpf > 0) @divFloor(@as(u64, pos) + bpf / 2, bpf) else 0;
    const seek_result = ma.ma_sound_seek_to_pcm_frame(&self.sound, frame);
    if (seek_result != ma.MA_SUCCESS) {
        log("sample seek to byte {d} (frame {d}) failed ({d}: {s}); playback position is unchanged\n", .{ pos, frame, seek_result, maResultDescription(seek_result) });
    }
}

/// Millisecond position for both sample types. The SDK datarate is the
/// effective rate (a set target rate overrides the decoder's native rate) times
/// the v7 rate factor, which only 2D samples carry (3D passes
/// `no_rate_factor`). f64 because f32 loses whole frames past 2^24 (about six
/// minutes at 44.1 kHz): jittery ms position, broken seek round trip.
fn msPosition(self: anytype, rate_factor: f32) Sample.MsPosition {
    var pos = Sample.MsPosition{ .total = 0, .current = 0 };
    if (self.is_initialized) {
        if (self.decoder) |decoder| {
            var cursor: u64 = 0;
            const cursor_result = ma.ma_sound_get_cursor_in_pcm_frames(&self.sound, &cursor);
            if (cursor_result != ma.MA_SUCCESS) {
                log("sample ms position query failed ({d}: {s}); reporting 0\n", .{ cursor_result, maResultDescription(cursor_result) });
                return pos;
            }
            const native = @as(f64, @floatFromInt(decoder.outputSampleRate));
            const base: f64 = if (self.target_rate) |tr| @as(f64, tr) else native;
            const effective = base * @as(f64, rate_factor);
            // Multiply before dividing: a pre-rounded `1000/rate` (~1e-9
            // ms/frame error in f32) drifts ~1 ms per billion frames.
            if (effective > 0) {
                // Round, not truncate: frame 7999 at 8000 Hz is 999.875 ms;
                // 999 seeks back 7 frames early. Matches seekBytePosition.
                pos.current = saturate.satI32(@round(@as(f64, @floatFromInt(cursor)) * 1000.0 / effective));
                pos.total = saturate.satI32(@round(@as(f64, @floatFromInt(self.cached_length_frames)) * 1000.0 / effective));
            }
        }
    }
    return pos;
}

/// Seek to a millisecond position; negative clamps to the start (satU64 maps
/// <0/NaN to 0). f64 keeps whole-frame accuracy (f32 spacing is 256 at a
/// one-day offset).
fn seekMsPosition(self: anytype, ms: i32, rate_factor: f32) void {
    if (!self.is_initialized) return;
    const decoder = self.decoder orelse return;
    const native = @as(f64, @floatFromInt(decoder.outputSampleRate));
    const base: f64 = if (self.target_rate) |tr| @as(f64, tr) else native;
    const effective = base * @as(f64, rate_factor);
    // A zero effective rate (a decoder reporting rate 0, no target rate)
    // has no millisecond-to-frame mapping: msPosition reports 0/0 there,
    // so seeking must not rewind to frame 0 as if the caller asked for 0 ms.
    if (!(effective > 0)) return;
    const frame = satU64(@round(@as(f64, @floatFromInt(ms)) * effective / 1000.0));
    const seek_result = ma.ma_sound_seek_to_pcm_frame(&self.sound, frame);
    if (seek_result != ma.MA_SUCCESS) {
        log("sample seek to {d} ms (frame {d}) failed ({d}: {s}); playback position is unchanged\n", .{ ms, frame, seek_result, maResultDescription(seek_result) });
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
        self.allocator.destroy(d);
        self.decoder = null;
    }
    if (self.bounded_mem_ctx) |ctx| {
        self.allocator.destroy(ctx);
        self.bounded_mem_ctx = null;
    }
    if (self.owned_buffer) |buf| {
        self.allocator.free(buf);
        self.owned_buffer = null;
    }
    if (@hasField(@TypeOf(self.*), "is_started")) self.is_started.store(false, .release);
}

/// Orphan a sample at driver close: stop and uninit its sound while the
/// engine still lives, then leave the handle for the game to release, as
/// orphaned sequences already are. `driver_closed_while_playing` records the
/// pre-close state for status(); `driver_is_dead` routes the later release
/// away from the freed driver and engine. The decoder and owned buffer stay
/// with the handle until release. Mirrors Sequence.stopAndUninit.
fn orphanAtDriverClose(self: anytype) void {
    if (self.is_started.load(.acquire) or
        (self.is_initialized and ma.ma_sound_is_playing(&self.sound) != 0))
    {
        self.driver_closed_while_playing = true;
    }
    if (self.is_initialized) {
        const stop_result = ma.ma_sound_stop(&self.sound);
        if (stop_result != ma.MA_SUCCESS) {
            log("orphanAtDriverClose: ma_sound_stop failed ({d}: {s}); the sound is uninitialized anyway\n", .{ stop_result, maResultDescription(stop_result) });
        }
        ma.ma_sound_uninit(&self.sound);
        self.is_initialized = false;
    }
    if (@hasField(@TypeOf(self.*), "is_started")) self.is_started.store(false, .release);
    if (@hasField(@TypeOf(self.*), "is_paused")) self.is_paused.store(false, .release);
    // Effect nodes wired into the dead engine graph: the sound stop+uninit
    // above detaches the voice, so uninit+destroy each orphaned node here
    // (Sample only; Sample3D has neither field). cleanupLoadedSound on
    // the later release cannot reach them (driver_is_dead skips the
    // rewire), so leaving them leaks one node allocation per orphaned
    // sample that had reverb/low-pass installed.
    if (@hasField(@TypeOf(self.*), "reverb_node")) {
        if (self.reverb_node) |node| {
            ma.ma_delay_node_uninit(node, null);
            self.allocator.destroy(node);
            self.reverb_node = null;
        }
    }
    if (@hasField(@TypeOf(self.*), "low_pass_node")) {
        if (self.low_pass_node) |node| {
            ma.ma_lpf_node_uninit(node, null);
            self.allocator.destroy(node);
            self.low_pass_node = null;
        }
    }
    // A streaming sample's ma_sound wraps its StreamSource; the uninit
    // above drops the sound but not the source. Deinit it here, while the
    // engine still lives, or cleanupLoadedSound on the later release
    // deinits a base whose sound is gone (and, when the game never
    // releases, leaks the source for the process life).
    if (@hasField(@TypeOf(self.*), "stream_active")) {
        if (self.stream_active) {
            self.stream_src.deinit();
            self.stream_active = false;
        }
    }
    self.driver_is_dead = true;
}

/// Engine PCM frames for an absolute engine-clock point in mixer milliseconds
/// (the unit of AIL_sample_mixed_ms, AIL_ms_count). miniaudio schedules in
/// frames; an unscaled ms value started sounds tens of thousands of times too
/// early. With no output rate, returns 0.
fn mixTimeMsToFrames(mix_ms: u64, sample_rate: u32) u64 {
    if (sample_rate == 0) return 0;
    const rate: u128 = sample_rate;
    // Exact in u128 (u64 ms * u32 rate < 2^96): no u64 wrap into the past and
    // no ms-bound clamp short of maxInt at the top of the range. +500 rounds
    // to nearest frame, like msPosition/seekMsPosition; truncation starts
    // every schedule up to a frame early.
    return @intCast(@min(@divFloor(@as(u128, mix_ms) * rate + 500, 1000), std.math.maxInt(u64)));
}

/// PCM frames elapsed on the engine clock; relative playback delays are
/// measured from here. A whole-millisecond reading can place the start up to
/// 1 ms in the past, so the voice plays at once instead of waiting.
///
/// Under a virtual clock the engine counter advances on wall time, so delays
/// from it would differ between runs of the same steps. The stepped library
/// clock is read instead, counted from the first reading, so delay frames
/// depend on the steps alone.
fn engineTimeFrames(self: *DigitalDriver) u64 {
    if (!clock.clock.isVirtual()) return ma.ma_engine_get_time_in_pcm_frames(&self.engine);
    // A clock at the epoch reads 0, so 0 cannot mean "no base yet";
    // CapturedOnceI64 (utils/atomic64.zig) tracks that in its own state word.
    const base: i64 = self.virtual_base_ns.read() orelse self.virtual_base_ns.capture(clock.nowNs());
    // i128: a clock rebased between capture and now can put the two readings
    // on opposite ends of i64, where the subtraction panics (debug) or wraps.
    // The span can likewise exceed i64 (base near minInt, now near maxInt),
    // so clamp to the i64 range before narrowing; a span past maxInt_ns
    // (~292 years) saturates instead of panicking or wrapping negative.
    const elapsed: i128 = @as(i128, clock.nowNs()) - @as(i128, base);
    const elapsed_ns: i64 = @intCast(std.math.clamp(elapsed, 0, std.math.maxInt(i64)));
    const rate: i96 = self.engine_sample_rate;
    if (rate == 0) return 0;
    const frames: i96 = @divTrunc(@as(i96, elapsed_ns) * rate, std.time.ns_per_s);
    return @intCast(@max(0, frames));
}

/// The frame an AIL_set_sample_playback_delay of `delay_ms` lands on, that many
/// ms after `now_frames`. Computed in frames to keep engine resolution; going
/// through mixTimeMsToFrames rounds down to a whole ms, losing up to 44 frames
/// at 44.1 kHz.
fn mixDelayToFrames(now_frames: u64, delay_ms: i32, sample_rate: u32) u64 {
    const delay_ns: i96 = @as(i96, @max(delay_ms, 0)) * std.time.ns_per_ms;
    return now_frames +| @as(u64, @intCast(@divTrunc(delay_ns * @as(i96, sample_rate), std.time.ns_per_s)));
}

/// A peak soft-limiter as a custom miniaudio node: passes audio below the knee
/// untouched and saturates peaks toward unity so a bus can't clip.
pub const LimiterNode = extern struct {
    base: ma.ma_node_base,

    const knee: f32 = 0.7;
    /// tanh(8) is 0.9999998, already 1.0 in the shaped f32 output, so input
    /// past this saturates instead of being tabulated.
    const clip_max: f32 = 8.0;
    const clip_table_bits: comptime_int = 10;
    const clip_table_len: usize = 1 << clip_table_bits;
    /// tanh sampled over [0, clip_max]. Replaces the libm call, which was the
    /// node's whole audio-thread cost; linear interpolation stays far below an
    /// f32 ULP of the shaped output.
    const clip_table: [clip_table_len + 1]f32 = blk: {
        @setEvalBranchQuota(1_000_000);
        var t: [clip_table_len + 1]f32 = undefined;
        for (0..clip_table_len + 1) |i| {
            // Exponential form: std.math.tanh is not comptime-evaluable.
            const x: f64 = @as(f64, @floatFromInt(i)) * clip_max / clip_table_len;
            const e2x = std.math.pow(f64, std.math.e, 2.0 * x);
            t[i] = @floatCast((e2x - 1.0) / (e2x + 1.0));
        }
        break :blk t;
    };

    /// tanh over [0, clip_max], interpolated from clip_table. Saturates to 1.0
    /// above the table; NaN passes through rather than becoming full scale.
    fn tanhClip(over: f32) f32 {
        if (!(over <= clip_max)) return if (over > clip_max) 1.0 else std.math.nan(f32);
        // clip_table_len/clip_max == 128 exactly (powers of two), so the
        // multiply is bit-identical to the divide.
        const pos = over * 128.0;
        const idx: usize = @intFromFloat(@min(pos, 1023.0));
        const frac = pos - @as(f32, @floatFromInt(idx));
        const lo = clip_table[idx];
        return lo + (clip_table[idx + 1] - lo) * frac;
    }

    /// 1/(1-knee), so softClip multiplies instead of dividing. The f32 nearest
    /// 10/3 can make `over` differ by 1 ulp from the divide; tanhClip already
    /// differs from libm tanh by far more (test bound 1e-5), and nothing
    /// compares this curve bit-for-bit.
    const inv_span: f32 = 1.0 / (1.0 - knee);

    pub fn softClip(x: f32) f32 {
        // NaN fails both comparisons and falls through.
        if (x >= -knee and x <= knee) return x;
        const a = @abs(x);
        const over = (a - knee) * inv_span;
        const shaped = knee + (1.0 - knee) * tanhClip(over);
        // NaN: tanhClip passes it through, so shaped is NaN and `x < 0` is
        // false; the result is NaN.
        return if (x < 0) -shaped else shaped;
    }
    pub fn process(_: ?*ma.ma_node, ppIn: [*c][*c]const f32, pInCount: [*c]u32, ppOut: [*c][*c]f32, pOutCount: [*c]u32) callconv(.c) void {
        const n = @min(pInCount.*, pOutCount.*);
        const in = ppIn[0];
        const out = ppOut[0];
        // One pass: quiet frames before the first loud/NaN sample are left
        // in place until that sample appears, then bulk-copied verbatim
        // (|x| <= knee passes through softClip, -0.0 included); from that
        // frame on every sample goes through softClip. NaN must reach
        // softClip for its passthrough, so it trips the switch like a loud
        // sample. An in-place block needs no copy at all.
        const in_place = @intFromPtr(in) == @intFromPtr(out);
        const nf: usize = n;
        var f: usize = 0;
        var clipping = false;
        while (f < nf) : (f += 1) {
            const l = in[f * 2];
            const r = in[f * 2 + 1];
            if (!clipping) {
                const al = @abs(l);
                const ar = @abs(r);
                if (al <= knee and ar <= knee) continue;
                clipping = true;
                if (f > 0 and !in_place) {
                    @memcpy(out[0 .. f * 2], in[0 .. f * 2]);
                }
            }
            out[f * 2] = softClip(l);
            out[f * 2 + 1] = softClip(r);
        }
        if (!clipping and !in_place) {
            @memcpy(out[0 .. nf * 2], in[0 .. nf * 2]);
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
        // Local for the block, written back once: through `self` the compiler
        // cannot hoist the load past writes to `out` (may alias the node).
        var env: f32 = self.env;
        // A poisoned envelope would NaN every later frame of the bus: restart
        // at unity.
        if (!std.math.isFinite(env) or env <= 0) env = 1.0;
        // At unity envelope a quiet-or-NaN frame passes through verbatim
        // (the in-loop fast path below): leave it in place until the first
        // loud frame, then bulk-copy the prefix with one @memcpy instead of
        // a per-frame branch+copy. @max absorbs a NaN operand, so a NaN
        // beside a quiet sample still routes to the verbatim copy exactly
        // as the in-loop path does. env stays 1.0 through the prefix, so
        // the loop resumes unchanged at the loud frame.
        const nf: usize = n;
        // Hoisted once per block: pointer equality cannot change in the loop
        // (nothing here reseats `in`/`out`), so the per-frame test was dead
        // work against the same two constants LimiterNode hoists.
        const in_place = @intFromPtr(in) == @intFromPtr(out);
        var f: usize = 0;
        var pending_copy = env == 1.0;
        while (f < nf) : (f += 1) {
            const l = in[f * 2];
            const r = in[f * 2 + 1];
            // Fast path for a quiet-or-NaN frame at unity envelope (the common
            // case): the full update would add exactly +0.0 to env and
            // multiply by 1.0, bit-identical (-0.0 included). @max absorbs a
            // NaN operand (reads as the other channel), so no isFinite check
            // is needed.
            const peak = @max(@abs(l), @abs(r));
            if (env == 1.0 and !(peak > threshold)) {
                if (!pending_copy and !in_place) {
                    out[f * 2] = l;
                    out[f * 2 + 1] = r;
                }
                continue;
            }
            if (pending_copy) {
                pending_copy = false;
                if (f > 0 and !in_place) {
                    @memcpy(out[0 .. f * 2], in[0 .. f * 2]);
                }
            }
            var target: f32 = 1.0;
            // An Inf peak (crafted stream) made target Inf/Inf = NaN, pinning
            // env at NaN forever; treat it as the loudest finite peak. NaN
            // already fails `peak > threshold`.
            if (peak > threshold) {
                target = if (std.math.isInf(peak)) 1.0 / ratio else (threshold + (peak - threshold) / ratio) / peak;
            }
            const coef: f32 = if (target < env) attack else release;
            env += (target - env) * coef;
            // No finiteness reset needed here: the entry guard made env
            // finite and positive, the fast path leaves it at 1.0, and in
            // this arm target is in [0.25, 1] (Inf peak maps to 1/ratio,
            // NaN peak leaves target 1), so the convex update stays finite.
            // A NaN sample still makes only this frame's output NaN.
            out[f * 2] = l * env;
            out[f * 2 + 1] = r * env;
        }
        if (pending_copy and nf > 0 and !in_place) {
            @memcpy(out[0 .. nf * 2], in[0 .. nf * 2]);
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

/// A v9 mixer bus: a miniaudio sound group samples route to, giving a submix
/// volume independent of the master.
pub const MixBus = struct {
    group: ma.ma_sound_group,
    index: i32,
    driver: *DigitalDriver,
    // Serializes effect-slot swaps: two concurrent enableLimiter(true)
    // calls would otherwise both pass the empty-slot check, install two
    // nodes, and leak (and orphan) one. Taken inside the walker's
    // registry_mutex when reached via AIL_enable_limiter; never held while
    // taking registry_mutex, so the order registry -> bus cannot invert.
    effect_mutex: std.Io.Mutex = .init,
    limiter: ?*LimiterNode = null,
    compressor: ?*CompressorNode = null,

    pub fn setVolume(self: *MixBus, vol: f32) void {
        ma.ma_sound_group_set_volume(&self.group, vol);
    }

    /// Insert the node into the bus's single effect slot, between the bus and
    /// the engine endpoint. No-op when the slot is occupied.
    fn installEffect(self: *MixBus, comptime Node: type, slot: *?*Node) void {
        if (slot.* != null) return;
        const eng = &self.driver.engine;
        const node = self.driver.allocator.create(Node) catch |err| {
            // Void API: log why the effect is absent.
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
            // As above: the slot stays empty, so log the reason.
            log("MixBus: {s} node init failed with {d} ({s})\n", .{ @typeName(Node), init_result, maResultDescription(init_result) });
            self.driver.allocator.destroy(node);
            return;
        }
        // A bus not reaching the endpoint is silent: log and undo rather than
        // leave the node unwired.
        const attach_endpoint = ma.ma_node_attach_output_bus(@ptrCast(node), 0, ma.ma_engine_get_endpoint(eng), 0);
        if (attach_endpoint != ma.MA_SUCCESS) {
            log("MixBus: {s} node could not attach to the endpoint ({d}); the effect is removed\n", .{ @typeName(Node), attach_endpoint });
            ma.ma_node_uninit(@ptrCast(node), null);
            self.driver.allocator.destroy(node);
            return;
        }
        // The group's attach decides whether the bus is heard. On failure,
        // undo and leave the slot empty ("effect off") rather than record an
        // effect on a silent bus.
        const attach_group = ma.ma_node_attach_output_bus(@ptrCast(&self.group.engineNode), 0, @ptrCast(node), 0);
        if (attach_group != ma.MA_SUCCESS) {
            log("MixBus: {s} node could not take the bus's output ({d}); the effect is removed\n", .{ @typeName(Node), attach_group });
            const reroute = ma.ma_node_attach_output_bus(@ptrCast(&self.group.engineNode), 0, ma.ma_engine_get_endpoint(eng), 0);
            if (reroute != ma.MA_SUCCESS) {
                // The slot is refused, but the group is still wired to the
                // node being freed below; name it instead of silent silence.
                log("MixBus: {s} node could not return bus {d} to the endpoint ({d}: {s}); the bus stays wired to the node being freed\n", .{ @typeName(Node), self.index, reroute, maResultDescription(reroute) });
            }
            ma.ma_node_uninit(@ptrCast(node), null);
            self.driver.allocator.destroy(node);
            return;
        }
        slot.* = node;
    }

    /// Route the bus straight back to the endpoint, then free the node.
    fn removeEffect(self: *MixBus, comptime Node: type, slot: *?*Node) void {
        const node = slot.* orelse return;
        // If the reattach fails, freeing the node would leave the group (and
        // the audio thread) pointing at freed memory. Keep the effect
        // installed so the bus stays heard; a later removal retries.
        const reattach = ma.ma_node_attach_output_bus(@ptrCast(&self.group.engineNode), 0, ma.ma_engine_get_endpoint(&self.driver.engine), 0);
        if (reattach != ma.MA_SUCCESS) {
            log("MixBus: {s} node removal failed to reattach the bus to the endpoint ({d}: {s}); the effect stays installed so the bus is not left wired to a freed node\n", .{ @typeName(Node), reattach, maResultDescription(reattach) });
            return;
        }
        ma.ma_node_uninit(@ptrCast(node), null);
        self.driver.allocator.destroy(node);
        slot.* = null;
    }

    /// Insert (on) or remove (off) a peak limiter between this bus and the
    /// engine endpoint.
    pub fn enableLimiter(self: *MixBus, on: bool) void {
        self.effect_mutex.lockUncancelable(io);
        defer self.effect_mutex.unlock(io);
        if (!on) {
            self.removeEffect(LimiterNode, &self.limiter);
            return;
        }
        // Already on: a repeat enable must not churn the installed node
        // (remove + reinstall would drop and rebuild the graph for no
        // change). One effect node per bus: remove a compressor first,
        // else the second attach orphans (and leaks) the first and
        // corrupts the routing.
        if (self.limiter != null) return;
        if (self.compressor != null) self.removeEffect(CompressorNode, &self.compressor);
        self.installEffect(LimiterNode, &self.limiter);
    }

    /// Insert (on) or remove (off) a compressor between this bus and the engine
    /// endpoint, replacing any limiter (one effect node per bus).
    pub fn installCompressor(self: *MixBus, on: bool) void {
        self.effect_mutex.lockUncancelable(io);
        defer self.effect_mutex.unlock(io);
        if (!on) {
            self.removeEffect(CompressorNode, &self.compressor);
            return;
        }
        // Already on: a repeat install must not churn the installed node.
        if (self.compressor != null) return;
        if (self.limiter != null) self.removeEffect(LimiterNode, &self.limiter);
        self.installEffect(CompressorNode, &self.compressor);
    }

    /// Route a sample's output through this bus instead of straight to the
    /// engine endpoint. Returns true on success. A refused attach is logged
    /// with the sample and bus: the caller stores the bus index either way,
    /// so an attach failure the log cannot see reads as a successful route
    /// that plays dry.
    pub fn route(self: *MixBus, s: *Sample) bool {
        if (!s.is_initialized) {
            log("MixBus.route: sample {*} is not initialized; it stays on its current output and will be rerouted on load\n", .{s});
            return false;
        }
        // Route the sample's current source (its low-pass node when one is
        // installed) so bussing does not silently drop the cutoff.
        const result = ma.ma_node_attach_output_bus(
            s.outputSource(),
            0,
            @ptrCast(&self.group.engineNode),
            0,
        );
        if (result != ma.MA_SUCCESS) {
            log("MixBus.route: attaching sample {*} to bus {d} failed ({d}: {s}); the sample stays on its current output\n", .{ s, self.index, result, maResultDescription(result) });
            return false;
        }
        return true;
    }
};

pub const SampleStatus = enum(u32) {
    free = 1, // SMP_FREE
    done = 2, // SMP_DONE
    playing = 4, // SMP_PLAYING
    stopped = 8, // SMP_STOPPED
    playing_but_released = 16, // SMP_PLAYINGBUTRELEASED
};

/// DIG_F_* format codes (mss.h): the low bits name the raw PCM layout, masks
/// above 3 are flags ORed into the same word. Named once here so no second
/// spelling drifts. `multi_channel` (16) packs the channel count in the high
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

/// The DIG_F_* format word for `channels` channels at 8- or 16-bit, the
/// encoding half of `AIL_WAV_file_write`'s decode: MSS 8.0+ spells more than
/// stereo as the channel count in the high 16 bits under
/// DIG_F_MULTICHANNEL_MASK, over the same low mono/stereo bits; pre-8.0 has
/// no multichannel spelling (bit 16 was DIG_F_USING_ASI), so a wide layout
/// reports the stereo code.
pub fn digFormatCode(channels: u32, is_16bit: bool) i32 {
    const low: u32 = @backingInt(if (channels >= 2)
        (if (is_16bit) DigFormat.stereo_16 else DigFormat.stereo_8)
    else if (is_16bit)
        DigFormat.mono_16
    else
        DigFormat.mono_8);
    if (channels > 2 and mss_version >= 80) {
        const word: u32 = (@as(u32, @min(channels, std.math.maxInt(u16))) << 16) | dig_f_multichannel_mask | low;
        return @as(i32, @bitCast(word));
    }
    return @intCast(low);
}

/// QSTAT_* codes AIL_quick_status reports (its own enum, not SMP_*).
pub const QuickStatus = enum(u32) {
    done = 1, // QSTAT_DONE
    loaded = 2, // QSTAT_LOADED
    playing = 3, // QSTAT_PLAYING
    _,
};

/// Deepest system-state stack AIL_system_state_level's u8 can report. Capacity
/// is reserved at init so a push within the cap cannot fail to grow.
pub const max_system_state_level: usize = 255;

/// Most mixer buses per driver. Each is a sound group in the node graph and
/// only freeAllBusses releases them, so this bounds the graph against a caller
/// allocating in a loop.
pub const max_mixer_buses: usize = 64;

/// Most unreleased 2D sample handles per driver. A handle left allocated
/// (game leak or hostile loop) stays in the driver's list with its decode
/// buffer, so the count is capped like the bus list.
pub const max_digital_samples: usize = 1024;

/// Most unreleased 3D sample handles per driver. A game sizes its 3D voice
/// pool from "Maximum supported samples" (the live DIG_MIXER_CHANNELS
/// preference, 64 by default), so this ceiling sits far past any pool; a
/// caller allocating in a loop still stops here.
pub const max_3d_samples: usize = 4096;

pub const DigitalDriver = struct {
    engine: ma.ma_engine,
    allocator: std.mem.Allocator,
    // Outstanding opens. AIL_open_digital_driver and AIL_waveOutOpen open the
    // same process-wide device, so a game may hold and release one handle
    // through both; the driver lives until the last close, and neither close
    // path tears down a device the other still owns.
    refs: std.atomic.Value(usize) = std.atomic.Value(usize).init(1),
    // Guards membership of `samples`, `samples_3d`, `buses` and `filters`
    // (append, swapRemove and the `list_index` fixup that follows it): a
    // walk on one thread (AIL_serve, a group op, a doppler push) must never
    // iterate a list another thread is reallocating, nor touch a handle
    // whose release already unlinked and freed it. Walks that fire user
    // callbacks (group start/end) collect matches under the lock and act
    // unlocked; membership changes take it only for the list edit itself.
    // Lock order: below driver_table_mutex, above MixBus.effect_mutex,
    // never above either.
    registry_mutex: std.Io.Mutex = .init,
    providers: std.ArrayListUnmanaged(*rib_provider.Provider),
    // Timers are tracked only in root.global_timers (capped, drained at
    // shutdown); a per-driver list here was never appended to.
    samples: std.ArrayListUnmanaged(*Sample),
    // Miles 6 master volume, 0..127 as given; scaled to 0..128
    // (mss_math.v6Scale128) on use. Atomic: the setter writes it while
    // sample setVolume and the getter read it from any thread.
    v6_master_volume: std.atomic.Value(i32) = .init(127),
    // v9 system-state stack: master volume saved per push; depth is the level
    // count and pop restores its push's value. Capacity reserved in init,
    // depth capped at max_system_state_level, so push and pop stay in step.
    system_state_stack: std.ArrayListUnmanaged(f32) = .empty,
    // v9 bus mixer: submix groups samples can be routed to.
    buses: std.ArrayListUnmanaged(*MixBus) = .empty,
    // Per-mix callback (AILMIXERCB) invoked from the engine's process hook.
    mix_callback: ?*const fn (?*DigitalDriver) callconv(.winapi) void = null,
    // Captured at init: ma_engine_get_channels walks the node graph per call,
    // and mixDispatch called it per block on the audio thread.
    engine_channels: u32 = 2,
    // Captured at init for the same reason (ma_engine_get_sample_rate chases
    // the device with a fallback recompute; read by rate reads, setVolumePanF,
    // reverb rebuild, low-pass). The rate never changes after init.
    engine_sample_rate: u32 = 44100,
    samples_3d: std.ArrayListUnmanaged(*Sample3D) = .empty,
    // Handles with auto_update set, in toggle order: serve() walks only
    // these, so a frame with most handles manual pays for the few that move.
    // Order is unobservable (the auto steps are independent), so a
    // swap-remove on disable keeps the exit O(1) via Sample3D.auto_list_index,
    // as Sample.list_index does for samples_3d. Membership is under
    // registry_mutex, as samples_3d is; auto_update_count mirrors its length
    // for the lock-free skip when empty. Direct field writes to auto_update
    // (tests) bypass both and do not advance in serve().
    auto_samples_3d: std.ArrayListUnmanaged(*Sample3D) = .empty,
    // Monotonic ns of the last AIL_serve; auto-updating 3D sources advance by
    // the frame time. ns, not ms: a 240 Hz serve is 4.17 ms, and a truncated
    // ms delta drops every serve not crossing a ms boundary. Atomic: two
    // AIL_serve callers (game thread, audio thread) exchanging through this
    // pair must not tear the i64 or both integrate the same interval.
    last_serve_ns: atomic64.AtomicI64 = .{},
    // Whether last_serve_ns holds a reading; 0 is a valid reading (virtual
    // clock at 0), so a flag rather than a sentinel.
    serve_started: std.atomic.Value(bool) = .init(false),
    // Length of auto_samples_3d, kept as a plain count so serve() can skip
    // its walk (and the registry lock) when nothing auto-updates, the common
    // 2D-only case. Maintained alongside the list under registry_mutex;
    // api/3d.zig maintains it via setAutoUpdate, so a direct field write to
    // Sample3D.auto_update (tests) bypasses it and does not auto-tick.
    // Updated under registry_mutex, read lock-free by serve(): atomic so the
    // skipped walk observes a whole count, never a torn one.
    auto_update_count: std.atomic.Value(u32) = .init(0),
    // Origin of the virtual engine clock (see engineTimeFrames), captured on
    // first use.
    virtual_base_ns: atomic64.CapturedOnceI64 = .{},
    // Bit-stored atomics: setters write from the game thread while
    // effectiveDoppler/sample init and the getters read from any thread.
    rolloff_factor_bits: std.atomic.Value(u32) = .init(@bitCast(@as(f32, 1.0))),
    doppler_factor_bits: std.atomic.Value(u32) = .init(@bitCast(@as(f32, 1.0))),
    distance_factor_bits: std.atomic.Value(u32) = .init(@bitCast(@as(f32, 1.0))),
    room_type: std.atomic.Value(i32) = .init(0),
    speaker_type: std.atomic.Value(i32) = .init(0),
    // MSS v7 unified-API master-reverb / room state (stored; queried back).
    v7_master_reverb_decay_bits: std.atomic.Value(u32) = .init(0),
    v7_master_reverb_predelay_bits: std.atomic.Value(u32) = .init(0),
    v7_master_reverb_damping_bits: std.atomic.Value(u32) = .init(0),
    v7_master_reverb_dry_bits: std.atomic.Value(u32) = .init(@bitCast(@as(f32, 1.0))),
    // SDK genericdig.cpp inits reverb[0].master_wet = 1.0F, a neutral
    // multiplier on per-sample wet sends (samples default to wet_level 0, so
    // no added reverb). 0 would zero all sample reverb.
    v7_master_reverb_wet_bits: std.atomic.Value(u32) = .init(@bitCast(@as(f32, 1.0))),
    v7_room_type: std.atomic.Value(i32) = .init(0),
    // DSP processor callbacks [input_stage, output_stage], stored for queries;
    // never invoked (miniaudio owns the processing graph). Bit-stored
    // atomics: setters/getters run on any game thread, so the plain pair
    // raced (torn swap on 32-bit: prev read then store lost a concurrent
    // set and could return a half pointer).
    driver_processors: [2]std.atomic.Value(usize) = @splat(.init(0)),
    // Filters opened on this driver, freed on driver close.
    filters: std.ArrayListUnmanaged(*filter_mod.Filter) = .empty,

    pub fn init(allocator: std.mem.Allocator, frequency: u32, _: i32, channels: u32) !*DigitalDriver {
        log("DigitalDriver.init called: freq={d}, channels={d}\n", .{ frequency, channels });
        const self = try allocator.create(DigitalDriver);
        log("DigitalDriver.init: self={*}\n", .{@as(*anyopaque, self)});
        self.* = .{
            .engine = undefined,
            .allocator = allocator,
            .providers = .empty,
            .samples = .empty,
            .samples_3d = .empty,
            .auto_samples_3d = .empty,
        };
        // Reserve the whole system-state stack so every push within the cap
        // is infallible; a failed grow would desync the level count from the
        // saved volumes, and the next pop would restore an earlier level's.
        // The serve baseline is not seeded here: serve() takes its own first
        // reading (serve_started), so sources do not advance by process
        // uptime.
        self.system_state_stack.ensureTotalCapacity(allocator, max_system_state_level) catch |err| {
            log("DigitalDriver.init: system-state stack reservation failed ({any})\n", .{err});
            allocator.destroy(self);
            return error.OutOfMemory;
        };
        // Every failure below frees `self`; each deinitializes the reserved
        // stack before the destroy (ma_engine_init fails whenever the
        // backend has no device, and games probing for audio retry).
        // An errdefer here would run after that destroy, on freed memory.
        var config = ma.ma_engine_config_init();
        if (@import("builtin").is_test) {
            config.noDevice = ma.MA_TRUE;
        }
        // Clamp to miniaudio's ranges; insane values (e.g. a 2-billion channel
        // count from a bogus AIL_quick_startup) abort inside ma_engine_init.
        // Ceilings are miniaudio's own constants, tracking the vendored header.
        config.sampleRate = if (frequency == 0) 44100 else @min(frequency, @as(u32, @intCast(ma.ma_standard_sample_rate_max)));
        config.channels = if (channels == 0) 2 else @min(channels, @as(u32, @intCast(ma.MA_MAX_CHANNELS)));
        // Each sound is resampled to the mix rate by the pitch/Doppler
        // resampler, whose low-pass miniaudio disables (lpfOrder 0,
        // ma_engine_config_init). Bare linear upsampling of 22050 Hz to a
        // 44100 Hz mix left a mirror image at 11-22 kHz, 30-45 dB down; with
        // the filter on the image goes and a 44100 Hz sound (speech) keeps its
        // range. Miles 6 avoids the image by mixing at the game's open rate
        // (22050 Hz for NOLF), which drops that range too.
        config.pitchResampling = ma.ma_resampler_config_init(ma.ma_format_f32, 0, 0, 0, ma.ma_resample_algorithm_linear);
        config.pitchResampling.linear.lpfOrder = ma.MA_MAX_FILTER_ORDER;
        config.onProcess = &mixDispatch; // drives AIL_register_mix_callback
        config.pProcessUserData = self;
        // Seeded for blocks mixed during init; refreshed from the engine below.
        self.engine_channels = config.channels;
        self.engine_sample_rate = config.sampleRate;
        const result = ma.ma_engine_init(&config, &self.engine);
        if (result != ma.MA_SUCCESS) {
            log("ma_engine_init failed: {d} ({s})\n", .{ result, maResultDescription(result) });
            self.system_state_stack.deinit(allocator);
            allocator.destroy(self);
            return error.EngineInitFailed;
        }
        // Check both pointers: with no output device ma_engine_init succeeds
        // with pDevice set and pContext null.
        if (self.engine.pDevice) |device| {
            if (device.*.pContext != null) {
                log("ma_engine_init success. Backend: {s}\n", .{ma.ma_get_backend_name(device.*.pContext.*.backend)});
            } else {
                log("ma_engine_init success. (No Device)\n", .{});
            }
        } else {
            log("ma_engine_init success. (No Device)\n", .{});
        }
        // Cache the fixed channel count and rate. Reading the live engine
        // keeps get_sample_rate's fallback to the device rate.
        self.engine_channels = ma.ma_engine_get_channels(&self.engine);
        self.engine_sample_rate = ma.ma_engine_get_sample_rate(&self.engine);

        // MSS compares SPEED_OF_SOUND = 0.355 m/ms (wavefile.cpp) directly to
        // raw game velocities (distance_factor, doppler_factor default 1).
        // miniaudio's 343.3 m/s default gives a ~1000x weaker shift. With MSS's
        // constant, first order equals MSS's c/(c+v); the OpenAL form diverges
        // only near the speed of sound, where both clamp.
        if (ma.ma_engine_get_listener_count(&self.engine) > 0) {
            ma.ma_spatializer_listener_set_speed_of_sound(&self.engine.listeners[0], mss_speed_of_sound);
        }

        // Register before publishing: 3D setters treat an untracked driver as
        // a Sample3D and write through the wrong layout.
        if (!root.registerDriver(self)) {
            ma.ma_engine_uninit(&self.engine);
            self.system_state_stack.deinit(allocator);
            allocator.destroy(self);
            return error.DriverHandleUntrackable;
        }
        root.setLastDigitalDriver(self);
        return self;
    }

    /// Hard-clip one mixed sample to full scale, as Miles 6 does (32-bit sums
    /// through `packssdw` or compares against 0x7FFF / -0x8000, no soft knee).
    /// NaN becomes silence, not full scale.
    pub fn clipToFullScale(x: f32) f32 {
        // In-range samples (the overwhelming case in the per-block mix loop)
        // pass through with one range test: NaN fails it and falls to the
        // clamp path, where the explicit NaN guard still yields silence
        // (Zig's @min/@max return the other operand for NaN, so a bare clamp
        // would map NaN to a bound). -0.0 is in range and returns itself.
        if (x >= -1.0 and x <= 1.0) return x;
        const clamped = @max(-1.0, @min(1.0, x));
        return if (x == x) clamped else 0.0;
    }

    /// Engine onProcess hook, once per mixed block on the audio thread. Clips
    /// the f32 block here whatever the device format: sums past full scale
    /// (1.10 measured in a game) otherwise reached a float device unclipped.
    pub fn mixDispatch(user: ?*anyopaque, frames: [*c]f32, frame_count: u64) callconv(.c) void {
        const self: *DigitalDriver = @ptrCast(@alignCast(user orelse return));
        if (frames != null and frame_count > 0) {
            // Saturating: the product is a callback block count times the
            // channel count; an unchecked multiply panics (safe builds) or
            // wraps (release) before the narrowing cast on a hostile or
            // corrupt frame count, as at the other byte-count sites.
            const total: usize = @intCast(@min(frame_count *| @as(u64, self.engine_channels), std.math.maxInt(usize)));
            const vals = frames[0..total];
            // One fused pass, each sample read once. Until the first sample
            // needs clipping (out of range or NaN, which fails the in-range
            // test exactly as in clipToFullScale's fast path), samples are
            // only read: clipToFullScale would return each in-range sample
            // verbatim (-0.0 included), so leaving it in place leaves the
            // prefix byte-identical. From that sample on, every sample goes
            // through clipToFullScale (identity in range, clamp or silence
            // out of it). The result matches a full clip pass bit for bit,
            // without the old scan-then-reclip second read of the tail.
            var clipping = false;
            for (vals) |*v| {
                if (!clipping and v.* >= -1.0 and v.* <= 1.0) continue;
                clipping = true;
                v.* = clipToFullScale(v.*);
            }
        }
        // Atomic: written on the app thread by AIL_register_mix_callback.
        if (@atomicLoad(?*const fn (?*DigitalDriver) callconv(.winapi) void, &self.mix_callback, .acquire)) |cb| cb(self);
    }

    /// Allocate a mixer bus (a miniaudio sound group), capped at
    /// max_mixer_buses (see there).
    pub fn allocateBus(self: *DigitalDriver) ?*MixBus {
        // Cap check and index assignment run under registry_mutex (two
        // concurrent allocations must not both claim the last slot or the
        // same index); the sound-group init runs unlocked, and the append
        // re-checks the cap under the lock so a racing allocation cannot
        // push past it.
        self.registry_mutex.lockUncancelable(io);
        const would_be: usize = self.buses.items.len;
        const at_cap = would_be >= max_mixer_buses;
        self.registry_mutex.unlock(io);
        if (at_cap) {
            log("allocateBus: bus cap ({d}) reached; no mixer bus was created\n", .{max_mixer_buses});
            return null;
        }
        // AIL_allocate_bus reports only "no bus", so each of the three
        // failures logs itself with the would-be bus index.
        const bus = self.allocator.create(MixBus) catch |err| {
            log("allocateBus: bus {d} could not be allocated ({any}); no mixer bus was created\n", .{ would_be, err });
            return null;
        };
        bus.* = .{ .group = undefined, .index = @intCast(would_be), .driver = self };
        const init_result = ma.ma_sound_group_init(&self.engine, 0, null, &bus.group);
        if (init_result != ma.MA_SUCCESS) {
            log("allocateBus: bus {d} sound group init failed ({d}: {s})\n", .{ bus.index, init_result, maResultDescription(init_result) });
            self.allocator.destroy(bus);
            return null;
        }
        self.registry_mutex.lockUncancelable(io);
        if (self.buses.items.len >= max_mixer_buses) {
            self.registry_mutex.unlock(io);
            log("allocateBus: bus cap ({d}) reached while allocating; no mixer bus was created\n", .{max_mixer_buses});
            ma.ma_sound_group_uninit(&bus.group);
            self.allocator.destroy(bus);
            return null;
        }
        bus.index = @intCast(self.buses.items.len);
        self.buses.append(self.allocator, bus) catch |err| {
            log("allocateBus: bus {d} could not be added to the driver's bus list ({any}); no mixer bus was created\n", .{ bus.index, err });
            self.registry_mutex.unlock(io);
            ma.ma_sound_group_uninit(&bus.group);
            self.allocator.destroy(bus);
            return null;
        };
        self.registry_mutex.unlock(io);
        return bus;
    }

    pub fn busAt(self: *DigitalDriver, index: i32) ?*MixBus {
        self.registry_mutex.lockUncancelable(io);
        defer self.registry_mutex.unlock(io);
        if (index < 0 or index >= self.buses.items.len) return null;
        return self.buses.items[@intCast(index)];
    }

    fn freeBusses(self: *DigitalDriver, buses: *const std.ArrayListUnmanaged(*MixBus)) void {
        for (buses.items) |bus| {
            bus.enableLimiter(false); // detach + free any effect nodes first
            bus.installCompressor(false);
            ma.ma_sound_group_uninit(&bus.group);
            self.allocator.destroy(bus);
        }
    }

    pub fn freeAllBusses(self: *DigitalDriver) void {
        // Drain under registry_mutex (a concurrent limiter walk or busAt
        // must not touch a bus being freed), then tear down unlocked.
        self.registry_mutex.lockUncancelable(io);
        var drained = self.buses;
        self.buses = .empty;
        self.registry_mutex.unlock(io);
        self.freeBusses(&drained);
        drained.deinit(self.allocator);
        // No trailing clear on self.buses: the drain left it empty, and a
        // bus allocated during the unlocked teardown above is live in it.
    }

    /// Unconditional teardown, ignoring outstanding opens; shutdown uses it so
    /// an unclosed open does not keep the device running.
    pub fn deinit(self: *DigitalDriver) void {
        root.clearLastDigitalDriver(self);
        root.unregisterDriver(self);
        // Drain the registries under registry_mutex first: any walk holding
        // the lock finishes on live handles, and any walk starting after sees
        // empty lists. The drained handles are then torn down unlocked (their
        // deinits re-enter Sample/Filter code, never this lock).
        self.registry_mutex.lockUncancelable(io);
        var dead_samples = self.samples;
        self.samples = .empty;
        var dead_samples_3d = self.samples_3d;
        self.samples_3d = .empty;
        var dead_auto_3d = self.auto_samples_3d;
        self.auto_samples_3d = .empty;
        var dead_buses = self.buses;
        self.buses = .empty;
        self.registry_mutex.unlock(io);
        self.freeBusses(&dead_buses);
        dead_buses.deinit(self.allocator);
        self.system_state_stack.deinit(self.allocator);
        // Drain under provider_mutex: adoptPlugin appends and unpublish
        // removes under it, so an unlocked walk races a scan reallocating.
        root.provider_mutex.lockUncancelable(io);
        var dead_providers = self.providers;
        self.providers = .empty;
        root.provider_mutex.unlock(io);
        for (dead_providers.items) |p| {
            p.deinit();
        }
        dead_providers.deinit(self.allocator);
        // Free filters the game left open. driver_is_dead makes Filter.deinit
        // skip the engine graph (about to go) and this list. Drain under
        // registry_mutex (Filter.init/deinit edit membership under it).
        self.registry_mutex.lockUncancelable(io);
        var dead_filters = self.filters;
        self.filters = .empty;
        self.registry_mutex.unlock(io);
        for (dead_filters.items) |f| {
            f.driver_is_dead = true;
            f.deinit();
        }
        dead_filters.deinit(self.allocator);
        // Samples before the engine (miniaudio's order). Orphan them instead
        // of freeing: the game still holds the handles and may poll their
        // status (SMP_PLAYINGBUTRELEASED) or release them after this close,
        // as it already can with sequences. orphanAtDriverClose stops and
        // uninits each sound while the engine lives; each handle then frees
        // itself on release through its held allocator, never the driver.
        // Decision: leak-until-release. A game that never releases leaks one
        // handle plus its decoder/buffer per sample, bounded by the live-
        // handle ceilings (1024/4096) and reclaimed by the registry's
        // address-claim on any repeat release; freeing here would leave the
        // game holding freed memory, the worse failure.
        for (dead_samples.items) |s| {
            orphanAtDriverClose(s);
        }
        dead_samples.deinit(self.allocator);
        for (dead_samples_3d.items) |s| {
            orphanAtDriverClose(s);
        }
        dead_samples_3d.deinit(self.allocator);
        dead_auto_3d.deinit(self.allocator);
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
            // Block scope frees the path per entry, not once per scan.
            {
                defer alloc.free(full_path);
                // One copy of a plugin per process: neither a rescan (second
                // AIL_set_redist_directory, re-open) nor a directory startup
                // already scanned may load a second copy.
                var resolved_buf: [std.fs.max_path_bytes]u8 = undefined;
                const resolved = fs_compat.maybeResolveCaseInsensitivePath(full_path, &resolved_buf) orelse full_path;
                // driverPluginLoaded reads this driver's list under
                // provider_mutex (the lock adoptPlugin appends under), so
                // no per-file snapshot allocation is needed.
                if (root.driverPluginLoaded(self, resolved)) continue;
                const p = rib_provider.Provider.load(alloc, full_path) catch |err| {
                    log("loadAllAsi: failed to load plugin '{s}': {any}\n", .{ name, err });
                    continue;
                };
                // adoptPlugin re-checks identity under the lock guarding both
                // plugin lists (a concurrent scan may have registered it), and
                // unloads + logs on failure; name the plugin here for context.
                if (!root.adoptPlugin(p, &self.providers)) {
                    log("loadAllAsi: plugin '{s}' was not adopted; its codecs are unavailable from this driver\n", .{name});
                }
            }
        }
    }

    pub fn setMasterVolume(self: *DigitalDriver, volume: f32) void {
        log("DigitalDriver.setMasterVolume: f32={d}\n", .{volume});
        // Non-finite would silence (or blast) every voice; keep the current.
        if (!std.math.isFinite(volume)) return;
        const volume_result = ma.ma_engine_set_volume(&self.engine, volume);
        if (volume_result != ma.MA_SUCCESS) {
            log("DigitalDriver.setMasterVolume: setting master volume {d} failed ({d}: {s})\n", .{ volume, volume_result, maResultDescription(volume_result) });
        }
    }

    pub fn getMasterVolume(self: *DigitalDriver) f32 {
        return ma.ma_engine_get_volume(&self.engine);
    }

    /// MSS scales the Doppler velocity by distance_factor * doppler_factor
    /// (wavefile.cpp: `velocity *= D3D->distance_factor * D3D->doppler_factor`).
    /// miniaudio's per-sound doppler factor scales velocity the same way, so
    /// the product reproduces both knobs.
    pub fn setDistanceFactor(self: *DigitalDriver, factor: f32) void {
        self.distance_factor_bits.store(@bitCast(factor), .release);
    }

    pub fn distanceFactor(self: *const DigitalDriver) f32 {
        return @bitCast(self.distance_factor_bits.load(.acquire));
    }

    pub fn setDopplerFactor(self: *DigitalDriver, factor: f32) void {
        self.doppler_factor_bits.store(@bitCast(factor), .release);
    }

    pub fn dopplerFactor(self: *const DigitalDriver) f32 {
        return @bitCast(self.doppler_factor_bits.load(.acquire));
    }

    pub fn setRolloffFactor(self: *DigitalDriver, factor: f32) void {
        self.rolloff_factor_bits.store(@bitCast(factor), .release);
    }

    pub fn rolloffFactor(self: *const DigitalDriver) f32 {
        return @bitCast(self.rolloff_factor_bits.load(.acquire));
    }

    pub fn setV7MasterReverbDecay(self: *DigitalDriver, v: f32) void {
        self.v7_master_reverb_decay_bits.store(@bitCast(v), .release);
    }

    pub fn v7MasterReverbDecay(self: *const DigitalDriver) f32 {
        return @bitCast(self.v7_master_reverb_decay_bits.load(.acquire));
    }

    pub fn setV7MasterReverbPredelay(self: *DigitalDriver, v: f32) void {
        self.v7_master_reverb_predelay_bits.store(@bitCast(v), .release);
    }

    pub fn v7MasterReverbPredelay(self: *const DigitalDriver) f32 {
        return @bitCast(self.v7_master_reverb_predelay_bits.load(.acquire));
    }

    pub fn setV7MasterReverbDamping(self: *DigitalDriver, v: f32) void {
        self.v7_master_reverb_damping_bits.store(@bitCast(v), .release);
    }

    pub fn v7MasterReverbDamping(self: *const DigitalDriver) f32 {
        return @bitCast(self.v7_master_reverb_damping_bits.load(.acquire));
    }

    pub fn setV7MasterReverbDry(self: *DigitalDriver, v: f32) void {
        self.v7_master_reverb_dry_bits.store(@bitCast(v), .release);
    }

    pub fn v7MasterReverbDry(self: *const DigitalDriver) f32 {
        return @bitCast(self.v7_master_reverb_dry_bits.load(.acquire));
    }

    pub fn setV7MasterReverbWet(self: *DigitalDriver, v: f32) void {
        self.v7_master_reverb_wet_bits.store(@bitCast(v), .release);
    }

    pub fn v7MasterReverbWet(self: *const DigitalDriver) f32 {
        return @bitCast(self.v7_master_reverb_wet_bits.load(.acquire));
    }

    pub fn effectiveDoppler(self: *const DigitalDriver) f32 {
        // Setters keep both finite, but the product can overflow; saturate
        // here, leaving the stored factors verbatim for their getters.
        return finiteSaturated(self.distanceFactor() * self.dopplerFactor());
    }

    /// AIL_serve: advance every auto-updating 3D source by the time since the
    /// previous serve. Sources the app moves by hand (AIL_update_3D_position)
    /// are untouched, so the two never both apply.
    pub fn serve(self: *DigitalDriver) void {
        const now = clock.nowNs();
        // The first serve only takes a baseline; integrating process uptime
        // would teleport every moving source by velocity * uptime. The
        // exchange claims the baseline: concurrent first serves return here
        // having stored their own reading, and the next serve measures from
        // whichever store lands last.
        if (!self.serve_started.swap(true, .acq_rel)) {
            self.last_serve_ns.store(now, .release);
            return;
        }
        // Claim this interval once: xchg hands the previous reading to one
        // caller, so two racing serves cannot both integrate the same span.
        // i128 gap: a clock rebase can put the two readings on opposite
        // ends of i64, where the subtraction panics/wraps; the clamp reads
        // a negative gap as zero elapsed either way.
        const prev = self.last_serve_ns.swap(now, .acq_rel);
        const gap_ns: i128 = @as(i128, now) - @as(i128, prev);
        const dt: f32 = @floatCast(@as(f64, @floatFromInt(@max(@as(i128, 0), gap_ns))) / std.time.ns_per_ms);
        // No auto source (or zero elapsed time), nothing to advance: with
        // dt == 0 every step adds velocity * 0. The counter is maintained by
        // Sample3D.setAutoUpdate and its deinit; every writer goes through
        // setAutoUpdate, so the count and the flags cannot drift apart.
        // dt is finite and non-negative, so the auto step skips the finite
        // check (explicit steps via advancePosition still guard theirs).
        if (dt == 0 or self.auto_update_count.load(.acquire) == 0) return;
        // Hold registry_mutex across the walk: a concurrent release unlinks
        // and frees its handle under the same lock, so a walk that released
        // it mid-iteration dereferenced freed storage (crashed in
        // updatePositionAuto). updatePositionAuto fires no user callback and
        // takes no other lock, so holding is deadlock-free; the walk is
        // bounded by the auto-updating handle count.
        self.registry_mutex.lockUncancelable(io);
        defer self.registry_mutex.unlock(io);
        for (self.auto_samples_3d.items) |s| s.updatePositionAuto(dt);
    }

    /// Count playing samples, stopping at `cap` (`std.math.maxInt(u32)` for
    /// the exact total). Saturating callers (AIL_digital_CPU_percent divides
    /// by a nominal 32-voice budget, clamped at 100) skip the list tail, which
    /// matters for per-frame polls of drivers with hundreds of handles.
    fn countPlaying(list: anytype, cap: u32, count: *u32) void {
        for (list) |s| {
            // Cheap state first: most handles are done, stopped, or paused;
            // status() would still call ma_sound_is_playing (engine-time
            // recompute) for every live one. Only a handle that can be
            // playing pays that probe. Paused counts differently per list
            // (2D: playing; 3D: stopped), so branch on the type.
            const playing = blk: {
                if (s.is_done.load(.acquire)) break :blk false;
                if (s.is_paused.load(.acquire)) break :blk @TypeOf(s.*) == Sample;
                // Not started cannot be playing (status() applies the same
                // rule): idle handles skip even the is_initialized test and
                // the status probe on this per-frame poll. Started but
                // uninitialized can only arise mid-teardown, also not
                // playing; status() would report stopped/done there.
                if (!s.is_started.load(.acquire)) break :blk false;
                if (!s.is_initialized) break :blk false;
                break :blk s.status() == .playing;
            };
            if (playing) {
                count.* += 1;
                if (count.* >= cap) return;
            }
        }
    }

    pub fn getActiveSampleCount(self: *DigitalDriver, cap: u32) u32 {
        if (cap == 0) return 0;
        self.registry_mutex.lockUncancelable(io);
        defer self.registry_mutex.unlock(io);
        var count: u32 = 0;
        countPlaying(self.samples.items, cap, &count);
        return count;
    }

    pub fn get3DActiveSampleCount(self: *DigitalDriver, cap: u32) u32 {
        if (cap == 0) return 0;
        self.registry_mutex.lockUncancelable(io);
        defer self.registry_mutex.unlock(io);
        var count: u32 = 0;
        countPlaying(self.samples_3d.items, cap, &count);
        return count;
    }

    /// Playing count across both lists (2D then 3D, as stored), saturating at
    /// `cap` and stopping once reached, for callers scaling the sum by one
    /// budget (the CPU-percent polls). Same saturated result as the two capped
    /// counts added.
    pub fn getActiveSampleCountCombined(self: *DigitalDriver, cap: u32) u32 {
        if (cap == 0) return 0;
        self.registry_mutex.lockUncancelable(io);
        defer self.registry_mutex.unlock(io);
        var count: u32 = 0;
        countPlaying(self.samples.items, cap, &count);
        if (count >= cap) return cap;
        countPlaying(self.samples_3d.items, cap, &count);
        return count;
    }

    /// CPU-percent estimate both polls report: playing count over a nominal
    /// 32-voice budget, truncated, capped at 100. Integer math avoids float
    /// rounding and `@intFromFloat` on a non-finite pct.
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
        // SDK (m3d.cpp) normalizes the face on set; the getter returns a unit
        // vector.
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

/// Source-format facts from a WAV `fmt ` chunk, in one walk: bytes-per-frame
/// (`AIL_sample_granularity`'s basis) and, for IMA ADPCM, block size and
/// frames per block for byte-position conversion. `bpf` is null for non-WAV,
/// no readable fmt, or a zero channel or bit count; `adpcm` is null for other
/// formats or a block no larger than its per-channel headers.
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
            // Sub-byte bits (e.g. 4) floor to 0: keep bpf null, not a 0 that
            // src_bpf would store as a known frame size.
            if (channels != 0 and bits >= 8) {
                out.bpf = @as(u32, channels) * (@as(u32, bits) / 8);
            }
            if (format_tag == 0x11 and channels != 0) {
                const block_align: u32 = std.mem.readInt(u16, data[off + 12 .. off + 14][0..2], .little);
                if (block_align > 4 * @as(u32, channels)) {
                    // 4 header bytes per channel (holding the first sample),
                    // then two 4-bit samples per byte.
                    out.adpcm = .{ block_align, audio_encoding.imaSamplesPerBlock(block_align, channels) };
                }
            }
            return out;
        }
        const next = off +| csize +| (csize & 1);
        // `off` is past the chunk header, so only a wrap below it stalls
        // the walk; a zero-size chunk (`next == off`) advances by its
        // header alone and must not stop the search for `fmt `.
        if (next < off) return out;
        off = next;
    }
    return out;
}

/// The rate AIL_init_sample seeds an unloaded sample with (not 44100); the SDK
/// reports it until a file is loaded.
const init_sample_default_rate: i32 = 11025;

/// The rate getters report for Sample and Sample3D: the app-set rate, else
/// the decoder's native rate, else the AIL_init_sample seed.
fn resolvePlaybackRate(target_rate: ?i32, decoder: ?*ma.ma_decoder) i32 {
    if (target_rate) |tr| return tr;
    // outputSampleRate is a u32 file-header value that can exceed i32.
    if (decoder) |d| return std.math.cast(i32, d.outputSampleRate) orelse std.math.maxInt(i32);
    return init_sample_default_rate;
}

/// SDK default reflection delay, used by the 6.5/6.6 dry/wet reverb setters
/// when the handle has none (a delay <= 0 drops the reverb node).
const default_reverb_reflect_time: f32 = 0.05;

pub const Sample = struct {
    driver: *DigitalDriver,
    // Slot in driver.samples for O(1) unlink. Reindexed on every swapRemove;
    // only a driver torn down under the handle (which skips the unlink)
    // leaves it stale.
    list_index: usize = 0,
    sound: ma.ma_sound,
    decoder: ?*ma.ma_decoder = null,
    is_initialized: bool = false,
    is_done: std.atomic.Value(bool) = .init(false), // true when all loops exhausted (avoids false .done from ma_sound_at_end)
    // Claim token for the current play's end delivery (see claimEosDelivery):
    // false until the bridge claims it, armed false by start() per play.
    eos_claim: std.atomic.Value(bool) = .init(false),
    is_paused: std.atomic.Value(bool) = .init(false), // MSS: paused samples still report SMP_PLAYING (4); atomic: status() reads it from any thread
    // SMP_STOPPED (after an explicit AIL_stop_sample) vs SMP_DONE (the SDK's
    // initial state, or finished).
    was_stopped: std.atomic.Value(bool) = .init(false),
    // Ever started: lets the Quick API tell QSTAT_LOADED from QSTAT_DONE,
    // both SMP_DONE at the sample level.
    has_played: std.atomic.Value(bool) = .init(false),
    // Audibly started and not yet stopped/paused/ended: a repeat start is
    // the same logical operation, so it must not rewind or re-fire SOB.
    // A delayed/scheduled start counts: the voice is already committed.
    is_started: std.atomic.Value(bool) = .init(false),
    volume: f32 = 1.0,
    original_volume: i32 = 127,
    pan: f32 = 0.0, // value handed to miniaudio's balance panner
    original_pan: i32 = 64, // the 0..127 pan the app set (64 = center), for the getter
    // Exact F32-API volume/pan (0..1), as the SDK's float save_volume/
    // save_pan, so F32 getters round-trip without 0..127 quantization.
    save_vol_f: f32 = 1.0,
    save_pan_f: f32 = 0.5,
    // AIL_set_sample_51_volume_pan params, returned verbatim by its getter.
    // Defaults per wavefile.cpp (save_fb_pan/center/low).
    v51_fb_pan: f32 = 0.5,
    v51_center_level: f32 = 1.0,
    v51_sub_level: f32 = 1.0,
    // MSS low-pass cutoff, normalized 0..1 (1.0 = open), not Hz. Stored so the
    // getter works with no filter attached; applied as cutoff*Nyquist Hz.
    // Default per wavefile.cpp (S->low_pass_cutoff = 1.0F).
    low_pass_cutoff_norm: f32 = 1.0,
    pitch: f32 = 1.0,
    // App-set playback rate (Hz), exact: an f32 field lost whole Hz above
    // 2^24 (16777217 read back as 16777216; maxInt(i32) as 2^31).
    target_rate: ?i32 = null,
    loop_count: i32 = 1,
    loops_remaining: std.atomic.Value(i32) = .init(1),
    loop_start_frame: u64 = 0,
    loop_end_frame: u64 = 0, // 0 = play to end of file
    owned_buffer: ?[]u8 = null,
    // Driver's allocator, held here: after a driver close this handle is
    // orphaned (see DigitalDriver.deinit) and must free itself without
    // reading the freed driver.
    allocator: std.mem.Allocator,
    driver_is_dead: bool = false,
    // Set by a driver close that stops this handle and leaves it for the
    // game to release, as orphaned sequences already are. A handle that
    // was playing then reports `.playing_but_released`; a stopped or
    // never-started one keeps its stopped/done report. Orthogonal to
    // driver_is_dead, which marks the immediate-free path inside
    // DigitalDriver.deinit.
    driver_closed_while_playing: bool = false,
    eos_callback: std.atomic.Value(usize) = .init(0),
    eob_callback: std.atomic.Value(usize) = .init(0),
    sob_callback: std.atomic.Value(usize) = .init(0),
    pcm_format: ?SamplePcmFormat = null,
    // AILSOUNDINFO channel_mask: ~0U = default mapping (plain mono/stereo); an
    // explicit mask comes only from WAVEFORMATEXTENSIBLE or
    // AIL_set_sample_info. AIL_sample_channel_count returns it verbatim.
    channel_mask: u32 = ~@as(u32, 0),
    // Streaming ring-buffer count (AIL_set_sample_buffer_count, valid 2..8).
    // SDK AIL_init_sample calls AIL_set_sample_buffer_count(S,2).
    n_buffers: i32 = 2,
    // Ring head: the slot AIL_load_sample_buffer(MSS_BUFFER_HEAD) resolves to.
    stream_head: i32 = 0,
    // Slot last resolved by AIL_load_sample_buffer or last drained.
    last_loaded_buffer: std.atomic.Value(i32) = .init(0),
    // Atomic, as Sequence.user_data: setters run on any thread (including
    // timer callbacks) while getters read from any thread, and the README
    // threading contract promises atomic user data.
    user_data: [mss_math.user_data_slots]std.atomic.Value(u32) = @splat(.init(0)),
    // Memory context for streaming formats loaded from raw pointers (freed on
    // deinit).
    bounded_mem_ctx: ?*BoundedMemCtx = null,
    // Set by AIL_set_sample_filter.
    attached_filter: ?*filter_mod.Filter = null,
    // Built-in low-pass installed by AIL_set_sample_low_pass_cut_off /
    // AIL_set_stream_low_pass_cut_off. The exported setters must filter audio
    // themselves: no exported call attaches an AIL_open_filter filter
    // (AIL_set_sample_filter is never_export), so a stored cutoff alone
    // changed nothing an external caller could hear. Sits between the sound
    // and its downstream target (attached filter, reverb, bus, endpoint).
    low_pass_node: ?*ma.ma_lpf_node = null,
    // DSP processor callbacks [input_stage, output_stage], stored only; never
    // invoked (miniaudio owns the processing graph). Bit-stored atomics as
    // driver_processors: any game thread may set/query them.
    sample_processors: [2]std.atomic.Value(usize) = @splat(.init(0)),
    // ADPCM block size hint, stored for the getter (miniaudio decodes).
    adpcm_block_size: u32 = 0,
    // AIL_load_sample_buffer ping-pong streaming: when active, `stream_src`
    // drives `sound` instead of a decoder.
    stream_src: StreamSource = undefined,
    stream_active: bool = false,
    cached_length_frames: u64 = 0,
    // Source bytes-per-frame from the WAV header (channels * bits/8); the
    // SDK's SS_granularity uses the source format, not the decoded one (mono-8
    // -> 1). 0 = unknown (non-WAV / raw): AIL_sample_granularity falls back to
    // the decoder-output frame size.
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
    // Delay the live node was built with (miniaudio sets it only at creation);
    // a new reflect_time that differs forces a rebuild.
    reverb_delay_frames: u32 = 0,
    // MSS v7 unified-API attenuation hints (stored; queried back).
    v7_obstruction: f32 = 0.0,
    v7_occlusion: f32 = 0.0,
    v7_exclusion: f32 = 0.0,
    v7_rate_factor: f32 = 1.0,
    // v7 3D orientation (HSAMPLE). The SDK (m3d.cpp) normalizes face and up on
    // set and returns them stored; defaults face +X, up +Y (wavefile.cpp).
    s3d_face: [3]f32 = .{ 1, 0, 0 },
    s3d_up: [3]f32 = .{ 0, 1, 0 },
    // HSAMPLE.is_3D: set when a 3D position/segment is given, cleared on
    // re-init. AIL_sample_3D_position and AIL_set_sample_is_3D return it (S32).
    is_3D: i32 = 0,
    // HSAMPLE.S3D.auto_3D_atten: set by AIL_set_sample_3D_distances, returned
    // by AIL_sample_3D_distances.
    s3d_auto_atten: i32 = 0,
    // HSAMPLE.S3D.max_dist / min_dist, source of truth for the distance getter:
    // the SDK keeps them regardless of init state, while miniaudio's
    // get_*_distance needs a live ma_sound. Defaults per wavefile.cpp
    // AIL_init_sample: max 200.0, min 1.0.
    s3d_max_dist: f32 = 200.0,
    s3d_min_dist: f32 = 1.0,
    // HSAMPLE.S3D.position / velocity in MSS (left-handed +Z) space, returned
    // verbatim by the AIL_sample_3D_position/velocity getters regardless of
    // init state; the ma_sound copy has Z negated (right-handed).
    s3d_pos: [3]f32 = .{ 0, 0, 0 },
    s3d_vel: [3]f32 = .{ 0, 0, 0 },
    // HSAMPLE.S3D cone in degrees / linear gain, source of truth for
    // AIL_sample_3D_cone (the SDK stores DEGS_TO_DIAMS and returns
    // DIAMS_TO_DEGS, i.e. the original degrees; outer_volume verbatim).
    // Defaults per wavefile.cpp AIL_init_sample: 360/360/1.0.
    s3d_cone_inner_deg: f32 = 360.0,
    s3d_cone_outer_deg: f32 = 360.0,
    s3d_cone_outer_vol: f32 = 1.0,
    // HSAMPLE.S3D.falloff_function, stored and returned by
    // AIL_register_falloff_function_callback (null = engine default).
    falloff_cb: ?*anyopaque = null,
    // v9 sample attributes (synchronized control / buses / system levels).
    // Atomic bits, as in Sequence: the group walks read v9_id under
    // registry_mutex while AIL_set_sample_id writes it unlocked, and a
    // plain i32 pair is a data race however benign the value looks.
    v9_id_bits: std.atomic.Value(u32) = .init(0),
    // Null until AIL_set_sample_bus: bus 0 is a real bus, so its index
    // cannot double as "no bus" for the load-time routing restore. Stored
    // as bits plus a set flag, both atomic for the same reason.
    v9_bus_bits: std.atomic.Value(u32) = .init(0),
    v9_bus_set: std.atomic.Value(bool) = .init(false),
    v9_level_mask_bits: std.atomic.Value(u32) = .init(0xFF),
    // HSAMPLE.S3D falloff graphs (volume, exclusion, lowpass, spread), stored
    // verbatim by AIL_set_sample_3D_*_falloff; count 0 = no graph.
    falloff_count: [falloff_kind_count]u8 = @splat(0),
    falloff_graph: [falloff_kind_count][max_falloff_points]FalloffGraphPoint = undefined,
    // AIL_schedule_start_sample's mix timestamp (mixer ms) and the absolute
    // engine frame to start at (0 = next mixed buffer).
    // AIL_set_sample_playback_delay sets such a frame ahead of "now" at each
    // start.
    v9_schedule_time: u64 = 0,
    scheduled_start_frames: u64 = 0,
    v9_playback_delay: i32 = 0, // ms before playback starts (AIL_set_sample_playback_delay)
    // 5.1 levels in SDK order: f_left, f_right, b_left, b_right, center, sub.
    v51_levels: [6]f32 = @splat(1.0),
    // HSAMPLE.speaker_levels per output channel 0..max_logical_channels-1,
    // for AIL_*_sample_speaker_scale_factors.
    speaker_levels: [speaker.max_logical_channels]f32 = @splat(1.0),
    // user_channel_levels[dest_chan][src_chan] (wavefile.cpp), for
    // AIL_set_sample_channel_levels / AIL_sample_channel_levels; unset, the
    // getter synthesizes default mono/stereo routing. Width is the v7 routing
    // cap.
    user_channel_levels: [speaker.max_logical_channels][speaker.max_logical_channels]f32 = @splat(@splat(0)),
    user_channel_levels_set: bool = false,

    /// Fire EOB then EOS (AILSAMPLECB: void callback(HSAMPLE S)). EOB first so
    /// double-buffer streaming games refill before seeing end-of-sample.
    fn fireEobThenEosCallbacks(self: *Sample) void {
        fireSampleCallback(&self.eob_callback, self);
        fireSampleCallback(&self.eos_callback, self);
    }

    fn eosCallbackBridge(pUserData: ?*anyopaque, pSound: ?*ma.ma_sound) callconv(.c) void {
        _ = pSound;
        const self: *Sample = @ptrCast(@alignCast(pUserData.?));
        // All looping is handled manually here (miniaudio looping is disabled).
        // Claim this end delivery first, before any loop spend: a duplicate
        // delivery (miniaudio re-fires every step while at-end, and two
        // deliveries can interleave) finds the claim taken and returns
        // without spending a second loop, restarting a second time, or
        // re-firing EOB/EOS. The is_done load spares the claim CAS on the
        // terminal repeat; the is_done CAS below stays the single-winner
        // guard on the end callbacks against a racing end().
        if (self.is_done.load(.acquire)) return;
        if (!claimEosDelivery(self)) return;
        if (restartLoopOnEnd(self)) return;
        if (self.is_done.cmpxchgStrong(false, true, .acq_rel, .acquire) != null) return;
        self.is_started.store(false, .release);
        self.fireEobThenEosCallbacks();
    }

    pub fn init(driver: *DigitalDriver) !*Sample {
        // Ceiling pre-check under the lock: an unlocked len read races a
        // concurrent append reallocating the list.
        driver.registry_mutex.lockUncancelable(io);
        const at_cap = driver.samples.items.len >= max_digital_samples;
        const count = driver.samples.items.len;
        driver.registry_mutex.unlock(io);
        if (at_cap) {
            log("Sample.init: {d} samples are already allocated on this driver (the ceiling); no handle was created\n", .{count});
            return error.TooManySamples;
        }
        const self = try driver.allocator.create(Sample);
        errdefer driver.allocator.destroy(self);
        self.* = .{
            .driver = driver,
            .allocator = driver.allocator,
            .sound = undefined,
            .decoder = null,
            .owned_buffer = null,
        };
        // A fresh handle starts at DIG_DEFAULT_VOLUME (see reset), not the
        // field default 127: games size their level from it before any set.
        self.setVolume(root.digDefaultVolume());
        // Re-check the ceiling under the lock that owns the append: two
        // racing inits past the pre-check must not both take the last slot.
        // Set list_index only after append succeeds.
        driver.registry_mutex.lockUncancelable(io);
        if (driver.samples.items.len >= max_digital_samples) {
            const cap_count = driver.samples.items.len;
            driver.registry_mutex.unlock(io);
            // The errdefer above destroys the handle; freeing here too
            // would double-free it.
            log("Sample.init: {d} samples are already allocated on this driver (the ceiling); no handle was created\n", .{cap_count});
            return error.TooManySamples;
        }
        driver.samples.append(driver.allocator, self) catch |err| {
            driver.registry_mutex.unlock(io);
            return err;
        };
        self.list_index = driver.samples.items.len - 1;
        driver.registry_mutex.unlock(io);
        handle_registry.trackLiveHandle(.sample, @intFromPtr(self));
        log("Sample.init: s={*}\n", .{self});
        return self;
    }

    pub fn deinit(self: *Sample) void {
        log("Sample.deinit: s={*}\n", .{self});
        // Claim by address first, touching no field: a repeat release names
        // freed memory, and dereferencing it (`driver`, `attached_filter`)
        // would touch that memory again. See `claimHandleRelease` in
        // root.zig.
        if (!handle_registry.claimHandleRelease(.sample, @intFromPtr(self))) {
            log("Sample.deinit: this handle has already been released; the release is ignored\n", .{});
            return;
        }
        if (!self.driver_is_dead) {
            self.driver.registry_mutex.lockUncancelable(io);
            const index = self.list_index;
            removeAt(&self.driver.samples, index, struct {
                fn fixup(moved: *Sample, at: usize) void {
                    moved.list_index = at;
                }
            }.fixup);
            self.driver.registry_mutex.unlock(io);
        }
        // Detach first, or Filter.attached_samples dangles. The result is
        // ignored: the sound is uninitialised below, and detachSample logs
        // any reroute failure. An orphaned filter was freed with its driver,
        // so there is nothing to detach from.
        if (!self.driver_is_dead) {
            if (self.attached_filter) |f| {
                _ = f.detachSample(self);
            }
        }
        self.cleanupPlaybackState();
        self.allocator.destroy(self);
    }

    /// Release everything the current playback mount owns. Every load path
    /// (loadFromFile, loadFromMemory, loadFromOwnedMemory, loadFromBounded-
    /// Pointer, loadStreamBuffer) and reset() run this first, so it releases
    /// the reverb node too (else one wired node leaks per reload).
    /// removeReverb rewires the sound to the endpoint, so it must precede the
    /// sound's uninit.
    fn cleanupPlaybackState(self: *Sample) void {
        // An orphaned handle's engine is gone: its sound and effect nodes
        // were uninitialized by the driver close, so only the backing
        // allocations remain to free. Rewiring here would touch the freed
        // engine and endpoint.
        if (self.driver_is_dead) {
            cleanupLoadedSound(self);
            return;
        }
        // Drop the built-in low-pass first: removeLowPass rewires the sound
        // to its downstream target, and the reverb/filter restore below
        // assumes it owns the sound's output slot.
        self.removeLowPass();
        const had_reverb = self.reverb_node != null;
        self.removeReverb();
        // The output bus is single-slot; removeReverb put the sound on the
        // endpoint, bypassing an attached filter, so give the slot back to it.
        if (had_reverb) {
            if (self.attached_filter) |f| {
                // Re-attach only after a detach that actually rerouted.
                if (f.detachSample(self)) f.attachSample(self);
            }
        }
        cleanupLoadedSound(self);
    }

    // Like Sample3D.finishDecoderLoad: re-apply stored S3D state on a fresh
    // sound. HSAMPLE v7/v8/v9 setters push to ma only when initialized, so
    // state set before a load (enable3D, set_sample_3D_distances/cone, volume
    // falloff graph) is otherwise lost on the NO_SPATIALIZATION sound.
    fn applyS3DState(self: *Sample) void {
        const vol_n = self.falloff_count[@backingInt(FalloffKind.volume)];
        var near = self.s3d_min_dist;
        var far = self.s3d_max_dist;
        if (vol_n > 0) {
            const pts = &self.falloff_graph[@backingInt(FalloffKind.volume)];
            const gn = pts[0].x;
            const gf = pts[vol_n - 1].x;
            // An infinite endpoint passes `gf > gn` but would make the
            // attenuation range infinite.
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
        ma.ma_sound_set_cone(&self.sound, coneRadFromDeg(self.s3d_cone_inner_deg), coneRadFromDeg(self.s3d_cone_outer_deg), mss_math.clampUnit(self.s3d_cone_outer_vol));
        ma.ma_sound_set_spatialization_enabled(&self.sound, if (self.is_3D != 0) ma.MA_TRUE else ma.MA_FALSE);
    }

    /// Re-apply the single output-bus routing stored before this load: an
    /// attached filter wins over the v9 bus (set_sample_filter routes onto
    /// the filter node, set_sample_bus onto the bus group), as the two
    /// setters leave it. A fresh sound starts on the endpoint, so routing
    /// set before the load (or left across a reload) is re-driven here.
    fn applyOutputRouting(self: *Sample) void {
        // Install the built-in low-pass first so the filter/bus below route
        // through it (outputTarget) instead of replacing it.
        if (self.low_pass_cutoff_norm < 1.0) self.wireLowPass();
        if (self.attached_filter) |f| {
            f.attachSample(self);
            return;
        }
        if (self.v9Bus()) |idx| {
            if (self.driver.busAt(idx)) |bus| _ = bus.route(self);
        }
    }

    /// The sample's v9 group id.
    pub fn v9Id(self: *Sample) i32 {
        return @bitCast(self.v9_id_bits.load(.acquire));
    }
    pub fn setV9Id(self: *Sample, id: i32) void {
        self.v9_id_bits.store(@bitCast(id), .release);
    }
    /// The bus index AIL_set_sample_bus routed to, or null when never set.
    pub fn v9Bus(self: *Sample) ?i32 {
        if (!self.v9_bus_set.load(.acquire)) return null;
        return @bitCast(self.v9_bus_bits.load(.acquire));
    }
    pub fn setV9Bus(self: *Sample, bus_index: i32) void {
        self.v9_bus_bits.store(@bitCast(bus_index), .release);
        self.v9_bus_set.store(true, .release);
    }
    pub fn v9LevelMask(self: *Sample) u8 {
        return @intCast(self.v9_level_mask_bits.load(.acquire));
    }
    pub fn setV9LevelMask(self: *Sample, mask: u8) void {
        self.v9_level_mask_bits.store(mask, .release);
    }

    /// Infallible tail of every decoder-backed Sample load: adopt the decoder,
    /// cache the length, apply stored rate/volume/pan, register the EOS
    /// bridge, re-apply any loop range. Callers set owned buffer/bounded ctx
    /// first.
    fn finishDecoderLoad(self: *Sample, decoder: *ma.ma_decoder) void {
        self.decoder = decoder;
        self.is_initialized = true;
        self.is_done.store(false, .release);
        self.is_paused.store(false, .release);
        // On failure, report 0 (unknown), not the previous load's count.
        const len_result = ma.ma_sound_get_length_in_pcm_frames(&self.sound, &self.cached_length_frames);
        if (len_result != ma.MA_SUCCESS) {
            log("Sample: measuring the sample length failed ({d}: {s}); AIL_sample_length reports 0\n", .{ len_result, maResultDescription(len_result) });
            self.cached_length_frames = 0;
        }

        if (self.target_rate) |tr| {
            const native_rate = @as(f32, @floatFromInt(decoder.outputSampleRate));
            // As applyEffectivePitch: a reload keeps the v7 rate factor.
            if (native_rate > 0) self.pitch = finiteSaturated((@as(f32, @floatFromInt(tr)) / native_rate) * self.v7_rate_factor);
        } else if (self.v7_rate_factor != 1.0) {
            const native_rate = @as(f32, @floatFromInt(decoder.outputSampleRate));
            if (native_rate > 0) self.pitch = self.v7_rate_factor;
        }

        ma.ma_sound_set_volume(&self.sound, self.volume);
        ma.ma_sound_set_pan(&self.sound, self.pan);
        ma.ma_sound_set_pitch(&self.sound, self.pitch);
        // start() re-enables looping for count 0; the EOS bridge counts finite
        // loops.
        ma.ma_sound_set_looping(&self.sound, 0);
        // A failed install leaves no EOS bridge: finite loops would neither
        // repeat nor fire end callbacks, and the sound would hang playing.
        const eos_result = ma.ma_sound_set_end_callback(&self.sound, Sample.eosCallbackBridge, self);
        if (eos_result != ma.MA_SUCCESS) {
            log("Sample: installing the end-of-sample callback failed ({d}: {s}); finite looping and end callbacks are unavailable\n", .{ eos_result, maResultDescription(eos_result) });
        }
        self.applyS3DState();
        self.applyOutputRouting();
        if (self.loop_end_frame > 0) {
            const range_result = ma.ma_data_source_set_range_in_pcm_frames(decoder, 0, self.loop_end_frame);
            if (range_result != ma.MA_SUCCESS) {
                log("Sample: setting the loop range to {d} frames on load failed ({d}: {s}); the sample plays its full length\n", .{ self.loop_end_frame, range_result, maResultDescription(range_result) });
            }
        }
    }

    pub fn loadFromOwnedMemory(self: *Sample, data: []u8) !void {
        // Owns `data` on both paths: freed here on failure, so callers
        // (loadFromFile, the PCM wrap, quick/stream loads) never free it.
        errdefer self.driver.allocator.free(data);
        if (@as(u64, @intCast(data.len)) > limits.max_file_load_bytes) return error.BadSize;
        self.cleanupPlaybackState();

        const decoder = try self.driver.allocator.create(ma.ma_decoder);
        errdefer self.driver.allocator.destroy(decoder);
        var result = ma.ma_decoder_init_memory(data.ptr, data.len, null, decoder);
        if (result != ma.MA_SUCCESS) {
            log("Sample.loadFromOwnedMemory: ma_decoder_init_memory failed ({d}: {s})\n", .{ result, maResultDescription(result) });
            return error.DecoderInitFailed;
        }

        result = ma.ma_sound_init_from_data_source(&self.driver.engine, @ptrCast(decoder), ma.MA_SOUND_FLAG_NO_SPATIALIZATION, null, &self.sound);
        if (result != ma.MA_SUCCESS) {
            log("Sample.loadFromOwnedMemory: ma_sound_init_from_data_source failed ({d}: {s})\n", .{ result, maResultDescription(result) });
            _ = ma.ma_decoder_uninit(decoder);
            return error.SoundInitFailed;
        }
        self.owned_buffer = data;
        // Every load path refreshes this (loadFromBoundedPointer clears it),
        // or AIL_sample_granularity reports the previous file's bytes-per-frame.
        const src_fmt = wavSourceFormat(data);
        self.src_bpf = src_fmt.bpf orelse 0;
        self.setAdpcmBlocks(src_fmt);
        self.finishDecoderLoad(decoder);

        log("Sample.loadFromOwnedMemory success: s={*}, vol={d}, pan={d}, pitch={d}, loop={d}\n", .{ self, self.volume, self.pan, self.pitch, self.loop_count });
    }

    /// Context for ma_decoder_init's bounded read/seek callbacks, so miniaudio
    /// reads a raw pointer without a Zig slice past the real allocation.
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
        // Saturating adds: a decoder-supplied offset near i64 bounds must
        // clamp-and-reject below, not overflow (a panic in safe builds, a
        // wrapped in-range position in ReleaseFast). cursor/size fit i64 on
        // every load path (files cap at 256 MiB, the sentinel at 16 MiB).
        const satAdd = struct {
            fn f(a: i64, b: i64) i64 {
                const r = @addWithOverflow(a, b);
                if (r.@"1" == 0) return r.@"0";
                const bound: i64 = if (b > 0) std.math.maxInt(i64) else std.math.minInt(i64);
                return bound;
            }
        }.f;
        const new_pos: i64 = switch (origin) {
            ma.ma_seek_origin_start => byteOffset,
            ma.ma_seek_origin_current => satAdd(@as(i64, @intCast(ctx.cursor)), byteOffset),
            ma.ma_seek_origin_end => satAdd(@as(i64, @intCast(ctx.size)), byteOffset),
            else => return ma.MA_INVALID_ARGS,
        };
        if (new_pos < 0 or new_pos > @as(i64, @intCast(ctx.size))) return ma.MA_INVALID_ARGS;
        ctx.cursor = @intCast(new_pos);
        return ma.MA_SUCCESS;
    }

    pub fn loadFromUnownedMemoryUnknownSize(self: *Sample, data_ptr: [*]const u8) !void {
        // The sentinel bounds the callback reader and is never a length: a
        // sized extent equal to it stays sized, and a streaming format is
        // never sliced to it.
        switch (audio_detect.detectImageClass(data_ptr) orelse {
            // Unrecognized: no size bounds reads, and miniaudio's probing would
            // over-read a buffer smaller than its detection window. Refuse, as
            // MSS fails set_sample_file on unidentified data.
            log("Sample.loadFromUnownedMemoryUnknownSize: unrecognized format, refusing\n", .{});
            return error.UnsupportedAudioFormat;
        }) {
            .sized => |detected| {
                log("Sample.loadFromUnownedMemoryUnknownSize detected size: {d}\n", .{detected});
                // The header declares the extent; nothing proves the caller's
                // allocation backs it, so a lying RIFF size must not slice
                // (and hand to miniaudio) past the buffer. Decode through the
                // bounded callbacks at that extent instead, EOF at the bound.
                try self.loadFromBoundedPointer(data_ptr, detected);
            },
            // OGG/MP3/FLAC: read through bounded callbacks, not a sentinel-
            // sized slice (as Sample3D.loadFromUnownedPointer).
            .streaming => try self.loadFromBoundedPointer(data_ptr, audio_detect.streaming_sentinel_size),
        }
    }

    /// Load audio from a raw pointer via ma_decoder read/seek callbacks that
    /// bounds-check against `max_size` (EOF past it), avoiding a Zig slice of
    /// unknown length.
    pub fn loadFromBoundedPointer(self: *Sample, data_ptr: [*]const u8, max_size: usize) !void {
        self.cleanupPlaybackState();
        log("Sample.loadFromBoundedPointer mounting bounded stream (max_size={d})\n", .{max_size});

        // Lives as long as the decoder.
        const ctx = try self.driver.allocator.create(BoundedMemCtx);
        errdefer self.driver.allocator.destroy(ctx);
        ctx.* = .{ .base = data_ptr, .size = max_size, .cursor = 0 };

        const decoder = try self.driver.allocator.create(ma.ma_decoder);
        errdefer self.driver.allocator.destroy(decoder);
        var result = ma.ma_decoder_init(boundedMemRead, boundedMemSeek, @ptrCast(ctx), null, decoder);
        if (result != ma.MA_SUCCESS) {
            log("Sample.loadFromBoundedPointer: ma_decoder_init failed ({d}: {s})\n", .{ result, maResultDescription(result) });
            // ctx/decoder freed by their errdefers.
            return error.DecoderInitFailed;
        }

        result = ma.ma_sound_init_from_data_source(&self.driver.engine, @ptrCast(decoder), ma.MA_SOUND_FLAG_NO_SPATIALIZATION, null, &self.sound);
        if (result != ma.MA_SUCCESS) {
            log("Sample.loadFromBoundedPointer: ma_sound_init_from_data_source failed ({d}: {s})\n", .{ result, maResultDescription(result) });
            _ = ma.ma_decoder_uninit(decoder);
            // decoder allocation and ctx freed by their errdefers.
            return error.SoundInitFailed;
        }
        self.bounded_mem_ctx = ctx;
        // A bounded mount reads through callbacks, never a slice, but the
        // WAV source-format hint still comes from the header. `max_size` can
        // be a header-declared extent the allocation does not back, so the
        // head is parsed in place, never copied whole: wavSourceFormat reads
        // only the RIFF header and the chunk headers up to `fmt `, the bytes
        // the decoder already read. A streaming format's head is not a WAV,
        // so the hint stays clear.
        const src_fmt = wavSourceFormat(data_ptr[0..@min(max_size, soundinfo.max_file_header_size)]);
        self.src_bpf = src_fmt.bpf orelse 0;
        self.setAdpcmBlocks(src_fmt);
        self.finishDecoderLoad(decoder);

        log("Sample.loadFromBoundedPointer success: s={*}, vol={d}, pan={d}, pitch={d}, loop={d}\n", .{ self, self.volume, self.pan, self.pitch, self.loop_count });
    }

    pub fn loadFromMemory(self: *Sample, data: []const u8, copy_data: bool) !void {
        // The one bound every loader shares, checked before any copy it
        // would size: callers slice untrusted extents (Sample.load,
        // setAddress) or wrap caller PCM, so an oversize image must refuse
        // here, not only at those call sites.
        if (@as(u64, @intCast(data.len)) > limits.max_file_load_bytes) return error.BadSize;
        self.cleanupPlaybackState();
        log("Sample.loadFromMemory mounting buffer of size: {d}\n", .{data.len});

        var internal_data = data;
        var owned_copy: ?[]u8 = null;
        if (copy_data) {
            owned_copy = try self.driver.allocator.dupe(u8, data);
            internal_data = owned_copy.?;
        }
        // Free the copy on failure; assign self.owned_buffer only on success,
        // or a retry or deinit double-frees.
        errdefer if (owned_copy) |c| self.driver.allocator.free(c);

        const decoder = try self.driver.allocator.create(ma.ma_decoder);
        errdefer self.driver.allocator.destroy(decoder);
        var result = ma.ma_decoder_init_memory(internal_data.ptr, internal_data.len, null, decoder);
        if (result != ma.MA_SUCCESS) {
            log("Sample.loadFromMemory: ma_decoder_init_memory failed ({d}: {s})\n", .{ result, maResultDescription(result) });
            return error.DecoderInitFailed;
        }

        result = ma.ma_sound_init_from_data_source(&self.driver.engine, @ptrCast(decoder), ma.MA_SOUND_FLAG_NO_SPATIALIZATION, null, &self.sound);
        if (result != ma.MA_SUCCESS) {
            log("Sample.loadFromMemory: ma_sound_init_from_data_source failed ({d}: {s})\n", .{ result, maResultDescription(result) });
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
        // Read into memory so owned_buffer is set (AIL_quick_copy needs it).
        // Each failure keeps its own error rather than collapsing into
        // FileNotFound for a file that exists.
        const file = fs_compat.openFile(io, path, .{}) catch |err| switch (err) {
            error.FileNotFound => return error.FileNotFound,
            else => {
                log("Sample.loadFromFile: cannot open '{s}' ({any})\n", .{ path, err });
                return error.FileOpenFailed;
            },
        };
        defer file.close(io);
        const file_len = file.length(io) catch |err| {
            log("Sample.loadFromFile: cannot stat '{s}' ({any})\n", .{ path, err });
            return error.UnknownSize;
        };
        if (file_len == 0 or file_len > limits.max_file_load_bytes) return error.BadSize;
        const size: usize = @intCast(file_len);
        const buf = self.driver.allocator.alloc(u8, size) catch |err| {
            log("Sample.loadFromFile: cannot allocate {d} bytes for '{s}' ({any})\n", .{ size, path, err });
            return error.OutOfMemory;
        };
        errdefer self.driver.allocator.free(buf);
        // Injected length, so a modeled unfinished write reaches this path.
        const n = file.readPositionalAll(io, buf[0..fs_compat.readLength(path, size)], 0) catch |err| {
            log("Sample.loadFromFile: cannot read '{s}' ({any})\n", .{ path, err });
            return error.ReadFailed;
        };
        // Short read (file shrank or went unreadable): refuse the truncated
        // image, like readWholeFile. A grown file reads whole at the stat
        // size; the length re-check refuses it as changed under the read.
        if (n < size) {
            log("Sample.loadFromFile: '{s}' ended after {d} of {d} bytes; refusing the truncated image\n", .{ path, n, size });
            return error.ReadFailed;
        }
        const unchanged = limits.sameLengthAfterRead(file, io, file_len) catch |err| {
            log("Sample.loadFromFile: cannot re-stat '{s}' after its read ({any}); refusing the truncated image\n", .{ path, err });
            return error.ReadFailed;
        };
        if (!unchanged) {
            log("Sample.loadFromFile: '{s}' changed size during its read; refusing the truncated image\n", .{path});
            return error.ReadFailed;
        }
        // Takes ownership of buf, no copy.
        try self.loadFromOwnedMemory(buf);
    }

    pub fn load(self: *Sample, data: *anyopaque, size: i32) !void {
        const raw: [*]const u8 = @ptrCast(data);
        if (size > 0) {
            // Same bound as file loads.
            if (@as(u64, @intCast(size)) > limits.max_file_load_bytes) return error.BadSize;
            try self.loadFromMemory(raw[0..@intCast(size)], false);
        } else {
            // Size unknown: detect from header or use a bounded pointer.
            try self.loadFromUnownedMemoryUnknownSize(raw);
        }
    }

    pub fn setAddress(self: *Sample, data: *anyopaque, size: u32) !void {
        // File-load bound before slicing a pointer of unknown extent.
        if (@as(u64, size) > limits.max_file_load_bytes) return error.BadSize;
        const raw: []const u8 = @as([*]const u8, @ptrCast(data))[0..@intCast(size)];
        if (self.pcm_format) |fmt| {
            // Without an app-set rate, wrap at the seed rate
            // AIL_sample_playback_rate reports, so the two agree.
            const rate: u32 = if (self.target_rate) |r| @intCast(r) else @intCast(init_sample_default_rate);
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
    /// owns it until its EOB fires). The first call builds the streaming
    /// `ma_sound` in the `AIL_set_sample_type` format. Zero `len` submits an
    /// end-of-stream marker.
    pub fn loadStreamBuffer(self: *Sample, index: usize, data: ?*anyopaque, len: u32) !void {
        // The audio thread reads (pointer, length) back; refuse a length past
        // the file-load bound before submitting anything.
        if (@as(u64, len) > limits.max_file_load_bytes) return error.BadSize;
        if (!self.stream_active) {
            // Tear down decoder-based playback before switching modes.
            self.cleanupPlaybackState();
            const fmt = self.pcm_format orelse SamplePcmFormat{ .channels = 2, .bits = 16 };
            // Seed rate as in setAddress.
            const rate: u32 = if (self.target_rate) |r| @intCast(r) else @intCast(init_sample_default_rate);
            try self.stream_src.init(fmt.bits, fmt.channels, rate, streamEobBridge, self);
            // Ring sized to n_buffers so every slot AIL_load_sample_buffer
            // accepts is storable.
            self.stream_src.slot_count =
                @intCast(@min(@max(self.n_buffers, 2), StreamSource.max_slots));

            const res = ma.ma_sound_init_from_data_source(&self.driver.engine, @ptrCast(&self.stream_src.base), ma.MA_SOUND_FLAG_NO_SPATIALIZATION, null, &self.sound);
            if (res != ma.MA_SUCCESS) {
                // No ma_sound owns the source: tear it down so stream_active
                // is not left set. Not an errdefer: a later error (refused
                // repeat submission) comes after the ma_sound is live and
                // must not silence buffers it is draining.
                self.stream_src.deinit();
                self.stream_active = false;
                self.is_initialized = false;
                log("Sample.loadStreamBuffer: ma_sound_init_from_data_source failed ({d}: {s})\n", .{ res, maResultDescription(res) });
                return error.SoundInitFailed;
            }
            self.stream_active = true;
            self.is_initialized = true;
            self.is_done.store(false, .release);
            ma.ma_sound_set_volume(&self.sound, self.volume);
            ma.ma_sound_set_pan(&self.sound, self.pan);
            ma.ma_sound_set_pitch(&self.sound, self.pitch);
            ma.ma_sound_set_looping(&self.sound, 0);
            const eos_result = ma.ma_sound_set_end_callback(&self.sound, Sample.eosCallbackBridge, self);
            if (eos_result != ma.MA_SUCCESS) {
                log("Sample.loadStreamBuffer: installing the end-of-sample callback failed ({d}: {s}); finite looping and end callbacks are unavailable\n", .{ eos_result, maResultDescription(eos_result) });
            }
            self.applyS3DState();
            self.applyOutputRouting();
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
        if (self.is_initialized) {
            const stop_result = ma.ma_sound_stop(&self.sound);
            if (stop_result != ma.MA_SUCCESS) {
                log("Sample.reset: stopping the sound failed ({d}: {s}); cleanup continues and the voice may keep playing into the next state\n", .{ stop_result, maResultDescription(stop_result) });
            }
        }
        self.cleanupPlaybackState();
        // Seeded from DIG_DEFAULT_VOLUME, not a hard 127: a game that set
        // the preference before AIL_init_sample hears its value. setVolume
        // keeps the v6 integer law and the save_vol_f reconstruction in step.
        self.setVolume(root.digDefaultVolume());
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
        self.is_paused.store(false, .release);
        // Re-init returns the sample to the fresh SMP_DONE / never-played state.
        self.was_stopped.store(false, .release);
        self.has_played.store(false, .release);
        self.eos_callback.store(0, .release);
        self.eob_callback.store(0, .release);
        self.sob_callback.store(0, .release);
        for (&self.sample_processors) |*slot| slot.store(0, .release);
        self.pcm_format = null;
        self.channel_mask = ~@as(u32, 0);
        self.n_buffers = 2; // AIL_init_sample sets the ring count to 2 (wavefile.cpp)
        self.stream_head = 0;
        self.speaker_levels = @splat(1.0);
        self.user_channel_levels_set = false;
        self.falloff_count = @splat(0);
        // Cleared with the voice, or the delay/schedule getters report a
        // stale start on the re-initialized handle.
        self.v9_playback_delay = 0;
        self.v9_schedule_time = 0;
        self.scheduled_start_frames = 0;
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
        // user_data is kept: Miles 6.0i's AIL_init_sample leaves it, and NOLF's
        // LithTech engine stores its voice record in slot 2 once at handle
        // allocation, re-inits per sound, and reads slot 2 to return the voice
        // to its pool at sound end; cleared, every voice is lost after one use
        // and sound stops once all are spent.
        // SDK wavefile.cpp AIL_init_sample also resets level / reverb / filter
        // / occlusion state:
        //   set_sample_volume_levels(1,1); low_pass_cutoff[*]=1; dry_level=1;
        //   wet_level=0; exclusion=obstruction=occlusion=0.
        // The v9 level mask is kept (AIL_API_init_sample predates it).
        self.v51_levels = @splat(1.0); // volume_levels(1,1) -> front/back 1.0
        self.v51_fb_pan = 0.5;
        self.v51_center_level = 1.0;
        self.v51_sub_level = 1.0;
        self.low_pass_cutoff_norm = 1.0; // fully open (no filtering)
        self.reverb_dry_level = 1.0;
        self.reverb_level = 0.0; // wet
        self.reverb_room_type = 0.0;
        // The delay node is gone, so clear its reflect time (else
        // AIL_sample_reverb reports the old value and setReverbLevels reuses
        // it over default_reverb_reflect_time) and its built frame count.
        self.reverb_reflect_time = 0.0;
        self.reverb_delay_frames = 0;
        self.v7_obstruction = 0.0;
        self.v7_occlusion = 0.0;
        self.v7_exclusion = 0.0;
        // Cleared with target_rate, or setPlaybackRate composes against a
        // factor the handle no longer reports.
        self.v7_rate_factor = 1.0;
        // src_bpf describes the loaded data, which AIL_init_sample does not
        // reload, so it stays until the next load.
        // SDK sets adpcm.blocksize = 256 on init; our 0 means "granularity from
        // bytes-per-frame" (right for a fresh/PCM sample) and stops a reused
        // ADPCM handle reporting a stale block size via AIL_sample_granularity.
        self.adpcm_block_size = 0;
    }

    /// Store an S3D falloff graph (AIL_set_sample_3D_*_falloff), as the SDK:
    /// pointcount above MILES_MAX_FALLOFF_GRAPH_POINTS is ignored, 0 clears,
    /// otherwise points are copied verbatim.
    pub fn setFalloff(self: *Sample, kind: FalloffKind, graph: ?[*]const FalloffGraphPoint, pointcount: i32) void {
        if (pointcount < 0 or pointcount > max_falloff_points) return;
        const idx = @backingInt(kind);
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

    /// Set the HSAMPLE 3D orientation: normalize and store face and up like
    /// the SDK, and push the z-negated face to miniaudio for cone attenuation.
    /// Up has no miniaudio analogue; it is kept for the getter.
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
        // A repeat start of a voice already playing (audibly or awaiting its
        // scheduled point) is the same logical operation: rewinding and
        // re-firing SOB would restart the sound a second time. A pending
        // schedule is not yet audible, so ma_sound_is_playing alone would
        // miss it; is_started covers it. Re-scheduling clears is_started
        // first (see AIL_schedule_start_sample), so an explicit new start
        // time still restarts. The claim is one CAS, not load-then-store:
        // two concurrent starts both reading false would rewind, re-seed
        // the loop budget and re-fire SOB, so the loser must fall out here.
        if (self.is_started.cmpxchgStrong(false, true, .acq_rel, .acquire) != null) return;
        self.loops_remaining.store(self.loop_count, .release);
        self.is_done.store(false, .release);
        // Arm this play's end delivery: a duplicate bridge fire of the same
        // end finds the claim taken and spends nothing (claimEosDelivery).
        self.eos_claim.store(false, .release);
        self.is_paused.store(false, .release);
        self.was_stopped.store(false, .release);
        self.has_played.store(true, .release);
        self.scheduled_start_frames = 0;
        // Clear the reported schedule with the voice's, or
        // AIL_sample_schedule_time reports a stale start.
        // AIL_schedule_start_sample sets it again right after.
        self.v9_schedule_time = 0;
        if (self.is_initialized) {
            applyLoopCount(&self.sound, self.loop_count);
            // Immediate unless AIL_schedule_start_sample re-schedules after
            // this; miniaudio otherwise keeps a previous start time.
            ma.ma_sound_reset_start_time(&self.sound);
            // AIL_set_sample_playback_delay: wait until engine now + delay.
            // A sample attribute, honoured on every start (games stagger sounds
            // by a few hundred ms); AIL_schedule_start_sample, called after
            // this, overrides with its absolute point.
            if (self.v9_playback_delay > 0) {
                self.scheduled_start_frames = mixDelayToFrames(
                    engineTimeFrames(self.driver),
                    self.v9_playback_delay,
                    self.driver.engine_sample_rate,
                );
                ma.ma_sound_set_start_time_in_pcm_frames(&self.sound, self.scheduled_start_frames);
            }
            // SDK wavefile.cpp AIL_API_start_sample rewinds (buf[tail].pos = 0);
            // resuming in place is AIL_resume_sample (Sample.resumePlayback).
            const seek_result = ma.ma_sound_seek_to_pcm_frame(&self.sound, 0);
            if (seek_result != ma.MA_SUCCESS) {
                log("Sample.start: rewinding to frame 0 failed ({d}: {s}); the sample starts from its current position\n", .{ seek_result, maResultDescription(seek_result) });
            }
            const res = ma.ma_sound_start(&self.sound);
            if (res != ma.MA_SUCCESS) {
                log("Sample.start: ma_sound_start failed ({d}: {s}); the sample stays silent\n", .{ res, maResultDescription(res) });
                self.is_done.store(true, .release);
                self.has_played.store(false, .release);
                self.is_started.store(false, .release);
                return;
            }
        }
        fireSampleCallback(&self.sob_callback, self);
    }

    /// AIL_schedule_start_sample: start at an absolute engine-clock point in
    /// mixer milliseconds.
    pub fn setScheduledStartMs(self: *Sample, mix_ms: u64) void {
        self.scheduled_start_frames = mixTimeMsToFrames(mix_ms, self.driver.engine_sample_rate);
        if (self.is_initialized) ma.ma_sound_set_start_time_in_pcm_frames(&self.sound, self.scheduled_start_frames);
    }

    pub fn stop(self: *Sample) void {
        log("Sample.stop: s={*}\n", .{self});
        // SDK wavefile.cpp AIL_API_stop_sample: only an SMP_PLAYING sample
        // becomes SMP_STOPPED; any other keeps its status.
        if (self.status() != .playing) return;
        if (self.is_initialized) {
            // Stops in place, no rewind, so AIL_resume_sample continues
            // (AIL_start_sample rewinds). On failure the voice still plays, so
            // do not report SMP_STOPPED (as pause()).
            const stop_result = ma.ma_sound_stop(&self.sound);
            if (stop_result != ma.MA_SUCCESS) {
                log("Sample.stop: ma_sound_stop failed ({d}: {s}); the sample keeps playing and stays SMP_PLAYING\n", .{ stop_result, maResultDescription(stop_result) });
                return;
            }
        }
        self.is_done.store(false, .release);
        self.is_paused.store(false, .release);
        self.was_stopped.store(true, .release);
        self.is_started.store(false, .release);
    }

    pub fn end(self: *Sample) void {
        // SDK wavefile.cpp AIL_API_end_sample: stop, mark SMP_DONE, and fire
        // EOB then EOS once unless already done. No rewind (AIL_start_sample
        // rewinds). The status load spares the stop on a repeat; the CAS is
        // the single-winner claim: two concurrent ends (or the EOS bridge
        // racing this call) cannot both pass it and re-fire. A fresh sample
        // reports DONE with is_done false, so the CAS must follow the load,
        // not replace it. A stopped sample is likewise already terminal for
        // this play: end fires only on the live->DONE transition, so a
        // retried end after stop stays a no-op.
        if (self.status() != .playing) return;
        if (self.is_initialized) {
            // A failed stop leaves the voice audible: not DONE, no EOS.
            const stop_result = ma.ma_sound_stop(&self.sound);
            if (stop_result != ma.MA_SUCCESS) {
                log("Sample.end: ma_sound_stop failed ({d}: {s}); the sample is not marked done and keeps playing\n", .{ stop_result, maResultDescription(stop_result) });
                return;
            }
        }
        if (self.is_done.cmpxchgStrong(false, true, .acq_rel, .acquire) != null) return;
        self.is_started.store(false, .release);
        self.fireEobThenEosCallbacks();
    }

    pub fn pause(self: *Sample) void {
        log("Sample.pause: s={*}\n", .{self});
        if (self.is_initialized and !self.is_paused.load(.acquire) and ma.ma_sound_is_playing(&self.sound) != 0) {
            // Record the pause only if the stop succeeded.
            const stop_result = ma.ma_sound_stop(&self.sound);
            if (stop_result != ma.MA_SUCCESS) {
                log("Sample.pause: ma_sound_stop failed ({d}: {s}); the sample keeps playing\n", .{ stop_result, maResultDescription(stop_result) });
                return;
            }
            self.is_paused.store(true, .release);
            self.is_started.store(false, .release);
        }
    }

    pub fn resumePlayback(self: *Sample) void {
        log("Sample.resume: s={*}\n", .{self});
        // A resume of a voice already started is a repeat of the same
        // operation: re-starting would clear is_done over a live play and
        // risk a second ma_sound_start on a running sound. is_started
        // covers a scheduled-but-not-yet-audible start, which status()
        // would miss. Paused, stopped and fresh/done voices have it clear
        // and still start here (legacy resume starts a newly loaded sample).
        // The claim is one CAS, as in start(): two concurrent resumes both
        // reading is_started false (paused, stopped, fresh or done voice)
        // would each call ma_sound_start; the loser falls out here. The
        // claim covers the paused case too: pause() clears is_started, so
        // the CAS succeeds for the one resume that then clears is_paused.
        // A failed start and the uninitialized path release the claim with
        // the flags unchanged, so a retry can still start.
        if (self.is_started.cmpxchgStrong(false, true, .acq_rel, .acquire) != null) return;
        if (!self.is_initialized) {
            self.is_started.store(false, .release);
            return;
        }
        // Legacy MSS AIL_resume_sample also starts a newly loaded sample,
        // without resetting loop state. A failed start keeps the flags.
        const start_result = ma.ma_sound_start(&self.sound);
        if (start_result != ma.MA_SUCCESS) {
            log("Sample.resumePlayback: ma_sound_start failed ({d}: {s}); the sample state is unchanged\n", .{ start_result, maResultDescription(start_result) });
            self.is_started.store(false, .release);
            return;
        }
        self.is_paused.store(false, .release);
        // Resuming a finished sample restarts it: clear SMP_DONE (from
        // AIL_end_sample or reaching the end).
        self.is_done.store(false, .release);
    }

    pub fn status(self: *Sample) SampleStatus {
        // Released while playing (driver closed under it): the MSS code for
        // a live handle whose backing device is gone. Checked first because
        // the close cleared the playing flags the branches below read.
        if (self.driver_closed_while_playing) return .playing_but_released;
        if (self.is_done.load(.acquire)) return .done;
        if (self.is_paused.load(.acquire)) return .playing; // MSS: paused samples report SMP_PLAYING
        // Not started (never played, stopped, or a failed start) cannot be
        // playing: every path that starts the sound sets is_started first
        // (start, resumePlayback, the reverb stop/start bracket keeps the
        // caller's flag, loop restart runs only from a playing end), and
        // stop/end/pause clear it only after the sound is stopped or done
        // is set. Skipping the probe for idle handles saves its engine-clock
        // read on every per-frame status poll; the result is the same
        // was_stopped branch the probe's false fell through to.
        if (!self.is_started.load(.acquire)) return if (self.was_stopped.load(.acquire)) .stopped else .done;
        if (self.is_initialized and ma.ma_sound_is_playing(&self.sound) != 0) return .playing;
        // Never played or finished -> SMP_DONE (the SDK's initial state);
        // only after AIL_stop_sample -> SMP_STOPPED. No ma_sound_at_end probe:
        // it could only yield .done too.
        return if (self.was_stopped.load(.acquire)) .stopped else .done;
    }

    pub fn setVolume(self: *Sample, volume: i32) void {
        // Clamped: AIL_sample_volume / AIL_stream_volume report 0..127.
        self.original_volume = std.math.clamp(volume, 0, 127);
        self.save_vol_f = @as(f32, @floatFromInt(self.original_volume)) / 127.0;
        if (mss_version < 65) {
            // Miles 6: (sample * master) >> 7 over 128, in integers (see
            // mss_math.v6Scale128). The engine volume carries master / 128, so the
            // sample gain is the level over that.
            const m = mss_math.v6Scale128(self.driver.v6_master_volume.load(.acquire));
            const level = (mss_math.v6Scale128(self.original_volume) * m) >> 7;
            self.volume = if (m > 0) @as(f32, @floatFromInt(level)) / @as(f32, @floatFromInt(m)) else 0.0;
        } else {
            self.volume = mss_math.mssVolumeToGain(volume);
        }
        log("Sample.setVolume: s={*}, i32={d}, gain={d}\n", .{ self, volume, self.volume });
        if (self.is_initialized) ma.ma_sound_set_volume(&self.sound, self.volume);
    }

    // The 0..127 setPan uses a linear balance ((pan-64)/64); the v7 float
    // AIL_set_sample_volume_pan uses MSS's 0.3-power law (verified against
    // wavefile.cpp; left/right_volume = gain*pow(ratio,0.3) in the mixer). The
    // integer path may use that curve too, but pre-v7 source is not in the SDK
    // dump. Left linear; do not "fix" without old-MSS source.
    pub fn setPan(self: *Sample, pan: i32) void {
        self.original_pan = std.math.clamp(pan, 0, 127);
        self.save_pan_f = @as(f32, @floatFromInt(self.original_pan)) / 127.0;
        if (mss_version < 65) {
            // Miles 6.0i, measured: far-side gain is its distance from that
            // edge over 64.5 (right = pan * 2 / 129 left of centre, left =
            // (127 - pan) * 2 / 129 right of it); 64 is full on both. As a
            // balance (miniaudio keeps the near side full).
            const p: f32 = @floatFromInt(self.original_pan);
            self.pan = if (self.original_pan < 64) p * 2.0 / 129.0 - 1.0 else if (self.original_pan > 64) 1.0 - (127.0 - p) * 2.0 / 129.0 else 0.0;
        } else {
            self.pan = std.math.clamp((@as(f32, @floatFromInt(pan)) - 64.0) / 64.0, -1.0, 1.0);
        }
        log("Sample.setPan: s={*}, i32={d}, f32={d}\n", .{ self, pan, self.pan });
        if (self.is_initialized) ma.ma_sound_set_pan(&self.sound, self.pan);
    }

    // AIL_set_sample_volume_pan / AIL_set_stream_volume_pan: F32 volume and
    // pan in 0.0..1.0 (0.5 = centre), unlike the S32 0..127 setters.
    pub fn setVolumePanF(self: *Sample, volume: f32, pan: f32) void {
        self.setVolumePanFTerms(volume, pan, null);
    }

    /// setVolumePanF with the caller-supplied MSS volume/pan-law terms
    /// (gain, lr_left, lr_right) for the already-clamped inputs, reused
    /// verbatim when the caller computed the same terms for its own bookkeeping
    /// (the 5.1 setter): one `pow` set per call, bit-identical output.
    pub fn setVolumePanFTerms(self: *Sample, volume: f32, pan: f32, terms: ?struct { gain: f32, lr_left: f32, lr_right: f32 }) void {
        // NaN -> silence, centre; clamp() would map NaN to the upper bound
        // (@min/@max skip NaN), i.e. full volume.
        const v = mss_math.clampUnitOr(volume, 0.0);
        const p = mss_math.clampUnitOr(pan, 0.5);
        self.original_volume = saturate.unitToMidi127(v);
        self.original_pan = saturate.unitToMidi127(p);
        // SDK AIL_API_set_sample_volume_pan stores save_volume =
        // pow(volume,10/6) and save_pan = pan verbatim (no clamp); the getter
        // returns pow(save_volume,6/10) == volume (volume>=0) and save_pan.
        // Store raw inputs so the F32 getter round-trips; only the gain/i32
        // math uses clamped v/p. Non-finite inputs store the clamped
        // fallback, so the getter matches what the engine plays.
        self.save_vol_f = if (std.math.isFinite(volume)) volume else v;
        self.save_pan_f = if (std.math.isFinite(pan)) pan else p;
        // Exact MSS law (AIL_API_set_sample_volume_pan, wavefile.cpp):
        //   gain  = volume^(10/6)            (0.5 -> -10 dB)
        //   left  = gain * (1-pan)^0.3       right = gain * pan^0.3
        //   (pan==0.5 center uses 0.5^0.3 = 0.812252196)
        const gain: f32 = if (terms) |t| t.gain else mss_math.volumePow(v);
        // Gain-independent pan ratios: pan survives zero volume, as MSS keeps
        // save_pan apart from the gains.
        const lr_left: f32 = if (terms) |t| t.lr_left else if (p == 0.5) mss_math.pan_center_factor else mss_math.panPow03(1.0 - p);
        const lr_right: f32 = if (terms) |t| t.lr_right else if (p == 0.5) mss_math.pan_center_factor else mss_math.panPow03(p);
        // SDK (wavefile.cpp): 4+ channel output scales front L/R by an extra
        // centre-pan front/back factor; stereo does not.
        const fb: f32 = if (self.driver.engine_channels >= 4) mss_math.pan_center_factor else 1.0;
        // gain*lr_left / gain*lr_right via miniaudio's balance panner
        // (out_left = vol*(pan<=0?1:1-pan), out_right = vol*(pan>=0?1:1+pan)).
        const vol = gain * @max(lr_left, lr_right) * fb;
        var pan_bal: f32 = 0.0;
        if (lr_left >= lr_right) {
            if (lr_left > 0.0) pan_bal = (lr_right / lr_left) - 1.0; // in [-1, 0]
        } else {
            if (lr_right > 0.0) pan_bal = 1.0 - (lr_left / lr_right); // in [0, 1]
        }
        // AIL_API_set_sample_volume_pan's channel bookkeeping (wavefile.cpp),
        // for consistent volume_pan/levels getters:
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
        if (left > mss_math.mss_epsilon) {
            // A negative level's ratio is negative, and pow(negative, 10/3)
            // is NaN, which would leave save_volume 0 while the engine plays
            // the peak (left). Clamp a finite negative ratio at 0 (pan to
            // the other channel); a NaN ratio (non-finite levels) still
            // falls through to the neutral defaults below.
            const raw_rl = right / left;
            const rl = if (std.math.isFinite(raw_rl)) @max(raw_rl, 0.0) else raw_rl;
            const ratio = mss_math.panRatioPow10_3(rl);
            if (std.math.isInf(ratio) and rl > 0) {
                // right/left^10/3 overflowed: the exact limit of
                // ratio/(ratio+1) is 1 and pow(pan,-0.3) -> 1, so pin both.
                save_pan = 1.0;
                save_volume = right;
            } else if (!std.math.isNan(ratio)) {
                save_pan = ratio / (ratio + 1);
                save_volume = if (save_pan < mss_math.mss_epsilon) left else right * mss_math.invPanPow03(save_pan);
            }
            // NaN ratio (non-finite input levels): keep the neutral defaults.
        } else if (right > mss_math.mss_epsilon) {
            save_pan = 1.0;
            save_volume = right;
        }
        const center_level: f32 = if (std.math.isFinite(save_volume)) save_volume else blk: {
            const p = @max(left, right);
            break :blk mss_math.clampUnitOr(p, 0.0);
        };
        self.v51_levels = .{ left, right, left, right, center_level, center_level };
        self.v51_fb_pan = 0.5;
        // NaN -> silence, centre, as in setVolumePanF.
        const peak = @max(left, right);
        const vol = mss_math.clampUnitOr(peak, 0.0);
        self.setVolume(saturate.unitToMidi127(vol)); // rounded: 0.5 -> 64, not truncated 63
        const sum = left + right;
        if (sum > mss_math.mss_epsilon) {
            // Two infinite levels give a NaN ratio, which clamp() would make
            // hard right; use centre, as setVolumePanF.
            const balance = right / sum;
            self.setPan(saturate.unitToMidi127(mss_math.clampUnitOr(balance, 0.5)));
        }
        // setVolume/setPan clobbered save_*; restore the exact reconstruction.
        // A non-finite save_volume (Inf level) falls back to the clamped peak
        // the engine plays, as setVolumePanF.
        self.save_pan_f = mss_math.clampUnitOr(save_pan, 0.5);
        self.save_vol_f = if (std.math.isFinite(save_volume)) mss_math.invVolumePow06(@max(save_volume, 0.0)) else vol;
        // 0..127 getters read original_*, float getters save_*; keep them in
        // step, as the 5.1 twin does. save_* are unit-clamped, so no NaN.
        self.original_pan = saturate.unitToMidi127(self.save_pan_f);
        self.original_volume = saturate.unitToMidi127(mss_math.clampUnitOr(self.save_vol_f, 0.0));
    }

    /// The 6.5/6.6 dry/wet reverb pair (AIL_set_sample_reverb_levels and its
    /// stream form). The SDK stores both verbatim and independently (need not
    /// sum to 1) and the getter returns them. The engine gets the wet clamped
    /// to 0..1; the stored wet stays verbatim.
    pub fn setReverbLevels(self: *Sample, dry_level: f32, wet_level: f32) void {
        self.reverb_dry_level = dry_level;
        // NaN wet drives 0, not clamp()'s upper bound (full wet).
        self.setReverb(self.reverb_room_type, mss_math.clampUnitOr(wet_level, 0.0), if (self.reverb_reflect_time > 0) self.reverb_reflect_time else default_reverb_reflect_time);
        self.reverb_level = wet_level; // verbatim for the getter (engine used the clamped value)
    }

    /// Set reverb parameters: creates or updates a ma_delay_node between the
    /// sound and the engine endpoint.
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
        // Clamp the delay to <=1s so huge/Inf inputs cannot overflow
        // @intFromFloat or exceed the delay node.
        const max_delay: u64 = @as(u64, sample_rate);
        // f64 product with rounding: in f32 the product loses whole frames
        // above 2^24 (a 1 s delay at 192 kHz is 192000, spacing 0.015625:
        // truncating there drops up to a frame), and truncation always
        // shortens the delay. satU64 keeps huge/Inf inputs clamped below.
        const delay_seconds: f64 = @as(f64, reflect_time) * @as(f64, @floatFromInt(sample_rate));
        const delay_frames: u32 = @intCast(@max(@as(u64, 1), @min(satU64(@round(delay_seconds)), max_delay)));
        // Higher room_type = longer decay. Clamped below too (negative decay
        // inverts the feedback phase). NaN -> 0, not std.math.clamp's hi
        // (0.95, the longest tail); +Inf -> 0.95, -Inf -> 0.
        const decay: f32 = if (std.math.isNan(room_type)) 0.0 else std.math.clamp(room_type * 0.15, 0.0, 0.95);

        // miniaudio's delay node has no runtime delay setter: update the live
        // node in place only when the delay is unchanged, else rebuild it
        // (removeReverb keeps the voice playing across the rewire).
        // The stored level is unclamped for the getter; the node gets it
        // clamped to 0..1 so wet never exceeds dry. NaN wet -> 0, not 1.
        const wet: f32 = mss_math.clampUnitOr(level, 0.0);
        const dry: f32 = mss_math.clampUnitOr(self.reverb_dry_level, 1.0);
        const rebuild_delay = self.reverb_node != null and self.reverb_delay_frames != delay_frames;
        if (rebuild_delay) {
            self.removeReverb();
            // removeReverb keeps the node when its reattach fails; a second
            // node would orphan it, so update the survivor in place and keep
            // its delay.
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
            // Dry from the stored dry level (AIL_set_sample_reverb_levels; SDK
            // default 1.0), not a wet-derived value.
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
                log("Sample.setReverb: delay node init failed: {d} ({s})\n", .{ result, maResultDescription(result) });
                self.driver.allocator.destroy(node);
                return;
            }
            // Wire source -> delay_node -> endpoint, where source is the
            // low-pass node when one is installed (reverb then sits after it
            // instead of replacing it on the sound's single output slot).
            // Either attach failing would silence the sound or the node; then
            // put the source back on the endpoint and drop the node, so the
            // sample plays dry.
            const endpoint = ma.ma_engine_get_endpoint(&self.driver.engine);
            const source = self.outputSource();
            const attach_node = ma.ma_node_attach_output_bus(@ptrCast(node), 0, endpoint, 0);
            const attach_sound = if (attach_node == ma.MA_SUCCESS)
                ma.ma_node_attach_output_bus(source, 0, @ptrCast(node), 0)
            else
                attach_node;
            if (attach_sound != ma.MA_SUCCESS) {
                log("Sample.setReverb: wiring the delay node failed: {d} ({s}); the sample stays dry\n", .{ attach_sound, maResultDescription(attach_sound) });
                if (self.is_initialized) {
                    const reroute = ma.ma_node_attach_output_bus(source, 0, endpoint, 0);
                    if (reroute != ma.MA_SUCCESS) {
                        log("Sample.setReverb: rerouting sample {*} to the endpoint also failed ({d}: {s}); it stays wired to the delay node being freed\n", .{ self, reroute, maResultDescription(reroute) });
                    }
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

    /// Remove reverb from this sample, re-routing its source (the low-pass
    /// node when installed, else the sound) directly to the endpoint.
    fn removeReverb(self: *Sample) void {
        if (self.reverb_node) |node| {
            // Stop first so the audio thread does not walk a node being freed.
            // A failed stop leaves the sound playing into the node, so the
            // removal is refused and the node stays installed.
            const was_playing = self.is_initialized and (ma.ma_sound_is_playing(&self.sound) != 0);
            if (was_playing) {
                const stop_result = ma.ma_sound_stop(&self.sound);
                if (stop_result != ma.MA_SUCCESS) {
                    log("Sample.removeReverb: stopping playback failed ({d}: {s}); the reverb stays installed so the sound is not freed under a playing voice\n", .{ stop_result, maResultDescription(stop_result) });
                    return;
                }
            }
            if (self.is_initialized) {
                // Only a successful reattach lets the node be freed. On
                // failure keep the effect (and resume playback); a later
                // removal retries. The source is the low-pass node when one
                // is installed, so removing reverb keeps the cutoff. The
                // target excludes the reverb node itself (outputTarget would
                // return it while it is still installed).
                const saved_reverb = self.reverb_node;
                self.reverb_node = null;
                const target = self.outputTarget();
                self.reverb_node = saved_reverb;
                const reattach = ma.ma_node_attach_output_bus(
                    self.outputSource(),
                    0,
                    target,
                    0,
                );
                if (reattach != ma.MA_SUCCESS) {
                    log("Sample.removeReverb: reattaching the sound to the endpoint failed ({d}: {s}); the reverb stays installed so the sound is not left wired to a freed node\n", .{ reattach, maResultDescription(reattach) });
                    if (was_playing) {
                        const start_result = ma.ma_sound_start(&self.sound);
                        if (start_result != ma.MA_SUCCESS) {
                            log("Sample.removeReverb: restarting playback after the failed reattach also failed ({d}: {s}); the sample stays stopped with the reverb installed\n", .{ start_result, maResultDescription(start_result) });
                        }
                    }
                    return;
                }
            }
            _ = ma.ma_node_detach_output_bus(@ptrCast(node), 0);
            ma.ma_delay_node_uninit(node, null);
            self.allocator.destroy(node);
            self.reverb_node = null;
            if (was_playing) {
                const start_result = ma.ma_sound_start(&self.sound);
                if (start_result != ma.MA_SUCCESS) {
                    log("Sample.removeReverb: restarting playback after removal failed ({d}: {s}); the sample stays stopped\n", .{ start_result, maResultDescription(start_result) });
                }
            }
        }
    }

    pub fn getReverb(self: *const Sample) struct { room_type: f32, level: f32, reflect_time: f32 } {
        return .{
            .room_type = self.reverb_room_type,
            .level = self.reverb_level,
            .reflect_time = self.reverb_reflect_time,
        };
    }

    /// Effective pitch = (playback_rate / native) * playback_rate_factor, as
    /// MSS's original_playback_rate * playback_rate_factor; the two compose.
    pub fn applyEffectivePitch(self: *Sample) void {
        if (!self.is_initialized or self.decoder == null) return;
        const native: f32 = if (self.decoder) |d| @floatFromInt(d.outputSampleRate) else @floatFromInt(self.driver.engine_sample_rate);
        const base: f32 = if (self.target_rate) |tr| @floatFromInt(tr) else native;
        // The product can overflow (2x rate, 3e38 factor): saturate the pitch;
        // the stored factor stays verbatim.
        self.pitch = finiteSaturated(if (native > 0) (base / native) * self.v7_rate_factor else self.v7_rate_factor);
        ma.ma_sound_set_pitch(&self.sound, self.pitch);
    }

    /// See resolvePlaybackRate.
    pub fn playbackRate(self: *Sample) i32 {
        return resolvePlaybackRate(self.target_rate, self.decoder);
    }

    pub fn setPlaybackRate(self: *Sample, rate: i32) void {
        // SDK (AIL_API_set_sample_playback_rate) ignores a rate <= 0.
        if (rate <= 0) return;
        self.target_rate = rate;
        self.applyEffectivePitch();
    }

    /// Set the low-pass cutoff, MSS-normalized 0..1 (1.0 = open). Stored for
    /// the getter; an attached filter and the built-in per-sample node both
    /// get cutoff*Nyquist Hz, so the exported setter filters audio whether
    /// or not an (unexported) filter is attached.
    pub fn setLowPassNormalized(self: *Sample, norm: f32) void {
        // MSS (update_low_pass_coef): cutoff < 0 or >= 0.999 is open (stored
        // as 1.0); else kept as-is.
        const eff: f32 = if (!(norm >= 0.0) or norm >= 0.999) 1.0 else norm;
        self.low_pass_cutoff_norm = eff;
        const rate = self.driver.engine_sample_rate;
        const nyquist = @as(f64, @floatFromInt(rate)) / 2.0;
        if (self.attached_filter) |f| f.setCutoff(@as(f64, eff) * nyquist);
        if (eff >= 1.0) {
            self.removeLowPass();
            return;
        }
        if (!self.is_initialized) return;
        const cutoff_hz: f64 = @max(20.0, @min(@as(f64, eff) * nyquist, nyquist));
        if (self.low_pass_node) |node| {
            const config = ma.ma_lpf_config_init(ma.ma_format_f32, self.driver.engine_channels, @intCast(@max(rate, 1)), cutoff_hz, 2);
            const result = ma.ma_lpf_node_reinit(&config, node);
            if (result != ma.MA_SUCCESS) {
                log("Sample.setLowPassNormalized: the LPF node rejected {d} Hz ({d}: {s}); the cutoff stays at its previous frequency\n", .{ cutoff_hz, result, maResultDescription(result) });
            }
            return;
        }
        self.wireLowPassWithCutoff(cutoff_hz);
    }

    /// Downstream node the sound (or its low-pass node) must feed: attached
    /// filter first, then reverb, then the v9 bus, else the endpoint. The
    /// sound's output slot is single, so the built-in low-pass composes as
    /// sound -> low-pass -> this target instead of fighting filter/reverb/bus
    /// for the slot.
    pub fn outputTarget(self: *Sample) ?*ma.ma_node {
        if (self.attached_filter) |f| return @ptrCast(&f.lpf_node.baseNode);
        if (self.reverb_node) |node| return @ptrCast(&node.baseNode);
        if (self.v9Bus()) |idx| {
            if (self.driver.busAt(idx)) |bus| return @ptrCast(&bus.group.engineNode.baseNode);
        }
        return ma.ma_engine_get_endpoint(&self.driver.engine);
    }

    /// Node that currently owns the sound's output slot: the low-pass node
    /// when installed, else the sound itself.
    pub fn outputSource(self: *Sample) *ma.ma_node {
        if (self.low_pass_node) |node| return @ptrCast(&node.baseNode);
        return @ptrCast(&self.sound.engineNode);
    }

    /// Install the built-in low-pass for the stored cutoff, rewiring the
    /// sound through it to the current downstream target. No-op when the
    /// sound is not loaded (applyOutputRouting installs on load) or a node
    /// already exists.
    fn wireLowPass(self: *Sample) void {
        if (self.low_pass_node != null or !self.is_initialized) return;
        const rate = self.driver.engine_sample_rate;
        const nyquist = @as(f64, @floatFromInt(@max(rate, 1))) / 2.0;
        const cutoff_hz: f64 = @max(20.0, @min(@as(f64, self.low_pass_cutoff_norm) * nyquist, nyquist));
        self.wireLowPassWithCutoff(cutoff_hz);
    }

    fn wireLowPassWithCutoff(self: *Sample, cutoff_hz: f64) void {
        const node = self.driver.allocator.create(ma.ma_lpf_node) catch |err| {
            log("Sample.setLowPassNormalized: failed to allocate the low-pass node ({any})\n", .{err});
            return;
        };
        const config = ma.ma_lpf_node_config_init(self.driver.engine_channels, @max(self.driver.engine_sample_rate, 1), cutoff_hz, 2);
        const result = ma.ma_lpf_node_init(@ptrCast(&self.driver.engine), &config, null, node);
        if (result != ma.MA_SUCCESS) {
            log("Sample.setLowPassNormalized: low-pass node init failed: {d} ({s})\n", .{ result, maResultDescription(result) });
            self.driver.allocator.destroy(node);
            return;
        }
        const target = self.outputTarget();
        const attach_node = ma.ma_node_attach_output_bus(@ptrCast(&node.baseNode), 0, target, 0);
        const attach_sound = if (attach_node == ma.MA_SUCCESS)
            ma.ma_node_attach_output_bus(@ptrCast(&self.sound.engineNode), 0, @ptrCast(&node.baseNode), 0)
        else
            attach_node;
        if (attach_sound != ma.MA_SUCCESS) {
            log("Sample.setLowPassNormalized: wiring the low-pass node failed: {d} ({s}); the sample keeps its current output\n", .{ attach_sound, maResultDescription(attach_sound) });
            // Restore the sound's previous downstream target if it was moved.
            if (self.is_initialized) {
                const restore = ma.ma_node_attach_output_bus(@ptrCast(&self.sound.engineNode), 0, target, 0);
                if (restore != ma.MA_SUCCESS) {
                    log("Sample.setLowPassNormalized: restoring the sound's previous output also failed ({d}: {s}); the sample stays wired to the low-pass node being freed\n", .{ restore, maResultDescription(restore) });
                }
            }
            ma.ma_lpf_node_uninit(node, null);
            self.driver.allocator.destroy(node);
            return;
        }
        self.low_pass_node = node;
    }

    /// Remove the built-in low-pass, rewiring the sound straight to its
    /// downstream target. Mirrors removeReverb: stop playback first, free
    /// only after the sound is reattached, and keep the node on failure.
    fn removeLowPass(self: *Sample) void {
        const node = self.low_pass_node orelse return;
        // A failed stop leaves the sound playing into the node being freed.
        const was_playing = self.is_initialized and (ma.ma_sound_is_playing(&self.sound) != 0);
        if (was_playing) {
            const stop_result = ma.ma_sound_stop(&self.sound);
            if (stop_result != ma.MA_SUCCESS) {
                log("Sample.removeLowPass: stopping playback failed ({d}: {s}); the low-pass node stays installed so the sound is not freed under a playing voice\n", .{ stop_result, maResultDescription(stop_result) });
                return;
            }
        }
        if (self.is_initialized) {
            const reattach = ma.ma_node_attach_output_bus(@ptrCast(&self.sound.engineNode), 0, self.outputTarget(), 0);
            if (reattach != ma.MA_SUCCESS) {
                log("Sample.removeLowPass: reattaching the sound failed ({d}: {s}); the low-pass node stays installed so the sound is not left wired to a freed node\n", .{ reattach, maResultDescription(reattach) });
                if (was_playing) {
                    const start_result = ma.ma_sound_start(&self.sound);
                    if (start_result != ma.MA_SUCCESS) {
                        log("Sample.removeLowPass: restarting playback after the failed reattach also failed ({d}: {s}); the sample stays stopped with the low-pass installed\n", .{ start_result, maResultDescription(start_result) });
                    }
                }
                return;
            }
        }
        _ = ma.ma_node_detach_output_bus(@ptrCast(&node.baseNode), 0);
        ma.ma_lpf_node_uninit(node, null);
        self.allocator.destroy(node);
        self.low_pass_node = null;
        if (was_playing) {
            const start_result = ma.ma_sound_start(&self.sound);
            if (start_result != ma.MA_SUCCESS) {
                log("Sample.removeLowPass: restarting playback after removal failed ({d}: {s}); the sample stays stopped\n", .{ start_result, maResultDescription(start_result) });
            }
        }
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

    /// Decoder output channels, else the app-declared format, else 2. Read by
    /// the v9 per-channel level getters.
    pub fn channelCount(self: *const Sample) u32 {
        if (self.decoder) |d| return @max(1, @as(u32, @intCast(d.outputChannels)));
        if (self.pcm_format) |fmt| return @max(1, fmt.channels);
        return 2;
    }

    pub fn bytesPerFrame(self: *const Sample) u32 {
        if (self.decoder) |d| {
            const bps = ma.ma_get_bytes_per_sample(d.outputFormat);
            // bps==0 (unknown format) falls through: a 0-byte frame divides
            // by zero in every byte<->frame conversion.
            if (bps > 0) return bps * @max(1, @as(u32, @intCast(d.outputChannels)));
        }
        // pcm_format if known, else 16-bit stereo.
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

    /// Attached-filter attribute; 0 with no filter attached, as
    /// Filter.getAttribute does for an unknown attribute.
    pub fn filterAttribute(self: *const Sample, name: []const u8) f32 {
        if (self.attached_filter) |f| return f.getAttribute(name);
        return 0.0;
    }

    pub fn setFilterAttribute(self: *Sample, name: []const u8, value: f32) void {
        if (self.attached_filter) |f| f.setAttribute(name, value);
    }
};

pub const Sample3D = struct {
    driver: *DigitalDriver,
    // Slot this handle occupies in driver.samples_3d; see Sample.list_index.
    list_index: usize = 0,
    // Slot in driver.auto_samples_3d while auto_update is set; valid only
    // then. Kept in step by the same swap-remove fixup as list_index.
    auto_list_index: usize = 0,
    sound: ma.ma_sound,
    decoder: ?*ma.ma_decoder = null,
    owned_buffer: ?[]u8 = null,
    is_initialized: bool = false,
    is_done: std.atomic.Value(bool) = .init(false),
    // Claim token for the current play's end delivery (see claimEosDelivery):
    // false until the bridge claims it, armed false by start() per play.
    eos_claim: std.atomic.Value(bool) = .init(false),
    is_paused: std.atomic.Value(bool) = .init(false),
    was_stopped: std.atomic.Value(bool) = .init(false), // SMP_STOPPED only after explicit stop (else SMP_DONE)
    // Audibly started and not yet stopped/paused/ended: a repeat start is
    // the same logical operation and must not rewind again.
    is_started: std.atomic.Value(bool) = .init(false),
    allocator: std.mem.Allocator,
    driver_is_dead: bool = false,
    driver_closed_while_playing: bool = false,
    volume: f32 = 1.0,
    original_volume: i32 = 127,
    pitch: f32 = 1.0,
    target_rate: ?i32 = null,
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
    // Atomic, as Sequence.user_data: setters run on any thread (including
    // timer callbacks) while getters read from any thread, and the README
    // threading contract promises atomic user data.
    user_data: [mss_math.user_data_slots]std.atomic.Value(u32) = @splat(.init(0)),
    bounded_mem_ctx: ?*Sample.BoundedMemCtx = null,
    cached_length_frames: u64 = 0,

    fn eosCallbackBridge(pUserData: ?*anyopaque, pSound: ?*ma.ma_sound) callconv(.c) void {
        _ = pSound;
        const self: *Sample3D = @ptrCast(@alignCast(pUserData.?));
        // As Sample's bridge: claim the delivery before any loop spend, so a
        // duplicate delivery spends nothing and restarts nothing; the CAS
        // below stays the single-winner guard on the end callback.
        if (self.is_done.load(.acquire)) return;
        if (!claimEosDelivery(self)) return;
        if (restartLoopOnEnd(self)) return;
        if (self.is_done.cmpxchgStrong(false, true, .acq_rel, .acquire) != null) return;
        self.is_started.store(false, .release);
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
        // As Sample.init: ceiling pre-check under the lock, re-check under
        // the lock owning the append.
        driver.registry_mutex.lockUncancelable(io);
        const at_cap = driver.samples_3d.items.len >= max_3d_samples;
        const count = driver.samples_3d.items.len;
        driver.registry_mutex.unlock(io);
        if (at_cap) {
            log("Sample3D.init: {d} 3D samples are already allocated on this driver (the ceiling); no handle was created\n", .{count});
            return error.TooManySamples;
        }
        const self = try driver.allocator.create(Sample3D);
        errdefer driver.allocator.destroy(self);
        self.* = .{ .driver = driver, .allocator = driver.allocator, .sound = undefined };
        // A fresh handle starts at DIG_DEFAULT_VOLUME, as Sample.init does:
        // AIL_3D_sample_volume reads it before any set.
        self.setVolume(root.digDefaultVolume());
        // Set list_index only after append succeeds.
        driver.registry_mutex.lockUncancelable(io);
        if (driver.samples_3d.items.len >= max_3d_samples) {
            const cap_count = driver.samples_3d.items.len;
            driver.registry_mutex.unlock(io);
            // The errdefer above destroys the handle; freeing here too
            // would double-free it.
            log("Sample3D.init: {d} 3D samples are already allocated on this driver (the ceiling); no handle was created\n", .{cap_count});
            return error.TooManySamples;
        }
        driver.samples_3d.append(driver.allocator, self) catch |err| {
            driver.registry_mutex.unlock(io);
            return err;
        };
        self.list_index = driver.samples_3d.items.len - 1;
        driver.registry_mutex.unlock(io);
        handle_registry.trackLiveHandle(.sample_3d, @intFromPtr(self));
        return self;
    }

    /// Set the serve() auto-tick flag, keeping the driver's auto list and
    /// count in step under registry_mutex so serve() walks only auto sources
    /// and can skip its lock entirely when none exists. A failed append
    /// leaves the flag clear (the handle stays manual) rather than ticking
    /// from a list that does not hold it, never a count/list mismatch.
    pub fn setAutoUpdate(self: *Sample3D, on: bool) void {
        const drv = self.driver;
        drv.registry_mutex.lockUncancelable(io);
        defer drv.registry_mutex.unlock(io);
        // Repeat check under the lock: two concurrent enables must claim
        // one auto entry, not append twice (the second auto_list_index
        // would orphan the first slot, which setAutoUpdate(false) misses).
        if (self.auto_update == on) return;
        if (on) {
            drv.auto_samples_3d.append(drv.allocator, self) catch |err| {
                log("Sample3D.setAutoUpdate: tracking the handle failed ({any}); it stays manual\n", .{err});
                return;
            };
            self.auto_list_index = drv.auto_samples_3d.items.len - 1;
            self.auto_update = true;
            _ = drv.auto_update_count.fetchAdd(1, .release);
        } else {
            self.auto_update = false;
            self.leaveAutoListLocked();
        }
    }

    /// Drop this handle from driver.auto_samples_3d at its tracked slot.
    /// Caller holds registry_mutex. Only when the driver is live: a dead
    /// driver freed the list, and its handles do not unlink there either
    /// (see deinit).
    fn leaveAutoListLocked(self: *Sample3D) void {
        if (self.driver_is_dead) return;
        removeAt(&self.driver.auto_samples_3d, self.auto_list_index, struct {
            fn fixup(moved: *Sample3D, at: usize) void {
                moved.auto_list_index = at;
            }
        }.fixup);
        if (self.driver.auto_update_count.load(.acquire) > 0) _ = self.driver.auto_update_count.fetchSub(1, .release);
    }

    pub fn deinit(self: *Sample3D) void {
        // Claim by address first, touching no field, as Sample.deinit does.
        if (!handle_registry.claimHandleRelease(.sample_3d, @intFromPtr(self))) {
            log("Sample3D.deinit: this handle has already been released; the release is ignored\n", .{});
            return;
        }
        if (!self.driver_is_dead) {
            self.driver.registry_mutex.lockUncancelable(io);
            if (self.auto_update) {
                self.auto_update = false;
                self.leaveAutoListLocked();
            }
            const index = self.list_index;
            removeAt(&self.driver.samples_3d, index, struct {
                fn fixup(moved: *Sample3D, at: usize) void {
                    moved.list_index = at;
                }
            }.fixup);
            self.driver.registry_mutex.unlock(io);
        }
        // No second fetchSub here: leaveAutoListLocked already decremented
        // auto_update_count, and auto_update was cleared above, so a
        // trailing decrement keyed on it would be dead or double-count.
        self.cleanupPlaybackState();
        self.allocator.destroy(self);
    }

    fn cleanupPlaybackState(self: *Sample3D) void {
        cleanupLoadedSound(self);
    }

    /// Infallible tail of every decoder-backed Sample3D load: adopt the
    /// decoder, cache the length, apply stored rate/volume, register the EOS
    /// bridge, re-apply stored spatial settings (may predate the load).
    /// Callers set their ownership fields first.
    fn finishDecoderLoad(self: *Sample3D, decoder: *ma.ma_decoder) void {
        self.decoder = decoder;
        self.is_initialized = true;
        self.is_done.store(false, .release);
        self.is_paused.store(false, .release);
        // As Sample.finishDecoderLoad: on failure report 0.
        const len_result = ma.ma_sound_get_length_in_pcm_frames(&self.sound, &self.cached_length_frames);
        if (len_result != ma.MA_SUCCESS) {
            log("Sample3D: measuring the sample length failed ({d}: {s}); AIL_sample_length reports 0\n", .{ len_result, maResultDescription(len_result) });
            self.cached_length_frames = 0;
        }

        if (self.target_rate) |tr| {
            const native_rate = @as(f32, @floatFromInt(decoder.outputSampleRate));
            // finiteSaturated as in Sample.finishDecoderLoad: tr/native can
            // overflow f32 (rate maxInt(i32) over a 1 Hz file) and an
            // infinite pitch would poison the voice for its life.
            if (native_rate > 0) self.pitch = finiteSaturated(@as(f32, @floatFromInt(tr)) / native_rate);
        }

        self.applyVolume();
        ma.ma_sound_set_pitch(&self.sound, self.pitch);
        // start() re-enables looping for infinite loops; the EOS bridge counts
        // finite loops.
        ma.ma_sound_set_looping(&self.sound, 0);
        const eos_result = ma.ma_sound_set_end_callback(&self.sound, Sample3D.eosCallbackBridge, self);
        if (eos_result != ma.MA_SUCCESS) {
            log("Sample3D: installing the end-of-sample callback failed ({d}: {s}); finite looping and end callbacks are unavailable\n", .{ eos_result, maResultDescription(eos_result) });
        }
        const rolloff = self.driver.rolloffFactor();
        if (rolloff != 1.0) ma.ma_sound_set_rolloff(&self.sound, rolloff);
        const doppler = self.driver.effectiveDoppler();
        if (doppler != 1.0) ma.ma_sound_set_doppler_factor(&self.sound, doppler);
        ma.ma_sound_set_position(&self.sound, self.pos_x, self.pos_y, -self.pos_z);
        ma.ma_sound_set_velocity(&self.sound, self.velocity_x, self.velocity_y, -self.velocity_z);
        ma.ma_sound_set_min_distance(&self.sound, self.min_distance);
        ma.ma_sound_set_max_distance(&self.sound, self.max_distance);
        self.applyCone();
        ma.ma_sound_set_direction(&self.sound, self.orient_fx, self.orient_fy, -self.orient_fz);
        if (self.loop_end_frame > 0) {
            const range_result = ma.ma_data_source_set_range_in_pcm_frames(decoder, 0, self.loop_end_frame);
            if (range_result != ma.MA_SUCCESS) {
                log("Sample3D: setting the loop range to {d} frames on load failed ({d}: {s}); the sample plays its full length\n", .{ self.loop_end_frame, range_result, maResultDescription(range_result) });
            }
        }
    }

    pub fn loadFromOwnedMemory(self: *Sample3D, data: []u8) !void {
        // Frees `data` on failure (see Sample.loadFromOwnedMemory).
        errdefer self.driver.allocator.free(data);
        if (@as(u64, @intCast(data.len)) > limits.max_file_load_bytes) return error.BadSize;
        self.cleanupPlaybackState();

        const decoder = try self.driver.allocator.create(ma.ma_decoder);
        errdefer self.driver.allocator.destroy(decoder);
        var result = ma.ma_decoder_init_memory(data.ptr, data.len, null, decoder);
        if (result != ma.MA_SUCCESS) {
            log("Sample3D.loadFromOwnedMemory: ma_decoder_init_memory failed ({d}: {s})\n", .{ result, maResultDescription(result) });
            return error.DecoderInitFailed;
        }

        result = ma.ma_sound_init_from_data_source(&self.driver.engine, @ptrCast(decoder), 0, null, &self.sound);
        if (result != ma.MA_SUCCESS) {
            log("Sample3D.loadFromOwnedMemory: ma_sound_init_from_data_source failed ({d}: {s})\n", .{ result, maResultDescription(result) });
            _ = ma.ma_decoder_uninit(decoder);
            return error.SoundInitFailed;
        }
        self.owned_buffer = data;
        self.finishDecoderLoad(decoder);
    }

    pub fn loadFromMemory(self: *Sample3D, data: []const u8, copy_data: bool) !void {
        // Same bound as Sample.loadFromMemory, before the copy it sizes.
        if (@as(u64, @intCast(data.len)) > limits.max_file_load_bytes) return error.BadSize;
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
        if (result != ma.MA_SUCCESS) {
            log("Sample3D.loadFromMemory: ma_decoder_init_memory failed ({d}: {s})\n", .{ result, maResultDescription(result) });
            return error.DecoderInitFailed;
        }

        // Spatialized (no MA_SOUND_FLAG_NO_SPATIALIZATION).
        result = ma.ma_sound_init_from_data_source(&self.driver.engine, @ptrCast(decoder), 0, null, &self.sound);
        if (result != ma.MA_SUCCESS) {
            log("Sample3D.loadFromMemory: ma_sound_init_from_data_source failed ({d}: {s})\n", .{ result, maResultDescription(result) });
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
            log("Sample3D.loadFromBoundedPointer: ma_decoder_init failed ({d}: {s})\n", .{ result, maResultDescription(result) });
            // ctx/decoder freed by their errdefers.
            return error.DecoderInitFailed;
        }

        result = ma.ma_sound_init_from_data_source(&self.driver.engine, @ptrCast(decoder), 0, null, &self.sound);
        if (result != ma.MA_SUCCESS) {
            log("Sample3D.loadFromBoundedPointer: ma_sound_init_from_data_source failed ({d}: {s})\n", .{ result, maResultDescription(result) });
            _ = ma.ma_decoder_uninit(decoder);
            // decoder allocation and ctx freed by their errdefers.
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
            // The header declares the extent; nothing proves the caller's
            // allocation backs it, so decode through the bounded callbacks
            // at that extent instead of slicing (and copying) past it.
            .sized => |detected| try self.loadFromBoundedPointer(data_ptr, detected),
            .streaming => try self.loadFromBoundedPointer(data_ptr, audio_detect.streaming_sentinel_size),
        }
    }

    pub fn loadFromPcm(self: *Sample3D, pcm_data: []const u8, channels: u16, rate: u32, bits: u16) !void {
        // loadFromOwnedMemory owns the WAV on both paths, so no errdefer free.
        const wav = try buildWavFromPcm(self.driver.allocator, pcm_data, channels, rate, bits);
        try self.loadFromOwnedMemory(wav);
    }

    pub fn start(self: *Sample3D) void {
        // As Sample.start: a repeat start of a playing voice must not rewind.
        // One CAS claims the play (see Sample.start): concurrent duplicate
        // starts cannot both pass a load-then-store check.
        if (self.is_started.cmpxchgStrong(false, true, .acq_rel, .acquire) != null) return;
        self.loops_remaining.store(self.loop_count, .release);
        self.is_done.store(false, .release);
        // Arm this play's end delivery (see Sample.start).
        self.eos_claim.store(false, .release);
        self.is_paused.store(false, .release);
        self.was_stopped.store(false, .release);
        if (self.is_initialized) {
            applyLoopCount(&self.sound, self.loop_count);
            // SDK AIL_API_start_3D_sample rewinds (AIL_resume_3D_sample
            // continues in place). Both failures log; a failed seek still
            // tries the start, as the 2D path.
            const seek_result = ma.ma_sound_seek_to_pcm_frame(&self.sound, 0);
            if (seek_result != ma.MA_SUCCESS) {
                log("Sample3D.start: rewinding to frame 0 failed ({d}: {s}); the sample starts from its current position\n", .{ seek_result, maResultDescription(seek_result) });
            }
            const start_result = ma.ma_sound_start(&self.sound);
            if (start_result != ma.MA_SUCCESS) {
                log("Sample3D.start: ma_sound_start failed ({d}: {s}); the sample stays silent\n", .{ start_result, maResultDescription(start_result) });
                self.is_done.store(true, .release);
                self.is_started.store(false, .release);
            }
        }
    }

    pub fn stop(self: *Sample3D) void {
        // As 2D AIL_API_stop_sample: only SMP_PLAYING stops, in place without
        // rewinding, so AIL_resume_3D_sample continues (AIL_start_3D_sample
        // rewinds).
        if (self.status() != .playing) return;
        if (self.is_initialized) {
            const stop_result = ma.ma_sound_stop(&self.sound);
            if (stop_result != ma.MA_SUCCESS) {
                log("Sample3D.stop: ma_sound_stop failed ({d}: {s}); the sample keeps playing and stays SMP_PLAYING\n", .{ stop_result, maResultDescription(stop_result) });
                return;
            }
        }
        self.is_done.store(false, .release);
        self.is_paused.store(false, .release);
        self.was_stopped.store(true, .release);
        self.is_started.store(false, .release);
    }

    pub fn end(self: *Sample3D) void {
        // SDK AIL_API_end_sample (the 3D handle is an HSAMPLE): stop, mark
        // SMP_DONE, fire EOS once unless already done. No rewind. As
        // Sample.end: the status load spares the stop on a repeat, the CAS
        // is the single-winner claim. A stopped sample is already terminal
        // for this play, so end fires only on the live->DONE transition.
        if (self.status() != .playing) return;
        if (self.is_initialized) {
            const stop_result = ma.ma_sound_stop(&self.sound);
            if (stop_result != ma.MA_SUCCESS) {
                log("Sample3D.end: ma_sound_stop failed ({d}: {s}); the sample is not marked done and keeps playing\n", .{ stop_result, maResultDescription(stop_result) });
                return;
            }
        }
        if (self.is_done.cmpxchgStrong(false, true, .acq_rel, .acquire) != null) return;
        self.is_started.store(false, .release);
        fireSampleCallback(&self.eos_callback, self);
    }

    pub fn pause(self: *Sample3D) void {
        if (self.is_initialized and !self.is_paused.load(.acquire) and ma.ma_sound_is_playing(&self.sound) != 0) {
            // Record the pause (SMP_STOPPED) only if the stop succeeded.
            const stop_result = ma.ma_sound_stop(&self.sound);
            if (stop_result != ma.MA_SUCCESS) {
                log("Sample3D.pause: ma_sound_stop failed ({d}: {s}); the sample keeps playing\n", .{ stop_result, maResultDescription(stop_result) });
                return;
            }
            self.is_paused.store(true, .release);
            self.is_started.store(false, .release);
        }
    }

    pub fn resumePlayback(self: *Sample3D) void {
        // As Sample.resumePlayback: a repeat resume of a started voice is a
        // no-op; paused, stopped and fresh/done voices still start here, so
        // AIL_resume_3D_sample continues after AIL_stop_3D_sample (which
        // clears is_paused) as AIL_resume_sample does after stop. One CAS
        // claims the resume: concurrent repeats cannot both ma_sound_start.
        // Failure and the uninitialized path release the claim unchanged.
        if (self.is_started.cmpxchgStrong(false, true, .acq_rel, .acquire) != null) return;
        if (!self.is_initialized) {
            self.is_started.store(false, .release);
            return;
        }
        // Clear the stopped/done flags only if the start succeeded.
        const start_result = ma.ma_sound_start(&self.sound);
        if (start_result != ma.MA_SUCCESS) {
            log("Sample3D.resumePlayback: ma_sound_start failed ({d}: {s}); the sample state is unchanged\n", .{ start_result, maResultDescription(start_result) });
            self.is_started.store(false, .release);
            return;
        }
        self.is_paused.store(false, .release);
        self.is_done.store(false, .release);
    }

    pub fn status(self: *Sample3D) SampleStatus {
        if (self.driver_closed_while_playing) return .playing_but_released;
        if (self.is_done.load(.acquire)) return .done;
        // Paused 3D samples report SMP_STOPPED (8), unlike 2D where paused reports SMP_PLAYING (4).
        if (self.is_paused.load(.acquire)) return .stopped;
        // As Sample.status: not started cannot be playing (every start path
        // sets is_started first), so idle handles skip the probe's
        // engine-clock read and fall to the same was_stopped branch.
        if (!self.is_started.load(.acquire)) return if (self.was_stopped.load(.acquire)) .stopped else .done;
        if (self.is_initialized and ma.ma_sound_is_playing(&self.sound) != 0) return .playing;
        // Never played / finished -> SMP_DONE; only explicit stop ->
        // SMP_STOPPED. No at-end probe (see Sample.status).
        return if (self.was_stopped.load(.acquire)) .stopped else .done;
    }

    pub fn applyCone(self: *Sample3D) void {
        if (self.is_initialized) {
            ma.ma_sound_set_cone(&self.sound, satConeRad(self.cone_inner_rad), satConeRad(self.cone_outer_rad), self.cone_outer_volume);
        }
    }

    fn applyVolume(self: *Sample3D) void {
        if (self.is_initialized) {
            // MSS software 3D (m3d.cpp): obstruction has no mix effect (only
            // EAX hardware attenuates it; not emulated), so it is omitted.
            // Occlusion drives a low-pass cutoff; with no per-voice filter on
            // the legacy H3DSAMPLE path it is approximated as loudness
            // reduction. Stored verbatim (SDK m3d.cpp), clamped to [0,1] only
            // here so the getter returns out-of-range values.
            // clampUnitOr: NaN occlusion would make eff NaN, and the outer
            // @max(0, eff) keeps NaN, silencing the voice on garbage input.
            const occ = mss_math.clampUnitOr(self.occlusion, 0.0);
            const eff = self.volume * (1.0 - occ);
            ma.ma_sound_set_volume(&self.sound, @max(0.0, eff));
        }
    }

    pub fn setVolume(self: *Sample3D, volume: i32) void {
        // Clamped: AIL_3D_sample_volume reports 0..127.
        self.original_volume = std.math.clamp(volume, 0, 127);
        self.volume = mss_math.mssVolumeToGain(volume);
        self.applyVolume();
    }

    pub fn setObstruction(self: *Sample3D, val: f32) void {
        // SDK m3d.cpp AIL_API_set_sample_obstruction stores verbatim, no clamp
        // (no software-3D mix effect).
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
        // SDK ignores a rate <= 0 (as Sample.setPlaybackRate).
        if (rate <= 0) return;
        self.target_rate = rate;
        if (self.is_initialized) {
            if (self.decoder) |d| {
                const native_rate = @as(f32, @floatFromInt(d.outputSampleRate));
                if (native_rate > 0) self.pitch = finiteSaturated(@as(f32, @floatFromInt(rate)) / native_rate);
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
        // SDK (m3d.cpp): swap so min <= max (miniaudio is undefined
        // otherwise). A non-finite bound keeps the current one: NaN fails
        // `lo > hi` both ways and would stick.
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

    // Handedness: MSS is left-handed (forward=+Z, up=+Y, right = up x forward
    // = +X; SDK defaults listen_face=(0,0,1), listen_up=(0,1,0),
    // listen_cross=(1,0,0) in genericdig.cpp), miniaudio right-handed
    // (forward=-Z). Z is negated on every crossing into miniaudio (sample and
    // listener position/velocity/direction, and the listener getters); stored
    // values and getters stay in MSS space.
    pub fn setPosition(self: *Sample3D, x: f32, y: f32, z: f32) void {
        // As setVelocity: zero a non-finite axis, which would poison dead
        // reckoning.
        self.pos_x = finiteOrZero(x);
        self.pos_y = finiteOrZero(y);
        self.pos_z = finiteOrZero(z);
        if (self.is_initialized) {
            ma.ma_sound_set_position(&self.sound, self.pos_x, self.pos_y, -self.pos_z);
        }
    }

    /// Explicit AIL_3D_update_position step: advance position by velocity over
    /// `dt_ms`. Skips a sample at rest; unlike the auto-tick updatePositionAuto
    /// it ignores `auto_update`.
    pub fn updatePositionExplicit(self: *Sample3D, dt_ms: f32) void {
        // Velocity ~0 early-out, as AIL_API_update_listener_3D_position.
        const eps: f32 = mss_math.mss_epsilon;
        if (@abs(self.velocity_x) < eps and @abs(self.velocity_y) < eps and @abs(self.velocity_z) < eps) return;
        self.advancePosition(dt_ms);
    }
    pub fn setVelocity(self: *Sample3D, x: f32, y: f32, z: f32) void {
        // AIL_set_3D_velocity scales each axis by an app factor, so NaN/Inf
        // arrive here; stored, they poison dead reckoning and Doppler forever.
        // Zero is the still source.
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

    /// serve() auto-tick: dt is finite (see serve), so it skips
    /// advancePosition's finite guard. serve() walks only auto_samples_3d,
    /// whose members hold auto_update under registry_mutex, so the flag
    /// test is redundant here; a member at rest still skips the step.
    fn updatePositionAuto(self: *Sample3D, dt_ms: f32) void {
        if (self.velocity_x == 0 and self.velocity_y == 0 and self.velocity_z == 0) return;
        self.advancePositionUnchecked(dt_ms);
    }

    /// One dead-reckoning step for explicit and auto-tick updates. SDK
    /// m3d.cpp: velocity is per-millisecond, so position += velocity * dt_ms
    /// (not dt/1000). The stored position moves even before a sound loads;
    /// only the ma_sound push waits for init.
    fn advancePosition(self: *Sample3D, dt_ms: f32) void {
        if (!std.math.isFinite(dt_ms)) return; // NaN/Inf guard
        self.advancePositionUnchecked(dt_ms);
    }

    fn advancePositionUnchecked(self: *Sample3D, dt_ms: f32) void {
        // Saturate: velocity * dt can overflow, and an infinite position
        // poisons every later step. pos and velocity are finite by
        // construction (finiteOrZero setters, saturated stores) and dt_ms
        // is finite (guarded in advancePosition, by serve otherwise), so
        // each sum is finite or +-Inf only: clamping to +-floatMax gives
        // finiteSaturated's result for those inputs with one compare per
        // axis instead of its NaN/Inf classification. (A NaN sum would
        // clamp to NaN, where finiteSaturated returns 0; no caller here
        // can produce one.)
        const fmax = std.math.floatMax(f32);
        self.pos_x = @min(@max(self.pos_x + self.velocity_x * dt_ms, -fmax), fmax);
        self.pos_y = @min(@max(self.pos_y + self.velocity_y * dt_ms, -fmax), fmax);
        self.pos_z = @min(@max(self.pos_z + self.velocity_z * dt_ms, -fmax), fmax);
        if (self.is_initialized) {
            ma.ma_sound_set_position(&self.sound, self.pos_x, self.pos_y, -self.pos_z);
        }
    }
    pub fn setOrientation(self: *Sample3D, fx: f32, fy: f32, fz: f32, ux: f32, uy: f32, uz: f32) void {
        // SDK (m3d.cpp) normalizes face and up before storing (zero-length
        // left unchanged); the getter returns them.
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
// Register real stdcall callbacks and drive their bridges, asserting the SDK's
// single-arg AILSAMPLECB = void(HSAMPLE). A wrong arity corrupts the
// mixer-thread stack, which null-callback fuzzing cannot see.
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
    s3d.setAutoUpdate(true);

    drv.serve();
    // An epoch baseline put the source thousands of seconds away. Exactly 0:
    // the first serve must not integrate at all, so any nonzero step (e.g. a
    // clamped-but-applied dt) is the bug.
    try std.testing.expectEqual(@as(f32, 0.0), s3d.pos_x);
    try std.testing.expectEqual(@as(f32, 0.0), s3d.pos_y);
    try std.testing.expectEqual(@as(f32, 0.0), s3d.pos_z);
}

test "serve walks only auto-updating 3D sources, and toggling off drops the tick" {
    // Pin the auto_samples_3d worklist: serve() must advance an auto source and leave
    // a manual one at rest, and disabling auto-update must remove the tick
    // (a stale list entry would keep integrating a manual source).
    const drv = try DigitalDriver.init(std.testing.allocator, 44100, 16, 2);
    defer drv.deinit();
    const auto_s = try Sample3D.init(drv);
    defer auto_s.deinit();
    const manual_s = try Sample3D.init(drv);
    defer manual_s.deinit();
    auto_s.setVelocity(1.0, 0, 0);
    manual_s.setVelocity(1.0, 0, 0);
    auto_s.setAutoUpdate(true);
    try std.testing.expectEqual(@as(usize, 1), drv.auto_samples_3d.items.len);
    try std.testing.expectEqual(@as(u32, 1), drv.auto_update_count.load(.acquire));

    drv.serve(); // baseline
    _ = drv.last_serve_ns.fetchSub(std.time.ns_per_ms, .acq_rel); // 1 ms of frame time
    drv.serve();
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), auto_s.pos_x, 0.01);
    try std.testing.expectEqual(@as(f32, 0.0), manual_s.pos_x);

    auto_s.setAutoUpdate(false);
    try std.testing.expectEqual(@as(usize, 0), drv.auto_samples_3d.items.len);
    try std.testing.expectEqual(@as(u32, 0), drv.auto_update_count.load(.acquire));
    _ = drv.last_serve_ns.fetchSub(std.time.ns_per_ms, .acq_rel);
    drv.serve();
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), auto_s.pos_x, 0.01);
}

test "effectiveDoppler saturates a product of two finite factors" {
    const drv = try DigitalDriver.init(std.testing.allocator, 44100, 16, 2);
    defer drv.deinit();
    // Both setters accept any finite factor; 1e30 * 1e30 overflows f32 and
    // must saturate, not reach miniaudio as Inf.
    drv.setDistanceFactor(1.0e30);
    drv.setDopplerFactor(1.0e30);
    try std.testing.expectEqual(std.math.floatMax(f32), drv.effectiveDoppler());
    drv.setDopplerFactor(-1.0e30);
    try std.testing.expectEqual(-std.math.floatMax(f32), drv.effectiveDoppler());
    // Ordinary products are untouched.
    drv.setDistanceFactor(2.0);
    drv.setDopplerFactor(3.0);
    try std.testing.expectEqual(@as(f32, 6.0), drv.effectiveDoppler());
}

test "dead reckoning saturates instead of storing an infinite position" {
    const drv = try DigitalDriver.init(std.testing.allocator, 44100, 16, 2);
    defer drv.deinit();
    const s3d = try Sample3D.init(drv);
    defer s3d.deinit();
    // Finite velocity * dt can overflow f32; the stored position must stay
    // finite (saturated, sign kept): an infinite axis poisons later steps and
    // the getters.
    s3d.setVelocity(1.0e30, -1.0e30, 0);
    s3d.updatePositionExplicit(1.0e30);
    try std.testing.expectEqual(std.math.floatMax(f32), s3d.pos_x);
    try std.testing.expectEqual(-std.math.floatMax(f32), s3d.pos_y);
    try std.testing.expectEqual(@as(f32, 0.0), s3d.pos_z);
    // An opposite step recovers rather than staying pinned.
    s3d.setVelocity(-1.0e30, 1.0e30, 0);
    s3d.updatePositionExplicit(1.0e30);
    try std.testing.expect(std.math.isFinite(s3d.pos_x));
    try std.testing.expect(std.math.isFinite(s3d.pos_y));
}

test "mixer milliseconds convert to engine frames at the engine rate" {
    // 1 s of mixer time is the engine's own frame count, not one frame.
    try std.testing.expectEqual(@as(u64, 44_100), mixTimeMsToFrames(1_000, 44_100));
    try std.testing.expectEqual(@as(u64, 0), mixTimeMsToFrames(0, 48_000));
    // Sub-millisecond remainders round to the nearest frame: 1 ms at
    // 44100 Hz is 44.1 frames, not 44.
    try std.testing.expectEqual(@as(u64, 44), mixTimeMsToFrames(1, 44_100));
    try std.testing.expectEqual(@as(u64, 45), mixTimeMsToFrames(1, 44_500));
    try std.testing.expectEqual(@as(u64, 1), mixTimeMsToFrames(1, 1_000));
    // A near-maxInt engine rate must not overflow the remainder term.
    try std.testing.expect(mixTimeMsToFrames(std.math.maxInt(u64), std.math.maxInt(u32)) > 0);
    // A far-future timestamp saturates rather than wrap into the past (an
    // immediate start): the exact product converted, not merely past a
    // ms-boundary clamp (which left maxInt/rate*rate/1000 a fortieth of the
    // range below maxInt).
    try std.testing.expectEqual(std.math.maxInt(u64), mixTimeMsToFrames(std.math.maxInt(u64), 44_100));
    try std.testing.expectEqual(std.math.maxInt(u64), mixTimeMsToFrames(std.math.maxInt(u64), 192_000));
    // Just below saturation the conversion is exact, remainder truncated:
    // 1 ms at 44101 Hz is 44 frames, and maxInt ms at 1000 Hz is maxInt frames.
    try std.testing.expectEqual(@as(u64, 44), mixTimeMsToFrames(1, 44_101));
    try std.testing.expectEqual(std.math.maxInt(u64), mixTimeMsToFrames(std.math.maxInt(u64), 1_000));
    // No output rate: nothing to schedule against.
    try std.testing.expectEqual(@as(u64, 0), mixTimeMsToFrames(1_000, 0));
}

test "a playback delay keeps the engine's frame resolution, not the millisecond one" {
    // 250 ms at 44100 is 11025 frames, added to the exact start frame; a ms
    // round trip rounds the start down into the past, playing at once.
    try std.testing.expectEqual(@as(u64, 11_025), mixDelayToFrames(0, 250, 44_100));
    try std.testing.expectEqual(@as(u64, 11_026), mixDelayToFrames(1, 250, 44_100));
    // 48001 is one frame past a whole ms at 48 kHz, 441 ms is 21168 frames;
    // a ms round trip would give 69168.
    try std.testing.expectEqual(@as(u64, 69_169), mixDelayToFrames(48_001, 441, 48_000));
    // A zero or negative delay is the caller's "start now".
    try std.testing.expectEqual(@as(u64, 7), mixDelayToFrames(7, 0, 44_100));
    try std.testing.expectEqual(@as(u64, 7), mixDelayToFrames(7, -5, 44_100));
    // The largest delay at a high rate saturates at maxInt instead of
    // wrapping into the past.
    try std.testing.expectEqual(std.math.maxInt(u64), mixDelayToFrames(std.math.maxInt(u64) - 5 * 44_100, 5_000, 192_000));
    try std.testing.expectEqual(@as(u64, 0), mixDelayToFrames(0, 5_000, 0));
}

test "mixDispatch clips out-of-range samples and leaves in-range ones verbatim" {
    const drv = try DigitalDriver.init(std.testing.allocator, 44100, 16, 2);
    defer drv.deinit();
    var frames = [4]f32{ 2.0, -2.0, 0.5, -0.5 };
    DigitalDriver.mixDispatch(drv, &frames, 2);
    try std.testing.expectEqual(@as(f32, 1.0), frames[0]);
    try std.testing.expectEqual(@as(f32, -1.0), frames[1]);
    try std.testing.expectEqual(@as(f32, 0.5), frames[2]);
    try std.testing.expectEqual(@as(f32, -0.5), frames[3]);
    // No frames or a null block is the callback idle case, not a clip pass.
    DigitalDriver.mixDispatch(drv, &frames, 0);
    DigitalDriver.mixDispatch(drv, null, 2);
}

test "EOB/EOS callbacks fire with single HSAMPLE arg" {
    const s = try std.testing.allocator.create(Sample);
    defer std.testing.allocator.destroy(s);
    s.* = undefined;
    s.loops_remaining.store(1, .release);
    s.is_done.store(false, .release);
    s.eos_claim.store(false, .release);
    s.eob_callback = .init(@intFromPtr(&CbProbe.onEob));
    s.eos_callback = .init(@intFromPtr(&CbProbe.onEos));
    s.sob_callback = .init(0);
    CbProbe.reset();
    // Final loop: EOB then EOS, each with HSAMPLE only.
    Sample.eosCallbackBridge(s, null);
    try std.testing.expect(s.is_done.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), CbProbe.eob_calls);
    try std.testing.expectEqual(@as(u32, 1), CbProbe.eos_calls);
    try std.testing.expectEqual(@as(?*anyopaque, @ptrCast(s)), CbProbe.eob_hs);
    try std.testing.expectEqual(@as(?*anyopaque, @ptrCast(s)), CbProbe.eos_hs);
    // A duplicate bridge delivery (at-end re-fire) is a no-op: no second
    // EOB/EOS, and the spent loop count stays spent.
    Sample.eosCallbackBridge(s, null);
    try std.testing.expectEqual(@as(u32, 1), CbProbe.eob_calls);
    try std.testing.expectEqual(@as(u32, 1), CbProbe.eos_calls);
    try std.testing.expectEqual(@as(i32, 0), s.loops_remaining.load(.acquire));
}

test "EOB stream bridge fires with single HSAMPLE arg" {
    const s = try std.testing.allocator.create(Sample);
    defer std.testing.allocator.destroy(s);
    s.* = undefined;
    s.eob_callback = .init(@intFromPtr(&CbProbe.onEob));
    s.last_loaded_buffer = .init(0);
    CbProbe.reset();
    // The bridge gets buf_index/len/addr; the app callback only HSAMPLE.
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

    // 0 is MSS's infinite count (never decremented). A successful restart
    // returns before the end callbacks; restartLoopOnEnd's failure arms fire
    // them like the last iteration, so the callbacks tell them apart.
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

    // Last finite iteration: count spent, done, end callbacks fire. The
    // manual reset mirrors start(), which also re-arms the end claim.
    s.setLoopCount(1);
    s.is_done.store(false, .release);
    s.eos_claim.store(false, .release);
    CbProbe.reset();
    Sample.eosCallbackBridge(s, null);
    try std.testing.expect(s.is_done.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), CbProbe.eob_calls);
    try std.testing.expectEqual(@as(u32, 1), CbProbe.eos_calls);
    // Running the bridge again on the claimed end changes nothing.
    Sample.eosCallbackBridge(s, null);
    try std.testing.expectEqual(@as(u32, 1), CbProbe.eob_calls);
    try std.testing.expectEqual(@as(u32, 1), CbProbe.eos_calls);
}

test "concurrent duplicate end deliveries spend one finite loop" {
    // Two bridge deliveries of one end are one logical operation: miniaudio
    // re-fires while at-end, so a duplicate must not spend a second loop or
    // restart on the spent count. The claim runs before the spend, so the
    // loser returns untouched however the deliveries interleave.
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
    s.setLoopCount(3);
    s.eos_claim.store(false, .release);
    var go = std.atomic.Value(bool).init(false);
    const worker = struct {
        fn run(sample: *Sample, start: *std.atomic.Value(bool)) void {
            while (!start.load(.acquire)) std.atomic.spinLoopHint();
            for (0..2000) |_| Sample.eosCallbackBridge(sample, null);
        }
    }.run;
    const t1 = try std.Thread.spawn(.{}, worker, .{ s, &go });
    const t2 = try std.Thread.spawn(.{}, worker, .{ s, &go });
    go.store(true, .release);
    t1.join();
    t2.join();
    // One delivery claimed the end and spent exactly one loop (3 -> 2); every
    // duplicate found the claim taken. is_done stays clear: a finite loop
    // restart is not the terminal end, so no end callback fires here.
    try std.testing.expectEqual(@as(i32, 2), s.loops_remaining.load(.acquire));
    try std.testing.expect(!s.is_done.load(.acquire));
}

test "memory loaders refuse an image past the file-load bound before copying" {
    const allocator = std.testing.allocator;
    const drv = try DigitalDriver.init(allocator, 44100, 16, 2);
    defer drv.deinit();
    const s = try Sample.init(drv);
    defer s.deinit();
    const big_len: usize = @as(usize, @intCast(limits.max_file_load_bytes)) + 1;
    const big = try allocator.alloc(u8, big_len);
    defer allocator.free(big);
    @memset(big, 0);
    try std.testing.expectError(error.BadSize, s.loadFromMemory(big, true));
    // Owned form frees on failure: hand it a fresh oversize buffer.
    const owned = try allocator.alloc(u8, big_len);
    try std.testing.expectError(error.BadSize, s.loadFromOwnedMemory(owned));
    const s3 = try Sample3D.init(drv);
    defer s3.deinit();
    try std.testing.expectError(error.BadSize, s3.loadFromMemory(big, true));
    const owned3 = try allocator.alloc(u8, big_len);
    try std.testing.expectError(error.BadSize, s3.loadFromOwnedMemory(owned3));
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
