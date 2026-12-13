//! DLS/SoundFont C ABI: bank load/unload and the MIDI devices that consume them.

const std = @import("std");
const openmiles = @import("openmiles");
const log = openmiles.log;
const DigitalDriver = openmiles.DigitalDriver;
const MidiDriver = openmiles.MidiDriver;
const Sequence = openmiles.Sequence;
const dls_container = openmiles.dls_container;

/// Copy `src` into a buffer allocated with the C allocator so the caller can
/// release it via `AIL_mem_free_lock` (which calls `free`). Returns null on OOM.
fn cmemdup(src: []const u8) ?*anyopaque {
    const p = std.c.malloc(src.len) orelse {
        openmiles.setLastErrorFmt("Cannot allocate {d} bytes for the output image", .{src.len});
        return null;
    };
    const dst: [*]u8 = @ptrCast(p);
    @memcpy(dst[0..src.len], src);
    return p;
}

pub fn AIL_DLS_load_file(driver_opt: ?*MidiDriver, filename: [*:0]const u8, flags: u32) callconv(.winapi) ?*anyopaque {
    openmiles.clearLastError();
    const driver = driver_opt orelse {
        openmiles.setLastError("AIL_DLS_load_file: driver is null");
        return null;
    };
    const name = openmiles.boundedCString(filename, std.fs.max_path_bytes) orelse {
        openmiles.setLastError("AIL_DLS_load_file: file name has no terminator within the path limit");
        return null;
    };
    log("AIL_DLS_load_file(driver={*}, filename={s}, flags={d})\n", .{ driver, name, flags });
    if (openmiles.currentFileCallbacks() != null) {
        // A file the driver already has is that bank, whatever the route:
        // rereading would close the bank the game holds and return a copy.
        if (driver.retainSoundfontForFile(name)) |existing| return existing;
        if (openmiles.fileCallbackReadAll(openmiles.global_allocator.*, filename)) |b| {
            defer openmiles.global_allocator.*.free(b);
            // tsf_load_memory takes a C `int`; a larger buffer is bogus, not
            // truncatable (see AIL_DLS_load_memory).
            if (b.len > std.math.maxInt(c_int)) {
                openmiles.setLastError("DLS/SoundFont file exceeds the addressable size");
                return null;
            }
            const loaded = driver.loadSoundfontImage(b.ptr, @intCast(b.len)) catch |err| {
                log("AIL_DLS_load_file: loading '{s}' through the file callbacks failed ({any})\n", .{ name, err });
                openmiles.setLastError("Failed to load DLS/SF2 from callback");
                return null;
            };
            // The buffer is freed on return, so drop the driver's record of it:
            // the allocator could reuse the address for the next image, whose
            // load would then answer with this bank.
            driver.forgetSoundfontImage(b.ptr, @intCast(b.len));
            // With the buffer gone, the name records the source; without it the
            // next load of this file rereads it and closes the bank returned here.
            driver.adoptSoundfontFilename(name) catch |err| {
                log("AIL_DLS_load_file: cannot record the source of '{s}' ({any}); a repeated load of it is a real load\n", .{ name, err });
            };
            return @ptrCast(loaded);
        } else |err| {
            // Not fatal: fall through to a direct read, but log why the VFS
            // path failed so a later failure has a visible cause.
            log("AIL_DLS_load_file: callback read failed ({any}); falling back to direct read\n", .{err});
        }
    }
    return driver.loadDLS(name) catch |err| {
        log("AIL_DLS_load_file: load '{s}' failed ({any})\n", .{ name, err });
        openmiles.setLastError("Failed to load DLS/SoundFont file");
        return null;
    };
}
pub fn AIL_DLS_unload_file(driver_opt: ?*MidiDriver, bank: *anyopaque) callconv(.winapi) void {
    const driver = driver_opt orelse return;
    log("AIL_DLS_unload_file(driver={*}, bank={*})\n", .{ driver, bank });
    driver.unloadDLS(bank);
}
/// Shared body of AIL_set_filter_DLS_preference and DLSSetAttribute (same SDK
/// semantics).
fn setDlsFilterPref(driver: *MidiDriver, name: [*:0]const u8, val: *anyopaque) void {
    const name_slice = openmiles.boundedCString(name, openmiles.max_caller_string_bytes) orelse return;
    const v: *const f32 = @ptrCast(@alignCast(val));
    // A non-finite preference has no filter meaning and would read back
    // verbatim forever: keep the current value per axis, as the cone and
    // distance setters do. Finite out-of-range values store verbatim.
    if (openmiles.textkey.eqlFolded(name_slice, "cutoff")) {
        if (std.math.isFinite(v.*)) driver.dls_filter_pref_cutoff = v.*;
    } else if (openmiles.textkey.eqlFolded(name_slice, "compression")) {
        if (std.math.isFinite(v.*)) driver.dls_filter_pref_compression = v.*;
    }
}
pub fn AIL_set_filter_DLS_preference(driver_opt: ?*MidiDriver, name: [*:0]const u8, val: *anyopaque) callconv(.winapi) void {
    const driver = driver_opt orelse return;
    setDlsFilterPref(driver, name, val);
}
pub fn AIL_filter_DLS_attribute(driver_opt: ?*MidiDriver, name: [*:0]const u8, val: *anyopaque) callconv(.winapi) void {
    const driver = driver_opt orelse return;
    const out: *f32 = @ptrCast(@alignCast(val));
    const name_slice = openmiles.boundedCString(name, openmiles.max_caller_string_bytes) orelse {
        out.* = 0.0;
        return;
    };
    if (openmiles.textkey.eqlFolded(name_slice, "cutoff")) {
        out.* = driver.dls_filter_pref_cutoff;
    } else if (openmiles.textkey.eqlFolded(name_slice, "compression")) {
        out.* = driver.dls_filter_pref_compression;
    } else {
        out.* = 0.0;
    }
}
/// AIL_filter_DLS_with_XMI(xmi, dls, dlsout, dlssize, flags, callback)
/// Produce a DLS bank usable by the given XMI. The SDK prunes instruments the
/// XMI never references; we pass the DLS through unmodified (a superset keeps
/// every referenced instrument, so the sequence renders identically). Returns 1
/// and a fresh copy the caller frees with AIL_mem_free_lock.
pub fn AIL_filter_DLS_with_XMI(xmi: ?*const anyopaque, dls: ?*const anyopaque, dlsout: ?*?*anyopaque, dlssize: ?*u32, flags: i32, callback: ?*anyopaque) callconv(.winapi) i32 {
    _ = xmi;
    _ = flags;
    _ = callback;
    if (dlsout) |pp| pp.* = null;
    if (dlssize) |p| p.* = 0;
    const dp = dls orelse return 0;
    const raw: [*]const u8 = @ptrCast(dp);
    // Only a sized RIFF extent may be copied: a streaming sentinel is a
    // bound, not a length, and slicing it copies past the caller's buffer.
    const sz = switch (openmiles.detectImageClass(raw) orelse {
        openmiles.setLastError("AIL_filter_DLS_with_XMI: unrecognized DLS image");
        return 0;
    }) {
        .sized => |n| n,
        .streaming => {
            openmiles.setLastError("AIL_filter_DLS_with_XMI: unrecognized DLS image");
            return 0;
        },
    };
    // The copy exists only for dlsout; without an out-pointer it would be an
    // unreachable, unfreeable C-heap image.
    if (dlsout) |pp| pp.* = cmemdup(raw[0..sz]) orelse return 0;
    if (dlssize) |p| p.* = @intCast(sz);
    return 1;
}
pub fn AIL_DLS_load_memory(driver_opt: ?*MidiDriver, mem: *anyopaque, flags: u32) callconv(.winapi) ?*anyopaque {
    openmiles.clearLastError();
    const driver = driver_opt orelse {
        openmiles.setLastError("AIL_DLS_load_memory: driver is null");
        return null;
    };
    _ = flags;
    // No size parameter: take the size from the file header to avoid OOB reads.
    const data: [*c]const u8 = @ptrCast(@alignCast(mem));
    // Only a sized RIFF extent may go to tsf: a streaming sentinel (Ogg/MP3/
    // FLAC header) is a bound, not a length, and as the image size makes tsf
    // read 16 MiB past a shorter buffer. A DLS bank is always sized RIFF, so
    // this rejects no valid bank (mirrors AIL_filter_DLS_with_XMI).
    const size = switch (openmiles.detectImageClass(data) orelse {
        log("AIL_DLS_load_memory: could not determine SF2 size from header; refusing to load\n", .{});
        openmiles.setLastError("DLS/SF2 memory buffer has unrecognized header");
        return null;
    }) {
        .sized => |n| n,
        .streaming => {
            log("AIL_DLS_load_memory: streaming-format header has no sized extent; refusing to load\n", .{});
            openmiles.setLastError("DLS/SF2 memory buffer has unrecognized header");
            return null;
        },
    };
    // `size` comes from the header (detectAudioSize), so it can claim ~4GB.
    // tsf_load_memory takes a C `int`, and a larger buffer cannot exist in the
    // 32-bit address space, so the header is bogus: reject it rather than cast
    // (panics) or truncate (tsf reads out of bounds). The tighter
    // max_file_load_bytes cap is the same bound every other load path applies
    // before slicing; here it also keeps a header-claimed size past the cap
    // from reaching tsf as a length over a shorter caller buffer.
    if (size > std.math.maxInt(c_int) or @as(u64, @intCast(size)) > openmiles.max_file_load_bytes) {
        openmiles.setLastError("DLS/SF2 header declares an implausible size");
        return null;
    }
    // Load before releasing the current bank (as AIL_DLS_load_file does): a
    // rejected image leaves the driver its old bank. An already-loaded image is
    // kept, so a retried load returns the first bank, not a copy.
    const loaded = driver.loadSoundfontImage(data, @intCast(size)) catch |err| {
        log("AIL_DLS_load_memory: loading the {d}-byte image failed ({any})\n", .{ size, err });
        openmiles.setLastError("Failed to load DLS/SF2 from memory");
        return null;
    };
    return @ptrCast(loaded);
}
pub fn AIL_DLS_unload(driver_opt: ?*MidiDriver, bank: *anyopaque) callconv(.winapi) void {
    const driver = driver_opt orelse return;
    driver.unloadDLS(bank);
}
pub fn AIL_DLS_compact(driver_opt: ?*MidiDriver) callconv(.winapi) void {
    _ = driver_opt;
}
// AILDLSINFO (mss.h): 148-byte device-info struct returned by AIL_DLS_get_info.
// Games inspect CurrentDLSMemory for "how much RAM does the soundfont use?".
const AILDLSINFO = extern struct {
    Description: [128]u8 = @splat(0),
    MaxDLSMemory: i32 = 0,
    CurrentDLSMemory: i32 = 0,
    LargestSize: i32 = 0,
    GMAvailable: i32 = 0,
    GMBankSize: i32 = 0,
};
comptime {
    // The 148-byte size and mss.h field order are ABI. Lock both: swapping the
    // five S32 fields keeps the size but corrupts what a game reads.
    if (@sizeOf(AILDLSINFO) != 148) @compileError("AILDLSINFO must be 148 bytes (char[128] + 5 S32)");
    const field_names = @typeInfo(AILDLSINFO).@"struct".field_names;
    const order = [_][]const u8{ "Description", "MaxDLSMemory", "CurrentDLSMemory", "LargestSize", "GMAvailable", "GMBankSize" };
    if (field_names.len != order.len) @compileError("AILDLSINFO field count drifted");
    for (order, 0..) |fname, i| {
        if (!std.mem.eql(u8, field_names[i], fname)) @compileError("AILDLSINFO field order drifted at " ++ fname);
    }
}

// void AIL_DLS_get_info(HDLSDEVICE dls, AILDLSINFO* info, S32* PercentCPU)
pub fn AIL_DLS_get_info(driver_opt: ?*MidiDriver, info: ?*anyopaque, percent_cpu: ?*i32) callconv(.winapi) void {
    const driver = driver_opt orelse return;
    if (info) |ip| {
        var out: AILDLSINFO = .{};
        const desc = "OpenMiles DLS (TinySoundFont)";
        @memcpy(out.Description[0..desc.len], desc);
        const cur: i32 = openmiles.satI32(@floatFromInt(driver.soundfontSize()));
        out.CurrentDLSMemory = cur;
        out.LargestSize = cur;
        out.MaxDLSMemory = std.math.maxInt(i32); // no fixed DLS memory cap
        out.GMAvailable = if (driver.currentSoundfont() != null) 1 else 0;
        out.GMBankSize = cur;
        const dst: *AILDLSINFO = @ptrCast(@alignCast(ip));
        dst.* = out;
    }
    if (percent_cpu) |p| p.* = 0; // DLS synth CPU% (not measured)
}
pub fn AIL_DLS_get_reverb(driver_opt: ?*MidiDriver, room_type: ?*f32, level: ?*f32, reflect_time: ?*f32) callconv(.winapi) void {
    const driver = driver_opt orelse return;
    if (room_type) |p| p.* = driver.dls_reverb_room_type;
    if (level) |p| p.* = driver.dls_reverb_level;
    if (reflect_time) |p| p.* = driver.dls_reverb_reflect_time;
}
pub fn AIL_DLS_set_reverb(driver_opt: ?*MidiDriver, room_type: f32, level: f32, reflect_time: f32) callconv(.winapi) void {
    const driver = driver_opt orelse return;
    driver.dls_reverb_room_type = room_type;
    driver.dls_reverb_level = level;
    driver.dls_reverb_reflect_time = reflect_time;
}
// 6.5/6.6 only: dry/wet level pair for the DLS device's reverb send (HDLSDEVICE
// is our MidiDriver). Stored and queried back; not actively mixed.
pub fn AIL_DLS_set_reverb_levels(driver_opt: ?*MidiDriver, dry_level: f32, wet_level: f32) callconv(.winapi) void {
    const driver = driver_opt orelse return;
    driver.dls_reverb_dry_level = dry_level;
    driver.dls_reverb_level = wet_level;
}
pub fn AIL_DLS_get_reverb_levels(driver_opt: ?*MidiDriver, dry_level: ?*f32, wet_level: ?*f32) callconv(.winapi) void {
    const driver = driver_opt orelse return;
    if (dry_level) |p| p.* = driver.dls_reverb_dry_level;
    if (wet_level) |p| p.* = driver.dls_reverb_level;
}
// SDK (all versions): AIL_DLS_open(HMDIDRIVER mdi, HDIGDRIVER dig,
// char const* libname, U32 flags, U32 rate, S32 bits, S32 channels) -> HDLSDEVICE.
// libname is the DLS/SF2 *file name* to load; mdi/dig are the MIDI/digital
// drivers the device renders through. Our HDLSDEVICE is a MidiDriver with the
// named library loaded as its soundfont.
pub fn AIL_DLS_open(_: ?*MidiDriver, _: ?*DigitalDriver, libname: ?[*:0]const u8, _: u32, _: u32, _: i32, _: i32) callconv(.winapi) ?*openmiles.MidiDriver {
    openmiles.clearLastError();
    // MidiDriver.init publishes itself as last_midi_driver; keep the previous
    // one so the failure path can restore it rather than leave none current.
    const prev_driver = openmiles.lastMidiDriver();
    const driver = openmiles.MidiDriver.init(openmiles.global_allocator.*) catch |err| {
        log("AIL_DLS_open: driver init failed ({any})\n", .{err});
        openmiles.setLastError("Failed to initialize DLS device");
        return null;
    };
    if (libname) |name| {
        // A handle with no bank would report success and render silence: fail
        // the open, since the requested library did not load.
        const bounded_name = openmiles.boundedCString(name, std.fs.max_path_bytes) orelse {
            driver.deinit();
            openmiles.setLastMidiDriver(prev_driver);
            openmiles.setLastError("Failed to load DLS/SoundFont file");
            return null;
        };
        _ = driver.loadDLS(bounded_name) catch |err| {
            log("AIL_DLS_open: failed to load DLS library '{s}' ({any})\n", .{ bounded_name, err });
            driver.deinit();
            openmiles.setLastMidiDriver(prev_driver);
            openmiles.setLastError("Failed to load DLS/SoundFont file");
            return null;
        };
    }
    driver.displaced_driver = prev_driver;
    return driver;
}
pub fn AIL_DLS_close(driver_opt: ?*MidiDriver, flags: u32) callconv(.winapi) void {
    const driver = driver_opt orelse return;
    _ = flags;
    // The shared close stops and releases this device's sequences before the
    // driver goes. It clears the "current" MIDI driver, so the displaced one
    // goes back into that slot: AIL_open_midi_driver's next caller gets the
    // app's own driver, not nothing. The restore rides the table claim: a
    // repeat close names freed memory, so reading `displaced_driver` there
    // would deref the freed device and re-restore over a newer current one.
    if (openmiles.closeDLSMidiDriver(driver)) |displaced| openmiles.setLastMidiDriver(displaced);
}
pub fn AIL_set_DLS_processor(driver_opt: ?*MidiDriver, stage: i32, processor: ?*anyopaque) callconv(.winapi) ?*anyopaque {
    const driver = driver_opt orelse return null;
    _ = stage;
    const prev: ?*anyopaque = @ptrFromInt(driver.dls_processor);
    driver.dls_processor = if (processor) |p| @intFromPtr(p) else 0;
    return prev;
}
/// AIL_compress_DLS(dls, compression_extension, mls, mlssize, callback)
/// Compresses the DLS wave pool with an ASI codec. OpenMiles bundles only
/// decoders (miniaudio), so this returns 0 (failure).
pub fn AIL_compress_DLS(dls: ?*const anyopaque, compression_extension: [*:0]const u8, mls: ?*?*anyopaque, mlssize: ?*u32, callback: ?*anyopaque) callconv(.winapi) i32 {
    _ = dls;
    _ = compression_extension;
    _ = callback;
    if (mls) |pp| pp.* = null;
    if (mlssize) |p| p.* = 0;
    openmiles.setLastError("AIL_compress_DLS: DLS compression (encoding) not supported");
    return 0;
}

/// Sub-images of a merged XMI+DLS image, as slices of the input. Either may be
/// absent; both are present when the image is a merge.
const DlsSubImages = struct { xmi: ?[]const u8 = null, dls: ?[]const u8 = null };

fn splitDlsImage(data: []const u8) DlsSubImages {
    if (dls_container.findDls(data)) |dls_img| {
        // The XMI image, when present, is everything preceding the DLS bank.
        const off = @intFromPtr(dls_img.ptr) - @intFromPtr(data.ptr);
        return .{
            .xmi = if (off > 0 and dls_container.findXmi(data[0..off]) != null) data[0..off] else null,
            .dls = dls_img,
        };
    }
    if (dls_container.findXmi(data)) |xmi_img| return .{ .xmi = xmi_img };
    return .{};
}

/// AIL_extract_DLS(source, source_size, xmi_out, xmi_size, dls_out, dls_size, callback)
/// Split a merged XMI+DLS image into freshly allocated XMI and DLS copies.
/// Outputs are allocated with the C allocator; free each with AIL_mem_free_lock.
/// Returns 1 if at least one sub-image was extracted, 0 otherwise.
pub fn AIL_extract_DLS(src: ?*const anyopaque, src_len: u32, xmi_out: ?*?*anyopaque, xmi_len: ?*u32, dls_out: ?*?*anyopaque, dls_len: ?*u32, callback: ?*anyopaque) callconv(.winapi) i32 {
    _ = callback;
    if (xmi_out) |pp| pp.* = null;
    if (xmi_len) |p| p.* = 0;
    if (dls_out) |pp| pp.* = null;
    if (dls_len) |p| p.* = 0;
    const sp = src orelse return 0;
    // A length past the whole-file load bound lies about a shorter buffer;
    // the split would read past it. Refuse it, as Sample.load does.
    if (@as(u64, src_len) > openmiles.max_file_load_bytes) return 0;
    const raw: [*]const u8 = @ptrCast(sp);
    const parts = splitDlsImage(raw[0..@as(usize, src_len)]);
    var found: i32 = 0;

    if (parts.dls) |img| {
        // Copy only into a given out-pointer (otherwise unfreeable); the
        // result still reports what was found.
        var delivered = dls_out == null;
        if (dls_out) |pp| {
            if (cmemdup(img)) |c| {
                pp.* = c;
                delivered = true;
            } else {
                log("AIL_extract_DLS: cannot allocate {d} bytes for the DLS copy; it is not delivered\n", .{img.len});
            }
        }
        if (delivered) {
            if (dls_len) |p| p.* = @intCast(img.len);
            found = 1;
        }
    }
    if (parts.xmi) |img| {
        var delivered = xmi_out == null;
        if (xmi_out) |pp| {
            if (cmemdup(img)) |c| {
                pp.* = c;
                delivered = true;
            } else {
                log("AIL_extract_DLS: cannot allocate {d} bytes for the XMI copy; it is not delivered\n", .{img.len});
            }
        }
        if (delivered) {
            if (xmi_len) |p| p.* = @intCast(img.len);
            // A merged image reports success on its DLS copy alone, as the SDK does.
            if (parts.dls == null) found = 1;
        }
    }
    return found;
}

/// AIL_find_DLS(data, size, xmi, xmisize, dls, dlssize)
/// Locate the XMI and DLS sub-images inside a merged image without copying;
/// output pointers reference the original buffer. Returns 1 if a DLS bank is
/// present, 0 otherwise (the XMI pointer is still filled in when found).
pub fn AIL_find_DLS(data_ptr: ?*const anyopaque, size: u32, xmi_out: ?*?*anyopaque, xmi_len: ?*u32, dls_out: ?*?*anyopaque, dls_len: ?*u32) callconv(.winapi) i32 {
    if (xmi_out) |pp| pp.* = null;
    if (xmi_len) |p| p.* = 0;
    if (dls_out) |pp| pp.* = null;
    if (dls_len) |p| p.* = 0;
    const dp = data_ptr orelse return 0;
    // Lying-length refusal as in AIL_extract_DLS: past the bound, the returned
    // slices reach past the caller's allocation.
    if (@as(u64, size) > openmiles.max_file_load_bytes) return 0;
    const raw: [*]const u8 = @ptrCast(dp);
    const parts = splitDlsImage(raw[0..@as(usize, size)]);
    var ok: i32 = 0;

    if (parts.dls) |img| {
        if (dls_out) |pp| pp.* = @ptrCast(@constCast(img.ptr));
        if (dls_len) |p| p.* = @intCast(img.len);
        ok = 1;
    }
    if (parts.xmi) |img| {
        if (xmi_out) |pp| pp.* = @ptrCast(@constCast(img.ptr));
        if (xmi_len) |p| p.* = @intCast(img.len);
    }
    return ok;
}

/// Largest prefix of a DLS image `AIL_list_DLS` reads. It needs one u32 from
/// the `colh` chunk, within the first few hundred bytes of a well-formed bank;
/// scanning the declared image would read up to
/// `openmiles.max_declared_image_size` past an unsized ABI pointer (OOB).
const list_dls_scan_limit: usize = 64 * 1024;

/// AIL_list_DLS(dls, lst, lst_size, flags, title)
/// Build a human-readable listing of a DLS bank (instrument count from the
/// `colh` chunk). Output text is C-allocated; free with AIL_mem_free_lock.
pub fn AIL_list_DLS(dls: ?*const anyopaque, lst: ?*?*anyopaque, lst_size: ?*u32, flags: i32, title: ?[*:0]const u8) callconv(.winapi) i32 {
    _ = flags;
    if (lst) |pp| pp.* = null;
    if (lst_size) |p| p.* = 0;
    const dp = dls orelse return 0;
    const raw: [*]const u8 = @ptrCast(dp);
    const sz = openmiles.detectAudioSize(raw);
    if (sz == 0) {
        // AIL_last_error is the only error channel; unset, a caller reporting
        // the 0 would print a stale error from an unrelated call.
        openmiles.setLastError("AIL_list_DLS: unrecognized DLS image");
        return 0;
    }
    // `sz` is the header's declared size and reported as such; only the
    // bounded prefix is dereferenced.
    const data = raw[0..@min(sz, list_dls_scan_limit)];

    var instruments: u32 = 0;
    if (std.mem.indexOf(u8, data, "colh")) |idx| {
        if (idx + 12 <= data.len) {
            instruments = std.mem.readInt(u32, data[idx + 8 .. idx + 12][0..4], .little);
        }
    }
    const title_slice = if (title) |t| (openmiles.boundedCString(t, openmiles.max_caller_string_bytes) orelse "DLS") else "DLS";
    const text = std.fmt.allocPrintSentinel(openmiles.global_allocator.*, "{s}\nDLS bank: {d} bytes, {d} instrument(s)\n", .{ title_slice, sz, instruments }, 0) catch {
        openmiles.setLastError("AIL_list_DLS: cannot format the listing");
        return 0;
    };
    defer openmiles.global_allocator.*.free(text);
    // Allocated only for a given out-pointer; otherwise nobody could free it.
    if (lst) |pp| pp.* = cmemdup(text[0 .. text.len + 1]) orelse {
        openmiles.setLastError("AIL_list_DLS: cannot allocate the listing");
        return 0;
    }; // include NUL
    if (lst_size) |p| p.* = @intCast(text.len);
    return 1;
}

/// AIL_compress_DLS(dls, mls, mlssize), the MSS 4.0 form (@12): no
/// compression extension or callback. 4.0g's code writes the buffer through
/// the second argument and the size through the third.
pub fn AIL_compress_DLS_v4(dls: ?*const anyopaque, mls: ?*?*anyopaque, mlssize: ?*u32) callconv(.winapi) i32 {
    return AIL_compress_DLS(dls, "", mls, mlssize, null);
}
/// AIL_extract_DLS without the callback, the MSS 4.0 form (@24). 4.0g's
/// arity is one slot short of 5.0's; the slot is taken to be the trailing
/// callback, which compress also lacks in 4.0.
pub fn AIL_extract_DLS_v4(src: ?*const anyopaque, src_len: u32, xmi_out: ?*?*anyopaque, xmi_len: ?*u32, dls_out: ?*?*anyopaque, dls_len: ?*u32) callconv(.winapi) i32 {
    return AIL_extract_DLS(src, src_len, xmi_out, xmi_len, dls_out, dls_len, null);
}
/// AIL_filter_DLS_with_XMI without the callback, the MSS 4.0 form (@20),
/// inferred the same way as AIL_extract_DLS_v4.
pub fn AIL_filter_DLS_with_XMI_v4(xmi: ?*const anyopaque, dls: ?*const anyopaque, dlsout: ?*?*anyopaque, dlssize: ?*u32, flags: i32) callconv(.winapi) i32 {
    return AIL_filter_DLS_with_XMI(xmi, dls, dlsout, dlssize, flags, null);
}
/// AIL_list_DLS(dls, lst, lst_size, flags), the MSS 4.0 form (@16): no
/// title. 4.0g's code tests bit 0 of the fourth argument, so it is flags.
pub fn AIL_list_DLS_v4(dls: ?*const anyopaque, lst: ?*?*anyopaque, lst_size: ?*u32, flags: i32) callconv(.winapi) i32 {
    return AIL_list_DLS(dls, lst, lst_size, flags, null);
}

/// AIL_merge_DLS_with_XMI(xmi, dls, mss, msssize)
/// Concatenate an XMI image and a DLS bank into a single merged image (the
/// format AIL_find_DLS/AIL_extract_DLS split). Output is C-allocated; free with
/// AIL_mem_free_lock. Returns 1 on success.
pub fn AIL_merge_DLS_with_XMI(xmi: ?*const anyopaque, dls: ?*const anyopaque, out: ?*?*anyopaque, out_len: ?*u32) callconv(.winapi) i32 {
    if (out) |pp| pp.* = null;
    if (out_len) |p| p.* = 0;
    const xp = xmi orelse return 0;
    const dp = dls orelse return 0;
    const xraw: [*]const u8 = @ptrCast(xp);
    const draw: [*]const u8 = @ptrCast(dp);

    const xsz = dls_container.xmiImageSizePtr(xraw);
    // Only a sized extent may be copied out of a bare pointer (see
    // AIL_filter_DLS_with_XMI); a streaming sentinel is not a length.
    const dsz: usize = switch (openmiles.detectImageClass(draw) orelse openmiles.DetectedImage.streaming) {
        .sized => |n| n,
        .streaming => 0,
    };
    if (xsz == 0 or dsz == 0) {
        openmiles.setLastError("AIL_merge_DLS_with_XMI: unrecognized XMI or DLS image");
        return 0;
    }

    // xsz/dsz come from attacker-controlled headers and can each near 2^32. A
    // plain add wraps on the 32-bit target into an undersized malloc the two
    // memcpys would overflow: reject the overflow.
    const total = std.math.add(usize, xsz, dsz) catch {
        openmiles.setLastError("AIL_merge_DLS_with_XMI: image sizes overflow");
        return 0;
    };
    // Each extent can claim nearly the whole load bound, so two lying headers
    // would allocate and copy up to twice it from bare pointers. Refuse a
    // merged size past the file-load bound, as single-image entry points do.
    if (@as(u64, @intCast(total)) > openmiles.max_file_load_bytes) {
        openmiles.setLastError("AIL_merge_DLS_with_XMI: merged image exceeds the size limit");
        return 0;
    }
    // Built only for a given out-pointer; otherwise it is unfreeable.
    if (out) |pp| {
        const buf = std.c.malloc(total) orelse {
            openmiles.setLastErrorFmt("AIL_merge_DLS_with_XMI: cannot allocate {d} bytes", .{total});
            return 0;
        };
        const dst: [*]u8 = @ptrCast(buf);
        @memcpy(dst[0..xsz], xraw[0..xsz]);
        @memcpy(dst[xsz .. xsz + dsz], draw[0..dsz]);
        pp.* = buf;
    }
    if (out_len) |p| p.* = @intCast(total);
    return 1;
}
pub fn DLSClose(driver_opt: ?*MidiDriver, bank: *anyopaque) callconv(.c) void {
    AIL_DLS_unload(driver_opt, bank);
}
pub fn DLSCompactMemory(driver_opt: ?*MidiDriver) callconv(.c) void {
    AIL_DLS_compact(driver_opt);
}
pub fn DLSGetInfo(driver_opt: ?*MidiDriver, info: ?*anyopaque, percent_cpu: ?*i32) callconv(.c) void {
    AIL_DLS_get_info(driver_opt, info, percent_cpu);
}
pub fn DLSLoadFile(driver_opt: ?*MidiDriver, filename: [*:0]const u8, flags: u32) callconv(.c) ?*anyopaque {
    return AIL_DLS_load_file(driver_opt, filename, flags);
}
pub fn DLSLoadMemFile(driver_opt: ?*MidiDriver, mem: *anyopaque, flags: u32) callconv(.c) ?*anyopaque {
    return AIL_DLS_load_memory(driver_opt, mem, flags);
}
pub fn DLSMSSOpen(mdi_opt: ?*MidiDriver, dig_opt: ?*DigitalDriver, libname: ?[*:0]const u8, flags: u32, rate: u32, bits: i32, channels: i32) callconv(.c) ?*openmiles.MidiDriver {
    return AIL_DLS_open(mdi_opt, dig_opt, libname, flags, rate, bits, channels);
}
pub fn DLSMSSGetCPU(driver_opt: ?*MidiDriver) callconv(.winapi) f32 {
    _ = driver_opt;
    // Estimates CPU from active sample count on the primary digital driver.
    if (openmiles.lastDigitalDriver()) |dig| {
        const active: f32 = @floatFromInt(dig.getActiveSampleCount(32));
        return @min((active / 32.0) * 100.0, 100.0);
    }
    return 0.0;
}
pub fn DLSSetAttribute(driver_opt: ?*MidiDriver, name: [*:0]const u8, val: *anyopaque) callconv(.c) void {
    const driver = driver_opt orelse return;
    setDlsFilterPref(driver, name, val);
}
pub fn DLSUnloadAll(driver_opt: ?*MidiDriver) callconv(.c) void {
    const driver = driver_opt orelse return;
    // One hold clears the source (reported size included, so AIL_DLS_get_info
    // stops reporting a released bank) and publishes the empty bank; a
    // repeat load racing this unload cannot interleave between the two.
    driver.unloadAllSoundfont();
}
pub fn DLSUnloadFile(driver_opt: ?*MidiDriver, bank: *anyopaque) callconv(.c) void {
    AIL_DLS_unload(driver_opt, bank);
}
