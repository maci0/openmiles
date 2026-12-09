//! Shared size limits.
//!
//! Leaf module: imports nothing (not even std), so any layer may use it
//! without a cycle. Not in root.zig: pure engine files (dls_container, xmidi,
//! audio_detect) need it, and importing root.zig (mutable global allocator)
//! would pull the stateful hub into them while root.zig imports them back.
//! `root.max_file_load_bytes` re-exports it under the public name.

/// Largest file any load path reads into memory. Game assets are far below
/// this; a larger length is a corrupt or hostile stat result, and honouring it
/// means allocating whatever the caller claims.
pub const max_file_load_bytes: u64 = 256 * 1024 * 1024;
