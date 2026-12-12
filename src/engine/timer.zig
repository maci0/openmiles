//! Periodic timer callbacks on a background thread (inline under a virtual clock).

const std = @import("std");
// Hub import kept for the timer registry and allocator; clock, list and
// handle-registry leaves are taken directly so this file does not reach
// them via the hub. io is the single-threaded global, as in input.zig.
const root = @import("../root.zig");
const io: std.Io = std.Io.Threaded.global_single_threaded.io();
const handle_registry = @import("../utils/handle_registry.zig");
const log = @import("../utils/logger.zig").log;
const clock_mod = @import("../utils/clock.zig");
const removeFirst = @import("../utils/list.zig").removeFirst;

/// High-resolution periodic timer callbacks on a dedicated background thread.
/// Under a virtual clock no thread is spawned; tick() fires the callback from
/// the caller's thread.
pub const Timer = struct {
    callback: *const fn (u32) callconv(.winapi) void,
    user_data: u32 = 0,
    period_us: u32 = 10000,
    is_running: bool = false,
    thread: ?std.Thread = null,
    // run() records the OS thread ID (0 until known). stop() detects a
    // callback stopping itself to avoid self-join deadlock. deinit() or a
    // later external stop reaps the handle.
    thread_id: std.atomic.Value(std.Thread.Id) = .init(0),
    // Set permanently when the timer callback calls deinit on its own
    // thread. The run loop still writes this struct, so it destroys the
    // struct on exit. A retiring timer cannot restart.
    retiring: std.atomic.Value(bool) = .init(false),
    // Serialize start/stop/deinit so concurrent AIL_start_timer/AIL_stop_timer
    // calls cannot both pass is_running (duplicate callbacks, leaked handle)
    // or race the self.thread read against join. The run loop never takes it.
    // When nested, acquire it after global_timers_mutex.
    state_mutex: std.Io.Mutex = .init,
    allocator: std.mem.Allocator,

    /// Minimum run-loop period. Hertz and PIT divisor conversions can
    /// truncate to 0, which would fire callbacks continuously and pin a core.
    pub const min_period_us: u32 = 1;

    pub fn getPeriodUs(self: *Timer) u32 {
        return @atomicLoad(u32, &self.period_us, .acquire);
    }

    pub fn setPeriodUs(self: *Timer, us: u64) void {
        const clamped: u64 = @max(@min(us, std.math.maxInt(u32)), min_period_us);
        @atomicStore(u32, &self.period_us, @intCast(clamped), .release);
    }

    pub fn init(allocator: std.mem.Allocator, callback: *const fn (u32) callconv(.winapi) void) !*Timer {
        const self = try allocator.create(Timer);
        errdefer allocator.destroy(self);
        self.* = .{
            .callback = callback,
            .allocator = allocator,
        };
        root.global_timers_mutex.lockUncancelable(io);
        defer root.global_timers_mutex.unlock(io);
        if (root.global_timers.items.len >= root.max_registered_timers) {
            log("Timer.init: {d} timers are already registered (the ceiling); no timer was created\n", .{root.global_timers.items.len});
            return error.TooManyTimers;
        }
        try root.global_timers.append(root.global_allocator, self);
        handle_registry.trackLiveHandle(.timer, @intFromPtr(self));
        return self;
    }

    pub fn deinit(self: *Timer) void {
        // Claim by address first, touching no field: a repeat release names
        // freed memory, and dereferencing it to lock `state_mutex` would
        // touch that memory again. See `claimHandleRelease` in root.zig.
        if (!handle_registry.claimHandleRelease(.timer, @intFromPtr(self))) {
            log("Timer.deinit: this handle has already been released; the release is ignored\n", .{});
            return;
        }
        // Hold state_mutex across the whole teardown. Releasing it between
        // stop and join (as stop() does) would let a concurrent
        // AIL_start_timer spawn a run loop onto a struct about to be destroyed
        // and hand the join a loop with is_running true again. run() never
        // takes state_mutex, so holding it across the join is safe.
        self.state_mutex.lockUncancelable(io);
        @atomicStore(bool, &self.is_running, false, .release);
        if (self.thread_id.load(.acquire) == std.Thread.getCurrentId()) {
            // Deinit inside the callback: the run loop's own thread cannot be
            // joined and touches this struct on the way out, so it destroys.
            self.retiring.store(true, .release);
            self.state_mutex.unlock(io);
            self.unlinkFromGlobalList(false);
            return;
        }
        if (self.thread) |t| {
            t.join();
            self.thread = null;
        }
        self.state_mutex.unlock(io);
        self.unlinkFromGlobalList(true);
    }

    /// Drop this timer from the global registry, and free it when `free_self`.
    /// The free happens under the lock after the join, so a startAllTimers/
    /// stopAllTimers snapshot under that lock never holds a freed pointer.
    /// (Exception: releaseAllTimers detaches the list, then deinits each timer
    /// unlocked, since the join would deadlock against a run loop registering
    /// a timer; shutdown is single-threaded by contract, so no snapshot is in
    /// flight.) A retiring timer is not freed here: its run loop still reads
    /// it and destroys it on the way out. Taken after state_mutex is released
    /// so the callers' global->state nesting order never inverts.
    fn unlinkFromGlobalList(self: *Timer, free_self: bool) void {
        root.global_timers_mutex.lockUncancelable(io);
        defer root.global_timers_mutex.unlock(io);
        removeFirst(&root.global_timers, self);
        if (free_self) self.allocator.destroy(self);
    }
    pub fn start(self: *Timer) void {
        // Starting inside the run loop's own callback is a plain resume: the
        // loop continues once the callback returns, and joining would join the
        // current thread. Checking before taking state_mutex keeps the
        // callback from blocking on an external start/stop joining this thread.
        if (self.thread_id.load(.acquire) == std.Thread.getCurrentId()) {
            if (self.retiring.load(.acquire)) return;
            @atomicStore(bool, &self.is_running, true, .release);
            return;
        }
        self.state_mutex.lockUncancelable(io);
        defer self.state_mutex.unlock(io);
        if (self.retiring.load(.acquire)) return;
        if (@atomicLoad(bool, &self.is_running, .acquire)) return;
        if (self.thread) |stale| {
            // A self-stop leaves its run loop alive until the callback returns,
            // is_running cleared, handle still owned here. Retire that loop
            // first, or two loops fire the callback and the old handle leaks.
            @atomicStore(bool, &self.is_running, false, .release);
            stale.join();
            self.thread = null;
            self.thread_id.store(0, .release);
        }
        @atomicStore(bool, &self.is_running, true, .release);
        self.thread_id.store(0, .release);
        // No thread under a virtual clock: nothing advances time, so the run
        // loop would spin. The timer still counts as running; tick() drives it
        // one period at a time.
        if (clock_mod.clock.isVirtual()) return;
        self.thread = std.Thread.spawn(.{}, run, .{self}) catch |err| {
            @atomicStore(bool, &self.is_running, false, .release);
            // A dead timer thread means callbacks never fire; games polling
            // via timer callbacks would hang, so this must not fail silently.
            log("Timer.start: thread spawn failed ({any}); timer callbacks will not run\n", .{err});
            return;
        };
    }

    pub fn stop(self: *Timer) void {
        // Self-stop inside the callback: state_mutex could deadlock against an
        // external stop joining this thread, and self-join is fatal. Clear the
        // flag; the loop exits after the callback and deinit() reaps the handle.
        if (self.thread_id.load(.acquire) == std.Thread.getCurrentId()) {
            @atomicStore(bool, &self.is_running, false, .release);
            return;
        }
        self.state_mutex.lockUncancelable(io);
        defer self.state_mutex.unlock(io);
        if (!@atomicLoad(bool, &self.is_running, .acquire)) return;
        @atomicStore(bool, &self.is_running, false, .release);
        if (self.thread) |t| {
            t.join();
            self.thread = null;
        }
    }

    /// Fire the callback once and advance virtual time one period. Under a
    /// virtual clock a test or simulation calls this per period to elapse, so
    /// callbacks depend on the step sequence alone. No-op unless a virtual
    /// clock is installed and the timer is running.
    pub fn tick(self: *Timer) void {
        if (!clock_mod.clock.isVirtual()) return;
        if (!@atomicLoad(bool, &self.is_running, .acquire)) return;
        // Mark this as the run loop's thread so a callback releasing the handle
        // takes deinit's self-deinit branch (unlink, no destroy) instead of
        // freeing the struct the loop reads on the way out.
        self.thread_id.store(std.Thread.getCurrentId(), .release);
        defer {
            self.thread_id.store(0, .release);
            if (self.retiring.load(.acquire)) self.allocator.destroy(self);
        }
        self.callback(self.getUserData());
        clock_mod.clock.advance(@as(i64, self.getPeriodUs()) * std.time.ns_per_us);
    }

    pub fn getUserData(self: *Timer) u32 {
        return @atomicLoad(u32, &self.user_data, .acquire);
    }
    pub fn setUserData(self: *Timer, data: u32) void {
        @atomicStore(u32, &self.user_data, data, .release);
    }

    // Longest single sleep slice. Periods reach ~71 minutes (maxInt(u32) us),
    // and stop() would block on join for all of it; waking this often to
    // re-check is_running keeps stop() responsive.
    const max_slice_ns: i128 = 50 * std.time.ns_per_ms;

    fn run(self: *Timer) void {
        self.thread_id.store(std.Thread.getCurrentId(), .release);
        // The id names a *live* run loop, so it is cleared on exit. The OS
        // recycles thread ids: a stale id could match an unrelated thread in
        // start() (self-resume branch, timer "running" with no loop) or make
        // an external stop() mistake itself for the callback thread.
        defer {
            self.thread_id.store(0, .release);
            // A deinit on this thread left the destroy to the loop, which was
            // still unwinding through this struct.
            if (self.retiring.load(.acquire)) self.allocator.destroy(self);
        }
        var next_ns: i128 = clock_mod.nowNs();
        while (@atomicLoad(bool, &self.is_running, .acquire)) {
            self.callback(self.getUserData());
            const period_ns: i128 = @as(i128, self.getPeriodUs()) * std.time.ns_per_us;
            next_ns += period_ns;
            // A callback overrunning its period leaves next_ns in the past, and
            // later iterations would fire back-to-back. Resync to now so a late
            // callback delays one tick instead of spinning.
            const after_cb: i128 = clock_mod.nowNs();
            if (next_ns < after_cb) next_ns = after_cb;
            // Sleep toward next_ns in bounded slices; bail once stop() clears
            // is_running.
            while (@atomicLoad(bool, &self.is_running, .acquire)) {
                // A virtual clock installed under a running thread has no wall
                // time to wait on; exit rather than spin on a stepped deadline.
                if (clock_mod.clock.isVirtual()) return;
                const now: i128 = clock_mod.nowNs();
                const remaining = next_ns - now;
                if (remaining <= 0) break;
                const slice = @min(remaining, max_slice_ns);
                clock_mod.sleep(std.Io.Duration.fromNanoseconds(@intCast(slice)));
            }
        }
    }
};
