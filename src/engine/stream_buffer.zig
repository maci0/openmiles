//! Double-buffered streaming source for the MSS buffer-feed API.
//!
//! Apps stream raw PCM by polling `AIL_sample_buffer_ready` for a slot and
//! filling it with `AIL_load_sample_buffer`. The mixer drains slots in order
//! and fires an End-Of-Buffer callback per slot so the app can refill it.
//! A zero-length buffer signals end of stream. Match the SDK ring depth
//! (AIL_set_sample_buffer_count, 2..8) so the loader cannot report success
//! for submissions beyond the transport's slots.
//!
//! The custom `ma_data_source` uses buffers in place. Apps own them until EOB,
//! and the engine resamples and converts the format for the device.
//!
//! A slot is single-assignment: see `loadBuffer` for repeated submissions.

const std = @import("std");
// Leaf imports, not the root hub: `ma_c` and the logger leaf are all this file
// needs, and root imports this file back, so the edge stays one-way (the
// limits.zig/speaker.zig pattern in root.zig).
const ma = @import("ma_c");
const log = @import("../utils/logger.zig").log;
const maResultDescription = @import("../utils/ma_result.zig").maResultDescription;
const io: std.Io = std.Io.Threaded.global_single_threaded.io();

/// Signature of the End-Of-Buffer hook: (ctx, buffer_index, buffer_len, buffer_addr).
const EobHook = *const fn (?*anyopaque, i32, u32, ?*anyopaque) void;

const Slot = struct {
    data: ?[*]const u8 = null,
    len: usize = 0,
    pos: usize = 0,
    eof: bool = false, // app submitted a zero-length buffer (end of stream)
};

pub const StreamSource = struct {
    /// Maximum ring depth (MILES sample buffer count limit, mss.h: 2..8).
    pub const max_slots: usize = 8;
    /// Minimum ring depth, the low end of the same mss.h range.
    pub const min_slots: usize = 2;

    base: ma.ma_data_source_base = undefined,
    format: ma.ma_format = ma.ma_format_s16,
    channels: u32 = 2,
    sample_rate: u32 = 22050,
    frame_size: usize = 4,
    mutex: std.Io.Mutex = .init,
    slots: [max_slots]Slot = @splat(.{}),
    // Active ring depth: the sample's buffer count (AIL_set_sample_buffer_count)
    // at stream creation, resized by setSlotCount; indices beyond it are invalid.
    slot_count: usize = 2,
    current: usize = 0,
    cursor_frames: u64 = 0,
    starved: bool = false,
    eob_hook: ?EobHook = null,
    hook_ctx: ?*anyopaque = null,

    var vtable: ma.ma_data_source_vtable = .{
        .onRead = onRead,
        .onSeek = onSeek,
        .onGetDataFormat = onGetDataFormat,
        .onGetCursor = onGetCursor,
        .onGetLength = onGetLength,
        .onSetLooping = null,
        .flags = 0,
    };

    /// `bits` is 8 or 16; 8-bit is treated as unsigned PCM, 16-bit as signed,
    /// matching the MSS DIG_F_* raw formats.
    pub fn init(self: *StreamSource, bits: u16, channels: u16, sample_rate: u32, hook: ?EobHook, ctx: ?*anyopaque) !void {
        // Zero channels gives frame_size==0, a divide-by-zero in the read path.
        if (channels == 0) return error.InvalidParam;
        const fmt: ma.ma_format = if (bits <= 8) ma.ma_format_u8 else ma.ma_format_s16;
        const bytes_per_sample: usize = if (bits <= 8) 1 else 2;
        self.* = .{
            .format = fmt,
            .channels = channels,
            .sample_rate = sample_rate,
            .frame_size = bytes_per_sample * @as(usize, channels),
            .eob_hook = hook,
            .hook_ctx = ctx,
        };
        var cfg = ma.ma_data_source_config_init();
        cfg.vtable = &vtable;
        const result = ma.ma_data_source_init(&cfg, &self.base);
        if (result != ma.MA_SUCCESS) {
            log("StreamSource.init: ma_data_source_init failed ({d}: {s})\n", .{ result, maResultDescription(result) });
            return error.StreamInitFailed;
        }
    }

    pub fn deinit(self: *StreamSource) void {
        ma.ma_data_source_uninit(&self.base);
    }

    /// Submit a buffer into slot `index`. A zero `len` marks end-of-stream.
    /// Returns false when the submission was not taken, so the caller can
    /// report the rejection.
    ///
    /// A slot holding an unplayed submission is not overwritten: indices only
    /// come from `bufferReady`, so this is the same buffer handed over twice
    /// (a retried load call, a double-clicked buffer feed). Taking it would
    /// drop the queued samples undrained, never firing their EOB, so the first
    /// stands and the repeat is reported. A drained slot (`data == null`,
    /// `eof == false`) is free.
    pub fn loadBuffer(self: *StreamSource, index: usize, data: ?*const anyopaque, len: usize) bool {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (index >= self.slot_count) return false;
        const held = self.slots[index];
        if (held.data != null or held.eof) {
            log("StreamSource.loadBuffer: slot {d} still holds a submitted buffer that has not drained; the repeat is ignored\n", .{index});
            return false;
        }
        if (len == 0 or data == null) {
            self.slots[index] = .{ .eof = true };
        } else {
            self.slots[index] = .{ .data = @ptrCast(data), .len = len, .pos = 0 };
        }
        self.starved = false;
        return true;
    }

    /// Resize the active ring. Locked because `onRead` (audio thread) walks the
    /// ring by `slot_count` while the game thread calls
    /// AIL_set_sample_buffer_count; unlocked, the mixer could index a slot
    /// outside the new depth while the app refills one it never reads.
    pub fn setSlotCount(self: *StreamSource, count: usize) void {
        const clamped = @min(@max(count, min_slots), max_slots);
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.slot_count = clamped;
        if (self.current >= clamped) self.current = 0;
    }

    /// Index of a slot free to be filled, or -1 if the ring is full.
    pub fn bufferReady(self: *StreamSource) i32 {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        for (0..self.slot_count) |i| {
            if (self.slots[i].data == null and !self.slots[i].eof) return @intCast(i);
        }
        return -1;
    }

    /// Whether the mixer underran (no slot held data) since the last submit.
    /// Locked because `onRead` (audio thread) writes `starved`.
    pub fn isStarved(self: *StreamSource) bool {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return self.starved;
    }

    /// Saturate a byte length into a u32 C out-param. `len` is the unbounded
    /// app-supplied AIL_load_sample_buffer count, so an unchecked `@intCast`
    /// of a 4 GiB+ buffer on the 64-bit target panics in Debug and wraps in
    /// ReleaseFast. AIL_sample_buffer_info saturates its owned-buffer length
    /// the same way.
    fn byteLenU32(bytes: usize) u32 {
        return @intCast(@min(bytes, std.math.maxInt(u32)));
    }

    pub fn bufferInfo(self: *StreamSource, pos0: *u32, len0: *u32, pos1: *u32, len1: *u32) void {
        // One lock for both slots: the two slotInfo calls locked, unlocked,
        // and locked again, so a drain between them reported slot 0 from
        // before and slot 1 from after. Reads past the active ring depth
        // zero, as slotInfo does; reading slots 0/1 directly leaked a
        // buffer submitted before the depth dropped below 2 through this
        // legacy two-slot readout.
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        pos0.* = if (self.slot_count > 0) byteLenU32(self.slots[0].pos) else 0;
        len0.* = if (self.slot_count > 0) byteLenU32(self.slots[0].len) else 0;
        pos1.* = if (self.slot_count > 1) byteLenU32(self.slots[1].pos) else 0;
        len1.* = if (self.slot_count > 1) byteLenU32(self.slots[1].len) else 0;
    }

    /// Play position and length held in one ring slot. A slot past the current
    /// depth reports zeros, even if it held a buffer before the depth dropped.
    pub fn slotInfo(self: *StreamSource, index: usize, pos: *u32, len: *u32) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (index >= self.slot_count) {
            pos.* = 0;
            len.* = 0;
            return;
        }
        pos.* = byteLenU32(self.slots[index].pos);
        len.* = byteLenU32(self.slots[index].len);
    }

    // --- ma_data_source vtable ---------------------------------------------

    fn onRead(pds: ?*anyopaque, frames_out: ?*anyopaque, frame_count: u64, frames_read: ?*u64) callconv(.c) ma.ma_result {
        const self: *StreamSource = @ptrCast(@alignCast(pds.?));
        const out_base: ?[*]u8 = if (frames_out) |p| @ptrCast(p) else null;
        const fc: usize = @intCast(frame_count);

        // EOB events captured under lock, fired after unlock so an app refilling
        // from its callback cannot deadlock. Sized for every slot of the
        // deepest ring draining in one read.
        var eob_events: [max_slots]struct { idx: i32, len: u32, addr: ?*anyopaque } = undefined;
        var eob_n: usize = 0;
        var total: usize = 0;
        var at_end = false;
        // Frame size and ring depth, read once: both are fixed in this locked
        // section (frame_size is set only by init, slot_count only by
        // setSlotCount under this mutex), and per-iteration loads are reads
        // the compiler cannot prove stable across writes through `slot` on
        // the audio thread's hottest loop.
        const frame_size = self.frame_size;
        const slot_count = self.slot_count;

        self.mutex.lockUncancelable(io);
        while (total < fc) {
            const slot = &self.slots[self.current];

            if (slot.eof) {
                at_end = true;
                break;
            }
            if (slot.data == null) {
                // Current slot empty: advance to the next slot holding data or
                // an end marker; if none, underrun.
                var next: ?usize = null;
                for (1..slot_count) |k| {
                    // Not `%`: self.current and k are below slot_count, so
                    // one conditional subtraction is the modulo.
                    const sum = self.current + k;
                    const idx = if (sum >= slot_count) sum - slot_count else sum;
                    if (self.slots[idx].data != null or self.slots[idx].eof) {
                        next = idx;
                        break;
                    }
                }
                if (next) |idx| {
                    self.current = idx;
                    continue;
                }
                self.starved = true;
                break; // the zero-fill below covers the rest of the output
            }

            const avail = slot.len - slot.pos;
            // One division per slot: the remainder falls out of the multiply.
            const avail_frames = avail / frame_size;
            // A buffer can end mid-frame: AIL_load_sample_buffer passes the byte
            // count unchecked, so 16-bit stereo (frame_size 4) accepts an odd
            // length. Trailing bytes cannot be completed from the next
            // submission, so the slot drains once no whole frame is left.
            // Testing `avail == 0` would stall forever (take_frames 0, no
            // progress, never EOB or EOS).
            if (avail_frames == 0) {
                if (avail != 0) {
                    log("StreamSource.onRead: dropping {d} trailing byte(s) of a {d}-byte partial frame in slot {d}\n", .{ avail, frame_size, self.current });
                    slot.pos = slot.len;
                }
                // Buffer drained: capture EOB, free the slot, advance.
                if (self.eob_hook != null and eob_n < eob_events.len) {
                    eob_events[eob_n] = .{
                        .idx = @intCast(self.current),
                        .len = byteLenU32(slot.len),
                        .addr = @ptrCast(@constCast(slot.data)),
                    };
                    eob_n += 1;
                }
                slot.* = .{};
                const next_slot = self.current + 1;
                self.current = if (next_slot >= slot_count) next_slot - slot_count else next_slot;
                continue;
            }

            // Frames, not bytes: a byte-wise min can land mid-frame and yield 0,
            // stalling the ring for the rest of the call.
            const take_frames = @min(avail_frames, fc - total);
            std.debug.assert(take_frames > 0);
            const take_bytes = take_frames * frame_size;
            if (out_base) |ob| {
                const dst = ob + total * frame_size;
                @memcpy(dst[0..take_bytes], slot.data.?[slot.pos .. slot.pos + take_bytes]);
            }
            slot.pos += take_bytes;
            total += take_frames;
        }
        self.cursor_frames += total;
        self.mutex.unlock(io);

        if (self.eob_hook) |hook| {
            for (eob_events[0..eob_n]) |ev| {
                hook(self.hook_ctx, ev.idx, ev.len, ev.addr);
            }
        }

        // On underrun, fill the remainder with silence so the voice keeps
        // running instead of reading as ended.
        if (!at_end and total < fc) {
            if (out_base) |ob| {
                // frame_size was hoisted for the locked loop above; reuse it
                // instead of reloading through self after the unlock.
                const start = total * frame_size;
                const end = fc * frame_size;
                @memset(ob[start..end], 0);
            }
            total = fc;
        }

        if (frames_read) |fr| fr.* = total;
        return if (at_end) ma.MA_AT_END else ma.MA_SUCCESS;
    }

    fn onSeek(pds: ?*anyopaque, frame_index: u64) callconv(.c) ma.ma_result {
        // A live stream cannot seek; accept a rewind-to-0 as a no-op so the
        // engine's start path succeeds, reject everything else.
        _ = pds;
        return if (frame_index == 0) ma.MA_SUCCESS else ma.MA_NOT_IMPLEMENTED;
    }

    fn onGetDataFormat(pds: ?*anyopaque, format: ?*ma.ma_format, channels: ?*u32, sample_rate: ?*u32, channel_map: ?[*]ma.ma_channel, channel_map_cap: usize) callconv(.c) ma.ma_result {
        _ = channel_map;
        _ = channel_map_cap;
        const self: *StreamSource = @ptrCast(@alignCast(pds.?));
        if (format) |p| p.* = self.format;
        if (channels) |p| p.* = self.channels;
        if (sample_rate) |p| p.* = self.sample_rate;
        return ma.MA_SUCCESS;
    }

    fn onGetCursor(pds: ?*anyopaque, cursor: ?*u64) callconv(.c) ma.ma_result {
        const self: *StreamSource = @ptrCast(@alignCast(pds.?));
        // Locked: miniaudio calls this on the caller's thread, racing `onRead`'s
        // read-modify-write of cursor_frames.
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (cursor) |p| p.* = self.cursor_frames;
        return ma.MA_SUCCESS;
    }

    fn onGetLength(pds: ?*anyopaque, length: ?*u64) callconv(.c) ma.ma_result {
        // Streamed length is unknown/unbounded.
        _ = pds;
        if (length) |p| p.* = 0;
        return ma.MA_NOT_IMPLEMENTED;
    }
};
