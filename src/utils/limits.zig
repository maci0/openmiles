//! Shared size limits.
//!
//! A leaf module: imports nothing (not even std), so any layer may use it
//! without creating a cycle. The bound lives here, not in root.zig, because
//! pure engine files (dls_container, xmidi, audio_detect) need it and
//! importing root.zig — whose global allocator is mutable shared state —
//! pulled the whole stateful hub into them, and root.zig in turn imports
//! those engine files: a file-level cycle for files that otherwise need
//! nothing from root. `root.max_file_load_bytes` re-exports this so the
//! public surface keeps its name.

/// Largest file any load path will read into memory. A game's asset bundle is
/// far below this; a larger length is a corrupt or hostile stat result, and
/// honouring it means allocating whatever the caller claims.
pub const max_file_load_bytes: u64 = 256 * 1024 * 1024;
