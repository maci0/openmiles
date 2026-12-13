//! Filter API (MSS v6+). Version gating is per-export in `src/main.zig`;
//! this module is compiled into every build.

const std = @import("std");
const openmiles = @import("openmiles");
const log = openmiles.log;
const DigitalDriver = openmiles.DigitalDriver;
const Sample = openmiles.Sample;
const Provider = openmiles.Provider;
const Filter = openmiles.Filter;

const filter_attr_names = [_][*:0]const u8{ "Cutoff", "Order" };

/// Attribute names are short tokens ("Cutoff", "Obstruction", ...), so a
/// game-supplied name pointer reads bounded, like a RIB plugin's
/// (`boundedPluginString`): `std.mem.span` on an unterminated name scans
/// past the caller's buffer. Null reads as an unknown attribute (0 / no-op),
/// never a matched one. Shared by the attribute entry points in filter,
/// stream, v7, dls and 3d, which all dispatch on these token names.
pub fn boundedAttrName(name: [*:0]const u8) ?[]const u8 {
    return openmiles.boundedPluginString(name, openmiles.max_interface_name_bytes);
}

pub fn AIL_open_filter(provider_opt: ?*Provider, driver_opt: ?*DigitalDriver) callconv(.winapi) ?*anyopaque {
    openmiles.clearLastError();
    const provider = provider_opt orelse {
        openmiles.setLastError("AIL_open_filter: provider is null");
        return null;
    };
    const driver = driver_opt orelse {
        openmiles.setLastError("AIL_open_filter: driver is null");
        return null;
    };
    log("AIL_open_filter(provider={*}, driver={*})\n", .{ provider, driver });
    const filter = Filter.init(provider, driver) catch |err| {
        log("AIL_open_filter(provider={*}): Filter.init failed ({any})\n", .{ provider, err });
        openmiles.setLastError("Failed to open filter");
        return null;
    };
    return @ptrCast(filter);
}
pub fn AIL_close_filter(filter_ptr: *anyopaque) callconv(.winapi) void {
    log("AIL_close_filter(filter={*})\n", .{filter_ptr});
    const filter: *Filter = @ptrCast(@alignCast(filter_ptr));
    filter.deinit();
}
pub fn AIL_set_sample_filter(HSAMPLE_opt: ?*Sample, filter_ptr: *anyopaque, priority: i32) callconv(.winapi) void {
    const HSAMPLE = HSAMPLE_opt orelse return;
    _ = priority;
    log("AIL_set_sample_filter(HSAMPLE={*}, filter={*})\n", .{ HSAMPLE, filter_ptr });
    const filter: *Filter = @ptrCast(@alignCast(filter_ptr));
    filter.attachSample(HSAMPLE);
}
pub fn AIL_filter_attribute(filter_ptr: *anyopaque, name: [*:0]const u8, value: *anyopaque) callconv(.winapi) void {
    const filter: *const Filter = @ptrCast(@alignCast(filter_ptr));
    const name_slice = boundedAttrName(name) orelse "";
    log("AIL_filter_attribute(filter={*}, name={s})\n", .{ filter_ptr, name_slice });
    const out: *f32 = @ptrCast(@alignCast(value));
    out.* = filter.getAttribute(name_slice);
}
pub fn AIL_set_filter_attribute(filter_ptr: *anyopaque, name: [*:0]const u8, value: *anyopaque) callconv(.winapi) void {
    const val: *const f32 = @ptrCast(@alignCast(value));
    const filter: *Filter = @ptrCast(@alignCast(filter_ptr));
    const name_slice = boundedAttrName(name) orelse "";
    log("AIL_set_filter_attribute(filter={*}, name={s}, value={d})\n", .{ filter_ptr, name_slice, val.* });
    filter.setAttribute(name_slice, val.*);
}
// AIL_enumerate_filters(HPROENUM *next, HPROVIDER *dest, C8 **name)
pub fn AIL_enumerate_filters(next: *?*anyopaque, dest: *?*Provider, name: *[*:0]const u8) callconv(.winapi) i32 {
    const idx: usize = openmiles.enumCursorIndex(next.*);
    if (idx == 0) {
        dest.* = openmiles.startupProvider();
        name.* = openmiles.builtin_filter_name;
        next.* = @ptrFromInt(@as(usize, 1));
        return 1;
    }
    next.* = null;
    dest.* = null;
    return 0;
}
pub fn AIL_enumerate_filter_attributes(filter: *anyopaque, next: *?*anyopaque, name: *[*:0]const u8) callconv(.winapi) i32 {
    _ = filter;
    const idx: usize = openmiles.enumCursorIndex(next.*);
    if (idx >= filter_attr_names.len) {
        // MSSENUM contract: the terminal call clears cursor and destination,
        // so a loop following `next` terminates and a caller reading the name
        // before the return value does not get the first attribute back.
        next.* = null;
        name.* = "";
        return 0;
    }
    name.* = filter_attr_names[idx];
    next.* = @ptrFromInt(idx + 1);
    return 1;
}
pub fn AIL_enumerate_filter_sample_attributes(filter: *anyopaque, next: *?*anyopaque, name: *[*:0]const u8) callconv(.winapi) i32 {
    // Same enumeration as the driver-level attributes (shared name table).
    return AIL_enumerate_filter_attributes(filter, next, name);
}
pub fn AIL_filter_sample_attribute(s_opt: ?*Sample, name: [*:0]const u8, val: *anyopaque) callconv(.winapi) void {
    const s = s_opt orelse return;
    const out: *f32 = @ptrCast(@alignCast(val));
    out.* = s.filterAttribute(boundedAttrName(name) orelse "");
}
pub fn AIL_set_filter_sample_preference(s_opt: ?*Sample, name: [*:0]const u8, val: *anyopaque) callconv(.winapi) void {
    const s = s_opt orelse return;
    const v: *const f32 = @ptrCast(@alignCast(val));
    s.setFilterAttribute(boundedAttrName(name) orelse "", v.*);
}
pub fn AIL_set_filter_preference(filter_ptr: *anyopaque, name: [*:0]const u8, val: *anyopaque) callconv(.winapi) void {
    const filter: *Filter = @ptrCast(@alignCast(filter_ptr));
    const v: *const f32 = @ptrCast(@alignCast(val));
    filter.setAttribute(boundedAttrName(name) orelse "", v.*);
}
