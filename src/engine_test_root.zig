//! Test root for engine-internal unit tests and the standalone helpers the
//! engine modules depend on.
//!
//! A file's `test` blocks run only if the file is pulled in with
//! `_ = @import(...)`. Engine modules live inside the openmiles module and
//! exercise private bridges, so test_root cannot import them (a file belongs to
//! one module). This separate test artifact force-includes them.

// Files with inline `test` blocks: add each new engine/utils file that gains
// one. scripts/check_test_collection.py fails if a declared test runs in no
// binary. Listing a file without tests costs nothing; the import records that
// it was considered.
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
    _ = @import("utils/allocator.zig");
    _ = @import("utils/atomic64.zig");
    _ = @import("utils/ceilings.zig");
    _ = @import("utils/clock.zig");
    _ = @import("utils/dynlib.zig");
    _ = @import("utils/error_state.zig");
    _ = @import("utils/file_io.zig");
    _ = @import("utils/fs_compat.zig");
    _ = @import("utils/handle_registry.zig");
    _ = @import("utils/limits.zig");
    _ = @import("utils/list.zig");
    _ = @import("utils/logger.zig");
    _ = @import("utils/ma_result.zig");
    _ = @import("utils/mss_math.zig");
    _ = @import("utils/name_random.zig");
    _ = @import("utils/path_safety.zig");
    _ = @import("utils/saturate.zig");
    _ = @import("utils/soundinfo.zig");
    _ = @import("utils/speaker.zig");
    _ = @import("utils/textkey.zig");
    _ = @import("utils/wide.zig");
}
