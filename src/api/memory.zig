//! Every build compiles this module. `src/main.zig` gates exports individually:
//! `AIL_mem_alloc_lock` / `AIL_mem_free_lock` from v3, callback hooks
//! `AIL_mem_use_malloc` / `AIL_mem_use_free` from v6.1, and
//! `AIL_set_mem_callbacks` never (`never_export`).

const std = @import("std");
const openmiles = @import("openmiles");
const log = openmiles.log;

// App-provided allocator callbacks are stored for round-tripping; OpenMiles uses
// its own allocator internally. Atomic exchange: the setters return the
// previous callback, and two racing setters must not both read the same
// "previous" or tear the pointer.
var stored_malloc_fn: ?*anyopaque = null;
var stored_free_fn: ?*anyopaque = null;

pub fn AIL_mem_alloc_lock(size: u32) callconv(.winapi) ?*anyopaque {
    log("AIL_mem_alloc_lock(size={d})\n", .{size});
    openmiles.clearLastError();
    // Game/asset-derived sizes pass the file-load ceiling like every other
    // caller-sized image; honouring a multi-GiB claim is an OOM/exhaustion
    // vector, and legitimate lock allocations stay far below the bound.
    if (@as(u64, size) > openmiles.max_file_load_bytes) {
        log("AIL_mem_alloc_lock(size={d}): exceeds the size limit\n", .{size});
        openmiles.setLastErrorFmt("AIL_mem_alloc_lock: cannot allocate {d} bytes", .{size});
        return null;
    }
    // malloc(0) is implementation-defined (may return null, aliasing OOM):
    // hand back a 1-byte allocation so every success is freeable storage.
    const ptr = std.c.malloc(size +| 1);
    if (ptr == null) {
        log("AIL_mem_alloc_lock(size={d}): allocation failed\n", .{size});
        openmiles.setLastErrorFmt("AIL_mem_alloc_lock: cannot allocate {d} bytes", .{size});
    }
    return ptr;
}
// MSS_alloc_info/MSS_free_info: the SDK's file/line-tracked debug allocation
// hooks. The metadata (user/filename/line) is ignored; allocation goes through
// std.c.malloc like AIL_mem_alloc_lock, not the engine allocator.
pub fn MSS_alloc_info(size: usize, user: usize, filename: ?[*:0]const u8, line: u32) callconv(.winapi) ?*anyopaque {
    _ = user;
    _ = filename;
    openmiles.clearLastError();
    if (@as(u64, size) > openmiles.max_file_load_bytes) {
        log("MSS_alloc_info(size={d}, line={d}): exceeds the size limit\n", .{ size, line });
        openmiles.setLastErrorFmt("MSS_alloc_info: cannot allocate {d} bytes", .{size});
        return null;
    }
    const ptr = std.c.malloc(size +| 1);
    if (ptr == null) {
        log("MSS_alloc_info(size={d}, line={d}): allocation failed\n", .{ size, line });
        openmiles.setLastErrorFmt("MSS_alloc_info: cannot allocate {d} bytes", .{size});
    }
    return ptr;
}
pub fn MSS_free_info(ptr: ?*anyopaque, user: usize, filename: ?[*:0]const u8, line: u32) callconv(.winapi) void {
    _ = user;
    _ = filename;
    _ = line;
    if (ptr) |p| std.c.free(p);
}
pub fn AIL_mem_free_lock(ptr: ?*anyopaque) callconv(.winapi) void {
    // A game routinely frees a failed allocation's null result; free(NULL)
    // is a no-op in C, and taking a non-optional here traps in Debug and is
    // UB when the caller passes 0 through the raw ABI.
    const p = ptr orelse return;
    log("AIL_mem_free_lock(ptr={*})\n", .{p});
    std.c.free(p);
}
pub fn AIL_mem_use_malloc(malloc_fn: ?*anyopaque) callconv(.winapi) ?*anyopaque {
    // SDK (genericmss.cpp): return the previous allocator, then install the new
    // one (null reverts to the platform default, modelled here as null).
    return @atomicRmw(?*anyopaque, &stored_malloc_fn, .Xchg, malloc_fn, .acq_rel);
}
pub fn AIL_mem_use_free(free_fn: ?*anyopaque) callconv(.winapi) ?*anyopaque {
    return @atomicRmw(?*anyopaque, &stored_free_fn, .Xchg, free_fn, .acq_rel);
}
pub fn AIL_set_mem_callbacks(malloc_fn: ?*anyopaque, free_fn: ?*anyopaque) callconv(.winapi) void {
    _ = @atomicRmw(?*anyopaque, &stored_malloc_fn, .Xchg, malloc_fn, .acq_rel);
    _ = @atomicRmw(?*anyopaque, &stored_free_fn, .Xchg, free_fn, .acq_rel);
}
