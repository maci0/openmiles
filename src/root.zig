//! The `openmiles` module root: everything in the library except the exported
//! C ABI hangs off this file.
//!
//! Layering, outermost first:
//!
//!   main.zig      the DLL root, owns DllMain and the PE export table only
//!   api/*.zig     the AIL_*/Miles*/RIB_* C ABI, one module per SDK area
//!   engine/*.zig  drivers, mixers, codecs, loaders
//!   rib/          the RIB plugin/provider registry
//!   utils/*.zig   leaves: logging, wide strings, fs, dynlib, pure helpers
//!
//! Dependencies point inward from there. `api/` reaches the engine only
//! through the symbols re-exported here, never by importing an `engine/`
//! file directly. `utils/` is a leaf: it imports std and its own siblings,
//! nothing else — so pure engine files that need only a shared limit or a
//! static table (limits.zig, speaker.zig) take it from utils/ by relative
//! import instead of pulling this hub (and its mutable global allocator)
//! into themselves.
//!
//! This file is both the public surface and the home of the process-wide
//! state every layer shares: the allocator, the two error buffers, the custom
//! file-I/O callbacks, and the provider, timer, driver, and sequence
//! registries. The engine modules reach those through `@import("../root.zig")`,
//! so root and engine reference each other at the file level. Keeping the
//! registries in this one hub rather than in `engine/` is what lets a driver
//! module publish to the timer and sequence registries without importing those
//! modules back.
//!
//! Section order below follows that: re-exports, then constants, then the
//! shared state, each under a `// ---` banner.
const std = @import("std");
const builtin = @import("builtin");
const logger = @import("utils/logger.zig");

pub const log = logger.log;
pub const fs_compat = @import("utils/fs_compat.zig");
pub const wide = @import("utils/wide.zig");
pub const removeFirst = @import("utils/list.zig").removeFirst;
pub const removeAt = @import("utils/list.zig").removeAt;
pub const satI32 = @import("utils/saturate.zig").satI32;
pub const satU32 = @import("utils/saturate.zig").satU32;
pub const satU64 = @import("utils/saturate.zig").satU64;
pub const unitToMidi127 = @import("utils/saturate.zig").unitToMidi127;
/// The load-size ceiling, defined in utils/limits.zig so pure engine files
/// can name it without importing this hub; re-exported here (see the old
/// definition site further down, now removed). The speaker tables likewise
/// live as a utils leaf and are re-exported so `openmiles.speaker` keeps
/// its name for api/ and the tests.
pub const max_file_load_bytes: u64 = @import("utils/limits.zig").max_file_load_bytes;
pub const speaker = @import("utils/speaker.zig");

/// Target MSS version (major*10+minor, e.g. 66 = 6.6), selected via -Dmss-version.
pub const mss_version: u16 = @import("build_options").mss_version;
pub const DynLib = @import("utils/dynlib.zig").DynLib;

pub const ma = @import("ma_c");
pub const tsf = @import("tsf_c");

/// Single-threaded Io implementation suitable for sync-primitive and fs usage
/// inside this DLL. The DLL has no `main()` to receive a `std.process.Init`,
/// so we point at the stdlib's preallocated single-threaded instance.
/// Mutex lock/unlock and futex primitives do not require async/concurrent
/// facilities, so this is safe for our use.
pub const io: std.Io = std.Io.Threaded.global_single_threaded.io();

/// Describe a miniaudio result code for the log.
///
/// A bare `ma_result` in a log line is a number an operator cannot act on:
/// -1003 means nothing to anyone who is not holding the miniaudio header, and
/// the log is read precisely when there is no one holding anything. The code
/// stays in the line next to the description so a reader can match it against
/// upstream, and so a result miniaudio has no description for is still visible
/// as something other than an empty string.
pub fn maResultDescription(result: c_int) []const u8 {
    const described = ma.ma_result_description(result);
    if (described == null) return "(no description)";
    const text = std.mem.span(described);
    if (text.len == 0) return "(no description)";
    return text;
}

// --- Engine type re-exports ---

const digital_mod = @import("engine/digital.zig");
pub const DigitalDriver = digital_mod.DigitalDriver;
pub const Sample = digital_mod.Sample;
pub const fireSampleCallback = digital_mod.fireSampleCallback;
pub const loopByteOfFrame = digital_mod.loopByteOfFrame;
pub const coneRadFromDeg = digital_mod.coneRadFromDeg;
pub const satConeRad = digital_mod.satConeRad;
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
pub const QuickStatus = digital_mod.QuickStatus;
pub const SamplePcmFormat = digital_mod.SamplePcmFormat;
pub const FalloffGraphPoint = digital_mod.FalloffGraphPoint;
pub const FalloffKind = digital_mod.FalloffKind;
pub const max_falloff_points = digital_mod.max_falloff_points;
pub const max_system_state_level = digital_mod.max_system_state_level;
pub const max_mixer_buses = digital_mod.max_mixer_buses;
const audio_encoding = @import("engine/audio_encoding.zig");
pub const buildWavFromPcm = audio_encoding.buildWavFromPcm;
pub const buildAdpcmWav = audio_encoding.buildAdpcmWav;
pub const wrapAdpcmInWav = audio_encoding.wrapAdpcmInWav;
pub const ima_step_table = audio_encoding.ima_step_table;
pub const ima_index_table = audio_encoding.ima_index_table;
pub const imaSamplesPerBlock = audio_encoding.imaSamplesPerBlock;
pub const DecodedPcm = audio_encoding.DecodedPcm;
pub const decodeWavToPcm = audio_encoding.decodeWavToPcm;

const midi_mod = @import("engine/midi.zig");
pub const MidiDriver = midi_mod.MidiDriver;
pub const Sequence = midi_mod.Sequence;
pub const MidiStatus = midi_mod.MidiStatus;
pub const locked_channels = &midi_mod.locked_channels;
pub const lockChannel = midi_mod.lockChannel;
pub const releaseChannel = midi_mod.releaseChannel;
pub const releaseAllChannels = midi_mod.releaseAllChannels;

pub const Timer = @import("engine/timer.zig").Timer;
pub const Filter = @import("engine/filter.zig").Filter;
pub const builtin_filter_name = @import("engine/filter.zig").builtin_filter_name;
pub const Input = @import("engine/input.zig").Input;

const redbook_mod = @import("engine/redbook.zig");
pub const Redbook = redbook_mod.Redbook;
pub const RedbookStatus = redbook_mod.RedbookStatus;
pub const redbook_status_error = redbook_mod.redbook_status_error;

const rib_mod = @import("rib/provider.zig");
pub const Provider = rib_mod.Provider;
pub const getCurrentLoadingProvider = rib_mod.getCurrentLoadingProvider;
pub const Interface = rib_mod.Interface;
pub const InterfaceEntry = rib_mod.InterfaceEntry;
pub const RIB_INTERFACE_ENTRY = rib_mod.RIB_INTERFACE_ENTRY;
pub const RIB_ENTRY_TYPE = rib_mod.RIB_ENTRY_TYPE;
pub const HPROVIDER = rib_mod.HPROVIDER;
pub const RIB_alloc_provider_handle_ptr = rib_mod.RIB_alloc_provider_handle_ptr;
pub const RIB_register_interface_ptr = rib_mod.RIB_register_interface_ptr;
pub const RIB_unregister_interface_ptr = rib_mod.RIB_unregister_interface_ptr;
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

pub const deg2rad = std.math.pi / 180.0;

/// MSS_EPSILON, the level/velocity threshold the SDK tests against:
/// a level at or below this is silent, a velocity inside it is at rest.
pub const mss_epsilon: f32 = 0.0001;

/// Clamp to the 0..1 range a gain or pan is specified in, with a non-finite
/// input resolving to 0 rather than to the upper bound: std.math.clamp maps NaN
/// to hi, so a NaN level would otherwise become full volume.
pub fn clampUnit(v: f32) f32 {
    if (!std.math.isFinite(v)) return 0.0;
    return std.math.clamp(v, 0.0, 1.0);
}

/// `clampUnit` with a caller-chosen NaN fallback (0 for volume, 0.5 for pan):
/// std.math.clamp maps NaN to hi, so a NaN level would otherwise become full
/// volume / hard right. Infinite inputs still clamp to the nearer bound.
pub fn clampUnitOr(v: f32, nan_fallback: f32) f32 {
    if (std.math.isNan(v)) return nan_fallback;
    return std.math.clamp(v, 0.0, 1.0);
}

/// Slots in the per-handle user/system data array every AIL_/RIB_*_user_data
/// call indexes. The MSS SDK stores eight per handle, and so do Sample,
/// Sample3D, Sequence and Provider.
pub const user_data_slots: usize = 8;

/// Fold a caller-supplied user/system data slot index into the range
/// `0..user_data_slots`. The index crosses the C ABI, so a game is free to
/// pass one that names no slot; the fold keeps every entry point reading the
/// same array through the same bound instead of each spelling its own.
pub fn userDataIndex(index: i32) usize {
    return @intCast(std.math.clamp(index, 0, @as(i32, @intCast(user_data_slots - 1))));
}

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

// AIL_MAX_FILE_HEADER_SIZE bounds how far AIL_file_type scans for an MPEG frame
// sync (miscutil.cpp clamps the scan length to it). MSS 7.0 doubled it from 4096
// to 8192 — verified by disassembling AIL_file_type in the reference DLLs: 6.5h
// clamps with the immediate 0x1000, while 7.0k and 8.0e use 0x2000. A too-large
// limit can false-positive a non-MPEG file whose junk happens to contain a sync
// pattern past the real cutoff, so the value must match the target version.
pub const max_file_header_size: usize = if (mss_version >= 70) 8192 else 4096;

// MSS 8.0 added a `channel_mask` (U32) field between `channels` and `samples`
// (for multichannel WAVE_FORMAT_EXTENSIBLE data). Confirmed by disassembling
// AIL_API_set_sample_info across the reference DLLs: 8.0e and 9.1d read
// channel_mask at info+0x18 (cmp ~0U), do `channels << 16` for the multichannel
// DIG_F path, and read block_size at info+0x20 — the 10-field/40-byte layout.
// 7.0k has no channel_mask, no multichannel shift, and reads block_size at
// info+0x1c — the 9-field/36-byte layout, matching the 3.x/6.1 headers. So the
// boundary is 8.0, not 9.0.
pub const AILSOUNDINFO = if (mss_version >= 80) extern struct {
    format: i32 = 0,
    data_ptr: ?*const anyopaque = null,
    data_len: u32 = 0,
    rate: u32 = 0,
    bits: i32 = 0,
    channels: i32 = 0,
    channel_mask: u32 = 0,
    samples: u32 = 0,
    block_size: u32 = 0,
    initial_ptr: ?*const anyopaque = null,
} else extern struct {
    format: i32 = 0,
    data_ptr: ?*const anyopaque = null,
    data_len: u32 = 0,
    rate: u32 = 0,
    bits: i32 = 0,
    channels: i32 = 0,
    samples: u32 = 0,
    block_size: u32 = 0,
    initial_ptr: ?*const anyopaque = null,
};

/// ADPCMDATA (mss.h): per-stream IMA ADPCM decode state. Only used here to size
/// AILMIXINFO correctly; UINTa fields are pointer-sized.
pub const ADPCMDATA = extern struct {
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
    // ADPCMDATA sizes the mss_adpcm member of AILMIXINFO, so its layout sets that
    // struct's stride. Lock the mss.h field order (UINTa savesrc/destend/srcend are
    // pointer-sized; the rest U32 + U16[16]).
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
    // AIL_size_processed_digital_audio / AIL_process_digital_audio take an array
    // of AILMIXINFO and stride it by @sizeOf, and they alias an AILSOUNDINFO* over
    // the first source's Info -- so Info MUST be at offset 0 and the field order
    // is ABI. Lock both (a leading-field change would mis-stride every source).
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

// Every name AIL_3D_sample_attribute accepts, so a caller that walks the
// enumeration and reads each attribute finds the whole surface. The list and
// the getter are kept in step by the test that drives every name through it.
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
    "Volume",
    "Status",
    "Loop count",
};

// --- Allocator ---
// Lives here so all modules can reach it via `openmiles` without a
// bidirectional dependency on main.zig.

// Debug builds keep the DebugAllocator (double-free/leak diagnostics, and the
// test suite swaps allocators per test). Every other mode uses the SMP
// allocator: measured ~2.5x faster on small alloc/free pairs in ReleaseFast
// (50ms vs 20ms per 1M pairs) and ~30x in ReleaseSafe, where the debug
// allocator's safety checks and bucket metadata dominate. Nothing ever calls
// deinit on either instance, so no leak report is lost by the swap.
var gpa_instance: std.heap.DebugAllocator(.{}) = .init;
pub var global_allocator: std.mem.Allocator = if (builtin.mode == .debug)
    gpa_instance.allocator()
else
    std.heap.smp_allocator;

// --- Error state ---

// These two buffers are process-wide and every API entry point writes them
// from whichever game thread called, while AIL_last_error / AIL_file_error
// hand the caller a raw pointer into them. A writer that is mid-message and a
// reader would otherwise see a body with no terminator, or two threads'
// messages spliced. Serialized so a reader gets one whole message.
var error_buf_mutex: std.Io.Mutex = .init;

pub var last_error_buf: [256:0]u8 = @splat(0);
pub var last_file_error_buf: [256:0]u8 = @splat(0);
pub fn setLastError(msg: []const u8) void {
    error_buf_mutex.lockUncancelable(io);
    defer error_buf_mutex.unlock(io);
    writeErrorLocked(&last_error_buf, msg);
}

/// Same as `setLastError`, for a message that names the offending value (a
/// file, a sample, a byte count). A message that does not survive the buffer
/// says so rather than leaving a truncated string that reads as the whole error.
pub fn setLastErrorFmt(comptime fmt: []const u8, args: anytype) void {
    error_buf_mutex.lockUncancelable(io);
    defer error_buf_mutex.unlock(io);
    if (std.fmt.bufPrintSentinel(&last_error_buf, fmt, args, 0)) |_| {} else |_| writeErrorLocked(&last_error_buf, "Error message too long");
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
    if (std.fmt.bufPrintSentinel(&last_file_error_buf, fmt, args, 0)) |_| {} else |_| writeErrorLocked(&last_file_error_buf, "Error message too long");
}

/// Copy into one of the two error buffers. Callers hold error_buf_mutex.
fn writeErrorLocked(buf: *[256:0]u8, msg: []const u8) void {
    // Cut on a character boundary, not a byte one: a message naming a file
    // outside ASCII otherwise ends in half a character, and the caller reading
    // it as UTF-8 sees a broken sequence where the tail of the name should be.
    const cut = wide.utf8Prefix(msg, buf.len - 1);
    const len = cut.len;
    @memcpy(buf[0..len], msg[0..len]);
    buf[len] = 0;
}

/// Name a failed open of `path` for `AIL_file_error`.
///
/// Every open failure used to answer "File not found", which sent an operator
/// hunting for a file that was there all along: a permission denial, a name
/// the host rejects, and a path that is a directory all reported absence. The
/// cases a caller can act on are split out; anything unrecognised carries its
/// own name rather than being folded into absence.
pub fn setOpenFileError(err: anyerror, path: []const u8) void {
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

// --- Custom file I/O callbacks ---

// MSS file callbacks (mss.h). FileHandle is a U32 token (4 bytes on x86, same
// width as a pointer). open RETURNS the file length and fills *FileHandle;
// seek takes (handle, offset, type) where type is 0=SET, 1=CUR, 2=END.
pub const SEEK_SET: u32 = 0;
pub const SEEK_CUR: u32 = 1;
pub const SEEK_END: u32 = 2;

pub const FileCallbacks = struct {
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
/// length, so 0 names an unopenable file); an oversized report is capped
/// exactly as the direct path caps it, so a lying or huge stat cannot turn
/// into an allocation — or a caller-buffer write — of arbitrary size.
fn openVfsSized(filename: [*:0]const u8) !VfsOpened {
    const cbs = currentFileCallbacks() orelse return error.NoCallbacks;
    const open_fn = cbs.open orelse return error.NoCallbacks;
    const close_fn = cbs.close orelse return error.NoCallbacks;
    const read_fn = cbs.read orelse return error.NoCallbacks;

    // open returns the file length and writes the handle to the out-param;
    // a 0 length means the file could not be opened.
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

/// If file callbacks are set, open the file via the game's VFS, read it all into
/// a freshly-allocated slice, and close it. The buffer comes from `allocator`
/// and must be freed with it: a caller that hands it to a Sample hands over the
/// free as well, so the two allocators have to be the same one.
pub fn fileCallbackReadAll(allocator: std.mem.Allocator, filename: [*:0]const u8) ![]u8 {
    const opened = try openVfsSized(filename);
    defer opened.close_fn(opened.handle);

    const buf = try allocator.alloc(u8, opened.size);
    errdefer allocator.free(buf);
    const bytes_read = opened.read_fn(opened.handle, buf.ptr, opened.size);
    if (bytes_read != opened.size) return error.ReadFailed;
    return buf;
}

/// If file callbacks are set, open the file via the game's VFS, read it all
/// into a freshly malloc'd buffer, and close it. The buffer is C-owned (free
/// with `std.c.free`), and the read lands in it directly: the allocator-buffer
/// form above would make a caller that hands out a malloc'd copy allocate the
/// whole file twice and memcpy it once per read.
pub fn fileCallbackReadAllMalloc(filename: [*:0]const u8) ![]u8 {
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
/// (the same capacity contract the direct path reads into `dest` under) and
/// close it. Returns the byte count read. No allocation: the buffer is the
/// caller's, so a whole-file read into it costs one read and no copy.
pub fn fileCallbackReadAllInto(filename: [*:0]const u8, dest: [*]u8) !usize {
    const opened = try openVfsSized(filename);
    defer opened.close_fn(opened.handle);

    const bytes_read = opened.read_fn(opened.handle, dest, opened.size);
    if (bytes_read != opened.size) return error.ReadFailed;
    return opened.size;
}

/// `max_file_load_bytes` is defined in utils/limits.zig (re-exported at the
/// top of this file) so pure engine files can name the same ceiling without
/// importing this hub; see that file.
/// Resolve the length `open` reported for the file it just opened on `handle`.
///
/// Some VFS open fine but report length 0 until a seek-to-end names the size,
/// so a 0 result is not yet "not found". Both read paths resolve it the same
/// way; they used to carry a copy each, and the copies drifted into disagreeing
/// about closing the handle on the unresolvable path.
fn resolveVfsSize(cbs: FileCallbacks, reported: u32, handle: u32) u32 {
    if (reported != 0) return reported;
    const seek_fn = cbs.seek orelse return 0;
    const end_pos = seek_fn(handle, 0, SEEK_END);
    if (end_pos <= 0) return 0;
    // Rewinding is the point of the probe: the read that follows starts at
    // the file offset, so a seek back that reports failure (a negative
    // position) means the read would start at end-of-file and deliver
    // nothing. Refusing the size turns that into the callers FileNotFound
    // instead of a silent zero-byte load logged as success.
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
    // A truncated read stops short of the size stat reported, which is the
    // shape of a write that never finished; the length check below rejects it.
    const read_len = fs_compat.readLength(path, buf.len);
    const n = f.readPositionalAll(io, buf[0..read_len], 0) catch |err| {
        log("readWholeFile: cannot read '{s}' ({any})\n", .{ path, err });
        return error.ReadFailed;
    };
    if (n < buf.len) {
        log("readWholeFile: '{s}' ended after {d} of {d} bytes; refusing the truncated image\n", .{ path, n, buf.len });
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
        // With a caller buffer, read straight into it: the temp-then-copy
        // shape allocated the whole file, read into the copy, memcpy'd it
        // into dest and freed it — one allocation and one full copy per call
        // that the caller's own buffer makes unnecessary.
        if (dest) |d| {
            // No allocation on this path, so no OutOfMemory arm: the only
            // failures are the missing file and the short read.
            _ = fileCallbackReadAllInto(filename, @as([*]u8, @ptrCast(@alignCast(d)))) catch |err| {
                setFileError(switch (err) {
                    error.FileNotFound => "File not found",
                    else => "Read failed",
                });
                return null;
            };
            return d;
        }
        // Straight into the malloc'd buffer the caller frees, not through a
        // second whole-file allocation and a memcpy: one allocation and one
        // read per call.
        const buf = fileCallbackReadAllMalloc(filename) catch |err| {
            // Name the real failure mode: a blanket "not found" would send an
            // operator chasing a missing file when the VFS read or its
            // allocation actually failed.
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
    const file_len = file.length(io) catch {
        setFileError("Stat failed");
        return null;
    };
    if (file_len == 0 or file_len > max_file_load_bytes) {
        setFileError("Empty or oversized file");
        return null;
    }
    const size: usize = @intCast(file_len);
    // Through the injected length, so a schedule that models a write that never
    // finished reaches this path as well as readWholeFile's: the read stops
    // short and the tail is zero-filled below, the same shape a real short
    // read has.
    const read_len = fs_compat.readLength(path, size);
    if (dest) |d| {
        const buf: [*]u8 = @ptrCast(@alignCast(d));
        const n = file.readPositionalAll(io, buf[0..read_len], 0) catch {
            setFileError("Read error");
            return null;
        };
        if (n < size) {
            @memset(buf[n..size], 0);
        }
        return d;
    } else {
        const buf: [*]u8 = @ptrCast(std.c.malloc(size) orelse {
            setFileError("Out of memory");
            return null;
        });
        const n = file.readPositionalAll(io, buf[0..read_len], 0) catch {
            std.c.free(buf);
            setFileError("Read error");
            return null;
        };
        if (n < size) {
            @memset(buf[n..size], 0);
        }
        return buf;
    }
}

/// AIL_file_size core: size in bytes via the app's callbacks when set, otherwise
/// from the filesystem. Returns 0 and sets the file error on failure. A
/// partial callback set is a failure too: the app's AIL_file_error is the only
/// signal these calls give, and a silent 0 cannot be told from a zero-length
/// file.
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
        // open returns the file length and fills the handle out-param. From
        // here on the handle may be live, so every path below must close it;
        // returning early before the close leaked one VFS handle per
        // AIL_file_size call on an empty/sizeless file.
        var handle: u32 = 0;
        const size = resolveVfsSize(cbs, open_fn(filename, &handle), handle);
        close_fn(handle);
        if (size == 0) {
            setFileError("File not found");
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
    const file_len = file.length(io) catch {
        setFileError("Stat failed");
        return 0;
    };
    if (file_len == 0) {
        setFileError("Empty file");
        return 0;
    }
    return @intCast(@min(file_len, std.math.maxInt(u32)));
}

// --- Provider state ---

// Atomic for the same reason as last_digital_driver below: AIL_startup and
// AIL_shutdown run on whichever thread calls them, while provider enumeration
// on another thread resolves and dereferences this pointer. A plain optional
// pointer is two words, so a reader could see a non-null tag with a null
// payload. Callers go through startupProvider().
var startup_provider: std.atomic.Value(?*Provider) = .init(null);

// Serializes startup(), which a game drives from whichever thread it happens to
// be on: AIL_startup and AIL_quick_startup both reach it, and a worker thread
// bringing the audio up while the main thread does the same is ordinary. The
// startup is check-then-act on the published provider, and an atomic load/store
// does not make that pair one step: two threads that both read null before
// either stored built two startup providers, and the one that lost the store
// was unreachable from then on, so its interfaces and name stayed allocated for
// the life of the process and shutdown freed only the winner.
//
// The lock is taken *after* the published-provider check, so the re-entrant
// AIL_startup a plugin's RIB_Main may make (the provider is published before
// the scan runs) still returns on the guard rather than deadlocking on a lock
// the same thread already holds. Nothing reached from startup()'s body takes
// this lock, so the nesting order against provider_mutex and the driver locks
// is fixed by that. shutdown() does not take it: see the note on its own
// teardown, where holding it across the timer-thread joins would deadlock.
var startup_mutex: std.Io.Mutex = .init;

pub fn startupProvider() ?*Provider {
    return startup_provider.load(.acquire);
}

// Guarded by provider_mutex. Grown by the plugin scan, read by provider
// enumeration, emptied by shutdown; an append that reallocs frees the buffer a
// concurrent reader is walking, so the slice is never handed out raw.
var global_providers: std.ArrayList(*Provider) = .empty;
var provider_mutex: std.Io.Mutex = .init;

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

/// Whether `path` may be handed to the module loader directly, the gate
/// `RIB_load_provider_library` takes instead of a scan. A scan lists a
/// directory and joins a vetted basename onto it, so separators and `..` in an
/// entry name cannot occur; this entry point takes a whole game-supplied path,
/// so the checks a scan gets for free are spelled out here: a plugin extension
/// on the basename, no `..` segment, no NTFS stream, no DOS device name, and
/// no bare name that the Windows loader would resolve through its search
/// order instead of the directory the caller named. A drive-relative or
/// root-relative path is refused for the same reason a bare name is: it makes
/// the loaded file a function of the process working directory or drive
/// rather than of the path the caller wrote.
///
/// Whether `path` carries a codepoint that makes its components render or
/// resolve as something other than the bytes written (C0/C1 controls, bidi
/// and zero-width format characters, invalid UTF-8) is the shared check below.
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

/// Whether a truncating whole-file write may use `path`. `AIL_file_write` and
/// `AIL_WAV_file_write` create/truncate a caller-named path built from
/// level/save strings, so a name that resolves to something other than the
/// file it appears to name is the same confused-deputy write the `..`
/// refusal already guards: a `..` anywhere, a forbidden codepoint anywhere,
/// or a final component that is a DOS device, an NTFS stream (`name:stream`)
/// in any component, or a component carrying a trailing dot or space the
/// filesystem strips before storing or resolving the next one.
/// An absolute path is accepted: the SDK contract is that the game names
/// where its output goes, and the threat model records the truncating create
/// itself as accepted risk; what is refused is only a spelling whose on-disk
/// target differs from the name a reviewer reads.
pub fn isSafeWritePath(path: []const u8) bool {
    if (path.len == 0) return false;
    if (path[0] == '~') return false;
    // A UNC path ("\\server\share\out.wav", "//server/share/out.wav") names a
    // remote host, not a directory the caller is writing its own output into:
    // a truncating create there overwrites a file on a machine the name only
    // appears to be local to, and the same spelling is refused for a plugin
    // load below for the identical reason.
    if (path.len >= 2 and ((path[0] == '\\' and path[1] == '\\') or (path[0] == '/' and path[1] == '/'))) return false;
    if (std.mem.indexOf(u8, path, "..") != null) return false;
    if (hasForbiddenCodepoint(path)) return false;
    // A colon in any component but the drive prefix opens an NTFS named
    // stream on that component ("sub:stream/out.wav"), and a component
    // ending in a dot or space is stripped by the filesystem before the
    // next one resolves ("dir /out.wav"): the truncating create then lands
    // on a file the written path does not name, in a directory component
    // exactly as in the basename. Mirrors the provider gate below.
    {
        var rest = path;
        if (rest.len >= 2 and rest[1] == ':' and std.ascii.isAlphabetic(rest[0])) rest = rest[2..];
        if (std.mem.indexOfScalar(u8, rest, ':') != null) return false;
        var it = std.mem.splitAny(u8, path, "/\\");
        while (it.next()) |component| {
            if (component.len == 0) continue;
            if (component[component.len - 1] == '.' or component[component.len - 1] == ' ') return false;
        }
    }
    const last_sep = std.mem.lastIndexOfAny(u8, path, "/\\") orelse path.len;
    const base = if (last_sep < path.len) path[last_sep + 1 ..] else path;
    if (base.len == 0) return false;
    const stem_end = std.mem.indexOfScalar(u8, base, '.') orelse base.len;
    if (isDosDeviceName(base[0..stem_end])) return false;
    return true;
}

pub fn isSafeProviderLibraryPath(path: []const u8) bool {
    if (path.len == 0) return false;
    // A "~" first component ("~/plugins/decoder.asi", "~root/plugins/...") is
    // expanded by shells and some path APIs to a home directory this gate
    // never named; under a loader or shell that expands it, the module loaded
    // is not the file the written path spells. No plugin legitimately lives
    // under a tilde component, so refuse it rather than depend on the host
    // not expanding it.
    if (path[0] == '~') return false;
    // Forbidden codepoints anywhere (directory components included, not just
    // the basename `isSafePluginFilename` checks): a U+202E in a directory
    // component reverses the rendered path exactly as one in the basename does.
    if (hasForbiddenCodepoint(path)) return false;
    // A colon in any component but the drive prefix opens an NTFS named
    // stream on that component ("plugins/decoder.asi:evil/m.m3d",
    // "sub:stream/decoder.asi"), so the loader's file is not the file the
    // directory entry names. The basename check alone leaves directory
    // streams open.
    {
        var rest = path;
        if (rest.len >= 2 and rest[1] == ':' and std.ascii.isAlphabetic(rest[0])) rest = rest[2..];
        if (std.mem.indexOfScalar(u8, rest, ':') != null) return false;
    }
    // A UNC path ("\\server\share\decoder.asi", "//server/share/...") is
    // anchored to a remote host the caller did not name in the path's first
    // component; refuse it as the drive-relative and root-relative forms are.
    if (path.len >= 2 and ((path[0] == '\\' and path[1] == '\\') or (path[0] == '/' and path[1] == '/'))) return false;
    // Every directory component: no "." component ("./plugins/..." was refused
    // at the head for the working-directory reason; a later "." is the same
    // spelling with the anchor one component thinner), no empty component
    // except the leading one of a POSIX-absolute path, and no component
    // ending in a dot or space, which the filesystem strips before resolving
    // the next one.
    {
        var it = std.mem.splitAny(u8, path, "/\\");
        var component_index: usize = 0;
        while (it.next()) |component| {
            defer component_index += 1;
            if (component_index == 0 and component.len == 0) continue;
            if (component.len == 0) return false;
            if (std.mem.eql(u8, component, ".")) return false;
            if (component[component.len - 1] == '.' or component[component.len - 1] == ' ') return false;
        }
    }
    // A bare name ("decoder.asi", ".\decoder.asi") is resolved by the OS
    // loader through the DLL search order, so the file loaded need not be the
    // one in the directory the caller meant. Require an anchored path:
    // absolute, or containing a directory separator with a real first
    // component that is not "." or "..".
    const first_sep = std.mem.indexOfAny(u8, path, "/\\") orelse return false;
    const first = path[0..first_sep];
    // An empty first component is a root-relative path ("\decoder.asi",
    // "/decoder.asi"): anchored to a drive the working directory picks, so
    // refused with the bare names. A drive prefix ("C:\...") is anchored.
    const is_drive_prefix = first.len == 2 and first[1] == ':' and std.ascii.isAlphabetic(first[0]);
    const is_root_relative = first.len == 0;
    if (is_root_relative and path.len > 0 and path[0] == '/' and builtin.os.tag != .windows) {
        // A POSIX-absolute path: anchored on every host that has one
        // meaning, so it is not the drive-relative case below.
    } else if (!is_drive_prefix and (is_root_relative or std.mem.eql(u8, first, ".") or std.mem.eql(u8, first, ".."))) return false;
    // A drive-relative path ("C:decoder.asi") hangs off the process's current
    // directory on that drive, so it is not anchored either.
    if (!is_drive_prefix and path.len >= 2 and path[1] == ':' and std.ascii.isAlphabetic(path[0])) return false;
    if (std.mem.indexOf(u8, path, "..") != null) return false;
    // The last component under either separator: std.fs.path.basename splits
    // on the host separator only, so on a POSIX host a Windows path's
    // "basename" is the whole path and its extension check and device-name
    // check both read the wrong string.
    const last_sep = std.mem.lastIndexOfAny(u8, path, "/\\") orelse path.len;
    const base = path[last_sep + 1 ..];
    if (!isPluginExtension(base)) return false;
    if (!isSafePluginFilename(base)) return false;
    return true;
}

pub fn isSafePluginFilename(name: []const u8) bool {
    if (std.mem.indexOf(u8, name, "..") != null) return false;
    if (std.mem.indexOfScalar(u8, name, '/') != null) return false;
    if (std.mem.indexOfScalar(u8, name, '\\') != null) return false;
    // Bidi/format and C0/C1 controls: a name carrying U+202E renders reversed
    // in logs and file dialogs (ext-spoofing), and controls are never valid in
    // a plugin basename. Reject rather than sanitize: the scan loads by
    // joining this exact name.
    if (hasForbiddenCodepoint(name)) return false;
    // A trailing dot or space is stripped by the Windows filesystem before the
    // name is stored, so the entry a scan reads back is not the name the scan
    // listed, and "decoder.asi " names a different file from "decoder.asi".
    if (name.len > 0 and (name[name.len - 1] == '.' or name[name.len - 1] == ' ')) return false;
    // ':' opens a named stream on NTFS ("decoder.asi:payload"), so what the
    // loader opens is not the file the directory entry named.
    if (std.mem.indexOfScalar(u8, name, ':') != null) return false;
    // A DOS device name resolves to the device, not to the file. Under Wine,
    // where the game directory is a POSIX path, "nul.asi" is a real entry that
    // a scan lists and the loader then resolves to the null device.
    const stem_end = std.mem.indexOfScalar(u8, name, '.') orelse name.len;
    if (isDosDeviceName(name[0..stem_end])) return false;
    return true;
}

/// Longest prefix of `stem` that carries no trailing space. The path parser
/// strips trailing spaces and dots from the last component before it decides
/// what the name is, so "con .asi" is opened as the CON device and not as a
/// file called "con ". The stem ends at the first dot, so a dot is not the
/// issue here; the space is.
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
    // COM1-COM9 and LPT1-LPT9 are the numbered devices. COM0 and LPT0 name no
    // device, so a file by that name is an ordinary file on every target.
    if (stem.len != 4) return false;
    if (!std.ascii.startsWithIgnoreCase(stem, "COM") and !std.ascii.startsWithIgnoreCase(stem, "LPT")) return false;
    return stem[3] >= '1' and stem[3] <= '9';
}

/// Owned copies of the plugin file names in `dir_path`, in ascending name
/// order. A directory read hands entries back in whatever order the filesystem
/// stored them, which differs between machines and between runs, so loading
/// and enumerating in read order makes the provider list a function of the
/// filesystem rather than of the directory's contents: a recorded run cannot
/// be replayed provider-for-provider, and two builds of the same game can pick
/// a different provider for the same query. Caller frees each name and the
/// list.
pub fn sortedPluginNames(allocator: std.mem.Allocator, dir_path: []const u8) !std.ArrayList([]u8) {
    var names: std.ArrayList([]u8) = .empty;
    errdefer {
        for (names.items) |n| allocator.free(n);
        names.deinit(allocator);
    }
    var d = try fs_compat.openDir(io, dir_path, .{ .iterate = true });
    defer d.close(io);
    var it = d.iterate();
    // A read error is logged and ends the scan: `catch null` would hide an
    // unreadable directory behind an apparently complete enumeration, and the
    // caller would report a plugin count that silently omits what it never saw.
    while ((it.next(io) catch |err| blk: {
        log("plugin directory scan: read of '{s}' failed, scan stopped ({any})\n", .{ dir_path, err });
        break :blk null;
    })) |entry| {
        if (entry.kind != .file) continue;
        const name = entry.name;
        if (!isPluginExtension(name)) continue;
        if (!isSafePluginFilename(name)) continue;
        // The entry name borrows the iterator's buffer, which is gone once the
        // scan ends, so the sort owns a copy.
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
        // Scoped so the path is released at the end of this entry rather than at
        // the end of the scan: a defer directly in the loop body is scoped to the
        // function, so a directory of N plugins held N path copies at once.
        {
            defer alloc.free(full_path);
            // A second scan of a directory that is already loaded (the game's own
            // RIB_load_application_providers after our startup() already scanned it)
            // must not register the same module twice: the duplicate would answer
            // provider enumeration with the same codecs twice and keep a second
            // copy of the module loaded for as long as the process runs.
            //
            // Both provider lists are searched, not only the application one. A
            // game can set its redist directory and open a driver first, which
            // puts every .asi in that directory in the driver's own list, and
            // only then hand the same directory to RIB_load_application_providers.
            // Checking the application list alone saw an empty one and loaded a
            // second dlopen'd copy of each module, which is the same duplicate
            // this check exists to prevent, in the one order the application
            // check alone missed.
            var resolved_buf: [std.fs.max_path_bytes]u8 = undefined;
            const resolved = fs_compat.maybeResolveCaseInsensitivePath(full_path, &resolved_buf) orelse full_path;
            const owned_providers: []const *Provider = if (lastDigitalDriver()) |drv| drv.providers.items else &.{};
            if (isPluginLoadedAnywhere(owned_providers, resolved)) continue;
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

/// Track a freshly loaded module in the list that owns it, or report that it
/// was not tracked (after unloading it). `owned` is the driver's own list for a
/// module loaded by a driver scan, null for one that belongs to the application
/// list; the two lists stay separate, because only the application list is what
/// RIB_enumerate_providers walks.
///
/// The identity check the scan did before Provider.load is repeated here, under
/// the lock both lists are guarded by: the module is loaded by running the
/// plugin's RIB_Main, which takes arbitrarily long, and a scan of the same
/// directory running alongside this one can register the module in between. The
/// check-then-act pair is the whole dedup, so repeating it outside the lock
/// leaves a second dlopen'd copy of the module in one of the lists, which
/// answers provider enumeration with every codec twice and lives until
/// AIL_shutdown. The redundant copy is unloaded here instead.
///
/// The lists are appended under the lock because a concurrent
/// RIB_enumerate_providers is indexing global_providers while this scan appends.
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
        list.append(p.allocator, p) catch |err| {
            log("plugin load: cannot track loaded plugin '{s}' ({any}); it is unloaded\n", .{ p.source_path orelse "?", err });
            p.deinit();
            return false;
        };
        return true;
    }
    global_providers.append(global_allocator, p) catch |err| {
        log("plugin load: cannot track loaded plugin '{s}' ({any}); it is unloaded\n", .{ p.source_path orelse "?", err });
        p.deinit();
        return false;
    };
    return true;
}

/// Whether `path` is a module one of `providers` was already loaded from, so a
/// rescan of the directory holding it adds no second copy. `path` is the
/// resolved form, which is what Provider.load records, so a differently cased
/// name on Windows is recognised as the same plugin.
pub fn isPluginAlreadyLoaded(providers: []const *Provider, path: []const u8) bool {
    for (providers) |p| {
        if (p.matchesSourcePath(path)) return true;
    }
    return false;
}

/// Whether `path` names a module this process already holds open, in the
/// application list or in `owned` (a driver's own list). A module is one
/// instance per process: both lists live until AIL_shutdown, so a game whose
/// redist directory is the directory startup already scanned would otherwise
/// keep a second dlopen'd copy of every .asi for the life of the process, each
/// with its own codec state. The application list is taken under
/// `provider_mutex` here, as the deleted helper did.
pub fn isPluginLoadedAnywhere(owned: []const *Provider, path: []const u8) bool {
    if (isPluginAlreadyLoaded(owned, path)) return true;
    provider_mutex.lockUncancelable(io);
    defer provider_mutex.unlock(io);
    return isPluginAlreadyLoaded(global_providers.items, path);
}

/// The already-loaded provider for `path`, resolved the way Provider.load
/// records it, or null when this process holds no module from that path.
/// `RIB_load_provider_library` answers a repeat load from here instead of
/// loading a second copy of one module. Taking the answer is an open of the
/// module, so this call takes a file reference on it (`file_refs`): the free
/// that drops the last one unloads it, and a provider this call finds whose
/// last open is already gone is unloaded instead of handed out again.
pub fn findLoadedProviderByPath(path: []const u8) ?*Provider {
    var resolved_buf: [std.fs.max_path_bytes]u8 = undefined;
    const resolved = fs_compat.maybeResolveCaseInsensitivePath(path, &resolved_buf) orelse path;
    provider_mutex.lockUncancelable(io);
    // The driver's own list is read under this lock too (see unpublishProvider),
    // so the answer and the reference it takes are one step: a free on another
    // thread cannot unload the module between the search and `file_refs += 1`.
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

/// Drop one open of a file-loaded provider, reporting whether that was the
/// last one, which is when the module is unloaded and the provider freed.
/// A provider with no file open (`file_refs == 0`: scan-adopted, or already
/// answered by an earlier free) reports true straight away, as
/// `Provider.releaseImage` does for an image provider, so a free of one is
/// the unload the caller asked for. The count is taken under provider_mutex,
/// the same lock `findLoadedProviderByPath` takes its reference under, so a
/// repeat load and a free of one module cannot interleave into a freed copy
/// being handed out.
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

/// Forget `p` before it is freed outside shutdown, which is the state
/// RIB_free_provider_handle leaves: the module is unloaded, so nothing may
/// hand the handle out again. A provider freed that way stayed in the
/// application list and in the published startup slot, so the next
/// RIB_enumerate_providers or RIB_provider_library_handle returned a pointer
/// into freed memory. orderedRemove, not swapRemove: enumeration answers with
/// the first provider holding an interface name, so a free must not reorder
/// the providers around it. shutdown() holds provider_mutex and frees the same
/// providers itself, so it unpublishes them where it stands rather than here.
pub fn unpublishProvider(p: *Provider) void {
    _ = startup_provider.cmpxchgStrong(p, null, .acq_rel, .acquire);
    // A module a driver scan loaded lives only in that driver's own list,
    // which provider_mutex guards (see adoptPlugin), so it leaves there too:
    // freed while still listed, the driver's deinit frees it a second time
    // and a rescan is answered with the freed copy instead of loading afresh.
    // The driver's list is an ownership list, not an enumeration order, so
    // the swapRemove removeFirst uses is safe there. Every live driver is
    // walked, not only the published one: DigitalDriver.init publishes each
    // new driver as the last, so a second direct init leaves the first
    // unpublished yet still tracked with its provider list intact, and a
    // free narrowed to the last driver left that first driver holding the
    // freed pointer for its own deinit to free again. The walk snapshots
    // under driver_table_mutex -- the table closeAllDrivers drains -- then
    // unlinks under provider_mutex, the lock both lists are guarded by, so a
    // driver closing concurrently cannot be mutating its list underneath.
    // driver_table_mutex is released before provider_mutex is taken: the
    // table lock guards only the driver pointers (which deinit unregisters
    // under it), and a driver unregistered after the snapshot is closing,
    // its providers freed by its own deinit, never by this free.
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
        // The snapshot failed: fall back to the published driver, the one
        // every shipped path closes through, rather than skipping the unlink.
        removeFirst(&driver.providers, p);
    }
    for (global_providers.items, 0..) |q, i| {
        if (q == p) {
            _ = global_providers.orderedRemove(i);
            break;
        }
    }
}

// --- Timer state ---

pub var global_timers: std.ArrayList(*Timer) = .empty;
pub var global_timers_mutex: std.Io.Mutex = .init;

// start()/stop() join a timer thread, and that thread is inside a game
// callback free to call AIL_register_timer, which takes global_timers_mutex.
// Holding the lock across the join is a hard deadlock: both threads wait on the
// same mutex. So each of these snapshots the registry under the lock and does
// the per-timer work with it released. A snapshot stays valid because deinit
// unlinks and frees a timer under that same lock. releaseAllTimers is the one
// exception: it detaches the list first and relies on shutdown being single-threaded.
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

/// One period of every running timer's callback, and one period of virtual
/// time forward per timer. Under a virtual clock a started timer has no thread
/// and never fires on its own, so a simulation that called AIL_start_all_timers
/// rather than starting timers one handle at a time has no other way to reach
/// them: this is the stepping counterpart of startAllTimers/stopAllTimers.
/// Does nothing unless a virtual clock is installed.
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
    // deinit, not stop + destroy: a timer that self-stopped inside its own
    // callback still owns an unjoined thread handle, and stop() alone leaves
    // the struct freed while that run loop is unwinding through it.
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

// The "current driver" handles are read by every API entry point and written by
// driver open/close, which a game may drive from a worker thread while its main
// thread is calling into the API. Atomic so a reader never sees a torn
// pointer. Read them through lastDigitalDriver()/lastMidiDriver().
pub var last_digital_driver: std.atomic.Value(?*DigitalDriver) = .init(null);
pub var last_midi_driver: std.atomic.Value(?*MidiDriver) = .init(null);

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

// Serializes the create-if-absent sequence in openDigitalDriver/openMidiDriver
// so two threads calling AIL_open_digital_driver at once cannot both pass the
// "already open" check and build two engines (the loser would be orphaned with
// a live audio thread). Only ever held around create/publish; never around
// deinit. Lock order is this one first, then driver_table_mutex, which driver creation takes both of.
var driver_create_mutex: std.Io.Mutex = .init;

/// Handles of every live digital driver. `isKnownDriver` uses this table to
/// tell a driver handle from a Sample3D handle, so a driver that fails to land
/// in it is misclassified and its handle is written through the wrong layout.
/// The list is grown on demand rather than capped: a fixed cap turned "one game
/// opened N drivers" into memory corruption in a 3D setter. Growth can still
/// fail, and that case is reported rather than logged, because an untracked
/// driver is exactly as unsafe as no driver at all.
/// Guarded by driver_table_mutex: register/unregister run on whichever thread
/// opened or closed the driver, and isKnownDriver is called from every 3D
/// handle-dispatch entry point.
var known_drivers: std.ArrayList(*DigitalDriver) = .empty;

/// Handles of every live MIDI driver, the digital table's counterpart.
/// last_midi_driver names one driver, and every MidiDriver.init takes that slot,
/// so the second device a game opens (AIL_DLS_open, AIL_create_wave_synthesizer)
/// displaces the one it opened first. Shutdown could only reach the slot, so
/// the displaced driver kept its allocation, its soundfont and its sequences for
/// the life of the process. Guarded by the same mutex as the digital table.
var known_midi_drivers: std.ArrayList(*MidiDriver) = .empty;
var driver_table_mutex: std.Io.Mutex = .init;

/// Returns false when the handle could not be tracked. The caller must then
/// tear the driver down instead of publishing it: an untracked handle is
/// misclassified as a Sample3D by the 3D dispatch entry points.
pub fn registerDriver(driver: *DigitalDriver) bool {
    driver_table_mutex.lockUncancelable(io);
    defer driver_table_mutex.unlock(io);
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

/// Take `driver` out of the MIDI table and report whether it was in it.
/// The table entry is the claim token a close needs: it is removed under the
/// same lock that guards the table, so of two closes of one handle only the
/// first finds it. A close of a handle the table does not name is a close of a
/// driver that is already gone, and tearing it down a second time uninitializes
/// an engine and frees a struct the first close released. The digital driver
/// does not claim its closes this way: its opens are counted, so a close is
/// matched against the open count rather than against the table entry.
pub fn claimMidiDriverClose(driver: *MidiDriver) bool {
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

/// Returns false when the handle could not be tracked. The caller must then
/// tear the driver down rather than hand it back: the table is what a close
/// claims, so a device missing from it cannot be closed at all, not even once.
pub fn registerMidiDriver(driver: *MidiDriver) bool {
    driver_table_mutex.lockUncancelable(io);
    defer driver_table_mutex.unlock(io);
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

/// How many MIDI devices are live. Not an SDK surface: the test suite reads it
/// to prove a second device (a DLS open, a wave synthesizer) is closed by the
/// teardown and not only the one the "current driver" slot names.
pub fn liveMidiDriverCount() usize {
    driver_table_mutex.lockUncancelable(io);
    defer driver_table_mutex.unlock(io);
    return known_midi_drivers.items.len;
}

/// Close every device still open, not only the ones the "current driver" slots
/// name. AIL_waveOutOpen, AIL_DLS_open and AIL_create_wave_synthesizer each
/// build a device and take that slot, so a game holding more than one leaves
/// every older one unreachable from shutdown, its engine, soundfont and
/// sequences still running past it.
///
/// Both tables are taken out whole under one lock, so the deinit each close
/// runs (which unregisters) cannot mutate what this walks, and the backing
/// store goes with the drain instead of being retained for the process.
pub fn closeAllDrivers() void {
    driver_table_mutex.lockUncancelable(io);
    var midi_drivers = known_midi_drivers;
    known_midi_drivers = .empty;
    var digital_drivers = known_drivers;
    known_drivers = .empty;
    driver_table_mutex.unlock(io);
    // MIDI first: a sequence's voices are attached to the digital engine and
    // have to be stopped before it is torn down. The tables were drained above,
    // so these go through the teardown directly: a claim would find nothing
    // there and read every one of them as a handle that is already closed.
    for (midi_drivers.items) |m| destroyMidiDriver(m);
    for (digital_drivers.items) |d| destroyDigitalDriver(d);
    midi_drivers.deinit(global_allocator);
    digital_drivers.deinit(global_allocator);
}

/// AIL_serve: the per-frame tick the game drives. The mixer itself runs on the
/// audio thread, so the work here is the part that needs the game's cadence:
/// the sources that asked for automatic 3D dead reckoning advance by the time
/// since the previous serve.
pub fn serveAllDrivers() void {
    // Fast path for the overwhelmingly common case: the current driver is the
    // only live one, so serve it unlocked. AIL_serve is the per-frame tick
    // (see api/digital.zig), called from the game thread on every frame, while
    // register/unregister take driver_table_mutex from driver open/close on
    // any thread: the table walk held that mutex across every driver's serve
    // (a clock read plus a walk of its 3D sources), so each frame paid the
    // lock and each open/close waited out a frame. Here the mutex is held
    // only for the sole-driver check and released before serve runs.
    // Safety: a driver is registered in the table before it is published to
    // the current-driver slot (DigitalDriver.init), and that slot is cleared
    // (destroyDigitalDriver) before deinit unregisters it, so a driver read
    // from the slot is live at the read; if a second driver has since been
    // registered the check misses and the locked walk below covers both. A
    // driver opened after the load is served from the next frame, exactly as
    // a table walk that ran just before its registration would have missed
    // it. With no driver, or more than one, fall back to the table walk.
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

/// The opened filter registered against `prov`, if any driver still
/// holds one. AIL_filter_property keys on the provider handle
/// AIL_open_filter was given (the SDK's HPROVIDER first argument), so it
/// resolves through here rather than casting the handle to a Filter:
/// nothing records an opened filter behind its provider except the
/// driver's filter list, which is where Filter.init appended it.
pub fn filterForProvider(prov: *Provider) ?*Filter {
    driver_table_mutex.lockUncancelable(io);
    defer driver_table_mutex.unlock(io);
    for (known_drivers.items) |d| {
        for (d.filters.items) |f| {
            if (f.provider == prov) return f;
        }
    }
    return null;
}

pub fn isKnownDriver(ptr: *anyopaque) bool {
    // Fast path: the current driver is always in the table (it is registered
    // before it is published, and unregisterDriver runs after
    // clearLastDigitalDriver), so the per-frame 3D setters can dispatch on an
    // atomic load instead of taking the table mutex and walking it.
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

/// Returns false when the sequence could not be tracked. The caller must then
/// tear the sequence down instead of handing it back: an untracked sequence is
/// skipped by closeMidiDriver, so its sound stays attached to an engine that is
/// about to be uninitialized, and its handle cannot be released at all.
pub fn registerSequence(seq: *Sequence) bool {
    global_sequences_mutex.lockUncancelable(io);
    defer global_sequences_mutex.unlock(io);
    global_sequences.append(global_allocator, seq) catch |err| {
        log("registerSequence: sequence table allocation failed ({any}); this handle cannot be tracked\n", .{err});
        return false;
    };
    return true;
}

/// Take `seq` out of the tracked table and report whether it was in it. The
/// table entry is the ledger of handles that have not been released yet: a
/// release claims the entry under the lock, so two releases of one handle, from
/// one thread or from two, free it once, and a handle the table does not name
/// is one whose memory is already gone.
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

/// How many sequences are tracked, playing or not, and how many of those name a
/// live driver. Not an SDK surface: the test suite reads them to prove a driver
/// close orphaned its sequences rather than dropping the entries its releases
/// are matched against. An orphaned handle stays tracked until the game releases
/// it, so `total` counts a handle the game still holds.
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

// AIL_set_redist_directory is documented as callable more than once per
// session, and a game may drive it from a worker thread while its main thread
// opens a driver and reads the same path. The compare-then-copy below is one
// read-modify-write of a fixed buffer, so it is serialized; the scan itself
// runs outside the lock on a private copy, since loadAllAsi does directory I/O
// and the caller holds the path for the whole scan.

/// MAX_PATH in UTF-16 units, the bound every open below this path shares: the
/// SDK's redist-directory buffer holds a path that long and no longer.
const redist_max_path_units: usize = 260;

/// The stored directory is UTF-8, and one UTF-16 unit spells up to three UTF-8
/// bytes, so a path MAX_PATH holds in units needs this many bytes. A buffer
/// sized in units instead refuses a path Windows opens: 200 CJK characters are
/// 200 units and 600 bytes, and the 256 bytes this used to allow turned that
/// into a "path too long" report with the previous directory kept and no
/// plugin loaded, for a path half the limit long.
const redist_max_path_bytes: usize = redist_max_path_units * 3;

var redist_directory: [redist_max_path_bytes:0]u8 = @splat(0);
var redist_mutex: std.Io.Mutex = .init;

/// Whether `path` is one the store below can hold: inside the byte buffer, and
/// inside MAX_PATH as Windows states it, in UTF-16 units. A path in the process
/// ANSI code page rather than UTF-8 (a game on a CJK or Cyrillic Windows spells
/// its directory that way) has no unit count available, so the byte capacity is
/// all there is to measure it against, and the path is not refused for a length
/// nothing can be measured in.
fn redistPathFits(path: []const u8) bool {
    if (path.len > redist_directory.len - 1) return false;
    // toWide's own guard compares the input's byte count against the
    // destination, so the destination is sized one unit per byte here and the
    // unit count is what gets measured.
    var wbuf: [redist_max_path_bytes]u16 = undefined;
    const w = wide.toWide(path, &wbuf) catch |err| switch (err) {
        error.NoSpaceLeft => return false,
        else => return true,
    };
    return w.len < redist_max_path_units;
}

pub fn setRedistDirectory(path: []const u8) void {
    log("Setting redist directory to: {s}\n", .{path});
    // A path too long for MAX_PATH is refused, not cut. What is stored here is
    // the directory the scan below loads and executes .asi/.m3d/.flt images
    // from, and a byte prefix of a long path is very often a different real
    // directory, most obviously a parent of the intended one, so storing the
    // prefix would move the plugin search somewhere the game and the operator
    // never named. The refusal goes to stderr, where the OPENMILES_DEBUG and
    // TMPDIR reports go as well: a caller with a too-long path has no reason to
    // have a debug log turned on.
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
    // The same directory set again is the same set of plugins: rescanning it
    // would load a second copy of every .asi into a driver that already has
    // them, so the reload only happens when the directory actually changed.
    if (unchanged) return;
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

/// An owned copy of the stored redist directory, taken under the lock. The
/// caller frees it.
///
/// getRedistDirectory borrows the shared buffer and drops the lock before
/// handing it back, so a caller that keeps the bytes (a scan walking the path
/// for its whole run, the way openDigitalDriver does) reads them while
/// setRedistDirectory may be rewriting them under it. A caller that only
/// compares or formats the value can use the borrowing form; one that holds on
/// to it needs this.
pub fn getRedistDirectoryCopy(allocator: std.mem.Allocator) ![]u8 {
    redist_mutex.lockUncancelable(io);
    defer redist_mutex.unlock(io);
    return allocator.dupe(u8, getRedistDirectoryLocked());
}

/// NUL-terminated pointer to the stored redist directory, for the char* return
/// of AIL_set_redist_directory. A snapshot in thread-local storage: the
/// returned pointer has to stay stable (the SDK hands back the address of its
/// own buffer), and redist_directory itself is rewritten by setRedistDirectory
/// on whatever thread calls it, so a pointer into it would be read while
/// another thread was mid-memcpy.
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

// Preference numbers for the MSS 3.x..8.x ABI (mss.h). 9.x renumbered the whole
// table; see the version switch in `preferences` below. This enum is the old
// layout and is used only to seed the old-layout defaults.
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

// The preference *numbers* are part of the ABI (games pass the mss.h constant as
// an integer to AIL_set/get_preference). MSS 9.0 renumbered the entire table:
// 3.x..8.x share one layout (DIG_MIXER_CHANNELS=1, MDI_DEFAULT_VOLUME=5, N_PREFS
// =46), while 9.x uses another (DIG_MIXER_CHANNELS=3, MDI_DEFAULT_VOLUME=23,
// N_PREFS=40). The cutoff is verified by disassembling init_preferences in the
// reference DLLs: 6.5h/7.0k/8.0e write DEFAULT_DRT(131) and DEFAULT_DOBS(49152)
// 11 slots apart (old: indices 0 and 11), 9.1d writes them 13 slots apart (new:
// indices 5 and 18). So the defaults must sit at version-correct slots.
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
        p[@intFromEnum(Pref.DIG_RESAMPLING_TOLERANCE)] = 131;
        p[@intFromEnum(Pref.DIG_MIXER_CHANNELS)] = 64;
        p[@intFromEnum(Pref.DIG_DEFAULT_VOLUME)] = 127;
        p[@intFromEnum(Pref.MDI_SERVICE_RATE)] = 120;
        p[@intFromEnum(Pref.MDI_SEQUENCES)] = 8;
        p[@intFromEnum(Pref.MDI_DEFAULT_VOLUME)] = 127;
        p[@intFromEnum(Pref.MDI_QUANT_ADVANCE)] = 1;
        p[@intFromEnum(Pref.MDI_ALLOW_LOOP_BRANCHING)] = 0;
        p[@intFromEnum(Pref.MDI_DEFAULT_BEND_RANGE)] = 2;
        p[@intFromEnum(Pref.MDI_DOUBLE_NOTE_OFF)] = 0;
        p[@intFromEnum(Pref.MDI_SYSEX_BUFFER_SIZE)] = 1536;
        p[@intFromEnum(Pref.DIG_OUTPUT_BUFFER_SIZE)] = 49152;
        p[@intFromEnum(Pref.AIL_MM_PERIOD)] = 5;
        p[@intFromEnum(Pref.DIG_ENABLE_RESAMPLE_FILTER)] = 1;
        p[@intFromEnum(Pref.DIG_DECODE_BUFFER_SIZE)] = 2048;
    }
    break :init p;
};

pub fn getPreference(number: u32) i32 {
    if (number < preferences.len) return preferences[number];
    log("getPreference: {d} is past the {d}-slot table; the read returns 0\n", .{ number, preferences.len });
    return 0;
}

pub fn setPreference(number: u32, value: i32) i32 {
    if (number < preferences.len) {
        const old = preferences[number];
        preferences[number] = value;
        return old;
    }
    log("setPreference: {d} is past the {d}-slot table; {d} was not stored\n", .{ number, preferences.len, value });
    return 0;
}

// --- Volume/pan conversion ---

/// Convert an MSS 0-127 volume value to a linear gain (0.0-1.0) using a
/// perceptual curve that approximates the original Miles Sound System
/// attenuation behavior (~60 dB dynamic range).
///
/// The original MSS library used a heavily weighted scale where low values
/// (e.g., 30/127) produced dramatic attenuation. The curve `(v/127)^(10/6)`
/// matches `AIL_API_set_sample_volume_pan` (0.5 → −10 dB): value 30 → gain
/// ~0.090 (vs linear ~0.236). See `volume_to_gain_table`.
/// Miles 6.0/6.1 (before 6.5) work their integer volumes in 0..128: a 0..127
/// sample or master volume v is scaled to v * 128 / 127, rounded down, and a
/// sample's level is (sample * master) >> 7, over 128 -- measured from the
/// real Miles 6.0i mss32.dll, every case within 0.01 dB. So a quiet sample
/// under a master volume below full loses its fraction: with the master at
/// 88, a sample at volume 1 is silent and one at 2 is a full 6 dB down.
pub fn v6Scale128(value: i32) i32 {
    return @divTrunc(std.math.clamp(value, 0, 127) * 128, 127);
}

pub fn mssVolumeToGain(value: i32) f32 {
    if (value <= 0) return 0.0;
    if (value >= 127) return 1.0;
    return volume_to_gain_table[@intCast(value)];
}

/// Inverse of mssVolumeToGain: convert a linear gain back to MSS 0-127.
/// Binary-searches the precomputed gain table, then picks the nearest neighbor.
pub fn gainToMssVolume(gain: f32) i32 {
    if (std.math.isNan(gain)) return 0; // otherwise the search below converges on 127
    if (gain <= 0.0) return 0;
    if (gain >= 1.0) return 127;
    var lo: i32 = 1;
    var hi: i32 = 126;
    while (lo <= hi) {
        const mid = lo + @divTrunc(hi - lo, 2);
        const mid_gain = volume_to_gain_table[@intCast(mid)];
        if (gain < mid_gain) {
            hi = mid - 1;
        } else {
            lo = mid + 1;
        }
    }
    // gain below table[1]: the only neighbors left are 0 (silence) and 1, so
    // compare against their midpoint instead of returning 1 unconditionally
    // (a master gain of 1e-6 is nearer to 0).
    if (hi <= 0) return if (gain <= volume_to_gain_table[1] * 0.5) 0 else 1;
    const lo_clamped: usize = @intCast(@min(lo, 127));
    const g_lo = volume_to_gain_table[@intCast(hi)];
    const g_hi = volume_to_gain_table[lo_clamped];
    return if (gain - g_lo <= g_hi - gain) hi else @intCast(lo_clamped);
}

// Miles 6.0/6.1's integer 0..127 sample volume is linear in amplitude,
// gain = volume / 127, as measured from the real Miles 6.0i mss32.dll (a
// 440 Hz tone played through it at each volume and recorded): 64 is -6.0 dB,
// 32 -12.0, 4 -30.0, where v^(10/6) gives -10, -20 and -50. With the steeper
// curve every quiet sound in a Miles 6 game (a distant speaker, which the
// game attenuates by lowering the volume) came out far too quiet.
const volume_to_gain_table: [128]f32 = blk: {
    @setEvalBranchQuota(200000);
    var table: [128]f32 = undefined;
    table[0] = 0.0;
    for (1..128) |i| {
        const n: f64 = @as(f64, @floatFromInt(i)) / 127.0;
        if (mss_version < 65) {
            table[i] = @floatCast(n);
        } else {
            // MSS volume curve: gain = volume^(10/6) (0.5 -> -10 dB), per
            // AIL_API_set_sample_volume_pan in wavefile.cpp. (Was volume^3 = -18 dB.)
            table[i] = @floatCast(std.math.pow(f64, n, 10.0 / 6.0));
        }
    }
    break :blk table;
};

// --- Clock ---

/// The library's only source of monotonic time. Every deadline, period, and
/// elapsed-counter read goes through here, so a test or simulation can install
/// a virtual clock and get the same run back from the same step sequence.
pub const Clock = struct {
    // A mutex, not an atomic: the 32-bit target has no 64-bit atomics, and
    // virtual time is only read while a virtual clock is installed.
    virtual_ns: i64 = 0,
    virtual_mutex: std.Io.Mutex = .init,
    virtual_enabled: std.atomic.Value(bool) = .init(false),

    pub fn isVirtual(self: *const Clock) bool {
        return self.virtual_enabled.load(.acquire);
    }

    /// Replace the platform clock with one the caller drives. Tests and
    /// simulation only: the library always starts on the real clock, and
    /// production code never calls this. Install before starting a timer,
    /// whose thread loop would otherwise spin on a deadline no wall time
    /// reaches.
    pub fn installVirtual(self: *Clock, start_ns: i64) void {
        self.virtual_mutex.lockUncancelable(io);
        self.virtual_ns = start_ns;
        self.virtual_mutex.unlock(io);
        self.virtual_enabled.store(true, .release);
    }

    /// Back to the platform clock. Virtual time is kept, not discarded, so a
    /// test that restores the clock can still read where it left off.
    pub fn restoreReal(self: *Clock) void {
        self.virtual_enabled.store(false, .release);
    }

    /// Move virtual time forward by `ns`. Never moves it backwards: a negative
    /// step would push `nowNs` below the epoch, where every elapsed counter
    /// clamps to 0 and a rewound run reads as a stalled one.
    pub fn advance(self: *Clock, ns: i64) void {
        self.virtual_mutex.lockUncancelable(io);
        self.virtual_ns += @max(0, ns);
        self.virtual_mutex.unlock(io);
    }

    pub fn nowNs(self: *Clock) i64 {
        if (self.isVirtual()) {
            self.virtual_mutex.lockUncancelable(io);
            defer self.virtual_mutex.unlock(io);
            return self.virtual_ns;
        }
        return @intCast(std.Io.Timestamp.now(io, .awake).nanoseconds);
    }

    /// Wait `dur`. Under a virtual clock this moves virtual time instead of
    /// blocking, so a simulated run costs no wall time and its durations are
    /// exact rather than "at least".
    pub fn sleep(self: *Clock, dur: std.Io.Duration) void {
        if (self.isVirtual()) {
            self.advance(@intCast(@max(0, dur.nanoseconds)));
            return;
        }
        // A refused sleep returns at once, so a caller looping on this one (the
        // timer run loop is the production caller) spins a core instead of
        // waiting. There is nothing to fall back on: the only other way to wait
        // is a busy loop, which is the failure being reported. Say it once, then
        // stop saying it: a run loop that logs per iteration would drown the
        // thread that has to keep making progress.
        io.sleep(dur, .awake) catch |err| {
            if (!sleep_reported) {
                sleep_reported = true;
                log("Clock.sleep: the platform refused a {d} ns wait ({any}); the caller is spinning until it can wait again\n", .{ dur.nanoseconds, err });
            }
        };
    }

    /// Set once the first refused platform sleep has been reported, so a caller
    /// looping on sleep logs the condition once rather than every pass.
    var sleep_reported: bool = false;
};

pub var clock: Clock = .{};

/// Nanoseconds on the library clock. Virtual when a test or simulation has
/// installed one.
pub fn nowNs() i64 {
    return clock.nowNs();
}

/// Wait `dur` on the library clock; see `Clock.sleep`.
pub fn sleep(dur: std.Io.Duration) void {
    clock.sleep(dur);
}

// --- Simulation seed ---

// The library's only source of run-to-run randomness that reaches observable
// output: the name an ASI provider image is written under. A run that reads
// its own bytes back cannot be replayed byte-for-byte while that name comes
// from OS entropy, so the seed is the second half of what a simulated run
// needs (the virtual clock is the first). Unseeded, the draw is secure
// entropy and the name stays unguessable; seeded, it is a PRNG sequence, so
// only a simulation ever gets a predictable name out of here.
var sim_prng: ?std.Random.DefaultPrng = null;
var sim_prng_mutex: std.Io.Mutex = .init;

/// Start a simulated run at a fixed epoch with `seed` as the source for every
/// invented name. The seed and the step sequence together determine the run.
pub fn startSimulation(seed: u64) void {
    sim_prng_mutex.lockUncancelable(io);
    sim_prng = std.Random.DefaultPrng.init(seed);
    sim_prng_mutex.unlock(io);
    useVirtualClock(0);
    // The seed is the run's replay key, and the caller is usually a test
    // runner that only reports the failure, so the log line is the one place
    // it survives to the report. A run whose seed was never written down
    // cannot be replayed.
    log("startSimulation: seed=0x{x}\n", .{seed});
}

/// End a simulated run: back to the platform clock and to secure entropy.
pub fn endSimulation() void {
    sim_prng_mutex.lockUncancelable(io);
    sim_prng = null;
    sim_prng_mutex.unlock(io);
    useRealClock();
}

/// True while a simulation seed is installed.
pub fn isSimulated() bool {
    sim_prng_mutex.lockUncancelable(io);
    defer sim_prng_mutex.unlock(io);
    return sim_prng != null;
}

/// Fill `buf` with bytes for a name that must not be predictable. Secure
/// entropy in production, the seeded PRNG under a simulation, and an error
/// rather than a guessable stand-in when entropy is unavailable.
pub fn randomNameBytes(buf: []u8) !void {
    sim_prng_mutex.lockUncancelable(io);
    if (sim_prng) |*prng| {
        prng.random().bytes(buf);
        sim_prng_mutex.unlock(io);
        return;
    }
    sim_prng_mutex.unlock(io);
    try io.randomSecure(buf);
}

// --- Startup time ---

var startup_ns_lo: std.atomic.Value(u32) = .init(0);
var startup_ns_hi: std.atomic.Value(u32) = .init(0);
var startup_ns_seqlock: std.atomic.Value(u32) = .init(0);
var startup_ns_mutex: std.Io.Mutex = .init;
var startup_ns_ready: bool = false;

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
    if (@atomicLoad(bool, &startup_ns_ready, .acquire)) return;
    startup_ns_mutex.lockUncancelable(io);
    defer startup_ns_mutex.unlock(io);
    if (!startup_ns_ready) {
        storeStartupNs(nowNs());
        @atomicStore(bool, &startup_ns_ready, true, .release);
    }
}

/// Install a virtual clock and re-base the elapsed counters on it, so
/// AIL_ms_count and friends read from the simulated epoch rather than from
/// the wall time the process happened to start at.
pub fn useVirtualClock(start_ns: i64) void {
    clock.installVirtual(start_ns);
    startup_ns_mutex.lockUncancelable(io);
    defer startup_ns_mutex.unlock(io);
    storeStartupNs(nowNs());
    @atomicStore(bool, &startup_ns_ready, true, .release);
}

/// Restore the platform clock and drop the elapsed-counter base, so the next
/// count starts from the new clock.
pub fn useRealClock() void {
    clock.restoreReal();
    startup_ns_mutex.lockUncancelable(io);
    defer startup_ns_mutex.unlock(io);
    storeStartupNs(0);
    @atomicStore(bool, &startup_ns_ready, false, .release);
}

fn elapsedNs() u64 {
    ensureStartupTime();
    // Seqlock snapshot, not a mutex: getMsCount/getUsCount are per-frame
    // polls, and locking here paid an uncontended mutex on every call plus
    // serialized concurrent pollers. The base changes only when a clock is
    // installed or restored, so a torn pair is retried rather than locked.
    const base = loadStartupNs();
    return @intCast(@max(0, nowNs() - base));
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
// These encapsulate the startup/shutdown and driver open/close sequences so that
// both the standard API (AIL_startup, AIL_open_digital_driver, …) and the Quick
// API (AIL_quick_startup, AIL_quick_shutdown) share the same code path without
// lateral dependencies between api/ modules. AIL_quick_shutdown only closes the two drivers; shutdown() also releases the timers, providers, and logger.

pub fn startup() void {
    clearLastError();
    if (startup_provider.load(.acquire) != null) return;
    // Second execution of the same startup, whether it is a retry on the same
    // thread or a second thread racing the first: the check above runs again
    // under the lock, so the loser finds the published provider and returns
    // without building a second one.
    startup_mutex.lockUncancelable(io);
    defer startup_mutex.unlock(io);
    if (startup_provider.load(.acquire) != null) return;
    log("startup: ensureStartupTime\n", .{});
    ensureStartupTime();
    log("startup: Provider.init\n", .{});
    const p = Provider.init(global_allocator) catch |err| {
        log("startup: Provider.init FAILED ({any})\n", .{err});
        // AIL_startup returns a use count whatever this did, so a bring-up that
        // never happened would look like a success and every later provider
        // query would answer "absent" with nothing saying why. AIL_last_error is
        // the one channel both startup entry points share.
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
    // Also register the same built-in decoder under "ASI stream" — games
    // query RIB_enumerate_providers("ASI stream", ...) to decide whether
    // MP3/OGG streaming is available.  The built-in miniaudio decoder
    // handles MP3, OGG, WAV and FLAC natively, so no external .asi plugins
    // are required. Not fatal: streaming is a subset of what the codec
    // interface above already serves, so the provider is published either way.
    _ = p.registerInterface("ASI stream", @intCast(src.len), &src) catch |err| {
        log("startup: registerInterface ASI stream FAILED ({any}); streaming formats are unavailable\n", .{err});
        setLastError("Streaming ASI interface unavailable");
    };
    startup_provider.store(p, .release);
    // Scan for external plugins (.asi, .m3d, .flt) — games may ship
    // proprietary codecs that we don't replace yet. These supplement (not
    // replace) the built-in provider.
    log("startup: scanning CWD for external plugins\n", .{});
    const n = loadApplicationProviders(".");
    if (n > 0) log("startup: loaded {d} external plugin(s) from CWD\n", .{n});
}

pub fn shutdown() void {
    // Deliberately not under startup_mutex, unlike startup(): the first thing
    // this does is releaseAllTimers, which joins the timer threads, and a timer
    // callback is free to call AIL_startup. Holding the lock across that join
    // puts the two threads on opposite sides of it (the callback waits for the
    // lock the teardown holds, the teardown waits for the callback to return)
    // and a game that starts up from a timer callback would hang its shutdown
    // forever. A shutdown racing a startup on another thread is the narrower
    // window this leaves, and it costs no memory: the startup's provider is
    // either already published (and so freed here) or the teardown wins and the
    // startup is a fresh bring-up, which is what a caller that raced them asked
    // for.
    //
    // MSS's AIL_shutdown releases everything startup acquired. Timer threads
    // stop first (their callbacks may touch the drivers), then MIDI sequences
    // (their voices are attached to the digital engine and must be stopped
    // before it is torn down), then the drivers themselves.
    releaseAllTimers();
    closeAllDrivers();
    // The startup provider is unpublished before it is freed, and the
    // application list is emptied under the lock, so a thread enumerating
    // providers on another sees a null pointer instead of one into freed
    // memory.
    if (startup_provider.swap(null, .acq_rel)) |p| p.deinit();
    provider_mutex.lockUncancelable(io);
    defer provider_mutex.unlock(io);
    for (global_providers.items) |p| p.deinit();
    global_providers.deinit(global_allocator);
    global_providers = .empty;
    logger.deinit();
}

/// Opens the one digital driver for the process, or takes a reference on the
/// one already open. Opens are counted, so every one of them needs its own
/// closeDigitalDriver; the device goes away with the last one.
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
    // Recorded so the guard above engages on the second open and so shutdown
    // reaches this device; without it every AIL_open_digital_driver built
    // another miniaudio engine and left it running past AIL_shutdown.
    last_digital_driver.store(driver, .release);
    const rd = getRedistDirectoryCopy(global_allocator) catch |err| {
        log("openDigitalDriver: cannot snapshot the redist directory ({any}); no plugins were scanned\n", .{err});
        return driver;
    };
    defer global_allocator.free(rd);
    if (rd.len > 0) driver.loadAllAsi(rd);
    return driver;
}

/// Tear a digital driver down. The unconditional body; every caller has
/// already established that the handle is live.
pub fn destroyDigitalDriver(driver: *DigitalDriver) void {
    clearLastDigitalDriver(driver);
    driver.deinit();
}

/// Close one open of the digital driver. Opens are counted (see
/// `DigitalDriver.refs`), so the device goes away with the last close rather
/// than the first: a game that opened through both `AIL_open_digital_driver`
/// and `AIL_waveOutOpen` holds the same handle twice, and tearing it down on
/// the first close would leave the other open pointing at an uninitialised
/// engine over freed memory. A handle the table does not name is not a close
/// of an open driver but a close of memory that is already gone, so it is
/// reported and dropped. The driver stays in the table until the last close
/// takes the open count to zero, so a live driver is never classified as a
/// Sample3D by the 3D dispatch entry points.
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
    // Opening twice hands back the driver already open (MidiDriver.init records
    // it); a second driver would take a second soundfont with no handle the
    // caller could release. Under driver_create_mutex so two threads cannot
    // both pass the "already open" check and build two drivers.
    driver_create_mutex.lockUncancelable(io);
    defer driver_create_mutex.unlock(io);
    if (lastMidiDriver()) |existing| return existing;
    return MidiDriver.init(global_allocator) catch |err| {
        log("openMidiDriver: {any}\n", .{err});
        setLastError("Failed to initialize MIDI driver");
        return null;
    };
}

/// Close the MIDI driver, once. A second close of the same handle frees the
/// struct, the soundfont and the driver table entry the first close already
/// released, and reads the sequences it stopped through a freed driver. The
/// table entry is claimed first, so a close repeated from two threads, or from
/// a game that closes the device on both a driver close and a DLS close, tears
/// the driver down once and reports the repeat.
pub fn closeMidiDriver(driver: *MidiDriver) void {
    if (!claimMidiDriverClose(driver)) {
        log("closeMidiDriver: this handle is not an open MIDI driver; the close is ignored\n", .{});
        return;
    }
    destroyMidiDriver(driver);
}

/// Tear a MIDI driver down. The unconditional body, for the callers that hold
/// a driver the table no longer names.
pub fn destroyMidiDriver(driver: *MidiDriver) void {
    clearLastMidiDriver(driver);
    // The driver's sequences keep their table entries and are marked orphaned
    // here, because that entry is the ledger a release is matched against:
    // dropping it would leave a handle the game still holds unclaimable, and
    // its release would then free the sequence a second time. Every walk skips
    // an orphan, so the driver address the sequence keeps is never compared
    // against a live one and cannot stop a new driver's sequences after this
    // address is reused. The handle itself stays valid, so the game's own
    // AIL_release_sequence_handle still frees it.
    //
    // The marking happens under the lock the table is guarded by, so a release
    // racing this close either claims the entry and frees the sequence before
    // the stop below touches it, or sees the orphan and is left alone. The stop
    // itself runs with the lock released: it synchronizes with the audio
    // thread, and holding the table across that blocks every handle operation.
    global_sequences_mutex.lockUncancelable(io);
    const snapshot = global_allocator.dupe(*Sequence, global_sequences.items) catch |err| {
        // Fallback: stop sequences while holding the lock (less ideal but correct).
        // The sequences are still stopped, so the engine teardown below is safe;
        // what changes is that the driver close now blocks any thread that
        // allocates or releases a sequence handle for the duration.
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

// Test entry points live in test_root.zig (the test build's root module), which
// imports this file as the shared "openmiles" module so tests and the C-ABI api
// wrappers reference one set of types.

// Declared past every line docs/THREAT_MODEL.md anchors into this file, so
// adding it moves no anchor.
pub const entryTypeFromWire = rib_mod.entryTypeFromWire;
