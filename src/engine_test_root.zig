//! Test root for engine-internal unit tests and for the standalone helpers the
//! engine modules depend on.
//!
//! A file's `test` blocks are only included in a test binary when that file is
//! pulled in with `_ = @import(...)`. The engine modules live inside the
//! openmiles module and exercise private bridges, so they cannot be imported
//! into test_root (a file may belong to only one module). This file is the root
//! of a separate test artifact that force-includes the engine sources so their
//! `test` blocks run.

// Files with inline `test` blocks: keep this list complete when a test
// block lands in a new engine/utils file. scripts/check_test_collection.py
// fails if a declared test runs in no binary, and listing a file here
// costs nothing when it has no tests to run yet — the import itself is
// the record that it was considered.
comptime {
    _ = @import("engine/asi.zig");
    _ = @import("engine/audio_detect.zig");
    _ = @import("engine/audio_encoding.zig");
    _ = @import("engine/digital.zig");
    _ = @import("engine/dls_container.zig");
    _ = @import("engine/event.zig");
    _ = @import("engine/filter.zig");
    _ = @import("engine/input.zig");
    _ = @import("engine/midi.zig");
    _ = @import("engine/miles_events.zig");
    _ = @import("engine/mp3.zig");
    _ = @import("engine/redbook.zig");
    _ = @import("engine/soundbank.zig");
    _ = @import("engine/stream_buffer.zig");
    _ = @import("engine/timer.zig");
    _ = @import("engine/xmidi.zig");
    _ = @import("rib/provider.zig");
    _ = @import("utils/dynlib.zig");
    _ = @import("utils/fs_compat.zig");
    _ = @import("utils/limits.zig");
    _ = @import("utils/list.zig");
    _ = @import("utils/logger.zig");
    _ = @import("utils/saturate.zig");
    _ = @import("utils/soundinfo.zig");
    _ = @import("utils/speaker.zig");
    _ = @import("utils/wide.zig");
}
