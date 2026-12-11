//! Random bytes for invented names: secure entropy, or the seeded PRNG a
//! simulation installs so a replayed run invents the same names.
//!
//! Leaf module: imports only std, so fs_compat.zig reaches the draw without
//! importing root.zig (which imports fs_compat back). root.zig re-exports
//! `startSimulation`, `endSimulation`, `isSimulated`, and `randomNameBytes`
//! over this state, keeping their spellings for api/ and the tests; the
//! virtual-clock installs those calls also make stay in root.zig beside
//! `useVirtualClock`. Same pattern as clock.zig.

const std = @import("std");

const io: std.Io = std.Io.Threaded.global_single_threaded.io();

/// The simulation PRNG sequence, or null while production draws secure
/// entropy. The library's only run-to-run randomness reaching observable
/// output is a name (the ASI provider image, a whole-file overwrite's temp
/// neighbour): OS entropy there would block byte-for-byte replay, so a
/// simulated run needs this seed as well as the virtual clock. Unseeded, the
/// draw is secure entropy (name unguessable); seeded, a PRNG sequence, so
/// only a simulation gets a predictable name.
var sim_prng: ?std.Random.DefaultPrng = null;
var sim_prng_mutex: std.Io.Mutex = .init;

/// Install `seed` as the source for every invented name. The seed and the
/// step sequence together determine the run.
pub fn installSeed(seed: u64) void {
    sim_prng_mutex.lockUncancelable(io);
    sim_prng = std.Random.DefaultPrng.init(seed);
    sim_prng_mutex.unlock(io);
}

/// Back to secure entropy.
pub fn clearSeed() void {
    sim_prng_mutex.lockUncancelable(io);
    sim_prng = null;
    sim_prng_mutex.unlock(io);
}

/// True while a simulation seed is installed.
pub fn isSeeded() bool {
    sim_prng_mutex.lockUncancelable(io);
    defer sim_prng_mutex.unlock(io);
    return sim_prng != null;
}

/// Fill `buf` with bytes for a name that must not be predictable: secure
/// entropy in production, the seeded PRNG under a simulation, an error (not
/// a guessable stand-in) when entropy is unavailable.
pub fn fillRandomNameBytes(buf: []u8) !void {
    sim_prng_mutex.lockUncancelable(io);
    if (sim_prng) |*prng| {
        prng.random().bytes(buf);
        sim_prng_mutex.unlock(io);
        return;
    }
    sim_prng_mutex.unlock(io);
    try io.randomSecure(buf);
}
