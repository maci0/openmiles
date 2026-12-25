//! Redbook (CD-DA) emulation: a silent software drive tracking play/pause
//! state and position, with no physical disc and no audio output.

const std = @import("std");
// Leaf imports, not the root hub: this file needs only the clock, logger and
// handle-registry leaves, and root imports it back, so the edge stays
// one-way (the limits.zig/speaker.zig pattern in root.zig).
const clock = @import("../utils/clock.zig");
const handle_registry = @import("../utils/handle_registry.zig");
const ceilings = @import("../utils/ceilings.zig");
const log = @import("../utils/logger.zig").log;

fn nowMs() i64 {
    return @divTrunc(clock.nowNs(), std.time.ns_per_ms);
}

/// Most live Redbook handles. Each is freed only by its close, so an
/// open-without-close loop must stop here; a real game holds one drive.
pub const max_open_redbooks: usize = 16;
var live_redbooks: std.atomic.Value(usize) = .init(0);

// REDBOOK_* codes as src/mss.h defines them: STOPPED=0, PLAYING=1, PAUSED=2,
// ERROR=3. A live handle is never `.error` (no engine path stores it, so the
// position switch below still covers every state a handle can be in); the
// variant exists so the set is closed and the null-handle return in the API
// wrapper names the enum instead of a bare literal, as SMP_*/SEQ_* do.
pub const RedbookStatus = enum(u32) {
    stopped = 0,
    playing = 1,
    paused = 2,
    @"error" = 3, // REDBOOK_ERROR
};

/// The REDBOOK_ERROR code src/mss.h defines; returned when no handle is given.
pub const redbook_status_error: u32 = @backingInt(RedbookStatus.@"error");

/// Software Redbook (CD audio) emulation.
///
/// Modern systems rarely have CD drives, so OpenMiles emulates a Redbook
/// handle tracking play/pause state and positions without audio. Games that
/// check tracks or request playback proceed normally; games waiting for audio
/// see a present but silent drive.
pub const Redbook = struct {
    allocator: std.mem.Allocator,
    /// The disc has no tracks, so the current track is always 0; playback
    /// position is a disc offset in ms, not a track index.
    current_track: u32 = 0,
    /// Disc offset (ms) given to AIL_redbook_play. AIL_redbook_position counts
    /// from it: playing from 30 s reports 30 s, not zero.
    start_offset_ms: u32 = 0,
    track_end: u32 = 0,
    status: RedbookStatus = .stopped,
    volume: u32 = 127,
    /// Monotonic-clock reading (ms) when playback started; paired with nowMs()
    /// so position math is immune to system-time steps (NTP, manual change).
    play_start_ms: i64 = 0,
    paused_position_ms: i64 = 0,

    pub fn init(allocator: std.mem.Allocator) !*Redbook {
        if (!ceilings.claimSlot(&live_redbooks, max_open_redbooks)) {
            log("Redbook.init: refusing a handle: {d} are already open (the ceiling); close one before opening another\n", .{max_open_redbooks});
            return error.TooManyRedbooks;
        }
        errdefer ceilings.releaseSlot(&live_redbooks);
        const self = try allocator.create(Redbook);
        self.* = .{ .allocator = allocator };
        handle_registry.trackLiveHandle(.redbook, @intFromPtr(self));
        return self;
    }

    pub fn deinit(self: *Redbook) void {
        // Claim by address first, touching no field, as Sample.deinit
        // does: a repeat release names freed memory.
        if (!handle_registry.claimHandleRelease(.redbook, @intFromPtr(self))) {
            log("Redbook.deinit: this handle has already been released; the release is ignored\n", .{});
            return;
        }
        ceilings.releaseSlot(&live_redbooks);
        self.allocator.destroy(self);
    }

    pub fn play(self: *Redbook, start_ms: u32, end_ms: u32) void {
        // A repeat of the same play while playing (or paused on it) is the
        // same logical operation: restart the clock and position would
        // rewind a running CD track a second time. A different range is a
        // new play and restarts.
        if (self.status != .stopped and
            self.start_offset_ms == start_ms and
            self.track_end == end_ms)
        {
            return;
        }
        self.current_track = 0;
        self.start_offset_ms = start_ms;
        self.track_end = end_ms;
        self.status = .playing;
        self.play_start_ms = nowMs();
        self.paused_position_ms = start_ms;
    }

    pub fn stop(self: *Redbook) void {
        self.status = .stopped;
        self.current_track = 0;
        self.paused_position_ms = 0;
    }

    pub fn pause(self: *Redbook) void {
        if (self.status == .playing) {
            self.paused_position_ms = @as(i64, self.start_offset_ms) + (nowMs() - self.play_start_ms);
            self.status = .paused;
        }
    }

    pub fn resumePlayback(self: *Redbook) void {
        if (self.status == .paused) {
            self.play_start_ms = nowMs() - (self.paused_position_ms - @as(i64, self.start_offset_ms));
            self.status = .playing;
        }
    }

    pub fn getPosition(self: *Redbook) u32 {
        const clamp = struct {
            fn f(ms: i64) u32 {
                if (ms < 0) return 0;
                if (ms > std.math.maxInt(u32)) return std.math.maxInt(u32);
                return @intCast(ms);
            }
        }.f;
        return switch (self.status) {
            .playing => clamp(@as(i64, self.start_offset_ms) + (nowMs() - self.play_start_ms)),
            .paused => clamp(self.paused_position_ms),
            .stopped, .@"error" => 0,
        };
    }
};
