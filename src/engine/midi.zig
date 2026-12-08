//! MIDI engine: MidiDriver loads SoundFont/DLS instruments and Sequence plays
//! XMIDI/SMF data, synthesizing through TSF/TML to the miniaudio output. Backs
//! the AIL_*_sequence MIDI surface.

const std = @import("std");
const root = @import("../root.zig");
const ma = root.ma;
const tsf = root.tsf;
const log = root.log;
const fs_compat = root.fs_compat;
const io = root.io;
const testing = std.testing;
const xmidi = @import("xmidi.zig");

extern fn openmiles_tml_get_key(m: *tsf.tml_message) u8;
extern fn openmiles_tml_get_velocity(m: *tsf.tml_message) u8;
extern fn openmiles_tml_get_control(m: *tsf.tml_message) u8;
extern fn openmiles_tml_get_control_value(m: *tsf.tml_message) u8;
extern fn openmiles_tml_get_program(m: *tsf.tml_message) u8;
extern fn openmiles_tml_get_pitch_bend(m: *tsf.tml_message) u16;

/// (Image identity is pointer+length, recorded at adopt time; see
/// soundfontFromImage. No content hash is kept: hashing a multi-MB bank on
/// every load and repeat-load cost O(image) SHA-256 for an identity the
/// pointer+length pair already claims, and forgetSoundfontImage covers the
/// freed-buffer alias case.)
/// Wall-clock nanoseconds, for a deadline that has to expire on its own.
fn platformNowNs() i64 {
    return @intCast(std.Io.Timestamp.now(io, .awake).nanoseconds);
}

pub const MidiDriver = struct {
    allocator: std.mem.Allocator,
    // The audio thread renders from this pointer while the game thread can
    // replace or close the bank. tsf_close frees it, so a swap that closed the
    // displaced bank inline is a use-after-free the moment a sequence is playing.
    //
    // A renderer claims the bank by bumping render_readers before it loads the
    // pointer, and drops the claim when it is done. A swap publishes the
    // replacement first, then waits until the claim count is zero before
    // closing what it displaced. Only the swapping thread waits, so the audio
    // thread never blocks. Every write goes through swapSoundfont.
    //
    // Read it through currentSoundfont(): the audio thread loads this pointer
    // on every render while a game thread publishes a replacement, so a plain
    // field read is a data race with the swap, whatever the width of the
    // pointer. The release store in swapSoundfont pairs with the acquire load,
    // and with the claim counter the reader bumps first.
    soundfont: ?*tsf.tsf = null,
    render_readers: std.atomic.Value(u32) = .init(0),
    soundfont_mutex: std.Io.Mutex = .init,
    // Banks a swap displaced while a render still held a claim on them. The
    // swap could not close one without waiting out a render that may itself be
    // waiting on the swapping thread, so it is recorded here instead and closed
    // by the next swap that finds the render threads idle, or left to the
    // driver's teardown. A bank sitting here is not freed, only delayed, and
    // the delay is logged.
    // One pointer per displaced bank: a render that never drains grows this by
    // a pointer per swap instead of dropping a bank unclosed.
    pending_closes: std.ArrayListUnmanaged(*tsf.tsf) = .empty,
    master_volume: f32 = 1.0,
    sample_rate: u32 = 44100,
    owns_soundfont: bool = true, // false when soundfont is borrowed (AIL_create_wave_synthesizer)
    // DLS reverb state (stored; not actively applied — TSF has no global reverb bus)
    dls_reverb_room_type: f32 = 0.0,
    dls_reverb_level: f32 = 0.0,
    dls_reverb_reflect_time: f32 = 0.0,
    // 6.5/6.6 AIL_DLS_*_reverb_levels: separate wet/dry pair (wet reuses
    // dls_reverb_level; dry defaults to fully-wet-passthrough 1.0).
    dls_reverb_dry_level: f32 = 1.0,
    // Approximate soundfont memory footprint, captured at load time
    soundfont_size_bytes: u32 = 0,
    // Identity of the soundfont in `soundfont`, so a load naming the same
    // source again is answered with the bank already in place. A bank handle
    // stays valid until it is unloaded, so a second load of one file (a retry
    // after a read error, a scene reloaded, a "is it loaded?" check) used to
    // close the bank the game was still holding and hand back a second copy,
    // leaving one dangling handle per repeat. `soundfont_path` is the resolved
    // path, owned; the image pair records a load from memory. A borrowed bank
    // (AIL_create_wave_synthesizer) records neither, so a borrow never answers
    // a load of its own.
    soundfont_path: ?[:0]u8 = null,
    // Address and length of the image the bank was loaded from, so a retry
    // that hands the same buffer back is recognised. forgetSoundfontImage
    // clears this when the caller's buffer is being freed, which is what
    // stops a *different* image the allocator later placed at the same
    // address from being answered with this bank.
    soundfont_image_ptr: usize = 0,
    soundfont_image_size: u32 = 0,
    // Loads of the bank in `soundfont` that no unload has answered yet. A
    // repeated load of the same source takes one, so N loads of one bank need
    // N unloads before it closes: the state after load/load/unload/unload is
    // the state one load and one unload left.
    soundfont_refs: u32 = 0,
    // DLS processor callback (stored but not invoked; TSF has its own pipeline)
    dls_processor: usize = 0,
    // The driver AIL_DLS_open displaced when it published itself as the current
    // MIDI driver, so AIL_DLS_close can hand that one back instead of leaving
    // the process with no "current" driver at all.
    displaced_driver: ?*MidiDriver = null,
    // Driver-level MIDI callbacks (MSS registers these on HMDIDRIVER, not a
    // sequence): AILEVENTCB(hmi, seq, status, d1, d2) and AILTIMBRECB(hmi, bank, patch).
    // Fired from the audio thread (onRead), registered from the game thread.
    event_callback: std.atomic.Value(usize) = .init(0),
    timbre_callback: std.atomic.Value(usize) = .init(0),
    // DLS filter preferences — stored name/value pairs for AIL_set_filter_DLS_preference
    // and AIL_filter_DLS_attribute round-tripping. Simple last-set wins.
    dls_filter_pref_cutoff: f32 = 0.0,
    dls_filter_pref_compression: f32 = 0.0,

    pub fn init(allocator: std.mem.Allocator) !*MidiDriver {
        const self = try allocator.create(MidiDriver);
        self.* = .{
            .allocator = allocator,
            .soundfont = null,
        };
        // The table is what a close claims, so a device that could not be
        // tracked could not be closed at all: handing it back would leave the
        // game holding a handle whose close is refused as already-closed, with
        // the driver and its soundfont alive for the life of the process. The
        // open fails instead, as a digital driver whose table append failed
        // already does.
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
        // swapSoundfont queues the displaced bank for closeWhenIdle; at
        // teardown no later swap can drain it, so close every pending bank
        // here. A driver close stops its sequences first (destroyMidiDriver),
        // so no render claim remains by this point.
        self.swapSoundfont(null, true);
        for (self.pending_closes.items) |sf| tsf.tsf_close(sf);
        self.pending_closes.deinit(self.allocator);
        self.clearSoundfontSource();
        self.allocator.destroy(self);
    }

    /// Claim the soundfont for rendering, or null when none is loaded. Every
    /// non-null claim pairs with releaseSoundfontClaim, which is what lets a
    /// concurrent swap know the bank is idle enough to close.
    pub fn claimSoundfont(self: *MidiDriver) ?*tsf.tsf {
        _ = self.render_readers.fetchAdd(1, .seq_cst);
        const sf = self.currentSoundfont();
        if (sf == null) self.releaseSoundfontClaim();
        return sf;
    }

    pub fn releaseSoundfontClaim(self: *MidiDriver) void {
        _ = self.render_readers.fetchSub(1, .seq_cst);
    }

    /// The bank the driver holds, or null. The load is the pairing half of the
    /// release store swapSoundfont makes, so a renderer either sees the bank
    /// that was loaded when it took its claim or the one that replaced it, and
    /// never a half-written pointer.
    pub fn currentSoundfont(self: *const MidiDriver) ?*tsf.tsf {
        return @atomicLoad(?*tsf.tsf, &self.soundfont, .acquire);
    }

    /// Publish `next` as the driver's soundfont and close the one it replaces,
    /// after in-flight renders finish with it. The displaced bank is closed
    /// only when it was owned, which is the flag as it stood before this call.
    pub fn swapSoundfont(self: *MidiDriver, next: ?*tsf.tsf, next_owned: bool) void {
        // Publish under the lock, so two concurrent swaps cannot both read the
        // same displaced bank, then release it: the wait below is for a render
        // thread, and that thread is free to call back into a swap of its own
        // from a sequence or driver callback. Holding the lock across the wait
        // is a deadlock: the render blocks on this mutex, this thread blocks on
        // the render's claim, and neither ever moves again.
        self.soundfont_mutex.lockUncancelable(io);
        const previous = @atomicLoad(?*tsf.tsf, &self.soundfont, .acquire);
        const previous_owned = self.owns_soundfont;
        @atomicStore(?*tsf.tsf, &self.soundfont, next, .release);
        self.owns_soundfont = next_owned;
        const displaced: ?*tsf.tsf = if (previous != next and previous_owned) previous else null;
        self.soundfont_mutex.unlock(io);
        self.closeWhenIdle(displaced);
    }

    /// Close `candidate` (and any bank an earlier swap could not close) once no
    /// render holds a claim. A render that outlives the budget is not waited
    /// for: it may be a render inside a callback that is itself blocked on this
    /// thread, and a bounded return beats a process wedged with its audio
    /// thread spinning. The bank is then closed by whichever swap or teardown
    /// next finds the render threads idle.
    fn closeWhenIdle(self: *MidiDriver, candidate: ?*tsf.tsf) void {
        // A bank whose queue append fails stays in this call's hands instead
        // of being dropped: the drain below closes it when the readers go
        // idle, so one allocation failure does not strand it forever.
        var stranded: ?*tsf.tsf = null;
        if (candidate) |sf| {
            self.soundfont_mutex.lockUncancelable(io);
            defer self.soundfont_mutex.unlock(io);
            self.pending_closes.append(self.allocator, sf) catch |err| {
                log("MidiDriver: cannot queue a displaced bank for a later close ({any}); it is closed by this call once readers go idle\n", .{err});
                stranded = sf;
            };
        }

        // Take the whole list under the lock and close outside it: tsf_close
        // runs the bank's teardown, and a callback it reaches must not find the
        // driver lock held.
        var to_close: std.ArrayListUnmanaged(*tsf.tsf) = .empty;
        defer to_close.deinit(self.allocator);
        self.soundfont_mutex.lockUncancelable(io);
        to_close = self.pending_closes;
        self.pending_closes = .empty;
        self.soundfont_mutex.unlock(io);
        if (to_close.items.len == 0) {
            // stranded holds a bank whose queue append failed, so the
            // queue is empty by construction: no drain runs, and leaving
            // it strands the whole bank. Close it here, outside the lock.
            if (stranded) |sf| tsf.tsf_close(sf);
            return;
        }

        if (!self.waitForIdleReaders()) {
            self.soundfont_mutex.lockUncancelable(io);
            // A bank whose requeue append fails has no later swap owed a
            // close, and `to_close`'s backing is freed on return, so leaving
            // it only there strands it. Collect those banks and close them
            // after the unlock, outside the lock like the success path:
            // still a close under a possibly-live render, the same trade
            // deinit makes for banks still pending at teardown, but never
            // with soundfont_mutex held.
            // Reserve room for every requeued bank before moving any: both
            // lists are only mutated under this lock, so appendAssumeCapacity
            // below cannot fail. The old fallback collected banks whose
            // requeue append failed into a second list whose own append could
            // fail too, and that `catch {}` stranded the bank (leaked, never
            // closed). When the reservation itself fails, close the whole
            // taken list (plus `stranded`) after the unlock instead: still a
            // close under a possibly-live render, the same trade deinit
            // makes, but never with soundfont_mutex held and never stranded.
            const stranded_count: usize = @intFromBool(stranded != null);
            const needed = self.pending_closes.items.len +| to_close.items.len +| stranded_count;
            var close_all = false;
            self.pending_closes.ensureTotalCapacity(self.allocator, needed) catch |err| {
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

    /// How long a swap waits for in-flight renders before it gives up on
    /// closing the bank it displaced. One render is a single audio buffer, so a
    /// budget this far past that is a render parked on something, not one that
    /// is still rendering.
    pub const swap_wait_budget_ms: u64 = 500;
    const swap_wait_budget_ns: i64 = @intCast(swap_wait_budget_ms * std.time.ns_per_ms);
    // Gap between claim checks. Long enough that the wait is not a spin on a
    // core the audio thread needs, short enough that the common case (a render
    // that is already on its way out) still closes the bank promptly.
    const swap_retry_sleep_ns: i64 = @intCast(100 * std.time.ns_per_us);

    /// Whether every render claim has been dropped within the budget. The
    /// deadline runs on the platform clock, not the library clock: virtual time
    /// only moves when a test steps it, so a wait measured against it would
    /// never time out.
    fn waitForIdleReaders(self: *const MidiDriver) bool {
        const deadline = platformNowNs() +| swap_wait_budget_ns;
        // A refused sleep must not spin the loop (and must not be read as
        // "the renders finished"): report it once, then keep waiting on the
        // deadline alone. The budget still bounds the wait, so a broken
        // clock cannot wedge the swap forever.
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

    /// Forget which source the loaded soundfont came from, so the next load of
    /// that source is a real load rather than a repeat of this one. The reported
    /// size goes with it: AIL_DLS_get_info answers with it unconditionally, so
    /// leaving the previous bank's length in place reports the size of a bank
    /// that is no longer loaded whenever the new one's size cannot be read.
    pub fn clearSoundfontSource(self: *MidiDriver) void {
        if (self.soundfont_path) |p| self.allocator.free(p);
        self.soundfont_path = null;
        self.soundfont_image_ptr = 0;
        self.soundfont_image_size = 0;
        self.soundfont_size_bytes = 0;
        self.soundfont_refs = 0;
    }

    /// The bank already loaded from `filename`, resolved the way loadSoundfont
    /// records a path, or null. A load that reaches the driver over the file
    /// callbacks carries no image identity: the buffer it read the bytes into
    /// is released when the call returns, and forgetSoundfontImage has already
    /// dropped the record of it. The name is what survives that, so it is what
    /// a repeated load of one file is matched on.
    pub fn soundfontFromFilename(self: *const MidiDriver, filename: []const u8) ?*tsf.tsf {
        if (self.soundfont_path == null) return null;
        // Resolve into a stack buffer and compare there: this lookup runs on
        // every repeated load of an already-loaded file, and the heap copy it
        // used to make (dupe + free per call) was pure churn next to the path
        // compare it fed. A name that does not fit the resolver's buffer (or
        // cannot be resolved) falls back to the recorded path verbatim, which
        // is what the resolver returns for them anyway.
        var resolved_buf: [std.fs.max_path_bytes]u8 = undefined;
        const resolved = fs_compat.maybeResolveCaseInsensitivePath(filename, &resolved_buf) orelse filename;
        // The bank already loaded from `resolved`, or null. A load that finds
        // one keeps it: the handle the earlier load returned is still live.
        const p = self.soundfont_path orelse return null;
        if (!std.mem.eql(u8, p, resolved)) return null;
        return self.currentSoundfont();
    }

    /// The bank `filename` names if the driver already has it, taking a
    /// reference on it, and null when it has to be loaded. This is the check
    /// AIL_DLS_load_file makes before it reads the file: without it a second
    /// load of a file the driver already has read the bytes again, closed the
    /// bank the game was still holding, and handed back a second copy of it.
    pub fn retainSoundfontForFile(self: *MidiDriver, filename: []const u8) ?*anyopaque {
        const sf = self.soundfontFromFilename(filename) orelse return null;
        self.soundfont_refs += 1;
        return @ptrCast(sf);
    }

    /// Record `filename` as the source of the bank now loaded, so a later load
    /// of that file is a repeat of this one and not a load of its own. Called
    /// after the bank is in place, since loadSoundfontImage clears the record
    /// as it installs one.
    pub fn adoptSoundfontFilename(self: *MidiDriver, filename: []const u8) !void {
        const resolved = try fs_compat.dupeResolvedPathZ(self.allocator, filename);
        if (self.soundfont_path) |p| self.allocator.free(p);
        self.soundfont_path = resolved;
    }

    /// Record `data` of `size` bytes as the source of the bank now loaded, so
    /// a later load of the same buffer is a repeat of this one. Called after
    /// the bank is in place, since a load clears the record as it installs one.
    pub fn adoptSoundfontImage(self: *MidiDriver, data: [*c]const u8, size: u32) void {
        self.soundfont_image_ptr = @intFromPtr(data);
        self.soundfont_image_size = size;
    }

    /// The bank already loaded from the image at `data` of `size` bytes, or
    /// null. Same pointer and length as adoptSoundfontImage recorded is the
    /// identity; re-hashing the whole (multi-MB) image with SHA-256 on every
    /// repeat load answered that at O(image) cost. A different image the
    /// allocator placed at this address after the source buffer was freed is
    /// told apart by forgetSoundfontImage clearing the record, and a
    /// different-size image by the length check.
    pub fn soundfontFromImage(self: *const MidiDriver, data: [*c]const u8, size: u32) ?*tsf.tsf {
        if (self.soundfont_image_ptr != @intFromPtr(data)) return null;
        if (self.soundfont_image_size != size) return null;
        const sf = self.currentSoundfont() orelse return null;
        return sf;
    }

    /// Drop the image identity of a bank whose source buffer the caller is
    /// about to free, keeping the bank itself. AIL_DLS_load_file's VFS path
    /// reads an image into a buffer it releases when it returns, so leaving
    /// that address recorded keyed a live bank to memory that no longer
    /// existed. Dropping the record here is what stops a different image the
    /// allocator later places at that address from being answered with this
    /// bank. The refs the loads took are untouched, so the bank still closes
    /// on the unload that answers the last of them.
    pub fn forgetSoundfontImage(self: *MidiDriver, data: [*c]const u8, size: u32) void {
        if (self.soundfont_image_ptr != @intFromPtr(data)) return;
        if (self.soundfont_image_size != size) return;
        self.soundfont_image_ptr = 0;
        self.soundfont_image_size = 0;
    }

    /// Milliseconds of MIDI time one output frame carries. A driver with no
    /// output rate has no frame time at all, and the unguarded 1000/rate it
    /// would otherwise yield is an infinity: the render loop would add it to
    /// `time_ms`, and every position read afterwards would be INF, NaN, or
    /// saturated to the counter maximum. Reports 0, which renders the buffer
    /// without advancing MIDI time.
    pub fn msPerFrame(self: *const MidiDriver) f64 {
        if (self.sample_rate == 0) return 0;
        return 1000.0 / @as(f64, @floatFromInt(self.sample_rate));
    }

    /// Every hydra index the vendored tsf dereferences has to name a record
    /// that exists, in ascending order, before tsf_load_memory sees the image.
    /// tsf walks preset->bag->gen and inst->bag->gen chains with indices read
    /// straight from the file (`pphdr[1].presetBagNdx`, `ppbag[1].genNdx`, and
    /// `&hydra->shdrs[genAmount]` for a GenSampleID generator, which it does
    /// not bound-check at all) and treats each record's index field as the
    /// next record's start. A bank whose GenSampleID names sample 9999 of a
    /// two-record shdr table does not fail that load: it reads a fabricated
    /// tsf_hydra_shdr out of adjacent heap into the region the game then
    /// synthesizes from, and a bag index past the table walks the preset
    /// tables the same way. The check is the SF2 spec's own shape — each
    /// index field names the first record of the next level, the tables end
    /// with a terminal record, and the fields only ever ascend — so a bank
    /// that conforms passes unchanged and one that does not is refused here,
    /// with the previous bank in place, instead of inside tsf. An image that
    /// is not an `sfbk` RIFF is left to tsf, which rejects it itself.
    fn validateSf2Hydra(image: []const u8) bool {
        if (image.len < 12 or !std.mem.eql(u8, image[0..4], "RIFF") or !std.mem.eql(u8, image[8..12], "sfbk")) return true;
        const riff_end: usize = @min(image.len, 8 +| @as(usize, std.mem.readInt(u32, image[4..8], .little)));
        // The pdta subchunk payloads, located the way tsf's chunk walk finds
        // them: a LIST whose type is `pdta`, with each record table the last
        // chunk of its name (a repeated chunk replaces the earlier table in
        // tsf, allocation aside).
        const Chunk = struct { data: []const u8 = &.{}, seen: bool = false };
        var phdr: Chunk = .{};
        var pbag: Chunk = .{};
        var pgen: Chunk = .{};
        var inst: Chunk = .{};
        var ibag: Chunk = .{};
        var igen: Chunk = .{};
        var shdr: Chunk = .{};
        // The sample count tsf converts from the first `smpl` chunk of the
        // first `sdta` list: later `smpl` chunks are skipped by its walk, so
        // a bank's samples are bounded by this one length, in 16-bit samples.
        var smpl_samples: ?u32 = null;
        var pos: usize = 12;
        while (pos + 8 <= riff_end) {
            const id = image[pos..][0..4];
            const size: usize = std.mem.readInt(u32, image[pos + 4 ..][0..4], .little);
            const body = pos + 8;
            if (body +| size > riff_end) break;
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
                    sub += 8 + sub_size + (sub_size & 1);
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
                    sub += 8 + sub_size + (sub_size & 1);
                }
            }
            pos += 8 + size + (size & 1);
        }
        // tsf only builds presets when every table it indexes exists, and
        // only reads a table whose size is a whole number of records, so a
        // missing or ragged table is a load tsf refuses on its own. pmod and
        // imod are never dereferenced, so they are not required here.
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
            if (counts[i] == 0) return true;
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
        // Each index field, read at its record offset, has to stay inside the
        // table it indexes and never descend: tsf's end pointer for one
        // record is the next record's field, and a descent walks its loop
        // forward through memory that is not the table at all.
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
        // The bag fields name a bag tsf dereferences (and reads the bag after
        // it), so they stay inside their tables. The gen fields are only ever
        // used as an end pointer — the terminal bag's gen index is the gen
        // count itself in a conforming bank — so they may reach it.
        if (!IndexChain.ok(phdr_t, n_phdr, 24, n_pbag)) return false;
        if (!IndexChain.ok(pbag_t, n_pbag, 0, n_pgen + 1)) return false;
        if (!IndexChain.ok(inst_t, n_inst, 20, n_ibag)) return false;
        if (!IndexChain.ok(ibag_t, n_ibag, 0, n_igen + 1)) return false;
        // The two generator operands tsf turns into table lookups. Instrument
        // it bounds itself; sample it does not, which is the read above.
        for (0..n_pgen) |r| {
            if (pgen_t.u16at(r, 0) == 41 and pgen_t.u16at(r, 2) >= n_inst) return false;
        }
        for (0..n_igen) |r| {
            if (igen_t.u16at(r, 0) == 53 and igen_t.u16at(r, 2) >= n_shdr) return false;
        }
        // Sample extents tsf trusts at render time. Its region fixup adds a
        // sample's start/end/loop offsets to the zone's address generators
        // (unsigned, unchecked) and clamps only the loop end and the sample
        // end down to the converted sample count; a start past the buffer
        // leaves the voice position past the end (silent), but a start
        // inside with an end at or past the count reads one float past the
        // allocation when the interpolation step touches the last sample
        // (the fixup's own `end++` makes even `count - 1` read past it),
        // and a negative address offset wraps the start below zero into a
        // wild read. Bound every non-terminal sample header to the `smpl`
        // data leaving the two samples that step needs, and bound the
        // signed address offsets the same way. A bank with no `smpl` chunk
        // is one tsf refuses for missing sample data, so its headers are
        // left alone.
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
            for (0..n_igen) |r| {
                switch (igen_t.u16at(r, 0)) {
                    // Start/End/StartLoop/EndLoop address offsets: signed
                    // amounts added to the sample header in unsigned math.
                    0, 1, 2, 3 => {
                        const amt: i16 = @bitCast(igen_t.u16at(r, 2));
                        // Shdr fields are at most n_smpl - 2 (checked above
                        // for every sample this generator can name), so an
                        // offset that still lands inside the buffer needs
                        // its magnitude bounded by the buffer length less
                        // that headroom: a larger negative wraps the
                        // unsigned sum past the buffer, and a larger
                        // positive pushes a start that was inside past the
                        // clamped end into the interpolation read.
                        const bound: i64 = @as(i64, @intCast(n_smpl)) - 2;
                        const amt64: i64 = amt;
                        if (amt64 < -bound or amt64 > bound) return false;
                    },
                    else => {},
                }
            }
        }
        return true;
    }

    pub fn loadSoundfont(self: *MidiDriver, filename: []const u8) !void {
        const path_z = try fs_compat.dupeResolvedPathZ(self.allocator, filename);
        const already = if (self.soundfont_path) |p| std.mem.eql(u8, p, path_z) and self.currentSoundfont() != null else false;
        if (already) {
            // The same file is already loaded. Keep the bank: replacing it
            // closed the handle the first load returned while the game was
            // still holding it, so every repeat of the load cost one dangling
            // handle and a second copy of the bank's memory. Nothing else the
            // load does applies here either, the bank already has it.
            log("loadSoundfont: '{s}' is already loaded; the bank in place is kept\n", .{filename});
            self.allocator.free(path_z);
            self.soundfont_refs += 1;
            return;
        }
        // The image is read here rather than handed to tsf_load_filename: that
        // opens the file with fopen, which reads its name in the process ANSI
        // code page on Windows, so a bank under "Juegos\Aventura Épica\" was
        // looked for under a name every character outside that code page had
        // been replaced in, and the load failed on a file that was there. The
        // reader below takes the UTF-8 path the rest of the library speaks and
        // opens it as UTF-16, and tsf_load_memory keeps the bytes only for the
        // duration of the load, so the buffer is released on the way out.
        const image = root.readWholeFile(path_z) catch |err| {
            log("loadSoundfont: cannot read '{s}' ({any})\n", .{ filename, err });
            self.allocator.free(path_z);
            return error.SoundFontLoadFailed;
        };
        defer root.global_allocator.free(image);
        // tsf_load_memory takes a C `int`; a bank that large cannot be loaded
        // through this call at all, and truncating the length would hand tsf a
        // header without the chunks it indexes.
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
        // Load the replacement before releasing the one being replaced: a
        // load that fails leaves the driver exactly as a single run left it,
        // still playing the previous soundfont, rather than silent with no bank.
        const loaded = tsf.tsf_load_memory(image.ptr, @intCast(image.len));
        if (loaded == null) {
            self.allocator.free(path_z);
            return error.SoundFontLoadFailed;
        }
        self.adoptOutputRate();
        // Configure the bank before it is published, not after. A sequence that
        // renders the moment the swap lands reads the bank's output format, and
        // setting it once the audio thread can see the bank is a data race
        // against that render.
        tsf.tsf_set_output(loaded, tsf.TSF_STEREO_INTERLEAVED, @intCast(self.sample_rate), 0);
        self.swapSoundfont(loaded, true);
        self.clearSoundfontSource();
        self.soundfont_path = path_z;
        self.soundfont_refs = 1;
        // The image just read in full is the size AIL_DLS_get_info reports, so
        // record it instead of re-opening and re-stat'ing the same file for a
        // number the read already produced. `image.len` is the read count the
        // loader accepted, already within the file cap readWholeFile enforces;
        // the u32 clamp is the only step a stat length would have needed.
        self.soundfont_size_bytes = @intCast(@min(image.len, @as(usize, std.math.maxInt(u32))));
    }

    /// Load a DLS/SF2 image, or hand back the bank already loaded from this
    /// same buffer. The handle the first load returned stays the live bank, so
    /// a retried memory load cannot leave the game holding a closed one.
    pub fn loadSoundfontImage(self: *MidiDriver, data: [*c]const u8, size: u32) !*tsf.tsf {
        if (self.soundfontFromImage(data, size)) |sf| {
            log("loadSoundfontImage: this image is already loaded; the bank in place is kept\n", .{});
            self.soundfont_refs += 1;
            return sf;
        }
        // tsf_load_memory takes a C `int`; an image past that cannot be handed
        // to it, and truncating the length would give tsf a header without the
        // chunks it indexes. See loadSoundfont for the file-path form.
        if (size > std.math.maxInt(c_int)) {
            log("loadSoundfontImage: image is {d} bytes, past what a C int length carries\n", .{size});
            return error.SoundFontLoadFailed;
        }
        if (!validateSf2Hydra(data[0..size])) {
            log("loadSoundfontImage: this image names hydra records past their tables; refusing the bank before tsf reads it\n", .{});
            return error.SoundFontLoadFailed;
        }
        const loaded = tsf.tsf_load_memory(data, @intCast(size));
        if (loaded == null) return error.SoundFontLoadFailed;
        const bank = loaded.?;
        // Same rate the file path adopts: the data source hands the engine
        // frames at self.sample_rate, so a fixed 44100 here played a
        // 22050 Hz device at half speed. Applied before the bank is published,
        // for the reason the file path sets its output there.
        self.adoptOutputRate();
        tsf.tsf_set_output(bank, tsf.TSF_STEREO_INTERLEAVED, @intCast(self.sample_rate), 0);
        self.swapSoundfont(bank, true);
        self.clearSoundfontSource();
        self.adoptSoundfontImage(data, size);
        self.soundfont_refs = 1;
        // `size` is already u32, so it is the record verbatim; the u64 clamp
        // The length is already in hand here; the file path records the same
        // number from the image it read.
        self.soundfont_size_bytes = size;
        return bank;
    }

    /// Take the output rate from the open playback device, if it has one. An
    /// engine with no device reports a rate of 0, and adopting it would leave
    /// every ms-per-frame conversion dividing by zero on the audio thread, so
    /// keep the last rate that can actually time anything.
    fn adoptOutputRate(self: *MidiDriver) void {
        if (root.lastDigitalDriver()) |dig| {
            // The digital driver caches its engine rate at init (see
            // DigitalDriver.engine_sample_rate); reading it back here is
            // the same value miniaudio would recompute through the device.
            const rate = dig.engine_sample_rate;
            if (rate > 0) self.sample_rate = rate;
        }
    }

    pub fn loadDLS(self: *MidiDriver, filename: []const u8) !*anyopaque {
        try self.loadSoundfont(filename);
        return @ptrCast(self.currentSoundfont().?);
    }

    pub fn unloadDLS(self: *MidiDriver, bank: *anyopaque) void {
        const sf: *tsf.tsf = @ptrCast(@alignCast(bank));
        if (self.currentSoundfont()) |current_sf| {
            if (current_sf == sf) {
                // A load of this bank that no unload has answered yet keeps it
                // loaded: the game may still be holding the handle the first
                // load returned.
                if (self.soundfont_refs > 1) {
                    self.soundfont_refs -= 1;
                    return;
                }
                self.swapSoundfont(null, true);
                self.clearSoundfontSource();
                // AIL_DLS_get_info reports the size unconditionally, so a
                // released bank must not keep reporting its length.
                self.soundfont_size_bytes = 0;
            }
        }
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

/// Drop every lock held by `owner`. A lock outlives the handle that took it
/// unless the owner is torn down explicitly: a game that closes its MIDI
/// driver (or frees a sequence that locked a channel) otherwise leaves the
/// slots reserved by a freed pointer, and each leak costs one of the 15
/// lockable channels for the life of the process, until AIL_lock_channel
/// answers -1 forever. Releasing by owner is also the only form a teardown
/// path can use, since a single release call names one channel.
pub fn releaseAllChannels(owner: *anyopaque) void {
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
/// per beat (a 60 s beat) the 60000/ms_per_beat quotient falls under 1 and
/// truncates to 0, which AIL_tempo then reports and every tempo-ratio
/// consumer reads as "no tempo". Clamp instead of storing a zero beat rate.
const min_tempo_bpm: i32 = 1;

/// A file's tempo in whole BPM, from its microseconds-per-beat value. Both
/// callers of this derivation (the live event and the initial-tempo scan)
/// would otherwise truncate a slow tempo to zero. Any width: the TML accessor
/// returns a C int while a test literal reads more naturally unsigned.
///
/// The quotient is rounded to nearest, not truncated: a standard tempo meta
/// encodes 120 BPM as 500000 us, but a file written for 121 BPM carries
/// 495868 us (60e6/121 = 495867.77 rounded), and the true quotient
/// 120.99999... truncates to 120, understating every such tempo by one
/// beat. The reported BPM is also the base of the user-tempo ratio, so the
/// error scaled playback speed. Half values round up (`@round`), matching
/// the volume getter's nearest-int convention elsewhere.
fn bpmFromUsPerBeat(us_per_beat: anytype) i32 {
    // Zero (and any non-positive) us/beat has no finite quotient: 60000/0 is
    // +Inf, which satI32 saturates to maxInt(i32) -- a tempo ratio of 2^31
    // that the caller's `> 0` guard normally keeps out, but the helper must
    // not manufacture it. Read it as the slowest tempo instead.
    if (us_per_beat <= 0) return min_tempo_bpm;
    const ms_per_beat = @as(f64, @floatFromInt(us_per_beat)) / 1000.0;
    return @max(min_tempo_bpm, root.satI32(@round(60_000.0 / ms_per_beat)));
}

/// Nested XMIDI FOR loops a sequence may keep open at once.
const max_xmidi_loop_depth = 8;

/// XMIDI FOR/NEXT jumps one buffer refill may take before the loop is dropped.
/// A jump costs no frames, so a body that never advances the clock (CC116 with
/// count 0 whose next message is CC117) would otherwise re-dispatch that NEXT
/// forever. Real bodies advance; the budget only bounds the degenerate one.
const max_xmidi_jumps_per_buffer: u32 = 256;

/// True when an XMIDI NEXT should jump back to its FOR. `budget` is the jumps
/// still allowed in this buffer; a finished loop (count 1) and an exhausted
/// budget both decline, and only a taken jump spends the budget.
fn xmidiShouldJump(count: i32, budget: *u32) bool {
    if (!((count == 0) or (count > 1))) return false;
    if (budget.* == 0) return false;
    budget.* -= 1;
    return true;
}

/// Truncate an f64 beat count into i32 with floor (round toward -inf) rounding,
/// clamping the high side one unit below maxInt so every caller's `+ 1`
/// (beat/measure bookkeeping) stays overflow-free. ms_per_beat can be as small
/// as 0.001 (a crafted 1-us-per-beat tempo event), pushing time/ms_per_beat
/// far past i32 range where @intFromFloat would panic. Saturated first: a beat
/// count far below minInt(i32) must not have a whole negative magnitude added
/// to it, which would leave the range.
fn satBeatsFloor(v: f64) i32 {
    if (std.math.isNan(v)) return 0;
    return @min(root.satI32(@floor(v)), std.math.maxInt(i32) - 1);
}

pub const Sequence = struct {
    driver: *MidiDriver,
    // The allocator the driver was built with, held here rather than read back
    // through `driver`: a game releases its sequence handles after closing the
    // driver as often as before it, and reading the driver to free the sequence
    // then dereferenced the driver the close had already freed.
    allocator: std.mem.Allocator,
    // Set by a driver close, which stops the sequence and leaves its handle
    // alive for the game to release. The sequence stays in the tracked table
    // until then: the table is what tells a repeated release that the handle is
    // gone, and a flag inside the struct is read from memory the first release
    // already freed. An orphaned entry is skipped by every walk, so its stale
    // driver address is never compared against a live one.
    orphaned: bool = false,
    midi: ?*tsf.tml_message = null,
    current_msg: ?*tsf.tml_message = null,
    time_ms: f64 = 0,
    total_ms: f64 = 0,
    // Playback flags are written under state_mutex but read without it: by
    // status() on the caller's thread and by the root registry's active-sequence
    // count. Atomic so those reads are race-free without taking a lock the audio
    // thread may already hold. is_paused has no unlocked reader and is plain.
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
    volume: f32 = 1.0,
    tempo: i32 = 120,
    user_bpm: i32 = 0, // explicitly set by AIL_set_sequence_tempo (0 = follow MIDI file)
    tempo_ratio: f64 = 1.0, // user_bpm / file_bpm; scales time advancement in onRead
    initial_tempo: i32 = 120, // file's initial BPM (from first TML_SET_TEMPO at time 0)
    initial_ms_per_beat: f64 = 500.0, // file's initial ms/beat (reset on start/loop)
    // Read back by the game's sequence callbacks, which the audio thread fires
    // while holding state_mutex, so this cannot be a plain field: the game
    // calls AIL_set_sequence_user_data from that same callback and would
    // deadlock on the mutex.
    user_data: [root.user_data_slots]std.atomic.Value(u32) = @splat(.init(0)),
    // Beat/measure tracking
    ms_per_beat: f64 = 500.0, // current ms/beat (MIDI-time units = file BPM based)
    next_beat_ms: f64 = 500.0,
    // Advanced on the audio thread under state_mutex, read by
    // AIL_sequence_position from any thread (including from inside a beat
    // callback, where taking state_mutex would deadlock).
    current_beat_in_measure: std.atomic.Value(i32) = .init(1),
    current_measure: std.atomic.Value(i32) = .init(1),
    beats_per_measure: i32 = 4,
    // Callbacks (per-sequence: beat/prefix/trigger/sequence take HSEQUENCE).
    // event/timbre are driver-level and live on MidiDriver instead. Registered
    // from the game's thread and read by the audio thread, so atomic.
    beat_callback: std.atomic.Value(usize) = .init(0),
    prefix_callback: std.atomic.Value(usize) = .init(0),
    trigger_callback: std.atomic.Value(usize) = .init(0),
    sequence_callback: std.atomic.Value(usize) = .init(0),
    // Per-channel bank select (CC0 MSB) for timbre_callback
    channel_bank: [16]i32 = @splat(0),
    // XMIDI FOR/NEXT loop stack. A deeper FOR is ignored; the NEXT that would
    // have closed it then finds the enclosing loop instead.
    xmidi_loop_depth: usize = 0,
    xmidi_loop_stack: [max_xmidi_loop_depth]XmidiLoopEntry = @splat(.{}),
    // Channel mapping: channel_map[logical] = physical. Identity by default.
    // AIL_map_sequence_channel writes it from the game's thread while the audio
    // thread resolves channels in onRead, so each slot is atomic.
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

    /// Beat callbacks one fireBeatCallbacks call may fire before it resyncs
    /// the clock. The sibling of max_xmidi_jumps_per_buffer: a tempo so short
    /// that more beats than this fell between two calls would re-fire the
    /// capped run on every later call, so past the budget the clock is derived
    /// from the elapsed time instead.
    const max_beat_callbacks_per_call: u32 = 16;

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

    pub fn getUserData(self: *const Sequence, index: u32) u32 {
        return self.user_data[userDataSlotIndex(index)].load(.acquire);
    }

    pub fn setUserData(self: *Sequence, index: u32, value: u32) void {
        self.user_data[userDataSlotIndex(index)].store(value, .release);
    }

    /// Fold an unsigned slot index into `0..user_data_slots`, the same clamp
    /// `root.userDataIndex` applies to the signed ABI value, so both spellings
    /// land on the same slot. Takes `u32` because the C ABI index is already
    /// folded by `userDataIndex` before it reaches here; the clamp is the
    /// guard for any other caller.
    fn userDataSlotIndex(index: u32) usize {
        return @intCast(@min(index, @as(u32, @intCast(root.user_data_slots - 1))));
    }

    /// Send CC 123 (All Notes Off) on all 16 MIDI channels to avoid stuck notes.
    /// Claims the bank the way render does: this runs from the audio thread and
    /// from control methods, and a swap must not free the bank under either.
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
            // The new grid is anchored at time_ms, not carried over from the old
            // one. A pending beat deadline set at the old tempo can sit many
            // beats past time_ms under a faster one, so leaving it would skip
            // every beat between the tempo change and it, and the reported
            // measure would run behind the music for the rest of the sequence.
            self.resyncBeatClock();
        }
    }

    /// Re-derive the beat and measure counters, and the next beat deadline,
    /// from `at_ms` under the current `ms_per_beat`. Every point that moves the
    /// beat grid mid-sequence (a TML_SET_TEMPO event, an XMIDI loop-back, a
    /// seek) or falls out of the fire budget goes through here, so the reported
    /// position is always the one the file's tempo implies rather than an
    /// accumulation from whenever the grid last changed.
    fn resyncBeatClockAt(self: *Sequence, at_ms: f64) void {
        if (self.ms_per_beat <= 0) return;
        // Floor the beat count, not truncate toward zero. The counters below
        // pair `@mod` (Euclidean) with `@divFloor`, and the deadline must be the
        // next boundary at or after `at_ms`; truncating a negative, fractional
        // quotient skipped a beat that was still in the future (ms_per_beat is
        // fractional for any tempo meta whose us/beat is not a multiple of
        // 1000, e.g. 333333).
        const beats = satBeatsFloor(at_ms / self.ms_per_beat);
        self.next_beat_ms = @as(f64, @floatFromInt(beats + 1)) * self.ms_per_beat;
        // Both counters floor the beat count. `@mod` is already Euclidean, so
        // pairing it with `@divTrunc` disagreed below zero: a seek to a negative
        // ms (AIL_set_sequence_ms_position passes the value through verbatim)
        // put beat -10 in a 4/4 bar at beat 3 of measure -1, where the two
        // counters describe different bars. `@divFloor` makes the pair agree.
        // The divisor is floored at 1 so no time signature can divide by zero.
        const per_measure: i64 = @max(self.beats_per_measure, 1);
        const b: i64 = beats;
        self.current_beat_in_measure.store(@intCast(@mod(b, per_measure) + 1), .release);
        self.current_measure.store(@intCast(@divFloor(b, per_measure) + 1), .release);
    }

    fn resyncBeatClock(self: *Sequence) void {
        self.resyncBeatClockAt(self.time_ms);
    }

    /// Clamp a raw user/file BPM ratio into the range every consumer can
    /// divide by: games request extreme values, and onRead needs a non-zero
    /// divisor. onRead guards the same lower bound inline on its render path.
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
        self.user_bpm = target_bpm;
        self.tempo_fade_start_ratio = self.tempo_ratio;
        // Past the early return above, self.tempo is already known positive.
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
    /// ms-per-frame, independent of any OS clock), updating `tempo_ratio` in place.
    fn advanceTempoFade(self: *Sequence, real_ms: f64) void {
        if (!self.tempo_fade_active) return;
        self.tempo_fade_elapsed_ms += real_ms;
        if (self.tempo_fade_duration_ms <= 0 or self.tempo_fade_elapsed_ms >= self.tempo_fade_duration_ms) {
            self.tempo_ratio = self.tempo_fade_target_ratio;
            self.tempo_fade_active = false;
        } else {
            const t = self.tempo_fade_elapsed_ms / self.tempo_fade_duration_ms;
            self.tempo_ratio = self.tempo_fade_start_ratio + (self.tempo_fade_target_ratio - self.tempo_fade_start_ratio) * t;
        }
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
        const self = try driver.allocator.create(Sequence);
        self.* = .{
            .driver = driver,
            .allocator = driver.allocator,
            .sound = undefined,
            .data_source = undefined,
        };

        var config = ma.ma_data_source_config_init();
        config.vtable = &data_source_vtable;

        const result = ma.ma_data_source_init(&config, &self.data_source);
        if (result != ma.MA_SUCCESS) {
            driver.allocator.destroy(self);
            return error.DataSourceInitFailed;
        }

        // Track the handle before handing it back: closeMidiDriver stops the
        // sequences it holds before uninitializing the engine, so a sequence
        // missing from that table would leave its sound attached to an engine
        // that is being torn down under it.
        if (!root.registerSequence(self)) {
            ma.ma_data_source_uninit(&self.data_source);
            driver.allocator.destroy(self);
            return error.SequenceUntrackable;
        }
        return self;
    }

    /// Release the handle. A second release of it, and a release from two
    /// threads, frees the sequence once: the tracked-table entry is the claim
    /// token, taken under the lock that guards the table, and a handle the table
    /// does not name is one that is already gone. The free behind it is not
    /// idempotent, so a repeat uninitializes a sound and a data source over
    /// freed memory and hands the allocator an address it has released.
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
        // Pointer arithmetic, not @fieldParentPtr: on a 32-bit target
        // `data_source` sits at a 2-aligned offset, so recovering the parent
        // through the field pointer's type (alignment 2) to the parent type
        // (alignment @alignOf(Sequence)) is a compile error there even though
        // the allocation really is Sequence-aligned (`create(Sequence)`).
        const self: *Sequence = @ptrFromInt(@intFromPtr(pDataSource.?) - @offsetOf(Sequence, "data_source"));
        if (!self.is_playing.load(.acquire)) {
            if (pFramesRead) |pr| pr.* = 0;
            return ma.MA_SUCCESS;
        }
        // tryLock so the audio thread never blocks waiting for a control-path
        // method (start/stop/setMsPosition/etc.). If contended, render silence
        // for this buffer. The next callback retries.
        if (!self.state_mutex.tryLock()) {
            if (pFramesRead) |pr| pr.* = 0;
            return ma.MA_SUCCESS;
        }
        defer self.state_mutex.unlock(io);
        // Hold the bank for the whole callback, so a game thread that swaps it
        // waits out this render instead of freeing the bank mid-callback.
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
        while (framesProcessed < frameCount) {
            const framesRemaining = frameCount - framesProcessed;
            if (self.current_msg) |msg| {
                const timeToNextEvent = @as(f64, @floatFromInt(msg.*.time)) - self.time_ms;
                if (timeToNextEvent <= 0) {
                    var xmidi_jumped = false;
                    const phys_ch = self.mapChannel(msg.*.channel);
                    switch (msg.*.type) {
                        tsf.TML_NOTE_ON => {
                            // Use channel-aware API: tsf_note_on's second arg is preset_index,
                            // not channel. tsf_channel_note_on dispatches via channel's assigned patch.
                            _ = tsf.tsf_channel_note_on(soundfont, phys_ch, openmiles_tml_get_key(msg), @as(f32, @floatFromInt(openmiles_tml_get_velocity(msg))) / 127.0);
                        },
                        tsf.TML_NOTE_OFF => {
                            tsf.tsf_channel_note_off(soundfont, phys_ch, openmiles_tml_get_key(msg));
                        },
                        tsf.TML_PROGRAM_CHANGE => {
                            const prog = openmiles_tml_get_program(msg);
                            var allow: i32 = 1;
                            // One load, one call: a second load inside the guard
                            // can observe an unregister that landed between the
                            // two and hand @ptrFromInt(0) to the call.
                            const timbre_raw = self.driver.timbre_callback.load(.acquire);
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
                            const ctrl = openmiles_tml_get_control(msg);
                            const val = openmiles_tml_get_control_value(msg);
                            if (ctrl == 116) {
                                // XMIDI FOR: push loop stack entry. value=0 means infinite,
                                // value=N means play the loop body N times total.
                                if (self.xmidi_loop_depth < max_xmidi_loop_depth) {
                                    const loop_start = msg.*.next;
                                    const loop_time = if (loop_start) |lm| @as(f64, @floatFromInt(lm.*.time)) else self.time_ms;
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
                                        self.time_ms = top.start_time_ms;
                                        self.resyncBeatClock();
                                        xmidi_jumped = true;
                                    } else {
                                        // count == 1: last pass, pop loop stack
                                        self.xmidi_loop_depth -= 1;
                                    }
                                }
                            } else if (ctrl == 112) {
                                // XMIDI prefix event — notify game.
                                // AILPREFIXCB: S32 cb(HSEQUENCE seq, S32 log, S32 data)
                                const prefix_raw = self.prefix_callback.load(.acquire);
                                if (prefix_raw != 0) {
                                    const cb: *const fn (*Sequence, i32, i32) callconv(.winapi) i32 = @ptrFromInt(prefix_raw);
                                    _ = cb(self, @intCast(val), @intCast(msg.*.channel));
                                }
                            } else if (ctrl == 119) {
                                // XMIDI trigger marker — notify game.
                                // AILTRIGGERCB: void cb(HSEQUENCE seq, S32 log, S32 data)
                                const trigger_raw = self.trigger_callback.load(.acquire);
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
                                _ = tsf.tsf_channel_midi_control(soundfont, phys_ch, ctrl, val);
                                // AILEVENTCB(HMDIDRIVER hmi, HSEQUENCE seq, S32 status, S32 data_1, S32 data_2)
                                // status = 0xB0 | logical channel for a control-change event.
                                const event_raw = self.driver.event_callback.load(.acquire);
                                if (event_raw != 0) {
                                    const cb: *const fn (?*anyopaque, ?*anyopaque, i32, i32, i32) callconv(.winapi) i32 = @ptrFromInt(event_raw);
                                    _ = cb(@ptrCast(self.driver), @ptrCast(self), 0xB0 | @as(i32, @intCast(msg.*.channel)), @intCast(ctrl), @intCast(val));
                                }
                            }
                        },
                        tsf.TML_PITCH_BEND => {
                            _ = tsf.tsf_channel_set_pitchwheel(soundfont, phys_ch, openmiles_tml_get_pitch_bend(msg));
                        },
                        tsf.TML_SET_TEMPO => {
                            self.applyTempoEvent(msg);
                            // Only a tempo event (via applyTempoEvent) rewrites
                            // tempo_ratio between renders: advanceTempoFade runs
                            // after a render, never here, and no other switch arm
                            // touches tempo fields. Refresh the clamped product
                            // so this next chunk divides by it, instead of
                            // recomputing the invariant product per event.
                            msPerFrameEffective = msPerFrame * @max(self.tempo_ratio, 0.01);
                        },
                        else => {},
                    }
                    if (!xmidi_jumped) self.current_msg = msg.*.next;
                    continue;
                }
                // Account for tempo_ratio: when playing faster, fewer frames elapse per ms of MIDI time.
                // Clamp to a small positive value to avoid division by zero from pathological fades.
                const rawFramesUntilEvent = @max(0.0, @min(timeToNextEvent / msPerFrameEffective, @as(f64, @floatFromInt(frameCount))));
                const framesUntilEvent = @as(ma.ma_uint64, @intFromFloat(rawFramesUntilEvent));
                const framesToRender = @min(framesRemaining, @max(1, framesUntilEvent));
                // One conversion per chunk: framesToRender is converted from
                // u64 to f64 twice below (realMs, time_ms); hoisting it
                // verbatim removes one conversion from every chunk of every
                // buffer on the audio thread.
                const render_f: f64 = @floatFromInt(framesToRender);
                tsf.tsf_render_float(soundfont, buffer + (@as(usize, @intCast(framesProcessed)) * 2), @intCast(@as(usize, @intCast(framesToRender))), 0);
                const realMs = render_f * msPerFrame;
                self.advanceTempoFade(realMs);
                framesProcessed += framesToRender;
                self.time_ms += render_f * msPerFrameEffective;
                msPerFrameEffective = msPerFrame * @max(self.tempo_ratio, 0.01);
                self.fireBeatCallbacks();
            } else {
                const remaining_f: f64 = @floatFromInt(framesRemaining);
                tsf.tsf_render_float(soundfont, buffer + (@as(usize, @intCast(framesProcessed)) * 2), @intCast(@as(usize, @intCast(framesRemaining))), 0);
                const realMsPost = remaining_f * msPerFrame;
                // This chunk advances by the raw (unclamped) ratio after the
                // fade, not the clamped product above.
                self.advanceTempoFade(realMsPost);
                framesProcessed += framesRemaining;
                self.time_ms += remaining_f * msPerFrame * self.tempo_ratio;
                msPerFrameEffective = msPerFrame * @max(self.tempo_ratio, 0.01);
                self.fireBeatCallbacks();
                if (self.loops_remaining <= 0 or self.loops_remaining > 1) {
                    // Loop restart (infinite when <=0, decrement when >1)
                    if (self.loops_remaining > 1) self.loops_remaining -= 1;
                    self.rewindToStart();
                    msPerFrameEffective = msPerFrame * @max(self.tempo_ratio, 0.01);
                } else {
                    self.is_playing.store(false, .release);
                    self.is_done.store(true, .release);
                    const seq_raw = self.sequence_callback.load(.acquire);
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
        _ = pDataSource;
        _ = frameIndex;
        return ma.MA_NOT_IMPLEMENTED;
    }

    fn onGetDataFormat(pDataSource: ?*ma.ma_data_source, pFormat: [*c]ma.ma_format, pChannels: [*c]ma.ma_uint32, pSampleRate: [*c]ma.ma_uint32, pChannelMap: [*c]ma.ma_channel, channelMapCap: usize) callconv(.c) ma.ma_result {
        _ = pChannelMap;
        _ = channelMapCap;
        // Pointer arithmetic, not @fieldParentPtr: see onRead.
        const self: *Sequence = @ptrFromInt(@intFromPtr(pDataSource.?) - @offsetOf(Sequence, "data_source"));
        if (pFormat != null) pFormat.* = ma.ma_format_f32;
        if (pChannels != null) pChannels.* = 2;
        if (pSampleRate != null) pSampleRate.* = self.driver.sample_rate;
        return ma.MA_SUCCESS;
    }

    fn onGetCursor(pDataSource: ?*ma.ma_data_source, pCursor: ?*ma.ma_uint64) callconv(.c) ma.ma_result {
        _ = pDataSource;
        if (pCursor) |c| c.* = 0;
        return ma.MA_SUCCESS;
    }

    fn onGetLength(pDataSource: ?*ma.ma_data_source, pLength: ?*ma.ma_uint64) callconv(.c) ma.ma_result {
        _ = pDataSource;
        if (pLength) |l| l.* = 0;
        return ma.MA_SUCCESS;
    }

    fn onSetLooping(pDataSource: ?*ma.ma_data_source, isLooping: ma.ma_bool32) callconv(.c) ma.ma_result {
        _ = pDataSource;
        _ = isLooping;
        return ma.MA_SUCCESS;
    }

    /// Advance the beat clock to the current time, firing the beat callback for
    /// every beat crossed. The clock advances whether or not a callback is
    /// registered: AIL_sequence_position reports these same beat/measure
    /// counters, and returning early with no callback left them frozen at 1,1
    /// for the whole of a playing sequence.
    fn fireBeatCallbacks(self: *Sequence) void {
        if (self.ms_per_beat <= 0) return;
        const cb_ptr = self.beat_callback.load(.acquire);
        var budget: u32 = max_beat_callbacks_per_call;
        while (self.time_ms >= self.next_beat_ms and budget > 0) : (budget -= 1) {
            const beat = self.current_beat_in_measure.load(.acquire);
            const measure = self.current_measure.load(.acquire);
            if (cb_ptr != 0) {
                // AILBEATCB: void cb(HMDIDRIVER hmi, HSEQUENCE seq, S32 beat, S32 measure)
                const cb: *const fn (?*anyopaque, *Sequence, i32, i32) callconv(.winapi) void = @ptrFromInt(cb_ptr);
                cb(@ptrCast(self.driver), self, beat, measure);
            }
            self.next_beat_ms += self.ms_per_beat;
            self.current_beat_in_measure.store(beat + 1, .release);
            if (beat + 1 > self.beats_per_measure) {
                self.current_beat_in_measure.store(1, .release);
                self.current_measure.store(measure + 1, .release);
            }
        }
        // A buffer longer than the budget (a very fast tempo, or a tempo change
        // that shortened the beat) leaves next_beat_ms behind time_ms, so every
        // later call re-fires the same capped run and the reported beat stays
        // wrong forever. Resync the clock to the derived position instead.
        if (budget == 0 and self.time_ms >= self.next_beat_ms) {
            self.resyncBeatClock();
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

        // Parse into a local first: only swap (and free the old sequence) once
        // the new data has parsed. Failing mid-swap would leave current_msg
        // pointing at freed TML memory while a playing sequence kept rendering.
        // tml_load_memory takes a C `int`; a length past that cannot be narrowed
        // without the @intCast panicking, so reject it as the file paths do.
        if (smf_data.len > std.math.maxInt(c_int)) {
            log("loadMidi: sequence is {d} bytes, past what a C int length carries\n", .{smf_data.len});
            return error.MidiLoadFailed;
        }
        const loaded = tsf.tml_load_memory(smf_data.ptr, @intCast(smf_data.len));
        if (loaded == null) return error.MidiLoadFailed;
        // state_mutex across the swap and the fields rewritten from the new
        // list below. onRead holds it for the whole of each render block, and
        // clears is_playing only at the end of this function, so without it the
        // audio thread can still be walking the old chain when tml_free runs:
        // current_msg is followed through msg.*.next while it is freed. The
        // parse above stays outside the lock; it touches nothing shared.
        self.state_mutex.lockUncancelable(io);
        defer self.state_mutex.unlock(io);
        if (self.midi) |m| {
            tsf.tml_free(m);
        }
        self.midi = loaded;
        self.current_msg = self.midi;
        self.time_ms = 0;
        self.beats_per_measure = xmidi.parseSmfBeatsPerMeasure(smf_data);
        // Single pass: find initial tempo AND compute total duration.
        {
            self.initial_tempo = 120;
            self.initial_ms_per_beat = 500.0;
            self.total_ms = 0;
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
                self.total_ms = @max(self.total_ms, @as(f64, @floatFromInt(m.*.time)));
                scan = m.*.next;
            }
            self.ms_per_beat = self.initial_ms_per_beat;
            self.tempo = self.initial_tempo;
            self.recalcTempoRatio(self.initial_tempo);
        }
        // Loading a new sequence stops playback (MSS: init_sequence → stopped).
        // The status goes back to SEQ_DONE, not SEQ_STOPPED: was_stopped is only
        // set by AIL_stop_sequence, and SEQ_DONE also covers "not yet played".
        self.is_playing.store(false, .release);
        self.is_paused = false;
        self.is_done.store(false, .release);
        self.was_stopped.store(false, .release);
        // The new file starts at zero, so the position its predecessor left
        // behind goes with it: rewindToStart resets the beat clock, the XMIDI
        // loop stack and any tempo fade on every pass, and resetToBeginning
        // reseeds loops_remaining from loop_count. Without the same reset
        // here a reused handle reports the old file's beat/measure and
        // remaining loops until it is started again.
        self.loops_remaining = self.loop_count;
        // A user tempo set on the predecessor file (AIL_set_sequence_tempo) is
        // file state like the beat clock above, not a handle preference like
        // volume/loop_count: keeping it made recalcTempoRatio apply the old
        // file's ratio to this one and AIL_sequence_tempo report it. Clearing
        // it (0 = follow the file) alongside the fade it drove restores both.
        self.user_bpm = 0;
        self.tempo_ratio = 1.0;
        self.tempo_fade_active = false;
        self.tempo_fade_start_ratio = 1.0;
        self.tempo_fade_target_ratio = 1.0;
        self.tempo_fade_elapsed_ms = 0;
        self.tempo_fade_duration_ms = 0;
        self.xmidi_loop_depth = 0;
        self.resyncBeatClockAt(0);
    }

    /// Everything a pass back to the start of the sequence has to restore,
    /// shared by the first start and a loop restart. `loops_remaining` is left
    /// alone: the first pass seeds it from `loop_count`, a restart spends one.
    fn rewindToStart(self: *Sequence) void {
        self.allNotesOff();
        self.current_msg = self.midi;
        self.time_ms = 0;
        self.ms_per_beat = self.initial_ms_per_beat;
        // The next pass starts at the file's own tempo: a tempo change applied
        // during the pass finished must not leak into it, or ms_per_beat and
        // tempo disagree and the loop plays at the wrong speed.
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
            // Same contract as pause/resume below: a failed start must not be
            // recorded as playing, or status() reports SEQ_PLAYING for a
            // silent sequence and the game waits forever for its end callback.
            log("Sequence.start: ma_sound_start failed ({d}: {s}); the sequence stays stopped\n", .{ start_result, root.maResultDescription(start_result) });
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
        self.is_playing.store(false, .release);
        if (self.is_initialized) {
            _ = ma.ma_sound_stop(&self.sound);
            ma.ma_sound_uninit(&self.sound);
            self.is_initialized = false;
        }
    }

    pub fn stop(self: *Sequence) void {
        self.state_mutex.lockUncancelable(io);
        defer self.state_mutex.unlock(io);
        if (self.is_initialized) {
            // A failed stop leaves the voice playing: clearing is_playing and
            // rewinding would report SEQ_STOPPED over audible playback, the
            // same lie pause() refuses on this handle.
            const stop_result = ma.ma_sound_stop(&self.sound);
            if (stop_result != ma.MA_SUCCESS) {
                log("Sequence.stop: ma_sound_stop failed ({d}: {s}); the sequence keeps playing\n", .{ stop_result, root.maResultDescription(stop_result) });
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
                // Setting is_paused on a failed stop would report a
                // still-playing sequence as paused; only record it when the
                // stop landed.
                const stop_result = ma.ma_sound_stop(&self.sound);
                if (stop_result != ma.MA_SUCCESS) {
                    log("Sequence.pause: ma_sound_stop failed ({d}: {s}); the sequence keeps playing\n", .{ stop_result, root.maResultDescription(stop_result) });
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
                // Clearing is_paused on a failed start would report a stopped
                // sequence as playing; only clear it when the voice starts.
                const start_result = ma.ma_sound_start(&self.sound);
                if (start_result != ma.MA_SUCCESS) {
                    log("Sequence.resumePlayback: ma_sound_start failed ({d}: {s}); the sequence stays paused\n", .{ start_result, root.maResultDescription(start_result) });
                    return;
                }
            }
            self.is_paused = false;
        }
    }

    pub fn status(self: *Sequence) MidiStatus {
        if (self.is_playing.load(.acquire)) return .playing; // includes paused state
        if (self.is_done.load(.acquire)) return .done;
        // Loaded-but-never-played -> SEQ_DONE; only after AIL_stop_sequence is it
        // SEQ_STOPPED (SEQ_DONE covers "finished or not yet played"). A
        // sequence that never reached a sound is still reportable as stopped:
        // AIL_stop_sequence marks it whether or not start() got that far.
        return if (self.was_stopped.load(.acquire)) .stopped else .done;
    }

    pub fn setVolume(self: *Sequence, volume: i32, ms: i32) void {
        const new_vol = root.mssVolumeToGain(volume);
        self.volume = new_vol;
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
        return root.gainToMssVolume(self.volume);
    }

    // One MsPosition for every getMsPosition() surface: Sample defines it
    // (engine/digital.zig) and Sample3D already aliases that definition, so
    // Sequence aliases it too rather than restating an identical struct that
    // can drift from the sample one.
    pub const MsPosition = root.Sample.MsPosition;

    pub fn getMsPosition(self: *Sequence) MsPosition {
        return .{
            // Saturating: total_ms comes from TML u32 event times and can
            // exceed maxInt(i32); time_ms accumulates unbounded in playback.
            .current = root.satI32(self.time_ms),
            .total = root.satI32(self.total_ms),
        };
    }

    pub fn setMsPosition(self: *Sequence, ms: i32) void {
        self.state_mutex.lockUncancelable(io);
        defer self.state_mutex.unlock(io);
        self.allNotesOff();
        const target_ms = @as(f64, @floatFromInt(ms));
        self.time_ms = target_ms;
        // Replay all non-note events before the target position to restore instrument/channel state
        // (program changes, control changes, pitch bends, tempo changes).  This ensures channels have
        // the correct patches, volumes, pans etc. after seeking — as if the MIDI had played through.
        self.current_msg = self.midi;
        const soundfont = self.driver.claimSoundfont();
        defer if (soundfont != null) self.driver.releaseSoundfontClaim();
        while (self.current_msg) |msg| {
            if (@as(f64, @floatFromInt(msg.*.time)) >= target_ms) break;
            // Update tempo so beat/measure recalculation below uses the tempo
            // that was active at the seek point, not the file's initial tempo.
            // The seek consumes every event it passes, so this cannot sit
            // behind the soundfont claim: a driver with no bank loaded still
            // needs the tempo clock the seek point implies.
            if (msg.*.type == tsf.TML_SET_TEMPO) self.applyTempoEvent(msg);
            if (soundfont) |sf| {
                // Apply channel mapping so seek-replay state targets the same
                // physical channel that onRead will use for live events.
                const phys_ch = self.mapChannel(msg.*.channel);
                switch (msg.*.type) {
                    tsf.TML_PROGRAM_CHANGE => {
                        _ = tsf.tsf_channel_set_presetnumber(sf, phys_ch, openmiles_tml_get_program(msg), if (phys_ch == 9) 1 else 0);
                    },
                    tsf.TML_CONTROL_CHANGE => {
                        const ctrl = openmiles_tml_get_control(msg);
                        const val = openmiles_tml_get_control_value(msg);
                        // Skip XMIDI reserved controls (112=prefix, 116=FOR, 117=NEXT, 119=trigger)
                        if (ctrl != 112 and ctrl != 116 and ctrl != 117 and ctrl != 119) {
                            _ = tsf.tsf_channel_midi_control(sf, phys_ch, ctrl, val);
                        }
                    },
                    tsf.TML_PITCH_BEND => {
                        _ = tsf.tsf_channel_set_pitchwheel(sf, phys_ch, openmiles_tml_get_pitch_bend(msg));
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
                openmiles_tml_get_control(m) == 116 and
                @as(u32, openmiles_tml_get_control_value(m)) == marker_number)
            {
                self.allNotesOff();
                const target_ms = @as(f64, @floatFromInt(m.*.time));
                self.time_ms = target_ms;
                self.current_msg = m.*.next;
                self.recalcBeatPosition(target_ms);
                return;
            }
            msg = m.*.next;
        }
    }

    pub fn load(self: *Sequence, data: *anyopaque, size: i32) !void {
        // Guard the narrowing like Sample.load does: a negative size panics on
        // the i32 -> usize cast in safe modes and becomes a ~4 GB slice in
        // ReleaseFast. The shared whole-file bound applies for the same reason
        // Sample.load carries it: a caller-supplied length is a claim about a
        // buffer this module cannot measure, so anything past the bound every
        // file load carries is a lying length that would slice (and hand the
        // MIDI parser) far past the allocation.
        if (size <= 0) return error.InvalidParam;
        if (@as(u64, @intCast(size)) > root.max_file_load_bytes) return error.InvalidParam;
        try self.loadMidi(@as([*]const u8, @ptrCast(data))[0..@intCast(size)], 0);
    }

    pub fn ensureSoundInitialized(self: *Sequence) !void {
        if (self.is_initialized) return;
        // Auto-create a digital driver if none exists (game may only have opened
        // a MIDI driver). Go through openDigitalDriver: init() alone leaves the
        // new driver out of the current-driver handle, so this branch would run
        // again for every sequence and each one would build another miniaudio
        // engine that nothing can close. A null return already logged the reason;
        // the branch below reports it to the caller as error.NoDigitalDriver.
        _ = root.openDigitalDriver(44100, 16, 2);
        if (root.lastDigitalDriver()) |driver| {
            const result = ma.ma_sound_init_from_data_source(&driver.engine, @ptrCast(&self.data_source), ma.MA_SOUND_FLAG_NO_SPATIALIZATION, null, &self.sound);
            if (result != ma.MA_SUCCESS) return error.SoundInitFailed;
            self.is_initialized = true;
            ma.ma_sound_set_volume(&self.sound, self.volume);
        } else {
            return error.NoDigitalDriver;
        }
    }
};

test "bpmFromUsPerBeat never truncates a slow tempo to zero" {
    try testing.expectEqual(@as(i32, 120), bpmFromUsPerBeat(500_000)); // 500 ms/beat
    try testing.expectEqual(@as(i32, 1), bpmFromUsPerBeat(60_000_000)); // exactly 60 s/beat
    // Past 60 s/beat the quotient falls under 1: 0 BPM is a value AIL_tempo
    // reports and no tempo-ratio consumer can divide by.
    try testing.expectEqual(@as(i32, 1), bpmFromUsPerBeat(60_000_001));
    try testing.expectEqual(@as(i32, 1), bpmFromUsPerBeat(std.math.maxInt(u32)));
    // Zero us/beat divides by zero: the quotient is +Inf, which saturated to
    // maxInt(i32) BPM. A non-positive value reads as the slowest tempo.
    try testing.expectEqual(@as(i32, 1), bpmFromUsPerBeat(0));
    try testing.expectEqual(@as(i32, 1), bpmFromUsPerBeat(-500_000));
}

test "bpmFromUsPerBeat rounds to nearest instead of understating by one" {
    // 121 BPM written as whole microseconds: 60e6/121 = 495867.77 -> 495868.
    // The true quotient is 120.99999..., which truncation reported as 120.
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
    seq.time_ms = 2600.0;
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
    seq.time_ms = 1000.0;
    seq.fireBeatCallbacks();
    // Resynced to the derived position rather than left 984 ms behind the clock,
    // which would make every later call re-run the capped loop and report the
    // same stale beat.
    try testing.expectEqual(@as(i32, 1), seq.current_beat_in_measure.load(.acquire));
    try testing.expectEqual(@as(i32, 251), seq.current_measure.load(.acquire));
    try testing.expectEqual(@as(f64, 1001.0), seq.next_beat_ms);
}

test "a mid-sequence tempo change re-anchors the beat grid" {
    const driver = try MidiDriver.init(testing.allocator);
    defer driver.deinit();
    const seq = try Sequence.init(driver);
    defer seq.deinit();

    // 60 BPM, four beats into the song, with the next beat still a full beat
    // away on the old 1000 ms grid.
    seq.ms_per_beat = 1000.0;
    seq.initial_ms_per_beat = 1000.0;
    seq.tempo = 60;
    seq.beats_per_measure = 4;
    seq.next_beat_ms = 5000.0;
    seq.time_ms = 4000.0;
    seq.resyncBeatClock();
    try testing.expectEqual(@as(f64, 5000.0), seq.next_beat_ms);
    try testing.expectEqual(@as(i32, 1), seq.current_beat_in_measure.load(.acquire));
    try testing.expectEqual(@as(i32, 2), seq.current_measure.load(.acquire));

    // The file doubles the tempo at this point. Beats 4.5 and 4.9 of the old
    // grid have to fall where the new grid puts them, not where the pending
    // old-grid deadline sat.
    seq.time_ms = 4100.0;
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

    // AIL_set_sequence_ms_position hands a negative ms straight through, so
    // -5000 ms at 500 ms/beat is beat -10, ten beats before the first one.
    seq.ms_per_beat = 500.0;
    seq.beats_per_measure = 4;
    seq.resyncBeatClockAt(-5000.0);
    // Measure -2 spans beats -10..-7, so -10 is its third beat. Truncating
    // division put it at beat 3 of measure -1, a bar the beat does not belong
    // to.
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

test "a swap whose bank is still rendering returns instead of waiting forever" {
    // The state a swap can deadlock in: a render holds a claim and is parked
    // inside a game callback that is itself waiting on this thread. The swap
    // has to publish the replacement, come back within its budget, and leave
    // the bank it could not close for a later swap.
    //
    // The wall-clock bound below is a shipped-mode figure: only
    // ReleaseFast is the shipped mode, so asserting elapsed time in Debug
    // or ReleaseSafe judges that build's wait loop, not the swap that
    // ships. Skip there before allocating (a pass would read as the bound
    // having been checked, and a mid-test skip would leak the driver);
    // the shipped run still asserts it.
    if (@import("builtin").mode != .fast) return error.SkipZigTest;
    const driver = try MidiDriver.init(testing.allocator);
    var bank: u8 = 0;
    @atomicStore(?*tsf.tsf, &driver.soundfont, @ptrCast(&bank), .release);

    const claimed = driver.claimSoundfont();
    try testing.expectEqual(@as(?*tsf.tsf, @ptrCast(&bank)), claimed);

    const started = platformNowNs();
    driver.swapSoundfont(null, true);
    const elapsed_ns = platformNowNs() - started;

    // Published even though the wait could not complete.
    try testing.expectEqual(@as(?*tsf.tsf, null), driver.currentSoundfont());
    try testing.expect(elapsed_ns < 4 * @as(i64, @intCast(MidiDriver.swap_wait_budget_ms)) * std.time.ns_per_ms);
    try testing.expectEqual(@as(usize, 1), driver.pending_closes.items.len);

    // The claim is the stuck render's, and this test is not it: drop the list
    // rather than let deinit close a pointer that is not a bank.
    driver.pending_closes.clearRetainingCapacity();
    driver.releaseSoundfontClaim();
    driver.deinit();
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
