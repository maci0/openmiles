//! Memory API. `AIL_mem_alloc_lock` / `AIL_mem_free_lock` ship from v3; the
//! exported callback hooks (`AIL_mem_use_malloc`, `AIL_mem_use_free`) start at v6.1, and `AIL_set_mem_callbacks` is not exported by any build (`never_export`). Version gating is per-export in `src/main.zig`; this module is compiled into every build.

const std = @import("std");
const openmiles = @import("openmiles");
const log = openmiles.log;

// App-provided allocator callbacks are stored for round-tripping; OpenMiles uses
// its own allocator internally.
var stored_malloc_fn: ?*anyopaque = null;
var stored_free_fn: ?*anyopaque = null;

pub fn AIL_mem_alloc_lock(size: u32) callconv(.winapi) ?*anyopaque {
    log("AIL_mem_alloc_lock(size={d})\n", .{size});
    // malloc(0) is implementation-defined (may return null, aliasing OOM):
    // hand back a 1-byte allocation so every success is freeable storage.
    return std.c.malloc(size +| 1);
}
// MSS_alloc_info/MSS_free_info are the file/line-tracked allocation hooks the SDK
// routes debug builds through. We ignore the tracking metadata (user/filename/
// line) and allocate through std.c.malloc, like AIL_mem_alloc_lock above, not the engine allocator.
pub fn MSS_alloc_info(size: usize, user: usize, filename: ?[*:0]const u8, line: u32) callconv(.winapi) ?*anyopaque {
    _ = user;
    _ = filename;
    _ = line;
    return std.c.malloc(size +| 1);
}
pub fn MSS_free_info(ptr: ?*anyopaque, user: usize, filename: ?[*:0]const u8, line: u32) callconv(.winapi) void {
    _ = user;
    _ = filename;
    _ = line;
    if (ptr) |p| std.c.free(p);
}
pub fn AIL_mem_free_lock(ptr: *anyopaque) callconv(.winapi) void {
    log("AIL_mem_free_lock(ptr={*})\n", .{ptr});
    std.c.free(ptr);
}
pub fn AIL_mem_use_malloc(malloc_fn: ?*anyopaque) callconv(.winapi) ?*anyopaque {
    // SDK (genericmss.cpp): return the previous allocator, then install the new
    // one (null reverts to the platform default, modelled here as null).
    const old = stored_malloc_fn;
    stored_malloc_fn = malloc_fn;
    return old;
}
pub fn AIL_mem_use_free(free_fn: ?*anyopaque) callconv(.winapi) ?*anyopaque {
    const old = stored_free_fn;
    stored_free_fn = free_fn;
    return old;
}
pub fn AIL_set_mem_callbacks(malloc_fn: ?*anyopaque, free_fn: ?*anyopaque) callconv(.winapi) void {
    stored_malloc_fn = malloc_fn;
    stored_free_fn = free_fn;
}
