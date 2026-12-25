//! MIDI C ABI: drivers, sequences, and the wave-synthesizer device pair.

const std = @import("std");
const openmiles = @import("openmiles");
const log = openmiles.log;
const DigitalDriver = openmiles.DigitalDriver;
const MidiDriver = openmiles.MidiDriver;
const Sequence = openmiles.Sequence;

pub fn AIL_open_midi_driver(flags: u32) callconv(.winapi) ?*MidiDriver {
    log("AIL_open_midi_driver(flags={d})\n", .{flags});
    return openmiles.openMidiDriver();
}
pub fn AIL_close_midi_driver(driver_opt: ?*MidiDriver) callconv(.winapi) void {
    const driver = driver_opt orelse return;
    log("AIL_close_midi_driver(driver={*})\n", .{driver});
    openmiles.closeMidiDriver(driver);
}
pub fn AIL_open_XMIDI_driver(flags: u32) callconv(.winapi) ?*MidiDriver {
    log("AIL_open_XMIDI_driver(flags={d})\n", .{flags});
    return AIL_open_midi_driver(flags);
}
pub fn AIL_close_XMIDI_driver(driver_opt: ?*MidiDriver) callconv(.winapi) void {
    const driver = driver_opt orelse return;
    log("AIL_close_XMIDI_driver(driver={*})\n", .{driver});
    AIL_close_midi_driver(driver);
}
pub fn AIL_allocate_sequence_handle(driver_opt: ?*MidiDriver) callconv(.winapi) ?*Sequence {
    openmiles.clearLastError();
    const driver = driver_opt orelse {
        openmiles.setLastError("AIL_allocate_sequence_handle: driver is null");
        return null;
    };
    log("AIL_allocate_sequence_handle(driver={*})\n", .{driver});
    return openmiles.Sequence.init(driver) catch |err| {
        log("AIL_allocate_sequence_handle(driver={*}): Sequence.init failed ({any})\n", .{ driver, err });
        openmiles.setLastError("Failed to allocate sequence handle");
        return null;
    };
}
pub fn AIL_release_sequence_handle(seq_opt: ?*Sequence) callconv(.winapi) void {
    const seq = seq_opt orelse return;
    log("AIL_release_sequence_handle(seq={*})\n", .{seq});
    seq.deinit();
}
pub fn AIL_init_sequence(seq_opt: ?*Sequence, data: *anyopaque, sequence_num: i32) callconv(.winapi) i32 {
    openmiles.clearLastError();
    const seq = seq_opt orelse {
        openmiles.setLastError("AIL_init_sequence: sequence is null");
        return 0;
    };
    log("AIL_init_sequence(seq={*}, data={*}, sequence_num={d})\n", .{ seq, data, sequence_num });
    // The third parameter is the sequence/track index (0-based), NOT the data size.
    const raw: [*]const u8 = @ptrCast(@alignCast(data));
    // Unmeasurable (neither FORM nor MThd, or an MThd whose track extents
    // exceed the sentinel budget) has no length to slice; a measured length,
    // even exactly the sentinel, is usable.
    const midi_len: usize = switch (openmiles.detectMidiSize(raw)) {
        .sized => |n| n,
        .unmeasurable => {
            log("AIL_init_sequence: no usable MIDI length (unmeasurable)\n", .{});
            openmiles.setLastError("Unrecognized MIDI data");
            return 0;
        },
    };
    if (midi_len == 0) {
        log("AIL_init_sequence: no usable MIDI length (detected {d})\n", .{midi_len});
        openmiles.setLastError("Unrecognized MIDI data");
        return 0;
    }
    const midi_data = raw[0..midi_len];
    seq.loadMidi(midi_data, @intCast(@max(0, sequence_num))) catch |err| {
        log("AIL_init_sequence: loadMidi(track {d}, {d} bytes) failed ({any})\n", .{ sequence_num, midi_len, err });
        openmiles.setLastError("Failed to initialize MIDI sequence");
        return 0;
    };
    return 1;
}
pub fn AIL_start_sequence(seq_opt: ?*Sequence) callconv(.winapi) void {
    const seq = seq_opt orelse return;
    log("AIL_start_sequence(seq={*})\n", .{seq});
    seq.start();
}
pub fn AIL_stop_sequence(seq_opt: ?*Sequence) callconv(.winapi) void {
    const seq = seq_opt orelse return;
    log("AIL_stop_sequence(seq={*})\n", .{seq});
    seq.stop();
}
pub fn AIL_pause_sequence(seq_opt: ?*Sequence) callconv(.winapi) void {
    const seq = seq_opt orelse return;
    log("AIL_pause_sequence(seq={*})\n", .{seq});
    seq.pause();
}
pub fn AIL_resume_sequence(seq_opt: ?*Sequence) callconv(.winapi) void {
    const seq = seq_opt orelse return;
    log("AIL_resume_sequence(seq={*})\n", .{seq});
    seq.resumePlayback();
}
pub fn AIL_sequence_status(seq_opt: ?*Sequence) callconv(.winapi) u32 {
    const seq = seq_opt orelse return 0;
    return @backingInt(seq.status());
}
pub fn AIL_set_sequence_volume(seq_opt: ?*Sequence, volume: i32, ms: i32) callconv(.winapi) void {
    const seq = seq_opt orelse return;
    log("AIL_set_sequence_volume(seq={*}, volume={d}, ms={d})\n", .{ seq, volume, ms });
    seq.setVolume(volume, ms);
}
pub fn AIL_set_sequence_loop_count(seq_opt: ?*Sequence, count: i32) callconv(.winapi) void {
    const seq = seq_opt orelse return;
    log("AIL_set_sequence_loop_count(seq={*}, count={d})\n", .{ seq, count });
    seq.setLoopCount(count);
}
pub fn AIL_sequence_ms_position(seq_opt: ?*Sequence, total_ms: ?*i32, current_ms: ?*i32) callconv(.winapi) void {
    const seq = seq_opt orelse return;
    const pos = seq.getMsPosition();
    if (total_ms) |t| t.* = pos.total;
    if (current_ms) |c| c.* = pos.current;
}
pub fn AIL_set_sequence_ms_position(seq_opt: ?*Sequence, ms: i32) callconv(.winapi) void {
    const seq = seq_opt orelse return;
    seq.setMsPosition(ms);
}
pub fn AIL_sequence_loop_count(seq_opt: ?*Sequence) callconv(.winapi) i32 {
    const seq = seq_opt orelse return 0;
    // The SDK field decrements during playback (remaining plays), as the
    // sample/stream/3D getters read it; loop_count holds the value first set.
    return seq.loops_remaining;
}
pub fn AIL_sequence_volume(seq_opt: ?*Sequence) callconv(.winapi) i32 {
    const seq = seq_opt orelse return 0;
    return seq.getVolume();
}
pub fn AIL_sequence_tempo(seq_opt: ?*Sequence) callconv(.winapi) i32 {
    const seq = seq_opt orelse return 0;
    return if (seq.user_bpm > 0) seq.user_bpm else seq.tempo;
}
pub fn AIL_set_sequence_tempo(seq_opt: ?*Sequence, tempo: i32, ms: i32) callconv(.winapi) void {
    const seq = seq_opt orelse return;
    log("AIL_set_sequence_tempo(seq={*}, tempo={d}, ms={d})\n", .{ seq, tempo, ms });
    seq.startTempoFade(tempo, ms);
}
pub fn AIL_active_sequence_count(_: *anyopaque) callconv(.winapi) u32 {
    return openmiles.getActiveSequenceCount();
}
pub fn AIL_sequence_position(seq_opt: ?*Sequence, beat: ?*i32, measure: ?*i32) callconv(.winapi) void {
    const seq = seq_opt orelse return;
    if (beat) |p| p.* = seq.current_beat_in_measure.load(.acquire);
    if (measure) |p| p.* = seq.current_measure.load(.acquire);
}
pub fn AIL_sequence_user_data(seq_opt: ?*Sequence, index: i32) callconv(.winapi) u32 {
    const seq = seq_opt orelse return 0;
    return seq.getUserData(@intCast(openmiles.userDataIndex(index)));
}
pub fn AIL_set_sequence_user_data(seq_opt: ?*Sequence, index: i32, value: u32) callconv(.winapi) void {
    const seq = seq_opt orelse return;
    seq.setUserData(@intCast(openmiles.userDataIndex(index)), value);
}
pub fn AIL_end_sequence(seq_opt: ?*Sequence) callconv(.winapi) void {
    const seq = seq_opt orelse return;
    seq.stop();
}
pub fn AIL_true_sequence_channel(seq_opt: ?*Sequence, channel: i32) callconv(.winapi) i32 {
    const seq = seq_opt orelse return channel;
    return seq.getPhysicalChannel(channel);
}
pub fn AIL_map_sequence_channel(seq_opt: ?*Sequence, channel: i32, new_channel: i32) callconv(.winapi) void {
    const seq = seq_opt orelse return;
    seq.setChannelMap(channel, new_channel);
}
pub fn AIL_register_sequence_callback(seq_opt: ?*Sequence, callback: ?*anyopaque) callconv(.winapi) ?*anyopaque {
    const seq = seq_opt orelse return null;
    const prev: ?*anyopaque = @ptrFromInt(seq.sequence_callback.load(.acquire));
    seq.sequence_callback.store(if (callback) |cb| @intFromPtr(cb) else 0, .release);
    return prev;
}
pub fn AIL_XMIDI_master_volume(driver_opt: ?*openmiles.MidiDriver) callconv(.winapi) i32 {
    const midi = driver_opt orelse return 0;
    return openmiles.gainToMssVolume(midi.master_volume);
}
pub fn AIL_set_XMIDI_master_volume(driver_opt: ?*openmiles.MidiDriver, volume: i32) callconv(.winapi) void {
    const midi = driver_opt orelse return;
    midi.master_volume = openmiles.mssVolumeToGain(volume);
    if (midi.claimSoundfont()) |sf| {
        defer midi.releaseSoundfontClaim();
        openmiles.tsf.tsf_set_volume(sf, midi.master_volume);
    }
}
pub fn AIL_midiOutClose(_: *anyopaque) callconv(.winapi) void {}
pub fn AIL_midiOutOpen(driver: *anyopaque, hmidiout: **anyopaque, device_id: i32) callconv(.winapi) i32 {
    _ = device_id;
    hmidiout.* = driver;
    return 0;
}
pub fn AIL_MIDI_handle_release(_: *anyopaque) callconv(.winapi) i32 {
    // SDK returns S32. We hold no exclusive OS MIDI handle, so release always
    // "succeeds" (1), like AIL_MIDI_handle_reacquire.
    return 1;
}
pub fn AIL_MIDI_handle_reacquire(_: *anyopaque) callconv(.winapi) i32 {
    return 1;
}
// S32 AIL_MIDI_to_XMI(void const* MIDI, U32 MIDI_size, void** XMIDI, U32* XMIDI_size, S32 flags)
// XMIDI is void**: the function ALLOCATES the output and returns it through
// *XMIDI (caller frees via AIL_mem_free_lock). It is not a pre-allocated
// buffer; memcpy into it would overrun the caller's 4-byte pointer variable.
pub fn AIL_MIDI_to_XMI(midi: *anyopaque, midi_size: u32, xmidi: ?*?*anyopaque, xmidi_size: ?*u32, flags: u32) callconv(.winapi) i32 {
    _ = flags;
    // The engine reads SMF and XMIDI natively: "convert" copies verbatim into
    // a new buffer returned via *xmidi.
    if (xmidi_size) |p| p.* = midi_size;
    const xp = xmidi orelse return if (midi_size != 0) 1 else 0; // null output = size query
    if (midi_size == 0) {
        xp.* = null;
        return 0;
    }
    // Refuse past the file-load bound before allocating and copying: a lying
    // length would malloc (and memcpy) up to 4 GiB past a shorter image.
    if (@as(u64, midi_size) > openmiles.max_file_load_bytes) {
        xp.* = null;
        return 0;
    }
    const buf: [*]u8 = @ptrCast(std.c.malloc(midi_size) orelse {
        xp.* = null;
        return 0;
    });
    const src: [*]const u8 = @ptrCast(@alignCast(midi));
    @memcpy(buf[0..midi_size], src[0..midi_size]);
    xp.* = @ptrCast(buf);
    return 1;
}
/// AIL_list_MIDI(MIDI, MIDI_size, lst, lst_size, flags)
/// Build a human-readable summary of an SMF or XMIDI image (format, track/
/// sequence count, division). Output text is C-allocated; free with
/// AIL_mem_free_lock. Returns 1 on success.
pub fn AIL_list_MIDI(midi: ?*const anyopaque, midi_size: u32, lst: ?*?*anyopaque, lst_size: ?*u32, flags: i32) callconv(.winapi) i32 {
    _ = flags;
    if (lst) |pp| pp.* = null;
    if (lst_size) |p| p.* = 0;
    const mp = midi orelse return 0;
    const raw: [*]const u8 = @ptrCast(mp);
    // The MThd reads span bytes 0..14; a 12- or 13-byte image would overread.
    if (midi_size < 14) return 0;
    // Same lying-length refusal as AIL_MIDI_to_XMI: the slice would reach past
    // the caller's allocation even though only header bytes are read.
    if (@as(u64, midi_size) > openmiles.max_file_load_bytes) return 0;
    const data = raw[0..@as(usize, midi_size)];

    var text: [:0]u8 = undefined;
    if (std.mem.eql(u8, data[0..4], "MThd")) {
        const format = std.mem.readInt(u16, data[8..10], .big);
        const tracks = std.mem.readInt(u16, data[10..12], .big);
        const division = std.mem.readInt(u16, data[12..14], .big);
        text = std.fmt.allocPrintSentinel(openmiles.global_allocator.*, "Standard MIDI File\nFormat: {d}\nTracks: {d}\nDivision: {d} ticks/quarter\n", .{ format, tracks, division }, 0) catch {
            openmiles.setLastError("AIL_list_MIDI: cannot format the listing");
            return 0;
        };
    } else if (std.mem.eql(u8, data[0..4], "FORM")) {
        text = std.fmt.allocPrintSentinel(openmiles.global_allocator.*, "XMIDI sequence\nSize: {d} bytes\n", .{midi_size}, 0) catch {
            openmiles.setLastError("AIL_list_MIDI: cannot format the listing");
            return 0;
        };
    } else {
        openmiles.setLastError("AIL_list_MIDI: unrecognized MIDI image");
        return 0;
    }
    defer openmiles.global_allocator.*.free(text);

    // C-allocate only with an out-pointer: otherwise nobody could free it.
    if (lst) |pp| {
        const p = std.c.malloc(text.len + 1) orelse {
            openmiles.setLastError("AIL_list_MIDI: cannot allocate the listing");
            return 0;
        };
        const dst: [*]u8 = @ptrCast(p);
        @memcpy(dst[0 .. text.len + 1], text[0 .. text.len + 1]); // include NUL
        pp.* = p;
    }
    if (lst_size) |pp| pp.* = @intCast(text.len);
    return 1;
}
extern fn openmiles_tsf_channel_note_count(f: ?*openmiles.tsf.tsf, channel: i32) i32;
pub fn AIL_channel_notes(seq_opt: ?*Sequence, channel: i32) callconv(.winapi) i32 {
    const seq = seq_opt orelse return 0;
    const sf = seq.driver.claimSoundfont() orelse return 0;
    defer seq.driver.releaseSoundfontClaim();
    return openmiles_tsf_channel_note_count(sf, channel);
}
pub fn AIL_controller_value(seq_opt: ?*Sequence, channel: i32, controller: i32) callconv(.winapi) i32 {
    const seq = seq_opt orelse return 0;
    const sf = seq.driver.claimSoundfont() orelse return 0;
    defer seq.driver.releaseSoundfontClaim();
    const tsf_mod = openmiles.tsf;
    // TinySoundFont has no lower bound on the channel index: a negative
    // channel would read in front of the array.
    if (channel < 0) return 0;
    switch (controller) {
        0 => return tsf_mod.tsf_channel_get_preset_bank(sf, channel),
        7, 11 => {
            // tsf stores channel gain via gainToDecibels/decibelsToGain of the
            // CC law ((volume/16383) * (expression/16383))^3, so the getter
            // returns the cube of the 0..1 CC value (CC 7 = 64 reads 0.13).
            // Cube-root before rescaling, or set-then-read reports 16 for 64.
            // Rounding after the rescale matches unitToMidi127: 0.5 -> 64,
            // not the truncated 63.
            const v = tsf_mod.tsf_channel_get_volume(sf, channel);
            const linear: f32 = if (std.math.isFinite(v) and v > 0) std.math.pow(f32, v, 1.0 / 3.0) else if (v > 0) @as(f32, 1.0) else @as(f32, 0.0);
            return openmiles.unitToMidi127(openmiles.clampUnitOr(linear, 0.0));
        },
        10 => {
            // tsf_channel_get_pan subtracts another 0.5 from the stored offset
            // (itself pan - 0.5), returning pan - 1.0: a recoverable 0..1
            // float of (value / 127), not one to scale by 64 (which halves it).
            // Round to nearest like unitToMidi127: centre pan (0.50003 from
            // CC 64's 8192/16383) lands at 63.5 and must read back 64, not 63.
            const p = tsf_mod.tsf_channel_get_pan(sf, channel);
            const unit = if (std.math.isFinite(p)) @min(1.0, @max(0.0, p + 1.0)) else 0.0;
            return openmiles.unitToMidi127(unit);
        },
        else => return seq.controllerValue(channel, controller),
    }
}
// AIL_send_channel_voice_message(HMDIDRIVER mdi, HSEQUENCE S, S32 status, S32 data_1, S32 data_2)
pub fn AIL_send_channel_voice_message(mdi_opt: ?*MidiDriver, seq_opt: ?*Sequence, status: i32, d1: i32, d2: i32) callconv(.winapi) void {
    // Prefer the sequence's soundfont, else the driver's. Claimed, not just
    // read: a swap on another thread closes the displaced bank the tsf calls
    // below dereference.
    const driver = if (seq_opt) |seq| seq.driver else if (mdi_opt) |mdi| mdi else return;
    const sf = driver.claimSoundfont() orelse return;
    defer driver.releaseSoundfontClaim();
    const tsf_mod = openmiles.tsf;
    const msg_type = status & 0xF0;
    const channel = status & 0x0F;
    // Data bytes are 7-bit but the SDK takes them as unchecked S32, and every
    // handler scales or indexes the raw value: unmasked d2 = 256 reaches tsf
    // as note-on velocity 2.0 (gain above unity), and a pitch bend
    // (b2 << 7) | b1 with d2 above 0x3F overflows its 14-bit field into a bend
    // past full deflection. Mask both to the format's byte width.
    const b1: i32 = d1 & 0x7F;
    const b2: i32 = d2 & 0x7F;
    switch (msg_type) {
        0x80 => tsf_mod.tsf_channel_note_off(sf, channel, b1),
        0x90 => if (b2 > 0) {
            // velocityGain holds the exact bits of this division for every
            // byte (test in engine/midi.zig), so the lookup skips the
            // divide on every note-on instead of recomputing it.
            _ = tsf_mod.tsf_channel_note_on(sf, channel, b1, openmiles.velocityGain[@intCast(b2)]);
        } else {
            tsf_mod.tsf_channel_note_off(sf, channel, b1);
        },
        0xB0 => {
            if (seq_opt) |seq| seq.recordController(channel, @intCast(b1), @intCast(b2));
            _ = tsf_mod.tsf_channel_midi_control(sf, channel, b1, b2);
        },
        0xC0 => {
            _ = tsf_mod.tsf_channel_set_presetnumber(sf, channel, b1, if (channel == 9) 1 else 0);
        },
        0xE0 => {
            // 14 bits: data byte 1 low 7, byte 2 high 7; 0..16383, centre 8192.
            // tsf divides it by 16383 (deps/tsf.h), and the XMIDI path forwards
            // the same value from tml.
            const bend = (b2 << 7) | b1;
            _ = tsf_mod.tsf_channel_set_pitchwheel(sf, channel, bend);
        },
        else => {},
    }
}
// SDK: AIL_send_sysex_message(HMDIDRIVER mdi, void const* buffer).
pub fn AIL_send_sysex_message(mdi_opt: ?*MidiDriver, data: *anyopaque) callconv(.winapi) void {
    const mdi = mdi_opt orelse return;
    const sf = mdi.claimSoundfont() orelse return;
    defer mdi.releaseSoundfontClaim();
    const bytes: [*]const u8 = @ptrCast(data);
    if (bytes[0] != 0xF0) return;
    var body_len: usize = 0;
    var i: usize = 1;
    // The SDK passes no length, so the scan stops on either byte: an
    // unterminated short buffer would otherwise be read 511 bytes past its
    // end. NUL is the conventional SysEx end marker and absent from every
    // reset header, so stopping on it only drops messages ignored anyway.
    while (i < 512) : (i += 1) {
        if (bytes[i] == 0xF7 or bytes[i] == 0) break;
        body_len = i;
    }
    if (body_len == 0) return;
    const body = bytes[1 .. body_len + 1];
    const is_gm = body.len >= 4 and body[0] == 0x7E and body[1] == 0x7F and
        body[2] == 0x09 and body[3] == 0x01;
    const is_gs = body.len >= 8 and body[0] == 0x41 and body[2] == 0x42 and
        body[3] == 0x12 and body[4] == 0x40 and body[5] == 0x00 and
        body[6] == 0x7F and body[7] == 0x00;
    const is_xg = body.len >= 6 and body[0] == 0x43 and body[2] == 0x4C and
        body[3] == 0x00 and body[4] == 0x00 and body[5] == 0x7E;
    if (is_gm or is_gs or is_xg) {
        log("AIL_send_sysex_message: recognized GM/GS/XG reset: resetting all channels\n", .{});
        // A reset is four controllers per channel; a rejected one leaves the
        // channel half reset (voices sounding, old volume and pan) with no
        // downstream sign, so name the channel and controller.
        var ch: i32 = 0;
        while (ch < 16) : (ch += 1) {
            resetControl(sf, ch, 123, 0);
            resetControl(sf, ch, 121, 0);
            resetControl(sf, ch, 7, 100);
            resetControl(sf, ch, 10, 64);
        }
    }
}

/// One controller of a GM/GS/XG channel reset. tsf returns 0 when it cannot
/// apply the write (failed channel allocation), the only signal the channel
/// missed its default state, so name the channel and controller.
fn resetControl(sf: *openmiles.tsf.tsf, channel: i32, controller: i32, value: i32) void {
    if (openmiles.tsf.tsf_channel_midi_control(sf, channel, controller, value) == 0) {
        log("AIL_send_sysex_message: controller {d} on channel {d} was not applied; that channel is only partly reset\n", .{ controller, channel });
    }
}
// SDK: AIL_lock_channel(HMDIDRIVER mdi) / AIL_release_channel(HMDIDRIVER, S32).
pub fn AIL_lock_channel(mdi_opt: ?*MidiDriver) callconv(.winapi) i32 {
    const mdi = mdi_opt orelse return -1;
    return openmiles.lockChannel(@ptrCast(mdi));
}
pub fn AIL_release_channel(mdi_opt: ?*MidiDriver, channel: i32) callconv(.winapi) void {
    const mdi = mdi_opt orelse return;
    openmiles.releaseChannel(@ptrCast(mdi), channel);
}
pub fn AIL_register_beat_callback(seq_opt: ?*Sequence, callback: ?*anyopaque) callconv(.winapi) ?*anyopaque {
    const seq = seq_opt orelse return null;
    const prev: ?*anyopaque = @ptrFromInt(seq.beat_callback.load(.acquire));
    seq.beat_callback.store(if (callback) |cb| @intFromPtr(cb) else 0, .release);
    return prev;
}
// AIL_register_event_callback(HMDIDRIVER mdi, AILEVENTCB cb): driver-level.
pub fn AIL_register_event_callback(mdi_opt: ?*MidiDriver, callback: ?*anyopaque) callconv(.winapi) ?*anyopaque {
    const mdi = mdi_opt orelse return null;
    const prev: ?*anyopaque = @ptrFromInt(mdi.event_callback.load(.acquire));
    mdi.event_callback.store(if (callback) |cb| @intFromPtr(cb) else 0, .release);
    return prev;
}
pub fn AIL_register_prefix_callback(seq_opt: ?*Sequence, callback: ?*anyopaque) callconv(.winapi) ?*anyopaque {
    const seq = seq_opt orelse return null;
    const prev: ?*anyopaque = @ptrFromInt(seq.prefix_callback.load(.acquire));
    seq.prefix_callback.store(if (callback) |cb| @intFromPtr(cb) else 0, .release);
    return prev;
}
pub fn AIL_register_trigger_callback(seq_opt: ?*Sequence, callback: ?*anyopaque) callconv(.winapi) ?*anyopaque {
    const seq = seq_opt orelse return null;
    const prev: ?*anyopaque = @ptrFromInt(seq.trigger_callback.load(.acquire));
    seq.trigger_callback.store(if (callback) |cb| @intFromPtr(cb) else 0, .release);
    return prev;
}
// AIL_register_timbre_callback(HMDIDRIVER mdi, AILTIMBRECB cb): driver-level.
pub fn AIL_register_timbre_callback(mdi_opt: ?*MidiDriver, callback: ?*anyopaque) callconv(.winapi) ?*anyopaque {
    const mdi = mdi_opt orelse return null;
    const prev: ?*anyopaque = @ptrFromInt(mdi.timbre_callback.load(.acquire));
    mdi.timbre_callback.store(if (callback) |cb| @intFromPtr(cb) else 0, .release);
    return prev;
}
pub fn AIL_branch_index(seq_opt: ?*Sequence, marker: u32) callconv(.winapi) void {
    const seq = seq_opt orelse return;
    log("AIL_branch_index(seq={*}, marker={d})\n", .{ seq, marker });
    seq.branchIndex(marker);
}
/// AIL_register_ICA_array(ICA_array* arr): the SDK's "initial controller
/// array" is a fixed 16 x 128 byte grid (AIL_channel_info.c). The call has no
/// length, so the grid size is the contract: the walk reads exactly 2048
/// bytes, and a smaller buffer is out of contract.
pub fn AIL_register_ICA_array(seq_opt: ?*Sequence, arr: *anyopaque) callconv(.winapi) void {
    const seq = seq_opt orelse return;
    const sf = seq.driver.claimSoundfont() orelse return;
    defer seq.driver.releaseSoundfontClaim();
    const data: [*]const u8 = @ptrCast(arr);
    var ch: i32 = 0;
    while (ch < 16) : (ch += 1) {
        var cc: i32 = 0;
        while (cc < 128) : (cc += 1) {
            const val = data[@intCast(ch * 128 + cc)];
            if (val != 0) {
                const phys = seq.getPhysicalChannel(ch);
                seq.recordController(phys, @intCast(cc), val);
                _ = openmiles.tsf.tsf_channel_midi_control(sf, phys, cc, val);
            }
        }
    }
}
// SDK: AIL_create_wave_synthesizer(HDIGDRIVER dig, HMDIDRIVER mdi,
// void const* wave_lib, S32 polyphony): param 2 is the MIDI driver (not a
// sequence) and param 4 is the polyphony count.
pub fn AIL_create_wave_synthesizer(dig_opt: ?*DigitalDriver, mdi: ?*MidiDriver, dls: ?*anyopaque, polyphony: i32) callconv(.winapi) ?*MidiDriver {
    openmiles.clearLastError();
    const dig = dig_opt orelse {
        openmiles.setLastError("AIL_create_wave_synthesizer: digital driver is null");
        return null;
    };
    _ = dig;
    _ = mdi;
    _ = polyphony;
    const driver = MidiDriver.init(openmiles.global_allocator.*) catch |err| {
        log("AIL_create_wave_synthesizer: MidiDriver.init failed ({any})\n", .{err});
        openmiles.setLastError("Failed to create wave synthesizer");
        return null;
    };
    if (dls) |bank| {
        // Borrowed: the MidiDriver that loaded the soundfont owns it, so
        // destroying this wave synthesizer must not free it.
        driver.swapSoundfont(@ptrCast(@alignCast(bank)), false);
    }
    return driver;
}
pub fn AIL_destroy_wave_synthesizer(synth: *MidiDriver) callconv(.winapi) void {
    // The shared close, as in AIL_DLS_close: sequences on this device stop
    // before their driver goes away (a bare deinit leaves an initialized
    // ma_sound reading through a freed driver). Handles are not freed: the
    // close marks them orphaned and keeps their table entries for the game's
    // AIL_release_sequence_handle (see root.destroyMidiDriver).
    openmiles.closeMidiDriver(synth);
}
