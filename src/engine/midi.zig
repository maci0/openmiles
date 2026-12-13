//! MIDI engine: MidiDriver loads SoundFont/DLS instruments and Sequence plays
//! XMIDI/SMF data, synthesizing through TSF/TML to the miniaudio output. Backs
//! the AIL_*_sequence MIDI surface.

const std = @import("std");
const root = @import("../root.zig");
const ma = @import("ma_c");
const tsf = @import("tsf_c");
const log = @import("../utils/logger.zig").log;
const io: std.Io = std.Io.Threaded.global_single_threaded.io();
const testing = std.testing;
const xmidi = @import("xmidi.zig");
const mss_math = @import("../utils/mss_math.zig");
const saturate = @import("../utils/saturate.zig");
// Leaf imports taken by path, not through the root hub (root.zig's
// limits.zig pattern): these leaves import only std and their siblings.
const fs_compat = @import("../utils/fs_compat.zig");
const maResultDescription = @import("../utils/ma_result.zig").maResultDescription;
const limits = @import("../utils/limits.zig");
const atomic64 = @import("../utils/atomic64.zig");
const alloc_mod = @import("../utils/allocator.zig");
const file_io = @import("../utils/file_io.zig");
// MsPosition owner (filter.zig pattern): taken from digital.zig directly,
// not through the root hub's Sample alias, so the one MsPosition type is
// shared without routing the sibling import through root.zig.
const digital = @import("digital.zig");

// tml_message lays its parameter union out as two bytes at offsets 6 and 7
// (key/control/program over velocity/control_value, pitch_bend the u16 over
// both; deps/tml.h, and the @cImport struct, whose union field sits right
// after `time`+`type`+`channel`), so the fields are read in place instead
// of through the openmiles_tml_get_* C thunks, which cannot inline across
// the C boundary and ran once per played event on the audio thread. The
// offset is derived from the translated struct's own fields at comptime,
// so a layout drift in the vendored header fails the build instead of
// reading the wrong byte.
const tml_param_off: usize = blk: {
    const names = @typeInfo(tsf.tml_message).@"struct".field_names;
    // Smallest offset among the fields after `channel` (index 2): the
    // parameter union. `next` is the last field and a pointer, so it can
    // only win this minimum if a field vanished entirely.
    var off: usize = std.math.maxInt(usize);
    for (names[3..]) |name| off = @min(off, @offsetOf(tsf.tml_message, name));
    break :blk off;
};
comptime {
    // The union sits at 6 on every target shipped here (time 4 + type 1 +
    // channel 1); anything else means the vendored layout moved and the
    // byte reads below would name the wrong parameter.
    if (tml_param_off != 6) @compileError("tml_message parameter union offset drifted from 6");
}

fn tmlFirstByte(m: *tsf.tml_message) u8 {
    return @as([*]const u8, @ptrCast(m))[tml_param_off];
}
fn tmlSecondByte(m: *tsf.tml_message) u8 {
    return @as([*]const u8, @ptrCast(m))[tml_param_off + 1];
}
fn tmlPitchBend(m: *tsf.tml_message) u16 {
    // Two byte loads, not a u16 load at offset 6: tml_message is 2-aligned
    // on the 32-bit target (see onRead), so offset 6 can be only 2-aligned
    // and a u16 access there is fine, but the byte form needs no alignment
    // assumption at all and matches the C field read on every endianness
    // (low byte first is the field value on little-endian hosts, which is
    // every shipped target; the old accessor returned the same field).
    const b: [*]const u8 = @ptrCast(m);
    return @as(u16, b[tml_param_off]) | (@as(u16, b[tml_param_off + 1]) << 8);
}

/// Note-on velocity (0..255 in the byte, 0..127 in practice) scaled to gain
/// with the exact division the render loop used inline, precomputed per byte
/// value: the table is built by the same `@floatFromInt(v) / 127.0` in
/// `f32`, so a lookup returns those bits verbatim instead of dividing per
/// note. (A stored reciprocal would change bits: 14 of 256 values differ.)
/// MIDI data bytes are 7-bit (0..127), so a byte above 127 clamps at full
/// gain instead of scaling past unity (255 -> 2.0). `pub` for the
/// channel-voice entry point in api/midi.zig, whose note-on divided per
/// call with the same `@min(b2,127)/127.0` the table holds bit for bit.
pub const velocityGain: [256]f32 = blk: {
    var table: [256]f32 = undefined;
    for (&table, 0..) |*g, v| g.* = @as(f32, @floatFromInt(@as(u8, @min(v, 127)))) / 127.0;
    break :blk table;
};

/// Wall-clock nanoseconds, for a deadline that has to expire on its own.
fn platformNowNs() i64 {
    return @intCast(std.Io.Timestamp.now(io, .awake).nanoseconds);
}

/// Most displaced banks queued for a later close. One entry per swap that
/// found a render still claimed, so a swap loop against a render that never
/// drains (parked in a callback) must stop here; past it the displaced bank
/// is closed by the swapping call instead of queued. A live swap queue holds
/// the banks of at most a few in-flight swaps.
const max_pending_bank_closes: usize = 16;

pub const MidiDriver = struct {
    allocator: std.mem.Allocator,
    // The audio thread renders from this pointer while the game thread can
    // replace or close the bank. tsf_close frees it, so closing the displaced
    // bank inline in a swap is a use-after-free while a sequence plays.
    //
    // A renderer claims the bank by bumping render_readers before loading the
    // pointer and drops the claim when done. A swap publishes the replacement,
    // then waits for zero claims before closing what it displaced. Only the
    // swapping thread waits; the audio thread never blocks. Every write goes
    // through swapSoundfont.
    //
    // Read via currentSoundfont(): a plain field read races the swap whatever
    // the pointer width. swapSoundfont's release store pairs with the acquire
    // load, and with the claim counter the reader bumps first.
    soundfont: ?*tsf.tsf = null,
    render_readers: std.atomic.Value(u32) = .init(0),
    soundfont_mutex: std.Io.Mutex = .init,
    // Banks a swap displaced while a render still held a claim. Closing one
    // would wait on a render that may itself wait on the swapping thread, so
    // it is queued here and closed by the next swap finding renders idle, or
    // by driver teardown. Delayed, not leaked; the delay is logged.
    // One pointer per displaced bank: a render that never drains grows this by
    // a pointer per swap instead of dropping a bank unclosed.
    pending_closes: std.ArrayListUnmanaged(*tsf.tsf) = .empty,
    master_volume: f32 = 1.0,
    // Atomic: setSampleRate writes it on the game thread (adopting the
    // engine rate at load) while onRead reads it on the audio thread via
    // msPerFrame, once per buffer. A cached plain f64 ms_per_frame would
    // tear on the 32-bit target (and skew from sample_rate); deriving it
    // from one atomic load keeps the pair coherent at one division per
    // buffer. 0 rate reports 0, as the former cached field did.
    sample_rate: std.atomic.Value(u32) = .init(44100),
    owns_soundfont: bool = true, // false when soundfont is borrowed (AIL_create_wave_synthesizer)
    // DLS reverb state (stored, not applied: TSF has no global reverb bus)
    dls_reverb_room_type: f32 = 0.0,
    dls_reverb_level: f32 = 0.0,
    dls_reverb_reflect_time: f32 = 0.0,
    // 6.5/6.6 AIL_DLS_*_reverb_levels: separate wet/dry pair (wet reuses
    // dls_reverb_level; dry defaults to fully-wet-passthrough 1.0).
    dls_reverb_dry_level: f32 = 1.0,
    // Approximate soundfont memory footprint, captured at load time
    soundfont_size_bytes: u32 = 0,
    // Source identity of `soundfont`, so a repeat load of the same source
    // returns the bank in place. A bank handle stays valid until unloaded, so
    // a second load of one file (a retry after a read error, a scene reload,
    // an "is it loaded?" check) must not close the bank the game holds and
    // return a second copy (one dangling handle per repeat). `soundfont_path`
    // is the owned resolved path; the image pair records a memory load. A
    // borrowed bank (AIL_create_wave_synthesizer) records neither, so a borrow
    // never answers a load.
    soundfont_path: ?[:0]u8 = null,
    // Address and length of the source image, so a retry with the same buffer
    // is recognised. forgetSoundfontImage clears this when the caller frees
    // the buffer, so a *different* image later allocated at that address is
    // not answered with this bank.
    soundfont_image_ptr: usize = 0,
    soundfont_image_size: u32 = 0,
    // Loads of `soundfont` not yet answered by an unload. Each repeat load
    // takes one, so N loads need N unloads before it closes:
    // load/load/unload/unload leaves the state one load and unload did.
    soundfont_refs: u32 = 0,
    // DLS processor callback (stored but not invoked; TSF has its own pipeline)
    dls_processor: usize = 0,
    // The driver AIL_DLS_open displaced as current MIDI driver, so
    // AIL_DLS_close can restore it instead of leaving no current driver.
    displaced_driver: ?*MidiDriver = null,
    // Driver-level MIDI callbacks (MSS registers these on HMDIDRIVER, not a
    // sequence): AILEVENTCB(hmi, seq, status, d1, d2) and AILTIMBRECB(hmi, bank, patch).
    // Fired from the audio thread (onRead), registered from the game thread.
    event_callback: std.atomic.Value(usize) = .init(0),
    timbre_callback: std.atomic.Value(usize) = .init(0),
    // DLS filter preferences stored for AIL_set_filter_DLS_preference /
    // AIL_filter_DLS_attribute round-tripping; last set wins.
    dls_filter_pref_cutoff: f32 = 0.0,
    dls_filter_pref_compression: f32 = 0.0,

    pub fn init(allocator: std.mem.Allocator) !*MidiDriver {
        const self = try allocator.create(MidiDriver);
        self.* = .{
            .allocator = allocator,
            .soundfont = null,
        };
        // A close claims through the table, so an untracked device could never
        // be closed (refused as already-closed, driver and soundfont alive for
        // the process life). Fail the open instead, as a digital driver whose
        // table append failed does.
        if (!root.registerMidiDriver(self)) {
            self.deinit();
            return error.MidiDriverUntrackable;
        }
        root.setLastMidiDriver(self);
        return self;
    }

    pub fn deinit(self: *MidiDriver) void {
        root.clearLastMidiDriver(self);
        root.unregisterMidiDriver(self);
        releaseAllChannels(@ptrCast(self));
        // No later swap can drain pending_closes at teardown, so close every
        // pending bank here. A driver close stops its sequences first
        // (destroyMidiDriver), so no render claim remains.
        self.swapSoundfont(null, true);
        for (self.pending_closes.items) |sf| tsf.tsf_close(sf);
        self.pending_closes.deinit(self.allocator);
        self.clearSoundfontSource();
        self.allocator.destroy(self);
    }

    /// Claim the soundfont for rendering, or null when none is loaded. Every
    /// non-null claim pairs with releaseSoundfontClaim, which tells a
    /// concurrent swap the bank is idle enough to close.
    pub fn claimSoundfont(self: *MidiDriver) ?*tsf.tsf {
        _ = self.render_readers.fetchAdd(1, .seq_cst);
        const sf = self.currentSoundfont();
        if (sf == null) self.releaseSoundfontClaim();
        return sf;
    }

    pub fn releaseSoundfontClaim(self: *MidiDriver) void {
        _ = self.render_readers.fetchSub(1, .seq_cst);
    }

    /// The bank the driver holds, or null. Acquire pairs with swapSoundfont's
    /// release store, so a renderer sees the bank loaded at its claim or its
    /// replacement, never a half-written pointer.
    pub fn currentSoundfont(self: *const MidiDriver) ?*tsf.tsf {
        return @atomicLoad(?*tsf.tsf, &self.soundfont, .acquire);
    }

    /// Publish `next` as the driver's soundfont and close the one it replaces
    /// once in-flight renders finish with it. The displaced bank is closed only
    /// if owned (the flag as it stood before this call).
    pub fn swapSoundfont(self: *MidiDriver, next: ?*tsf.tsf, next_owned: bool) void {
        // Publish under the lock so two concurrent swaps cannot both take the
        // same displaced bank, then unlock before waiting: a render thread may
        // call into its own swap from a sequence or driver callback, so holding
        // the lock across the wait deadlocks (render blocks on the mutex, this
        // thread on the render's claim).
        self.soundfont_mutex.lockUncancelable(io);
        const displaced = self.publishSoundfontLocked(next, next_owned);
        self.soundfont_mutex.unlock(io);
        self.closeWhenIdle(displaced);
    }

    /// Publish under `soundfont_mutex` (held by the caller); returns the
    /// displaced owned bank to close once in-flight renders finish.
    fn publishSoundfontLocked(self: *MidiDriver, next: ?*tsf.tsf, next_owned: bool) ?*tsf.tsf {
        const previous = @atomicLoad(?*tsf.tsf, &self.soundfont, .acquire);
        const previous_owned = self.owns_soundfont;
        @atomicStore(?*tsf.tsf, &self.soundfont, next, .release);
        self.owns_soundfont = next_owned;
        return if (previous != next and previous_owned) previous else null;
    }

    /// Close `candidate` (and any bank an earlier swap could not close) once no
    /// render holds a claim. A render outliving the budget is not waited for:
    /// it may sit in a callback blocked on this thread, and a bounded return
    /// beats a wedged process with a spinning audio thread. The next swap or
    /// teardown finding renders idle closes the bank.
    fn closeWhenIdle(self: *MidiDriver, candidate: ?*tsf.tsf) void {
        // A bank whose queue append fails stays with this call, not dropped:
        // the drain below closes it when readers go idle.
        var stranded: ?*tsf.tsf = null;
        if (candidate) |sf| {
            self.soundfont_mutex.lockUncancelable(io);
            defer self.soundfont_mutex.unlock(io);
            if (self.pending_closes.items.len >= max_pending_bank_closes) {
                // Past the ceiling the bank is not queued: it stays with
                // this call and is closed by the drain below (or inline
                // when the queue is empty), never stranded unclosed.
                log("MidiDriver: {d} displaced banks are already pending (the ceiling); this bank is closed by the swapping call instead\n", .{self.pending_closes.items.len});
                stranded = sf;
            } else self.pending_closes.append(self.allocator, sf) catch |err| {
                log("MidiDriver: cannot queue a displaced bank for a later close ({any}); it is closed by this call once readers go idle\n", .{err});
                stranded = sf;
            };
        }

        // Take the list under the lock, close outside it: a callback reached
        // from tsf_close's teardown must not find the driver lock held.
        var to_close: std.ArrayListUnmanaged(*tsf.tsf) = .empty;
        defer to_close.deinit(self.allocator);
        self.soundfont_mutex.lockUncancelable(io);
        to_close = self.pending_closes;
        self.pending_closes = .empty;
        self.soundfont_mutex.unlock(io);
        if (to_close.items.len == 0) {
            // A bank refused a queue slot (append failure or the ceiling)
            // stays with this call; with the queue empty no drain runs, so
            // close it here, outside the lock.
            if (stranded) |sf| tsf.tsf_close(sf);
            return;
        }

        if (!self.waitForIdleReaders()) {
            self.soundfont_mutex.lockUncancelable(io);
            // `to_close`'s backing is freed on return, so a bank left only
            // there is stranded (leaked, never closed). Reserve room for every
            // requeued bank before moving any: both lists mutate only under
            // this lock, so appendAssumeCapacity cannot fail. If the
            // reservation fails, close the whole taken list (plus `stranded`)
            // after the unlock: a close under a possibly-live render, the
            // trade deinit makes for banks pending at teardown, but never with
            // soundfont_mutex held and never stranded.
            const stranded_count: usize = @intFromBool(stranded != null);
            const needed = self.pending_closes.items.len +| to_close.items.len +| stranded_count;
            var close_all = false;
            if (needed > max_pending_bank_closes) {
                // Requeueing every bank would pass the ceiling (a bank the
                // queue refused, plus the drained list): close them now
                // rather than grow past it or strand one unclosed.
                log("MidiDriver: requeueing {d} displaced bank(s) would pass the {d}-bank pending ceiling; they are closed now rather than stranded\n", .{ to_close.items.len + stranded_count, max_pending_bank_closes });
                close_all = true;
            } else self.pending_closes.ensureTotalCapacity(self.allocator, needed) catch |err| {
                log("MidiDriver: cannot reserve room to requeue {d} displaced bank(s) for a later close ({any}); they are closed now rather than stranded\n", .{ to_close.items.len + stranded_count, err });
                close_all = true;
            };
            if (!close_all) {
                for (to_close.items) |sf| self.pending_closes.appendAssumeCapacity(sf);
                if (stranded) |sf| {
                    self.pending_closes.appendAssumeCapacity(sf);
                    stranded = null;
                }
            }
            const kept = self.pending_closes.items.len;
            self.soundfont_mutex.unlock(io);
            if (close_all) {
                if (stranded) |sf| tsf.tsf_close(sf);
                for (to_close.items) |sf| tsf.tsf_close(sf);
            }
            log("MidiDriver: a render still holds a displaced bank after {d} ms; {d} bank(s) stay pending until the next swap\n", .{ swap_wait_budget_ms, kept });
            return;
        }
        if (stranded) |sf| tsf.tsf_close(sf);
        for (to_close.items) |sf| tsf.tsf_close(sf);
    }

    /// How long a swap waits for in-flight renders before giving up on closing
    /// the displaced bank. One render is a single audio buffer, so a render
    /// this far past it is parked, not rendering.
    const swap_wait_budget_ms: u64 = 500;
    const swap_wait_budget_ns: i64 = @intCast(swap_wait_budget_ms * std.time.ns_per_ms);
    // Gap between claim checks: long enough not to spin a core the audio
    // thread needs, short enough that a render already on its way out still
    // lets the bank close promptly.
    const swap_retry_sleep_ns: i64 = @intCast(100 * std.time.ns_per_us);

    /// Whether every render claim dropped within the budget. The deadline uses
    /// the platform clock, not the library clock: virtual time moves only when
    /// a test steps it, so a wait on it would never time out.
    fn waitForIdleReaders(self: *const MidiDriver) bool {
        return self.waitForIdleReadersUntil(platformNowNs());
    }

    /// The wait loop against a supplied start, so a test can drive it with
    /// an already-expired deadline instead of waiting out the budget.
    /// `budget_ns` is the window still allowed from `started_ns`; passing
    /// the budget itself (as production does) is the shipped wait.
    fn waitForIdleReadersUntil(self: *const MidiDriver, started_ns: i64) bool {
        const deadline = started_ns +| swap_wait_budget_ns;
        // A refused sleep must not be read as "renders finished": report it
        // once, then keep waiting on the deadline alone, which still bounds
        // the wait.
        var sleep_reported = false;
        while (self.render_readers.load(.seq_cst) != 0) {
            if (platformNowNs() >= deadline) return false;
            io.sleep(.fromNanoseconds(swap_retry_sleep_ns), .awake) catch |err| {
                if (!sleep_reported) {
                    sleep_reported = true;
                    log("MidiDriver.waitForIdleReaders: the retry sleep failed ({any}); waiting on the deadline alone\n", .{err});
                }
            };
        }
        return true;
    }

    /// Forget the loaded soundfont's source, so the next load of it is a real
    /// load, not a repeat. The reported size goes too: AIL_DLS_get_info returns
    /// it unconditionally, so a stale length would report an unloaded bank's
    /// size whenever the new one's cannot be read.
    /// Caller holds `soundfont_mutex`; the load/unload paths publish and
    /// clear in one hold instead.
    fn clearSoundfontSourceLocked(self: *MidiDriver) void {
        if (self.soundfont_path) |p| self.allocator.free(p);
        self.soundfont_path = null;
        self.soundfont_image_ptr = 0;
        self.soundfont_image_size = 0;
        self.soundfont_size_bytes = 0;
        self.soundfont_refs = 0;
    }

    pub fn clearSoundfontSource(self: *MidiDriver) void {
        self.soundfont_mutex.lockUncancelable(io);
        defer self.soundfont_mutex.unlock(io);
        self.clearSoundfontSourceLocked();
    }

    /// The loaded bank's recorded size, read under the mutex that guards it,
    /// so AIL_DLS_get_info cannot tear against a concurrent load/unload.
    pub fn soundfontSize(self: *MidiDriver) u32 {
        self.soundfont_mutex.lockUncancelable(io);
        defer self.soundfont_mutex.unlock(io);
        return self.soundfont_size_bytes;
    }

    /// The bank already loaded from `filename` (resolved as loadSoundfont
    /// records paths), or null. A load via the file callbacks has no image
    /// identity (its buffer is released on return and forgetSoundfontImage
    /// dropped the record), so repeat loads match on the name.
    fn soundfontFromFilename(self: *const MidiDriver, filename: []const u8) ?*tsf.tsf {
        if (self.soundfont_path == null) return null;
        // Resolve into a stack buffer: this runs on every repeat load, and a
        // heap dupe + free per call is churn. A name that does not fit or
        // cannot be resolved is compared verbatim, which is what the resolver
        // returns for it anyway.
        var resolved_buf: [std.fs.max_path_bytes]u8 = undefined;
        const resolved = fs_compat.maybeResolveCaseInsensitivePath(filename, &resolved_buf) orelse filename;
        // A match keeps the bank: the earlier load's handle is still live.
        const p = self.soundfont_path orelse return null;
        if (!fs_compat.pathEql(p, resolved)) return null;
        return self.currentSoundfont();
    }

    /// The bank `filename` names if already loaded, with a reference taken, or
    /// null when it must be loaded. AIL_DLS_load_file checks this before
    /// reading, so a second load neither rereads the file nor closes the bank
    /// the game holds and returns a second copy.
    pub fn retainSoundfontForFile(self: *MidiDriver, filename: []const u8) ?*anyopaque {
        self.soundfont_mutex.lockUncancelable(io);
        defer self.soundfont_mutex.unlock(io);
        const sf = self.soundfontFromFilename(filename) orelse return null;
        self.soundfont_refs += 1;
        return @ptrCast(sf);
    }

    /// Record `filename` as the loaded bank's source, so a later load of it is
    /// a repeat. Call after the bank is in place, since loadSoundfontImage
    /// clears the record as it installs one.
    pub fn adoptSoundfontFilename(self: *MidiDriver, filename: []const u8) !void {
        const resolved = try fs_compat.dupeResolvedPathZ(self.allocator, filename);
        self.soundfont_mutex.lockUncancelable(io);
        defer self.soundfont_mutex.unlock(io);
        if (self.soundfont_path) |p| self.allocator.free(p);
        self.soundfont_path = resolved;
    }

    /// Record `data` of `size` bytes as the loaded bank's source, so a later
    /// load of the same buffer is a repeat. Call after the bank is in place,
    /// since a load clears the record as it installs one.
    pub fn adoptSoundfontImage(self: *MidiDriver, data: [*c]const u8, size: u32) void {
        self.soundfont_mutex.lockUncancelable(io);
        defer self.soundfont_mutex.unlock(io);
        self.soundfont_image_ptr = @intFromPtr(data);
        self.soundfont_image_size = size;
    }

    /// The bank already loaded from the image at `data` of `size` bytes, or
    /// null. Identity is the pointer and length adoptSoundfontImage recorded
    /// (SHA-256 of a multi-MB image per repeat load cost O(image)). A different
    /// image later allocated at this address is excluded by
    /// forgetSoundfontImage clearing the record, a different size by the
    /// length check.
    pub fn soundfontFromImage(self: *const MidiDriver, data: [*c]const u8, size: u32) ?*tsf.tsf {
        if (self.soundfont_image_ptr != @intFromPtr(data)) return null;
        if (self.soundfont_image_size != size) return null;
        const sf = self.currentSoundfont() orelse return null;
        return sf;
    }

    /// Drop the image identity of a bank whose source buffer the caller is
    /// about to free, keeping the bank. AIL_DLS_load_file's VFS path frees its
    /// image buffer on return; a recorded address would key a live bank to
    /// freed memory and answer a different image later allocated there with
    /// this bank. Refs are untouched, so the bank still closes on the last
    /// matching unload.
    pub fn forgetSoundfontImage(self: *MidiDriver, data: [*c]const u8, size: u32) void {
        self.soundfont_mutex.lockUncancelable(io);
        defer self.soundfont_mutex.unlock(io);
        if (self.soundfont_image_ptr != @intFromPtr(data)) return;
        if (self.soundfont_image_size != size) return;
        self.soundfont_image_ptr = 0;
        self.soundfont_image_size = 0;
    }

    /// Milliseconds of MIDI time per output frame. With no output rate,
    /// 1000/rate is infinity, which the render loop would add to the playback clock,
    /// making later positions INF, NaN, or saturated. Reports 0 then, which
    /// renders the buffer without advancing MIDI time.
    pub fn msPerFrame(self: *const MidiDriver) f64 {
        const rate = self.sample_rate.load(.acquire);
        return if (rate == 0) 0 else 1000.0 / @as(f64, @floatFromInt(rate));
    }

    pub fn setSampleRate(self: *MidiDriver, rate: u32) void {
        self.sample_rate.store(rate, .release);
    }

    /// Every hydra index the vendored tsf dereferences must name an existing
    /// record, in ascending order, before tsf_load_memory sees the image. tsf
    /// walks preset->bag->gen and inst->bag->gen chains with indices straight
    /// from the file (`pphdr[1].presetBagNdx`, `ppbag[1].genNdx`, and
    /// `&hydra->shdrs[genAmount]` for GenSampleID, never bound-checked),
    /// treating each record's index as the next record's start. A GenSampleID
    /// naming sample 9999 of a two-record shdr table does not fail the load: it
    /// reads a fabricated tsf_hydra_shdr from adjacent heap into the region the
    /// game synthesizes from; a bag index past its table walks the preset
    /// tables the same way. The check is the SF2 spec's shape (each index names
    /// the next level's first record, tables end with a terminal record,
    /// fields only ascend), so a conforming bank passes and a non-conforming
    /// one is refused here, with the previous bank in place. A non-`sfbk` RIFF
    /// image is left to tsf, which rejects it.
    fn validateSf2Hydra(image: []const u8) bool {
        if (image.len < 12 or !std.mem.eql(u8, image[0..4], "RIFF") or !std.mem.eql(u8, image[8..12], "sfbk")) return true;
        const riff_end: usize = @min(image.len, 8 +| @as(usize, std.mem.readInt(u32, image[4..8], .little)));
        // pdta subchunk payloads, found as tsf's chunk walk does: a LIST of
        // type `pdta`, each table the last chunk of its name (tsf replaces an
        // earlier table with a repeated chunk, allocation aside).
        const Chunk = struct { data: []const u8 = &.{}, seen: bool = false };
        var phdr: Chunk = .{};
        var pbag: Chunk = .{};
        var pgen: Chunk = .{};
        var inst: Chunk = .{};
        var ibag: Chunk = .{};
        var igen: Chunk = .{};
        var shdr: Chunk = .{};
        // Sample count (16-bit samples) tsf converts from the first `smpl`
        // chunk of the first `sdta` list; its walk skips later ones, so this
        // length bounds the bank's samples.
        var smpl_samples: ?u32 = null;
        var pos: usize = 12;
        while (pos + 8 <= riff_end) {
            const id = image[pos..][0..4];
            const size: usize = std.mem.readInt(u32, image[pos + 4 ..][0..4], .little);
            const body = pos + 8;
            if (body +| size > riff_end) break;
            // A LIST smaller than its 4-byte type is refused, not skipped:
            // tsf subtracts the type from the size (underflow) and walks the
            // tables anyway, so skipping here validated different tables
            // than tsf parsed. Refusing keeps the two walks on one image.
            if (std.mem.eql(u8, id, "LIST") and size < 4) return false;
            if (std.mem.eql(u8, id, "LIST") and size >= 4 and std.mem.eql(u8, image[body..][0..4], "sdta") and smpl_samples == null) {
                var sub = body + 4;
                const sub_end = body + size;
                while (sub + 8 <= sub_end) {
                    const sub_id = image[sub..][0..4];
                    const sub_size: usize = std.mem.readInt(u32, image[sub + 4 ..][0..4], .little);
                    const sub_body = sub + 8;
                    if (sub_body +| sub_size > sub_end) break;
                    if (std.mem.eql(u8, sub_id, "smpl") and sub_size >= 2) {
                        smpl_samples = @intCast(sub_size / 2);
                        break;
                    }
                    // No RIFF word-alignment pad: tsf's walk advances by the
                    // declared size alone, so mirroring it keeps this
                    // validator on the tables tsf actually parses. An odd
                    // chunk desyncs both walks together (tsf then refuses).
                    sub += 8 + sub_size;
                }
            }
            if (std.mem.eql(u8, id, "LIST") and size >= 4 and std.mem.eql(u8, image[body..][0..4], "pdta")) {
                var sub = body + 4;
                const sub_end = body + size;
                while (sub + 8 <= sub_end) {
                    const sub_id = image[sub..][0..4];
                    const sub_size: usize = std.mem.readInt(u32, image[sub + 4 ..][0..4], .little);
                    const sub_body = sub + 8;
                    if (sub_body +| sub_size > sub_end) break;
                    const payload = image[sub_body .. sub_body + sub_size];
                    if (std.mem.eql(u8, sub_id, "phdr")) phdr = .{ .data = payload, .seen = true } else if (std.mem.eql(u8, sub_id, "pbag")) pbag = .{ .data = payload, .seen = true } else if (std.mem.eql(u8, sub_id, "pgen")) pgen = .{ .data = payload, .seen = true } else if (std.mem.eql(u8, sub_id, "inst")) inst = .{ .data = payload, .seen = true } else if (std.mem.eql(u8, sub_id, "ibag")) ibag = .{ .data = payload, .seen = true } else if (std.mem.eql(u8, sub_id, "igen")) igen = .{ .data = payload, .seen = true } else if (std.mem.eql(u8, sub_id, "shdr")) shdr = .{ .data = payload, .seen = true };
                    sub += 8 + sub_size;
                }
            }
            pos += 8 + size;
        }
        // tsf builds presets only when every indexed table exists and reads
        // only whole-record tables, so it refuses a missing or ragged table
        // itself. pmod and imod are never dereferenced, so not required.
        // A zero-record table is not refused by tsf: it mallocs zero bytes
        // and walks bag/gen/index chains from the result (phdr alone is
        // saved by its `phdrNum < 1` check), so each table must hold at
        // least its terminal record; the count check below refuses zero
        // wherever every table is present.
        const Table = struct {
            data: []const u8,
            rec_size: usize,
            fn count(self: @This()) ?usize {
                if (self.data.len == 0 or self.data.len % self.rec_size != 0) return null;
                return self.data.len / self.rec_size;
            }
            fn u16at(self: @This(), record: usize, off: usize) u16 {
                return std.mem.readInt(u16, self.data[record * self.rec_size + off ..][0..2], .little);
            }
        };
        const required = [_]Table{
            .{ .data = phdr.data, .rec_size = 38 },
            .{ .data = pbag.data, .rec_size = 4 },
            .{ .data = pgen.data, .rec_size = 4 },
            .{ .data = inst.data, .rec_size = 22 },
            .{ .data = ibag.data, .rec_size = 4 },
            .{ .data = igen.data, .rec_size = 4 },
            .{ .data = shdr.data, .rec_size = 46 },
        };
        if (!phdr.seen or !pbag.seen or !pgen.seen or !inst.seen or !ibag.seen or !igen.seen or !shdr.seen) return true;
        var counts: [required.len]usize = undefined;
        for (required, 0..) |t, i| {
            counts[i] = t.count() orelse return true;
        }
        // Zero records in any table: tsf mallocs zero bytes for it and
        // walks chains from the result, so refuse here like the zero phdr
        // the existing test covers (tsf's phdr-only guard does not cover
        // pbag/pgen/inst/ibag/igen/shdr).
        for (counts) |c| {
            if (c == 0) return false;
        }
        const phdr_t = required[0];
        const pbag_t = required[1];
        const pgen_t = required[2];
        const inst_t = required[3];
        const ibag_t = required[4];
        const igen_t = required[5];
        const n_phdr = counts[0];
        const n_pbag = counts[1];
        const n_pgen = counts[2];
        const n_inst = counts[3];
        const n_ibag = counts[4];
        const n_igen = counts[5];
        const n_shdr = counts[6];
        // Each index field must stay inside the table it indexes and never
        // descend: tsf's end pointer for a record is the next record's field,
        // so a descent walks its loop through memory outside the table.
        const IndexChain = struct {
            fn ok(table: Table, records: usize, off: usize, limit: usize) bool {
                var prev_ok: ?u16 = null;
                for (0..records) |r| {
                    const v = table.u16at(r, off);
                    if (v >= limit) return false;
                    if (prev_ok) |p| {
                        if (v < p) return false;
                    }
                    prev_ok = v;
                }
                return true;
            }
        };
        // Bag fields name a bag tsf dereferences (plus the one after), so they
        // stay inside their tables. Gen fields are only end pointers (the
        // terminal bag's gen index is the gen count in a conforming bank), so
        // they may equal it.
        if (!IndexChain.ok(phdr_t, n_phdr, 24, n_pbag)) return false;
        if (!IndexChain.ok(pbag_t, n_pbag, 0, n_pgen + 1)) return false;
        if (!IndexChain.ok(inst_t, n_inst, 20, n_ibag)) return false;
        if (!IndexChain.ok(ibag_t, n_ibag, 0, n_igen + 1)) return false;
        // The two generator operands tsf turns into table lookups. It bounds
        // Instrument itself but not sample (the read above). Both must name
        // a real record, not the terminal one: tsf reads the record after
        // the named one (`pinst[1].instBagNdx`, `nextShdr`) without a check,
        // so a terminal operand dereferences one record past the table.
        for (0..n_pgen) |r| {
            if (pgen_t.u16at(r, 0) == 41 and pgen_t.u16at(r, 2) >= n_inst - 1) return false;
        }
        for (0..n_igen) |r| {
            if (igen_t.u16at(r, 0) == 53 and igen_t.u16at(r, 2) >= n_shdr - 1) return false;
        }
        // Sample extents tsf trusts at render time. Its region fixup adds a
        // sample's start/end/loop offsets to the zone's address generators
        // (unsigned, unchecked) and clamps only loop end and sample end to the
        // converted sample count. A start past the buffer is silent, but a
        // start inside with end at or past the count reads one float past the
        // allocation at the last-sample interpolation step (the fixup's own
        // `end++` makes even `count - 1` read past), and a negative address
        // offset wraps the start below zero into a wild read. So bound every
        // non-terminal sample header to the `smpl` data less the two samples
        // that step needs in signed arithmetic, and validate each region
        // tsf would build (preset zone x instrument zone, global zones
        // included) with every address offset from both levels summed the
        // way tsf sums them (preset gens merged over instrument gens,
        // coarse forms shifted by 15). Summing matters: a preset offset
        // and an instrument offset can each stay inside the samples alone
        // and together wrap the start below zero, and a coarse unit is
        // 32768 samples. tsf refuses a bank with no `smpl` chunk itself,
        // so its headers are left alone.
        if (smpl_samples) |n_smpl| {
            const u32at = struct {
                fn f(t: Table, record: usize, off: usize) u32 {
                    return std.mem.readInt(u32, t.data[record * t.rec_size + off ..][0..4], .little);
                }
            }.f;
            for (0..n_shdr - 1) |r| {
                const start = u32at(required[6], r, 20);
                const end = u32at(required[6], r, 24);
                const start_loop = u32at(required[6], r, 28);
                const end_loop = u32at(required[6], r, 32);
                if (n_smpl < 2 or start > n_smpl - 2 or end > n_smpl - 2) return false;
                if (end_loop != 0 and (start_loop > end or end_loop > end)) return false;
            }
            // Per-region summed validation, mirroring tsf's preset walk with
            // the same global-zone rule (a preset/instrument's first bag is
            // global when it holds more than one bag and its first bag has
            // no Instrument/SampleID generator). Each generator list is
            // applied with tsf's `amount != 0` gate: a zero amount applies
            // nothing, so it cannot move an extent.
            const bound: i64 = @as(i64, @intCast(n_smpl)) - 2;
            const Offsets = struct { start: i64 = 0, end: i64 = 0, loop_start: i64 = 0, loop_end: i64 = 0 };
            const applyGens = struct {
                fn f(table: Table, first: usize, last: usize, out: *Offsets) void {
                    for (first..last) |r| {
                        const raw = table.u16at(r, 2);
                        if (raw == 0) continue;
                        const amt_signed: i16 = @bitCast(raw);
                        const amt: i64 = amt_signed;
                        switch (table.u16at(r, 0)) {
                            0 => out.start += amt,
                            1 => out.end += amt,
                            2 => out.loop_start += amt,
                            3 => out.loop_end += amt,
                            4 => out.start += amt << 15,
                            12 => out.end += amt << 15,
                            45 => out.loop_start += amt << 15,
                            50 => out.loop_end += amt << 15,
                            else => {},
                        }
                    }
                }
            }.f;
            const findGen = struct {
                fn f(table: Table, first: usize, last: usize, oper: u16) ?u16 {
                    for (first..last) |r| {
                        if (table.u16at(r, 0) == oper) return table.u16at(r, 2);
                    }
                    return null;
                }
            }.f;
            for (0..n_phdr - 1) |p| {
                const p_bag_lo: usize = phdr_t.u16at(p, 24);
                const p_bag_hi: usize = phdr_t.u16at(p + 1, 24);
                var p_off = Offsets{};
                var p_from = p_bag_lo;
                if (p_bag_hi -| p_bag_lo > 1 and findGen(pgen_t, pbag_t.u16at(p_bag_lo, 0), pbag_t.u16at(p_bag_lo + 1, 0), 41) == null) {
                    applyGens(pgen_t, pbag_t.u16at(p_bag_lo, 0), pbag_t.u16at(p_bag_lo + 1, 0), &p_off);
                    p_from = p_bag_lo + 1;
                }
                var pb = p_from;
                while (pb < p_bag_hi) : (pb += 1) {
                    const pg_lo: usize = pbag_t.u16at(pb, 0);
                    const pg_hi: usize = pbag_t.u16at(pb + 1, 0);
                    const inst_idx = findGen(pgen_t, pg_lo, pg_hi, 41) orelse continue;
                    if (inst_idx >= n_inst - 1) continue;
                    var zone = p_off;
                    applyGens(pgen_t, pg_lo, pg_hi, &zone);
                    const i_bag_lo: usize = inst_t.u16at(inst_idx, 20);
                    const i_bag_hi: usize = inst_t.u16at(inst_idx + 1, 20);
                    var i_off = Offsets{};
                    var i_from = i_bag_lo;
                    if (i_bag_hi -| i_bag_lo > 1 and findGen(igen_t, ibag_t.u16at(i_bag_lo, 0), ibag_t.u16at(i_bag_lo + 1, 0), 53) == null) {
                        applyGens(igen_t, ibag_t.u16at(i_bag_lo, 0), ibag_t.u16at(i_bag_lo + 1, 0), &i_off);
                        i_from = i_bag_lo + 1;
                    }
                    var ib = i_from;
                    while (ib < i_bag_hi) : (ib += 1) {
                        const ig_lo: usize = ibag_t.u16at(ib, 0);
                        const ig_hi: usize = ibag_t.u16at(ib + 1, 0);
                        const shdr_idx = findGen(igen_t, ig_lo, ig_hi, 53) orelse continue;
                        if (shdr_idx >= n_shdr - 1) continue;
                        var total = zone;
                        total.start += i_off.start;
                        total.end += i_off.end;
                        total.loop_start += i_off.loop_start;
                        total.loop_end += i_off.loop_end;
                        applyGens(igen_t, ig_lo, ig_hi, &total);
                        const sh = required[6];
                        const s0: i64 = @intCast(std.mem.readInt(u32, sh.data[shdr_idx * 46 + 20 ..][0..4], .little));
                        const e0: i64 = @intCast(std.mem.readInt(u32, sh.data[shdr_idx * 46 + 24 ..][0..4], .little));
                        const sl0: i64 = @intCast(std.mem.readInt(u32, sh.data[shdr_idx * 46 + 28 ..][0..4], .little));
                        const el0: i64 = @intCast(std.mem.readInt(u32, sh.data[shdr_idx * 46 + 32 ..][0..4], .little));
                        const start = s0 + total.start;
                        const end = e0 + total.end;
                        if (start < 0 or start > bound or end < 0 or end > bound) return false;
                        // tsf reads a summed end of zero as "the whole
                        // converted buffer" (`end = fontSampleCount`), and
                        // its interpolation step then reads one float past
                        // that allocation. An empty extent refuses.
                        if (end == 0) return false;
                        // tsf's loop fixup, in its unsigned arithmetic:
                        // region.start is already in bounds by the check
                        // above. Loop adjustment applies only when the
                        // named end_loop header field is nonzero (tsf
                        // compares the sample header's loop end there);
                        // tsf clamps loop_end to end and loop_start to
                        // end_loop, then render reads within
                        // [start, end] when a loop-start lands before the
                        // region start in unsigned math it wraps past end.
                        if (el0 != 0) {
                            const ls: i64 = sl0 + total.loop_start;
                            const le: i64 = el0 + total.loop_end;
                            if (ls < 0 or le < 0) return false;
                            const le_clamped: i64 = @min(le, @min(end, bound));
                            if (le_clamped < start) {
                                if (ls >= start) return false;
                            } else if (ls < start or ls > le_clamped) {
                                return false;
                            }
                        }
                    }
                }
            }
        }
        return true;
    }

    pub fn loadSoundfont(self: *MidiDriver, filename: []const u8) !void {
        // The repeat check, the tsf load and the install run in one hold, so
        // concurrent repeat loads cannot each pass the check and load a
        // second bank (the first install then records refs=1 under the
        // second, leaking it). The displaced close waits outside: it locks
        // again and may wait on renders.
        self.soundfont_mutex.lockUncancelable(io);
        const displaced = self.loadSoundfontLocked(filename) catch |err| {
            self.soundfont_mutex.unlock(io);
            return err;
        };
        self.soundfont_mutex.unlock(io);
        self.closeWhenIdle(displaced);
    }

    fn loadSoundfontLocked(self: *MidiDriver, filename: []const u8) !?*tsf.tsf {
        const path_z = try fs_compat.dupeResolvedPathZ(self.allocator, filename);
        const already = if (self.soundfont_path) |p| fs_compat.pathEql(p, path_z) and self.currentSoundfont() != null else false;
        if (already) {
            // Already loaded: keep the bank. Replacing it would close the
            // handle the game holds, costing one dangling handle and a second
            // bank copy per repeat. Nothing else the load does applies.
            log("loadSoundfont: '{s}' is already loaded; the bank in place is kept\n", .{filename});
            self.allocator.free(path_z);
            self.soundfont_refs += 1;
            return null;
        }
        // Read here, not via tsf_load_filename: its fopen reads the name in
        // the process ANSI code page on Windows, so a bank under
        // "Juegos\Aventura Épica\" was looked up with every character outside
        // that code page replaced and failed on an existing file. This reader
        // takes the library's UTF-8 path and opens it as UTF-16;
        // tsf_load_memory keeps the bytes only during the load, so the buffer
        // is freed on the way out.
        const image = file_io.readWholeFile(path_z) catch |err| {
            log("loadSoundfont: cannot read '{s}' ({any})\n", .{ filename, err });
            self.allocator.free(path_z);
            return error.SoundFontLoadFailed;
        };
        defer alloc_mod.global_allocator.free(image);
        // tsf_load_memory takes a C `int`; a larger bank cannot go through
        // it, and truncating would hand tsf a header without its chunks.
        if (image.len > std.math.maxInt(c_int)) {
            log("loadSoundfont: '{s}' is {d} bytes, past what a C int length carries\n", .{ filename, image.len });
            self.allocator.free(path_z);
            return error.SoundFontLoadFailed;
        }
        if (!validateSf2Hydra(image)) {
            log("loadSoundfont: '{s}' names hydra records past their tables; refusing the bank before tsf reads it\n", .{filename});
            self.allocator.free(path_z);
            return error.SoundFontLoadFailed;
        }
        // Load the replacement before releasing the old one: a failed load
        // leaves the driver playing the previous soundfont, not silent.
        const loaded = tsf.tsf_load_memory(image.ptr, @intCast(image.len));
        if (loaded == null) {
            log("loadSoundfont: tsf_load_memory rejected '{s}' ({d} bytes); the previous bank stays loaded\n", .{ filename, image.len });
            self.allocator.free(path_z);
            return error.SoundFontLoadFailed;
        }
        self.adoptOutputRate();
        // Configure before publishing: a render the moment the swap lands
        // reads the output format, so setting it afterwards races that render.
        tsf.tsf_set_output(loaded, tsf.TSF_STEREO_INTERLEAVED, saturate.satI32(@floatFromInt(self.sample_rate.load(.acquire))), 0);
        const displaced = self.publishSoundfontLocked(loaded, true);
        self.clearSoundfontSourceLocked();
        self.soundfont_path = path_z;
        self.soundfont_refs = 1;
        // AIL_DLS_get_info reports the image size; record it rather than
        // re-stat the file. `image.len` is already within readWholeFile's
        // cap; the u32 clamp is the only step a stat length would need.
        self.soundfont_size_bytes = @intCast(@min(image.len, @as(usize, std.math.maxInt(u32))));
        return displaced;
    }

    /// Load a DLS/SF2 image, or return the bank already loaded from this
    /// buffer. The first load's handle stays live, so a retried memory load
    /// cannot leave the game holding a closed one.
    pub fn loadSoundfontImage(self: *MidiDriver, data: [*c]const u8, size: u32) !*tsf.tsf {
        // As in loadSoundfont: one hold covers the repeat check, the tsf
        // load and the install; the displaced close waits outside it.
        self.soundfont_mutex.lockUncancelable(io);
        const installed = self.loadSoundfontImageLocked(data, size) catch |err| {
            self.soundfont_mutex.unlock(io);
            return err;
        };
        self.soundfont_mutex.unlock(io);
        self.closeWhenIdle(installed.displaced);
        return installed.bank;
    }

    const InstalledBank = struct { bank: *tsf.tsf, displaced: ?*tsf.tsf };

    fn loadSoundfontImageLocked(self: *MidiDriver, data: [*c]const u8, size: u32) !InstalledBank {
        if (self.soundfontFromImage(data, size)) |sf| {
            log("loadSoundfontImage: this image is already loaded; the bank in place is kept\n", .{});
            self.soundfont_refs += 1;
            return .{ .bank = sf, .displaced = null };
        }
        // C `int` length limit, as in loadSoundfont.
        if (size > std.math.maxInt(c_int)) {
            log("loadSoundfontImage: image is {d} bytes, past what a C int length carries\n", .{size});
            return error.SoundFontLoadFailed;
        }
        // The file path is bounded by readWholeFile's cap; the memory path
        // took a bare size with no cap, so a caller-sized image of any
        // length reached tsf. Same bound, checked before tsf reads it.
        if (@as(u64, size) > limits.max_file_load_bytes) {
            log("loadSoundfontImage: image is {d} bytes, past the {d}-byte image cap\n", .{ size, limits.max_file_load_bytes });
            return error.SoundFontLoadFailed;
        }
        if (!validateSf2Hydra(data[0..size])) {
            log("loadSoundfontImage: this image names hydra records past their tables; refusing the bank before tsf reads it\n", .{});
            return error.SoundFontLoadFailed;
        }
        const loaded = tsf.tsf_load_memory(data, @intCast(size));
        if (loaded == null) {
            log("loadSoundfontImage: tsf_load_memory rejected the {d}-byte image; the previous bank stays loaded\n", .{size});
            return error.SoundFontLoadFailed;
        }
        const bank = loaded.?;
        // Adopt the rate as the file path does: the data source hands frames
        // at self.sample_rate, so a fixed 44100 played a 22050 Hz device at
        // half speed. Set before publishing, as in the file path.
        self.adoptOutputRate();
        tsf.tsf_set_output(bank, tsf.TSF_STEREO_INTERLEAVED, saturate.satI32(@floatFromInt(self.sample_rate.load(.acquire))), 0);
        const displaced = self.publishSoundfontLocked(bank, true);
        self.clearSoundfontSourceLocked();
        self.soundfont_image_ptr = @intFromPtr(data);
        self.soundfont_image_size = size;
        self.soundfont_refs = 1;
        // `size` is already u32, recorded verbatim; the file path records the
        // same number from the image it read.
        self.soundfont_size_bytes = size;
        return .{ .bank = bank, .displaced = displaced };
    }

    /// Take the output rate from the open playback device, if any. A
    /// deviceless engine reports 0, which would make every ms-per-frame
    /// conversion divide by zero on the audio thread, so keep the last usable
    /// rate.
    fn adoptOutputRate(self: *MidiDriver) void {
        if (root.lastDigitalDriver()) |dig| {
            // Cached at init (DigitalDriver.engine_sample_rate); the same value
            // miniaudio would recompute through the device.
            const rate = dig.engine_sample_rate;
            if (rate > 0) self.setSampleRate(rate);
        }
    }

    pub fn loadDLS(self: *MidiDriver, filename: []const u8) !*anyopaque {
        try self.loadSoundfont(filename);
        // A concurrent swap to no bank between the load and this read would
        // panic here; report the missing bank as a load failure instead.
        const bank = self.currentSoundfont() orelse return error.SoundFontLoadFailed;
        return @ptrCast(bank);
    }

    pub fn unloadDLS(self: *MidiDriver, bank: *anyopaque) void {
        const sf: *tsf.tsf = @ptrCast(@alignCast(bank));
        // Check, decrement-or-clear and publish in one hold, so a repeat
        // load cannot take a reference (or install a replacement) between
        // the check and the swap; the close itself runs after the unlock,
        // as in `swapSoundfont`.
        self.soundfont_mutex.lockUncancelable(io);
        var displaced: ?*tsf.tsf = null;
        var close_outside = false;
        if (self.currentSoundfont() == sf) {
            // An unanswered load keeps the bank: the game may still hold
            // the first load's handle.
            if (self.soundfont_refs > 1) {
                self.soundfont_refs -= 1;
            } else {
                self.clearSoundfontSourceLocked();
                displaced = self.publishSoundfontLocked(null, true);
                close_outside = true;
            }
        }
        self.soundfont_mutex.unlock(io);
        if (close_outside) self.closeWhenIdle(displaced);
    }

    /// Drop the bank and its source record in one hold, so a repeat load
    /// racing the unload cannot interleave between the swap and the clear.
    pub fn unloadAllSoundfont(self: *MidiDriver) void {
        self.soundfont_mutex.lockUncancelable(io);
        self.clearSoundfontSourceLocked();
        const displaced = self.publishSoundfontLocked(null, true);
        self.soundfont_mutex.unlock(io);
        self.closeWhenIdle(displaced);
    }
};

// Channel locks reserve a MIDI channel at the driver level; the owner pointer
// is opaque (the SDK's AIL_lock_channel/release_channel take an HMDIDRIVER) and
// used only for release matching.
pub var locked_channels: [16]?*anyopaque = @splat(null);
var locked_channels_mutex: std.Io.Mutex = .init;

pub fn lockChannel(owner: *anyopaque) i32 {
    locked_channels_mutex.lockUncancelable(io);
    defer locked_channels_mutex.unlock(io);
    // A repeat lock by an owner that already holds a channel is the same
    // logical operation (a retry or double lock during init): return the
    // held channel instead of allocating a second one. Without this a
    // retried setup could claim all 15 lockable channels for one driver,
    // after which every other driver's lock answers -1 for the process
    // life. Checked first under the same lock, so two racing repeat locks
    // still claim at most one slot.
    for (&locked_channels, 0..) |*slot, i| {
        if (slot.* == owner) return @intCast(i);
    }
    for (&locked_channels, 0..) |*slot, i| {
        if (i == 9) continue;
        if (slot.* == null) {
            slot.* = owner;
            return @intCast(i);
        }
    }
    return -1;
}

pub fn releaseChannel(owner: *anyopaque, channel: i32) void {
    if (channel < 0 or channel > 15) return;
    locked_channels_mutex.lockUncancelable(io);
    defer locked_channels_mutex.unlock(io);
    const idx: usize = @intCast(channel);
    if (locked_channels[idx] == owner) {
        locked_channels[idx] = null;
    }
}

/// Drop every lock held by `owner`. Without this, closing a MIDI driver (or
/// freeing a sequence that locked a channel) leaves slots reserved by a freed
/// pointer, each leak costing one of the 15 lockable channels for the process
/// life until AIL_lock_channel answers -1 forever. Teardown can only release
/// by owner, since a single release call names one channel.
fn releaseAllChannels(owner: *anyopaque) void {
    locked_channels_mutex.lockUncancelable(io);
    defer locked_channels_mutex.unlock(io);
    for (&locked_channels) |*slot| {
        if (slot.* == owner) slot.* = null;
    }
}

pub const MidiStatus = enum(u32) {
    free = 1, // SEQ_FREE
    done = 2, // SEQ_DONE
    playing = 4, // SEQ_PLAYING
    stopped = 8, // SEQ_STOPPED
    playing_but_released = 16, // SEQ_PLAYINGBUTRELEASED
};

const XmidiLoopEntry = struct {
    start_msg: ?*tsf.tml_message = null,
    start_time_ms: f64 = 0,
    count: i32 = 1, // 0 = infinite, N>0 = N total passes remaining
};

/// Smallest BPM a SET_TEMPO microseconds value can express. Above 60_000_000 us
/// per beat (a 60 s beat) 60000/ms_per_beat falls under 1 and truncates to 0,
/// which AIL_tempo reports and every tempo-ratio consumer reads as "no tempo".
/// Clamp instead of storing a zero beat rate.
const min_tempo_bpm: i32 = 1;

/// A file's tempo in whole BPM from its microseconds-per-beat value, for both
/// callers (the live event and the initial-tempo scan), which would otherwise
/// truncate a slow tempo to zero. Any width: the TML accessor returns a C int,
/// test literals read better unsigned.
///
/// Rounded to nearest, not truncated: 120 BPM is 500000 us, but 121 BPM is
/// 495868 us (60e6/121 = 495867.77 rounded), whose quotient 120.99999...
/// truncates to 120. The reported BPM is the base of the user-tempo ratio, so
/// that error scaled playback speed. Halves round up (`@round`), matching the
/// volume getter's nearest-int convention.
fn bpmFromUsPerBeat(us_per_beat: anytype) i32 {
    // Non-positive us/beat has no finite quotient: 60000/0 is +Inf, which
    // satI32 saturates to maxInt(i32), a 2^31 tempo ratio the caller's `> 0`
    // guard normally keeps out but the helper must not manufacture. Read it
    // as the slowest tempo.
    if (us_per_beat <= 0) return min_tempo_bpm;
    const ms_per_beat = @as(f64, @floatFromInt(us_per_beat)) / 1000.0;
    return @max(min_tempo_bpm, saturate.satI32(@round(60_000.0 / ms_per_beat)));
}

/// Nested XMIDI FOR loops a sequence may keep open at once.
const max_xmidi_loop_depth = 8;

/// XMIDI FOR/NEXT jumps one buffer refill may take before the loop is dropped.
/// A jump costs no frames, so a body that never advances the clock (CC116
/// count 0 followed directly by CC117) would re-dispatch that NEXT forever.
/// Real bodies advance; the budget only bounds the degenerate one.
const max_xmidi_jumps_per_buffer: u32 = 256;

/// True when an XMIDI NEXT should jump back to its FOR. `budget` is the jumps
/// left in this buffer; a finished loop (count 1) or exhausted budget
/// declines, and only a taken jump spends budget.
fn xmidiShouldJump(count: i32, budget: *u32) bool {
    if (!((count == 0) or (count > 1))) return false;
    if (budget.* == 0) return false;
    budget.* -= 1;
    return true;
}

/// Floor (toward -inf) an f64 beat count into i32, clamping the high side one
/// below maxInt so every caller's `+ 1` (beat/measure bookkeeping) cannot
/// overflow. ms_per_beat can be 0.001 (a crafted 1-us-per-beat tempo), pushing
/// time/ms_per_beat far past i32 range where @intFromFloat would panic.
/// Saturated first, so a count far below minInt(i32) stays in range.
fn satBeatsFloor(v: f64) i32 {
    if (std.math.isNan(v)) return 0;
    return @min(saturate.satI32(@floor(v)), std.math.maxInt(i32) - 1);
}

pub const Sequence = struct {
    driver: *MidiDriver,
    // The driver's allocator, held here, not read through `driver`: games
    // release sequences after closing the driver as often as before, and
    // reading the driver then dereferences freed memory.
    allocator: std.mem.Allocator,
    // Set by a driver close, which stops the sequence and leaves the handle
    // for the game to release. It stays in the tracked table until then: the
    // table tells a repeated release the handle is gone (a flag in the struct
    // would be read from freed memory). Every walk skips orphaned entries, so
    // a stale driver address is never compared against a live one.
    orphaned: bool = false,
    // Whether the sequence was playing when the close orphaned it: set under
    // state_mutex by stopAndUninit (the close path) before it clears
    // is_playing, read by status() without the lock, so SEQ_PLAYINGBUTRELEASED
    // survives the stop the close performs.
    was_playing_at_close: std.atomic.Value(bool) = .init(false),
    midi: ?*tsf.tml_message = null,
    current_msg: ?*tsf.tml_message = null,
    // Playback clock and duration, bit-stored atomically: onRead advances
    // time_ms under state_mutex while AIL_sequence_position reads both from
    // any thread without it (taking state_mutex there would deadlock inside
    // a beat callback), and a plain f64 read/write pair is a torn-read race.
    // Every other access runs under state_mutex; the helpers still use
    // release stores / acquire loads, so the unlocked readers synchronize
    // with the audio thread's advances too.
    // Split-halves atomics, not std.atomic.Value(u64): the latter does not
    // compile for x86-windows (see utils/atomic64.zig).
    time_ms_bits: atomic64.AtomicU64 = .{},
    total_ms_bits: atomic64.AtomicU64 = .{},

    // Playback flags are written under state_mutex but read without it (by
    // status() on the caller's thread and the root registry's active-sequence
    // count). Atomic so those reads need no lock the audio thread may hold.
    // is_paused has no unlocked reader and is plain.
    is_playing: std.atomic.Value(bool) = .init(false),
    is_paused: bool = false,
    is_done: std.atomic.Value(bool) = .init(false),
    // SEQ_STOPPED only after an explicit AIL_stop_sequence; otherwise a loaded-
    // but-unplayed sequence is SEQ_DONE (the SDK comment: "finished playing, or
    // has [not yet played]").
    was_stopped: std.atomic.Value(bool) = .init(false),
    loop_count: i32 = 1,
    loops_remaining: i32 = 1,
    sound: ma.ma_sound,
    data_source: ma.ma_data_source_base,
    is_initialized: bool = false,
    // Atomic bits for the same reason as time_ms_bits: setVolume writes from
    // the game thread while getVolume reads from any thread, neither under
    // state_mutex.
    volume_bits: std.atomic.Value(u32) = .init(@as(u32, 0x3f800000)), // bits of 1.0f
    // The faded setVolume currently running, packed (duration, target
    // volume) into one atomic so concurrent duplicates claim it with a
    // single compare-exchange and only the claimer arms the miniaudio
    // fade: a repeat must not re-arm from the converged volume over the
    // full duration again. 0 = no fade (ms > 0 always packs nonzero).
    // Atomic, not mutex-guarded, like volume_bits: setVolume stays off
    // state_mutex so a call from an audio-thread callback cannot deadlock.
    // Split-halves atomic, not std.atomic.Value(u64): the latter does not
    // compile for x86-windows / x86-linux (see utils/atomic64.zig).
    volume_fade_key: atomic64.AtomicU64 = .{},

    tempo: i32 = 120,
    user_bpm: i32 = 0, // explicitly set by AIL_set_sequence_tempo (0 = follow MIDI file)
    tempo_ratio: f64 = 1.0, // user_bpm / file_bpm; scales time advancement in onRead
    initial_tempo: i32 = 120, // file's initial BPM (from first TML_SET_TEMPO at time 0)
    initial_ms_per_beat: f64 = 500.0, // file's initial ms/beat (reset on start/loop)
    // Atomic, not mutex-guarded: the audio thread fires sequence callbacks
    // holding state_mutex, and a callback calling AIL_set_sequence_user_data
    // would deadlock on it.
    user_data: [mss_math.user_data_slots]std.atomic.Value(u32) = @splat(.init(0)),
    // Beat/measure tracking
    ms_per_beat: f64 = 500.0, // current ms/beat (MIDI-time units = file BPM based)
    next_beat_ms: f64 = 500.0,
    // Advanced on the audio thread under state_mutex, read by
    // AIL_sequence_position from any thread (including from inside a beat
    // callback, where taking state_mutex would deadlock).
    current_beat_in_measure: std.atomic.Value(i32) = .init(1),
    current_measure: std.atomic.Value(i32) = .init(1),
    beats_per_measure: i32 = 4,
    // Per-sequence callbacks (beat/prefix/trigger/sequence take HSEQUENCE);
    // event/timbre are driver-level on MidiDriver. Atomic: registered from the
    // game thread, read by the audio thread.
    beat_callback: std.atomic.Value(usize) = .init(0),
    prefix_callback: std.atomic.Value(usize) = .init(0),
    trigger_callback: std.atomic.Value(usize) = .init(0),
    sequence_callback: std.atomic.Value(usize) = .init(0),
    // Per-channel bank select (CC0 MSB) for timbre_callback
    channel_bank: [16]i32 = @splat(0),
    // Last value sent for each (channel, controller), backing
    // AIL_controller_value for controllers tsf does not store (it keeps only
    // volume/expression/pan/bank/RPN/sustain state). Atomic: written on the
    // audio thread (onRead, seek replay) and the game thread
    // (AIL_send_channel_voice_message), read from any thread. Indexed by
    // physical channel, matching the tsf channel the value was sent to.
    controller_values: [16][128]std.atomic.Value(u8) = @splat(@splat(.init(0))),
    // XMIDI FOR/NEXT loop stack. A deeper FOR is ignored; its NEXT then closes
    // the enclosing loop.
    xmidi_loop_depth: usize = 0,
    xmidi_loop_stack: [max_xmidi_loop_depth]XmidiLoopEntry = @splat(.{}),
    // Channel mapping: channel_map[logical] = physical. Identity by default.
    // Each slot atomic: AIL_map_sequence_channel writes from the game thread
    // while onRead resolves on the audio thread.
    channel_map: [16]std.atomic.Value(i32) = .{
        .init(0), .init(1), .init(2),  .init(3),  .init(4),  .init(5),  .init(6),  .init(7),
        .init(8), .init(9), .init(10), .init(11), .init(12), .init(13), .init(14), .init(15),
    },
    // Tempo fade state: gradually transition tempo_ratio over a duration
    tempo_fade_start_ratio: f64 = 1.0,
    tempo_fade_target_ratio: f64 = 1.0,
    tempo_fade_elapsed_ms: f64 = 0,
    tempo_fade_duration_ms: f64 = 0,
    tempo_fade_active: bool = false,
    // Protects Sequence state against audio-thread / control-thread races.
    // onRead uses tryLock (renders silence if contended); all control-path
    // methods (start/stop/setMsPosition/setLoopCount/etc.) use lock.
    state_mutex: std.Io.Mutex = .init,

    /// Beat callbacks one fireBeatCallbacks call may fire before resyncing the
    /// clock. Sibling of max_xmidi_jumps_per_buffer: with a tempo short enough
    /// for more beats than this between calls, the capped run would re-fire
    /// every call, so past the budget the clock derives from elapsed time.
    const max_beat_callbacks_per_call: u32 = 16;

    pub fn timeMs(self: *const Sequence) f64 {
        return @bitCast(self.time_ms_bits.load(.acquire));
    }
    pub fn setTimeMs(self: *Sequence, v: f64) void {
        self.time_ms_bits.store(@bitCast(v), .release);
    }
    fn totalMs(self: *const Sequence) f64 {
        return @bitCast(self.total_ms_bits.load(.acquire));
    }
    pub fn setTotalMs(self: *Sequence, v: f64) void {
        self.total_ms_bits.store(@bitCast(v), .release);
    }

    pub fn gain(self: *const Sequence) f32 {
        return @bitCast(self.volume_bits.load(.acquire));
    }

    /// Resolve a logical MIDI channel to its physical (mapped) channel.
    fn mapChannel(self: *const Sequence, ch: i32) i32 {
        const idx: usize = @intCast(@min(@max(ch, 0), 15));
        return self.channel_map[idx].load(.acquire);
    }

    pub fn setChannelMap(self: *Sequence, logical: i32, physical: i32) void {
        const idx: usize = @intCast(@min(@max(logical, 0), 15));
        self.channel_map[idx].store(@min(@max(physical, 0), 15), .release);
    }

    pub fn getPhysicalChannel(self: *const Sequence, logical: i32) i32 {
        return self.mapChannel(logical);
    }

    pub fn recordController(self: *Sequence, channel: i32, controller: u8, value: u8) void {
        if (channel < 0 or channel > 15) return;
        self.controller_values[@intCast(channel)][controller].store(value, .release);
    }

    pub fn controllerValue(self: *Sequence, channel: i32, controller: i32) i32 {
        if (channel < 0 or channel > 15 or controller < 0 or controller > 127) return 0;
        return self.controller_values[@intCast(channel)][@intCast(controller)].load(.acquire);
    }

    pub fn getUserData(self: *const Sequence, index: u32) u32 {
        return self.user_data[userDataSlotIndex(index)].load(.acquire);
    }

    pub fn setUserData(self: *Sequence, index: u32, value: u32) void {
        self.user_data[userDataSlotIndex(index)].store(value, .release);
    }

    /// Fold an unsigned slot index into `0..user_data_slots`, the clamp
    /// `mss_math.userDataIndex` applies to the signed ABI value, so both land on
    /// the same slot. `u32` because `userDataIndex` already folds the C ABI
    /// index; the clamp guards other callers.
    fn userDataSlotIndex(index: u32) usize {
        return @intCast(@min(index, @as(u32, @intCast(mss_math.user_data_slots - 1))));
    }

    /// Send CC 123 (All Notes Off) on all 16 MIDI channels to avoid stuck notes.
    /// Claims the bank as render does: it runs from the audio thread and
    /// control methods, and a swap must not free the bank under either.
    fn allNotesOff(self: *Sequence) void {
        const sf = self.driver.claimSoundfont() orelse return;
        defer self.driver.releaseSoundfontClaim();
        var ch: i32 = 0;
        while (ch < 16) : (ch += 1) {
            _ = tsf.tsf_channel_midi_control(sf, ch, 123, 0);
        }
    }

    /// Process a TML_SET_TEMPO meta event: update file BPM, ms_per_beat, and tempo_ratio.
    fn applyTempoEvent(self: *Sequence, msg: *tsf.tml_message) void {
        const us_per_beat = tsf.tml_get_tempo_value(msg);
        if (us_per_beat > 0) {
            const file_ms_per_beat = @as(f64, @floatFromInt(us_per_beat)) / 1000.0;
            const file_bpm: i32 = bpmFromUsPerBeat(us_per_beat);
            self.tempo = file_bpm;
            self.ms_per_beat = file_ms_per_beat;
            self.recalcTempoRatio(file_bpm);
            // Anchor the new grid at the current position: a beat deadline set at the old
            // tempo can sit many beats ahead under a faster one, skipping every
            // beat until it and leaving the reported measure behind the music
            // for the rest of the sequence.
            self.resyncBeatClock();
        }
    }

    /// Re-derive the beat and measure counters and next beat deadline from
    /// `at_ms` under the current `ms_per_beat`. Everything that moves the beat
    /// grid mid-sequence (TML_SET_TEMPO, XMIDI loop-back, seek) or exceeds the
    /// fire budget goes through here, so the reported position is what the
    /// file's tempo implies, not an accumulation since the last grid change.
    fn resyncBeatClockAt(self: *Sequence, at_ms: f64) void {
        if (self.ms_per_beat <= 0) return;
        // Floor, not truncate: the counters pair `@mod` (Euclidean) with
        // `@divFloor`, and the deadline must be the next boundary at or after
        // `at_ms`; truncating a negative fractional quotient skipped a future
        // beat (ms_per_beat is fractional when us/beat is not a multiple of
        // 1000, e.g. 333333).
        const beats = satBeatsFloor(at_ms / self.ms_per_beat);
        // beats + 1 in i64: satBeatsFloor clamps the top a unit below maxInt,
        // but the low clamp is minInt itself, where `beats + 1` in i32 is
        // fine only by that asymmetry; i64 keeps both ends uniform.
        self.next_beat_ms = @as(f64, @floatFromInt(@as(i64, beats) + 1)) * self.ms_per_beat;
        // Both counters floor. `@mod` with `@divTrunc` disagreed below zero: a
        // negative seek (AIL_set_sequence_ms_position passes it verbatim) put
        // beat -10 of 4/4 at beat 3 of measure -1, two different bars.
        // `@divFloor` agrees. Divisor floored at 1 against division by zero.
        const per_measure: i64 = @max(self.beats_per_measure, 1);
        const b: i64 = beats;
        self.current_beat_in_measure.store(@intCast(@mod(b, per_measure) + 1), .release);
        self.current_measure.store(@intCast(@divFloor(b, per_measure) + 1), .release);
    }

    fn resyncBeatClock(self: *Sequence) void {
        self.resyncBeatClockAt(self.timeMs());
    }

    /// Clamp a raw user/file BPM ratio to a range every consumer can divide
    /// by: games request extreme values. onRead guards the same lower bound
    /// inline on its render path.
    fn clampedTempoRatio(raw: f64) f64 {
        return @max(0.01, @min(raw, 100.0));
    }

    /// Recalculate tempo_ratio from user_bpm and a given file BPM.
    fn recalcTempoRatio(self: *Sequence, file_bpm: i32) void {
        if (self.user_bpm > 0 and file_bpm > 0) {
            const raw = @as(f64, @floatFromInt(self.user_bpm)) / @as(f64, @floatFromInt(file_bpm));
            const target = clampedTempoRatio(raw);
            if (self.tempo_fade_active) {
                self.tempo_fade_target_ratio = target;
            } else {
                self.tempo_ratio = target;
            }
        } else {
            self.tempo_ratio = 1.0;
            self.tempo_fade_active = false;
        }
    }

    /// Begin a gradual tempo transition from current tempo_ratio to the new target
    /// over `duration_ms` milliseconds of real time. Called by AIL_set_sequence_tempo.
    pub fn startTempoFade(self: *Sequence, target_bpm: i32, duration_ms: i32) void {
        self.state_mutex.lockUncancelable(io);
        defer self.state_mutex.unlock(io);
        if (duration_ms <= 0 or self.tempo <= 0) {
            self.user_bpm = target_bpm;
            if (target_bpm > 0 and self.tempo > 0) {
                const raw = @as(f64, @floatFromInt(target_bpm)) / @as(f64, @floatFromInt(self.tempo));
                self.tempo_ratio = clampedTempoRatio(raw);
            } else {
                self.tempo_ratio = 1.0;
            }
            self.tempo_fade_active = false;
            return;
        }
        // A repeat of the fade already running (a retried or replayed
        // AIL_set_sequence_tempo) is the same logical operation: rebasing
        // from the current ratio and resetting elapsed would stretch the
        // transition past the requested duration on every duplicate. Keep
        // the running fade; a different target or duration is a new fade.
        if (self.tempo_fade_active and self.user_bpm == target_bpm and
            self.tempo_fade_duration_ms == @as(f64, @floatFromInt(duration_ms)))
        {
            return;
        }
        self.user_bpm = target_bpm;
        self.tempo_fade_start_ratio = self.tempo_ratio;
        // self.tempo is positive past the early return.
        if (target_bpm > 0) {
            const raw = @as(f64, @floatFromInt(target_bpm)) / @as(f64, @floatFromInt(self.tempo));
            self.tempo_fade_target_ratio = clampedTempoRatio(raw);
        } else {
            self.tempo_fade_target_ratio = 1.0;
        }
        self.tempo_fade_elapsed_ms = 0;
        self.tempo_fade_duration_ms = @floatFromInt(duration_ms);
        self.tempo_fade_active = true;
    }

    /// Advance the tempo fade by `real_ms` of rendered-audio time (frames x
    /// ms-per-frame, independent of any OS clock), updating `tempo_ratio` in
    /// place. Returns whether `tempo_ratio` changed, so onRead's hot loop can
    /// skip its `msPerFrameEffective` refresh when no fade is active (the
    /// common case: the product is unchanged since the last refresh).
    fn advanceTempoFade(self: *Sequence, real_ms: f64) bool {
        if (!self.tempo_fade_active) return false;
        self.tempo_fade_elapsed_ms += real_ms;
        if (self.tempo_fade_duration_ms <= 0 or self.tempo_fade_elapsed_ms >= self.tempo_fade_duration_ms) {
            self.tempo_ratio = self.tempo_fade_target_ratio;
            self.tempo_fade_active = false;
        } else {
            const t = self.tempo_fade_elapsed_ms / self.tempo_fade_duration_ms;
            self.tempo_ratio = self.tempo_fade_start_ratio + (self.tempo_fade_target_ratio - self.tempo_fade_start_ratio) * t;
        }
        return true;
    }

    const data_source_vtable = ma.ma_data_source_vtable{
        .onRead = onRead,
        .onSeek = onSeek,
        .onGetDataFormat = onGetDataFormat,
        .onGetCursor = onGetCursor,
        .onGetLength = onGetLength,
        .onSetLooping = onSetLooping,
    };

    pub fn init(driver: *MidiDriver) !*Sequence {
        // Ceiling before the data source init: registerSequence refuses past
        // it, and checking here avoids building a source only to tear it down.
        if (root.trackedSequenceCount() >= root.max_tracked_sequences) {
            log("Sequence.init: {d} sequences are already tracked (the ceiling); no handle was created\n", .{root.trackedSequenceCount()});
            return error.TooManySequences;
        }
        const self = try driver.allocator.create(Sequence);
        self.* = .{
            .driver = driver,
            .allocator = driver.allocator,
            .sound = undefined,
            .data_source = undefined,
        };
        // A fresh handle starts at MDI_DEFAULT_VOLUME, not the field default
        // 1.0: AIL_sequence_volume reads it before any set.
        self.setVolume(root.mdiDefaultVolume(), 0);

        var config = ma.ma_data_source_config_init();
        config.vtable = &data_source_vtable;

        const result = ma.ma_data_source_init(&config, &self.data_source);
        if (result != ma.MA_SUCCESS) {
            log("Sequence.init: ma_data_source_init failed ({d}: {s})\n", .{ result, maResultDescription(result) });
            driver.allocator.destroy(self);
            return error.DataSourceInitFailed;
        }

        // Track before returning: closeMidiDriver stops tracked sequences before
        // uninitializing the engine, so an untracked one would keep its sound
        // attached to an engine torn down under it.
        if (!root.registerSequence(self)) {
            ma.ma_data_source_uninit(&self.data_source);
            driver.allocator.destroy(self);
            return error.SequenceUntrackable;
        }
        return self;
    }

    /// Release the handle. A repeat release, or releases from two threads,
    /// free it once: the tracked-table entry is the claim token, taken under
    /// the table lock, and a handle the table does not name is already gone.
    /// The free is not idempotent; a repeat would uninit a sound and data
    /// source in freed memory and double-free.
    pub fn deinit(self: *Sequence) void {
        if (!root.claimSequenceRelease(self)) {
            log("Sequence.deinit: this handle has already been released; the release is ignored\n", .{});
            return;
        }
        releaseAllChannels(@ptrCast(self));
        if (self.is_initialized) {
            ma.ma_sound_uninit(&self.sound);
        }
        ma.ma_data_source_uninit(&self.data_source);
        if (self.midi) |m| {
            tsf.tml_free(m);
        }
        self.allocator.destroy(self);
    }

    fn onRead(pDataSource: ?*ma.ma_data_source, pFramesOut: ?*anyopaque, frameCount: ma.ma_uint64, pFramesRead: ?*ma.ma_uint64) callconv(.c) ma.ma_result {
        // Pointer arithmetic, not @fieldParentPtr: on 32-bit `data_source` is
        // at a 2-aligned offset, so recovering the parent (alignment
        // @alignOf(Sequence)) from the field pointer type (alignment 2) is a
        // compile error, though `create(Sequence)` aligns the allocation.
        const self: *Sequence = @ptrFromInt(@intFromPtr(pDataSource.?) - @offsetOf(Sequence, "data_source"));
        if (!self.is_playing.load(.acquire)) {
            if (pFramesRead) |pr| pr.* = 0;
            return ma.MA_SUCCESS;
        }
        // tryLock: the audio thread never blocks on a control-path method
        // (start/stop/setMsPosition/etc.). Contended: render silence for this
        // buffer; the next callback retries.
        if (!self.state_mutex.tryLock()) {
            if (pFramesRead) |pr| pr.* = 0;
            return ma.MA_SUCCESS;
        }
        defer self.state_mutex.unlock(io);
        // Hold the bank for the whole callback so a swap waits out this render
        // instead of freeing it mid-callback.
        const soundfont = self.driver.claimSoundfont() orelse {
            if (pFramesRead) |pr| pr.* = 0;
            return ma.MA_SUCCESS;
        };
        defer self.driver.releaseSoundfontClaim();

        const msPerFrame = self.driver.msPerFrame();
        var framesProcessed: ma.ma_uint64 = 0;
        var xmidi_jump_budget: u32 = max_xmidi_jumps_per_buffer;
        const buffer: [*]f32 = @ptrCast(@alignCast(pFramesOut.?));

        // Refreshed wherever tempo_ratio can change (advanceTempoFade,
        // applyTempoEvent); msPerFrame is fixed for this callback.
        var msPerFrameEffective = msPerFrame * @max(self.tempo_ratio, 0.01);
        // Local copy of the playback clock for this callback: every
        // timeMs() below was this thread's own advancing value, written
        // back just before a helper reads the atomic (tempo events,
        // beat resyncs) and once at the end, through the same acquire/
        // release stores. Pure readers (fireBeatCallbacks thresholds,
        // the tail branch, the EOF timestamp) use the local directly,
        // so no acquire load runs per note or per beat.
        var clock_ms: f64 = self.timeMs();
        // Per-callback snapshots, one load per slot instead of one per event.
        // Registration (api/midi.zig register_*_callback) writes
        // prefix/trigger/sequence atomics without state_mutex, so that
        // lock alone does not freeze them mid-callback: a callback
        // re-registered by another thread (or from an earlier callback in
        // this buffer) is picked up next buffer, the same one-buffer
        // delay already documented for beat_callback in
        // fireBeatCallbacksAt. setChannelMap does take state_mutex (held
        // here via tryLock for the whole callback), so no writer can
        // change a channel slot mid-callback and every event resolves as
        // before.
        const prefix_callback_raw = self.prefix_callback.load(.acquire);
        const trigger_callback_raw = self.trigger_callback.load(.acquire);
        const sequence_callback_raw = self.sequence_callback.load(.acquire);
        const event_callback_raw = self.driver.event_callback.load(.acquire);
        const timbre_callback_raw = self.driver.timbre_callback.load(.acquire);
        const phys_channels: [16]i32 = .{
            self.channel_map[0].load(.acquire),  self.channel_map[1].load(.acquire),
            self.channel_map[2].load(.acquire),  self.channel_map[3].load(.acquire),
            self.channel_map[4].load(.acquire),  self.channel_map[5].load(.acquire),
            self.channel_map[6].load(.acquire),  self.channel_map[7].load(.acquire),
            self.channel_map[8].load(.acquire),  self.channel_map[9].load(.acquire),
            self.channel_map[10].load(.acquire), self.channel_map[11].load(.acquire),
            self.channel_map[12].load(.acquire), self.channel_map[13].load(.acquire),
            self.channel_map[14].load(.acquire), self.channel_map[15].load(.acquire),
        };
        while (framesProcessed < frameCount) {
            const framesRemaining = frameCount - framesProcessed;
            if (self.current_msg) |msg| {
                const timeToNextEvent = @as(f64, @floatFromInt(msg.*.time)) - clock_ms;
                if (timeToNextEvent <= 0) {
                    var xmidi_jumped = false;
                    const phys_ch = phys_channels[@as(usize, @intCast(@min(@max(msg.*.channel, 0), 15)))];
                    switch (msg.*.type) {
                        tsf.TML_NOTE_ON => {
                            // Use channel-aware API: tsf_note_on's second arg is preset_index,
                            // not channel. tsf_channel_note_on dispatches via channel's assigned patch.
                            _ = tsf.tsf_channel_note_on(soundfont, phys_ch, tmlFirstByte(msg), velocityGain[tmlSecondByte(msg)]);
                        },
                        tsf.TML_NOTE_OFF => {
                            tsf.tsf_channel_note_off(soundfont, phys_ch, tmlFirstByte(msg));
                        },
                        tsf.TML_PROGRAM_CHANGE => {
                            const prog = tmlFirstByte(msg);
                            var allow: i32 = 1;
                            const timbre_raw = timbre_callback_raw;
                            if (timbre_raw != 0) {
                                // AILTIMBRECB(HMDIDRIVER hmi, S32 bank, S32 patch)
                                const cb: *const fn (?*anyopaque, i32, i32) callconv(.winapi) i32 = @ptrFromInt(timbre_raw);
                                allow = cb(@ptrCast(self.driver), self.channel_bank[@intCast(@as(u32, @intCast(phys_ch)))], @intCast(prog));
                            }
                            if (allow != 0) {
                                _ = tsf.tsf_channel_set_presetnumber(soundfont, phys_ch, prog, if (phys_ch == 9) 1 else 0);
                            }
                        },
                        tsf.TML_CONTROL_CHANGE => {
                            const ctrl = tmlFirstByte(msg);
                            const val = tmlSecondByte(msg);
                            if (ctrl == 116) {
                                // XMIDI FOR: push loop stack entry. value=0 means infinite,
                                // value=N means play the loop body N times total.
                                if (self.xmidi_loop_depth < max_xmidi_loop_depth) {
                                    const loop_start = msg.*.next;
                                    const loop_time = if (loop_start) |lm| @as(f64, @floatFromInt(lm.*.time)) else clock_ms;
                                    self.xmidi_loop_stack[self.xmidi_loop_depth] = .{
                                        .start_msg = loop_start,
                                        .start_time_ms = loop_time,
                                        .count = @as(i32, @intCast(val)), // 0=infinite
                                    };
                                    self.xmidi_loop_depth += 1;
                                } else {
                                    log("XMIDI: FOR/NEXT loop stack full (depth={d}), ignoring nested loop\n", .{max_xmidi_loop_depth});
                                }
                            } else if (ctrl == 117) {
                                // XMIDI NEXT: check whether to loop back or exit
                                if (self.xmidi_loop_depth > 0) {
                                    const top = &self.xmidi_loop_stack[self.xmidi_loop_depth - 1];
                                    const should_loop = xmidiShouldJump(top.count, &xmidi_jump_budget);
                                    if (should_loop) {
                                        if (top.count > 1) top.count -= 1;
                                        self.allNotesOff();
                                        self.current_msg = top.start_msg;
                                        self.setTimeMs(top.start_time_ms);
                                        clock_ms = top.start_time_ms;
                                        self.resyncBeatClockAt(clock_ms);
                                        xmidi_jumped = true;
                                    } else {
                                        // count == 1: last pass, pop loop stack
                                        self.xmidi_loop_depth -= 1;
                                    }
                                }
                            } else if (ctrl == 112) {
                                // XMIDI prefix event: notify game.
                                // AILPREFIXCB: S32 cb(HSEQUENCE seq, S32 log, S32 data)
                                const prefix_raw = prefix_callback_raw;
                                if (prefix_raw != 0) {
                                    const cb: *const fn (*Sequence, i32, i32) callconv(.winapi) i32 = @ptrFromInt(prefix_raw);
                                    _ = cb(self, @intCast(val), @intCast(msg.*.channel));
                                }
                            } else if (ctrl == 119) {
                                // XMIDI trigger marker: notify game.
                                // AILTRIGGERCB: void cb(HSEQUENCE seq, S32 log, S32 data)
                                const trigger_raw = trigger_callback_raw;
                                if (trigger_raw != 0) {
                                    const cb: *const fn (*Sequence, i32, i32) callconv(.winapi) void = @ptrFromInt(trigger_raw);
                                    cb(self, @intCast(val), @intCast(msg.*.channel));
                                }
                            } else {
                                // Track bank select (CC0) for timbre_callback bank reporting
                                if (ctrl == 0) {
                                    const ch_idx: usize = @intCast(@as(u32, @intCast(phys_ch)));
                                    self.channel_bank[ch_idx] = @intCast(val);
                                }
                                self.recordController(phys_ch, ctrl, val);
                                _ = tsf.tsf_channel_midi_control(soundfont, phys_ch, ctrl, val);
                                // AILEVENTCB(HMDIDRIVER hmi, HSEQUENCE seq, S32 status, S32 data_1, S32 data_2)
                                // status = 0xB0 | logical channel for a control-change event.
                                const event_raw = event_callback_raw;
                                if (event_raw != 0) {
                                    const cb: *const fn (?*anyopaque, ?*anyopaque, i32, i32, i32) callconv(.winapi) i32 = @ptrFromInt(event_raw);
                                    _ = cb(@ptrCast(self.driver), @ptrCast(self), 0xB0 | @as(i32, @intCast(msg.*.channel)), @intCast(ctrl), @intCast(val));
                                }
                            }
                        },
                        tsf.TML_PITCH_BEND => {
                            _ = tsf.tsf_channel_set_pitchwheel(soundfont, phys_ch, tmlPitchBend(msg));
                        },
                        tsf.TML_SET_TEMPO => {
                            self.setTimeMs(clock_ms);
                            self.applyTempoEvent(msg);
                            // Only a tempo event rewrites tempo_ratio between
                            // renders (advanceTempoFade runs after a render; no
                            // other arm touches tempo), so refresh the clamped
                            // product here rather than per event.
                            msPerFrameEffective = msPerFrame * @max(self.tempo_ratio, 0.01);
                        },
                        else => {},
                    }
                    if (!xmidi_jumped) self.current_msg = msg.*.next;
                    continue;
                }
                // Account for tempo_ratio: when playing faster, fewer frames elapse per ms of MIDI time.
                // Clamp to a small positive value to avoid division by zero from pathological fades.
                // A zero effective rate (no output rate: msPerFrame reports 0)
                // would divide by zero here; render the whole buffer instead,
                // as msPerFrame documents (clock does not advance).
                const rawFramesUntilEvent = if (msPerFrameEffective > 0)
                    @max(0.0, @min(timeToNextEvent / msPerFrameEffective, @as(f64, @floatFromInt(frameCount))))
                else
                    @as(f64, @floatFromInt(frameCount));
                const framesUntilEvent = @as(ma.ma_uint64, @intFromFloat(rawFramesUntilEvent));
                const framesToRender = @min(framesRemaining, @max(1, framesUntilEvent));
                // Converted once, used twice (realMs, the playback clock).
                const render_f: f64 = @floatFromInt(framesToRender);
                tsf.tsf_render_float(soundfont, buffer + (@as(usize, @intCast(framesProcessed)) * 2), @intCast(@as(usize, @intCast(framesToRender))), 0);
                const realMs = render_f * msPerFrame;
                const fade_changed = self.advanceTempoFade(realMs);
                framesProcessed += framesToRender;
                clock_ms += render_f * msPerFrameEffective;
                self.setTimeMs(clock_ms);
                // tempo_ratio only moves inside advanceTempoFade (and the
                // tempo-event arm above, which refreshes inline); with no
                // fade active the product is unchanged, so skip the refresh.
                if (fade_changed) msPerFrameEffective = msPerFrame * @max(self.tempo_ratio, 0.01);
                self.fireBeatCallbacksAt(clock_ms);
            } else {
                const remaining_f: f64 = @floatFromInt(framesRemaining);
                tsf.tsf_render_float(soundfont, buffer + (@as(usize, @intCast(framesProcessed)) * 2), @intCast(@as(usize, @intCast(framesRemaining))), 0);
                const realMsPost = remaining_f * msPerFrame;
                // Advance by the same clamped effective rate as the event
                // chunks above, so the tail clock cannot diverge from them
                // when a fade drives the ratio below the 0.01 floor.
                const fade_changed_post = self.advanceTempoFade(realMsPost);
                framesProcessed += framesRemaining;
                clock_ms += remaining_f * msPerFrame * @max(self.tempo_ratio, 0.01);
                self.setTimeMs(clock_ms);
                if (fade_changed_post) msPerFrameEffective = msPerFrame * @max(self.tempo_ratio, 0.01);
                self.fireBeatCallbacksAt(clock_ms);
                if (self.loops_remaining <= 0 or self.loops_remaining > 1) {
                    // Loop restart (infinite when <=0, decrement when >1)
                    if (self.loops_remaining > 1) self.loops_remaining -= 1;
                    self.rewindToStart();
                    clock_ms = 0;
                    msPerFrameEffective = msPerFrame * @max(self.tempo_ratio, 0.01);
                } else {
                    self.is_playing.store(false, .release);
                    self.is_done.store(true, .release);
                    const seq_raw = sequence_callback_raw;
                    if (seq_raw != 0) {
                        const cb: *const fn (*Sequence) callconv(.winapi) void = @ptrFromInt(seq_raw);
                        cb(self);
                    }
                    break;
                }
            }
        }
        if (pFramesRead) |pr| pr.* = framesProcessed;
        return ma.MA_SUCCESS;
    }

    fn onSeek(pDataSource: ?*ma.ma_data_source, frameIndex: ma.ma_uint64) callconv(.c) ma.ma_result {
        // As StreamSource.onSeek (stream_buffer.zig): the miniaudio sound
        // seeks only to 0 on start (Sample.start/Sample3D.start in
        // digital.zig); Sequence.start rewinds in place via
        // resetToBeginning, so accept 0 and reject the rest. A nonzero
        // frame target would need setMsPosition's replay, which runs
        // under state_mutex on the game thread, not this vtable hook.
        _ = pDataSource;
        return if (frameIndex == 0) ma.MA_SUCCESS else ma.MA_NOT_IMPLEMENTED;
    }

    fn onGetDataFormat(pDataSource: ?*ma.ma_data_source, pFormat: [*c]ma.ma_format, pChannels: [*c]ma.ma_uint32, pSampleRate: [*c]ma.ma_uint32, pChannelMap: [*c]ma.ma_channel, channelMapCap: usize) callconv(.c) ma.ma_result {
        _ = pChannelMap;
        _ = channelMapCap;
        // Pointer arithmetic, not @fieldParentPtr: see onRead.
        const self: *Sequence = @ptrFromInt(@intFromPtr(pDataSource.?) - @offsetOf(Sequence, "data_source"));
        if (pFormat != null) pFormat.* = ma.ma_format_f32;
        if (pChannels != null) pChannels.* = 2;
        if (pSampleRate != null) pSampleRate.* = self.driver.sample_rate.load(.acquire);
        return ma.MA_SUCCESS;
    }

    fn onGetCursor(pDataSource: ?*ma.ma_data_source, pCursor: ?*ma.ma_uint64) callconv(.c) ma.ma_result {
        // Pointer arithmetic, not @fieldParentPtr: see onRead.
        const self: *Sequence = @ptrFromInt(@intFromPtr(pDataSource.?) - @offsetOf(Sequence, "data_source"));
        // Frames at the file tempo, the same clock onRead advances:
        // timeMs / msPerFrame (msPerFrame = 1000/rate), so rate 0 reports 0.
        if (pCursor) |c| {
            const rate = self.driver.sample_rate.load(.acquire);
            // Round (satU64 truncates): 1.9 ms at 44100 is 83.79 frames; the
            // cursor flooring it disagrees with msPosition's rounded ms.
            c.* = if (rate == 0) 0 else saturate.satU64(@round(self.timeMs() * @as(f64, @floatFromInt(rate)) / 1000.0));
        }
        return ma.MA_SUCCESS;
    }

    fn onGetLength(pDataSource: ?*ma.ma_data_source, pLength: ?*ma.ma_uint64) callconv(.c) ma.ma_result {
        // Pointer arithmetic, not @fieldParentPtr: see onRead.
        const self: *Sequence = @ptrFromInt(@intFromPtr(pDataSource.?) - @offsetOf(Sequence, "data_source"));
        if (pLength) |l| {
            const rate = self.driver.sample_rate.load(.acquire);
            l.* = if (rate == 0) 0 else saturate.satU64(@round(self.totalMs() * @as(f64, @floatFromInt(rate)) / 1000.0));
        }
        return ma.MA_SUCCESS;
    }

    fn onSetLooping(pDataSource: ?*ma.ma_data_source, isLooping: ma.ma_bool32) callconv(.c) ma.ma_result {
        _ = pDataSource;
        _ = isLooping;
        return ma.MA_SUCCESS;
    }

    /// Advance the beat clock to the current time, firing the beat callback for
    /// every beat crossed. The clock advances even with no callback registered:
    /// AIL_sequence_position reports these counters, which an early return
    /// froze at 1,1 for the whole sequence.
    fn fireBeatCallbacks(self: *Sequence) void {
        self.fireBeatCallbacksAt(self.timeMs());
    }

    /// fireBeatCallbacks at a clock the caller already holds in a local (the
    /// onRead render loop, which keeps its clock in `clock_ms` and stores
    /// it before this runs). `at_ms` is threaded through the beat loop and
    /// the over-budget resync instead of re-loading the atomic per beat;
    /// the callback-visible state (beat/measure atomics, next_beat_ms) is
    /// written exactly as before.
    fn fireBeatCallbacksAt(self: *Sequence, at_ms: f64) void {
        if (self.ms_per_beat <= 0) return;
        // Registrations are rare and beats are the common case: skip the
        // atomic load and the beat/measure loads entirely when no beat is
        // due. A callback registered after this check is still picked up
        // on the next render chunk once its beat falls due.
        if (at_ms < self.next_beat_ms) return;
        const cb_ptr = self.beat_callback.load(.acquire);
        var budget: u32 = max_beat_callbacks_per_call;
        while (at_ms >= self.next_beat_ms and budget > 0) : (budget -= 1) {
            const beat = self.current_beat_in_measure.load(.acquire);
            const measure = self.current_measure.load(.acquire);
            if (cb_ptr != 0) {
                // AILBEATCB: void cb(HMDIDRIVER hmi, HSEQUENCE seq, S32 beat, S32 measure)
                const cb: *const fn (?*anyopaque, *Sequence, i32, i32) callconv(.winapi) void = @ptrFromInt(cb_ptr);
                cb(@ptrCast(self.driver), self, beat, measure);
            }
            self.next_beat_ms += self.ms_per_beat;
            // Saturating increments: a seek-derived counter at maxInt would
            // panic on `beat + 1` (debug) or wrap to minInt (release).
            self.current_beat_in_measure.store(beat +| 1, .release);
            if (beat +| 1 > self.beats_per_measure) {
                self.current_beat_in_measure.store(1, .release);
                self.current_measure.store(measure +| 1, .release);
            }
        }
        // More beats than the budget (a very fast tempo, or a tempo change that
        // shortened the beat) leaves next_beat_ms behind time_ms, so every later
        // call would re-fire the capped run with a wrong beat forever. Resync to
        // the derived position.
        if (budget == 0 and at_ms >= self.next_beat_ms) {
            self.resyncBeatClockAt(at_ms);
        }
    }

    pub fn loadMidi(self: *Sequence, data: []const u8, seq_num: usize) !void {
        // Detect XMIDI (IFF FORM+XDIR or bare FORM+XMID) and convert to SMF if needed
        var converted: ?[]u8 = null;
        const alloc = self.allocator;
        defer if (converted) |c| alloc.free(c);
        const smf_data: []const u8 = blk: {
            if (data.len >= 12 and std.mem.eql(u8, data[0..4], "FORM")) {
                if (std.mem.eql(u8, data[8..12], "XDIR")) {
                    converted = xmidi.xmidiToSmf(alloc, data, seq_num) catch |err| {
                        log("XMIDI->SMF conversion failed: {any}\n", .{err});
                        return err;
                    };
                    break :blk converted.?;
                } else if (std.mem.eql(u8, data[8..12], "XMID")) {
                    converted = xmidi.xmidiBareToSmf(alloc, data) catch |err| {
                        log("XMIDI (bare FORM/XMID) conversion failed: {any}\n", .{err});
                        return err;
                    };
                    break :blk converted.?;
                }
            }
            break :blk data;
        };

        // Parse into a local first; swap (and free the old sequence) only after
        // a successful parse, or current_msg could point at freed TML memory
        // while playback renders.
        // tml_load_memory takes a C `int` length (a truncated length could
        // still parse a valid prefix and render from messages pointing past
        // the buffer the caller slices, so refuse, never clamp) and refuse a
        // slice past the file-load bound, as the file paths do. The bound is
        // below maxInt(i32), so the cast below cannot truncate.
        if (@as(u64, @intCast(smf_data.len)) > limits.max_file_load_bytes) {
            log("loadMidi: sequence is {d} bytes, past the {d}-byte image cap\n", .{ smf_data.len, limits.max_file_load_bytes });
            return error.MidiLoadFailed;
        }
        const loaded = tsf.tml_load_memory(smf_data.ptr, @intCast(smf_data.len));
        if (loaded == null) {
            log("loadMidi: tml_load_memory rejected the {d}-byte sequence; the previous sequence stays loaded\n", .{smf_data.len});
            return error.MidiLoadFailed;
        }
        // Hold state_mutex across the swap and the field rewrites below. onRead
        // holds it per render block, and is_playing clears only at the end of
        // this function, so otherwise the audio thread could follow
        // current_msg through msg.*.next while tml_free frees the old chain.
        // The parse above touches nothing shared, so it stays outside.
        self.state_mutex.lockUncancelable(io);
        defer self.state_mutex.unlock(io);
        if (self.midi) |m| {
            tsf.tml_free(m);
        }
        self.midi = loaded;
        self.current_msg = self.midi;
        self.setTimeMs(0);
        self.beats_per_measure = xmidi.parseSmfBeatsPerMeasure(smf_data);
        // Single pass: find initial tempo AND compute total duration.
        {
            self.initial_tempo = 120;
            self.initial_ms_per_beat = 500.0;
            self.setTotalMs(0);
            var found_tempo = false;
            var scan: ?*tsf.tml_message = self.midi;
            while (scan) |m| {
                if (!found_tempo and m.*.type == tsf.TML_SET_TEMPO) {
                    const us = tsf.tml_get_tempo_value(m);
                    if (us > 0) {
                        const fmpb = @as(f64, @floatFromInt(us)) / 1000.0;
                        self.initial_ms_per_beat = fmpb;
                        self.initial_tempo = bpmFromUsPerBeat(us);
                    }
                    found_tempo = true;
                }
                self.setTotalMs(@max(self.totalMs(), @as(f64, @floatFromInt(m.*.time))));
                scan = m.*.next;
            }
            self.ms_per_beat = self.initial_ms_per_beat;
            self.tempo = self.initial_tempo;
            self.recalcTempoRatio(self.initial_tempo);
        }
        // Loading stops playback (MSS: init_sequence → stopped). Status returns
        // to SEQ_DONE, not SEQ_STOPPED: only AIL_stop_sequence sets
        // was_stopped, and SEQ_DONE covers "not yet played".
        self.is_playing.store(false, .release);
        self.is_paused = false;
        self.is_done.store(false, .release);
        self.was_stopped.store(false, .release);
        // The new file starts at zero, so reset what the predecessor left (as
        // rewindToStart does for beat clock, XMIDI loop stack and tempo fade,
        // and resetToBeginning for loops_remaining); otherwise a reused handle
        // reports the old file's beat/measure and loops until restarted.
        self.loops_remaining = self.loop_count;
        // A user tempo (AIL_set_sequence_tempo) is file state like the beat
        // clock, not a handle preference like volume/loop_count: kept, it made
        // recalcTempoRatio apply the old file's ratio and AIL_sequence_tempo
        // report it. Clear it (0 = follow the file) and the fade it drove.
        self.user_bpm = 0;
        self.tempo_ratio = 1.0;
        self.tempo_fade_active = false;
        self.tempo_fade_start_ratio = 1.0;
        self.tempo_fade_target_ratio = 1.0;
        self.tempo_fade_elapsed_ms = 0;
        self.tempo_fade_duration_ms = 0;
        self.xmidi_loop_depth = 0;
        // File state from the predecessor, like the tempo above: the bank
        // select the timbre callback reports and the controller shadow
        // AIL_controller_value reads are what the old file's events set, so
        // a reused handle must not report them for the new file. Channel
        // mapping is kept: it is the caller's routing preference (set via
        // AIL_map_sequence_channel), not file content.
        self.channel_bank = @splat(0);
        for (&self.controller_values) |*chan| {
            for (chan) |*slot| slot.store(0, .release);
        }
        // The CC0 getter reads the soundfont's bank, not the shadow above:
        // reset it too, or a reused handle reports the predecessor's bank.
        // Bend range likewise: tsf channels keep the predecessor file's
        // RPN 0 range, so seed every channel from MDI_DEFAULT_BEND_RANGE
        // (the SDK's per-sequence default) before the new file's events run.
        if (self.driver.claimSoundfont()) |sf| {
            defer self.driver.releaseSoundfontClaim();
            const bend_range = root.mdiDefaultBendRange();
            var ch: i32 = 0;
            while (ch < 16) : (ch += 1) {
                _ = tsf.tsf_channel_midi_control(sf, ch, 0, 0);
                _ = tsf.tsf_channel_set_pitchrange(sf, ch, bend_range);
            }
        }
        self.resyncBeatClockAt(0);
    }

    /// What a pass back to the start must restore, shared by the first start
    /// and a loop restart. `loops_remaining` is untouched: the first pass seeds
    /// it from `loop_count`, a restart spends one.
    fn rewindToStart(self: *Sequence) void {
        self.allNotesOff();
        self.current_msg = self.midi;
        self.setTimeMs(0);
        self.ms_per_beat = self.initial_ms_per_beat;
        // Restart at the file's tempo: a tempo change from the finished pass
        // must not leak in, or ms_per_beat and tempo disagree and the loop
        // plays at the wrong speed.
        self.tempo = self.initial_tempo;
        self.tempo_fade_active = false;
        self.recalcTempoRatio(self.initial_tempo);
        self.xmidi_loop_depth = 0;
        self.next_beat_ms = self.ms_per_beat;
        self.current_beat_in_measure.store(1, .release);
        self.current_measure.store(1, .release);
    }

    /// Reset playback state to the beginning of the sequence (shared by start/stop).
    fn resetToBeginning(self: *Sequence) void {
        self.loops_remaining = self.loop_count;
        self.rewindToStart();
    }

    pub fn start(self: *Sequence) void {
        self.state_mutex.lockUncancelable(io);
        defer self.state_mutex.unlock(io);
        // A repeat start of a playing sequence is the same operation:
        // rewinding would restart the music a second time. Paused counts
        // as playing here (is_playing stays set), so a paused sequence
        // restarts only via stop()+start(), as with samples.
        if (self.is_playing.load(.acquire)) return;
        if (!self.is_initialized) {
            self.ensureSoundInitialized() catch |err| {
                // Say why: the caller sees SEQ_DONE forever otherwise.
                log("Sequence.start: sound init failed ({any}); sequence will not play\n", .{err});
                return;
            };
        }
        self.resetToBeginning();
        const start_result = ma.ma_sound_start(&self.sound);
        if (start_result != ma.MA_SUCCESS) {
            // As in pause/resume: a failed start is not playing, or status()
            // reports SEQ_PLAYING for a silent sequence and the game waits
            // forever for its end callback.
            log("Sequence.start: ma_sound_start failed ({d}: {s}); the sequence stays stopped\n", .{ start_result, maResultDescription(start_result) });
            self.is_playing.store(false, .release);
            self.is_done.store(false, .release);
            self.was_stopped.store(true, .release);
            return;
        }
        self.is_playing.store(true, .release);
        self.is_paused = false;
        self.is_done.store(false, .release);
        self.was_stopped.store(false, .release);
    }

    pub fn stopAndUninit(self: *Sequence) void {
        self.state_mutex.lockUncancelable(io);
        defer self.state_mutex.unlock(io);
        // Record the playing state before clearing it: this is the driver-
        // close path, and status() reports SEQ_PLAYINGBUTRELEASED for a
        // sequence the close stopped mid-play.
        if (self.is_playing.load(.acquire)) self.was_playing_at_close.store(true, .release);
        self.is_playing.store(false, .release);
        if (self.is_initialized) {
            // Teardown path: a refused stop must still uninit (else the voice
            // leaks), but name it instead of the discarded code the
            // stop/pause siblings log.
            const stop_result = ma.ma_sound_stop(&self.sound);
            if (stop_result != ma.MA_SUCCESS) {
                log("Sequence.stopAndUninit: ma_sound_stop failed ({d}: {s}); the sound is uninitialized anyway\n", .{ stop_result, maResultDescription(stop_result) });
            }
            ma.ma_sound_uninit(&self.sound);
            self.is_initialized = false;
        }
    }

    pub fn stop(self: *Sequence) void {
        self.state_mutex.lockUncancelable(io);
        defer self.state_mutex.unlock(io);
        if (self.is_initialized) {
            // A failed stop leaves the voice playing; clearing is_playing and
            // rewinding would report SEQ_STOPPED over audible playback (pause()
            // refuses the same).
            const stop_result = ma.ma_sound_stop(&self.sound);
            if (stop_result != ma.MA_SUCCESS) {
                log("Sequence.stop: ma_sound_stop failed ({d}: {s}); the sequence keeps playing\n", .{ stop_result, maResultDescription(stop_result) });
                return;
            }
        }
        self.is_playing.store(false, .release);
        self.is_paused = false;
        self.is_done.store(false, .release);
        self.was_stopped.store(true, .release);
        self.resetToBeginning();
    }

    pub fn pause(self: *Sequence) void {
        self.state_mutex.lockUncancelable(io);
        defer self.state_mutex.unlock(io);
        if (self.is_playing.load(.acquire) and !self.is_paused) {
            if (self.is_initialized) {
                // Set is_paused only if the stop landed, or a playing
                // sequence reports paused.
                const stop_result = ma.ma_sound_stop(&self.sound);
                if (stop_result != ma.MA_SUCCESS) {
                    log("Sequence.pause: ma_sound_stop failed ({d}: {s}); the sequence keeps playing\n", .{ stop_result, maResultDescription(stop_result) });
                    return;
                }
            }
            self.is_paused = true;
        }
    }

    pub fn resumePlayback(self: *Sequence) void {
        self.state_mutex.lockUncancelable(io);
        defer self.state_mutex.unlock(io);
        if (self.is_playing.load(.acquire) and self.is_paused) {
            if (self.is_initialized) {
                // Clear is_paused only if the voice starts, or a stopped
                // sequence reports playing.
                const start_result = ma.ma_sound_start(&self.sound);
                if (start_result != ma.MA_SUCCESS) {
                    log("Sequence.resumePlayback: ma_sound_start failed ({d}: {s}); the sequence stays paused\n", .{ start_result, maResultDescription(start_result) });
                    return;
                }
            }
            self.is_paused = false;
        }
    }

    pub fn status(self: *Sequence) MidiStatus {
        // Orphaned while playing (driver closed under it): the MSS code for
        // a handle that outlives its device. The close stopped the voice, so
        // is_playing no longer names it; orphaned is the record.
        if (self.orphaned and self.was_playing_at_close.load(.acquire)) return .playing_but_released;
        if (self.is_playing.load(.acquire)) return .playing; // includes paused state
        if (self.is_done.load(.acquire)) return .done;
        // Loaded-but-never-played -> SEQ_DONE ("finished or not yet played");
        // SEQ_STOPPED only after AIL_stop_sequence, which marks it even if
        // start() never reached a sound.
        return if (self.was_stopped.load(.acquire)) .stopped else .done;
    }

    pub fn setVolume(self: *Sequence, volume: i32, ms: i32) void {
        const new_vol = mss_math.mssVolumeToGain(volume);
        self.volume_bits.store(@bitCast(new_vol), .release);
        // The packed key is the dedup token for the fade below: a repeat
        // of the same call (sequential or concurrent) keeps the running
        // fade instead of re-arming from the current volume over the full
        // duration. Claimed before the initialized check so a faded set
        // made before the sound exists (applied as gain at init) is not
        // re-armed by a repeat after init. An instant set clears the key,
        // so the next faded set arms.
        if (ms > 0) {
            const key = (@as(u64, @intCast(@as(u32, @bitCast(ms)))) << 32) |
                @as(u64, @intCast(@as(u32, @bitCast(volume))));
            if (!self.volume_fade_key.claim(key)) return;
        } else {
            self.volume_fade_key.store(0, .release);
        }
        if (self.is_initialized) {
            if (ms > 0) {
                ma.ma_sound_set_fade_in_milliseconds(&self.sound, -1, new_vol, @intCast(ms));
            } else {
                ma.ma_sound_set_volume(&self.sound, new_vol);
            }
        }
    }

    pub fn setLoopCount(self: *Sequence, count: i32) void {
        self.state_mutex.lockUncancelable(io);
        defer self.state_mutex.unlock(io);
        self.loop_count = count;
        self.loops_remaining = count;
    }

    pub fn getVolume(self: *Sequence) i32 {
        return mss_math.gainToMssVolume(self.gain());
    }

    // One MsPosition for every getMsPosition(): defined by Sample
    // (engine/digital.zig), aliased by Sample3D and here so copies cannot
    // drift. Taken from the owner module directly (filter.zig pattern),
    // not through the root hub's Sample alias.
    pub const MsPosition = digital.Sample.MsPosition;

    pub fn getMsPosition(self: *Sequence) MsPosition {
        return .{
            // Saturating: total_ms comes from TML u32 event times and can
            // exceed maxInt(i32); time_ms accumulates unbounded in playback.
            .current = saturate.satI32(self.timeMs()),
            .total = saturate.satI32(self.totalMs()),
        };
    }

    pub fn setMsPosition(self: *Sequence, ms: i32) void {
        self.state_mutex.lockUncancelable(io);
        defer self.state_mutex.unlock(io);
        self.allNotesOff();
        // The replay below rebuilds controller/bank state from events
        // before the target only, so clear the shadow first (as a load
        // does): seeking back must not keep reporting controllers set
        // past the target, by playback or by an earlier seek's replay.
        self.channel_bank = @splat(0);
        for (&self.controller_values) |*chan| {
            for (chan) |*slot| slot.store(0, .release);
        }
        const target_ms = @as(f64, @floatFromInt(ms));
        self.setTimeMs(target_ms);
        // Replay non-note events before the target (program, control, pitch
        // bend, tempo) so channels have the patches, volumes, pans etc. they
        // would have had playing through.
        self.current_msg = self.midi;
        const soundfont = self.driver.claimSoundfont();
        defer if (soundfont != null) self.driver.releaseSoundfontClaim();
        // The replay below rebuilds bend range from RPN 0 events before the
        // target; seed the pref default first (as a load does) so a seek
        // past such an event, or a file with none, does not keep the range
        // playback had reached past the target.
        if (soundfont) |sf| {
            const bend_range = root.mdiDefaultBendRange();
            var ch: i32 = 0;
            while (ch < 16) : (ch += 1) _ = tsf.tsf_channel_set_pitchrange(sf, ch, bend_range);
        }
        while (self.current_msg) |msg| {
            if (@as(f64, @floatFromInt(msg.*.time)) >= target_ms) break;
            // Track tempo so the beat/measure recalculation uses the tempo at
            // the seek point, not the initial one. Outside the soundfont check:
            // a driver with no bank still needs the seek point's tempo clock.
            if (msg.*.type == tsf.TML_SET_TEMPO) self.applyTempoEvent(msg);
            if (soundfont) |sf| {
                // Map channels as onRead does for live events.
                const phys_ch = self.mapChannel(msg.*.channel);
                switch (msg.*.type) {
                    tsf.TML_PROGRAM_CHANGE => {
                        const bank_flag: u8 = if (phys_ch == 9) 1 else 0;
                        if (tsf.tsf_channel_set_presetnumber(sf, phys_ch, tmlFirstByte(msg), bank_flag) == 0) {
                            log("Sequence.setMsPosition: preset {d} (bank {d}) is not in the soundfont; seek target {d} ms keeps the current preset\n", .{ tmlFirstByte(msg), bank_flag, ms });
                        }
                    },
                    tsf.TML_CONTROL_CHANGE => {
                        const ctrl = tmlFirstByte(msg);
                        const val = tmlSecondByte(msg);
                        // Skip XMIDI reserved controls (112=prefix, 116=FOR, 117=NEXT, 119=trigger)
                        if (ctrl != 112 and ctrl != 116 and ctrl != 117 and ctrl != 119) {
                            // CC0 also feeds channel_bank for the timbre
                            // callback, as the live arm does; a seek past a
                            // bank select must not leave the old bank reported.
                            if (ctrl == 0) self.channel_bank[@intCast(phys_ch)] = @intCast(val);
                            self.recordController(phys_ch, ctrl, val);
                            if (tsf.tsf_channel_midi_control(sf, phys_ch, ctrl, val) == 0) {
                                log("Sequence.setMsPosition: control {d}={d} on channel {d} was rejected during seek to {d} ms\n", .{ ctrl, val, phys_ch, ms });
                            }
                        }
                    },
                    tsf.TML_PITCH_BEND => {
                        if (tsf.tsf_channel_set_pitchwheel(sf, phys_ch, tmlPitchBend(msg)) == 0) {
                            log("Sequence.setMsPosition: pitch bend on channel {d} was rejected during seek to {d} ms\n", .{ phys_ch, ms });
                        }
                    },
                    else => {},
                }
            }
            self.current_msg = msg.*.next;
        }
        self.recalcBeatPosition(target_ms);
    }

    fn recalcBeatPosition(self: *Sequence, target_ms: f64) void {
        if (self.ms_per_beat <= 0) return;
        self.resyncBeatClockAt(target_ms);
        self.xmidi_loop_depth = 0;
    }

    pub fn branchIndex(self: *Sequence, marker_number: u32) void {
        self.state_mutex.lockUncancelable(io);
        defer self.state_mutex.unlock(io);
        var msg: ?*tsf.tml_message = self.midi;
        while (msg) |m| {
            if (m.*.type == tsf.TML_CONTROL_CHANGE and
                tmlFirstByte(m) == 116 and
                @as(u32, tmlSecondByte(m)) == marker_number)
            {
                self.allNotesOff();
                const target_ms = @as(f64, @floatFromInt(m.*.time));
                self.setTimeMs(target_ms);
                self.current_msg = m.*.next;
                self.recalcBeatPosition(target_ms);
                return;
            }
            msg = m.*.next;
        }
    }

    pub fn load(self: *Sequence, data: *anyopaque, size: i32) !void {
        // Guarded as in Sample.load: a negative size panics the i32 -> usize
        // cast in safe modes and becomes a ~4 GB slice in ReleaseFast. The
        // caller's length is unmeasurable here, so one past the whole-file
        // bound is a lie that would slice (and feed the MIDI parser) far past
        // the allocation.
        if (size <= 0) return error.InvalidParam;
        if (@as(u64, @intCast(size)) > limits.max_file_load_bytes) return error.InvalidParam;
        try self.loadMidi(@as([*]const u8, @ptrCast(data))[0..@intCast(size)], 0);
    }

    fn ensureSoundInitialized(self: *Sequence) !void {
        if (self.is_initialized) return;
        // Auto-create a digital driver if none exists (the game may have opened
        // only a MIDI driver), via openDigitalDriver: init() alone leaves it
        // out of the current-driver handle, so every sequence would build
        // another unclosable miniaudio engine. A null return already logged
        // why; the branch below returns error.NoDigitalDriver.
        _ = root.openDigitalDriver(44100, 16, 2);
        if (root.lastDigitalDriver()) |driver| {
            const result = ma.ma_sound_init_from_data_source(&driver.engine, @ptrCast(&self.data_source), ma.MA_SOUND_FLAG_NO_SPATIALIZATION, null, &self.sound);
            if (result != ma.MA_SUCCESS) {
                log("Sequence.ensureSoundInitialized: ma_sound_init_from_data_source failed ({d}: {s})\n", .{ result, maResultDescription(result) });
                return error.SoundInitFailed;
            }
            self.is_initialized = true;
            ma.ma_sound_set_volume(&self.sound, self.gain());
        } else {
            return error.NoDigitalDriver;
        }
    }
};

test "bpmFromUsPerBeat never truncates a slow tempo to zero" {
    try testing.expectEqual(@as(i32, 120), bpmFromUsPerBeat(500_000)); // 500 ms/beat
    try testing.expectEqual(@as(i32, 1), bpmFromUsPerBeat(60_000_000)); // exactly 60 s/beat
    // Past 60 s/beat the quotient is under 1: AIL_tempo would report 0 BPM,
    // which no tempo-ratio consumer can divide by.
    try testing.expectEqual(@as(i32, 1), bpmFromUsPerBeat(60_000_001));
    try testing.expectEqual(@as(i32, 1), bpmFromUsPerBeat(std.math.maxInt(u32)));
    // Zero us/beat gives +Inf, which saturated to maxInt(i32) BPM.
    // Non-positive reads as the slowest tempo.
    try testing.expectEqual(@as(i32, 1), bpmFromUsPerBeat(0));
    try testing.expectEqual(@as(i32, 1), bpmFromUsPerBeat(-500_000));
}

test "bpmFromUsPerBeat rounds to nearest instead of understating by one" {
    // 121 BPM in whole us: 60e6/121 = 495867.77 -> 495868, whose quotient
    // 120.99999... truncation reported as 120.
    try testing.expectEqual(@as(i32, 121), bpmFromUsPerBeat(495_868));
    try testing.expectEqual(@as(i32, 60), bpmFromUsPerBeat(1_000_001));
    // And a quotient just below .5 still rounds down.
    try testing.expectEqual(@as(i32, 120), bpmFromUsPerBeat(500_001));
}

test "an XMIDI loop that never advances the clock stops after the jump budget" {
    var budget: u32 = 3;
    try testing.expect(xmidiShouldJump(0, &budget));
    try testing.expect(xmidiShouldJump(0, &budget));
    try testing.expect(xmidiShouldJump(0, &budget));
    try testing.expect(!xmidiShouldJump(0, &budget));
    try testing.expectEqual(@as(u32, 0), budget);
    budget = 4;
    try testing.expect(!xmidiShouldJump(1, &budget));
    try testing.expectEqual(@as(u32, 4), budget);
    try testing.expect(xmidiShouldJump(2, &budget));
    try testing.expectEqual(@as(u32, 3), budget);
}

test "velocityGain is bit-for-bit the per-note division it replaced" {
    // The render loop divided velocity by 127 per note; the table is the
    // proof that a lookup returns those exact bits for every byte value
    // (a multiply by 1/127 would differ on 14 of them). MIDI velocities
    // are 7-bit, so bytes above 127 clamp at full gain (255 -> 1.0, not 2.0).
    for (0..256) |v| {
        const want: f32 = @as(f32, @floatFromInt(@as(u8, @min(v, 127)))) / 127.0;
        try testing.expectEqual(@as(u32, @bitCast(want)), @as(u32, @bitCast(velocityGain[v])));
    }
    try testing.expectEqual(@as(f32, 1.0), velocityGain[255]);
    try testing.expectEqual(@as(f32, 1.0), velocityGain[128]);
}

test "tml parameter bytes read the union fields in place" {
    // A message as the old C thunks read it: key/velocity at offsets 6/7,
    // pitch_bend the u16 over both. pitch_bend is a host-order field
    // either way (the accessor returned the field value).
    var msg: tsf.tml_message = .{};
    const bytes: [*]u8 = @ptrCast(&msg);
    bytes[tml_param_off] = 60;
    bytes[tml_param_off + 1] = 100;
    try testing.expectEqual(@as(u8, 60), tmlFirstByte(&msg));
    try testing.expectEqual(@as(u8, 100), tmlSecondByte(&msg));
    try testing.expectEqual(@as(u16, 60) | (@as(u16, 100) << 8), tmlPitchBend(&msg));
}

test "satBeatsFloor floors in range and clamps extremes with +1 headroom" {
    try testing.expectEqual(@as(i32, 0), satBeatsFloor(0.0));
    try testing.expectEqual(@as(i32, 7), satBeatsFloor(7.9));
    try testing.expectEqual(@as(i32, -8), satBeatsFloor(-7.9)); // floors toward -inf
    try testing.expectEqual(@as(i32, 0), satBeatsFloor(std.math.nan(f64)));
    // Beyond i32: clamps one below maxInt so callers' `+ 1` cannot overflow.
    try testing.expectEqual(std.math.maxInt(i32) - 1, satBeatsFloor(2e12));
    try testing.expectEqual(std.math.maxInt(i32) - 1, satBeatsFloor(1e300));
}

test "beat clock advances with no beat callback registered" {
    const driver = try MidiDriver.init(testing.allocator);
    defer driver.deinit();
    const seq = try Sequence.init(driver);
    defer seq.deinit();

    seq.ms_per_beat = 500.0;
    seq.beats_per_measure = 4;
    seq.next_beat_ms = 500.0;
    // No beat callback: AIL_sequence_position still reports a moving clock.
    seq.setTimeMs(2600.0);
    seq.fireBeatCallbacks();
    try testing.expectEqual(@as(i32, 2), seq.current_beat_in_measure.load(.acquire));
    try testing.expectEqual(@as(i32, 2), seq.current_measure.load(.acquire));
    try testing.expectEqual(@as(f64, 3000.0), seq.next_beat_ms);
}

test "beat clock resyncs after the per-call beat budget is spent" {
    const driver = try MidiDriver.init(testing.allocator);
    defer driver.deinit();
    const seq = try Sequence.init(driver);
    defer seq.deinit();

    // 1000 ms of beats at 1 ms/beat crosses far more than the 16-beat budget.
    seq.ms_per_beat = 1.0;
    seq.beats_per_measure = 4;
    seq.next_beat_ms = 1.0;
    seq.setTimeMs(1000.0);
    seq.fireBeatCallbacks();
    // Resynced to the derived position, not left 984 ms behind, which would
    // re-run the capped loop every call with the same stale beat.
    try testing.expectEqual(@as(i32, 1), seq.current_beat_in_measure.load(.acquire));
    try testing.expectEqual(@as(i32, 251), seq.current_measure.load(.acquire));
    try testing.expectEqual(@as(f64, 1001.0), seq.next_beat_ms);
}

test "a mid-sequence tempo change re-anchors the beat grid" {
    const driver = try MidiDriver.init(testing.allocator);
    defer driver.deinit();
    const seq = try Sequence.init(driver);
    defer seq.deinit();

    // 60 BPM, four beats in, next beat a full beat away on the 1000 ms grid.
    seq.ms_per_beat = 1000.0;
    seq.initial_ms_per_beat = 1000.0;
    seq.tempo = 60;
    seq.beats_per_measure = 4;
    seq.next_beat_ms = 5000.0;
    seq.setTimeMs(4000.0);
    seq.resyncBeatClock();
    try testing.expectEqual(@as(f64, 5000.0), seq.next_beat_ms);
    try testing.expectEqual(@as(i32, 1), seq.current_beat_in_measure.load(.acquire));
    try testing.expectEqual(@as(i32, 2), seq.current_measure.load(.acquire));

    // The file doubles the tempo here. Old-grid beats 4.5 and 4.9 must fall
    // where the new grid puts them, not at the pending old-grid deadline.
    seq.setTimeMs(4100.0);
    seq.ms_per_beat = 500.0;
    seq.resyncBeatClock();
    // 4100 / 500 = 8.2 beats elapsed: beat 9 of measure 3, next deadline 4500.
    try testing.expectEqual(@as(f64, 4500.0), seq.next_beat_ms);
    try testing.expectEqual(@as(i32, 1), seq.current_beat_in_measure.load(.acquire));
    try testing.expectEqual(@as(i32, 3), seq.current_measure.load(.acquire));
}

test "beat and measure agree on a position before the start of the sequence" {
    const driver = try MidiDriver.init(testing.allocator);
    defer driver.deinit();
    const seq = try Sequence.init(driver);
    defer seq.deinit();

    // AIL_set_sequence_ms_position passes negative ms through: -5000 ms at
    // 500 ms/beat is beat -10, ten beats before the first.
    seq.ms_per_beat = 500.0;
    seq.beats_per_measure = 4;
    seq.resyncBeatClockAt(-5000.0);
    // Measure -2 spans beats -10..-7, so -10 is its third beat. Truncating
    // division put it at beat 3 of measure -1, the wrong bar.
    try testing.expectEqual(@as(i32, 3), seq.current_beat_in_measure.load(.acquire));
    try testing.expectEqual(@as(i32, -2), seq.current_measure.load(.acquire));
    try testing.expectEqual(@as(f64, -4500.0), seq.next_beat_ms);

    // The last beat of that bar, then the first beat of the sequence.
    seq.resyncBeatClockAt(-4500.0);
    try testing.expectEqual(@as(i32, 4), seq.current_beat_in_measure.load(.acquire));
    try testing.expectEqual(@as(i32, -2), seq.current_measure.load(.acquire));
    seq.resyncBeatClockAt(0.0);
    try testing.expectEqual(@as(i32, 1), seq.current_beat_in_measure.load(.acquire));
    try testing.expectEqual(@as(i32, 1), seq.current_measure.load(.acquire));
}

test "beat clock saturates instead of wrapping at the i32 extremes" {
    const driver = try MidiDriver.init(testing.allocator);
    defer driver.deinit();
    const seq = try Sequence.init(driver);
    defer seq.deinit();

    // At the top: beat/measure at maxInt, fire one beat. `beat + 1` used to
    // panic in debug / wrap to minInt in release.
    seq.ms_per_beat = 500.0;
    seq.beats_per_measure = std.math.maxInt(i32);
    seq.next_beat_ms = 0.0;
    seq.setTimeMs(0.0);
    seq.current_beat_in_measure.store(std.math.maxInt(i32), .release);
    seq.current_measure.store(std.math.maxInt(i32), .release);
    seq.fireBeatCallbacks();
    try testing.expectEqual(@as(i32, std.math.maxInt(i32)), seq.current_beat_in_measure.load(.acquire));
    try testing.expectEqual(@as(i32, std.math.maxInt(i32)), seq.current_measure.load(.acquire));

    // At the bottom: a seek-derived minInt beat steps up by one, not around.
    seq.beats_per_measure = 4;
    seq.next_beat_ms = -1_000_000_000.0;
    seq.setTimeMs(-1_000_000_000.0);
    seq.current_beat_in_measure.store(std.math.minInt(i32), .release);
    seq.current_measure.store(std.math.minInt(i32), .release);
    seq.fireBeatCallbacks();
    try testing.expectEqual(@as(i32, std.math.minInt(i32) + 1), seq.current_beat_in_measure.load(.acquire));
    try testing.expectEqual(@as(i32, std.math.minInt(i32)), seq.current_measure.load(.acquire));
}

test "a swap whose bank is still rendering returns instead of waiting forever" {
    // The deadlock-prone state: a render holds a claim, parked in a game
    // callback waiting on this thread. The swap must publish the replacement,
    // give up after the budget, and leave the unclosed bank for a later swap.
    //
    // The verdicts are counts and states, not wall time: with the claim held
    // the wait reports not-idle and the bank stays queued, released the wait
    // reports idle. Only the expired-deadline drive decides below (an
    // already-past start against a held claim), so no verdict rides on
    // machine load. The full-budget swap runs once only because
    // `swapSoundfont` itself must be exercised against a held claim; its
    // elapsed wall time decides nothing (a loaded machine inflates it, a
    // fast one cannot shrink the wait below the deadline the loop itself
    // enforces), and a truly wedged wait is already bounded by the CI job
    // timeout rather than by this test.
    const driver = try MidiDriver.init(testing.allocator);
    defer driver.deinit();
    var bank: u8 = 0;
    @atomicStore(?*tsf.tsf, &driver.soundfont, @ptrCast(&bank), .release);

    const claimed = driver.claimSoundfont();
    try testing.expectEqual(@as(?*tsf.tsf, @ptrCast(&bank)), claimed);
    defer driver.releaseSoundfontClaim();

    // Held claim, expired deadline: not idle, without waiting the budget.
    const past = platformNowNs() -| MidiDriver.swap_wait_budget_ns;
    try testing.expect(!driver.waitForIdleReadersUntil(past));
    // Released claim: idle at once, deadline irrelevant.
    driver.releaseSoundfontClaim();
    try testing.expect(driver.waitForIdleReadersUntil(past));
    const reclaimed = driver.claimSoundfont();
    try testing.expectEqual(@as(?*tsf.tsf, @ptrCast(&bank)), reclaimed);

    driver.swapSoundfont(null, true);

    // Published even though the wait could not complete, and queued.
    try testing.expectEqual(@as(?*tsf.tsf, null), driver.currentSoundfont());
    try testing.expectEqual(@as(usize, 1), driver.pending_closes.items.len);
    try testing.expectEqual(@as(u32, 1), driver.render_readers.load(.seq_cst));

    // Not a real bank: drop the list so deinit does not close it.
    driver.pending_closes.clearRetainingCapacity();
}

test "displaced banks past the old pending cap are kept while renders are stuck" {
    const driver = try MidiDriver.init(testing.allocator);
    defer driver.deinit();
    var banks: [6]u8 align(8) = @splat(0);
    _ = driver.render_readers.fetchAdd(1, .seq_cst);
    defer _ = driver.render_readers.fetchSub(1, .seq_cst);
    for (banks[0..5]) |*b| try driver.pending_closes.append(testing.allocator, @ptrCast(b));
    driver.closeWhenIdle(@ptrCast(&banks[5]));
    try testing.expectEqual(@as(usize, 6), driver.pending_closes.items.len);
    // The stack bytes are not real banks: drop the queue so teardown does not
    // close them.
    driver.pending_closes.clearRetainingCapacity();
}

test "pending bank closes reach the ceiling while renders are stuck" {
    // Each swap against a claimed render queues one displaced bank, so a
    // swap loop with a parked render queues one bank per swap. The queue
    // stops at its ceiling; a bank past it is closed by the swapping call
    // instead of queued (that close runs on a real bank only, so here the
    // queue is filled to the ceiling and held there). The fake banks are
    // stack bytes: the queue is dropped, never closed, at the end.
    const driver = try MidiDriver.init(testing.allocator);
    defer driver.deinit();
    var banks: [max_pending_bank_closes + 1]u8 align(8) = @splat(0);
    _ = driver.render_readers.fetchAdd(1, .seq_cst);
    defer _ = driver.render_readers.fetchSub(1, .seq_cst);
    for (banks[0 .. max_pending_bank_closes - 1]) |*b| {
        try driver.pending_closes.append(testing.allocator, @ptrCast(b));
    }
    driver.closeWhenIdle(@ptrCast(&banks[max_pending_bank_closes - 1]));
    try testing.expectEqual(max_pending_bank_closes, driver.pending_closes.items.len);
    driver.pending_closes.clearRetainingCapacity();
}
