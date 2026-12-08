//! Audio capture device over a miniaudio capture-mode ma_device.

const std = @import("std");
const root = @import("../root.zig");
const ma = root.ma;
const log = root.log;
const io = root.io;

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
    // Snapshot of the buffer handed to getInfo(). Lives until the next getInfo()
    // call so the caller's returned pointer remains valid even while capture continues.
    snapshot: std.ArrayListUnmanaged(u8) = .empty,

    pub fn init(allocator: std.mem.Allocator) !*Input {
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
            log("Input.init: ma_device_init failed: {d} ({s})\n", .{ result, root.maResultDescription(result) });
            allocator.destroy(self);
            return error.CaptureDeviceInitFailed;
        }
        self.is_initialized = true;
        // The backend is free to hand back a device that runs at a different
        // rate than the one requested (WASAPI shared mode adopts the device mix
        // format, ALSA follows the hardware); ma_device_init writes the rate it
        // settled on into the device. Everything below, and every AIL_input_info
        // field derived from it, has to describe the rate the bytes actually
        // arrive at, or the app resamples by the ratio of the two without ever
        // being told. Fall back to the request if the backend reported nothing.
        self.sample_rate = if (self.device.sampleRate != 0) self.device.sampleRate else config.sampleRate;
        self.max_buffer_bytes = @as(usize, self.sample_rate) * self.channels * (self.bits / 8);
        // Pre-allocate both buffers so the audio-thread callback never hits the
        // allocator. getInfo swaps the two, so each one is at some point the
        // capture target: a buffer that failed to pre-allocate has no capacity
        // and silently drops every chunk until the process exits. That is a
        // capture device that can never capture, so fail the open instead.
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
        return self;
    }

    pub fn deinit(self: *Input) void {
        if (self.is_initialized) {
            _ = ma.ma_device_stop(&self.device);
            ma.ma_device_uninit(&self.device);
        }
        self.buffer.deinit(self.allocator);
        self.snapshot.deinit(self.allocator);
        self.allocator.destroy(self);
    }

    pub fn start(self: *Input) void {
        if (!self.is_initialized) return;
        // Only report "recording" if the device actually started; otherwise
        // getInfo would hand the app an empty buffer while state claimed live
        // capture.
        if (ma.ma_device_start(&self.device) == ma.MA_SUCCESS) {
            @atomicStore(i32, &self.state, 1, .release);
        } else {
            log("Input.start: ma_device_start failed; capture stays stopped\n", .{});
        }
    }

    pub fn stop(self: *Input) void {
        if (!self.is_initialized) return;
        if (ma.ma_device_stop(&self.device) != ma.MA_SUCCESS) {
            log("Input.stop: ma_device_stop failed\n", .{});
        }
        @atomicStore(i32, &self.state, 0, .release);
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
                std.mem.copyForwards(u8, self.buffer.items[0..], self.buffer.items[overflow..]);
                self.buffer.items.len -= overflow;
            }
        }
        // Never allocate on the audio thread: a chunk arriving after the
        // consumer drained the ring past its pre-allocation is dropped.
        if (self.buffer.capacity >= self.buffer.items.len + incoming.len) {
            self.buffer.appendSliceAssumeCapacity(incoming);
        }
    }

    pub fn getInfo(self: *Input) u32 {
        self.mutex.lockUncancelable(io);
        // Swap buffer and snapshot under the lock — O(1) instead of copying.
        const tmp = self.snapshot;
        self.snapshot = self.buffer;
        self.buffer = tmp;
        self.buffer.clearRetainingCapacity();
        self.mutex.unlock(io);
        const bytes_per_frame = self.channels * (self.bits / 8);
        if (bytes_per_frame == 0) return 0;
        // Divide in usize (floor division: a trailing partial frame counts as
        // no frame, as in captureCallback's accounting) and saturate the
        // result, instead of narrowing the byte count to u32 first: a ring
        // past 4 GiB on the 64-bit target panicked in Debug / wrapped in
        // ReleaseFast before the division could bring it back in range.
        // `items.len` is already bounded by `max_buffer_bytes` (see init and
        // captureCallback), so the saturation is belt-and-braces for a
        // callback that outran a reconfigured device rate.
        const frames = self.snapshot.items.len / bytes_per_frame;
        return @intCast(@min(frames, std.math.maxInt(u32)));
    }
};
