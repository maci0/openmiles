//! Legacy MSS 6.x-only exports.
//!
//! No reference DLL (3.6a..9.1d) or public SDK header carried the v6
//! "resource library" or sample-attribute persistence API. `never_export`
//! (src/main.zig) preserves that link failure for titles probing by name.
//! Internal callers and tests can link stubs with matching stdcall arity
//! and safe defaults.

const openmiles = @import("openmiles");
const log = openmiles.log;
const Sample = openmiles.Sample;

// AIL_open_library(char const *name, U32 flags) -> HLIB   (@8)
pub fn AIL_open_library(name: ?[*:0]const u8, flags: u32) callconv(.winapi) ?*anyopaque {
    if (name) |n| log("AIL_open_library(name={s}, flags={d})\n", .{ openmiles.boundedCString(n, openmiles.max_caller_string_bytes) orelse "<unterminated>", flags }) else log("AIL_open_library(name=null, flags={d})\n", .{flags});
    return null; // No embedded library container is mounted.
}

// AIL_close_library(HLIB lib)   (@4)
pub fn AIL_close_library(lib: ?*anyopaque) callconv(.winapi) void {
    log("AIL_close_library(lib={?*})\n", .{lib});
}

// AIL_library_resource_filename(HLIB lib, S32 index, char *buf, S32 buf_len) -> char*   (@16)
pub fn AIL_library_resource_filename(lib: ?*anyopaque, index: i32, buf: ?*anyopaque, buf_len: i32) callconv(.winapi) ?*anyopaque {
    log("AIL_library_resource_filename(lib={?*}, index={d}, buf={?*}, len={d})\n", .{ lib, index, buf, buf_len });
    return null;
}

// AIL_load_sample_attributes(HSAMPLE S, void const *attribs) -> S32   (@8)
pub fn AIL_load_sample_attributes(s: ?*Sample, attribs: ?*anyopaque) callconv(.winapi) i32 {
    log("AIL_load_sample_attributes(s={?*}, attribs={?*})\n", .{ s, attribs });
    return 0;
}

// AIL_save_sample_attributes(HSAMPLE S, void *attribs) -> S32   (@8)
pub fn AIL_save_sample_attributes(s: ?*Sample, attribs: ?*anyopaque) callconv(.winapi) i32 {
    log("AIL_save_sample_attributes(s={?*}, attribs={?*})\n", .{ s, attribs });
    return 0;
}
