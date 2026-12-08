//! Input-device C ABI: open/close and state for the capture device in engine/input.zig.

const openmiles = @import("openmiles");
const log = openmiles.log;

pub fn AIL_open_input(device: *anyopaque) callconv(.winapi) ?*openmiles.Input {
    _ = device;
    openmiles.clearLastError();
    const input = openmiles.Input.init(openmiles.global_allocator) catch |err| {
        log("AIL_open_input failed: {any}\n", .{err});
        openmiles.setLastError("Failed to open input device");
        return null;
    };
    log("AIL_open_input: input={*}\n", .{input});
    return input;
}
pub fn AIL_close_input(input_ptr: ?*openmiles.Input) callconv(.winapi) void {
    const input = input_ptr orelse return;
    log("AIL_close_input: input={*}\n", .{input});
    input.deinit();
}
// 5.0g..5.0r ABI: AIL_input_open(AIL_INPUT_INFO*, ?, ?)@12, renamed to the 1-arg
// AIL_open_input@4 in v6. The 5.0h disassembly shows three @12 slots (the info
// struct plus two further values); we open the capture device the same way and
// ignore the extra two. AIL_input_close@4 is the 5.0 spelling of AIL_close_input.
pub fn AIL_input_open(info: ?*anyopaque, a1: usize, a2: usize) callconv(.winapi) ?*openmiles.Input {
    _ = info;
    _ = a1;
    _ = a2;
    openmiles.clearLastError();
    const input = openmiles.Input.init(openmiles.global_allocator) catch |err| {
        log("AIL_input_open failed: {any}\n", .{err});
        openmiles.setLastError("Failed to open input device");
        return null;
    };
    return input;
}
pub fn AIL_set_input_state(input_ptr: ?*openmiles.Input, state: i32) callconv(.winapi) i32 {
    const input = input_ptr orelse return 0;
    log("AIL_set_input_state: input={*}, state={d}\n", .{ input, state });
    // SDK (capture.cpp): a no-op (already in the requested state) returns the
    // current input_enabled flag; a successful enable OR disable returns 1.
    const want: i32 = if (state != 0) 1 else 0;
    const cur = @atomicLoad(i32, &input.state, .acquire);
    if (cur == want) return cur;
    if (want != 0) input.start() else input.stop();
    // A device that fails to start leaves state 0; report the state reached,
    // not the intent, so the caller does not read "enabled" from a dead capture.
    // A stop is confirmed by the transition, since the state it reaches is the
    // 0 the caller just asked for: reporting it would answer a successful
    // disable with a failure.
    return if (want == 0) 1 else @atomicLoad(i32, &input.state, .acquire);
}
pub fn AIL_input_info(input_ptr: ?*openmiles.Input) callconv(.winapi) u32 {
    const input = input_ptr orelse return 0;
    return input.getInfo();
}
