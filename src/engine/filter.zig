//! Low-pass filter node attached to digital samples and drivers.

const std = @import("std");
// Sibling types taken from their owners, not the root hub: root
// re-exports them and imports this file back, so hub names are the cycle.
const digital = @import("digital.zig");
const provider_mod = @import("../rib/provider.zig");
const ma = @import("ma_c");
const log = @import("../utils/logger.zig").log;
const maResultDescription = @import("../utils/ma_result.zig").maResultDescription;
const removeFirst = @import("../utils/list.zig").removeFirst;
const indexOfFirst = @import("../utils/list.zig").indexOfFirst;
const handle_registry = @import("../utils/handle_registry.zig");
const textkey = @import("../utils/textkey.zig");
const io: std.Io = std.Io.Threaded.global_single_threaded.io();

/// Fallback ceiling for the low-pass cutoff when the engine rate is unusable.
const DEFAULT_CUTOFF_HZ: f64 = 22050.0;

/// Most open filters per driver. Each holds a live node in the engine
/// graph until closed, so the count is capped like the sample lists.
pub const max_open_filters: usize = 64;

/// Name the built-in low-pass filter enumerates under. Owned here so the v6
/// enumeration (api/filter.zig) and v7 by-name lookup (api/v7.zig) read it
/// through root, not from a sibling api module.
pub const builtin_filter_name: [*:0]const u8 = "OpenMiles Low-Pass Filter";

/// The sample downstream target with its filter back-reference cleared,
/// so outputTarget skips the (dying or detaching) filter; the reference
/// is restored before returning. Callers hold attached_mutex.
fn targetExcludingFilter(sample: *digital.Sample) ?*ma.ma_node {
    const saved = sample.attached_filter;
    sample.attached_filter = null;
    defer sample.attached_filter = saved;
    return sample.outputTarget();
}

/// MSS Filter handle backed by miniaudio's ma_lpf_node. Created via
/// AIL_open_filter, attached via AIL_set_sample_filter (exported by no build;
/// see never_export in main.zig). An attached sample routes through the
/// filter node before the engine endpoint.
pub const Filter = struct {
    provider: *provider_mod.Provider,
    driver: *digital.DigitalDriver,
    allocator: std.mem.Allocator,
    lpf_node: ma.ma_lpf_node,
    lpf_initialized: bool = false,
    cutoff_frequency: f64 = DEFAULT_CUTOFF_HZ, // Hz; initLpfNode replaces this with the driver Nyquist
    order: u32 = 2, // 2nd-order = 12dB/octave rolloff
    attached_samples: std.ArrayListUnmanaged(*digital.Sample),
    // Guards attached_samples and every Sample.attached_filter write: attach
    // and detach run on game/timer threads (AIL_set_sample_filter,
    // Sample.deinit) while deinit walks and frees the list, so an unlocked
    // detach during that walk swap-removes under the iterator and frees the
    // buffer it reads. Held across the ma_node_attach calls below (miniaudio
    // locking only, no user callbacks); attachSample detaches from the
    // previous filter (taking and releasing that filter's mutex) before
    // taking this one, so two filters cannot invert it.
    attached_mutex: std.Io.Mutex = .init,
    // Guards cutoff_frequency/order/lpf_initialized: setAttribute and
    // getAttribute run on any game thread against the same filter, and the
    // pair is read-modify-written (check, set, reinit, restore on failure),
    // so unlocked setters interleave into a wrong node config and a torn
    // f64 cutoff on 32-bit. Serializes the whole sequence and the getter
    // reads into one consistent pair. Held outside attached_mutex in the
    // re-point walks (config outermost, attached inner); attachSample
    // takes attached_mutex alone, so no lock-order cycle forms.
    config_mutex: std.Io.Mutex = .init,

    /// Set while torn down by DigitalDriver.deinit: skip the driver's filters
    /// list (being cleared) and the engine (already uninit'd).
    driver_is_dead: bool = false,

    pub fn init(provider: *provider_mod.Provider, driver: *digital.DigitalDriver) !*Filter {
        // Ceiling pre-check under the lock: an unlocked len read races a
        // concurrent append reallocating the list.
        driver.registry_mutex.lockUncancelable(io);
        const at_cap = driver.filters.items.len >= max_open_filters;
        const count = driver.filters.items.len;
        driver.registry_mutex.unlock(io);
        if (at_cap) {
            log("Filter.init: {d} filters are already open on this driver (the ceiling); no filter was created\n", .{count});
            return error.TooManyFilters;
        }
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
        // Membership under the driver's registry_mutex (filterForProvider
        // walks this list; the driver drain in deinit takes the same lock).
        // Re-check the ceiling there: two racing inits past the pre-check
        // must not both take the last slot.
        driver.registry_mutex.lockUncancelable(io);
        if (driver.filters.items.len >= max_open_filters) {
            const cap_count = driver.filters.items.len;
            driver.registry_mutex.unlock(io);
            // The errdefers above uninit the node and destroy the handle;
            // freeing here too would double-free both.
            log("Filter.init: {d} filters are already open on this driver (the ceiling); no filter was created\n", .{cap_count});
            return error.TooManyFilters;
        }
        driver.filters.append(driver.allocator, self) catch |err| {
            driver.registry_mutex.unlock(io);
            return err;
        };
        driver.registry_mutex.unlock(io);
        handle_registry.trackLiveHandle(.filter, @intFromPtr(self));
        return self;
    }

    fn initLpfNode(self: *Filter) !void {
        const sample_rate = self.driver.engine_sample_rate;
        const channels = self.driver.engine_channels;
        // "Fully open" is the driver's Nyquist, not a fixed 22050 Hz: MSS's
        // normalized 1.0 maps to cutoff * Nyquist (Sample.setLowPassNormalized),
        // so 1.0 means "no filtering" at any sample rate.
        self.cutoff_frequency = @as(f64, @floatFromInt(@max(sample_rate, 2))) / 2.0;
        const config = ma.ma_lpf_node_config_init(channels, sample_rate, self.cutoff_frequency, self.order);
        const result = ma.ma_lpf_node_init(
            @ptrCast(&self.driver.engine),
            &config,
            null,
            &self.lpf_node,
        );
        if (result != ma.MA_SUCCESS) {
            log("Filter.initLpfNode failed: {d} ({s})\n", .{ result, maResultDescription(result) });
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
            log("Filter: failed to attach to endpoint: {d} ({s})\n", .{ attach_result, maResultDescription(attach_result) });
            ma.ma_lpf_node_uninit(&self.lpf_node, null);
            return error.FilterAttachFailed;
        }
        self.lpf_initialized = true;
    }

    pub fn deinit(self: *Filter) void {
        // Unregister so DigitalDriver.deinit doesn't free us again. Skip
        // if driver_is_dead (the driver is iterating its list and frees
        // us). Claim by address first, touching no field, as Sample.deinit
        // does: a repeat release names freed memory.
        if (!handle_registry.claimHandleRelease(.filter, @intFromPtr(self))) {
            log("Filter.deinit: this handle has already been released; the release is ignored\n", .{});
            return;
        }
        if (!self.driver_is_dead) {
            self.driver.registry_mutex.lockUncancelable(io);
            defer self.driver.registry_mutex.unlock(io);
            removeFirst(&self.driver.filters, self);
        }
        // Clear attached samples' back-references; re-route to the engine
        // endpoint only if the driver is alive. Under attached_mutex: a
        // concurrent detach (Sample.deinit on another thread) must not
        // swap-remove from the list this walk reads, nor free its buffer.
        self.attached_mutex.lockUncancelable(io);
        for (self.attached_samples.items) |sample| {
            sample.attached_filter = null;
            if (!self.driver_is_dead and sample.is_initialized) {
                // Route the sample's source (its built-in low-pass when one
                // is installed) onward, so tearing this filter down does not
                // silently drop the sample's cutoff.
                const reroute = ma.ma_node_attach_output_bus(
                    sample.outputSource(),
                    0,
                    sample.outputTarget(),
                    0,
                );
                if (reroute != ma.MA_SUCCESS) {
                    // The node is uninit'd below, so a sample still wired to
                    // it dangles; name it instead of freeing under silence.
                    log("Filter.deinit: reattaching sample {*} to the engine endpoint failed ({d}: {s}); the sample stays wired to the filter being torn down\n", .{ sample, reroute, maResultDescription(reroute) });
                }
            }
        }
        self.attached_samples.deinit(self.allocator);
        if (self.lpf_initialized) {
            if (!self.driver_is_dead) {
                _ = ma.ma_node_detach_output_bus(@ptrCast(&self.lpf_node), 0);
            }
            ma.ma_lpf_node_uninit(&self.lpf_node, null);
        }
        // Explicit unlock, not defer: the defers would run after destroy(self)
        // and touch the freed mutex word.
        self.attached_mutex.unlock(io);
        self.allocator.destroy(self);
    }

    /// Attach a sample's audio output to route through this filter.
    pub fn attachSample(self: *Filter, sample: *digital.Sample) void {
        if (!self.lpf_initialized or !sample.is_initialized) return;
        if (sample.attached_filter == self) return;
        // Detach from a different filter first so attached_samples lists stay
        // consistent. A detach that could not reroute keeps the sample on the
        // old filter; attaching here too would split its single output bus
        // between two nodes, both lists claiming it.
        if (sample.attached_filter) |prev| {
            if (prev != self and !prev.detachSample(sample)) {
                log("Filter.attachSample: sample stays on its previous filter; detach failed, attachment refused\n", .{});
                return;
            }
        }
        // Lock only self from here: detaching the previous filter above took
        // that filter's mutex on its own, so two attaches crossing between
        // two filters cannot invert (each would hold its own and wait for
        // the other's). The re-checks under the lock refuse a race another
        // thread won while this call was detaching.
        self.attached_mutex.lockUncancelable(io);
        defer self.attached_mutex.unlock(io);
        if (sample.attached_filter == self) return;
        if (sample.attached_filter != null) {
            log("Filter.attachSample: sample was attached to another filter concurrently; this attachment is refused\n", .{});
            return;
        }
        // Attach the sample's source (its built-in low-pass when installed)
        // so the attached filter composes after it instead of replacing it.
        const result = ma.ma_node_attach_output_bus(
            sample.outputSource(),
            0,
            @ptrCast(&self.lpf_node.baseNode),
            0,
        );
        if (result != ma.MA_SUCCESS) {
            log("Filter.attachSample failed: {d} ({s})\n", .{ result, maResultDescription(result) });
            return;
        }
        // Track the sample BEFORE setting the back-reference: if the append
        // fails, attached_filter would dangle once this Filter is deinit'd
        // (Sample.deinit calls attached_filter.detachSample). Also undo the
        // re-route so the sample never feeds a node that does not track it.
        self.attached_samples.append(self.allocator, sample) catch |err| {
            log("Filter.attachSample: failed to track sample ({any})\n", .{err});
            const target = targetExcludingFilter(sample);
            const reroute = ma.ma_node_attach_output_bus(
                sample.outputSource(),
                0,
                target,
                0,
            );
            if (reroute != ma.MA_SUCCESS) {
                log("Filter.attachSample: rerouting the untracked sample {*} to the engine endpoint failed ({d}: {s}); it still feeds this filter without tracking\n", .{ sample, reroute, maResultDescription(reroute) });
            }
            return;
        };
        sample.attached_filter = self;
    }

    /// Detach a sample from this filter, routing its source (the built-in
    /// low-pass when installed, else the sound) to its next target.
    pub fn detachSample(self: *Filter, sample: *digital.Sample) bool {
        self.attached_mutex.lockUncancelable(io);
        defer self.attached_mutex.unlock(io);
        // Not tracked here: already detached, or since moved to another
        // filter (whose attach already detached it from this one). A repeat
        // detach must leave that attachment alone: rerouting here would
        // steal the sample from its current filter and clearing the
        // back-reference would leave that filter tracking a sample it no
        // longer names, freed without its routing restored.
        // One scan finds the entry; the unlink below reuses its index
        // instead of rescanning the list inside removeFirst.
        const tracked_idx = indexOfFirst(&self.attached_samples, sample) orelse return true;
        if (sample.is_initialized) {
            // Target excludes this filter (outputTarget would return it
            // while the back-reference is still set).
            const target = targetExcludingFilter(sample);
            const attach = ma.ma_node_attach_output_bus(
                sample.outputSource(),
                0,
                target,
                0,
            );
            if (attach != ma.MA_SUCCESS) {
                // Keep the back-reference and tracking entry: the sample
                // still feeds this filter, so reporting it detached would
                // free the node under a live sound (Sample removeReverb keeps
                // its node on the same failure) and a later deinit would
                // re-route it again.
                log("Filter.detachSample: reattaching the sample to the endpoint failed ({d}: {s}); it stays attached to this filter\n", .{ attach, maResultDescription(attach) });
                return false;
            }
        }
        sample.attached_filter = null;
        _ = self.attached_samples.swapRemove(tracked_idx);
        return true;
    }

    /// Set the low-pass cutoff frequency in Hz and reinitialize the filter.
    pub fn setCutoff(self: *Filter, frequency: f64) void {
        self.config_mutex.lockUncancelable(io);
        defer self.config_mutex.unlock(io);
        self.setCutoffLocked(frequency);
    }

    fn setCutoffLocked(self: *Filter, frequency: f64) void {
        // MSS's cutoff is normalized 0..1 (1.0 = fully open), converted by
        // Sample.setLowPassNormalized as cutoff * Nyquist, so the ceiling is the
        // live engine rate's Nyquist (a fixed 22.05 kHz cap clips cutoffs above
        // 0.919 at 48 kHz+). A zero or negative rate (uninitialized engine)
        // falls back to 22.05 kHz so the clamp stays finite.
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

    /// Rebuild the LPF node from the current cutoff and order (both setters
    /// use this). A node refusing the config is left as it was and the result
    /// returned, so the setters can report what the filter actually does. Null
    /// when the node took the config or no node exists yet.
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
    /// cutoff. ma_lpf_node_reinit refuses an order change (sub-filter counts
    /// are fixed at creation; it returns MA_INVALID_OPERATION), so order
    /// changes cannot use reinitLpf. Null when the node took the config or no
    /// node exists yet.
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
        // Re-point every attached sample from the old node to the new one. One
        // that cannot be re-pointed would feed the uninit'd node; routing it
        // to the engine keeps it audible and logs the loss instead of
        // reporting silence as a successful rebuild. Under attached_mutex,
        // as deinit's walk: a concurrent detach must not edit the list
        // mid-walk.
        self.attached_mutex.lockUncancelable(io);
        defer self.attached_mutex.unlock(io);
        for (self.attached_samples.items) |sample| {
            const repoint = ma.ma_node_attach_output_bus(sample.outputSource(), 0, @ptrCast(&self.lpf_node.baseNode), 0);
            if (repoint != ma.MA_SUCCESS) {
                log("Filter.rebuildLpfNode: re-pointing a sample at the rebuilt node failed ({d}: {s}); it is rerouted to the engine endpoint\n", .{ repoint, maResultDescription(repoint) });
                const target = targetExcludingFilter(sample);
                const reroute = ma.ma_node_attach_output_bus(sample.outputSource(), 0, target, 0);
                if (reroute != ma.MA_SUCCESS) {
                    log("Filter.rebuildLpfNode: rerouting sample {*} to the engine endpoint also failed ({d}: {s}); it stays wired to the rebuilt node\n", .{ sample, reroute, maResultDescription(reroute) });
                }
            }
        }
        return null;
    }

    /// Set a named attribute. Supported: "Cutoff" (Hz), "Order" (1-4).
    pub fn setAttribute(self: *Filter, name: []const u8, value: f32) void {
        self.config_mutex.lockUncancelable(io);
        defer self.config_mutex.unlock(io);
        if (textkey.eqlFolded(name, "cutoff")) {
            self.setCutoffLocked(@floatCast(value));
        } else if (textkey.eqlFolded(name, "order")) {
            // Guard NaN (which would slip past @max/@min and panic @intFromFloat).
            // Round, not truncate: the property is an f32, so 2.9 names
            // order 3, not 2 (@intFromFloat alone would floor it).
            const v: f32 = if (std.math.isNan(value)) 1.0 else @max(1.0, @min(value, 4.0));
            const new_order: u32 = @intFromFloat(@round(v));
            if (new_order != self.order) {
                const previous = self.order;
                self.order = new_order;
                if (self.rebuildLpfNode()) |result| {
                    log("Filter.setAttribute: the LPF node rejected order {d} ({d}); the filter keeps order {d}\n", .{ new_order, result, previous });
                    self.order = previous;
                    if (self.rebuildLpfNode()) |restore| {
                        // The restore rebuild destroyed the working node and
                        // could not replace it: the filter is dead though
                        // order/cutoff say otherwise. Log it; lpf_initialized
                        // false keeps a later attach out of the gone node.
                        log("Filter.setAttribute: restoring order {d} also failed ({d}: {s}); the filter node is gone and its samples are rerouted to the engine endpoint\n", .{ previous, restore, maResultDescription(restore) });
                        self.attached_mutex.lockUncancelable(io);
                        defer self.attached_mutex.unlock(io);
                        for (self.attached_samples.items) |sample| {
                            const target = targetExcludingFilter(sample);
                            const reroute = ma.ma_node_attach_output_bus(sample.outputSource(), 0, target, 0);
                            if (reroute != ma.MA_SUCCESS) {
                                log("Filter.setAttribute: rerouting sample {*} to the engine endpoint failed ({d}: {s}); it stays wired to the filter being lost\n", .{ sample, reroute, maResultDescription(reroute) });
                            }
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

    /// True when `name` is a property this filter carries ("Cutoff"/"Order",
    /// case-insensitive like get/set). The v7+ *_property entry points use it
    /// to tell a miss from a 0 value; getAttribute answers 0 for both.
    pub fn hasAttribute(_: *const Filter, name: []const u8) bool {
        return textkey.eqlFolded(name, "cutoff") or textkey.eqlFolded(name, "order");
    }

    /// Get a named attribute value. Returns 0 for unknown attributes.
    pub fn getAttribute(self: *const Filter, name: []const u8) f32 {
        // const-cast only to take the lock: a getter that races a setter's
        // pair update must read one consistent cutoff/order, not a torn
        // f64 or a half-applied order change.
        const mself: *Filter = @alignCast(@constCast(self));
        mself.config_mutex.lockUncancelable(io);
        defer mself.config_mutex.unlock(io);
        if (textkey.eqlFolded(name, "cutoff")) {
            return @floatCast(self.cutoff_frequency);
        } else if (textkey.eqlFolded(name, "order")) {
            return @floatFromInt(self.order);
        }
        return 0;
    }
};
