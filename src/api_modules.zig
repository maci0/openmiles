//! Every C-ABI api module, in one list.
//!
//! `main.zig` walks this tuple to emit the PE export table and
//! `test_root.zig` to pull every export into the test binary, so the two
//! cannot drift: a new api file is one entry here. The file lives outside
//! the `openmiles` module (root.zig never imports it); each consumer
//! imports it by path into its own module, so no file belongs to two
//! modules. The DLL root (`@This()` in main.zig) is not listed; main.zig
//! prepends it.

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
