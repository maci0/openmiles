//! Redbook (CD-DA) C ABI: drive open/close and transport over engine/redbook.zig.

const openmiles = @import("openmiles");
const log = openmiles.log;

pub fn AIL_redbook_open(drive: u32) callconv(.winapi) ?*openmiles.Redbook {
    log("AIL_redbook_open(drive={d})\n", .{drive});
    return openmiles.Redbook.init(openmiles.global_allocator) catch |err| {
        log("AIL_redbook_open(drive={d}) failed: {any}\n", .{ drive, err });
        openmiles.setLastError("Failed to open Redbook device");
        return null;
    };
}
pub fn AIL_redbook_close(hb: ?*openmiles.Redbook) callconv(.winapi) void {
    const rb = hb orelse return;
    log("AIL_redbook_close(hb={*})\n", .{rb});
    rb.deinit();
}
pub fn AIL_redbook_play(hb: ?*openmiles.Redbook, start: u32, end: u32) callconv(.winapi) u32 {
    const rb = hb orelse return 0;
    log("AIL_redbook_play(hb={*}, start={d}, end={d})\n", .{ rb, start, end });
    rb.play(start, end);
    return 1;
}
pub fn AIL_redbook_stop(hb: ?*openmiles.Redbook) callconv(.winapi) u32 {
    const rb = hb orelse return 0;
    log("AIL_redbook_stop(hb={*})\n", .{rb});
    rb.stop();
    return 1;
}
pub fn AIL_redbook_pause(hb: ?*openmiles.Redbook) callconv(.winapi) u32 {
    const rb = hb orelse return 0;
    log("AIL_redbook_pause(hb={*})\n", .{rb});
    // Report the transition that happened: a pause on a stopped or already
    // paused drive changes nothing, and a caller branching on this must see that.
    // Reading the status after the call reported 1 for a no-op, since the drive
    // was already paused.
    const was_playing = rb.status == .playing;
    rb.pause();
    return if (was_playing and rb.status == .paused) 1 else 0;
}
pub fn AIL_redbook_resume(hb: ?*openmiles.Redbook) callconv(.winapi) u32 {
    const rb = hb orelse return 0;
    log("AIL_redbook_resume(hb={*})\n", .{rb});
    const was_paused = rb.status == .paused;
    rb.resumePlayback();
    return if (was_paused and rb.status == .playing) 1 else 0;
}
pub fn AIL_redbook_status(hb: ?*openmiles.Redbook) callconv(.winapi) u32 {
    const rb = hb orelse return openmiles.redbook_status_error;
    return @backingInt(rb.status);
}
pub fn AIL_redbook_tracks(hb: ?*openmiles.Redbook) callconv(.winapi) u32 {
    const rb = hb orelse return 0;
    return rb.trackCount();
}
// SDK (mss.h): both declared `void AILCALL` -- no return value.
pub fn AIL_redbook_eject(hb: ?*openmiles.Redbook) callconv(.winapi) void {
    const rb = hb orelse return;
    rb.stop();
}
pub fn AIL_redbook_retract(hb: ?*openmiles.Redbook) callconv(.winapi) void {
    _ = hb;
}
pub fn AIL_redbook_id(hb: ?*openmiles.Redbook) callconv(.winapi) [*:0]const u8 {
    _ = hb;
    return "";
}
// AIL_redbook_open_drive(S32 drive) — drive is an integer drive index, not a string.
pub fn AIL_redbook_open_drive(drive: i32) callconv(.winapi) ?*openmiles.Redbook {
    log("AIL_redbook_open_drive(drive={d})\n", .{drive});
    return openmiles.Redbook.init(openmiles.global_allocator) catch |err| {
        log("AIL_redbook_open_drive(drive={d}) failed: {any}\n", .{ drive, err });
        openmiles.setLastError("Failed to open Redbook drive");
        return null;
    };
}
pub fn AIL_redbook_position(hb: ?*openmiles.Redbook) callconv(.winapi) u32 {
    const rb = hb orelse return 0;
    return rb.getPosition();
}
pub fn AIL_redbook_track(hb: ?*openmiles.Redbook) callconv(.winapi) u32 {
    const rb = hb orelse return 0;
    return rb.current_track;
}
pub fn AIL_redbook_track_info(hb: ?*openmiles.Redbook, track: u32, start_ms: ?*u32, end_ms: ?*u32) callconv(.winapi) void {
    _ = hb;
    _ = track;
    if (start_ms) |p| p.* = 0;
    if (end_ms) |p| p.* = 0;
}
// SDK (mss.h 3.x/6.1): S32 return -- the old redbook volume call hands back a
// status (1 on success, 0 for a null handle), unlike AIL_redbook_set_volume_level
// (v6.5+), which returns the previous F32 level.
pub fn AIL_redbook_set_volume(hb: ?*openmiles.Redbook, volume: i32) callconv(.winapi) i32 {
    const rb = hb orelse return 0;
    rb.volume = @intCast(@min(@max(volume, 0), 127));
    return 1;
}
pub fn AIL_redbook_volume(hb: ?*openmiles.Redbook) callconv(.winapi) i32 {
    const rb = hb orelse return 0;
    return @intCast(rb.volume);
}
