//! RIB plugin/provider registry. A Provider wraps a loadable codec module
//! (.asi/.m3d/.flt) and the interfaces it registers; this is the broker the
//! AIL_* / RIB_* surface uses to enumerate and dispatch into plugins.

const std = @import("std");
// Leaf imports, not the root hub: this file needs only the logger, fs,
// dynlib, math and handle-registry leaves, and root imports it back, so
// the edge stays one-way (the limits.zig/speaker.zig pattern in root.zig;
// the registry's own storage allocator is process-stable, see
// utils/handle_registry.zig, so no caller allocator is mixed in).
const handle_registry = @import("../utils/handle_registry.zig");
const ceilings = @import("../utils/ceilings.zig");
const log = @import("../utils/logger.zig").log;
const fs_compat = @import("../utils/fs_compat.zig");
const textkey = @import("../utils/textkey.zig");
const DynLib = @import("../utils/dynlib.zig").DynLib;
const io: std.Io = std.Io.Threaded.global_single_threaded.io();
const mss_math = @import("../utils/mss_math.zig");
const testing = std.testing;

pub const RIB_ENTRY_TYPE = enum(u32) {
    RIB_FUNCTION = 0,
    RIB_ATTRIBUTE = 1,
};

/// RIB_DATA_SUBTYPE (rib.cpp): how `RIB_type_string` formats a datum. The
/// readonly flag (0x80000000) is stripped before the switch, so the closed
/// set is the six values below; any other word takes the decimal arm.
pub const RIB_DATA_SUBTYPE = enum(u32) {
    RIB_DEC = 1,
    RIB_HEX = 2,
    RIB_FLOAT = 3,
    RIB_PERCENT = 4,
    RIB_BOOL = 5,
    RIB_STRING = 6,
};

pub const RIB_INTERFACE_ENTRY = extern struct {
    entry_type: RIB_ENTRY_TYPE,
    name: [*c]const u8,
    token: usize,
    subtype: u32,
};

/// Ceiling on the entry count one `RIB_register_interface` call may declare.
/// Count and array both come from the module, so without a ceiling one absurd
/// count drives a name dupe and hash insert per entry before anything can
/// object. Real interfaces (ASI codecs, DLS providers) hold tens.
const max_interface_entries: i32 = 65536;

/// Longest interface entry name read out of a plugin, terminator included.
/// The name pointer is the plugin's to point anywhere, so the read is bounded
/// here. Real names ("ASI codec", "DLS provider", "Miles Sound System") are
/// tens of bytes; MSS's own interface name field is a fixed-size buffer.
pub const max_interface_name_bytes: usize = 1024;

/// Read a plugin-supplied C string with a bounded terminator search: the
/// pointer is the plugin's to point anywhere, so one without a terminator
/// in reach must not drive `std.mem.span` past the module's data. Null (no
/// terminator within `max_bytes`) when unterminated; the caller refuses the
/// registration instead of logging or storing a name read out of bounds.
pub fn boundedPluginString(name: [*c]const u8, max_bytes: usize) ?[]const u8 {
    const bounded = name[0..max_bytes];
    const term = std.mem.indexOfScalar(u8, bounded, 0) orelse return null;
    return bounded[0..term];
}

/// Most interfaces one provider may hold. Registration appends a live
/// interface freed only by unregister or provider teardown, so a plugin
/// registering in a loop (RIB_Main on every load attempt, say) must stop
/// here. Real providers register a handful. The per-call entry ceiling
/// above bounds one registration, not the total.
pub const max_registered_interfaces: usize = 256;

/// Most distinct in-memory images open at once. Each entry pins a loaded
/// module (and its temp file) until the last close, so an open-without-close
/// loop opening distinct bytes must stop here. Repeat opens of one image
/// dedup on the key and never reach this count.
pub const max_open_images: usize = 64;

/// Most live bare providers from `Provider.init` (`RIB_alloc_provider_handle`,
/// static loads). Loaded providers are already bounded by the tracked lists
/// and the open-image registry; a bare handle is in neither, so an
/// alloc-without-free loop must stop here. Real plugins hold one per load.
const max_live_providers: usize = 8192;
var live_providers: std.atomic.Value(usize) = .init(0);

const RIB_alloc_provider_handle_ptr = *const fn (i32) callconv(.c) HPROVIDER;

const RIB_register_interface_ptr = *const fn (HPROVIDER, [*c]const u8, i32, [*c]RIB_INTERFACE_ENTRY) callconv(.c) usize;

const RIB_unregister_interface_ptr = *const fn (usize) callconv(.c) void;

pub const RIB_Main_ptr = *const fn (HPROVIDER, u32, RIB_alloc_provider_handle_ptr, RIB_register_interface_ptr, RIB_unregister_interface_ptr) callconv(.c) i32;

// The provider whose RIB_Main is running, so the three plugin callbacks know
// which provider they register into. Thread-local: RIB_Main runs synchronously
// on the thread that called Provider.load. A process-wide slot lets a
// concurrent load on another thread overwrite it: RIB_alloc_provider_handle
// returns the other provider's handle and interfaces register into a provider
// about to be released.
threadlocal var current_loading_provider: ?*Provider = null;

pub fn getCurrentLoadingProvider() ?*Provider {
    return current_loading_provider;
}

/// Run `rib_main` (up) against `provider` with the loading-provider context
/// the callbacks resolve against. For static providers, which have no DynLib
/// and so cannot use `Provider.load`.
pub fn callStaticRibMain(provider: *Provider, rib_main: RIB_Main_ptr, up_down: u32) i32 {
    const prev = current_loading_provider;
    current_loading_provider = provider;
    defer current_loading_provider = prev;
    return rib_main(provider.handle, up_down, rib_alloc_provider_handle, rib_register_interface, rib_unregister_interface);
}

fn rib_alloc_provider_handle(module: i32) callconv(.c) HPROVIDER {
    _ = module;
    if (current_loading_provider) |p| return p.handle;
    return null;
}

fn rib_register_interface(provider_handle: HPROVIDER, name: [*c]const u8, entry_count: i32, entries: [*c]RIB_INTERFACE_ENTRY) callconv(.c) usize {
    if (provider_handle) |ptr| {
        const p: *Provider = @ptrCast(@alignCast(ptr));
        // The interface name is the plugin's pointer, like each entry name
        // below: bound the terminator search so an unterminated name refuses
        // the registration instead of reading past the module's data.
        const z_name = boundedPluginString(name, max_interface_name_bytes) orelse {
            log("rib_register_interface: interface name has no terminator within {d} bytes; the registration is refused\n", .{max_interface_name_bytes});
            return 0;
        };
        const iface = p.registerInterface(z_name, entry_count, entries) catch |err| {
            log("rib_register_interface: failed for '{s}': {any}\n", .{ z_name, err });
            // A handle would tell the plugin its entries are registered, and it
            // would dispatch through tokens never stored (an OOM drops them all).
            return 0;
        };
        return @intCast(iface.handle);
    }
    return 0;
}

/// Drop the interface `handle` names, so after a plugin's shutdown
/// RIB_request_interface and AIL_ASI_provider_attribute stop resolving tokens
/// for the torn-down module.
///
/// Resolved against the thread's loading provider, so a handle cannot
/// unregister another provider's interface. An unknown handle (including a
/// second unregister) is a no-op.
fn rib_unregister_interface(handle: usize) callconv(.c) void {
    const p = current_loading_provider orelse return;
    p.unregisterInterfaceHandle(handle);
}

pub const Provider = struct {
    handle: HPROVIDER,
    lib: ?DynLib,
    name: [:0]const u8,
    allocator: std.mem.Allocator,
    interfaces: std.ArrayListUnmanaged(*Interface),
    // Owned path of the temp file this Provider was loaded from (e.g. the
    // in-memory ASI image AIL_open_ASI_provider writes to disk), deleted on
    // release after the module is unloaded. Null for on-disk plugins.
    temp_path: ?[:0]u8 = null,
    // Resolved path the module was loaded from, null if not loaded from a
    // file. A second load is matched on it, so a directory rescan cannot
    // register one module twice.
    source_path: ?[:0]u8 = null,
    // The image this provider was opened from (AIL_open_ASI_provider) and its
    // unclosed opens. Null for on-disk plugins. See publishImage / releaseImage.
    image_key: ?ImageKey = null,
    image_refs: u32 = 0,
    // Unfreed opens of an on-disk provider (`RIB_load_provider_library`). A
    // repeat load returns this provider only while an open is out, and only
    // the free dropping the last one unloads the module, so a second load's
    // free cannot unload a module the first caller holds.
    file_refs: u32 = 0,
    // Atomic, as Sequence.user_data: RIB getters/setters run on any thread.
    user_data: [mss_math.user_data_slots]std.atomic.Value(usize) = @splat(.init(0)),
    system_data: [mss_math.user_data_slots]std.atomic.Value(usize) = @splat(.init(0)),
    // Source of interface handles. Monotonic and never reused, so a held
    // handle cannot name a later interface. usize to match `Interface.handle`
    // and the pointer-width token a plugin passes to unregister; a u64 does
    // not fit that on a 32-bit target.
    next_handle: usize = 1,
    // True when init claimed a live_providers slot, released in deinit.
    // Loaded providers never claim: their lists bound them instead.
    live_counted: bool = false,

    pub fn init(allocator: std.mem.Allocator) !*Provider {
        log("Provider.init called\n", .{});
        if (!ceilings.claimSlot(&live_providers, max_live_providers)) {
            log("Provider.init: refusing a handle: {d} bare providers are already live (the ceiling); free one before allocating another\n", .{max_live_providers});
            return error.TooManyProviders;
        }
        errdefer ceilings.releaseSlot(&live_providers);
        const name = try allocator.dupeSentinel(u8, "unknown", 0);
        errdefer allocator.free(name);
        const self = try allocator.create(Provider);
        errdefer allocator.destroy(self);
        self.* = .{
            .handle = @ptrCast(self),
            .lib = null,
            .name = name,
            .allocator = allocator,
            .interfaces = .empty,
            .live_counted = true,
        };
        handle_registry.trackLiveHandle(.provider, @intFromPtr(self));
        return self;
    }

    pub fn load(allocator: std.mem.Allocator, path: []const u8) !*Provider {
        const self = try allocator.create(Provider);
        // Must precede the dupeSentinel below, which can fail while self is
        // uninitialized.
        errdefer allocator.destroy(self);
        // Basename under either separator (lastPathComponent in root.zig):
        // std.fs.path.basename splits on the host separator only, and
        // RIB_load_provider_library passes the game's own
        // (possibly Windows-spelled) path.
        const sep = std.mem.lastIndexOfAny(u8, path, "/\\");
        const base = if (sep) |s| path[s + 1 ..] else path;
        const name = try allocator.dupeSentinel(u8, base, 0);
        errdefer allocator.free(name);
        var resolved_buf: [std.fs.max_path_bytes]u8 = undefined;
        const resolved_path = fs_compat.maybeResolveCaseInsensitivePath(path, &resolved_buf) orelse path;
        // A load executes the file, so anything but a regular file at the
        // final component (a symlink redirecting execution outside the
        // directory a scan vetted, a FIFO/device on a filesystem that does
        // not classify one, a directory) is refused without following it.
        // A missing file falls through to the loader's error, which names
        // the path and OS reason.
        if (std.Io.Dir.cwd().statFile(io, resolved_path, .{ .follow_symlinks = false })) |st| {
            if (st.kind != .file) {
                log("Provider.load: refusing plugin '{s}': final component is not a regular file ({t})\n", .{ resolved_path, st.kind });
                return error.PathAlreadyExists;
            }
        } else |stat_err| {
            if (stat_err != error.FileNotFound) {
                log("Provider.load: cannot stat plugin '{s}' ({any}); load refused\n", .{ resolved_path, stat_err });
                return stat_err;
            }
        }
        const source = try allocator.dupeSentinel(u8, resolved_path, 0);
        errdefer allocator.free(source);
        self.* = .{
            .handle = @ptrCast(self),
            .lib = null,
            .name = name,
            .allocator = allocator,
            .interfaces = .empty,
            .source_path = source,
        };

        const prev = current_loading_provider;
        current_loading_provider = self;
        defer current_loading_provider = prev;

        var lib = DynLib.open(resolved_path) catch |err| {
            // Log plugin, path and OS code: LoadLibraryW's null covers a
            // missing file, a missing imported DLL, and a refusing DllMain,
            // which the error name alone cannot tell apart.
            if (@hasDecl(DynLib, "last_load_error")) {
                if (DynLib.last_load_error) |why| {
                    log("Provider.load: loading plugin '{s}' from '{s}' failed (Win32 {d}: {s}, {any})\n", .{ name, resolved_path, why.win32, why.name, err });
                } else {
                    log("Provider.load: loading plugin '{s}' from '{s}' failed ({any})\n", .{ name, resolved_path, err });
                }
            } else {
                log("Provider.load: loading plugin '{s}' from '{s}' failed ({any})\n", .{ name, resolved_path, err });
            }
            return err;
        };
        self.lib = lib;
        errdefer {
            lib.close();
            self.lib = null;
        }

        if (lib.lookup(RIB_Main_ptr, "RIB_Main")) |rib_main| {
            // Status 0 is not a load failure (plugins may use their own
            // convention), but logged, since a failed provider that registered
            // nothing otherwise looks loaded with every interface "absent".
            const status = rib_main(self.handle, 1, rib_alloc_provider_handle, rib_register_interface, rib_unregister_interface);
            if (status == 0) {
                log("Provider.load: RIB_Main in '{s}' reported failure (returned 0)\n", .{name});
            }
            if (self.interfaces.items.len == 0) {
                log("Provider.load: '{s}' registered no interfaces\n", .{name});
            }
        } else {
            // No RIB_Main: the load succeeds and the provider is adopted, but
            // registers nothing, so name the module or nothing says why every
            // interface query answers "absent".
            log("Provider.load: '{s}' exports no RIB_Main; it is loaded but registers no interface\n", .{name});
        }

        // As in init: without a live entry, a released record left at this
        // address by an earlier provider makes deinit a no-op.
        handle_registry.trackLiveHandle(.provider, @intFromPtr(self));
        return self;
    }

    pub fn deinit(self: *Provider) void {
        // Claim by address first, touching no field, as Sample.deinit
        // does: a repeat release names freed memory.
        if (!handle_registry.claimHandleRelease(.provider, @intFromPtr(self))) {
            log("Provider.deinit: this handle has already been released; the release is ignored\n", .{});
            return;
        }
        if (self.live_counted) ceilings.releaseSlot(&live_providers);
        // Leave the open-image registry first so a later open of the same
        // bytes is never answered with this provider. AIL_close_ASI_provider
        // has already dropped the last reference; this covers every other
        // route, including a free while an open is still out.
        g_image_mutex.lockUncancelable(io);
        self.unlinkFromImageRegistryLocked();
        g_image_mutex.unlock(io);
        if (self.lib) |*lib| {
            if (lib.lookup(RIB_Main_ptr, "RIB_Main")) |rib_main| {
                // Same loading-provider context as the load call; otherwise
                // RIB_unregister_interface resolves against whatever provider
                // is loading on this thread, or null.
                const prev = current_loading_provider;
                current_loading_provider = self;
                defer current_loading_provider = prev;
                // A status changes nothing on unload, but a failure means the
                // plugin may still hold teardown state, so log it.
                if (rib_main(self.handle, 0, rib_alloc_provider_handle, rib_register_interface, rib_unregister_interface) == 0) {
                    log("Provider.deinit: RIB_Main in '{s}' reported failure while unloading\n", .{self.name});
                }
            }
            lib.close();
        }
        // Delete the temp image only after unload: Windows locks loaded DLLs,
        // so an earlier delete fails, leaking one file per AIL_open_ASI_provider.
        if (self.temp_path) |tmp| {
            // The path is freed below, so a failed delete can never be
            // retried; log it.
            fs_compat.deleteFile(io, tmp) catch |err| {
                log("Provider.deinit: cannot delete temp image '{s}' ({any}); the file stays on disk\n", .{ tmp, err });
            };
            self.allocator.free(tmp);
            self.temp_path = null;
        }
        for (self.interfaces.items) |iface| {
            iface.deinit();
        }
        self.interfaces.deinit(self.allocator);
        if (self.source_path) |sp| self.allocator.free(sp);
        self.allocator.free(self.name);
        self.allocator.destroy(self);
    }

    /// Removes every interface registered under `name`, keeping the order of
    /// the rest. All duplicates go: a surviving copy would keep answering
    /// lookups after unregister, and a second unregister would change state.
    /// Name identity is the folded key (textkey), as bank and event names:
    /// a decomposed or differently cased spelling unregisters the same
    /// interface registration spelled.
    pub fn unregisterInterface(self: *Provider, name: []const u8) void {
        var i: usize = 0;
        while (i < self.interfaces.items.len) {
            const iface = self.interfaces.items[i];
            if (textkey.eqlFolded(iface.name, name)) {
                iface.deinit();
                _ = self.interfaces.orderedRemove(i);
                continue;
            }
            i += 1;
        }
    }

    /// Removes only the interface `handle` names (the plugin's unregister
    /// callback path); a handle is specific to one registration.
    pub fn unregisterInterfaceHandle(self: *Provider, handle: usize) void {
        for (self.interfaces.items, 0..) |iface, i| {
            if (iface.handle == handle) {
                iface.deinit();
                _ = self.interfaces.orderedRemove(i);
                return;
            }
        }
    }

    /// Register `name` and return the stored interface, whose `handle` is what
    /// RIB_unregister_interface takes.
    pub fn registerInterface(self: *Provider, name: []const u8, count: i32, entries: ?*anyopaque) !*Interface {
        log("Provider.registerInterface called: {s}, count={d}\n", .{ name, count });
        // Bad counts come from the plugin; log them, since a silent rejection
        // leaves the plugin believing it filled the interface.
        if (count < 0) {
            log("Provider.registerInterface: '{s}' declared {d} entries\n", .{ name, count });
            return error.NegativeEntryCount;
        }
        if (count > max_interface_entries) {
            log("Provider.registerInterface: '{s}' declared {d} entries, over the {d} ceiling\n", .{ name, count, max_interface_entries });
            return error.TooManyEntries;
        }
        // A plugin may pass entries == NULL with a positive count.
        if (entries == null and count > 0) {
            log("Provider.registerInterface: '{s}' declared {d} entries with no array\n", .{ name, count });
            return error.MissingEntryArray;
        }
        const entry_count: usize = @intCast(count);
        const iface = try Interface.init(self.allocator, name);
        // An OOM before the append must not leak it or its duped names.
        errdefer iface.deinit();
        const rib_entries: [*]WireInterfaceEntry = if (entry_count == 0) undefined else @ptrCast(@alignCast(entries.?));
        var i: usize = 0;
        var unnamed: usize = 0;
        while (i < entry_count) : (i += 1) {
            const entry = rib_entries[i];
            if (entry.name) |entry_name| {
                // Bounded terminator search: an unterminated plugin name
                // would read past the module's data. A name hitting the
                // ceiling is reported and dropped, not truncated.
                const bounded = entry_name[0..max_interface_name_bytes];
                const term = std.mem.indexOfScalar(u8, bounded, 0) orelse {
                    log("Provider.registerInterface: '{s}' entry {d} of {d} has an unterminated name; the entry is dropped\n", .{ name, i, entry_count });
                    unnamed += 1;
                    continue;
                };
                try iface.add(bounded[0..term], entry.token, entryTypeFromWire(entry.entry_type), entry.subtype);
            } else {
                unnamed += 1;
            }
        }
        // The partial interface is still installed with its named entries;
        // log the drop, or a plugin dispatching through an unnamed slot's
        // token never learns which capability it lost.
        if (unnamed > 0) {
            log("Provider.registerInterface: '{s}' registered {d} of {d} entries; {d} carried no usable name\n", .{ name, entry_count - unnamed, entry_count, unnamed });
        }
        // A repeat of the same registration (a retried plugin load, a chunk
        // of RIB_Main running twice) is one interface, not two: keep the
        // first and answer with its handle. Same name with different entries
        // stays a second registration, as before.
        for (self.interfaces.items) |existing| {
            if (interfacesEqual(existing, iface)) {
                log("Provider.registerInterface: '{s}' is already registered with these entries; the first registration is kept\n", .{name});
                const kept = existing;
                iface.deinit();
                return kept;
            }
        }
        if (self.interfaces.items.len >= max_registered_interfaces) {
            log("Provider.registerInterface: '{s}' already holds {d} interfaces (the ceiling); the registration is refused\n", .{ name, self.interfaces.items.len });
            return error.TooManyInterfaces;
        }
        // Wrapping would reuse a handle.
        if (self.next_handle == std.math.maxInt(usize)) return error.InterfaceHandlesExhausted;
        iface.handle = self.next_handle;
        self.next_handle += 1;
        try self.interfaces.append(self.allocator, iface);
        return iface;
    }

    /// True when `a` and `b` name the same interface with the same entries
    /// in the same order; the dedup key `registerInterface` runs repeats on.
    fn interfacesEqual(a: *Interface, b: *Interface) bool {
        if (!textkey.eqlFolded(a.name, b.name)) return false;
        if (a.order.items.len != b.order.items.len) return false;
        for (a.order.items, b.order.items) |ea, eb| {
            if (!textkey.eqlFolded(ea.name, eb.name)) return false;
            if (ea.token != eb.token or ea.entry_type != eb.entry_type or ea.subtype != eb.subtype) return false;
        }
        return true;
    }

    /// Number of open images. Not SDK: tests use it to prove a second open of
    /// one image loads one module and closing every open empties the registry.
    pub fn openImageCount() usize {
        g_image_mutex.lockUncancelable(io);
        defer g_image_mutex.unlock(io);
        return g_image_providers.items.len;
    }

    /// The identity an in-memory plugin image is opened under, from its bytes.
    pub fn imageKeyOf(image: []const u8) ImageKey {
        var key: ImageKey = .{};
        std.crypto.hash.sha2.Sha256.hash(image, &key.digest, .{});
        return key;
    }

    /// True when `path` names the module this provider was loaded from.
    /// Callers pass the resolved form (see
    /// fs_compat.maybeResolveCaseInsensitivePath); on Windows the compare also
    /// folds separator and case, so an unresolvable path still matches.
    pub fn matchesSourcePath(self: *const Provider, path: []const u8) bool {
        const sp = self.source_path orelse return false;
        return fs_compat.pathEql(sp, path);
    }

    /// Publish this provider for image `key`, or return the provider already
    /// loaded from those bytes with a reference taken for this open; the
    /// caller then unloads its own copy and returns that one.
    ///
    /// Check-then-act runs under one lock so two opens of one image yield one
    /// module: writing the temp image and running RIB_Main take arbitrarily
    /// long, so concurrent opens both pass any check made before loading.
    pub fn publishImage(self: *Provider, key: ImageKey) *Provider {
        g_image_mutex.lockUncancelable(io);
        defer g_image_mutex.unlock(io);
        for (g_image_providers.items) |p| {
            if (p.image_key) |k| {
                if (std.meta.eql(k, key)) {
                    p.image_refs += 1;
                    return p;
                }
            }
        }
        if (g_image_providers.items.len >= max_open_images) {
            // Refuse tracking, not the open: the caller still gets its own
            // loaded copy and unloads it on close, so nothing leaks past
            // the ceiling. The key stays unset, so releaseImage/deinit
            // treat this copy as never published.
            log("Provider.publishImage: {d} plugin images are already open (the ceiling); this copy stays untracked and a repeat open reloads it\n", .{g_image_providers.items.len});
            return self;
        }
        self.image_key = key;
        self.image_refs = 1;
        g_image_providers.append(image_registry_alloc, self) catch {
            // Roll back the claim: leaving key/refs set with no registry row
            // makes releaseImage count down a reference nobody tracks (never
            // the last one), so the caller never unloads or unlinks and the
            // module + temp image leak. Untracked is the refusal above: the
            // caller unloads this copy on close and a repeat open reloads.
            self.image_key = null;
            self.image_refs = 0;
            log("Provider.publishImage: cannot track the image provider; a repeated open of these bytes will load the module again\n", .{});
        };
        return self;
    }

    /// Drop one open of an in-memory image; true when it was the last (the
    /// caller then unloads the module and deletes its temp image). A repeat
    /// release after the last reference dropped is refused: the caller
    /// `AIL_close_ASI_provider` would otherwise unload and free again.
    /// `image_refs`/`image_key` alone cannot tell that repeat from the
    /// first release of a never-published copy (both read 0/null), so the
    /// handle registry's released set gates first, by address: `deinit`
    /// claims the entry, and a repeat finds it there. A repeat after a
    /// tracked last close also reads cleared here and keeps the old
    /// unlink-again path, which finds no registry entry to remove.
    pub fn releaseImage(self: *Provider) bool {
        g_image_mutex.lockUncancelable(io);
        defer g_image_mutex.unlock(io);
        if (handle_registry.isHandleReleased(.provider, @intFromPtr(self))) return false;
        if (self.image_refs == 0) return true;
        if (self.image_key == null) return true;
        if (self.image_refs > 1) {
            self.image_refs -= 1;
            return false;
        }
        self.unlinkFromImageRegistryLocked();
        return true;
    }

    /// Remove this provider from the open-image registry (last close or
    /// teardown), so a freed provider is never handed to a later open. The
    /// caller holds g_image_mutex.
    fn unlinkFromImageRegistryLocked(self: *Provider) void {
        for (g_image_providers.items, 0..) |p, i| {
            if (p == self) {
                _ = g_image_providers.swapRemove(i);
                break;
            }
        }
        self.image_key = null;
        self.image_refs = 0;
    }
};

/// One registered entry. `name` is a NUL-terminated copy owned by the
/// Interface and referenced by `index`, so its address is fixed for the
/// interface's lifetime (a rehash moves map-owned keys), and C callers may keep
/// the `*c` string RIB_enumerate_interface hands them.
pub const InterfaceEntry = struct {
    name: [:0]u8,
    token: usize,
    entry_type: RIB_ENTRY_TYPE,
    subtype: u32,
};

pub const Interface = struct {
    name: []const u8,
    /// Entries in registration order. RIB_enumerate_interface walks this, never
    /// `index`: hash-bucket order depends on rehash history, so identical runs
    /// could enumerate differently and a recorded run could not be replayed.
    order: std.ArrayListUnmanaged(InterfaceEntry) = .empty,
    /// Folded entry name -> index into `order`, for O(1) lookups by
    /// RIB_request_interface_entry and AIL_ASI_provider_attribute. Keys are
    /// owned folded copies (textkey), so an NFD or differently cased probe
    /// finds the NFC entry the registration spelled. The token lives only
    /// in `order`, so the two cannot disagree.
    index: std.StringHashMapUnmanaged(usize) = .empty,
    allocator: std.mem.Allocator,
    /// What RIB_unregister_interface takes. Assigned by
    /// Provider.registerInterface from a per-provider counter: unique within
    /// the provider and never reused.
    handle: usize = 0,

    pub fn init(allocator: std.mem.Allocator, name: []const u8) !*Interface {
        const duped = try allocator.dupe(u8, name);
        errdefer allocator.free(duped);
        const self = try allocator.create(Interface);
        // Guards the window where self is allocated but uninitialized.
        errdefer allocator.destroy(self);
        self.* = .{
            .name = duped,
            .allocator = allocator,
        };
        return self;
    }

    /// Adds an entry. Re-registering a name replaces its token, type, and
    /// subtype in place, keeping the first registration's enumeration position.
    /// Identity is the folded key, as every other name registry: an NFD or
    /// differently cased re-registration replaces the same entry.
    pub fn add(self: *Interface, name: []const u8, token: usize, entry_type: RIB_ENTRY_TYPE, subtype: u32) !void {
        const key = textkey.allocFolded(self.allocator, name) catch |err| {
            log("Interface.add: cannot copy the folded key for '{s}' ({any}); the entry is refused\n", .{ name, err });
            return err;
        };
        defer self.allocator.free(key);
        if (self.index.get(key)) |existing| {
            self.order.items[existing].token = token;
            self.order.items[existing].entry_type = entry_type;
            self.order.items[existing].subtype = subtype;
            return;
        }
        // The per-call ceiling in registerInterface bounds one call, not
        // the total: re-registering this interface with fresh names must
        // stop at the same bound instead of growing without limit.
        if (self.order.items.len >= @as(usize, @intCast(max_interface_entries))) {
            log("Interface.add: '{s}' already holds {d} entries (the ceiling); the registration is refused\n", .{ self.name, self.order.items.len });
            return error.TooManyInterfaceEntries;
        }
        const duped = try self.allocator.dupeSentinel(u8, name, 0);
        errdefer self.allocator.free(duped);
        try self.order.append(self.allocator, .{
            .name = duped,
            .token = token,
            .entry_type = entry_type,
            .subtype = subtype,
        });
        errdefer _ = self.order.pop();
        // The index owns a folded copy distinct from the enumeration name:
        // enumeration hands the registered spelling to C callers, lookups
        // fold the probe to the same key as the bank/event registries.
        const owned_key = try self.allocator.dupe(u8, key);
        errdefer self.allocator.free(owned_key);
        try self.index.put(self.allocator, owned_key, self.order.items.len - 1);
    }

    pub fn tokenFor(self: *const Interface, name: []const u8) ?usize {
        var buf: [128]u8 = undefined;
        const key = textkey.writeFoldedIfFits(&buf, name) orelse {
            // No heap: past the stack scratch this is a long name, and a
            // failed fold must not read as a miss (see tokenForType).
            const heap = textkey.allocFolded(self.allocator, name) catch |err| {
                log("Interface.tokenFor: cannot fold lookup name '{s}' ({any}); the entry reads as not found\n", .{ name, err });
                return null;
            };
            defer self.allocator.free(heap);
            const i = self.index.get(heap) orelse return null;
            return self.order.items[i].token;
        };
        const i = self.index.get(key) orelse return null;
        return self.order.items[i].token;
    }

    /// The token for `name` if registered as `want`, else null. A function and
    /// an attribute can share a name; a match of the wrong type is a miss.
    pub fn tokenForType(self: *const Interface, name: []const u8, want: RIB_ENTRY_TYPE) ?usize {
        var buf: [128]u8 = undefined;
        const key = textkey.writeFoldedIfFits(&buf, name) orelse {
            // A failed fold (out of memory) is not a miss: without this line
            // a registered entry past the 128-byte scratch reads as absent
            // under allocation pressure, indistinguishable from a name that
            // was never registered, with nothing in the log either.
            const heap = textkey.allocFolded(self.allocator, name) catch |err| {
                log("Interface.tokenForType: cannot fold lookup name '{s}' ({any}); the entry reads as not found\n", .{ name, err });
                return null;
            };
            defer self.allocator.free(heap);
            const i = self.index.get(heap) orelse return null;
            const entry = self.order.items[i];
            if (entry.entry_type != want) return null;
            return entry.token;
        };
        const i = self.index.get(key) orelse return null;
        const entry = self.order.items[i];
        if (entry.entry_type != want) return null;
        return entry.token;
    }

    /// The `i`th entry in registration order, or null past the end.
    pub fn entryAt(self: *const Interface, i: usize) ?InterfaceEntry {
        if (i >= self.order.items.len) return null;
        return self.order.items[i];
    }

    pub fn deinit(self: *Interface) void {
        for (self.order.items) |entry| self.allocator.free(entry.name);
        self.order.deinit(self.allocator);
        var key_it = self.index.keyIterator();
        while (key_it.next()) |key| self.allocator.free(key.*);
        self.index.deinit(self.allocator);
        self.allocator.free(self.name);
        self.allocator.destroy(self);
    }
};

const HPROVIDER = ?*anyopaque;

/// Identity of an in-memory plugin image; the open registry dedups on it.
/// SHA-256 of the content, not the buffer pointer: a different image at a
/// reused address is a different module. Hashed so the registry keeps no image
/// copies; cryptographic because the image is untrusted and a crafted
/// collision would run the wrong module.
const ImageKey = struct {
    digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = @splat(0),
};

// Providers open from an in-memory image, one entry per live open group. A
// repeated open of one image (a retry after a failed query, a wrapper that
// opens twice) gets the loaded module, as every other load path dedups on
// identity (plugin path, soundbank file, soundfont). Entries leave on the last
// close. Uses a process-stable allocator, as soundbank's registry does: the
// list outlives any provider, and the leak-checked test allocator would report
// its capacity as a leak.
var g_image_providers: std.ArrayListUnmanaged(*Provider) = .empty;
const image_registry_alloc = std.heap.page_allocator;
var g_image_mutex: std.Io.Mutex = .init;

/// RIB_INTERFACE_ENTRY as a module writes it, with entry_type as the raw U32
/// of mss.h. Reading a plugin-written value into the Zig enum when it is
/// neither variant is undefined behavior, so the untrusted array is read
/// through this view and converted at the boundary.
///
/// Declared at the end of the file, past every line docs/THREAT_MODEL.md
/// anchors into this one, so adding it moves no anchor.
const WireInterfaceEntry = extern struct {
    entry_type: u32,
    name: [*c]const u8,
    token: usize,
    subtype: u32,
};

comptime {
    // Drifted layout would read name and token from wrong offsets.
    if (@sizeOf(WireInterfaceEntry) != @sizeOf(RIB_INTERFACE_ENTRY) or
        @offsetOf(WireInterfaceEntry, "name") != @offsetOf(RIB_INTERFACE_ENTRY, "name") or
        @offsetOf(WireInterfaceEntry, "token") != @offsetOf(RIB_INTERFACE_ENTRY, "token") or
        @offsetOf(WireInterfaceEntry, "subtype") != @offsetOf(RIB_INTERFACE_ENTRY, "subtype"))
    {
        @compileError("WireInterfaceEntry layout drifted from RIB_INTERFACE_ENTRY");
    }
}

/// 1 is an attribute, anything else the SDK's function default, matching how
/// the RIB_* entry points read their `entry_type` argument.
pub fn entryTypeFromWire(value: u32) RIB_ENTRY_TYPE {
    return if (value == @backingInt(RIB_ENTRY_TYPE.RIB_ATTRIBUTE)) .RIB_ATTRIBUTE else .RIB_FUNCTION;
}

test "load refuses a path whose final component is a symlink" {
    // The no-follow check refuses the link before the loader sees it, so
    // the target stays unloaded.
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const t_io = std.Io.Threaded.global_single_threaded.io();
    const real = try tmp.dir.createFile(t_io, "real.asi", .{});
    try real.writeStreamingAll(t_io, "not a PE image");
    real.close(t_io);
    try tmp.dir.symLink(t_io, "real.asi", "planted.asi", .{});
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(t_io, &dir_buf);
    const dir_path = dir_buf[0..dir_len];
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const planted = try std.fmt.bufPrint(&path_buf, "{s}{c}planted.asi", .{ dir_path, std.fs.path.sep });
    try std.testing.expectError(error.PathAlreadyExists, Provider.load(std.testing.allocator, planted));
}

test "init stops at the live-provider ceiling" {
    const held = try testing.allocator.alloc(*Provider, max_live_providers);
    defer testing.allocator.free(held);
    var n: usize = 0;
    while (n < max_live_providers) : (n += 1) held[n] = try Provider.init(testing.allocator);
    try testing.expectError(error.TooManyProviders, Provider.init(testing.allocator));
    held[0].deinit();
    const again = try Provider.init(testing.allocator);
    again.deinit();
    for (held[1..]) |p| p.deinit();
}

test "boundedPluginString refuses an unterminated plugin string" {
    // A plugin name with no terminator within the bound (the pointer is
    // the plugin's to point anywhere) must refuse, not drive an unbounded
    // span read past the module's data. A terminated name inside the bound
    // still reads whole; one whose terminator sits at the bound refuses.
    var unterminated: [64]u8 = undefined;
    @memset(&unterminated, 'a');
    const raw: [*c]const u8 = &unterminated;
    try testing.expect(boundedPluginString(raw, 16) == null);
    var terminated: [64]u8 = undefined;
    @memset(&terminated, 'b');
    terminated[3] = 0;
    const hit = boundedPluginString(&terminated, 16).?;
    try testing.expectEqualStrings("bbb", hit);
}

test "registerInterface stops at the interface ceiling" {
    // Registration appends a live interface freed only by unregister or
    // teardown, so a plugin registering distinct interfaces in a loop must
    // stop at the ceiling, with the refused registration's interface freed,
    // not appended. Identical repeats dedup instead (names differ here).
    const provider = try Provider.init(testing.allocator);
    defer provider.deinit();
    var n: usize = 0;
    while (n < max_registered_interfaces) : (n += 1) {
        var name_buf: [32]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buf, "test interface {d}", .{n});
        _ = try provider.registerInterface(name, 0, null);
    }
    var over_buf: [32]u8 = undefined;
    const over = try std.fmt.bufPrint(&over_buf, "test interface {d}", .{max_registered_interfaces});
    try testing.expectError(error.TooManyInterfaces, provider.registerInterface(over, 0, null));
    try testing.expectEqual(max_registered_interfaces, provider.interfaces.items.len);
}

test "publishImage stops tracking distinct images at the ceiling" {
    // Each tracked image pins a loaded module until its last close, so
    // opens of distinct bytes without closes must stop at the ceiling. The
    // copy past it stays usable and untracked: its key is never stamped, so
    // releaseImage answers last-close at once.
    const held = try testing.allocator.alloc(*Provider, max_open_images);
    defer testing.allocator.free(held);
    var n: usize = 0;
    while (n < max_open_images) : (n += 1) {
        const key = ImageKey{};
        held[n] = try Provider.init(testing.allocator);
        // Distinct keys: vary the first digest byte.
        var k = key;
        k.digest[0] = @intCast(n + 1);
        try testing.expectEqual(held[n], held[n].publishImage(k));
    }
    try testing.expectEqual(max_open_images, Provider.openImageCount());
    const extra = try Provider.init(testing.allocator);
    defer extra.deinit();
    const extra_key = ImageKey{};
    try testing.expectEqual(extra, extra.publishImage(extra_key));
    try testing.expectEqual(max_open_images, Provider.openImageCount());
    try testing.expect(extra.releaseImage());
    for (held) |prov| {
        try testing.expect(prov.releaseImage());
        prov.deinit();
    }
    try testing.expectEqual(@as(usize, 0), Provider.openImageCount());
}

test "publishImage append failure leaves provider untracked" {
    const solo = try Provider.init(testing.allocator);
    defer solo.deinit();
    try testing.expect(solo.image_key == null);
    try testing.expectEqual(@as(usize, 0), solo.image_refs);
    try testing.expect(solo.releaseImage());
}
