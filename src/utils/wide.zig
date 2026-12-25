//! UTF-8 <-> UTF-16 conversion for the Win32 wide ("W") entry points.
//!
//! The ANSI ("A") entry points transcode through the process ANSI code page
//! (or the process default when no system code page is set), replacing any
//! character outside it with '?', so a game directory, plugin path, or %TEMP%
//! with an accented, CJK, or Cyrillic character fails to open. The W entry
//! points take UTF-16 and need no transliteration.
//!
//! Both std converters index output unchecked. Reject undersized destinations
//! first, using worst-case bounds of one UTF-16 unit per UTF-8 byte and up to
//! three UTF-8 bytes per UTF-16 unit.

const std = @import("std");

pub const Error = error{ NoSpaceLeft, InvalidUtf8 } || std.unicode.Utf16LeToUtf8Error;

/// Upper bound on the UTF-8 length of `wide`, terminator excluded: a unit is
/// at most three bytes, a surrogate pair four bytes for two. Size UTF-8
/// destinations from this: sizing by *unit* count (a MAX_PATH-unit path into a
/// MAX_PATH-byte buffer) loses every path with a non-ASCII character.
pub fn utf8LenBound(wide: []const u16) usize {
    return wide.len * 3;
}

/// Convert a UTF-8 string for a *W call: NUL-terminated. The input must be
/// NUL-free; an interior NUL is copied and truncates the path at the *W call.
pub fn toWide(utf8: []const u8, buf: []u16) Error![:0]const u16 {
    if (utf8.len >= buf.len) return error.NoSpaceLeft;
    const n = try std.unicode.utf8ToUtf16Le(buf[0..utf8.len], utf8);
    buf[n] = 0;
    return buf[0..n :0];
}

/// Convert a *W result back to UTF-8, dropping the NUL terminator.
pub fn toUtf8(wide: []const u16, buf: []u8) Error![]const u8 {
    const n_units = std.mem.indexOfScalar(u16, wide, 0) orelse wide.len;
    // std's converter asserts on a short destination, so check first. All-ASCII
    // input needs one byte per unit; anything else may need three.
    const ascii = blk: {
        for (wide[0..n_units]) |unit| {
            if (unit >= 0x80) break :blk false;
        }
        break :blk true;
    };
    const max_bytes = if (ascii) n_units else utf8LenBound(wide[0..n_units]);
    if (max_bytes > buf.len) return error.NoSpaceLeft;
    const n = try std.unicode.utf16LeToUtf8(buf[0..max_bytes], wide[0..n_units]);
    return buf[0..n];
}

/// Longest prefix of `s` of at most `max` bytes ending on a character
/// boundary, so a string cut to fit a fixed buffer (the C surface's error and
/// path buffers) never ends in a lead byte missing its continuation bytes.
pub fn utf8Prefix(s: []const u8, max: usize) []const u8 {
    if (s.len <= max) return s;
    var n = max;
    // Walk back from s[n - 1] over continuation bytes to its lead byte. Invalid
    // UTF-8 may hold continuation bytes with no lead byte; those are kept as
    // is: the input was already broken and the caller's buffer is the wrong
    // place to repair it.
    var start = n;
    while (start > 0 and s[start - 1] & 0xC0 == 0x80) start -= 1;
    if (start > 0) {
        const width = std.unicode.utf8ByteSequenceLength(s[start - 1]) catch 1;
        if (start - 1 + width > n) n = start - 1;
    }
    return s[0..n];
}

/// Longest prefix of `s` of at most `max` bytes that is valid UTF-8 from the
/// first byte: `utf8Prefix`'s boundary cut, also stopping before the first
/// byte that starts no valid character. For APIs with no encoding fallback
/// (OutputDebugStringW), where one legacy code-page byte would cost the whole
/// string. Text after the cut is lost, so use it only in a sink that can state
/// the loss, never one that stores the text.
pub fn utf8PrefixValid(s: []const u8, max: usize) []const u8 {
    const limit = @min(s.len, max);
    var n: usize = 0;
    while (n < limit) {
        const width = std.unicode.utf8ByteSequenceLength(s[n]) catch break;
        if (n + width > limit) break;
        _ = std.unicode.utf8Decode(s[n..][0..width]) catch break;
        n += width;
    }
    return s[0..n];
}

/// Whether `cp` is white space an export may be padded with: the ASCII
/// controls and space, the Unicode space separators, and the line/paragraph
/// separators. A launcher padding `OPENMILES_DEBUG`/`TMPDIR` with a no-break
/// space must read as padding, not as part of the value.
pub fn isUnicodeSpace(cp: u21) bool {
    return switch (cp) {
        0x09...0x0d, 0x20, 0x85, 0xa0, 0x1680, 0x2000...0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000 => true,
        else => false,
    };
}

/// `s` without leading or trailing Unicode white space (see isUnicodeSpace).
/// Invalid UTF-8 stops the scan: the bytes stay, as a byte trim kept them.
pub fn trimUnicodeSpace(s: []const u8) []const u8 {
    var start: usize = 0;
    while (start < s.len) {
        const width = std.unicode.utf8ByteSequenceLength(s[start]) catch break;
        if (start + width > s.len) break;
        const cp = std.unicode.utf8Decode(s[start..][0..width]) catch break;
        if (!isUnicodeSpace(cp)) break;
        start += width;
    }
    var end = s.len;
    while (end > start) {
        // Back over continuation bytes to the lead byte, then decode it.
        var lead = end - 1;
        while (lead > start and (s[lead] & 0xc0) == 0x80) lead -= 1;
        const width = std.unicode.utf8ByteSequenceLength(s[lead]) catch break;
        if (lead + width != end) break;
        const cp = std.unicode.utf8Decode(s[lead..][0..width]) catch break;
        if (!isUnicodeSpace(cp)) break;
        end = lead;
    }
    return s[start..end];
}

const testing = std.testing;
test "trimUnicodeSpace trims ASCII and Unicode spaces" {
    try testing.expectEqualStrings("1", trimUnicodeSpace(" \t1\r\n"));
    try testing.expectEqualStrings("1", trimUnicodeSpace("\u{00a0}1\u{2003}"));
    try testing.expectEqualStrings("off", trimUnicodeSpace("\u{202f}off\u{3000}"));
    try testing.expectEqualStrings("", trimUnicodeSpace("\u{00a0}\u{2003}"));
    try testing.expectEqualStrings("a b", trimUnicodeSpace("\u{2003}a b\u{00a0}"));
    // Invalid UTF-8 is not white space: the scan stops and bytes stay.
    try testing.expectEqualStrings("\xFF1", trimUnicodeSpace("\xFF1"));
    try testing.expectEqualStrings("1\xFF", trimUnicodeSpace("1\xFF"));
    try testing.expectEqualStrings("", trimUnicodeSpace(""));
}

test "utf8Prefix never cuts a character in half" {
    // Two-byte 'é' repeated: an odd cut lands mid-character, and a cut at the
    // boundary of a four-byte one is a third of the way into it.
    const s = "\u{00e9}\u{00e9}\u{1F600}\u{00e9}";
    try testing.expectEqualStrings("\u{00e9}", utf8Prefix(s, 3));
    try testing.expectEqualStrings("\u{00e9}\u{00e9}", utf8Prefix(s, 4));
    try testing.expectEqualStrings(s, utf8Prefix(s, s.len));
    try testing.expectEqualStrings(s, utf8Prefix(s, s.len + 10));
    for (0..s.len + 1) |max| {
        const cut = utf8Prefix(s, max);
        try testing.expect(cut.len <= max);
        try testing.expect(std.unicode.utf8ValidateSlice(cut));
    }
}

test "utf8Prefix keeps ascii whole" {
    try testing.expectEqualStrings("abc", utf8Prefix("abcdef", 3));
    try testing.expectEqualStrings("", utf8Prefix("abcdef", 0));
}

test "utf8PrefixValid ends at the first byte that is not a character" {
    // The record the log exists for: a path spelled in a legacy code page, so
    // the byte after the ASCII prefix is 0xF6 and no UTF-8 decoder accepts it.
    try testing.expectEqualStrings("B", utf8PrefixValid("B\xF6se.asi", 32));
    try testing.expectEqualStrings("Bose ", utf8PrefixValid("Bose \xF6.asi", 32));
    try testing.expectEqualStrings("", utf8PrefixValid("\xF6se", 32));
    // A character straddling the limit is cut before, not halved; a well-formed
    // string is returned whole up to the limit.
    try testing.expectEqualStrings("ab", utf8PrefixValid("ab\u{00e9}c", 3));
    try testing.expectEqualStrings("ab\u{00e9}", utf8PrefixValid("ab\u{00e9}", 32));
    try testing.expectEqualStrings("Juegos/", utf8PrefixValid("Juegos/\u{00e9}.asi", 8));
    try testing.expectEqualStrings("", utf8PrefixValid("abc", 0));
    try testing.expectEqualStrings("abc", utf8PrefixValid("abc", 99));
    for (0..8) |max| {
        try testing.expect(std.unicode.utf8ValidateSlice(utf8PrefixValid("a\u{00e9}\u{1F600}b", max)));
    }
}

test "ascii round trip" {
    var wbuf: [32]u16 = undefined;
    var buf: [32]u8 = undefined;
    const w = try toWide("plugins/mock.asi", &wbuf);
    try testing.expectEqualSlices(u16, &.{
        'p', 'l', 'u', 'g', 'i', 'n', 's', '/', 'm', 'o', 'c', 'k', '.', 'a', 's', 'i',
    }, w);
    try testing.expectEqual(@as(u16, 0), wbuf[w.len]);
    try testing.expectEqualStrings("plugins/mock.asi", try toUtf8(w, &buf));
}

test "non-ascii survives a round trip" {
    var wbuf: [64]u16 = undefined;
    var buf: [256]u8 = undefined;
    // Outside every legacy ANSI code page: what the *A entry points mangle to '?'.
    const path = "C:\\Juegos\\Aventura Épica\\mock.asi";
    const w = try toWide(path, &wbuf);
    try testing.expectEqualStrings(path, try toUtf8(w, &buf));
}

test "astral plane codepoints round trip" {
    var wbuf: [16]u16 = undefined;
    var buf: [16]u8 = undefined;
    const w = try toWide("\u{10FFFF}", &wbuf);
    try testing.expectEqual(@as(usize, 2), w.len); // surrogate pair
    try testing.expectEqualStrings("\u{10FFFF}", try toUtf8(w, &buf));
}

test "unpaired surrogate is rejected" {
    var buf: [8]u8 = undefined;
    try testing.expectError(error.DanglingSurrogateHalf, toUtf8(&.{0xD800}, &buf));
}

test "short destination fails instead of overrunning" {
    var wbuf: [4]u16 = undefined;
    var buf: [4]u8 = undefined;
    try testing.expectError(error.NoSpaceLeft, toWide("abcdef", &wbuf));
    try testing.expectError(error.NoSpaceLeft, toUtf8(&.{ 'a', 'b', 'c', 'd', 'e' }, &buf));
    try testing.expectError(error.InvalidUtf8, toWide("\xFF", &wbuf));
}

test "toWide fits exactly one terminator and no less" {
    // toWide needs buf.len >= utf8.len + 1 for the NUL; an off-by-one rejects
    // an exact fit or writes the terminator past the buffer. Pin both sides.
    var exact: [4]u16 = undefined;
    const w = try toWide("abc", &exact); // 3 chars + NUL = 4 units
    try testing.expectEqual(@as(usize, 3), w.len);
    try testing.expectEqual(@as(u16, 0), exact[3]);
    var short: [3]u16 = undefined;
    try testing.expectError(error.NoSpaceLeft, toWide("abc", &short));
    var empty: [1]u16 = undefined;
    const ew = try toWide("", &empty);
    try testing.expectEqual(@as(usize, 0), ew.len);
    try testing.expectEqual(@as(u16, 0), empty[0]);
    var none: [0]u16 = undefined;
    try testing.expectError(error.NoSpaceLeft, toWide("", &none));
    // The bound is worst case (one unit per byte), so a 2-byte char in a
    // 2-unit buffer is refused though it needs only 1 unit + NUL: sizing by
    // byte count is the contract, and sizing by code points is refused, not
    // overrun.
    var mb: [3]u16 = undefined;
    const mw = try toWide("\u{00e9}", &mb);
    try testing.expectEqual(@as(usize, 1), mw.len);
    var mb_short: [2]u16 = undefined;
    try testing.expectError(error.NoSpaceLeft, toWide("\u{00e9}", &mb_short));
}

test "a buffer sized in UTF-16 units is not sized in UTF-8 bytes" {
    // 100 units of two-byte characters need 300 bytes, not 100: sizing by unit
    // count would get NoSpaceLeft and drop the whole path.
    const units: [100]u16 = @splat(0x00E9); // 'é'
    var buf: [utf8LenBound(&units)]u8 = undefined;
    const utf8 = try toUtf8(&units, &buf);
    try testing.expectEqual(@as(usize, 200), utf8.len);
    try testing.expectEqualSlices(u8, &.{ 0xC3, 0xA9, 0xC3, 0xA9 }, utf8[0..4]);
}

test "fuzz: arbitrary bytes are refused or converted, never overrun" {
    // The *W entry points transcode file names and plugin paths the process
    // did not author: malformed sequences, overlong encodings, lone
    // continuation bytes. Refusal is a valid answer; a write past the
    // destination or a partial result reported as whole never is.
    var prng = std.Random.DefaultPrng.init(0xA17E);
    const rand = prng.random();
    const canary: u16 = 0x5A5A;
    var bytes: [96]u8 = undefined;
    // Worst case both ways for 96 input bytes (see the module doc bounds).
    var wbuf: [bytes.len + 2]u16 = undefined;
    var out: [bytes.len * 3 + 2]u8 = undefined;
    var i: usize = 0;
    while (i < 5000) : (i += 1) {
        const n = rand.intRangeAtMost(usize, 0, bytes.len);
        rand.bytes(bytes[0..n]);
        // Input is documented NUL-free (a NUL truncates the wide string), so
        // replace NULs and pass everything else unfiltered.
        for (bytes[0..n]) |*b| {
            if (b.* == 0) b.* = 0x01;
        }

        @memset(&wbuf, canary);
        const w = toWide(bytes[0..n], &wbuf) catch continue;
        try testing.expect(w.len <= bytes[0..n].len);
        try testing.expectEqual(@as(u16, 0), wbuf[w.len]);
        try testing.expectEqual(canary, wbuf[w.len + 1]);

        // A too-small destination is refused whole: a returned prefix would be
        // a truncated path that looks whole.
        if (n > 0) {
            const short = out[0..rand.intRangeAtMost(usize, 0, n - 1)];
            @memset(short, 0xCC);
            try testing.expectError(error.NoSpaceLeft, toUtf8(w, short));
            for (short) |b| try testing.expectEqual(@as(u8, 0xCC), b);
        }
        // Malformed bytes decode lossily (replacement character), so the only
        // property left: the result is bounded, well-formed UTF-8, and nothing
        // was written past it.
        const back = try toUtf8(w, &out);
        try testing.expect(std.unicode.utf8ValidateSlice(back));
    }
}

test "fuzz: valid utf-8 survives the round trip whatever it contains" {
    var prng = std.Random.DefaultPrng.init(0xA17F);
    const rand = prng.random();
    var bytes: [96]u8 = undefined;
    var wbuf: [bytes.len + 2]u16 = undefined;
    var out: [bytes.len * 3 + 2]u8 = undefined;
    var i: usize = 0;
    while (i < 5000) : (i += 1) {
        // Whole code points across every plane, so surrogate pairs, four-byte
        // sequences, and the ASCII tail of a name all get built.
        const n = rand.intRangeAtMost(usize, 0, bytes.len);
        var k: usize = 0;
        while (k < n) {
            const cp: u21 = switch (rand.intRangeAtMost(u8, 0, 3)) {
                0 => rand.intRangeAtMost(u21, 0, 0x7F),
                1 => rand.intRangeAtMost(u21, 0x80, 0x7FF),
                2 => rand.intRangeAtMost(u21, 0x800, 0xD7FF),
                else => rand.intRangeAtMost(u21, 0xE000, 0x10FFFF),
            };
            // utf8CodepointSequenceLength, not ByteSequenceLength: that takes a
            // lead BYTE, so a code point reports the low byte's width (0xE000
            // -> 1) and the space check below stops protecting utf8Encode.
            const len: usize = std.unicode.utf8CodepointSequenceLength(cp) catch continue;
            if (k + len > n) break;
            // utf8Encode writes at the START of its output slice, so encode to
            // scratch and copy at k. Passing bytes[0..n] overwrote earlier code
            // points; bytes[k..n] needed its length added to k by hand. Either
            // left a mix of the last code point and stale bytes (seen as a
            // surrogate-half encoding below).
            var enc: [4]u8 = undefined;
            const written: usize = std.unicode.utf8Encode(cp, &enc) catch continue;
            @memcpy(bytes[k..][0..written], enc[0..written]);
            k += written;
        }
        const s = bytes[0..k];
        if (std.mem.indexOfScalar(u8, s, 0) != null) continue; // never generated
        const w = try toWide(s, &wbuf);
        try testing.expectEqualStrings(s, try toUtf8(w, &out));
    }
}
