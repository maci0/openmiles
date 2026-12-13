//! Audio capture device over a miniaudio capture-mode ma_device.

const std = @import("std");
// Leaf imports, not the root hub: `ma_c`, the logger, the result-
// description leaf and the handle registry are all this file needs, and
// root imports it back, so the edge stays one-way (the
// limits.zig/speaker.zig pattern in root.zig).
const ma = @import("ma_c");
const log = @import("../utils/logger.zig").log;
const maResultDescription = @import("../utils/ma_result.zig").maResultDescription;
const handle_registry = @import("../utils/handle_registry.zig");
const ceilings = @import("../utils/ceilings.zig");
const io: std.Io = std.Io.Threaded.global_single_threaded.io();

/// Most live capture devices. Each holds an OS capture device and two
/// pre-allocated second-of-audio buffers, freed only by its close, so an
/// open-without-close loop must stop here; a real game holds one.
pub const max_open_inputs: usize = 16;
var live_inputs: std.atomic.Value(usize) = .init(0);

/// Audio capture device wrapping a miniaudio ma_device in capture mode.
/// Created via AIL_open_input, controlled via AIL_set_input_state, queried
/// via AIL_input_info.
pub const Input = struct {
    device: ma.ma_device,
    allocator: std.mem.Allocator,
    state: i32 = 0, // 0 = stopped, 1 = recording
    sample_rate: u32 = 44100,
    channels: u32 = 1,
    bits: u32 = 16,
    // Ring buffer of captured PCM (bounded to ~1 second)
    buffer: std.ArrayListUnmanaged(u8) = .empty,
    max_buffer_bytes: usize = 44100 * 2, // 1s of 16-bit mono
    mutex: std.Io.Mutex = .init,
    is_initialized: bool = false,
    // Snapshot handed out by getInfo(), kept until the next getInfo() so the
    // returned pointer stays valid while capture continues.
    snapshot: std.ArrayListUnmanaged(u8) = .empty,

    pub fn init(allocator: std.mem.Allocator) !*Input {
        if (!ceilings.claimSlot(&live_inputs, max_open_inputs)) {
            log("Input.init: refusing a capture device: {d} are already open (the ceiling); close one before opening another\n", .{max_open_inputs});
            return error.TooManyInputs;
        }
        errdefer ceilings.releaseSlot(&live_inputs);
        const self = try allocator.create(Input);
        self.* = .{
            .device = undefined,
            .allocator = allocator,
        };

        var config = ma.ma_device_config_init(ma.ma_device_type_capture);
        config.capture.format = ma.ma_format_s16;
        config.capture.channels = self.channels;
        config.sampleRate = self.sample_rate;
        config.dataCallback = captureCallback;
        config.pUserData = @ptrCast(self);

        const result = ma.ma_device_init(null, &config, &self.device);
        if (result != ma.MA_SUCCESS) {
            log("Input.init: ma_device_init failed: {d} ({s})\n", .{ result, maResultDescription(result) });
            allocator.destroy(self);
            return error.CaptureDeviceInitFailed;
        }
        self.is_initialized = true;
        // The backend may run at a rate other than requested (WASAPI shared
        // mode adopts the mix format, ALSA follows the hardware); ma_device_init
        // writes the actual rate into the device. Everything below, and every
        // AIL_input_info field, must use the actual rate or the app silently
        // resamples by the ratio. Fall back to the request if none reported.
        self.sample_rate = if (self.device.sampleRate != 0) self.device.sampleRate else config.sampleRate;
        self.max_buffer_bytes = @as(usize, self.sample_rate) * self.channels * (self.bits / 8);
        // Pre-allocate both buffers so the audio-thread callback never
        // allocates. getInfo swaps them, so each becomes the capture target,
        // and one without capacity drops every chunk forever: fail the open.
        self.buffer.ensureTotalCapacity(self.allocator, self.max_buffer_bytes) catch |err| {
            log("Input.init: capture ring pre-allocation of {d} bytes failed ({any})\n", .{ self.max_buffer_bytes, err });
            ma.ma_device_uninit(&self.device);
            self.is_initialized = false;
            allocator.destroy(self);
            return error.CaptureBufferAllocFailed;
        };
        self.snapshot.ensureTotalCapacity(self.allocator, self.max_buffer_bytes) catch |err| {
            log("Input.init: snapshot pre-allocation of {d} bytes failed ({any})\n", .{ self.max_buffer_bytes, err });
            self.buffer.deinit(self.allocator);
            ma.ma_device_uninit(&self.device);
            self.is_initialized = false;
            allocator.destroy(self);
            return error.CaptureBufferAllocFailed;
        };
        handle_registry.trackLiveHandle(.input, @intFromPtr(self));
        return self;
    }

    pub fn deinit(self: *Input) void {
        // Claim by address first, touching no field, as Sample.deinit
        // does: a repeat release names freed memory.
        if (!handle_registry.claimHandleRelease(.input, @intFromPtr(self))) {
            log("Input.deinit: this handle has already been released; the release is ignored\n", .{});
            return;
        }
        ceilings.releaseSlot(&live_inputs);
        self.mutex.lockUncancelable(io);
        self.is_initialized = false;
        self.mutex.unlock(io);
        if (ma.ma_device_stop(&self.device) != ma.MA_SUCCESS) {
            log("Input.deinit: ma_device_stop failed; the device is uninitialized anyway so capture does not outlive the handle\n", .{});
        }
        ma.ma_device_uninit(&self.device);
        self.buffer.deinit(self.allocator);
        self.snapshot.deinit(self.allocator);
        self.allocator.destroy(self);
    }

    pub fn start(self: *Input) void {
        if (!self.is_initialized) return;
        // A repeat start is the same operation: calling ma_device_start on
        // a running capture device is at best wasted work and at worst a
        // device error that would flip state back to stopped. The API layer
        // already no-ops an in-state request; this guard keeps the engine
        // entry itself safe for direct callers and concurrent duplicates.
        if (@atomicLoad(i32, &self.state, .acquire) != 0) return;
        // Report "recording" only if the device started, else getInfo hands
        // out an empty buffer while state claims live capture.
        if (ma.ma_device_start(&self.device) == ma.MA_SUCCESS) {
            @atomicStore(i32, &self.state, 1, .release);
        } else {
            log("Input.start: ma_device_start failed; capture stays stopped\n", .{});
        }
    }

    pub fn stop(self: *Input) void {
        if (!self.is_initialized) return;
        if (@atomicLoad(i32, &self.state, .acquire) == 0) return;
        // Store stopped only if the device stopped, as start() does in
        // mirror: a failed stop leaves capture running, and reporting 0
        // would wedge AIL_set_input_state's already-in-state no-op so the
        // stop is never retried.
        if (ma.ma_device_stop(&self.device) == ma.MA_SUCCESS) {
            @atomicStore(i32, &self.state, 0, .release);
        } else {
            log("Input.stop: ma_device_stop failed; capture stays recording\n", .{});
        }
    }

    fn captureCallback(pDevice: ?*ma.ma_device, pOutput: ?*anyopaque, pInput: ?*const anyopaque, frameCount: ma.ma_uint32) callconv(.c) void {
        _ = pOutput;
        const self: *Input = @ptrCast(@alignCast(pDevice.?.pUserData));
        const in_ptr: [*]const u8 = @ptrCast(pInput.?);
        const bytes_per_frame = self.channels * (self.bits / 8);
        const byte_count: usize = @as(usize, frameCount) * bytes_per_frame;
        // Truncate incoming chunks larger than the ring capacity (keep the tail).
        const incoming = if (byte_count > self.max_buffer_bytes)
            in_ptr[(byte_count - self.max_buffer_bytes)..byte_count]
        else
            in_ptr[0..byte_count];

        // A contended lock drops the chunk: this is the audio thread, where
        // blocking or logging per drop is its own outage.
        if (!self.mutex.tryLock()) return;
        defer self.mutex.unlock(io);

        // Keep the newest max_buffer_bytes: drop from the front, or clear
        // outright when the incoming chunk alone fills the ring.
        if (self.buffer.items.len + incoming.len > self.max_buffer_bytes) {
            const overflow = (self.buffer.items.len + incoming.len) - self.max_buffer_bytes;
            if (overflow >= self.buffer.items.len) {
                self.buffer.clearRetainingCapacity();
            } else {
                // Overlapping forward move: memmove is the copy the
                // compiler may inline as one wide overlapping-safe shift;
                // copyForwards spells the byte loop out per byte here.
                const keep = self.buffer.items.len - overflow;
                @memmove(self.buffer.items[0..keep], self.buffer.items[overflow..][0..keep]);
                self.buffer.items.len -= overflow;
            }
        }
        // Never allocate on the audio thread: a chunk that would exceed the
        // pre-allocation is dropped.
        if (self.buffer.capacity >= self.buffer.items.len + incoming.len) {
            self.buffer.appendSliceAssumeCapacity(incoming);
        }
    }

    pub fn getInfo(self: *Input) u32 {
        self.mutex.lockUncancelable(io);
        // Swap buffer and snapshot under the lock: O(1), no copy.
        const tmp = self.snapshot;
        self.snapshot = self.buffer;
        self.buffer = tmp;
        self.buffer.clearRetainingCapacity();
        self.mutex.unlock(io);
        const bytes_per_frame = self.channels * (self.bits / 8);
        if (bytes_per_frame == 0) return 0;
        // Divide in usize (floor: a partial frame counts as none, as in
        // captureCallback) and saturate, rather than narrow bytes to u32 first
        // (a 4 GiB+ ring on 64-bit panics in Debug, wraps in ReleaseFast).
        // `items.len` is already bounded by `max_buffer_bytes` (init,
        // captureCallback); saturation guards a callback that outran a
        // reconfigured device rate.
        const frames = self.snapshot.items.len / bytes_per_frame;
        return @intCast(@min(frames, std.math.maxInt(u32)));
    }
};
