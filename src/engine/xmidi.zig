//! XMIDI (IFF) to Standard MIDI File conversion.

const std = @import("std");
const limits = @import("../utils/limits.zig");

// XMIDI → Standard MIDI (SMF) converter. XMIDI is an IFF-based format:
// FORM/XDIR → CAT /XMID → repeated FORM/XMID blocks, each containing an EVNT
// chunk with MIDI-like events. Key difference from SMF: every Note-On is
// followed by a VLQ "note duration" field (ticks until note-off); explicit
// Note-Off events are rare but possible in the EVNT data. Delta times are
// VLQ-encoded tick counts (PPQ = 120).

/// Scan an SMF byte slice for the first time signature meta event (0xFF 0x58)
/// and return how many quarter-note beats one measure of it holds, which is the
/// unit the beat and measure counters count in. Returns 4 if not found.
/// Uses a proper SMF event parser to avoid false matches on VLQ continuation bytes.
pub fn parseSmfBeatsPerMeasure(smf: []const u8) i32 {
    // MThd = 14 bytes, MTrk tag = 4 bytes, MTrk length = 4 bytes → track data starts at 22
    if (smf.len < 22) return 4;
    const trk_len: usize = std.mem.readInt(u32, smf[18..22][0..4], .big);
    // Saturating: untrusted 32-bit size must not overflow (the sibling chunk
    // walkers below do the same).
    const trk_end = @min(22 +| trk_len, smf.len);
    var i: usize = 22;
    // Last channel-voice status, for running status (an event whose byte has
    // the high bit clear repeats the previous status and is itself data).
    // Without it a 3/4 file that uses running status had every byte after the
    // first run misread as a status byte, so FF 58 04 03 was skipped and the
    // measure count fell back to 4/4.
    var running: ?u8 = null;
    while (i < trk_end) {
        while (i < trk_end and smf[i] & 0x80 != 0) : (i += 1) {}
        if (i >= trk_end) break;
        i += 1; // consume final VLQ byte
        if (i >= trk_end) break;
        var status = smf[i];
        if (status & 0x80 == 0) {
            const prev = running orelse break;
            status = prev;
        } else {
            i += 1;
            if (status < 0xF0) running = status;
        }
        if (status == 0xFF) {
            if (i >= trk_end) break;
            const meta_type = smf[i];
            i += 1;
            // Read VLQ meta length (readVlq caps at 4 bytes so a corrupt
            // continuation run cannot overflow)
            const meta_len = readVlq(smf[0..trk_end], &i);
            if (meta_type == 0x58 and meta_len >= 2 and i + 1 < trk_end) {
                return beatsPerMeasure(smf[i], smf[i + 1]);
            }
            if (meta_type == 0x2F) break; // End of Track
            i +|= meta_len;
        } else if (status == 0xF0 or status == 0xF7) {
            i +|= readVlq(smf[0..trk_end], &i);
        } else {
            const etype = status & 0xF0;
            const data_bytes: usize = switch (etype) {
                0xC0, 0xD0 => 1,
                else => 2,
            };
            i += data_bytes;
        }
    }
    return 4;
}

/// Quarter-note beats in one measure of an SMF time signature. The event
/// carries the notated numerator and a denominator stored as its log2 (`dd`),
/// so 4/4 is 4/2 and 6/8 is 6/3: reading the numerator alone reported 6 beats
/// to a 6/8 bar, twice the length the music is in, and put every measure
/// boundary and every seek-derived bar line in the wrong place. A `dd` past 8
/// names a unit below a 64th note and is not a signature any file means, so it
/// is read as 4/4. A signature that does not divide into whole quarter notes
/// (7/8, 5/8) rounds to the nearest, which keeps the measure from changing
/// length every other bar.
fn beatsPerMeasure(numerator: u8, dd: u8) i32 {
    if (numerator == 0 or dd > 8) return 4;
    const shift: u5 = @intCast(dd);
    const quarter_units: u32 = @as(u32, numerator) * 4;
    // The +2^(shift-1) term is the rounding, and a shift of 0 has nothing to
    // round: a 1/1 signature is already whole.
    const round_term: u32 = if (shift > 0) @as(u32, 1) << (shift - 1) else 0;
    const rounded = (quarter_units +| round_term) >> shift;
    return @max(1, @as(i32, @intCast(rounded)));
}

/// Longest VLQ this file reads or writes. The SMF spec caps a variable-length
/// quantity at four bytes, so writeVlq's `buf` is sized for exactly that and
/// a value needing a fifth would be truncated on write instead of encoded.
const max_vlq_bytes = 4;

/// Most events the EVNT conversion reserves room for up front, chosen so the
/// reservation stays around a megabyte no matter how large the declared chunk
/// is. It is a starting size for a growable list, not a limit on the events a
/// sequence may hold.
const max_preallocated_events: usize = 64 * 1024;

/// Largest converted SMF this conversion emits, the same bound as
/// `limits.max_file_load_bytes`, taken from it so the two cannot drift: a
/// note-on expands to two events, so a maximal EVNT image would otherwise
/// expand without bound into owned memory (decompression bomb via a crafted
/// chunk) long before the track is built. The EVNT loop refuses past this
/// event count and the track builder refuses past this byte count, the same
/// bound the WAV/ASI decode paths carry.
const max_converted_image_bytes: usize = @intCast(limits.max_file_load_bytes);
const max_events_in_conversion: usize = max_converted_image_bytes / @sizeOf(struct { abs_time: u32, len: u8, data: [8]u8 });

fn readVlq(data: []const u8, pos: *usize) u32 {
    var result: u32 = 0;
    var bytes_read: u8 = 0;
    while (pos.* < data.len) {
        const b = data[pos.*];
        pos.* += 1;
        bytes_read += 1;
        // Past the fourth byte the value is already saturated at 2^28 - 1,
        // so later bytes only carry the continuation: consume them without
        // shifting them in. Stopping at four bytes instead left the fifth
        // byte to be read as the next status, and the 0x7F it decoded to
        // ended the whole conversion, dropping every event after it.
        if (bytes_read <= max_vlq_bytes) result = (result << 7) | (b & 0x7F);
        if (b & 0x80 == 0) break;
    }
    return result;
}

fn writeVlq(list: *std.ArrayListUnmanaged(u8), allocator: std.mem.Allocator, value: u32) !void {
    // Cap at what a four-byte VLQ can carry (2^28 - 1) rather than writing a
    // fifth byte readVlq would refuse to decode.
    var v: u32 = @min(value, (@as(u32, 1) << (7 * max_vlq_bytes)) - 1);
    var buf: [max_vlq_bytes]u8 = undefined;
    var i: usize = 0;
    buf[i] = @truncate(v & 0x7F);
    v >>= 7;
    i += 1;
    while (v > 0) {
        buf[i] = @truncate((v & 0x7F) | 0x80);
        v >>= 7;
        i += 1;
    }
    std.mem.reverse(u8, buf[0..i]);
    try list.appendSlice(allocator, buf[0..i]);
}

fn findEvntChunk(data: []const u8, seq_num: usize) ![]const u8 {
    if (data.len < 12) return error.TooShort;
    if (!std.mem.eql(u8, data[0..4], "FORM")) return error.NotXmidi;
    const outer_sz: usize = std.mem.readInt(u32, data[4..8], .big);
    if (8 +| outer_sz > data.len) return error.Truncated;
    if (!std.mem.eql(u8, data[8..12], "XDIR")) return error.NotXdir;

    var pos: usize = 12;
    const outer_end: usize = @min(8 + outer_sz, data.len);

    while (pos + 8 <= outer_end) {
        const cid = data[pos .. pos + 4];
        const csz: usize = std.mem.readInt(u32, data[pos + 4 ..][0..4], .big);
        const cend: usize = @min(pos +| 8 +| csz, data.len);

        if (std.mem.eql(u8, cid, "CAT ") and pos + 12 <= cend and
            std.mem.eql(u8, data[pos + 8 .. pos + 12], "XMID"))
        {
            var ipos: usize = pos + 12;
            var count: usize = 0;
            while (ipos + 8 <= cend) {
                const iid = data[ipos .. ipos + 4];
                const isz: usize = std.mem.readInt(u32, data[ipos + 4 ..][0..4], .big);
                const iend: usize = @min(ipos +| 8 +| isz, cend);

                if (std.mem.eql(u8, iid, "FORM") and ipos + 12 <= iend and
                    std.mem.eql(u8, data[ipos + 8 .. ipos + 12], "XMID"))
                {
                    if (count == seq_num) {
                        var epos: usize = ipos + 12;
                        while (epos + 8 <= iend) {
                            const eid = data[epos .. epos + 4];
                            const esz: usize = std.mem.readInt(u32, data[epos + 4 ..][0..4], .big);
                            if (std.mem.eql(u8, eid, "EVNT")) {
                                const evnt_end: usize = @min(epos +| 8 +| esz, iend);
                                return data[epos + 8 .. evnt_end];
                            }
                            // Saturating: a lying 32-bit chunk size must not
                            // overflow the cursor (panic in safe / wrap->hang in
                            // release on 32-bit usize).
                            epos +|= 8 +| esz;
                            if (esz & 1 != 0) epos +|= 1; // IFF even-byte padding
                        }
                        return error.NoEvntChunk;
                    }
                    count += 1;
                }
                ipos +|= 8 +| isz;
                if (isz & 1 != 0) ipos +|= 1;
            }
            return error.SequenceNotFound;
        }

        pos +|= 8 +| csz;
        if (csz & 1 != 0) pos +|= 1;
    }
    return error.NoCatChunk;
}

fn findBareEvnt(data: []const u8) ![]const u8 {
    if (data.len < 12) return error.TooShort;
    if (!std.mem.eql(u8, data[0..4], "FORM")) return error.NotForm;
    const form_sz: usize = std.mem.readInt(u32, data[4..8], .big);
    const form_end = @min(8 +| form_sz, data.len);
    if (!std.mem.eql(u8, data[8..12], "XMID")) return error.NotXmid;
    var pos: usize = 12;
    while (pos + 8 <= form_end) {
        const cid = data[pos .. pos + 4];
        const csz: usize = std.mem.readInt(u32, data[pos + 4 ..][0..4], .big);
        if (std.mem.eql(u8, cid, "EVNT")) {
            return data[pos + 8 .. @min(pos +| 8 +| csz, form_end)];
        }
        pos +|= 8 +| csz; // saturating: untrusted 32-bit size must not overflow
        if (csz & 1 != 0) pos +|= 1;
    }
    return error.NoEvntChunk;
}

fn evntDataToSmf(allocator: std.mem.Allocator, evnt: []const u8) ![]u8 {
    // Each SMF event: fixed-size (abs_time + up to 8 data bytes)
    const SmfEvent = struct {
        abs_time: u32,
        len: u8,
        data: [8]u8,
    };

    var events: std.ArrayListUnmanaged(SmfEvent) = .empty;
    defer events.deinit(allocator);
    // Pre-allocate at the note-on ratio: a note-on expands to two events, itself
    // and its synthetic off. The reservation is only a hint, so it is capped rather
    // than sized straight from evnt.len. An EVNT chunk is file-controlled and the
    // whole-file load cap still admits a 256 MiB image, which this ratio turns into
    // a multi-gigabyte reservation (16 bytes per event) — and a failed reservation
    // aborts the load of a file that would otherwise convert. Past the cap the list
    // grows on demand, which is what it already does whenever the estimate is short.
    try events.ensureTotalCapacity(allocator, @min(evnt.len / 2, max_preallocated_events));

    var pos: usize = 0;
    var abs_time: u32 = 0;

    while (pos < evnt.len) {
        // Expansion bound: the event list is the memory a crafted EVNT grows
        // first (16 bytes a note-on pair), so refuse once it passes the
        // converted-image cap rather than only when the track is built.
        if (events.items.len >= max_events_in_conversion) return error.OutOfMemory;
        const delta = readVlq(evnt, &pos);
        abs_time +|= delta;
        if (pos >= evnt.len) break;

        const status = evnt[pos];
        pos += 1;

        if (status == 0xFF) {
            if (pos >= evnt.len) break;
            const mtype = evnt[pos];
            pos += 1;
            const mlen = readVlq(evnt, &pos);
            if ((mtype == 0x51 and mlen == 3 and pos + 3 <= evnt.len) or
                (mtype == 0x58 and mlen == 4 and pos + 4 <= evnt.len))
            {
                var ev: SmfEvent = undefined;
                ev.abs_time = abs_time;
                ev.len = @intCast(mlen + 3);
                ev.data[0] = 0xFF;
                ev.data[1] = mtype;
                ev.data[2] = @truncate(mlen);
                for (ev.data[3..][0..mlen], evnt[pos..][0..mlen]) |*dst, src| dst.* = src;
                try events.append(allocator, ev);
            }
            pos +|= mlen;
            if (pos > evnt.len) break;
            continue;
        }

        if (status == 0xF0 or status == 0xF7) {
            const slen = readVlq(evnt, &pos);
            pos +|= slen;
            if (pos > evnt.len) break;
            continue;
        }

        const etype = status & 0xF0;

        switch (etype) {
            0x90 => {
                // Note On — XMIDI appends a VLQ note-duration after velocity
                if (pos + 1 >= evnt.len) break;
                const note = evnt[pos];
                pos += 1;
                const vel = evnt[pos];
                pos += 1;
                var ev: SmfEvent = undefined;
                ev.abs_time = abs_time;
                ev.len = 3;
                ev.data[0] = status;
                ev.data[1] = note;
                ev.data[2] = vel;
                try events.append(allocator, ev);
                // XMIDI always has a duration VLQ after Note On, even for vel=0
                const dur = readVlq(evnt, &pos);
                if (vel > 0) {
                    var off: SmfEvent = undefined;
                    off.abs_time = abs_time +| dur;
                    off.len = 3;
                    off.data[0] = 0x80 | (status & 0x0F);
                    off.data[1] = note;
                    off.data[2] = 0x40;
                    try events.append(allocator, off);
                }
            },
            0x80, 0xA0, 0xB0, 0xE0, 0xC0, 0xD0 => {
                const ndata: usize = if (etype == 0xC0 or etype == 0xD0) 1 else 2;
                if (pos + ndata > evnt.len) break;
                var ev: SmfEvent = undefined;
                ev.abs_time = abs_time;
                ev.len = @intCast(ndata + 1);
                ev.data[0] = status;
                for (ev.data[1..][0..ndata], evnt[pos..][0..ndata]) |*dst, src| dst.* = src;
                pos += ndata;
                try events.append(allocator, ev);
            },
            0xF0 => {
                // Remaining system messages (0xF1-0xF6, 0xF8-0xFE) not caught above.
                // Status byte is consumed but no data bytes are skipped — if any of
                // these rare messages carry data bytes, parsing would be corrupted.
                // In practice they should not appear in XMIDI EVNT chunks.
            },
            else => break,
        }
    }

    // Sort by absolute time; at same tick: meta events first, then note-offs,
    // then the channel-state events (volume/pan/program/pitch), then note-ons.
    // An XMIDI sequence opens at delta 0 with its CC7/CC10/CC121 setup ahead of
    // the first note, and ordering by raw status byte would put that 0x90
    // note-on ahead of them, so the first note of every sequence would render
    // at the soundfont's default volume and pan.
    const sameTickRank = struct {
        fn of(data: []const u8) u3 {
            if (data[0] == 0xFF) return 0;
            return switch (data[0] & 0xF0) {
                0x80 => 1, // note off
                0xA0, 0xB0, 0xC0, 0xD0, 0xE0 => 2, // pressure, control, program, pitch bend
                else => 3, // note on last: it plays the state the earlier events set
            };
        }
    };
    std.sort.block(SmfEvent, events.items, {}, struct {
        fn lt(_: void, a: SmfEvent, b: SmfEvent) bool {
            if (a.abs_time != b.abs_time) return a.abs_time < b.abs_time;
            return sameTickRank.of(a.data[0..2]) < sameTickRank.of(b.data[0..2]);
        }
    }.lt);

    var track: std.ArrayListUnmanaged(u8) = .empty;
    defer track.deinit(allocator);
    // Pre-allocate: each event contributes ~4-8 bytes (VLQ delta + data), plus
    // header/footer. A reserve that fails is not an error: the appends below
    // grow the list on demand, and this is a size hint, not a requirement.
    track.ensureTotalCapacity(allocator, events.items.len *| 6 +| 11) catch |err| {
        std.debug.print("xmidi: reserving {d} track bytes failed ({any}); the track grows on demand\n", .{ events.items.len *| 6 +| 11, err });
    };

    // XMIDI uses 120 ticks/second.  With PPQ=120, tempo must be 60 BPM = 1 000 000 µs/beat
    // so that 1 SMF tick = 1 000 000/120 µs = 8 333 µs = 1/120 second.
    try track.appendSlice(allocator, &[_]u8{ 0x00, 0xFF, 0x51, 0x03, 0x0F, 0x42, 0x40 });

    var prev: u32 = 0;
    for (events.items) |ev| {
        // Same expansion bound on the emitted bytes: a track past the cap is
        // refused rather than handed to the SMF parser as a complete image.
        if (track.items.len > max_converted_image_bytes) return error.OutOfMemory;
        const delta: u32 = if (ev.abs_time >= prev) ev.abs_time - prev else 0;
        prev = ev.abs_time;
        try writeVlq(&track, allocator, delta);
        try track.appendSlice(allocator, ev.data[0..ev.len]);
    }
    try track.appendSlice(allocator, &[_]u8{ 0x00, 0xFF, 0x2F, 0x00 }); // End of Track

    // Assemble final SMF — exact size is known: 14 (MThd) + 8 (MTrk header) + track data
    var smf: std.ArrayListUnmanaged(u8) = .empty;
    try smf.ensureTotalCapacity(allocator, 22 + track.items.len);
    errdefer smf.deinit(allocator); // toOwnedSlice takes over on success only
    try smf.appendSlice(allocator, "MThd");
    try smf.appendSlice(allocator, &[_]u8{ 0x00, 0x00, 0x00, 0x06 }); // chunk size = 6
    try smf.appendSlice(allocator, &[_]u8{ 0x00, 0x00 }); // format 0
    try smf.appendSlice(allocator, &[_]u8{ 0x00, 0x01 }); // 1 track
    try smf.appendSlice(allocator, &[_]u8{ 0x00, 0x78 }); // PPQ = 120

    try smf.appendSlice(allocator, "MTrk");
    var tlen_buf: [4]u8 = undefined;
    std.mem.writeInt(u32, &tlen_buf, @intCast(track.items.len), .big);
    try smf.appendSlice(allocator, &tlen_buf);
    try smf.appendSlice(allocator, track.items);

    return smf.toOwnedSlice(allocator);
}

pub fn xmidiToSmf(allocator: std.mem.Allocator, data: []const u8, seq_num: usize) ![]u8 {
    const evnt = try findEvntChunk(data, seq_num);
    return evntDataToSmf(allocator, evnt);
}

pub fn xmidiBareToSmf(allocator: std.mem.Allocator, data: []const u8) ![]u8 {
    const evnt = try findBareEvnt(data);
    return evntDataToSmf(allocator, evnt);
}
