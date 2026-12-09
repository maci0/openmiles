//! Test build root. Pulls in the unit/fuzz test files, so their tests run, and
//! every C-ABI api module, so the exported AIL_* / RIB_* wrappers compile and
//! are reachable for fuzzing.
//!
//! All import the shared "openmiles" module (src/root.zig), so exchanged types
//! are identical; importing root.zig by path would create a second,
//! incompatible module instance.

comptime {
    _ = @import("main_test.zig");
    _ = @import("fuzz_test.zig");
    _ = @import("fuzz_native_test.zig");
    _ = @import("api_coverage_test.zig");
    _ = @import("header_test.zig");
    _ = @import("fuzz_all_test.zig");
    _ = @import("rib_test.zig");

    // C-ABI surface: the module list src/main.zig exports (api_modules.zig),
    // so every export is in the test binary and exercised.
    for (@import("api_modules.zig").api_modules) |m| {
        _ = m;
    }
}
