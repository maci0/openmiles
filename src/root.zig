//! The `openmiles` module root: everything but the exported C ABI hangs off
//! this file.
//!
//! Layering, outermost first:
//!
//!   main.zig      the DLL root, owns DllMain and the PE export table only
//!   api/*.zig     the AIL_*/Miles*/RIB_* C ABI, one module per SDK area
//!   engine/*.zig  drivers, mixers, codecs, loaders
//!   rib/          the RIB plugin/provider registry
//!   utils/*.zig   leaves: logging, wide strings, fs, dynlib, pure helpers
//!
//! Dependencies point inward. `api/` reaches the engine only through the
//! symbols re-exported here, never by importing an `engine/` file. `utils/` is
//! a leaf importing only std and its siblings, so an engine file needing
//! just a shared limit, static table, clock or result description
//! (limits.zig, speaker.zig, clock.zig, ma_result.zig) imports it from
//! utils/ by relative path instead of pulling in this hub (and its mutable
//! global allocator). A file importing this hub only for a utils leaf is
//! misplaced: take the leaf by path and keep the edge one-way.
//!
//! This file is the public surface and holds the process-wide state every
//! layer shares: the allocator, the two error buffers, the custom file-I/O
//! callbacks, and the provider, timer, driver, and sequence registries.
//! Engine modules reach them via `@import("../root.zig")`, so root and engine
//! reference each other at file level. Keeping the registries here rather
//! than in `engine/` lets a driver module publish to the timer and sequence
//! registries without importing those modules back.
//!
//! Sections, each under a `// ---` banner: re-exports, constants, shared
//! state.
const std = @import("std");
const builtin = @import("builtin");
const logger = @import("utils/logger.zig");

pub const log = logger.log;
/// Scrubbed copy for one stderr report: a direct `std.debug.print` of an
/// untrusted path or value forges lines and drives terminal escapes exactly
/// as a log record would, so stderr reports scrub like records do.
pub const scrubForStderr = logger.scrubErrorCopy;
/// Handle registry, defined in utils/handle_registry.zig so pure engine
/// files (input.zig, redbook.zig) can name it without importing this hub;
/// re-exported here so `openmiles.HandleKind` / `.trackLiveHandle` /
/// `.claimHandleRelease` keep their spellings for the other callers.
const handle_registry = @import("utils/handle_registry.zig");
pub const HandleKind = handle_registry.HandleKind;

/// Wrappers over utils/handle_registry.zig passing the current
/// `global_allocator` (tests swap it per test), so existing
/// `openmiles.trackLiveHandle` / `.claimHandleRelease` callers keep their
/// spelling. Leaf files that cannot import this hub call the registry
/// directly with their own handle allocator.
pub fn trackLiveHandle(kind: HandleKind, addr: usize) void {
    handle_registry.trackLiveHandle(global_allocator, kind, addr);
}

pub fn claimHandleRelease(kind: HandleKind, addr: usize) bool {
    return handle_registry.claimHandleRelease(global_allocator, kind, addr);
}
pub const fs_compat = @import("utils/fs_compat.zig");
pub const wide = @import("utils/wide.zig");
pub const removeFirst = @import("utils/list.zig").removeFirst;
pub const removeAt = @import("utils/list.zig").removeAt;
pub const claimSlot = @import("utils/ceilings.zig").claimSlot;
pub const releaseSlot = @import("utils/ceilings.zig").releaseSlot;
pub const satI32 = @import("utils/saturate.zig").satI32;
pub const satU32 = @import("utils/saturate.zig").satU32;
pub const unitToMidi127 = @import("utils/saturate.zig").unitToMidi127;
/// The load-size ceiling, defined in utils/limits.zig so pure engine files
/// can name it without importing this hub. The speaker tables are likewise a
/// utils leaf, re-exported so `openmiles.speaker` keeps its name for api/ and
/// the tests.
pub const max_file_load_bytes: u64 = @import("utils/limits.zig").max_file_load_bytes;
pub const sameLengthAfterRead = @import("utils/limits.zig").sameLengthAfterRead;
pub const speaker = @import("utils/speaker.zig");
pub const atomic64 = @import("utils/atomic64.zig");
pub const ceilings = @import("utils/ceilings.zig");

/// Target MSS version (major*10+minor, e.g. 66 = 6.6), selected via -Dmss-version.
pub const mss_version: u16 = @import("build_options").mss_version;
/// First MSS version with RIB, and so with external plugins (.asi, .m3d,
/// .flt): the 3.6a, 4.0b and 4.0g DLLs contain no RIB symbol or plugin
/// extension string, so builds below it never scan for plugin DLLs.
pub const first_plugin_version: u16 = 50;
pub const DynLib = @import("utils/dynlib.zig").DynLib;

pub const ma = @import("ma_c");
pub const tsf = @import("tsf_c");

/// Single-threaded Io for sync primitives and fs use in this DLL, which has no
/// `main()` to receive a `std.process.Init`: the stdlib's preallocated
/// instance. Safe because mutex lock/unlock and futex primitives need no
/// async/concurrent facilities.
pub const io: std.Io = std.Io.Threaded.global_single_threaded.io();

/// Describe a miniaudio result code for the log. Defined in
/// utils/ma_result.zig (a std/ma_c leaf) so pure engine files can name it
/// without importing this hub; re-exported here so
/// `openmiles.maResultDescription` keeps its public spelling.
pub const maResultDescription = @import("utils/ma_result.zig").maResultDescription;

// --- Engine type re-exports ---

const digital_mod = @import("engine/digital.zig");
pub const DigitalDriver = digital_mod.DigitalDriver;
pub const Sample = digital_mod.Sample;
pub const fireSampleCallback = digital_mod.fireSampleCallback;
pub const loopByteOfFrame = digital_mod.loopByteOfFrame;
pub const coneRadFromDeg = digital_mod.coneRadFromDeg;
pub const satConeRad = digital_mod.satConeRad;
pub const finiteSaturated = digital_mod.finiteSaturated;
pub const coneDegFromRad = digital_mod.coneDegFromRad;
pub const MixBus = digital_mod.MixBus;
pub const LimiterNode = digital_mod.LimiterNode;
pub const CompressorNode = digital_mod.CompressorNode;
pub const Sample3D = digital_mod.Sample3D;
pub const SampleStatus = digital_mod.SampleStatus;
pub const DigFormat = digital_mod.DigFormat;
pub const dig_f_16bits_mask = digital_mod.dig_f_16bits_mask;
pub const dig_f_stereo_mask = digital_mod.dig_f_stereo_mask;
pub const dig_f_using_asi_mask = digital_mod.dig_f_using_asi_mask;
pub const dig_f_multichannel_mask = digital_mod.dig_f_multichannel_mask;
pub const digFormatCode = digital_mod.digFormatCode;
pub const QuickStatus = digital_mod.QuickStatus;
pub const SamplePcmFormat = digital_mod.SamplePcmFormat;
pub const FalloffGraphPoint = digital_mod.FalloffGraphPoint;
pub const FalloffKind = digital_mod.FalloffKind;
pub const max_falloff_points = digital_mod.max_falloff_points;
pub const max_system_state_level = digital_mod.max_system_state_level;
pub const max_mixer_buses = digital_mod.max_mixer_buses;
pub const max_digital_samples = digital_mod.max_digital_samples;
pub const max_3d_samples = digital_mod.max_3d_samples;
pub const max_open_filters = @import("engine/filter.zig").max_open_filters;
pub const max_registered_interfaces = rib_mod.max_registered_interfaces;
pub const max_open_images = rib_mod.max_open_images;
const audio_encoding = @import("engine/audio_encoding.zig");
pub const buildWavFromPcm = audio_encoding.buildWavFromPcm;
pub const writePcmWavHeaderIfValid = audio_encoding.writePcmWavHeaderIfValid;
pub const buildAdpcmWav = audio_encoding.buildAdpcmWav;
pub const wrapAdpcmInWav = audio_encoding.wrapAdpcmInWav;
pub const ima_step_table = audio_encoding.ima_step_table;
pub const ima_index_table = audio_encoding.ima_index_table;
pub const decodeWavToPcm = audio_encoding.decodeWavToPcm;

const midi_mod = @import("engine/midi.zig");
pub const MidiDriver = midi_mod.MidiDriver;
pub const Sequence = midi_mod.Sequence;
pub const MidiStatus = midi_mod.MidiStatus;
pub const locked_channels = &midi_mod.locked_channels;
pub const lockChannel = midi_mod.lockChannel;
pub const releaseChannel = midi_mod.releaseChannel;

pub const Timer = @import("engine/timer.zig").Timer;
pub const Filter = @import("engine/filter.zig").Filter;
pub const builtin_filter_name = @import("engine/filter.zig").builtin_filter_name;
pub const Input = @import("engine/input.zig").Input;
pub const max_open_inputs = @import("engine/input.zig").max_open_inputs;

const redbook_mod = @import("engine/redbook.zig");
pub const Redbook = redbook_mod.Redbook;
pub const max_open_redbooks = redbook_mod.max_open_redbooks;
pub const RedbookStatus = redbook_mod.RedbookStatus;
pub const redbook_status_error = redbook_mod.redbook_status_error;

const rib_mod = @import("rib/provider.zig");
pub const Provider = rib_mod.Provider;
pub const getCurrentLoadingProvider = rib_mod.getCurrentLoadingProvider;
pub const Interface = rib_mod.Interface;
pub const InterfaceEntry = rib_mod.InterfaceEntry;
pub const RIB_INTERFACE_ENTRY = rib_mod.RIB_INTERFACE_ENTRY;
pub const RIB_ENTRY_TYPE = rib_mod.RIB_ENTRY_TYPE;
pub const RIB_Main_ptr = rib_mod.RIB_Main_ptr;
pub const callStaticRibMain = rib_mod.callStaticRibMain;

const audio_detect = @import("engine/audio_detect.zig");
pub const streaming_sentinel_size = audio_detect.streaming_sentinel_size;
pub const max_declared_image_size = audio_detect.max_declared_image_size;
comptime {
    // The pointer-based sniffers clamp header-declared extents to the same
    // bound every load path admits; keep them one number.
    std.debug.assert(max_declared_image_size == @as(usize, @intCast(max_file_load_bytes)));
}
pub const detectAudioSize = audio_detect.detectAudioSize;
pub const detectImageClass = audio_detect.detectImageClass;
pub const DetectedImage = audio_detect.DetectedImage;
pub const detectMidiSize = audio_detect.detectMidiSize;
pub const detectFileType = audio_detect.detectFileType;
pub const FileType = audio_detect.FileType;
pub const wavInfoBounded = audio_detect.wavInfoBounded;
pub const detect_file_type_mthd_scan_for_test = &audio_detect.detect_file_type_mthd_scan_for_test;

pub const dls_container = @import("engine/dls_container.zig");
pub const StreamSource = @import("engine/stream_buffer.zig").StreamSource;
pub const soundbank = @import("engine/soundbank.zig");
pub const Bank = soundbank.Bank;
pub const event = @import("engine/event.zig");
pub const miles_events = @import("engine/miles_events.zig");
pub const mp3 = @import("engine/mp3.zig");

pub const get_ASI_INTERFACE = @import("engine/asi.zig").get_ASI_INTERFACE;

const xmidi = @import("engine/xmidi.zig");
pub const parseSmfBeatsPerMeasure = xmidi.parseSmfBeatsPerMeasure;
pub const xmidiToSmf = xmidi.xmidiToSmf;
pub const xmidiBareToSmf = xmidi.xmidiBareToSmf;

// --- Constants and types ---

// Pure MSS numeric helpers live in utils/mss_math.zig (a std/build_options leaf) so
// engine files can name them without this hub; re-exported here so
// `openmiles.clampUnitOr` and friends keep their spelling for api/ and the
// tests. Same pattern as limits.zig and speaker.zig above.
const mss_math = @import("utils/mss_math.zig");
pub const deg2rad = mss_math.deg2rad;
pub const mss_epsilon = mss_math.mss_epsilon;
pub const clampUnit = mss_math.clampUnit;
pub const clampUnitOr = mss_math.clampUnitOr;
pub const panPow03 = mss_math.panPow03;
pub const pan_center_factor = mss_math.pan_center_factor;
pub const volumePow = mss_math.volumePow;
pub const invPanPow03 = mss_math.invPanPow03;
pub const invVolumePow06 = mss_math.invVolumePow06;
pub const panRatioPow10_3 = mss_math.panRatioPow10_3;
pub const user_data_slots = mss_math.user_data_slots;
pub const userDataIndex = mss_math.userDataIndex;

/// Normalize the (start, end) pair of an MSS loop-block call, for every
/// sample type exposing `bytesPerFrame`, `loop_start_frame` and
/// `loop_end_frame`. SDK (mss.h 6.x): both -2 is a no-op, a single -2 keeps
/// that side's current offset, and a reversed pair is swapped (the compare is
/// unsigned, so it is the byte offsets that are ordered, not the frames).
/// Returns null when the call is a no-op; the caller does nothing then.
pub fn resolveLoopBlock(sample: anytype, loop_start: i32, loop_end: i32) ?[2]i32 {
    if (loop_start == -2 and loop_end == -2) return null;
    const bpf: u64 = sample.bytesPerFrame();
    var start = loop_start;
    var end = loop_end;
    if (start == -2) start = @intCast(@min(digital_mod.loopByteOfFrame(sample, sample.loop_start_frame, bpf), @as(u64, std.math.maxInt(i32))));
    if (end == -2) end = if (sample.loop_end_frame > 0) @intCast(@min(digital_mod.loopByteOfFrame(sample, sample.loop_end_frame, bpf), @as(u64, std.math.maxInt(i32)))) else 0;
    if (@as(u32, @bitCast(start)) > @as(u32, @bitCast(end))) {
        const t = start;
        start = end;
        end = t;
    }
    return .{ start, end };
}

/// The file-header scan bound and the AILSOUNDINFO wire layout, defined in
/// utils/soundinfo.zig so pure engine files (audio_detect) can name them
/// without importing this hub; re-exported to keep `openmiles.AILSOUNDINFO`
/// and `openmiles.max_file_header_size`. The leaf branches on `build_options`
/// directly (the value `mss_version` carries), and scripts/check_header.py's
/// layout gate reads it there.
pub const max_file_header_size: usize = @import("utils/soundinfo.zig").max_file_header_size;
pub const AILSOUNDINFO = @import("utils/soundinfo.zig").AILSOUNDINFO;

/// ADPCMDATA (mss.h): per-stream IMA ADPCM decode state. Only used here to size
/// AILMIXINFO correctly; UINTa fields are pointer-sized.
const ADPCMDATA = extern struct {
    blocksize: u32 = 0,
    extrasamples: u32 = 0,
    blockleft: u32 = 0,
    step: u32 = 0,
    savesrc: usize = 0,
    sample: u32 = 0,
    destend: usize = 0,
    srcend: usize = 0,
    samplesL: u32 = 0,
    samplesR: u32 = 0,
    moresamples: [16]u16 = @splat(0),
};
comptime {
    // ADPCMDATA sizes AILMIXINFO.mss_adpcm and so that struct's stride. Lock
    // the mss.h field order (UINTa savesrc/destend/srcend are pointer-sized;
    // the rest U32 + U16[16]).
    const field_names = @typeInfo(ADPCMDATA).@"struct".field_names;
    const order = [_][]const u8{
        "blocksize",   "extrasamples", "blockleft", "step",     "savesrc",
        "sample",      "destend",      "srcend",    "samplesL", "samplesR",
        "moresamples",
    };
    if (field_names.len != order.len) @compileError("ADPCMDATA field count drifted");
    for (order, 0..) |fname, i| {
        if (!std.mem.eql(u8, field_names[i], fname)) @compileError("ADPCMDATA field order drifted at " ++ fname);
    }
}

/// AILMIXINFO (mss.h): one input to the software mixer. Begins with an
/// AILSOUNDINFO, so an AILSOUNDINFO* and an AILMIXINFO* coincide for the first
/// source; the full layout is needed to stride an array of sources.
pub const AILMIXINFO = extern struct {
    Info: AILSOUNDINFO = .{},
    mss_adpcm: ADPCMDATA = .{},
    src_fract: u32 = 0,
    left_val: i32 = 0,
    right_val: i32 = 0,
};
comptime {
    // AIL_size_processed_digital_audio / AIL_process_digital_audio stride an
    // AILMIXINFO array by @sizeOf and alias an AILSOUNDINFO* over the first
    // source's Info, so Info MUST be at offset 0 and the field order is ABI.
    // Lock both (a leading-field change would mis-stride every source).
    if (@offsetOf(AILMIXINFO, "Info") != 0) @compileError("AILMIXINFO.Info must be at offset 0 (AILSOUNDINFO* aliases AILMIXINFO*)");
    const field_names = @typeInfo(AILMIXINFO).@"struct".field_names;
    const order = [_][]const u8{ "Info", "mss_adpcm", "src_fract", "left_val", "right_val" };
    if (field_names.len != order.len) @compileError("AILMIXINFO field count drifted");
    for (order, 0..) |fname, i| {
        if (!std.mem.eql(u8, field_names[i], fname)) @compileError("AILMIXINFO field order drifted at " ++ fname);
    }
}

pub const provider_3d_attr_names = [_][*:0]const u8{
    "Rolloff factor",
    "Doppler factor",
    "Distance factor",
    "Maximum supported samples",
    "EAX environment selection",
};

// Every name AIL_3D_sample_attribute accepts, so walking the enumeration
// finds the whole surface. A test drives every name through the getter to
// keep the two in step.
pub const sample_3d_attr_names = [_][*:0]const u8{
    "Position",
    "Velocity",
    "Orientation",
    "Minimum distance",
    "Maximum distance",
    "Cone inner angle",
    "Cone outer angle",
    "Cone outer volume",
    "Obstruction",
    "Occlusion",
    "Effects level",
    "Exclusion",
    "Frequency",
    "Playback rate",
    "Volume",
    "Status",
    "Loop count",
};

// --- Allocator ---
// Here so every module reaches it via `openmiles` without a bidirectional
// dependency on main.zig.

// Debug builds keep the DebugAllocator (double-free/leak diagnostics; the
// test suite swaps allocators per test). Other modes use the SMP allocator:
// no per-allocation safety checks or bucket metadata, and thread-safe for
// the multi-threaded timer/driver callbacks. No figure is recorded here: a
// past ~2.5x (ReleaseFast) / ~30x (ReleaseSafe) alloc/free claim had no
// harness, base or hardware kept, so it decides nothing. Neither instance
// is ever deinit'd, so the swap loses no leak report.
var gpa_instance: std.heap.DebugAllocator(.{}) = .init;
pub var global_allocator: std.mem.Allocator = if (builtin.mode == .debug)
    gpa_instance.allocator()
else
    std.heap.smp_allocator;

// --- Error state ---

// Both buffers are process-wide: every API entry point writes them from the
// calling game thread, and AIL_last_error / AIL_file_error hand out raw
// pointers into them. Serialized so a reader gets one whole message, not an
// unterminated body or two threads' messages spliced.
var error_buf_mutex: std.Io.Mutex = .init;

pub var last_error_buf: [256:0]u8 = @splat(0);
pub var last_file_error_buf: [256:0]u8 = @splat(0);
pub fn setLastError(msg: []const u8) void {
    error_buf_mutex.lockUncancelable(io);
    defer error_buf_mutex.unlock(io);
    writeErrorLocked(&last_error_buf, msg);
}

/// `setLastError` for a message naming the offending value (a file, a sample,
/// a byte count). A message too long for the buffer says so instead of
/// leaving a truncation that reads as the whole error.
pub fn setLastErrorFmt(comptime fmt: []const u8, args: anytype) void {
    error_buf_mutex.lockUncancelable(io);
    defer error_buf_mutex.unlock(io);
    writeErrorFmtLocked(&last_error_buf, fmt, args);
}

fn writeErrorFmtLocked(buf: *[256:0]u8, comptime fmt: []const u8, args: anytype) void {
    var scratch: [1024]u8 = undefined;
    const formatted = std.fmt.bufPrint(&scratch, fmt, args) catch {
        // A message that does not fit the scratch is reported as too long,
        // never as a silently cut prefix.
        writeErrorLocked(buf, "Error message too long");
        return;
    };
    if (formatted.len > buf.len - 1) {
        writeErrorLocked(buf, "Error message too long");
        return;
    }
    writeErrorLocked(buf, formatted);
}

pub fn clearLastError() void {
    error_buf_mutex.lockUncancelable(io);
    defer error_buf_mutex.unlock(io);
    last_error_buf[0] = 0;
}

pub fn setFileError(msg: []const u8) void {
    error_buf_mutex.lockUncancelable(io);
    defer error_buf_mutex.unlock(io);
    writeErrorLocked(&last_file_error_buf, msg);
}

/// Same as `setFileError`, for a message that names the file it applies to.
pub fn setFileErrorFmt(comptime fmt: []const u8, args: anytype) void {
    error_buf_mutex.lockUncancelable(io);
    defer error_buf_mutex.unlock(io);
    writeErrorFmtLocked(&last_file_error_buf, fmt, args);
}

/// Copy into one of the two error buffers. Callers hold error_buf_mutex.
fn writeErrorLocked(buf: *[256:0]u8, msg: []const u8) void {
    // Scrub controls/bidi like a log record (these strings name caller
    // paths and reach `AIL_last_error` verbatim), cut on a character
    // boundary, and zero the tail past the NUL: a shorter message must
    // not leave the previous one readable past its terminator.
    const stored = logger.scrubErrorCopy(buf[0..], msg);
    const cut = wide.utf8Prefix(stored, buf.len - 1);
    const len = cut.len;
    @memset(buf[len + 1 ..], 0);
    buf[len] = 0;
}

/// Name a failed open of `path` for `AIL_file_error`.
///
/// Actionable cases (permission denial, a name the host rejects, a
/// directory) get their own message; anything unrecognised carries its error
/// name rather than reading as "File not found".
fn setOpenFileError(err: anyerror, path: []const u8) void {
    switch (err) {
        error.FileNotFound => setFileError("File not found"),
        error.AccessDenied => setFileError("File access denied"),
        error.OutOfMemory => setFileError("Out of memory"),
        error.NameTooLong => setFileErrorFmt("File name too long: '{s}'", .{path}),
        error.IsDir => setFileErrorFmt("Path is a directory, not a file: '{s}'", .{path}),
        else => setFileErrorFmt("Cannot open '{s}': {s}", .{ path, @errorName(err) }),
    }
}

pub fn clearFileError() void {
    error_buf_mutex.lockUncancelable(io);
    defer error_buf_mutex.unlock(io);
    last_file_error_buf[0] = 0;
}

/// A snapshot of one error buffer, copied under error_buf_mutex into a
/// thread-local. Handing out the shared buffer itself lets a game thread
/// read it (sliceTo, strcmp) while another thread rewrites it
/// mid-message; a snapshot is one whole message and stays valid after
/// the lock drops. One thread-local per buffer kind, so the SDK's
/// cached-pointer behaviour holds per thread without exposing the
/// shared buffer to races.
threadlocal var last_error_snapshot: [256:0]u8 = @splat(0);
threadlocal var last_file_error_snapshot: [256:0]u8 = @splat(0);

fn snapshotError(buf: *[256:0]u8, snapshot: *[256:0]u8) [*:0]const u8 {
    error_buf_mutex.lockUncancelable(io);
    defer error_buf_mutex.unlock(io);
    @memcpy(snapshot, buf);
    return snapshot;
}

pub fn lastErrorSnapshot() [*:0]const u8 {
    return snapshotError(&last_error_buf, &last_error_snapshot);
}

pub fn lastFileErrorSnapshot() [*:0]const u8 {
    return snapshotError(&last_file_error_buf, &last_file_error_snapshot);
}

// --- Custom file I/O callbacks ---

// MSS file callbacks (mss.h). FileHandle is a U32 token (4 bytes on x86, same
// width as a pointer). open RETURNS the file length and fills *FileHandle;
// seek takes (handle, offset, type) where type is 0=SET, 1=CUR, 2=END.
pub const SEEK_SET: u32 = 0;
pub const SEEK_CUR: u32 = 1;
pub const SEEK_END: u32 = 2;

const FileCallbacks = struct {
    open: ?*const fn ([*:0]const u8, *u32) callconv(.winapi) u32 = null,
    close: ?*const fn (u32) callconv(.winapi) void = null,
    read: ?*const fn (u32, *anyopaque, u32) callconv(.winapi) u32 = null,
    seek: ?*const fn (u32, i32, u32) callconv(.winapi) i32 = null,
};

var file_callbacks: FileCallbacks = .{};
var file_callbacks_mutex: std.Io.Mutex = .init;

/// Install the app's VFS, or remove it when every argument is null. The four
/// pointers are published together: a reader copies the whole set, so a load
/// cannot open with one VFS and read or close with the next one installed.
/// Argument order matches AIL_set_file_callbacks: open, close, seek, read.
pub fn setFileCallbacks(
    open_fn: ?*const fn ([*:0]const u8, *u32) callconv(.winapi) u32,
    close_fn: ?*const fn (u32) callconv(.winapi) void,
    seek_fn: ?*const fn (u32, i32, u32) callconv(.winapi) i32,
    read_fn: ?*const fn (u32, *anyopaque, u32) callconv(.winapi) u32,
) void {
    file_callbacks_mutex.lockUncancelable(io);
    defer file_callbacks_mutex.unlock(io);
    file_callbacks = .{ .open = open_fn, .close = close_fn, .read = read_fn, .seek = seek_fn };
}

/// The installed VFS, or null when the app registered no open callback. The
/// result is a copy, so the caller keeps this generation for the whole load.
pub fn currentFileCallbacks() ?FileCallbacks {
    file_callbacks_mutex.lockUncancelable(io);
    defer file_callbacks_mutex.unlock(io);
    if (file_callbacks.open == null) return null;
    return file_callbacks;
}

/// A VFS file opened and sized, ready for a whole-file read. `close` releases
/// the handle; on every error path out of `openVfsSized` it has already run,
/// so a caller that got a value owns exactly one close.
const VfsOpened = struct {
    close_fn: *const fn (u32) callconv(.winapi) void,
    read_fn: *const fn (u32, *anyopaque, u32) callconv(.winapi) u32,
    handle: u32,
    size: u32,
};

/// Open `filename` through the installed VFS and resolve its length.
/// A 0 size closes the handle and reports FileNotFound (open returns the
/// length, so 0 names an unopenable file); an oversized report is capped as
/// the direct path caps it, so a lying or huge stat cannot become an
/// allocation, or a caller-buffer write, of arbitrary size.
fn openVfsSized(filename: [*:0]const u8) !VfsOpened {
    const cbs = currentFileCallbacks() orelse return error.NoCallbacks;
    const open_fn = cbs.open orelse return error.NoCallbacks;
    const close_fn = cbs.close orelse return error.NoCallbacks;
    const read_fn = cbs.read orelse return error.NoCallbacks;

    // open returns the length (0: not opened) and writes the handle out.
    var handle: u32 = 0;
    const file_size = resolveVfsSize(cbs, open_fn(filename, &handle), handle);
    if (file_size == 0) {
        close_fn(handle);
        return error.FileNotFound;
    }
    if (@as(u64, file_size) > max_file_load_bytes) {
        close_fn(handle);
        return error.BadSize;
    }
    return .{ .close_fn = close_fn, .read_fn = read_fn, .handle = handle, .size = file_size };
}

/// Read a whole file via the game's VFS (callbacks must be set) into a fresh
/// slice from `allocator`, then close it. Free with that allocator: handing
/// the buffer to a Sample hands over the free, so the allocators must match.
pub fn fileCallbackReadAll(allocator: std.mem.Allocator, filename: [*:0]const u8) ![]u8 {
    const opened = try openVfsSized(filename);
    defer opened.close_fn(opened.handle);

    const buf = try allocator.alloc(u8, opened.size);
    errdefer allocator.free(buf);
    const bytes_read = opened.read_fn(opened.handle, buf.ptr, opened.size);
    if (bytes_read != opened.size) return error.ReadFailed;
    return buf;
}

/// Read a whole file via the game's VFS (callbacks must be set) straight into
/// a fresh malloc'd buffer (free with `std.c.free`), then close it. A caller
/// handing out malloc'd memory skips the allocator form's second allocation
/// and memcpy.
fn fileCallbackReadAllMalloc(filename: [*:0]const u8) ![]u8 {
    const opened = try openVfsSized(filename);
    defer opened.close_fn(opened.handle);

    const raw: [*]u8 = @ptrCast(std.c.malloc(opened.size) orelse return error.OutOfMemory);
    const bytes_read = opened.read_fn(opened.handle, raw, opened.size);
    if (bytes_read != opened.size) {
        std.c.free(raw);
        return error.ReadFailed;
    }
    return raw[0..opened.size];
}

/// Read the whole VFS file into a caller buffer with room for its full length
/// (the direct path's `dest` capacity contract), then close it. Returns the
/// byte count read. No allocation, one read, no copy.
fn fileCallbackReadAllInto(filename: [*:0]const u8, dest: [*]u8) !usize {
    const opened = try openVfsSized(filename);
    defer opened.close_fn(opened.handle);

    const bytes_read = opened.read_fn(opened.handle, dest, opened.size);
    if (bytes_read != opened.size) return error.ReadFailed;
    return opened.size;
}

/// Resolve the length `open` reported for the file it just opened on `handle`.
///
/// Some VFS open fine but report length 0 until a seek-to-end names the size,
/// so a 0 result is not yet "not found". Shared by both read paths so they
/// agree on closing the handle when the size is unresolvable.
fn resolveVfsSize(cbs: FileCallbacks, reported: u32, handle: u32) u32 {
    if (reported != 0) return reported;
    const seek_fn = cbs.seek orelse return 0;
    const end_pos = seek_fn(handle, 0, SEEK_END);
    if (end_pos <= 0) return 0;
    // The following read starts at the file offset, so a failed rewind
    // (negative position) would read nothing from end-of-file. Refusing the
    // size makes that the callers' FileNotFound, not a silent zero-byte load
    // logged as success.
    if (seek_fn(handle, 0, SEEK_SET) < 0) {
        log("resolveVfsSize: rewinding a {d}-byte VFS file to its start failed; the size is refused and the handle is closed by the caller\n", .{end_pos});
        return 0;
    }
    return @intCast(end_pos);
}

/// Read a whole file via the app's file callbacks when set, otherwise directly
/// from the filesystem. Caller frees the returned buffer with global_allocator.
pub fn readWholeFile(path: []const u8) ![]u8 {
    if (currentFileCallbacks() != null) {
        var zbuf: [std.fs.max_path_bytes:0]u8 = undefined;
        if (path.len >= zbuf.len) return error.NameTooLong;
        @memcpy(zbuf[0..path.len], path);
        zbuf[path.len] = 0;
        return fileCallbackReadAll(global_allocator, @ptrCast(&zbuf));
    }
    const f = fs_compat.openFile(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return error.FileNotFound,
        else => return error.FileOpenFailed,
    };
    defer f.close(io);
    const sz = f.length(io) catch |err| {
        log("readWholeFile: cannot stat '{s}' ({any})\n", .{ path, err });
        return error.UnknownSize;
    };
    if (sz == 0 or sz > max_file_load_bytes) return error.BadSize;
    const buf = try global_allocator.alloc(u8, @intCast(sz));
    errdefer global_allocator.free(buf);
    // A read short of the stat size (an unfinished write) is rejected below.
    const read_len = fs_compat.readLength(path, buf.len);
    const n = f.readPositionalAll(io, buf[0..read_len], 0) catch |err| {
        log("readWholeFile: cannot read '{s}' ({any})\n", .{ path, err });
        return error.ReadFailed;
    };
    if (n < buf.len) {
        log("readWholeFile: '{s}' ended after {d} of {d} bytes; refusing the truncated image\n", .{ path, n, buf.len });
        return error.ReadFailed;
    }
    if (!sameLengthAfterRead(f, io, sz)) {
        log("readWholeFile: '{s}' changed size during its read; refusing the image\n", .{path});
        return error.ReadFailed;
    }
    return buf;
}

// --- AIL file services (shared by api/file.zig and api/v9.zig) ---

/// AIL_file_read core: read a whole file into `dest` (zero-padding short
/// reads), or into a fresh malloc'd buffer when `dest` is null (free with
/// AIL_mem_free_lock). Returns null and sets the file error on failure.
pub fn ailFileRead(filename: [*:0]const u8, dest: ?*anyopaque) ?*anyopaque {
    clearFileError();
    if (currentFileCallbacks() != null) {
        // With a caller buffer, read straight into it: no temp allocation
        // or full copy.
        if (dest) |d| {
            // No allocation, so no OutOfMemory arm: only a missing file or a
            // short read can fail.
            _ = fileCallbackReadAllInto(filename, @as([*]u8, @ptrCast(@alignCast(d)))) catch |err| {
                setFileError(switch (err) {
                    error.FileNotFound => "File not found",
                    else => "Read failed",
                });
                return null;
            };
            return d;
        }
        // Straight into the malloc'd buffer the caller frees: one allocation,
        // one read.
        const buf = fileCallbackReadAllMalloc(filename) catch |err| {
            // Name the real failure, not a blanket "not found".
            setFileError(switch (err) {
                error.FileNotFound => "File not found",
                error.OutOfMemory => "Out of memory",
                else => "Read failed",
            });
            return null;
        };
        return @ptrCast(buf.ptr);
    }
    const path = std.mem.span(filename);
    const file = fs_compat.openFile(io, path, .{}) catch |err| {
        setOpenFileError(err, path);
        return null;
    };
    defer file.close(io);
    const file_len = file.length(io) catch |err| {
        setFileErrorFmt("Cannot stat '{s}': {s}", .{ path, @errorName(err) });
        return null;
    };
    if (file_len == 0 or file_len > max_file_load_bytes) {
        setFileErrorFmt("Empty or oversized file: '{s}' is {d} bytes (limit {d})", .{ path, file_len, max_file_load_bytes });
        return null;
    }
    const size: usize = @intCast(file_len);
    // Through the injected length, so a fault schedule modelling an unfinished
    // write reaches this path as it does readWholeFile's: the read stops short
    // and the tail is zero-filled below, as for a real short read.
    const read_len = fs_compat.readLength(path, size);
    if (dest) |d| {
        const buf: [*]u8 = @ptrCast(@alignCast(d));
        const n = file.readPositionalAll(io, buf[0..read_len], 0) catch |err| {
            setFileErrorFmt("Cannot read '{s}': {s}", .{ path, @errorName(err) });
            return null;
        };
        if (n < size) {
            @memset(buf[n..size], 0);
        }
        if (!sameLengthAfterRead(file, io, file_len)) {
            setFileErrorFmt("Read failed: '{s}' changed size during its read", .{path});
            @memset(buf[0..size], 0);
            return null;
        }
        return d;
    } else {
        const buf: [*]u8 = @ptrCast(std.c.malloc(size) orelse {
            setFileError("Out of memory");
            return null;
        });
        const n = file.readPositionalAll(io, buf[0..read_len], 0) catch |err| {
            std.c.free(buf);
            setFileErrorFmt("Cannot read '{s}': {s}", .{ path, @errorName(err) });
            return null;
        };
        if (n < size) {
            @memset(buf[n..size], 0);
        }
        if (!sameLengthAfterRead(file, io, file_len)) {
            setFileErrorFmt("Read failed: '{s}' changed size during its read", .{path});
            std.c.free(buf);
            return null;
        }
        return buf;
    }
}

/// AIL_file_size core: size in bytes via the app's callbacks when set, else
/// from the filesystem. Returns 0 and sets the file error on failure,
/// including a partial callback set: AIL_file_error is the only signal, and a
/// silent 0 reads as a zero-length file.
pub fn ailFileSize(filename: [*:0]const u8) u32 {
    clearFileError();
    if (currentFileCallbacks()) |cbs| {
        const open_fn = cbs.open orelse {
            setFileError("Read failed");
            return 0;
        };
        const close_fn = cbs.close orelse {
            setFileError("Read failed");
            return 0;
        };
        // open returns the length and fills the handle out-param. The handle
        // may now be live, so every path below must close it (an early return
        // would leak one VFS handle per empty or sizeless file).
        var handle: u32 = 0;
        const size = resolveVfsSize(cbs, open_fn(filename, &handle), handle);
        close_fn(handle);
        if (size == 0) {
            setFileError("File not found");
            return 0;
        }
        // Same bound as every read: a caller sizes its buffer from this
        // value, so a past-cap answer would invite a copy the read refuses.
        if (@as(u64, size) > max_file_load_bytes) {
            setFileError("Oversized file");
            return 0;
        }
        return size;
    }
    const path = std.mem.span(filename);
    const file = fs_compat.openFile(io, path, .{}) catch |err| {
        setOpenFileError(err, path);
        return 0;
    };
    defer file.close(io);
    const file_len = file.length(io) catch |err| {
        setFileErrorFmt("Cannot stat '{s}': {s}", .{ path, @errorName(err) });
        return 0;
    };
    if (file_len == 0) {
        setFileErrorFmt("Empty file: '{s}'", .{path});
        return 0;
    }
    if (file_len > max_file_load_bytes) {
        setFileErrorFmt("Oversized file: '{s}' is {d} bytes (limit {d})", .{ path, file_len, max_file_load_bytes });
        return 0;
    }
    return @intCast(file_len);
}

// --- Provider state ---

// Atomic, as last_digital_driver below: AIL_startup/AIL_shutdown run on any
// thread while provider enumeration on another dereferences this pointer, and
// a plain optional pointer is two words (a reader could see a non-null tag
// with a null payload). Callers use startupProvider().
var startup_provider: std.atomic.Value(?*Provider) = .init(null);

// Serializes startup(), reached from any thread via AIL_startup and
// AIL_quick_startup (a worker and the main thread both starting audio is
// ordinary). Startup is check-then-act on the published provider, which an
// atomic load/store does not make one step: unlocked, two threads reading null
// build two providers, and the store's loser leaks its interfaces and name for
// the process lifetime (shutdown frees only the winner).
//
// The lock is taken *after* the published-provider check, so a re-entrant
// AIL_startup from a plugin's RIB_Main (the provider is published before the
// scan) returns on the guard instead of deadlocking on its own lock. Nothing
// reached from startup()'s body takes this lock, which fixes the nesting order
// against provider_mutex and the driver locks. shutdown() does not take it:
// holding it across the timer-thread joins would deadlock (see its teardown).
var startup_mutex: std.Io.Mutex = .init;

pub fn startupProvider() ?*Provider {
    return startup_provider.load(.acquire);
}

// Guarded by provider_mutex. Grown by the plugin scan, read by enumeration,
// emptied by shutdown; a reallocating append frees the buffer a concurrent
// reader walks, so the slice is never handed out raw.
var global_providers: std.ArrayList(*Provider) = .empty;
pub var provider_mutex: std.Io.Mutex = .init;

pub fn getProviderCount() usize {
    provider_mutex.lockUncancelable(io);
    defer provider_mutex.unlock(io);
    return global_providers.items.len;
}

pub fn getProviderAt(index: usize) ?*Provider {
    provider_mutex.lockUncancelable(io);
    defer provider_mutex.unlock(io);
    if (index >= global_providers.items.len) return null;
    return global_providers.items[index];
}

pub fn isPluginExtension(name: []const u8) bool {
    return name.len >= 4 and (std.ascii.eqlIgnoreCase(name[name.len - 4 ..], ".asi") or
        std.ascii.eqlIgnoreCase(name[name.len - 4 ..], ".m3d") or
        std.ascii.eqlIgnoreCase(name[name.len - 4 ..], ".flt"));
}

/// Whether `name` carries a codepoint that makes it render or resolve as
/// something other than the bytes written: C0/C1 controls, bidi and zero-width
/// format characters, invalid UTF-8.
fn hasForbiddenCodepoint(name: []const u8) bool {
    var view = std.unicode.Utf8View.init(name) catch return true;
    var dec_it = view.iterator();
    while (dec_it.nextCodepoint()) |cp| {
        if (cp < 0x20 or cp == 0x7f or (cp >= 0x80 and cp <= 0x9f)) return true;
        if (cp >= 0x202a and cp <= 0x202e) return true;
        if (cp >= 0x2066 and cp <= 0x2069) return true;
        if (cp == 0x200e or cp == 0x200f or cp == 0x061c) return true;
        if (cp == 0x200b or cp == 0x200c or cp == 0x200d or cp == 0x2060 or cp == 0xfeff) return true;
    }
    return false;
}

/// Last component under either separator: std.fs.path.basename splits on
/// the host separator only, so on POSIX a Windows path's "basename" is the
/// whole path and checks reading it read the wrong string.
fn lastPathComponent(path: []const u8) []const u8 {
    const last_sep = std.mem.lastIndexOfAny(u8, path, "/\\") orelse return path;
    return path[last_sep + 1 ..];
}

/// Whether `path` is a UNC path ("\\server\share\...", "//server/share/...").
fn isUncPath(path: []const u8) bool {
    return path.len >= 2 and ((path[0] == '\\' and path[1] == '\\') or (path[0] == '/' and path[1] == '/'));
}

/// Whether `path` carries a colon in any component but a drive prefix
/// ("C:..."), which opens an NTFS named stream.
fn hasNtfsStreamColon(path: []const u8) bool {
    var rest = path;
    if (rest.len >= 2 and rest[1] == ':' and std.ascii.isAlphabetic(rest[0])) rest = rest[2..];
    return std.mem.indexOfScalar(u8, rest, ':') != null;
}

/// Whether any component of `path` ends in a dot or space, which the
/// filesystem strips before storing or resolving the next component.
fn hasTrailingDotOrSpaceComponent(path: []const u8) bool {
    var it = std.mem.splitAny(u8, path, "/\\");
    while (it.next()) |component| {
        if (component.len == 0) continue;
        if (component[component.len - 1] == '.' or component[component.len - 1] == ' ') return true;
    }
    return false;
}

/// Whether a truncating whole-file write may use `path`. `AIL_file_write` and
/// `AIL_WAV_file_write` create/truncate a caller-named path built from
/// level/save strings, so a name resolving to a file other than the one it
/// appears to name is a confused-deputy write. Refused: `..` or a forbidden
/// codepoint anywhere, a DOS device final component, an NTFS stream
/// (`name:stream`) in any component, a component with a trailing dot or
/// space the filesystem strips before storing or resolving the next one, a
/// `~` directory component, and a volume- or drive-relative spelling whose
/// on-disk target depends on the process state rather than the name.
/// Absolute paths are accepted: per the SDK the game names where its output
/// goes, and the threat model records the truncating create as accepted risk;
/// only a spelling whose on-disk target differs from the name a reviewer
/// reads is refused.
pub fn isSafeWritePath(path: []const u8) bool {
    if (path.len == 0) return false;
    if (path[0] == '~') return false;
    // A UNC path names a remote host: a truncating create would overwrite a
    // file on a machine the name only appears local to.
    if (isUncPath(path)) return false;
    if (std.mem.indexOf(u8, path, "..") != null) return false;
    if (hasForbiddenCodepoint(path)) return false;
    // A colon in any component but the drive prefix opens an NTFS named
    // stream ("sub:stream/out.wav"), and the filesystem strips a trailing dot
    // or space before the next component resolves ("dir /out.wav"): either
    // way, in a directory component as in the basename, the create lands on a
    // file the written path does not name. Mirrors the provider gate below.
    if (hasNtfsStreamColon(path)) return false;
    if (hasTrailingDotOrSpaceComponent(path)) return false;
    {
        var it = std.mem.splitAny(u8, path, "/\\");
        while (it.next()) |component| {
            if (component.len == 0) continue;
            // A "~" component ("sub/~/out.wav", "~root/out.wav") is expanded
            // by shells and some path APIs to a home directory this gate never
            // named; the leading-"~" check above misses it after a separator.
            if (component[0] == '~') return false;
        }
    }
    // A drive-relative spelling ("C:out.wav": no separator after the colon)
    // resolves against the process's per-drive working directory, and a
    // leading "." component ("./out.wav") against the current directory, not
    // the directory the name appears to name, so the truncate lands where
    // the reviewer did not look. Anchored forms stay accepted: a bare name,
    // a rooted drive path, and a POSIX-absolute path, as with the plugin
    // gate below.
    if (path.len >= 2 and path[1] == ':' and std.ascii.isAlphabetic(path[0])) {
        if (path.len < 3 or !std.fs.path.PathType.windows.isSep(u8, path[2])) return false;
    } else {
        const first_sep = std.mem.indexOfAny(u8, path, "/\\") orelse path.len;
        const first = path[0..first_sep];
        if (std.mem.eql(u8, first, ".")) return false;
    }
    const base = lastPathComponent(path);
    if (base.len == 0) return false;
    const stem_end = std.mem.indexOfScalar(u8, base, '.') orelse base.len;
    if (isDosDeviceName(base[0..stem_end])) return false;
    return true;
}

/// Whether `path` may go to the module loader directly: the gate
/// `RIB_load_provider_library` uses instead of a scan. A scan joins a vetted
/// basename onto a listed directory, so separators and `..` cannot occur;
/// this entry point takes a whole game-supplied path, so the checks are
/// explicit: a plugin extension on the basename, no `..` segment, no NTFS
/// stream, no DOS device name, and no bare name the Windows loader would
/// resolve through its search order instead of the directory named. A
/// drive-relative or root-relative path is refused like a bare name: the
/// loaded file would depend on the process working directory or drive, not
/// on the path written.
pub fn isSafeProviderLibraryPath(path: []const u8) bool {
    if (path.len == 0) return false;
    // A "~" first component ("~/plugins/decoder.asi", "~root/plugins/...") is
    // expanded by shells and some path APIs to a home directory this gate
    // never named. No plugin legitimately lives there, so refuse it rather
    // than depend on the host not expanding it.
    if (path[0] == '~') return false;
    // Forbidden codepoints anywhere, not just the basename
    // `isSafePluginFilename` checks: a U+202E in a directory component
    // reverses the rendered path as one in the basename does.
    if (hasForbiddenCodepoint(path)) return false;
    // A colon in any component but the drive prefix opens an NTFS named
    // stream, so the loader's file is not the directory entry's. The
    // basename check alone misses directory streams.
    if (hasNtfsStreamColon(path)) return false;
    // A UNC path is anchored to a remote host; refused like the drive- and
    // root-relative forms.
    if (isUncPath(path)) return false;
    // Every component: no "." (refused at the head for the working-directory
    // reason, and a later one is the same spelling) and no empty component
    // except the leading one of a POSIX-absolute path. Trailing dot/space
    // is the shared check above.
    {
        var it = std.mem.splitAny(u8, path, "/\\");
        var component_index: usize = 0;
        while (it.next()) |component| {
            defer component_index += 1;
            if (component_index == 0 and component.len == 0) continue;
            if (component.len == 0) return false;
            if (std.mem.eql(u8, component, ".")) return false;
        }
    }
    if (hasTrailingDotOrSpaceComponent(path)) return false;
    // The OS loader resolves a bare name ("decoder.asi", ".\decoder.asi")
    // through the DLL search order, maybe not from the directory meant.
    // Require an anchored path: absolute, or with a separator and a real first
    // component other than "." or "..".
    const first_sep = std.mem.indexOfAny(u8, path, "/\\") orelse return false;
    const first = path[0..first_sep];
    // An empty first component is root-relative ("\decoder.asi",
    // "/decoder.asi"): the working directory picks the drive, so refused with
    // the bare names. A drive prefix ("C:\...") is anchored.
    const is_drive_prefix = first.len == 2 and first[1] == ':' and std.ascii.isAlphabetic(first[0]);
    const is_root_relative = first.len == 0;
    if (is_root_relative and path.len > 0 and path[0] == '/' and builtin.os.tag != .windows) {
        // POSIX-absolute: anchored on every host where it has one meaning,
        // so not the drive-relative case below.
    } else if (!is_drive_prefix and (is_root_relative or std.mem.eql(u8, first, ".") or std.mem.eql(u8, first, ".."))) return false;
    // Drive-relative ("C:decoder.asi") hangs off the process's current
    // directory on that drive: not anchored either.
    if (!is_drive_prefix and path.len >= 2 and path[1] == ':' and std.ascii.isAlphabetic(path[0])) return false;
    if (std.mem.indexOf(u8, path, "..") != null) return false;
    const base = lastPathComponent(path);
    if (!isPluginExtension(base)) return false;
    if (!isSafePluginFilename(base)) return false;
    return true;
}

pub fn isSafePluginFilename(name: []const u8) bool {
    if (std.mem.indexOf(u8, name, "..") != null) return false;
    if (std.mem.indexOfScalar(u8, name, '/') != null) return false;
    if (std.mem.indexOfScalar(u8, name, '\\') != null) return false;
    // Bidi/format and C0/C1 controls: U+202E renders the name reversed in
    // logs and file dialogs (ext-spoofing), and controls are never valid in a
    // plugin basename. Reject, not sanitize: the scan loads this exact name.
    if (hasForbiddenCodepoint(name)) return false;
    // Windows strips a trailing dot or space before storing the name, so the
    // entry read back is not the name listed, and "decoder.asi " names a
    // different file from "decoder.asi".
    if (name.len > 0 and (name[name.len - 1] == '.' or name[name.len - 1] == ' ')) return false;
    // ':' opens a named stream on NTFS ("decoder.asi:payload"), so what the
    // loader opens is not the file the directory entry named.
    if (std.mem.indexOfScalar(u8, name, ':') != null) return false;
    // A DOS device name resolves to the device, not the file. Under Wine,
    // with a POSIX game directory, "nul.asi" is a real entry a scan lists and
    // the loader resolves to the null device.
    const stem_end = std.mem.indexOfScalar(u8, name, '.') orelse name.len;
    if (isDosDeviceName(name[0..stem_end])) return false;
    return true;
}

/// `stem` without trailing spaces. The path parser strips trailing spaces
/// and dots from the last component before naming it, so "con .asi" opens the
/// CON device, not a file "con ". The stem ends at the first dot, so only
/// spaces matter here.
fn trimStemSpaces(stem: []const u8) []const u8 {
    var end = stem.len;
    while (end > 0 and stem[end - 1] == ' ') end -= 1;
    return stem[0..end];
}

/// Whether `stem`, the part of a filename before its first dot, is one of the
/// device names DOS and Windows resolve without a file behind them.
fn isDosDeviceName(raw_stem: []const u8) bool {
    const stem = trimStemSpaces(raw_stem);
    const fixed = [_][]const u8{ "CON", "PRN", "AUX", "NUL", "CLOCK$" };
    for (fixed) |d| {
        if (std.ascii.eqlIgnoreCase(stem, d)) return true;
    }
    // COM1-COM9 and LPT1-LPT9. COM0 and LPT0 name no device: ordinary files
    // on every target.
    if (stem.len != 4) return false;
    if (!std.ascii.startsWithIgnoreCase(stem, "COM") and !std.ascii.startsWithIgnoreCase(stem, "LPT")) return false;
    return stem[3] >= '1' and stem[3] <= '9';
}

/// Owned copies of the plugin file names in `dir_path`, in ascending name
/// order. Directory read order varies between machines and runs, so read
/// order would make the provider list depend on the filesystem, not the
/// contents: a recorded run could not be replayed provider-for-provider, and
/// two builds of one game could pick different providers for one query.
/// Caller frees each name and the list.
pub fn sortedPluginNames(allocator: std.mem.Allocator, dir_path: []const u8) !std.ArrayList([]u8) {
    var names: std.ArrayList([]u8) = .empty;
    errdefer {
        for (names.items) |n| allocator.free(n);
        names.deinit(allocator);
    }
    var d = try fs_compat.openDir(io, dir_path, .{ .iterate = true });
    defer d.close(io);
    var it = d.iterate();
    // A read error is logged and ends the scan: `catch null` would pass off
    // an unreadable directory as a complete enumeration with a short count.
    while ((it.next(io) catch |err| blk: {
        log("plugin directory scan: read of '{s}' failed, scan stopped ({any})\n", .{ dir_path, err });
        break :blk null;
    })) |entry| {
        if (entry.kind != .file) continue;
        const name = entry.name;
        if (!isPluginExtension(name)) continue;
        if (!isSafePluginFilename(name)) continue;
        // The entry name borrows the iterator's buffer, gone after the scan.
        try names.append(allocator, try allocator.dupe(u8, name));
    }
    std.mem.sort([]u8, names.items, {}, struct {
        fn lessThan(_: void, a: []u8, b: []u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lessThan);
    return names;
}

pub fn freePluginNames(allocator: std.mem.Allocator, names: *const std.ArrayList([]u8)) void {
    for (names.items) |n| allocator.free(n);
    var list = names.*;
    list.deinit(allocator);
}

pub fn loadApplicationProviders(dir: []const u8) i32 {
    const alloc = global_allocator;
    var count: i32 = 0;
    const names = sortedPluginNames(alloc, dir) catch |err| {
        log("loadApplicationProviders: failed to open directory '{s}': {any}\n", .{ dir, err });
        return 0;
    };
    defer freePluginNames(alloc, &names);
    for (names.items) |name| {
        const full_path = std.fs.path.join(alloc, &.{ dir, name }) catch |err| {
            log("loadApplicationProviders: cannot build a path for '{s}' in '{s}' ({any})\n", .{ name, dir, err });
            continue;
        };
        // Scoped so the path is freed per entry, not held for the whole scan.
        {
            defer alloc.free(full_path);
            // Rescanning a loaded directory (the game's own
            // RIB_load_application_providers after our startup() scanned it)
            // must not register a module twice: enumeration would answer each
            // codec twice and a second copy would stay loaded for the process.
            //
            // Both provider lists are searched: a game can set its redist
            // directory and open a driver first, putting every .asi there in
            // the driver's own list, then pass the same directory to
            // RIB_load_application_providers, which the application list alone
            // misses.
            var resolved_buf: [std.fs.max_path_bytes]u8 = undefined;
            const resolved = fs_compat.maybeResolveCaseInsensitivePath(full_path, &resolved_buf) orelse full_path;
            // driverPluginLoaded reads both lists under provider_mutex, so
            // no per-file snapshot allocation is needed.
            const already_loaded = blk: {
                if (lastDigitalDriver()) |drv| break :blk driverPluginLoaded(drv, resolved);
                break :blk isPluginLoadedAnywhere(&.{}, resolved);
            };
            if (already_loaded) continue;
            const p = Provider.load(alloc, full_path) catch |err| {
                log("loadApplicationProviders: failed to load plugin '{s}': {any}\n", .{ name, err });
                continue;
            };
            if (!adoptPlugin(p, null)) continue;
            count += 1;
        }
    }
    return count;
}

/// Track a freshly loaded module in the list that owns it, or unload it and
/// return false. `owned` is the driver's own list for a driver-scan load, null
/// for the application list; they stay separate because only the application
/// list is what RIB_enumerate_providers walks.
///
/// The scan's pre-load identity check is repeated here under the lock guarding
/// both lists: loading runs the plugin's RIB_Main, which takes arbitrarily
/// long, and a concurrent scan of the same directory can register the module
/// meanwhile. Outside the lock the check-then-act dedup would leave a second
/// dlopen'd copy listed (every codec enumerated twice, until AIL_shutdown);
/// the redundant copy is unloaded instead.
///
/// Appends happen under the lock because a concurrent RIB_enumerate_providers
/// indexes global_providers.
pub fn adoptPlugin(p: *Provider, owned: ?*std.ArrayList(*Provider)) bool {
    provider_mutex.lockUncancelable(io);
    defer provider_mutex.unlock(io);
    if (p.source_path) |sp| {
        if (isPluginAlreadyLoaded(global_providers.items, sp) or
            (if (owned) |list| isPluginAlreadyLoaded(list.items, sp) else false))
        {
            p.deinit();
            return false;
        }
    }
    if (owned) |list| {
        if (list.items.len >= max_tracked_providers) {
            log("plugin load: cannot track loaded plugin '{s}': {d} providers are already tracked in this list (the ceiling); it is unloaded\n", .{ p.source_path orelse "?", list.items.len });
            p.deinit();
            return false;
        }
        list.append(p.allocator, p) catch |err| {
            log("plugin load: cannot track loaded plugin '{s}' ({any}); it is unloaded\n", .{ p.source_path orelse "?", err });
            p.deinit();
            return false;
        };
        return true;
    }
    if (global_providers.items.len >= max_tracked_providers) {
        log("plugin load: cannot track loaded plugin '{s}': {d} providers are already tracked in this list (the ceiling); it is unloaded\n", .{ p.source_path orelse "?", global_providers.items.len });
        p.deinit();
        return false;
    }
    global_providers.append(global_allocator, p) catch |err| {
        log("plugin load: cannot track loaded plugin '{s}' ({any}); it is unloaded\n", .{ p.source_path orelse "?", err });
        p.deinit();
        return false;
    };
    return true;
}

/// Whether one of `providers` was loaded from `path`, so a rescan adds no
/// second copy. `path` is the resolved form Provider.load records, so a
/// differently cased name on Windows matches.
pub fn isPluginAlreadyLoaded(providers: []const *Provider, path: []const u8) bool {
    for (providers) |p| {
        if (p.matchesSourcePath(path)) return true;
    }
    return false;
}

/// Whether `path` names a module already open, in the application list or in
/// `owned` (a driver's own list). One instance per module per process: both
/// lists live until AIL_shutdown, so a redist directory equal to the one
/// startup scanned would otherwise keep a second dlopen'd copy of every .asi,
/// each with its own codec state. Reads the application list under
/// `provider_mutex`.
pub fn isPluginLoadedAnywhere(owned: []const *Provider, path: []const u8) bool {
    if (isPluginAlreadyLoaded(owned, path)) return true;
    provider_mutex.lockUncancelable(io);
    defer provider_mutex.unlock(io);
    return isPluginAlreadyLoaded(global_providers.items, path);
}

/// Whether `driver`'s own provider list, or the application list, already
/// holds `path`. Both lists are read under `provider_mutex` in one hold, so
/// a scan needs no per-file snapshot allocation: the snapshot only existed
/// to read the driver's live list after dropping the lock that guards its
/// appends, and the check itself is short pointer-chasing compares.
pub fn driverPluginLoaded(driver: *DigitalDriver, path: []const u8) bool {
    provider_mutex.lockUncancelable(io);
    defer provider_mutex.unlock(io);
    return isPluginAlreadyLoaded(driver.providers.items, path) or
        isPluginAlreadyLoaded(global_providers.items, path);
}

/// The already-loaded provider for `path` (resolved as Provider.load records
/// it), or null. `RIB_load_provider_library` answers a repeat load from here
/// instead of loading a second copy. The answer counts as an open, so this
/// takes a file reference (`file_refs`): the free dropping the last one
/// unloads the module, and a provider whose last open is gone is unloaded
/// instead of handed out again.
pub fn findLoadedProviderByPath(path: []const u8) ?*Provider {
    var resolved_buf: [std.fs.max_path_bytes]u8 = undefined;
    const resolved = fs_compat.maybeResolveCaseInsensitivePath(path, &resolved_buf) orelse path;
    provider_mutex.lockUncancelable(io);
    // The driver's list is read under this lock too (see unpublishProvider),
    // so a free on another thread cannot unload the module between the search
    // and `file_refs += 1`.
    if (lastDigitalDriver()) |driver| {
        for (driver.providers.items) |p| {
            if (p.matchesSourcePath(resolved)) {
                p.file_refs += 1;
                provider_mutex.unlock(io);
                return p;
            }
        }
    }
    for (global_providers.items) |p| {
        if (p.matchesSourcePath(resolved)) {
            p.file_refs += 1;
            provider_mutex.unlock(io);
            return p;
        }
    }
    provider_mutex.unlock(io);
    return null;
}

/// Drop one open of a file-loaded provider; true when it was the last (the
/// module is then unloaded and the provider freed). With no file open
/// (`file_refs == 0`: scan-adopted, or released by an earlier free) it returns
/// true at once, as `Provider.releaseImage` does for an image provider. Counts
/// under provider_mutex, as `findLoadedProviderByPath` takes its reference, so
/// a repeat load and a free cannot interleave into handing out a freed copy.
pub fn releaseFileProvider(p: *Provider) bool {
    provider_mutex.lockUncancelable(io);
    defer provider_mutex.unlock(io);
    if (p.file_refs > 1) {
        p.file_refs -= 1;
        return false;
    }
    p.file_refs = 0;
    return true;
}

/// Forget `p` before it is freed outside shutdown (RIB_free_provider_handle):
/// the module is unloaded, so nothing may hand the handle out again. Left in
/// the application list or the published startup slot, the next
/// RIB_enumerate_providers or RIB_provider_library_handle would return freed
/// memory. orderedRemove, not swapRemove: enumeration answers with the first
/// provider holding an interface name, so a free must not reorder the rest.
/// shutdown() holds provider_mutex and frees the same providers itself, so it
/// unpublishes them in place, not here.
pub fn unpublishProvider(p: *Provider) void {
    _ = startup_provider.cmpxchgStrong(p, null, .acq_rel, .acquire);
    // A driver-scan module lives only in that driver's list (guarded by
    // provider_mutex, see adoptPlugin), so remove it there too: left listed,
    // the driver's deinit frees it again and a rescan gets the freed copy.
    // That list is ownership, not enumeration order, so removeFirst's
    // swapRemove is safe. Every live driver is walked, not just the
    // published one: DigitalDriver.init publishes each new driver as last, so
    // an earlier directly-inited driver stays tracked, unpublished, with its
    // provider list, and would free the pointer again in its own deinit.
    // Snapshot under driver_table_mutex (the table closeAllDrivers drains),
    // released before unlinking under provider_mutex (guarding both lists),
    // so a concurrently closing driver cannot mutate its list underneath. The
    // table lock guards only driver pointers (deinit unregisters under it);
    // a driver unregistered after the snapshot is closing, and its own deinit
    // frees its providers, never this free.
    driver_table_mutex.lockUncancelable(io);
    const drivers = global_allocator.dupe(*DigitalDriver, known_drivers.items) catch |err| blk: {
        log("snapshotProviderList: cannot snapshot the driver list ({any}); only the published driver is unlinked\n", .{err});
        break :blk null;
    };
    driver_table_mutex.unlock(io);
    provider_mutex.lockUncancelable(io);
    defer provider_mutex.unlock(io);
    if (drivers) |snapshot| {
        defer global_allocator.free(snapshot);
        for (snapshot) |driver| removeFirst(&driver.providers, p);
    } else if (lastDigitalDriver()) |driver| {
        // Snapshot failed: unlink from the published driver (the one every
        // shipped path closes through) rather than skip the unlink.
        removeFirst(&driver.providers, p);
    }
    // swapRemove, not orderedRemove: enumeration order is this list's
    // contract only while it stands; unlinking one provider may reorder
    // the rest (the same trade removeFirst makes for the driver lists).
    removeFirst(&global_providers, p);
}

// --- Timer state ---

pub var global_timers: std.ArrayList(*Timer) = .empty;
pub var global_timers_mutex: std.Io.Mutex = .init;

/// Most registered timers. Each registration appends a live timer (and,
/// once started, a thread) freed only by release, so a
/// register-without-release loop must stop at this ceiling.
pub const max_registered_timers: usize = 256;

/// Most tracked (unreleased) sequences. Orphans of a closed driver stay
/// tracked until the game releases them, so a close/reopen loop that never
/// releases must still stop here; a live game's handful of sequences sits
/// far under it.
pub const max_tracked_sequences: usize = 256;

/// Most tracked providers per list (application or one driver's). Each
/// adoption pins a loaded module freed only by its release or shutdown, so
/// a load-without-release loop opening distinct paths must stop at this
/// ceiling; a real plugin directory holds a handful.
pub const max_tracked_providers: usize = 256;

/// Most tracked (unclosed) drivers per table. Each live driver holds an
/// engine (digital) or a soundfont (MIDI), freed only by its close, so an
/// open-without-close loop must stop at this ceiling instead of growing
/// the tables without bound; a real game holds one or two per table.
pub const max_tracked_drivers: usize = 64;
pub const max_tracked_midi_drivers: usize = 64;

// start()/stop() join a timer thread, which may be in a game callback
// calling AIL_register_timer (takes global_timers_mutex): holding the lock
// across the join deadlocks. So each of these snapshots the registry under
// the lock and works per timer with it released; the snapshot stays valid
// because deinit unlinks and frees a timer under the same lock. Exception:
// releaseAllTimers detaches the list first and relies on shutdown being
// single-threaded.
pub fn startAllTimers() void {
    const snapshot = snapshotTimers("startAllTimers") orelse return;
    defer global_allocator.free(snapshot);
    for (snapshot) |t| t.start();
}

pub fn stopAllTimers() void {
    const snapshot = snapshotTimers("stopAllTimers") orelse return;
    defer global_allocator.free(snapshot);
    for (snapshot) |t| t.stop();
}

/// Run one period of every running timer's callback and advance virtual time
/// one period per timer. Under a virtual clock a started timer has no thread
/// and never fires itself, so this is how a simulation that called
/// AIL_start_all_timers reaches them: the stepping counterpart of
/// startAllTimers/stopAllTimers. No-op without a virtual clock.
pub fn tickAllTimers() void {
    if (!clock.isVirtual()) return;
    const snapshot = snapshotTimers("tickAllTimers") orelse return;
    defer global_allocator.free(snapshot);
    for (snapshot) |t| t.tick();
}

pub fn releaseAllTimers() void {
    global_timers_mutex.lockUncancelable(io);
    const snapshot = global_allocator.dupe(*Timer, global_timers.items) catch |err| {
        global_timers_mutex.unlock(io);
        log("releaseAllTimers: cannot snapshot the timer list ({any}); timers left registered\n", .{err});
        return;
    };
    global_timers.items.len = 0;
    global_timers_mutex.unlock(io);
    defer global_allocator.free(snapshot);
    // deinit, not stop + destroy: a timer that self-stopped in its callback
    // still owns an unjoined thread, and stop() alone frees the struct while
    // that run loop unwinds through it.
    for (snapshot) |t| t.deinit();
}

fn snapshotTimers(caller: []const u8) ?[]*Timer {
    global_timers_mutex.lockUncancelable(io);
    defer global_timers_mutex.unlock(io);
    return global_allocator.dupe(*Timer, global_timers.items) catch |err| {
        log("{s}: cannot snapshot the timer list ({any}); the registry is unchanged\n", .{ caller, err });
        return null;
    };
}

// --- Driver state ---

// The "current driver" handles are read by every API entry point and written
// by driver open/close, possibly on a worker thread while the main thread calls
// the API. Atomic so a reader never sees a torn pointer. Read them through
// lastDigitalDriver()/lastMidiDriver().
var last_digital_driver: std.atomic.Value(?*DigitalDriver) = .init(null);
var last_midi_driver: std.atomic.Value(?*MidiDriver) = .init(null);

pub fn lastDigitalDriver() ?*DigitalDriver {
    return last_digital_driver.load(.acquire);
}

pub fn setLastDigitalDriver(driver: ?*DigitalDriver) void {
    last_digital_driver.store(driver, .release);
}

pub fn lastMidiDriver() ?*MidiDriver {
    return last_midi_driver.load(.acquire);
}

pub fn setLastMidiDriver(driver: ?*MidiDriver) void {
    last_midi_driver.store(driver, .release);
}

/// Clear the current driver handle, but only if it is still `driver`. Closing a
/// handle the game already replaced with a newer one must not clear the newer.
pub fn clearLastDigitalDriver(driver: *DigitalDriver) void {
    _ = last_digital_driver.cmpxchgStrong(driver, null, .acq_rel, .acquire);
}

pub fn clearLastMidiDriver(driver: *MidiDriver) void {
    _ = last_midi_driver.cmpxchgStrong(driver, null, .acq_rel, .acquire);
}

// Serializes create-if-absent in openDigitalDriver/openMidiDriver so two
// concurrent AIL_open_digital_driver calls cannot both pass the "already open"
// check and build two engines (the loser orphaned with a live audio thread).
// Held only around create/publish, never deinit. Driver creation takes both:
// this first, then driver_table_mutex.
var driver_create_mutex: std.Io.Mutex = .init;

/// Handles of every live digital driver. `isKnownDriver` uses it to tell a
/// driver handle from a Sample3D handle, so an untracked driver is
/// misclassified and written through the wrong layout. Capped at
/// `max_tracked_drivers`: a driver past the ceiling is refused (and torn
/// down by its caller), never left untracked where a 3D setter would
/// misread it. A failed growth is reported, not just logged: an untracked
/// driver is as unsafe as none. Guarded by driver_table_mutex: register/unregister
/// run on the opening/closing thread, and every 3D handle-dispatch entry
/// point calls isKnownDriver.
var known_drivers: std.ArrayList(*DigitalDriver) = .empty;

/// Handles of every live MIDI driver, the digital table's counterpart. Every
/// MidiDriver.init takes the single last_midi_driver slot, so a second device
/// (AIL_DLS_open, AIL_create_wave_synthesizer) displaces the first; this table
/// lets shutdown reach the displaced one (its allocation, soundfont and
/// sequences). Guarded by the digital table's mutex.
var known_midi_drivers: std.ArrayList(*MidiDriver) = .empty;
var driver_table_mutex: std.Io.Mutex = .init;

/// False when the handle could not be tracked; the caller must then tear the
/// driver down, not publish it (3D dispatch would misread it as a Sample3D).
pub fn registerDriver(driver: *DigitalDriver) bool {
    driver_table_mutex.lockUncancelable(io);
    defer driver_table_mutex.unlock(io);
    if (known_drivers.items.len >= max_tracked_drivers) {
        log("registerDriver: refusing a driver: {d} drivers are already tracked (the ceiling); close one before opening another\n", .{known_drivers.items.len});
        return false;
    }
    known_drivers.append(global_allocator, driver) catch |err| {
        log("registerDriver: driver table allocation failed ({any}); this handle cannot be tracked\n", .{err});
        return false;
    };
    return true;
}

pub fn unregisterDriver(driver: *DigitalDriver) void {
    driver_table_mutex.lockUncancelable(io);
    defer driver_table_mutex.unlock(io);
    removeFirst(&known_drivers, driver);
}

/// Remove `driver` from the MIDI table; true if it was there. The entry is a
/// close's claim token, removed under the table lock, so of two closes of one
/// handle only the first finds it; a second teardown would uninitialize an
/// engine and free a struct the first close released. Digital drivers match
/// closes against an open count instead.
fn claimMidiDriverClose(driver: *MidiDriver) bool {
    driver_table_mutex.lockUncancelable(io);
    defer driver_table_mutex.unlock(io);
    for (known_midi_drivers.items, 0..) |d, i| {
        if (d == driver) {
            _ = known_midi_drivers.swapRemove(i);
            return true;
        }
    }
    return false;
}

/// False when the handle could not be tracked; the caller must then tear the
/// driver down, not hand it back: a close claims the table entry, so an
/// untracked device could never be closed.
pub fn registerMidiDriver(driver: *MidiDriver) bool {
    driver_table_mutex.lockUncancelable(io);
    defer driver_table_mutex.unlock(io);
    if (known_midi_drivers.items.len >= max_tracked_midi_drivers) {
        log("registerMidiDriver: refusing a driver: {d} MIDI drivers are already tracked (the ceiling); close one before opening another\n", .{known_midi_drivers.items.len});
        return false;
    }
    known_midi_drivers.append(global_allocator, driver) catch |err| {
        log("registerMidiDriver: driver table allocation failed ({any}); this handle cannot be tracked\n", .{err});
        return false;
    };
    return true;
}

pub fn unregisterMidiDriver(driver: *MidiDriver) void {
    driver_table_mutex.lockUncancelable(io);
    defer driver_table_mutex.unlock(io);
    removeFirst(&known_midi_drivers, driver);
}

/// Live MIDI device count. Not SDK surface: tests use it to prove teardown
/// closes a second device (a DLS open, a wave synthesizer), not only the
/// "current driver" slot's.
pub fn liveMidiDriverCount() usize {
    driver_table_mutex.lockUncancelable(io);
    defer driver_table_mutex.unlock(io);
    return known_midi_drivers.items.len;
}

/// Close every open device, not only those the "current driver" slots name:
/// AIL_waveOutOpen, AIL_DLS_open and AIL_create_wave_synthesizer each take
/// that slot, so older devices (engine, soundfont, sequences) would outlive
/// shutdown.
///
/// Both tables are taken whole under one lock, so each close's deinit (which
/// unregisters) cannot mutate what this walks, and the backing store is freed
/// with the drain.
pub fn closeAllDrivers() void {
    driver_table_mutex.lockUncancelable(io);
    var midi_drivers = known_midi_drivers;
    known_midi_drivers = .empty;
    var digital_drivers = known_drivers;
    known_drivers = .empty;
    driver_table_mutex.unlock(io);
    // MIDI first: sequence voices attach to the digital engine and must stop
    // before it is torn down. Teardown is direct: the tables are drained, so a
    // claim would read every handle as already closed.
    for (midi_drivers.items) |m| destroyMidiDriver(m);
    for (digital_drivers.items) |d| destroyDigitalDriver(d);
    midi_drivers.deinit(global_allocator);
    digital_drivers.deinit(global_allocator);
}

/// AIL_serve: the game's per-frame tick. The mixer runs on the audio thread;
/// here only work needing the game's cadence runs: sources with automatic 3D
/// dead reckoning advance by the time since the previous serve.
pub fn serveAllDrivers() void {
    // Fast path for the common case: the current driver is the only live one,
    // so serve it unlocked. AIL_serve runs every frame on the game thread
    // (api/digital.zig) while driver open/close on any thread take
    // driver_table_mutex; holding it across every serve (a clock read plus a
    // 3D-source walk) would make each frame pay the lock and each open/close
    // wait a frame. The mutex is held only for the sole-driver check.
    // Safety: a driver is registered before it is published to the
    // current-driver slot (DigitalDriver.init), and the slot is cleared
    // (destroyDigitalDriver) before deinit unregisters it, so a driver read
    // from the slot is live; if a second driver registered since, the check
    // misses and the locked walk covers both. A driver opened after the load
    // is served from the next frame, as a walk just before its registration
    // would have missed it. No driver, or several: the locked table walk.
    if (lastDigitalDriver()) |only| {
        driver_table_mutex.lockUncancelable(io);
        const sole = known_drivers.items.len == 1 and known_drivers.items[0] == only;
        driver_table_mutex.unlock(io);
        if (sole) {
            only.serve();
            return;
        }
    }
    driver_table_mutex.lockUncancelable(io);
    defer driver_table_mutex.unlock(io);
    for (known_drivers.items) |d| d.serve();
}

/// The opened filter registered against `prov`, if any driver still holds
/// one. AIL_filter_property keys on the provider handle given to
/// AIL_open_filter (the SDK's HPROVIDER first argument), so it resolves here
/// rather than casting the handle to a Filter: only the driver's filter list
/// (appended by Filter.init) maps a provider to its opened filter.
pub fn filterForProvider(prov: *Provider) ?*Filter {
    // Both locks are needed to pin what is walked: driver_table_mutex
    // keeps every listed driver (and its filters list) alive, since
    // unregisterDriver takes it before deinit frees the driver; each
    // driver's registry_mutex guards its filters membership
    // (Filter.init/deinit). The per-driver defer this replaced accumulated
    // every registry lock until return, so a multi-driver scan held all
    // of them (and stalled sample alloc/release) for its whole length.
    // Release each registry lock before the next driver instead.
    driver_table_mutex.lockUncancelable(io);
    defer driver_table_mutex.unlock(io);
    for (known_drivers.items) |d| {
        d.registry_mutex.lockUncancelable(io);
        const found: ?*Filter = blk: {
            for (d.filters.items) |f| {
                if (f.provider == prov) break :blk f;
            }
            break :blk null;
        };
        d.registry_mutex.unlock(io);
        if (found) |f| return f;
    }
    return null;
}

pub fn isKnownDriver(ptr: *anyopaque) bool {
    // Fast path: the current driver is always in the table (registered before
    // publication, unregistered after clearLastDigitalDriver), so per-frame 3D
    // setters dispatch on an atomic load instead of a locked walk.
    if (lastDigitalDriver()) |d| {
        if (@as(*anyopaque, @ptrCast(d)) == ptr) return true;
    }
    driver_table_mutex.lockUncancelable(io);
    defer driver_table_mutex.unlock(io);
    for (known_drivers.items) |d| {
        if (@as(*anyopaque, @ptrCast(d)) == ptr) return true;
    }
    return false;
}

// --- Sequence state ---

var global_sequences: std.ArrayList(*Sequence) = .empty;
var global_sequences_mutex: std.Io.Mutex = .init;

/// False when the sequence could not be tracked; the caller must then tear it
/// down, not hand it back: closeMidiDriver skips an untracked sequence, leaving
/// its sound attached to an engine about to be uninitialized, and its handle
/// could never be released.
pub fn registerSequence(seq: *Sequence) bool {
    global_sequences_mutex.lockUncancelable(io);
    defer global_sequences_mutex.unlock(io);
    if (global_sequences.items.len >= max_tracked_sequences) {
        log("registerSequence: {d} sequences are already tracked (the ceiling); this handle cannot be tracked\n", .{global_sequences.items.len});
        return false;
    }
    global_sequences.append(global_allocator, seq) catch |err| {
        log("registerSequence: sequence table allocation failed ({any}); this handle cannot be tracked\n", .{err});
        return false;
    };
    return true;
}

/// Remove `seq` from the tracked table; true if it was there. The table lists
/// unreleased handles: a release claims the entry under the lock, so two
/// releases of one handle (from one thread or two) free it once, and a handle
/// not in the table is already freed.
pub fn claimSequenceRelease(seq: *Sequence) bool {
    global_sequences_mutex.lockUncancelable(io);
    defer global_sequences_mutex.unlock(io);
    for (global_sequences.items, 0..) |s, i| {
        if (s == seq) {
            _ = global_sequences.swapRemove(i);
            return true;
        }
    }
    return false;
}

pub fn getActiveSequenceCount() u32 {
    global_sequences_mutex.lockUncancelable(io);
    defer global_sequences_mutex.unlock(io);
    var count: u32 = 0;
    for (global_sequences.items) |s| {
        if (s.is_playing.load(.acquire)) count += 1;
    }
    return count;
}

/// How many sequences are tracked (playing or not); `liveSequenceCount`: how
/// many name a live driver. Not SDK surface: tests use them to prove a driver
/// close orphans its sequences rather than dropping the entries releases match
/// against. An orphaned handle stays tracked until the game releases it, so
/// `total` counts a handle the game still holds.
pub fn trackedSequenceCount() usize {
    global_sequences_mutex.lockUncancelable(io);
    defer global_sequences_mutex.unlock(io);
    return global_sequences.items.len;
}

pub fn liveSequenceCount() usize {
    global_sequences_mutex.lockUncancelable(io);
    defer global_sequences_mutex.unlock(io);
    var count: usize = 0;
    for (global_sequences.items) |s| {
        if (!s.orphaned) count += 1;
    }
    return count;
}

// --- Redist directory ---

// AIL_set_redist_directory may be called more than once per session, from a
// worker thread while the main thread opens a driver and reads the path. The
// compare-then-copy below is a read-modify-write of a fixed buffer, so it is
// serialized; the scan runs outside the lock on a private copy, since
// loadAllAsi does directory I/O and holds the path for the whole scan.

/// MAX_PATH in UTF-16 units, the bound every open under this path shares: the
/// SDK's redist-directory buffer holds no longer a path.
const redist_max_path_units: usize = 260;

/// The stored directory is UTF-8, up to three bytes per UTF-16 unit, so a
/// MAX_PATH path needs this many bytes. A unit-sized buffer would refuse paths
/// Windows opens: 200 CJK characters are 200 units but 600 bytes.
const redist_max_path_bytes: usize = redist_max_path_units * 3;

var redist_directory: [redist_max_path_bytes:0]u8 = @splat(0);
var redist_mutex: std.Io.Mutex = .init;

/// Whether the store below can hold `path`: within the byte buffer and within
/// MAX_PATH in UTF-16 units. A path in the process ANSI code page, not UTF-8
/// (as games on CJK or Cyrillic Windows spell it), has no unit count, so only
/// the byte capacity applies.
fn redistPathFits(path: []const u8) bool {
    if (path.len > redist_directory.len - 1) return false;
    // toWide guards on input byte count vs destination size, so the
    // destination has one unit per byte and the unit count is what's measured.
    var wbuf: [redist_max_path_bytes]u16 = undefined;
    const w = wide.toWide(path, &wbuf) catch |err| switch (err) {
        error.NoSpaceLeft => return false,
        else => return true,
    };
    return w.len < redist_max_path_units;
}

pub fn setRedistDirectory(path: []const u8) void {
    log("Setting redist directory to: {s}\n", .{path});
    // A path too long for MAX_PATH is refused, not cut: the scan below loads
    // and executes .asi/.m3d/.flt images from this directory, and a byte prefix
    // is often another real directory (a parent), moving the plugin search
    // somewhere nobody named. The refusal goes to stderr, like the
    // OPENMILES_DEBUG and TMPDIR reports: such a caller has no reason to have
    // a debug log on.
    if (!redistPathFits(path)) {
        std.debug.print(
            "openmiles: AIL_set_redist_directory: refusing a {d}-byte path (MAX_PATH is {d} UTF-16 units, {d} bytes of UTF-8); the previous directory is kept and no plugins are loaded\n",
            .{ path.len, redist_max_path_units, redist_max_path_bytes },
        );
        return;
    }
    redist_mutex.lockUncancelable(io);
    const unchanged = std.mem.eql(u8, getRedistDirectoryLocked(), path);
    @memcpy(redist_directory[0..path.len], path);
    redist_directory[path.len] = 0;
    redist_mutex.unlock(io);
    // Rescan only on change: the same directory would load a second copy of
    // every .asi into a driver that has them. Below first_plugin_version the
    // directory is recorded but never scanned.
    if (unchanged or mss_version < first_plugin_version) return;
    const driver = lastDigitalDriver() orelse return;
    const scan_path = global_allocator.dupe(u8, path) catch |err| {
        log("setRedistDirectory: cannot copy the path ({any}); '{s}' was not rescanned\n", .{ err, path });
        return;
    };
    defer global_allocator.free(scan_path);
    driver.loadAllAsi(scan_path);
}

pub fn getRedistDirectory() []const u8 {
    redist_mutex.lockUncancelable(io);
    defer redist_mutex.unlock(io);
    return getRedistDirectoryLocked();
}

/// getRedistDirectory with redist_mutex already held.
fn getRedistDirectoryLocked() []const u8 {
    return std.mem.sliceTo(&redist_directory, 0);
}

/// An owned copy of the stored redist directory, taken under the lock; the
/// caller frees it. getRedistDirectory borrows the shared buffer after dropping
/// the lock, so setRedistDirectory may rewrite it underneath: fine to compare
/// or format, but a caller keeping the bytes (a scan over the path, as in
/// openDigitalDriver) needs this.
pub fn getRedistDirectoryCopy(allocator: std.mem.Allocator) ![]u8 {
    redist_mutex.lockUncancelable(io);
    defer redist_mutex.unlock(io);
    return allocator.dupe(u8, getRedistDirectoryLocked());
}

/// NUL-terminated pointer to the stored redist directory, for the char*
/// return of AIL_set_redist_directory. A thread-local snapshot: the pointer must
/// stay stable (the SDK returns its own buffer's address), and a pointer into
/// redist_directory could be read mid-memcpy by setRedistDirectory on another
/// thread.
threadlocal var redist_scratch: [redist_max_path_bytes:0]u8 = @splat(0);

pub fn redistDirectoryZ() [*:0]const u8 {
    redist_mutex.lockUncancelable(io);
    defer redist_mutex.unlock(io);
    const len = @min(getRedistDirectoryLocked().len, redist_scratch.len - 1);
    @memcpy(redist_scratch[0..len], redist_directory[0..len]);
    redist_scratch[len] = 0;
    return &redist_scratch;
}

// --- Preferences ---

// Preference numbers for the MSS 3.x..8.x ABI (mss.h), used only to seed
// that layout's defaults. 9.x renumbered the table; see `preferences` below.
pub const Pref = enum(u32) {
    DIG_RESAMPLING_TOLERANCE = 0,
    DIG_MIXER_CHANNELS = 1,
    DIG_DEFAULT_VOLUME = 2,
    MDI_SERVICE_RATE = 3,
    MDI_SEQUENCES = 4,
    MDI_DEFAULT_VOLUME = 5,
    MDI_QUANT_ADVANCE = 6,
    MDI_ALLOW_LOOP_BRANCHING = 7,
    MDI_DEFAULT_BEND_RANGE = 8,
    MDI_DOUBLE_NOTE_OFF = 9,
    MDI_SYSEX_BUFFER_SIZE = 10,
    DIG_OUTPUT_BUFFER_SIZE = 11,
    AIL_MM_PERIOD = 12,
    DIG_ENABLE_RESAMPLE_FILTER = 31,
    DIG_DECODE_BUFFER_SIZE = 32,
};

/// DIG_MIXER_CHANNELS slot in the MSS 9.x numbering (mss.h renumbered it
/// 1 -> 3 at 9.0; see `preferences` below). Named once so a caller reading
/// the live cap cannot drift onto a neighbouring slot by spelling the
/// number again; the v9 seeding below stays the literal `p[3]` the header
/// gate parses.
pub const pref_dig_mixer_channels_v9: u32 = 3;

pub fn digMixerChannelsSlot() u32 {
    return if (mss_version >= 90) pref_dig_mixer_channels_v9 else @backingInt(Pref.DIG_MIXER_CHANNELS);
}

// Preference *numbers* are ABI (games pass the mss.h constant as an integer
// to AIL_set/get_preference), and MSS 9.0 renumbered the table: 3.x..8.x
// (DIG_MIXER_CHANNELS=1, MDI_DEFAULT_VOLUME=5, N_PREFS=46) vs 9.x
// (DIG_MIXER_CHANNELS=3, MDI_DEFAULT_VOLUME=23, N_PREFS=40). Cutoff verified
// by disassembling init_preferences in the reference DLLs: 6.5h/7.0k/8.0e
// write DEFAULT_DRT(131) and DEFAULT_DOBS(49152) 11 slots apart (indices 0 and
// 11), 9.1d 13 apart (indices 5 and 18). Defaults sit at version-correct slots.
var preferences: [512]i32 = init: {
    var p: [512]i32 = @splat(0);
    if (mss_version >= 90) {
        // MSS 9.x layout + DEFAULT_* values (genericmss.cpp init_preferences).
        p[0] = 1; // AIL_MM_PERIOD (DEFAULT_AMP)
        p[1] = 16; // AIL_TIMERS
        p[2] = 1; // AIL_ENABLE_MMX_SUPPORT
        p[3] = 64; // DIG_MIXER_CHANNELS
        p[4] = 1; // DIG_ENABLE_RESAMPLE_FILTER
        p[5] = 131; // DIG_RESAMPLING_TOLERANCE
        p[6] = 1; // DIG_DS_FRAGMENT_SIZE
        p[7] = 256; // DIG_DS_FRAGMENT_CNT
        p[8] = 48; // DIG_DS_MIX_FRAGMENT_CNT
        p[9] = 32; // DIG_LEVEL_RAMP_SAMPLES
        p[10] = 500; // DIG_MAX_PREDELAY_MS
        p[11] = 1; // DIG_3D_MUTE_AT_MAX
        p[15] = 8192; // DIG_MAX_CHAIN_ELEMENT_SIZE
        p[16] = 100; // DIG_MIN_CHAIN_ELEMENT_TIME
        p[18] = 49152; // DIG_OUTPUT_BUFFER_SIZE
        p[19] = -1; // DIG_PREFERRED_WO_DEVICE (WAVE_MAPPER)
        p[21] = 8; // MDI_SEQUENCES
        p[22] = 120; // MDI_SERVICE_RATE
        p[23] = 127; // MDI_DEFAULT_VOLUME
        p[24] = 1; // MDI_QUANT_ADVANCE
        p[26] = 2; // MDI_DEFAULT_BEND_RANGE
        p[28] = 1536; // MDI_SYSEX_BUFFER_SIZE
        p[29] = 64; // DLS_VOICE_LIMIT
        p[30] = 120; // DLS_TIMEBASE
        p[32] = 1; // DLS_STREAM_BOOTSTRAP
        p[34] = 1; // DLS_ENABLE_FILTERING
        p[35] = 1; // DLS_GM_PASSTHROUGH
        p[36] = 32768; // DLS_ADPCM_TO_ASI_THRESHOLD
    } else {
        // MSS 3.x..8.x layout (Pref enum) + that era's DEFAULT_* values.
        p[@backingInt(Pref.DIG_RESAMPLING_TOLERANCE)] = 131;
        p[@backingInt(Pref.DIG_MIXER_CHANNELS)] = 64;
        p[@backingInt(Pref.DIG_DEFAULT_VOLUME)] = 127;
        p[@backingInt(Pref.MDI_SERVICE_RATE)] = 120;
        p[@backingInt(Pref.MDI_SEQUENCES)] = 8;
        p[@backingInt(Pref.MDI_DEFAULT_VOLUME)] = 127;
        p[@backingInt(Pref.MDI_QUANT_ADVANCE)] = 1;
        p[@backingInt(Pref.MDI_ALLOW_LOOP_BRANCHING)] = 0;
        p[@backingInt(Pref.MDI_DEFAULT_BEND_RANGE)] = 2;
        p[@backingInt(Pref.MDI_DOUBLE_NOTE_OFF)] = 0;
        p[@backingInt(Pref.MDI_SYSEX_BUFFER_SIZE)] = 1536;
        p[@backingInt(Pref.DIG_OUTPUT_BUFFER_SIZE)] = 49152;
        p[@backingInt(Pref.AIL_MM_PERIOD)] = 5;
        p[@backingInt(Pref.DIG_ENABLE_RESAMPLE_FILTER)] = 1;
        p[@backingInt(Pref.DIG_DECODE_BUFFER_SIZE)] = 2048;
    }
    break :init p;
};

pub fn getPreference(number: u32) i32 {
    if (number < preferences.len) return @atomicLoad(i32, &preferences[number], .acquire);
    log("getPreference: {d} is past the {d}-slot table; the read returns 0\n", .{ number, preferences.len });
    return 0;
}

/// Default sample volume (0..127) a fresh or re-initialised HSAMPLE starts
/// at: `DIG_DEFAULT_VOLUME`, whose slot renumbered in 9.x (slot 2 pre-9.0 is
/// another preference there, so 9.x keeps the 127 default). Read live, so
/// `AIL_set_preference(DIG_DEFAULT_VOLUME, v)` before a sample's creation or
/// `AIL_init_sample` changes its starting level, as the SDK seeds it.
pub fn digDefaultVolume() i32 {
    return if (mss_version >= 90) 127 else getPreference(@backingInt(Pref.DIG_DEFAULT_VOLUME));
}

/// Default sequence volume (0..127) a fresh HSEQUENCE starts at: the
/// `MDI_DEFAULT_VOLUME` slot (5 pre-9.0, 23 in 9.x). Read live at sequence
/// creation, so `AIL_set_preference(MDI_DEFAULT_VOLUME, v)` first changes it.
pub fn mdiDefaultVolume() i32 {
    return getPreference(if (mss_version >= 90) 23 else @backingInt(Pref.MDI_DEFAULT_VOLUME));
}

pub fn setPreference(number: u32, value: i32) i32 {
    if (number < preferences.len) {
        // Atomic swap: concurrent setters (audio and game threads both call
        // AIL_set_preference) must not tear the read-then-write into a lost
        // update or a torn order; each caller learns the value it replaced.
        return @atomicRmw(i32, &preferences[number], .Xchg, value, .acq_rel);
    }
    log("setPreference: {d} is past the {d}-slot table; {d} was not stored\n", .{ number, preferences.len, value });
    return 0;
}

/// Atomically add `delta` to a preference slot and return the new value.
/// A caller doing get-then-set(+delta) loses increments under concurrency:
/// two threads read the same value and both store +delta, so one increment
/// vanishes (measured: 16599 of 20000 in the concurrent test before this
/// helper). Preference slots size real allocations (DIG_MIXER_CHANNELS
/// sizes the mixer pool), so a lost update is a stale pool size, not just
/// a wrong counter. Saturating at i32 bounds rather than wrapping.
pub fn addPreference(number: u32, delta: i32) i32 {
    if (number >= preferences.len) {
        log("addPreference: {d} is past the {d}-slot table; {d} was not added\n", .{ number, preferences.len, delta });
        return 0;
    }
    while (true) {
        const cur = @atomicLoad(i32, &preferences[number], .acquire);
        const next: i32 = std.math.add(i32, cur, delta) catch blk: {
            const bound: i32 = if (delta > 0) std.math.maxInt(i32) else std.math.minInt(i32);
            break :blk bound;
        };
        if (@cmpxchgWeak(i32, &preferences[number], cur, next, .acq_rel, .acquire) == null) return next;
    }
}

// --- Volume/pan conversion ---

// Defined in utils/mss_math.zig (a std/build_options leaf) so engine files
// can convert volumes without this hub; re-exported to keep
// `openmiles.mssVolumeToGain` etc. for api/ and the tests.
pub const v6Scale128 = mss_math.v6Scale128;
pub const mssVolumeToGain = mss_math.mssVolumeToGain;
pub const gainToMssVolume = mss_math.gainToMssVolume;

// --- Clock ---

// The clock itself lives in utils/clock.zig (a std/logger leaf) so pure
// engine files (redbook.zig) can read it without importing this hub, which
// imports them back. Re-exported here and used below, so `openmiles.clock`,
// `openmiles.nowNs` and `openmiles.sleep` keep their public spelling for
// api/ and the tests; the startup-time base further down stays here because
// the installs that re-base it are this hub's.
const clock_mod = @import("utils/clock.zig");
pub const Clock = clock_mod.Clock;
pub const clock = &clock_mod.clock;
pub const nowNs = clock_mod.nowNs;
pub const sleep = clock_mod.sleep;

// --- Simulation seed ---

// The PRNG state lives in utils/name_random.zig (a std-only leaf) so
// fs_compat.zig's temp neighbour names draw from it without importing this
// hub, which imports fs_compat back. Same pattern as clock.zig above. The
// virtual-clock installs stay here, beside `useVirtualClock`.
const name_random = @import("utils/name_random.zig");

/// Start a simulated run at a fixed epoch with `seed` as the source for every
/// invented name. The seed and the step sequence together determine the run.
pub fn startSimulation(seed: u64) void {
    name_random.installSeed(seed);
    useVirtualClock(0);
    // The seed is the replay key, and a test runner usually reports only the
    // failure, so this log line is where it survives.
    log("startSimulation: seed=0x{x}\n", .{seed});
}

/// End a simulated run: back to the platform clock and to secure entropy.
pub fn endSimulation() void {
    name_random.clearSeed();
    useRealClock();
}

/// True while a simulation seed is installed.
pub fn isSimulated() bool {
    return name_random.isSeeded();
}

/// Fill `buf` with bytes for a name that must not be predictable: secure
/// entropy in production, the seeded PRNG under a simulation, an error (not a
/// guessable stand-in) when entropy is unavailable.
pub fn randomNameBytes(buf: []u8) !void {
    try name_random.fillRandomNameBytes(buf);
}

// --- Startup time ---

var startup_ns_lo: std.atomic.Value(u32) = .init(0);
var startup_ns_hi: std.atomic.Value(u32) = .init(0);
var startup_ns_seqlock: std.atomic.Value(u32) = .init(0);
var startup_ns_mutex: std.Io.Mutex = .init;
// Atomic: ensureStartupTime's lock-free fast path reads it on every per-frame
// poll, and a plain bool read racing the writers below is a data race. Bool
// does not fit the 32-bit seqlock pair above, so it stays a separate u32.
var startup_ns_ready: std.atomic.Value(bool) = .init(false);

fn loadStartupNs() i64 {
    while (true) {
        const seq1 = startup_ns_seqlock.load(.acquire);
        if (seq1 & 1 != 0) continue;
        const lo = startup_ns_lo.load(.acquire);
        const hi = startup_ns_hi.load(.acquire);
        if (startup_ns_seqlock.load(.acquire) == seq1) {
            const bits: u64 = (@as(u64, hi) << 32) | lo;
            return @bitCast(bits);
        }
    }
}

fn storeStartupNs(value: i64) void {
    _ = startup_ns_seqlock.fetchAdd(1, .acq_rel);
    const bits: u64 = @bitCast(value);
    startup_ns_lo.store(@truncate(bits), .release);
    startup_ns_hi.store(@truncate(bits >> 32), .release);
    _ = startup_ns_seqlock.fetchAdd(1, .release);
}

pub fn ensureStartupTime() void {
    if (startup_ns_ready.load(.acquire)) return;
    startup_ns_mutex.lockUncancelable(io);
    defer startup_ns_mutex.unlock(io);
    if (!startup_ns_ready.load(.acquire)) {
        storeStartupNs(nowNs());
        startup_ns_ready.store(true, .release);
    }
}

/// Install a virtual clock and re-base the elapsed counters on it, so
/// AIL_ms_count and friends read from the simulated epoch, not the process
/// start time.
pub fn useVirtualClock(start_ns: i64) void {
    // Tests and simulation only: the library starts on the real clock and
    // production never calls this. Install before starting a timer, whose
    // thread loop would otherwise spin on a deadline no wall time reaches.
    clock.virtual_mutex.lockUncancelable(io);
    clock.virtual_ns = start_ns;
    clock.virtual_mutex.unlock(io);
    clock.virtual_enabled.store(true, .release);
    startup_ns_mutex.lockUncancelable(io);
    defer startup_ns_mutex.unlock(io);
    storeStartupNs(nowNs());
    startup_ns_ready.store(true, .release);
}

/// Restore the platform clock and drop the elapsed-counter base, so the next
/// count starts from the new clock.
pub fn useRealClock() void {
    // Virtual time is kept, so a test can still read where it left off.
    clock.virtual_enabled.store(false, .release);
    startup_ns_mutex.lockUncancelable(io);
    defer startup_ns_mutex.unlock(io);
    storeStartupNs(0);
    startup_ns_ready.store(false, .release);
}

fn elapsedNs() u64 {
    ensureStartupTime();
    // Seqlock, not a mutex: getMsCount/getUsCount are per-frame polls, and a
    // mutex would cost every call and serialize concurrent pollers. The base
    // changes only on clock install/restore, so a torn pair is retried.
    const base = loadStartupNs();
    // i128: a virtual clock rebased (or a real now just before an install)
    // can put base and now on opposite ends of i64, where the subtraction
    // overflows; clamped below to 0 elapsed in that case.
    const elapsed: i128 = @as(i128, nowNs()) - @as(i128, base);
    return @intCast(@max(@as(i128, 0), elapsed));
}

pub fn getMsCount() u32 {
    return @truncate(elapsedNs() / std.time.ns_per_ms);
}

pub fn getUsCount() u32 {
    return @truncate(elapsedNs() / std.time.ns_per_us);
}

/// 64-bit millisecond/microsecond counters since startup (MSS v9 AIL_*_count64).
pub fn getMsCount64() u64 {
    return elapsedNs() / std.time.ns_per_ms;
}
pub fn getUsCount64() u64 {
    return elapsedNs() / std.time.ns_per_us;
}

// --- Lifecycle functions ---
// Startup/shutdown and driver open/close, shared by the standard API
// (AIL_startup, AIL_open_digital_driver, ...) and the Quick API
// (AIL_quick_startup, AIL_quick_shutdown) without lateral dependencies between
// api/ modules. AIL_quick_shutdown only closes the two drivers; shutdown() also
// releases the timers, providers, and logger.

pub fn startup() void {
    clearLastError();
    if (startup_provider.load(.acquire) != null) return;
    // A retry or a racing second thread rechecks under the lock, finds the
    // published provider and returns without building another.
    startup_mutex.lockUncancelable(io);
    defer startup_mutex.unlock(io);
    if (startup_provider.load(.acquire) != null) return;
    log("startup: ensureStartupTime\n", .{});
    ensureStartupTime();
    log("startup: Provider.init\n", .{});
    const p = Provider.init(global_allocator) catch |err| {
        log("startup: Provider.init FAILED ({any})\n", .{err});
        // AIL_startup returns a use count regardless, so a failed bring-up
        // would look like success with every later provider query answering
        // "absent" unexplained. AIL_last_error is the one channel both startup
        // entry points share.
        setLastError("Failed to initialize the startup provider");
        return;
    };
    log("startup: get_ASI_INTERFACE\n", .{});
    var src = get_ASI_INTERFACE();

    log("startup: registerInterface\n", .{});
    _ = p.registerInterface("ASI codec", @intCast(src.len), &src) catch |err| {
        log("startup: registerInterface FAILED ({any})\n", .{err});
        p.deinit();
        setLastError("Failed to register the built-in ASI codec interface");
        return;
    };
    // Also register the built-in decoder as "ASI stream": games query
    // RIB_enumerate_providers("ASI stream", ...) to decide whether MP3
    // streaming is available. miniaudio decodes MP3, WAV and FLAC natively
    // (no Vorbis backend is compiled in), so no external .asi is required. Not fatal: streaming is a
    // subset of the codec interface above, so the provider is published anyway.
    _ = p.registerInterface("ASI stream", @intCast(src.len), &src) catch |err| {
        log("startup: registerInterface ASI stream FAILED ({any}); streaming formats are unavailable\n", .{err});
        setLastError("Streaming ASI interface unavailable");
    };
    startup_provider.store(p, .release);
    // Scan for external plugins (.asi, .m3d, .flt): games may ship proprietary
    // codecs not yet replaced. They supplement the built-in provider.
    if (mss_version < first_plugin_version) return;
    log("startup: scanning CWD for external plugins\n", .{});
    const n = loadApplicationProviders(".");
    if (n > 0) log("startup: loaded {d} external plugin(s) from CWD\n", .{n});
}

pub fn shutdown() void {
    // Deliberately not under startup_mutex: releaseAllTimers joins the timer
    // threads, and a timer callback may call AIL_startup, so holding the lock
    // across the join would hang shutdown forever (callback waits on the lock,
    // teardown waits on the callback). The remaining window, shutdown racing
    // startup on another thread, leaks nothing: the provider is either already
    // published (freed here) or the startup after teardown is a fresh bring-up,
    // as the racing caller asked.
    //
    // MSS's AIL_shutdown releases everything startup acquired. Timer threads
    // stop first (callbacks may touch the drivers), then MIDI sequences (their
    // voices attach to the digital engine and must stop before it is torn
    // down), then the drivers.
    releaseAllTimers();
    closeAllDrivers();
    // Banks outlive drivers in the registry; drain them too or a caller
    // that never released one leaks it per startup/shutdown cycle.
    soundbank.closeAllBanks();
    // Unpublish the startup provider before freeing it, and empty the
    // application list under the lock, so a concurrent enumeration sees null,
    // not freed memory.
    if (startup_provider.swap(null, .acq_rel)) |p| p.deinit();
    provider_mutex.lockUncancelable(io);
    defer provider_mutex.unlock(io);
    for (global_providers.items) |p| p.deinit();
    global_providers.deinit(global_allocator);
    global_providers = .empty;
    logger.deinit();
}

/// Open the process's one digital driver, or take a reference on the open
/// one. Each open needs its own closeDigitalDriver; the last close frees the
/// device.
pub fn openDigitalDriver(frequency: u32, bits: i32, channels: i32) ?*DigitalDriver {
    clearLastError();
    driver_create_mutex.lockUncancelable(io);
    defer driver_create_mutex.unlock(io);
    if (lastDigitalDriver()) |existing| {
        _ = existing.refs.fetchAdd(1, .monotonic);
        return existing;
    }
    const ch: u32 = if (channels <= 0) 2 else @intCast(channels);
    const driver = DigitalDriver.init(global_allocator, frequency, bits, ch) catch |err| {
        log("openDigitalDriver: DigitalDriver.init failed: {any}\n", .{err});
        setLastError("Failed to initialize digital driver");
        return null;
    };
    // Recorded so the guard above engages on the next open and shutdown
    // reaches this device (else each open builds another miniaudio engine that
    // outlives AIL_shutdown).
    last_digital_driver.store(driver, .release);
    if (mss_version < first_plugin_version) return driver;
    const rd = getRedistDirectoryCopy(global_allocator) catch |err| {
        log("openDigitalDriver: cannot snapshot the redist directory ({any}); no plugins were scanned\n", .{err});
        return driver;
    };
    defer global_allocator.free(rd);
    if (rd.len > 0) driver.loadAllAsi(rd);
    return driver;
}

/// Tear a digital driver down unconditionally; callers have established the
/// handle is live.
fn destroyDigitalDriver(driver: *DigitalDriver) void {
    clearLastDigitalDriver(driver);
    driver.deinit();
}

/// Close one open of the digital driver. Opens are counted
/// (`DigitalDriver.refs`) and the last close frees the device: a game opening
/// through both `AIL_open_digital_driver` and `AIL_waveOutOpen` holds the
/// handle twice, and a first-close teardown would leave the other pointing at
/// an uninitialised engine over freed memory. A handle not in the table is
/// already freed, so the close is reported and dropped. The driver stays in
/// the table until the count reaches zero, so 3D dispatch never classifies a
/// live driver as a Sample3D.
pub fn closeDigitalDriver(driver: *DigitalDriver) void {
    if (!isKnownDriver(driver)) {
        log("closeDigitalDriver: this handle is not an open digital driver; the close is ignored\n", .{});
        return;
    }
    if (driver.refs.fetchSub(1, .acq_rel) != 1) return;
    destroyDigitalDriver(driver);
}

pub fn openMidiDriver() ?*MidiDriver {
    clearLastError();
    // A second open returns the open driver (MidiDriver.init records it); a
    // second driver would hold a second soundfont with no releasable handle.
    // driver_create_mutex stops two threads both passing the "already open"
    // check.
    driver_create_mutex.lockUncancelable(io);
    defer driver_create_mutex.unlock(io);
    if (lastMidiDriver()) |existing| return existing;
    return MidiDriver.init(global_allocator) catch |err| {
        log("openMidiDriver: {any}\n", .{err});
        setLastError("Failed to initialize MIDI driver");
        return null;
    };
}

/// Close the MIDI driver, once: a second close would free the struct,
/// soundfont and table entry again and read stopped sequences through a freed
/// driver. The table entry is claimed first, so a close repeated from two
/// threads, or by both a driver close and a DLS close, tears down once and
/// reports the repeat.
pub fn closeMidiDriver(driver: *MidiDriver) void {
    if (!claimMidiDriverClose(driver)) {
        log("closeMidiDriver: this handle is not an open MIDI driver; the close is ignored\n", .{});
        return;
    }
    destroyMidiDriver(driver);
}

/// Tear a MIDI driver down unconditionally, for callers holding a driver the
/// table no longer names.
fn destroyMidiDriver(driver: *MidiDriver) void {
    clearLastMidiDriver(driver);
    // The driver's sequences keep their table entries, marked orphaned: a
    // release is matched against the entry, so dropping it would make a held
    // handle unclaimable and its release a double free. Every walk skips
    // orphans, so the kept driver address is never compared against a live
    // one and cannot stop a new driver's sequences if the address is reused.
    // The handle stays valid for the game's AIL_release_sequence_handle.
    //
    // Marking happens under the table lock, so a racing release either claims
    // the entry and frees the sequence before the stop below, or sees the
    // orphan and leaves it. The stop runs unlocked: it synchronizes with the
    // audio thread, and holding the table across it blocks every handle
    // operation.
    global_sequences_mutex.lockUncancelable(io);
    const snapshot = global_allocator.dupe(*Sequence, global_sequences.items) catch |err| {
        // Fallback: stop sequences under the lock. Still correct (the engine
        // teardown below stays safe), but the close blocks sequence handle
        // allocation and release for its duration.
        log("closeMidiDriver: cannot snapshot the sequence list ({any}); the driver's sequences are stopped under the lock\n", .{err});
        for (global_sequences.items) |seq| {
            if (seq.driver != driver) continue;
            seq.orphaned = true;
            seq.stopAndUninit();
        }
        global_sequences_mutex.unlock(io);
        driver.deinit();
        return;
    };
    for (global_sequences.items) |seq| {
        if (seq.driver == driver) seq.orphaned = true;
    }
    global_sequences_mutex.unlock(io);
    defer global_allocator.free(snapshot);
    for (snapshot) |seq| {
        if (seq.driver != driver) continue;
        seq.stopAndUninit();
    }
    driver.deinit();
}

// Tests live in test_root.zig (the test build's root module), which imports
// this file as the shared "openmiles" module so tests and the C-ABI api
// wrappers share one set of types.

// Declared past every line docs/THREAT_MODEL.md anchors into this file, so
// adding it moves no anchor.
pub const entryTypeFromWire = rib_mod.entryTypeFromWire;
