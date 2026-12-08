//! Timer C ABI: periodic callbacks over engine/timer.zig.

const openmiles = @import("openmiles");
const log = openmiles.log;

pub fn AIL_register_timer(callback: *const fn (u32) callconv(.winapi) void) callconv(.winapi) ?*anyopaque {
    log("AIL_register_timer(callback={*})\n", .{callback});
    openmiles.clearLastError();
    const timer = openmiles.Timer.init(openmiles.global_allocator, callback) catch |err| {
        log("AIL_register_timer(callback={*}): Timer.init failed ({any})\n", .{ callback, err });
        openmiles.setLastError("Failed to register timer");
        return null;
    };
    return @ptrCast(timer);
}
pub fn AIL_set_timer_frequency(timer_opt: ?*openmiles.Timer, hertz: u32) callconv(.winapi) void {
    const timer = timer_opt orelse return;
    log("AIL_set_timer_frequency(timer={*}, hertz={d})\n", .{ timer, hertz });
    // Round to nearest microsecond, not truncate: 60 Hz is 16666.67 us, and
    // truncation drifts every period by up to 1 us (60 Hz -> 60.00024 Hz,
    // 1193180 Hz divisor 1 -> 0 us clamped to 1 us, +19% fast). Adding half
    // the divisor before dividing keeps the error under 0.5 us; a period
    // that still rounds to 0 clamps in setPeriodUs as before.
    if (hertz > 0) timer.setPeriodUs((1_000_000 + @as(u64, hertz) / 2) / @as(u64, hertz));
}
pub fn AIL_set_timer_period(timer_opt: ?*openmiles.Timer, us: u32) callconv(.winapi) void {
    const timer = timer_opt orelse return;
    log("AIL_set_timer_period(timer={*}, us={d})\n", .{ timer, us });
    timer.setPeriodUs(@as(u64, us));
}
pub fn AIL_set_timer_user_data(timer_opt: ?*openmiles.Timer, data: u32) callconv(.winapi) void {
    const timer = timer_opt orelse return;
    log("AIL_set_timer_user_data(timer={*}, data={d})\n", .{ timer, data });
    timer.setUserData(data);
}
pub fn AIL_start_timer(timer_opt: ?*openmiles.Timer) callconv(.winapi) void {
    const timer = timer_opt orelse return;
    log("AIL_start_timer(timer={*})\n", .{timer});
    timer.start();
}
pub fn AIL_stop_timer(timer_opt: ?*openmiles.Timer) callconv(.winapi) void {
    const timer = timer_opt orelse return;
    log("AIL_stop_timer(timer={*})\n", .{timer});
    timer.stop();
}
pub fn AIL_release_timer_handle(timer_opt: ?*openmiles.Timer) callconv(.winapi) void {
    const timer = timer_opt orelse return;
    log("AIL_release_timer_handle(timer={*})\n", .{timer});
    timer.deinit();
}
pub fn AIL_start_all_timers() callconv(.winapi) void {
    log("AIL_start_all_timers()\n", .{});
    openmiles.startAllTimers();
}
pub fn AIL_stop_all_timers() callconv(.winapi) void {
    log("AIL_stop_all_timers()\n", .{});
    openmiles.stopAllTimers();
}
pub fn AIL_get_timer_highest_delay() callconv(.winapi) u32 {
    return 10;
}
pub fn AIL_set_timer_divisor(timer_opt: ?*openmiles.Timer, divisor: u32) callconv(.winapi) void {
    const timer = timer_opt orelse return;
    log("AIL_set_timer_divisor(timer={*}, divisor={d})\n", .{ timer, divisor });
    // Legacy 8254 PIT rate: the timer fires every `divisor` ticks of the
    // ~1193180 Hz PC interval-timer clock, i.e. period = divisor / 1193180 s.
    // A divisor of 0 means the full 16-bit reload value (65536), per the PIT.
    const div: u64 = if (divisor == 0) 65536 else divisor;
    // Round to nearest microsecond (half the PIT rate), not truncate:
    // divisor 1 is 0.838 us and truncated to the 1 us floor; divisor 600 is
    // 502.9 us and truncated to 502. The +half term keeps the error under
    // 0.5 us; the product fits u64 for every u32 divisor.
    timer.setPeriodUs((div * 1_000_000 + 1_193_180 / 2) / 1_193_180);
}
pub fn AIL_set_timer_user(timer_opt: ?*openmiles.Timer, user: u32) callconv(.winapi) u32 {
    // SDK (mssdig.cpp): store the new user value, return the previous one. A bad
    // handle returns 0 (the SDK's `timer == -1` guard).
    const t = timer_opt orelse return 0;
    const old = t.getUserData();
    t.setUserData(user);
    return old;
}
pub fn AIL_release_all_timers() callconv(.winapi) void {
    openmiles.releaseAllTimers();
}
