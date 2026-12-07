//! Low-pass filter node attached to digital samples and drivers.

const std = @import("std");
const root = @import("../root.zig");
const ma = root.ma;
const log = root.log;

/// Fallback ceiling for the low-pass cutoff when the engine rate is unusable.
const DEFAULT_CUTOFF_HZ: f64 = 22050.0;

/// Name the built-in low-pass filter enumerates itself under. Owned here,
/// beside the Filter it names, so the v6 enumeration (api/filter.zig) and
/// the v7 by-name lookup (api/v7.zig) both read it through root instead of
/// one api module reaching into a sibling.
pub const builtin_filter_name: [*:0]const u8 = "OpenMiles Low-Pass Filter";

/// MSS Filter handle backed by miniaudio's ma_lpf_node for low-pass filtering.
/// Filters are created via AIL_open_filter and attached to samples via
/// AIL_set_sample_filter (not exported by any build; see never_export in
/// main.zig). When attached, the sample's audio routes through the filter
/// node before reaching the engine endpoint.
pub const Filter = struct {
    provider: *root.Provider,
    driver: *root.DigitalDriver,
    allocator: std.mem.Allocator,
    lpf_node: ma.ma_lpf_node,
    lpf_initialized: bool = false,
    cutoff_frequency: f64 = DEFAULT_CUTOFF_HZ, // Hz; initLpfNode replaces this with the driver Nyquist
    order: u32 = 2, // 2nd-order = 12dB/octave rolloff
    attached_samples: std.ArrayListUnmanaged(*root.Sample),

    /// If true, this filter is being torn down as part of DigitalDriver.deinit.
    /// In that path we skip updating the driver's filters list (which is being
    /// cleared anyway) and avoid touching the engine (already uninit'd).
    driver_is_dead: bool = false,

    pub fn init(provider: *root.Provider, driver: *root.DigitalDriver) !*Filter {
        const self = try driver.allocator.create(Filter);
        self.* = .{
            .provider = provider,
            .driver = driver,
            .allocator = driver.allocator,
            .lpf_node = undefined,
            .attached_samples = .empty,
        };
        errdefer driver.allocator.destroy(self);
        try self.initLpfNode();
        errdefer ma.ma_lpf_node_uninit(&self.lpf_node, null);
        try driver.filters.append(driver.allocator, self);
        return self;
    }

    fn initLpfNode(self: *Filter) !void {
        const sample_rate = self.driver.engine_sample_rate;
        const channels = self.driver.engine_channels;
        // "Fully open" is the device's Nyquist, not a fixed 22050 Hz: MSS's
        // normalized 1.0 maps to cutoff * Nyquist (Sample.setLowPassNormalized),
        // so the untouched filter has to sit at the driver's Nyquist to make a
        // normalized cutoff of 1.0 mean "no filtering" on any sample rate.
        self.cutoff_frequency = @as(f64, @floatFromInt(@max(sample_rate, 2))) / 2.0;
        const config = ma.ma_lpf_node_config_init(channels, sample_rate, self.cutoff_frequency, self.order);
        const result = ma.ma_lpf_node_init(
            @ptrCast(&self.driver.engine),
            &config,
            null,
            &self.lpf_node,
        );
        if (result != ma.MA_SUCCESS) {
            log("Filter.initLpfNode failed: {d} ({s})\n", .{ result, root.maResultDescription(result) });
            return error.FilterInitFailed;
        }
        // Connect filter output to the engine endpoint
        const attach_result = ma.ma_node_attach_output_bus(
            @ptrCast(&self.lpf_node),
            0,
            ma.ma_engine_get_endpoint(&self.driver.engine),
            0,
        );
        if (attach_result != ma.MA_SUCCESS) {
            log("Filter: failed to attach to endpoint: {d} ({s})\n", .{ attach_result, root.maResultDescription(attach_result) });
            ma.ma_lpf_node_uninit(&self.lpf_node, null);
            return error.FilterAttachFailed;
        }
        self.lpf_initialized = true;
    }

    pub fn deinit(self: *Filter) void {
        // Unregister from driver's filter list so DigitalDriver.deinit doesn't
        // try to free us again. Skip if driver_is_dead (driver is already
        // iterating its filters list and will free us directly).
        if (!self.driver_is_dead) root.removeFirst(&self.driver.filters, self);
        // Clear each attached sample's back-reference so they don't dangle.
        // Only re-route through the engine endpoint if the driver is still alive.
        for (self.attached_samples.items) |sample| {
            sample.attached_filter = null;
            if (!self.driver_is_dead and sample.is_initialized) {
                _ = ma.ma_node_attach_output_bus(
                    @ptrCast(&sample.sound),
                    0,
                    ma.ma_engine_get_endpoint(&self.driver.engine),
                    0,
                );
            }
        }
        self.attached_samples.deinit(self.allocator);
        if (self.lpf_initialized) {
            if (!self.driver_is_dead) {
                _ = ma.ma_node_detach_output_bus(@ptrCast(&self.lpf_node), 0);
            }
            ma.ma_lpf_node_uninit(&self.lpf_node, null);
        }
        self.allocator.destroy(self);
    }

    /// Attach a sample's audio output to route through this filter.
    pub fn attachSample(self: *Filter, sample: *root.Sample) void {
        if (!self.lpf_initialized or !sample.is_initialized) return;
        if (sample.attached_filter == self) return;
        // If attached to a different filter, detach from that one first so
        // the attached_samples lists stay consistent. A detach that could
        // not reroute keeps the sample on the old filter; attaching it here
        // too would leave its single output bus torn between two nodes and
        // both tracking lists claiming it.
        if (sample.attached_filter) |prev| {
            if (prev != self and !prev.detachSample(sample)) {
                log("Filter.attachSample: sample stays on its previous filter; detach failed, attachment refused\n", .{});
                return;
            }
        }
        const result = ma.ma_node_attach_output_bus(
            @ptrCast(&sample.sound),
            0,
            @ptrCast(&self.lpf_node),
            0,
        );
        if (result != ma.MA_SUCCESS) {
            log("Filter.attachSample failed: {d} ({s})\n", .{ result, root.maResultDescription(result) });
            return;
        }
        // Track the sample for cleanup BEFORE setting the back-reference: if the
        // tracking append fails, an attached_filter left pointing at this filter
        // would dangle once this Filter is deinit'd (Sample.deinit calls
        // attached_filter.detachSample). Also undo the audio re-route so the
        // sample never feeds a filter node that no longer knows about it.
        self.attached_samples.append(self.allocator, sample) catch |err| {
            log("Filter.attachSample: failed to track sample ({any})\n", .{err});
            _ = ma.ma_node_attach_output_bus(
                @ptrCast(&sample.sound),
                0,
                ma.ma_engine_get_endpoint(&self.driver.engine),
                0,
            );
            return;
        };
        sample.attached_filter = self;
    }

    /// Detach a sample from this filter, routing it back to the engine endpoint.
    pub fn detachSample(self: *Filter, sample: *root.Sample) bool {
        if (sample.is_initialized) {
            const attach = ma.ma_node_attach_output_bus(
                @ptrCast(&sample.sound),
                0,
                ma.ma_engine_get_endpoint(&self.driver.engine),
                0,
            );
            if (attach != ma.MA_SUCCESS) {
                // Keep the back-reference and tracking entry: the sample
                // still feeds this filter, so reporting it detached would
                // free this node out from under a live sound (Sample
                // removeReverb keeps its node on the same failure) and a
                // later deinit would re-route it again.
                log("Filter.detachSample: reattaching the sample to the endpoint failed ({d}: {s}); it stays attached to this filter\n", .{ attach, root.maResultDescription(attach) });
                return false;
            }
        }
        sample.attached_filter = null;
        root.removeFirst(&self.attached_samples, sample);
        return true;
    }

    /// Set the low-pass cutoff frequency in Hz and reinitialize the filter.
    pub fn setCutoff(self: *Filter, frequency: f64) void {
        // MSS's low-pass cutoff is a normalized 0..1 value (1.0 = fully open) and
        // Sample.setLowPassNormalized converts it with cutoff * Nyquist, so the
        // ceiling has to be the live engine rate's Nyquist: a fixed 22.05 kHz cap
        // clipped every cutoff above 0.919 on a 48 kHz (or higher) driver.
        // A zero or negative rate (uninitialized engine) falls back to that same
        // 22.05 kHz so the clamp still has a finite bound.
        const engine_rate = self.driver.engine_sample_rate;
        const nyquist: f64 = if (engine_rate > 0)
            @as(f64, @floatFromInt(engine_rate)) / 2.0
        else
            DEFAULT_CUTOFF_HZ;
        const clamped = if (std.math.isNan(frequency)) 1000.0 else @max(20.0, @min(frequency, nyquist));
        if (clamped == self.cutoff_frequency) return;
        const previous = self.cutoff_frequency;
        self.cutoff_frequency = clamped;
        if (self.reinitLpf()) |result| {
            log("Filter.setCutoff: the LPF node rejected {d} Hz ({d}); the filter keeps {d} Hz\n", .{ clamped, result, previous });
            self.cutoff_frequency = previous;
        }
    }

    /// Rebuild the LPF node from the current cutoff and order. Both setters go
    /// through here so changing either one takes effect. A node that refuses
    /// the new config is left as it was and its result returned, because the
    /// setters above report what the filter is doing and cannot say so for a
    /// rewire that did not happen. Null when the node took the config, or when
    /// there is no node yet to take it.
    fn reinitLpf(self: *Filter) ?ma.ma_result {
        if (!self.lpf_initialized) return null;
        const engine_rate = self.driver.engine_sample_rate;
        const channels = self.driver.engine_channels;
        const config = ma.ma_lpf_config_init(
            ma.ma_format_f32,
            channels,
            engine_rate,
            self.cutoff_frequency,
            self.order,
        );
        const result = ma.ma_lpf_node_reinit(&config, &self.lpf_node);
        return if (result == ma.MA_SUCCESS) null else result;
    }

    /// Rebuild the LPF node from the current cutoff and order, keeping the
    /// cutoff. miniaudio's ma_lpf_node_reinit refuses a change of filter order
    /// (the sub-filter counts are fixed when the node is created, so a reinit
    /// with different ones returns MA_INVALID_OPERATION), which is why an
    /// order change cannot go through reinitLpf. Null when the node took the
    /// config, or when there is no node yet to take it.
    fn rebuildLpfNode(self: *Filter) ?ma.ma_result {
        if (!self.lpf_initialized) return null;
        const engine_rate = self.driver.engine_sample_rate;
        const channels = self.driver.engine_channels;
        ma.ma_lpf_node_uninit(&self.lpf_node, null);
        self.lpf_initialized = false;
        const config = ma.ma_lpf_node_config_init(channels, engine_rate, self.cutoff_frequency, self.order);
        const result = ma.ma_lpf_node_init(@ptrCast(&self.driver.engine), &config, null, &self.lpf_node);
        if (result != ma.MA_SUCCESS) return result;
        const attach = ma.ma_node_attach_output_bus(
            @ptrCast(&self.lpf_node),
            0,
            ma.ma_engine_get_endpoint(&self.driver.engine),
            0,
        );
        if (attach != ma.MA_SUCCESS) {
            ma.ma_lpf_node_uninit(&self.lpf_node, null);
            return attach;
        }
        self.lpf_initialized = true;
        // A sample's output bus pointed at the node that just went away, so
        // every attached sample is re-pointed at its replacement. One that
        // cannot be re-pointed keeps feeding the uninit'd node: routing it
        // back to the engine keeps it audible and makes the loss visible in
        // the log instead of silence reported as a successful rebuild.
        for (self.attached_samples.items) |sample| {
            const repoint = ma.ma_node_attach_output_bus(@ptrCast(&sample.sound), 0, @ptrCast(&self.lpf_node), 0);
            if (repoint != ma.MA_SUCCESS) {
                log("Filter.rebuildLpfNode: re-pointing a sample at the rebuilt node failed ({d}: {s}); it is rerouted to the engine endpoint\n", .{ repoint, root.maResultDescription(repoint) });
                _ = ma.ma_node_attach_output_bus(@ptrCast(&sample.sound), 0, ma.ma_engine_get_endpoint(&self.driver.engine), 0);
            }
        }
        return null;
    }

    /// Set a named attribute. Supported: "Cutoff" (Hz), "Order" (1-4).
    pub fn setAttribute(self: *Filter, name: []const u8, value: f32) void {
        if (std.ascii.eqlIgnoreCase(name, "cutoff")) {
            self.setCutoff(@floatCast(value));
        } else if (std.ascii.eqlIgnoreCase(name, "order")) {
            // Guard NaN (which would slip past @max/@min and panic @intFromFloat).
            const v: f32 = if (std.math.isNan(value)) 1.0 else @max(1.0, @min(value, 4.0));
            const new_order: u32 = @intFromFloat(v);
            if (new_order != self.order) {
                const previous = self.order;
                self.order = new_order;
                if (self.rebuildLpfNode()) |result| {
                    log("Filter.setAttribute: the LPF node rejected order {d} ({d}); the filter keeps order {d}\n", .{ new_order, result, previous });
                    self.order = previous;
                    if (self.rebuildLpfNode()) |restore| {
                        // The restore rebuild destroyed the working node and
                        // could not replace it: the filter is now dead while
                        // order/cutoff claim otherwise. Say so; leaving
                        // lpf_initialized false is what keeps a later attach
                        // from routing samples into the gone node.
                        log("Filter.setAttribute: restoring order {d} also failed ({d}: {s}); the filter node is gone and its samples are rerouted to the engine endpoint\n", .{ previous, restore, root.maResultDescription(restore) });
                        for (self.attached_samples.items) |sample| {
                            _ = ma.ma_node_attach_output_bus(@ptrCast(&sample.sound), 0, ma.ma_engine_get_endpoint(&self.driver.engine), 0);
                            sample.attached_filter = null;
                        }
                        self.attached_samples.clearRetainingCapacity();
                    }
                }
            }
        } else {
            log("Filter.setAttribute: unknown attribute '{s}'\n", .{name});
        }
    }

    /// True when `name` names a property this filter actually carries
    /// ("Cutoff" / "Order", case-insensitively, as get/set match them).
    /// The v7+ *_property entry points need this to tell a miss from a
    /// value that reads as 0: getAttribute alone answers 0 for both.
    pub fn hasAttribute(_: *const Filter, name: []const u8) bool {
        return std.ascii.eqlIgnoreCase(name, "cutoff") or std.ascii.eqlIgnoreCase(name, "order");
    }

    /// Get a named attribute value. Returns 0 for unknown attributes.
    pub fn getAttribute(self: *const Filter, name: []const u8) f32 {
        if (std.ascii.eqlIgnoreCase(name, "cutoff")) {
            return @floatCast(self.cutoff_frequency);
        } else if (std.ascii.eqlIgnoreCase(name, "order")) {
            return @floatFromInt(self.order);
        }
        return 0;
    }
};
