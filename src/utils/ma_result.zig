//! Describe a miniaudio result code for the log.
//!
//! Leaf module: imports only std and `ma_c`, so engine files reach the
//! description without importing root.zig, the stateful hub that imports
//! them back. Same pattern as limits.zig and speaker.zig. `root.zig`
//! re-exports it under the public name (`openmiles.maResultDescription`
//! keeps its spelling for api/ and the tests).

const std = @import("std");
const ma = @import("ma_c");

/// A bare `ma_result` (-1003) is meaningless without the miniaudio header.
/// Callers keep the code beside the description so a reader can match it
/// against upstream, and a result miniaudio cannot describe still shows as
/// more than an empty string.
pub fn maResultDescription(result: c_int) []const u8 {
    const described = ma.ma_result_description(result);
    if (described == null) return "(no description)";
    const text = std.mem.span(described);
    if (text.len == 0) return "(no description)";
    return text;
}

const testing = std.testing;

test "maResultDescription names success and falls back for unknown codes" {
    try testing.expectEqualStrings("No error", maResultDescription(ma.MA_SUCCESS));
    // miniaudio's default arm also labels unlisted codes, so a log line
    // never swallows the code's meaning; pin the upstream label here so a
    // vendored-header change surfaces instead of silently changing logs.
    try testing.expectEqualStrings("Unknown error", maResultDescription(@as(c_int, 999999)));
}
