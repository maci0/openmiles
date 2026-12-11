//! MSS bundled-resource container helpers.
//!
//! MSS bundles XMIDI (IFF: `FORM XDIR` + `CAT  XMID`) by appending an optional
//! DLS instrument bank (RIFF: `RIFF .... DLS `). Signature-based bounds let
//! `AIL_find_DLS`, `AIL_extract_DLS` and `AIL_merge_DLS_with_XMI` split or
//! join the images like MSS, without decoding.

const std = @import("std");
const limits = @import("../utils/limits.zig");

/// Round an IFF chunk size up to the 2-byte boundary IFF uses for padding.
fn align2(n: usize) usize {
    return n +| (n & 1);
}

/// Total byte length of the XMIDI (or SMF) image at the start of `data`, or 0 if
/// `data` does not begin with a recognized music image.
///
/// Standalone XMIDI is two top-level IFF groups, both in the extent:
/// `FORM XDIR { INFO ... }` then `CAT  XMID { FORM XMID ... }`. A plain SMF
/// (`MThd`) is measured by walking its track chunks.
pub fn xmiImageSize(data: []const u8) usize {
    if (data.len < 12) return 0;

    if (std.mem.eql(u8, data[0..4], "MThd")) {
        const size = smfImageSize(data);
        return @min(size, data.len);
    }

    if (!std.mem.eql(u8, data[0..4], "FORM")) return 0;

    // First top-level FORM (typically XDIR). Saturating adds + immediate clamp
    // so a lying 32-bit chunk size can't overflow the cursor (panic/wrap).
    const form_body = std.mem.readInt(u32, data[4..8], .big);
    var end = @min(align2(8 +| @as(usize, form_body)), data.len);

    // An XDIR group is followed by a `CAT  XMID` group holding the sequences;
    // fold it into the extent when present. Only an XDIR group is followed
    // by a CAT group (as in xmiImageSizePtr): a bare `FORM XMID` is the
    // whole image, so trailing CAT-like bytes are not part of it.
    if (end +| 12 <= data.len and
        std.mem.eql(u8, data[8..12], "XDIR") and
        std.mem.eql(u8, data[end .. end + 4], "CAT ") and
        std.mem.eql(u8, data[end + 8 .. end + 12], "XMID"))
    {
        const cat_body = std.mem.readInt(u32, data[end + 4 .. end + 8][0..4], .big);
        end = @min(align2(end +| 8 +| @as(usize, cat_body)), data.len);
    }

    return end;
}

/// Byte length of a Standard MIDI File by walking its track chunks, or 0 when
/// the walk does not reach the declared track count.
///
/// A walk that runs out of data or meets a non-`MTrk` chunk has not measured
/// the image. Answering `data.len` would claim the whole buffer is music, so
/// findXmi would return the trailing DLS bank as music and
/// AIL_merge_DLS_with_XMI would write both as one file. Returns 0, like the
/// pointer walker.
fn smfImageSize(data: []const u8) usize {
    if (data.len < 14) return 0;
    const hdr_len = std.mem.readInt(u32, data[4..8], .big);
    const num_tracks = std.mem.readInt(u16, data[10..12], .big);
    var pos: usize = @min(8 +| @as(usize, hdr_len), data.len);
    var found: u16 = 0;
    while (found < num_tracks) {
        if (pos +| 8 > data.len) return 0;
        if (!std.mem.eql(u8, data[pos .. pos + 4], "MTrk")) return 0;
        const trk_len: usize = std.mem.readInt(u32, data[pos + 4 .. pos + 8][0..4], .big);
        // A track claiming bytes past the buffer was not measured (as in
        // the pointer walker's past-cap refusal): clamping
        // pos to data.len would answer the whole buffer as music, trailing
        // DLS bank included. The header offset was clamped the same way;
        // refuse it too when every declared track is past the end.
        if (pos +| 8 +| trk_len > data.len) return 0;
        pos += 8 + trk_len;
        found += 1;
    }
    return pos;
}

/// Largest image extent xmiImageSizePtr accepts from header-declared sizes.
/// The pointer-based API carries no length, so a lying IFF/MThd size would
/// drive reads up to ~4 GiB past the caller's buffer (SIGSEGV on 64-bit; on
/// 32-bit the wrap stays near the image). Taken from
/// `limits.max_file_load_bytes` so they cannot drift: no legitimate caller
/// passes a larger image.
const max_ptr_image_size: usize = @intCast(limits.max_file_load_bytes);

/// Pointer-based XMI/SMF image sizing for callers that lack an explicit length
/// (e.g. `AIL_merge_DLS_with_XMI`). Every offset is bounded by
/// max_ptr_image_size; beyond it (or for unrecognized data) returns 0.
pub fn xmiImageSizePtr(raw: [*]const u8) usize {
    if (std.mem.eql(u8, raw[0..4], "MThd")) {
        const hdr_len = std.mem.readInt(u32, raw[4..8], .big);
        const num_tracks = std.mem.readInt(u16, raw[10..12], .big);
        var pos: usize = 8 +| @as(usize, hdr_len);
        if (pos > max_ptr_image_size) return 0;
        var found: u16 = 0;
        while (found < num_tracks) : (found += 1) {
            if (pos +| 8 > max_ptr_image_size) return 0;
            // As in smfImageSize: a non-MTrk chunk means the image is not
            // measured, so answer 0, not the offset reached (which
            // AIL_merge_DLS_with_XMI would copy out as the whole sequence).
            if (!std.mem.eql(u8, raw[pos .. pos + 4], "MTrk")) return 0;
            const trk_len = std.mem.readInt(u32, raw[pos + 4 .. pos + 8][0..4], .big);
            pos +|= 8 +| @as(usize, trk_len);
            if (pos > max_ptr_image_size) return 0;
        }
        return pos;
    }
    if (!std.mem.eql(u8, raw[0..4], "FORM")) return 0;
    const form_body = std.mem.readInt(u32, raw[4..8], .big);
    var end = align2(8 +| @as(usize, form_body));
    if (end > max_ptr_image_size) return 0;
    // Only an XDIR group is followed by a CAT group; a bare `FORM XMID` is the
    // whole image, so do not read past it. The 12-byte look-ahead takes the
    // same bound as the reads above.
    if (end +| 12 <= max_ptr_image_size and
        std.mem.eql(u8, raw[8..12], "XDIR") and
        std.mem.eql(u8, raw[end .. end + 4], "CAT ") and
        std.mem.eql(u8, raw[end + 8 .. end + 12], "XMID"))
    {
        const cat_body = std.mem.readInt(u32, raw[end + 4 .. end + 8][0..4], .big);
        end = align2(end +| 8 +| @as(usize, cat_body));
        if (end > max_ptr_image_size) return 0;
    }
    return end;
}

/// Locate a DLS RIFF image (`RIFF .... DLS `) anywhere within `data`.
/// Returns the sub-slice (header through declared size) or null if absent.
pub fn findDls(data: []const u8) ?[]const u8 {
    if (data.len < 12) return null;
    // A merged image puts the bank after the whole XMIDI payload, so this scan
    // crosses the sequence; indexOfPos strides in wide chunks. A non-DLS RIFF
    // hit resumes the search one byte past it, so the first hit carrying the
    // DLS magic wins.
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, data, i, "RIFF")) |hit| {
        if (hit + 12 <= data.len and std.mem.eql(u8, data[hit + 8 .. hit + 12], "DLS ")) {
            const body = std.mem.readInt(u32, data[hit + 4 .. hit + 8][0..4], .little);
            // The DLS magic is four bytes into the body, so a chunk declaring
            // less body cannot hold it; returning it would hand out an image
            // without its magic and stop the scan before a real bank.
            if (body < 4) {
                i = hit + 1;
                continue;
            }
            // Saturating like every size field here: on the 32-bit target a
            // 0xFFFFFFFF body wraps to a 7-byte "DLS image".
            const total = @min(8 +| @as(usize, body), data.len - hit);
            return data[hit .. hit + total];
        }
        i = hit + 1;
    }
    return null;
}

/// Locate the XMIDI/SMF image within `data`. Returns the leading music image
/// (the bytes before any trailing DLS bank), or null if none is recognized.
pub fn findXmi(data: []const u8) ?[]const u8 {
    if (data.len < 12) return null;
    if (std.mem.eql(u8, data[0..4], "FORM") or std.mem.eql(u8, data[0..4], "MThd")) {
        const size = xmiImageSize(data);
        if (size == 0) return null;
        return data[0..size];
    }
    return null;
}
