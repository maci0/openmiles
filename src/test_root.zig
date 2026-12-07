//! Test build root.
//!
//! Pulls in the unit/fuzz test files plus every C-ABI api module so that:
//!   * the engine tests in main_test.zig / fuzz_test.zig run, and
//!   * the exported AIL_* / RIB_* wrappers compile and are reachable for fuzzing.
//!
//! All of these import the shared "openmiles" module (src/root.zig), so the
//! types they exchange are identical — unlike importing root.zig by path, which
//! would create a second, incompatible module instance.

comptime {
    _ = @import("main_test.zig");
    _ = @import("fuzz_test.zig");
    _ = @import("fuzz_native_test.zig");
    _ = @import("api_coverage_test.zig");
    _ = @import("header_test.zig");
    _ = @import("fuzz_all_test.zig");
    _ = @import("tests/rib_test.zig");

    // C-ABI surface — the same module list src/main.zig exports
    // (api_modules.zig), so every export is part of the test binary and
    // its logic is exercised.
    for (@import("api_modules.zig").api_modules) |m| {
        _ = m;
    }
}
