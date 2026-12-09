//! Every C-ABI api module, in one list.
//!
//! Add each API file once here. `main.zig` uses the tuple for PE exports
//! and `test_root.zig` for test binary exports, keeping them in sync.
//! Consumers import by path into their own modules to avoid dual ownership.
//! `root.zig` never imports this file into `openmiles`. `main.zig` prepends
//! the DLL root (`@This()`) separately.

pub const api_modules = .{
    @import("api/digital.zig"),
    @import("api/3d.zig"),
    @import("api/stream.zig"),
    @import("api/quick.zig"),
    @import("api/redbook.zig"),
    @import("api/timer.zig"),
    @import("api/file.zig"),
    @import("api/input.zig"),
    @import("api/midi.zig"),
    @import("api/dls.zig"),
    @import("api/rib.zig"),
    @import("api/filter.zig"),
    @import("api/memory.zig"),
    @import("api/v7.zig"),
    @import("api/v8.zig"),
    @import("api/v9.zig"),
    @import("api/miles.zig"),
    @import("api/legacy.zig"),
};
