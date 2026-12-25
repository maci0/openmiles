//! The process-wide allocator.
//!
//! Leaf module: imports only std/builtin, so any layer may use it
//! without importing the root hub. root.zig re-exports
//! `global_allocator` here so `openmiles.global_allocator.*` keeps its
//! spelling; tests swap this variable per test. Process-lifetime
//! registries (the timer list, driver tables) allocate their buffers
//! from it and are never freed, so no registry buffer may outlive a
//! per-test swap.

const std = @import("std");
const builtin = @import("builtin");

// Debug builds keep the DebugAllocator (double-free/leak diagnostics; the
// test suite swaps allocators per test). Other modes use the SMP allocator:
// no per-allocation safety checks or bucket metadata, and thread-safe for
// the multi-threaded timer/driver callbacks. No figure is recorded here: a
// past ~2.5x (ReleaseFast) / ~30x (ReleaseSafe) alloc/free claim had no
// harness, base or hardware kept, so it decides nothing. Neither instance
// is ever deinit'd, so the swap loses no leak report.
var gpa_instance: std.heap.DebugAllocator(.{}) = .init;
pub var global_allocator: std.mem.Allocator = if (builtin.mode == .debug)
    gpa_instance.allocator()
else
    std.heap.smp_allocator;
