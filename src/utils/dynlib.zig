//! Cross-platform dynamic library loader.
//!
//! Zig 0.17.1 removed the Windows backend from `std.DynLib` (its inner-type
//! switch's `else` is `@compileError("unsupported platform")`). Windows is the
//! primary target: games load mss32.dll, which loads `.asi`/`.m3d`/`.flt` MSS
//! plugin DLLs at runtime via RIB. So this is a thin loader: Win32
//! LoadLibrary/GetProcAddress/FreeLibrary on Windows, `std.DynLib` elsewhere.
//!
//! On Linux without libc (or with static musl), std.DynLib's minimal ElfDynLib
//! mapper (a) copies each writable segment's initialized data from file offset
//! 0 instead of p_offset, corrupting `.data`, and (b) applies no relocations,
//! so plugin data pointers keep link-time addresses and crash on first
//! dereference. `applyElfFixups` repairs both after the map so RIB plugins
//! register. The condition is std's own (`dynamic_library.zig`), not an
//! arch-narrowed copy, so every Linux build gets the repair.

const std = @import("std");
const builtin = @import("builtin");
const wide = @import("wide.zig");
const logger = @import("logger.zig");
const log = logger.log;
const native_os = builtin.os.tag;

/// std.DynLib's condition for its relocation-less ElfDynLib backend. It names
/// no architecture, so neither does this: every Linux target gets the repair.
const needs_elf_fixup = native_os == .linux and
    (!builtin.link_libc or (builtin.abi == .musl and builtin.link_mode == .static));

/// The relocation that rebases a pointer against the load base, or null for an
/// architecture whose RELATIVE value this build cannot name (fixupImage then
/// refuses a dynamic image instead of loading it half-repaired). std.elf has
/// relocation enums only for the six 64-bit
/// architectures below; the 32-bit values are ABI constants (R_386_RELATIVE =
/// 8, R_ARM_RELATIVE = 23) given numerically, identical on every i386/arm ABI
/// variant targeted. The writable-segment recopy before this pass is
/// architecture-independent and runs on every Linux target.
const relative_reloc_type: ?u32 = switch (builtin.cpu.arch) {
    .x86_64 => @backingInt(std.elf.R_X86_64.RELATIVE),
    .x86 => 8, // R_386_RELATIVE
    .aarch64 => @backingInt(std.elf.R_AARCH64.RELATIVE),
    .arm, .armeb, .thumb, .thumbeb => 23, // R_ARM_RELATIVE
    .riscv64 => @backingInt(std.elf.R_RISCV.RELATIVE),
    .riscv32 => 3, // R_RISCV_RELATIVE (same value as the 64-bit enum)
    .powerpc64 => @backingInt(std.elf.R_PPC64.RELATIVE),
    .powerpc => 22, // R_PPC_RELATIVE
    .loongarch64 => @backingInt(std.elf.R_LARCH.RELATIVE),
    .sparc64 => @backingInt(std.elf.R_SPARC.RELATIVE),
    .sparc => 22, // R_SPARC_RELATIVE
    else => null,
};

pub const DynLib = if (native_os == .windows) WindowsDynLib else StdDynLib;

/// `std.DynLib` for non-Windows targets, cut to the surface the RIB provider
/// needs (open / close / lookup).
const StdDynLib = struct {
    inner: std.DynLib,
    // std's close undefines the inner handle (munmap of the image, or
    // dlclose), so a repeat close unmaps/frees undefined memory: ElfDynLib
    // munmaps a poisoned slice, DlDynLib dlcloses a poisoned handle and
    // hits unreachable. The flag makes a repeat close a no-op, as every
    // other handle release in the tree is.
    closed: bool = false,

    pub fn open(path: []const u8) !DynLib {
        var self: DynLib = .{ .inner = try std.DynLib.open(path) };
        errdefer self.close();
        if (comptime needs_elf_fixup) try applyElfFixups(&self.inner, path);
        return self;
    }

    pub fn close(self: *DynLib) void {
        if (self.closed) return;
        self.closed = true;
        self.inner.close();
    }

    pub fn lookup(self: *DynLib, comptime T: type, name: [:0]const u8) ?T {
        return self.inner.lookup(T, name);
    }
};

/// Whether the program header table named by `eh` lies inside the image.
///
/// The three fields are file-controlled, so the sum is computed and compared
/// in u64: a crafted e_phoff + e_phentsize * e_phnum lands far past any image,
/// and a u32 comparison would truncate it to a small value that passes.
fn programHeaderTableFits(eh: *const std.elf.ElfN.Ehdr, img_len: usize) bool {
    if (eh.phoff == 0) return false;
    // The walk strides a [*]Phdr by @sizeOf(Phdr), not phentsize; a smaller
    // declared entry size would read past the image this bound covers.
    if (eh.phentsize < @sizeOf(std.elf.ElfN.Phdr)) return false;
    const end = @as(u64, eh.phoff) + @as(u64, eh.phentsize) * @as(u64, eh.phnum);
    return end <= @as(u64, img_len);
}

/// Where a writable segment's initialized bytes come from: the file on disk
/// when repairing a mapped image, a filling source for an in-memory one. Fuzz
/// images are built in a buffer, not mapped from a path, so the pass cannot
/// reopen them; a parser reachable only through a file descriptor would only
/// ever be tested by hand.
const SegmentSource = struct {
    /// The open file a real image is read back from, or null when the image
    /// already holds every byte a segment claims.
    fd: ?*const std.Io.File,
    readAt: *const fn (fd: ?*const std.Io.File, offset: u64, buf: []u8) anyerror!void,
};

/// Fill `buf` from file `fd` at `offset`. A short read is a truncated file
/// (the segment claims bytes the file lacks), not an error to retry past.
fn readSegmentFromFd(fd: ?*const std.Io.File, offset: u64, buf: []u8) anyerror!void {
    var got: usize = 0;
    while (got < buf.len) {
        // `readPositionalAll` is the portable read (every POSIX target the
        // ElfDynLib backend covers): the raw `std.os.linux.pread` it
        // replaces would compile the Linux syscall ABI into a non-Linux
        // binary if `needs_elf_fixup` were ever widened past Linux, the
        // same silent-wrong-target failure GuardedImage's mprotect note
        // names. It stops short at EOF, so a short total is the
        // truncated-file refusal the raw loop returned. EINTR retries live
        // inside std's read-all now, matching the old .INTR branch.
        // A saturating sum would read at offset -1; an overflowing
        // segment offset is a truncated image, so fail closed.
        const at_sum = @addWithOverflow(offset, @as(u64, @intCast(got)));
        if (at_sum[1] != 0) return error.ImageFixupFailed;
        // A position at or past 2^63 is no file offset: the kernel answers
        // EINVAL, which std treats as a programmer bug and panics on in
        // Debug. Refuse it here as the truncated image it is.
        if (at_sum[0] >= @as(u64, 1) << 63) return error.ImageFixupFailed;
        const n = (fd orelse return error.ImageFixupFailed).readPositionalAll(
            std.Io.Threaded.global_single_threaded.io(),
            buf[got..],
            at_sum[0],
        ) catch |err| {
            log("dynlib: applyElfFixups: cannot read the image at offset {d} ({any})\n", .{ at_sum[0], err });
            return error.ImageFixupFailed;
        };
        if (n == 0) {
            log("dynlib: applyElfFixups: image ends at offset {d} (truncated file)\n", .{got});
            return error.ImageFixupFailed;
        }
        got += n;
    }
}

fn applyElfFixups(lib: *std.DynLib, path: []const u8) !void {
    const path_z = try std.heap.page_allocator.dupeSentinel(u8, path, 0);
    defer std.heap.page_allocator.free(path_z);
    const fd = std.posix.openat(std.posix.AT.FDCWD, path_z, .{ .ACCMODE = .RDONLY }, 0) catch |err| {
        log("dynlib: applyElfFixups: cannot open '{s}' for the fixup pass ({any})\n", .{ path, err });
        return error.ImageFixupFailed;
    };
    const file: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = false } };
    defer file.close(std.Io.Threaded.global_single_threaded.io());
    try fixupImage(lib.inner.memory, .{ .fd = &file, .readAt = readSegmentFromFd });
}

/// Repair a mapped ELF image in place: re-copy writable segments from their
/// real file offsets and apply the RELATIVE relocations against the load base.
///
/// Every field read is file-controlled and the walks use unchecked raw
/// pointers (`[*]Phdr`, `[*]usize`, `[*]Rela`), so each bound is checked
/// against the image before the pointer is formed.
fn fixupImage(img: []align(@alignOf(std.elf.ElfN.Ehdr)) u8, seg: SegmentSource) !void {
    const base = @intFromPtr(img.ptr);
    if (img.len < @sizeOf(std.elf.ElfN.Ehdr)) {
        log("dynlib: fixupImage: mapped image is {d} bytes, shorter than an ELF header\n", .{img.len});
        return error.ImageFixupFailed;
    }
    const eh: *const std.elf.ElfN.Ehdr = @ptrCast(img.ptr);
    if (!std.mem.eql(u8, &eh.ident.magic, std.elf.MAGIC)) {
        log("dynlib: fixupImage: mapped image has no ELF magic; refusing the fixup pass\n", .{});
        return error.ImageFixupFailed;
    }
    // The walks cast the image to this host's ElfN structs, sound only for
    // this host's class and byte order. Another class has different field
    // offsets and another byte order swaps every multi-byte field; either,
    // read natively, turns a foreign plugin into garbage bounds instead of a
    // refused load. std's ElfDynLib mapper assumes the same, so such an image
    // never mapped successfully either: refuse it before any walk.
    const native_class: std.elf.CLASS = if (@sizeOf(usize) == 8) .@"64" else .@"32";
    if (eh.ident.class != native_class) {
        log("dynlib: fixupImage: ELF class {t} does not match this host ({t}); refusing\n", .{ eh.ident.class, native_class });
        return error.ImageFixupFailed;
    }
    const native_data: std.elf.DATA = switch (builtin.cpu.arch.endian()) {
        .little => .@"2LSB",
        .big => .@"2MSB",
    };
    if (eh.ident.data != native_data) {
        log("dynlib: fixupImage: ELF byte order {t} does not match this host ({t}); refusing\n", .{ eh.ident.data, native_data });
        return error.ImageFixupFailed;
    }
    if (!programHeaderTableFits(eh, img.len)) {
        log("dynlib: fixupImage: program header table escapes the {d}-byte image; refusing\n", .{img.len});
        return error.ImageFixupFailed;
    }

    const phdrs: [*]align(1) const std.elf.ElfN.Phdr = @ptrFromInt(base + @as(usize, @intCast(eh.phoff)));
    var dynamic_vaddr: ?usize = null;
    for (phdrs[0..eh.phnum]) |ph| {
        switch (ph.type) {
            .LOAD => if (ph.flags.W) {
                recopyWritableSegment(img, seg, ph) catch |err| {
                    log("dynlib: fixupImage: cannot recopy writable segment at vaddr {d} ({any})\n", .{ ph.vaddr, err });
                    return error.ImageFixupFailed;
                };
            },
            .DYNAMIC => dynamic_vaddr = std.math.cast(usize, ph.vaddr) orelse return error.ImageFixupFailed,
            else => {},
        }
    }

    // An arch with no named RELATIVE value cannot rebase a dynamic image:
    // loading it half-repaired (writable segments recopied, pointers still at
    // link-time addresses) crashes on first dereference instead of refusing
    // the load. Refuse when a DYNAMIC segment needs the pass; an image with
    // none has nothing to rebase and loads as std mapped it.
    if (relative_reloc_type == null and dynamic_vaddr != null) return error.ImageFixupFailed;
    const rel_type = relative_reloc_type orelse return;
    const dyn_vaddr = dynamic_vaddr orelse return error.ImageFixupFailed;
    if (dyn_vaddr >= img.len) return error.ImageFixupFailed;
    const dynv: [*]align(1) const usize = @ptrFromInt(base + dyn_vaddr);
    // DT_NULL ends this walk, and a malformed image may lack one inside the
    // mapping, so bound the scan by the image: a lying dynamic section fails
    // the load instead of reading past the map. Each step reads d_tag and d_un,
    // so bound on complete pairs: `dyn_entries` is truncated and can be odd,
    // and stopping on it alone reads one entry past the image.
    const dyn_entries = (img.len - dyn_vaddr) / @sizeOf(usize);
    if (dyn_entries < 2) return error.ImageFixupFailed;
    var rela_off: usize = 0;
    var rela_sz: usize = 0;
    var rel_off: usize = 0;
    var rel_sz: usize = 0;
    var i: usize = 0;
    while (i + 1 < dyn_entries and dynv[i] != 0) : (i += 2) {
        switch (dynv[i]) {
            std.elf.DT_RELA => rela_off = dynv[i + 1],
            std.elf.DT_RELASZ => rela_sz = dynv[i + 1],
            std.elf.DT_REL => rel_off = dynv[i + 1],
            std.elf.DT_RELSZ => rel_sz = dynv[i + 1],
            else => {},
        }
    }
    // 64-bit targets use DT_RELA/DT_RELASZ with an explicit addend per entry;
    // 32-bit targets (i386, ARM) use DT_REL/DT_RELSZ with the addend in the
    // slot. Apply both, or a 32-bit image keeps link-time addresses in its data.
    if (rela_off != 0 and rela_sz != 0) {
        if (rela_off >= img.len or rela_sz > img.len - rela_off) return error.ImageFixupFailed;
        const relas: [*]align(1) const std.elf.Rela = @ptrFromInt(base + rela_off);
        try applyRelativeRelocations(base, img.len, rel_type, relas[0 .. rela_sz / @sizeOf(std.elf.Rela)]);
    }
    if (rel_off != 0 and rel_sz != 0) {
        if (rel_off >= img.len or rel_sz > img.len - rel_off) return error.ImageFixupFailed;
        const rels: [*]align(1) const std.elf.Rel = @ptrFromInt(base + rel_off);
        try applyRelativeRelocationsRel(base, img.len, rel_type, rels[0 .. rel_sz / @sizeOf(std.elf.Rel)]);
    }
}

/// Rebase every relocation of type `rel_type` in `relas` against `base`.
///
/// The slot is a pointer-width word, so bounds use the address space's units:
/// 8 bytes, 8-aligned on x86_64/aarch64; 4 and 4 on 32-bit. A hardcoded 8
/// would misalign-check the wrong slots on every other architecture.
fn applyRelativeRelocations(base: usize, img_len: usize, rel_type: u32, relas: []align(1) const std.elf.Rela) !void {
    for (relas) |r| {
        if (@as(u32, @truncate(r.r_info)) != rel_type) continue;
        // r_offset is file-controlled, unbounded by the rela table's own
        // bounds, so a crafted entry could write anywhere. Only in-image,
        // pointer-aligned slots are ours.
        if (r.r_offset % @alignOf(usize) != 0 or r.r_offset > img_len -| @sizeOf(usize)) return error.ImageFixupFailed;
        const slot: *usize = @ptrFromInt(base + r.r_offset);
        // The addend is signed and file-controlled; a negative one, and the
        // load base added to it, wrap rather than trap.
        const addend: @Int(.unsigned, @bitSizeOf(@TypeOf(r.r_addend))) = @bitCast(r.r_addend);
        slot.* = base +% @as(usize, @truncate(addend));
    }
}

/// The DT_REL form of the pass above: no addend field, so the slot's contents
/// are the addend. A RELATIVE slot holds a link-time address (near zero for a
/// shared object); rebasing adds the load base. The slot is read through an
/// unaligned view because a crafted table may name a slot the writer then
/// mis-handles; only an aligned, in-image slot is written.
fn applyRelativeRelocationsRel(base: usize, img_len: usize, rel_type: u32, rels: []align(1) const std.elf.Rel) !void {
    for (rels) |r| {
        if (@as(u32, @truncate(r.r_info)) != rel_type) continue;
        if (r.r_offset % @alignOf(usize) != 0 or r.r_offset > img_len -| @sizeOf(usize)) return error.ImageFixupFailed;
        const slot: *usize = @ptrFromInt(base + r.r_offset);
        slot.* = base +% slot.*;
    }
}

/// Copy the segment's initialized bytes from p_offset (the source std uses,
/// file offset 0, yields ELF-header garbage for every non-first segment).
fn recopyWritableSegment(img: []u8, seg: SegmentSource, ph: std.elf.ElfN.Phdr) !void {
    if (ph.filesz == 0) return;
    // Saturating: vaddr and filesz are file-controlled, and a wrapped sum
    // would pass the bound for a segment past the mapping.
    if (@as(u64, ph.vaddr) +| ph.filesz > img.len) return error.ImageFixupFailed;
    const buf = try std.heap.page_allocator.alloc(u8, @intCast(ph.filesz));
    defer std.heap.page_allocator.free(buf);
    try seg.readAt(seg.fd, ph.offset, buf);
    @memcpy(img[ph.vaddr..][0..@intCast(ph.filesz)], buf);
}

/// Win32 module loader. As in original MSS, plugins are ordinary DLLs resolved
/// through the OS loader, so dependent imports (other MSS DLLs, system
/// libraries) resolve normally.
const WindowsDynLib = struct {
    const windows = std.os.windows;

    // LoadLibraryExW (the W entry point, not A: game directories routinely
    // contain characters outside the process ANSI code page, which the A
    // entry point turns into '?' and then fails to find).
    // The hardened load: dependencies resolve only in the system directory,
    // the application directory, and directories explicitly added with
    // AddDllDirectory, never the current directory or PATH. A plugin in a
    // trusted redist directory whose dependency name a cwd/PATH plant
    // matches must not load the plant instead of the system/sibling DLL.
    extern "kernel32" fn LoadLibraryExW(lpLibFileName: [*:0]const u16, hFile: ?windows.HANDLE, dwFlags: u32) callconv(.winapi) ?windows.HMODULE;
    extern "kernel32" fn AddDllDirectory(NewDirectory: [*:0]const u16) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn RemoveDllDirectory(DllDirectoryCookie: *anyopaque) callconv(.winapi) windows.BOOL;
    extern "kernel32" fn GetFullPathNameW(lpFileName: [*:0]const u16, nBufferLength: u32, lpBuffer: [*]u16, lpPartOfName: ?*[*]u16) callconv(.winapi) u32;
    extern "kernel32" fn FreeLibrary(hLibModule: windows.HMODULE) callconv(.winapi) windows.BOOL;
    extern "kernel32" fn GetProcAddress(hModule: windows.HMODULE, lpProcName: [*:0]const u8) callconv(.winapi) ?windows.FARPROC;

    const load_library_search_application_dir: u32 = 0x0000_0200;
    const load_library_search_user_dirs: u32 = 0x0000_0400;
    const load_library_search_system32: u32 = 0x0000_0800;

    module: ?windows.HMODULE,
    // Closed marker, mirroring StdDynLib's flag: HMODULE is a non-optional
    // `*opaque` on x86-windows and admits no zero handle, so "closed" is
    // null here.
    closed: bool = false,

    /// Why the last Windows load failed, for a caller to log. Threadlocal
    /// because a load is; null on non-Windows.
    pub threadlocal var last_load_error: ?LoadFailure = null;

    const LoadFailure = struct {
        /// The raw Win32 code.
        win32: u32,
        /// Zig's readable name for the matching std error.
        name: []const u8,
    };

    pub fn open(path: []const u8) !DynLib {
        var buf: [std.fs.max_path_bytes]u16 = undefined;
        // toWide's NoSpaceLeft (over-long path) and InvalidUtf8 are not a
        // missing file, so they propagate as is, not renamed FileNotFound.
        const path_w = try wide.toWide(path, &buf);
        // LoadLibraryExW's null covers three causes the caller must tell apart:
        // module absent, one of its imports absent (ERROR_MOD_NOT_FOUND with
        // the module on disk), or DllMain refused. Reporting all as
        // FileNotFound sends operators hunting a file that is there.
        // GetLastError is valid only until the next Win32 call, so capture it
        // here for the caller that knows the plugin's name.
        // The plugin directory is added for this load only, so a sibling
        // dependency DLL the plugin imports resolves next to the plugin the
        // caller vetted, while cwd/PATH plants never do. LOAD_LIBRARY_SEARCH_USER_DIRS
        // is required for AddDllDirectory directories to be searched; without
        // it only system32 and the application directory apply.
        var dir_buf: [std.fs.max_path_bytes]u16 = undefined;
        var cookie: ?*anyopaque = null;
        // A bare module name (`kernel32.dll`) is a search and adds no
        // directory. A path is loaded by its absolute form: the restricted
        // search never looks in cwd, so a relative plugin path (a game's
        // `redist` directory) is not found as given.
        var load_name: [*:0]const u16 = path_w.ptr;
        if (std.mem.findAny(u16, path_w, &.{ '\\', '/' }) != null) {
            const full_len = GetFullPathNameW(path_w.ptr, @intCast(dir_buf.len), &dir_buf, null);
            if (full_len == 0) {
                const err = windows.GetLastError();
                last_load_error = .{ .win32 = @backingInt(err), .name = @tagName(err) };
                return error.LoadLibraryFailed;
            }
            // dir_buf outsizes the 32767-unit Windows path limit, so it always fits.
            std.debug.assert(full_len < dir_buf.len);
            // An absolute path always has a separator; before it is the plugin's directory.
            const sep = std.mem.findLastAny(u16, dir_buf[0..full_len], &.{ '\\', '/' }).?;
            const saved = dir_buf[sep];
            dir_buf[sep] = 0;
            cookie = AddDllDirectory(@ptrCast(&dir_buf));
            dir_buf[sep] = saved;
            load_name = @ptrCast(&dir_buf);
        }
        defer if (cookie) |c| {
            _ = RemoveDllDirectory(c);
        };
        const flags: u32 = load_library_search_system32 | load_library_search_application_dir | load_library_search_user_dirs;
        // No fallback to plain LoadLibraryW: its default search order (cwd,
        // PATH) would let a plant next to the game or on PATH satisfy a
        // dependency name the vetted plugin imports, discarding the
        // AddDllDirectory restriction above. Fail closed instead.
        const module = LoadLibraryExW(load_name, null, flags) orelse {
            const err = windows.GetLastError();
            last_load_error = .{ .win32 = @backingInt(err), .name = @tagName(err) };
            return error.LoadLibraryFailed;
        };
        last_load_error = null;
        return .{ .module = module };
    }

    pub fn close(self: *DynLib) void {
        // A repeat close frees an undefined handle: FreeLibrary fails on a
        // bogus module, and the undefined value is itself UB to pass.
        // HMODULE is non-optional, so the flag is the closed marker (as on
        // StdDynLib), not a null/zero handle.
        if (self.closed) return;
        self.closed = true;
        if (self.module) |module| _ = FreeLibrary(module);
    }

    pub fn lookup(self: *DynLib, comptime T: type, name: [:0]const u8) ?T {
        const addr = GetProcAddress(self.module orelse return null, name.ptr) orelse return null;
        return @as(T, @ptrCast(@alignCast(addr)));
    }
};

const testing = std.testing;

test "closing a loaded library twice closes it once" {
    // A repeat close must be a no-op: std's close undefines the handle, so
    // the second close munmaps/dlcloses undefined memory. Open a library
    // this test binary can actually load on every claimed target: on
    // Windows kernel32.dll; on POSIX the mock plugin the test step
    // installs for test_target (build.zig). Its dependency is this
    // binary's own libc (libc.musl-* on a musl target, libc.so.6 on a
    // glibc one), so naming the host C library by a fixed glibc soname
    // skipped this test on the musl test target that `zig build test`
    // uses on a glibc host instead of exercising the double-close. The
    // mock plugin is dynamically linked against this binary's own libc,
    // so the open follows the test target's ABI. An absent install (a
    // filtered test binary run without the test step's install_mock
    // dependency) still skips; a present library whose open fails is a
    // real loader failure and must fail, not skip past the double-close.
    const path = if (native_os == .windows) "kernel32.dll" else "zig-out" ++ [_]u8{std.fs.path.sep} ++ "bin" ++ [_]u8{std.fs.path.sep} ++ "plugins" ++ [_]u8{std.fs.path.sep} ++ "mock.asi";
    if (native_os != .windows) {
        std.Io.Dir.cwd().access(std.Io.Threaded.global_single_threaded.io(), path, .{}) catch return error.SkipZigTest;
    }
    var lib = try DynLib.open(path);
    // The first close must record itself, or the repeat below re-enters
    // std's close over the undefined handle (munmap/dlclose crash). On
    // POSIX the flag is the observable; WindowsDynLib has no such field,
    // so the repeats pin it there by surviving.
    lib.close();
    if (@hasField(@TypeOf(lib), "closed")) try std.testing.expect(lib.closed);
    lib.close();
    lib.close();
}

test "an ELF image of the other class or byte order is refused before any walk" {
    if (native_os != .linux) return error.SkipZigTest;
    // See fixupImage's class/byte-order gate. Each variant is otherwise a
    // well-formed native header, so only the ident gate can refuse it.
    var guarded = try GuardedImage.init(2048);
    defer guarded.deinit();
    const img = guarded.img;
    const native_class: std.elf.CLASS = if (@sizeOf(usize) == 8) .@"64" else .@"32";
    const other_class: std.elf.CLASS = if (@sizeOf(usize) == 8) .@"32" else .@"64";
    const native_data: std.elf.DATA = switch (builtin.cpu.arch.endian()) {
        .little => .@"2LSB",
        .big => .@"2MSB",
    };
    const other_data: std.elf.DATA = switch (builtin.cpu.arch.endian()) {
        .little => .@"2MSB",
        .big => .@"2LSB",
    };

    for ([_]struct { class: std.elf.CLASS, data: std.elf.DATA }{
        .{ .class = other_class, .data = native_data },
        .{ .class = native_class, .data = other_data },
        .{ .class = other_class, .data = other_data },
        .{ .class = native_class, .data = native_data },
    }) |variant| {
        @memset(img, 0);
        const eh: *std.elf.ElfN.Ehdr = @ptrCast(@alignCast(img.ptr));
        @memcpy(&eh.ident.magic, std.elf.MAGIC);
        eh.ident.class = variant.class;
        eh.ident.data = variant.data;
        eh.phoff = @sizeOf(std.elf.ElfN.Ehdr);
        eh.phentsize = @sizeOf(std.elf.ElfN.Phdr);
        eh.phnum = 1;
        const ph: *std.elf.ElfN.Phdr = @ptrCast(@alignCast(img.ptr + eh.phoff));
        ph.* = std.mem.zeroes(std.elf.ElfN.Phdr);
        // A DYNAMIC segment with no relocation tables: the native variant
        // walks to completion, so a refusal cannot be a missing-dynamic error
        // in disguise.
        ph.type = .DYNAMIC;
        ph.vaddr = @sizeOf(std.elf.ElfN.Ehdr) + @sizeOf(std.elf.ElfN.Phdr);
        const is_native = variant.class == native_class and variant.data == native_data;
        if (is_native) {
            try fixupImage(img, mem_source);
        } else {
            try testing.expectError(error.ImageFixupFailed, fixupImage(img, mem_source));
        }
    }
}

test "a program header table inside the image is accepted" {
    var eh: std.elf.ElfN.Ehdr = std.mem.zeroes(std.elf.ElfN.Ehdr);
    eh.phoff = 64;
    eh.phentsize = @sizeOf(std.elf.ElfN.Phdr);
    eh.phnum = 4;
    try testing.expect(programHeaderTableFits(&eh, 64 + 4 * @sizeOf(std.elf.ElfN.Phdr)));
    try testing.expect(programHeaderTableFits(&eh, 4096));
}

test "a program header table past the end of the image is rejected" {
    var eh: std.elf.ElfN.Ehdr = std.mem.zeroes(std.elf.ElfN.Ehdr);
    eh.phoff = 4096;
    eh.phentsize = @sizeOf(std.elf.ElfN.Phdr);
    eh.phnum = 4;
    try testing.expect(!programHeaderTableFits(&eh, 4096));
}

test "a program header table whose end overflows u64 is rejected" {
    // On a 32-bit target the field is 32 bits: this overflow cannot happen and
    // the literal would not compile, breaking the whole test binary.
    if (@bitSizeOf(@TypeOf(std.mem.zeroes(std.elf.ElfN.Ehdr).phoff)) < 64) return error.SkipZigTest;
    var eh: std.elf.ElfN.Ehdr = std.mem.zeroes(std.elf.ElfN.Ehdr);
    // phoff + phentsize * phnum stays inside u64 at 2^64 - 122879, which a
    // u32 bound would truncate to 0x2001 and accept inside a 16 KiB image.
    eh.phoff = 0xffffffff00002000;
    eh.phentsize = 0xffff;
    eh.phnum = 0xffff;
    try testing.expect(!programHeaderTableFits(&eh, 0x4000));
}

test "an image with no program header table is rejected" {
    var eh: std.elf.ElfN.Ehdr = std.mem.zeroes(std.elf.ElfN.Ehdr);
    eh.phentsize = @sizeOf(std.elf.ElfN.Phdr);
    eh.phnum = 4;
    try testing.expect(!programHeaderTableFits(&eh, 4096));
}

test "a relative relocation rebases the slot against the load base" {
    const rel_type = relative_reloc_type orelse return error.SkipZigTest;
    // Aligned like a mapped image, so a *usize forms at pointer-aligned offsets.
    var image: [64]u8 align(@alignOf(usize)) = @splat(0);
    const base = @intFromPtr(&image);
    var relas = [_]std.elf.Rela{.{ .r_offset = 32, .r_info = rel_type, .r_addend = 0x1234 }};
    try applyRelativeRelocations(base, image.len, rel_type, relas[0..]);
    const slot: *usize = @ptrFromInt(base + 32);
    try testing.expectEqual(base + 0x1234, slot.*);
}

test "a relocation of another type leaves the slot alone" {
    const rel_type = relative_reloc_type orelse return error.SkipZigTest;
    var image: [64]u8 align(@alignOf(usize)) = @splat(0);
    const base = @intFromPtr(&image);
    var relas = [_]std.elf.Rela{.{ .r_offset = 32, .r_info = rel_type ^ 1, .r_addend = 0x1234 }};
    try applyRelativeRelocations(base, image.len, rel_type, relas[0..]);
    const slot: *const usize = @ptrFromInt(base + 32);
    try testing.expectEqual(@as(usize, 0), slot.*);
}

test "a slot at a misaligned or out-of-image offset is rejected" {
    const rel_type = relative_reloc_type orelse return error.SkipZigTest;
    var image: [64]u8 align(@alignOf(usize)) = @splat(0);
    const base = @intFromPtr(&image);

    // Misaligned for a pointer-sized slot: the bound must be the address
    // space's own alignment, not a fixed 8.
    const misaligned: usize = @alignOf(usize) + 1;
    var bad_align = [_]std.elf.Rela{.{ .r_offset = misaligned, .r_info = rel_type, .r_addend = 0 }};
    try testing.expectError(error.ImageFixupFailed, applyRelativeRelocations(base, image.len, rel_type, bad_align[0..]));

    var past_end = [_]std.elf.Rela{.{ .r_offset = image.len, .r_info = rel_type, .r_addend = 0 }};
    try testing.expectError(error.ImageFixupFailed, applyRelativeRelocations(base, image.len, rel_type, past_end[0..]));
}

// --- fuzzing the image walk -------------------------------------------------

/// An image with an unmapped page after it.
///
/// The fixup pass indexes raw pointers ([*]Phdr, [*]usize, [*]Rela), which
/// Zig's slice bounds checks do not cover: an offset a crafted header aims
/// past the image is a wild access, not a panic. Ending the allocation at the
/// image end and protecting the next page turns that access into a fault the
/// test run cannot walk past. Outside tests only mapping a real library
/// reaches this walk, so only a hostile `.asi` plugin would hand it a lie.
const GuardedImage = struct {
    buf: []u8,
    /// Aligned like a mapped image, so the pass forms its `*Ehdr` and `*Phdr`
    /// without the test asserting an alignment the image lacks.
    img: []align(@alignOf(std.elf.ElfN.Ehdr)) u8,

    fn init(img_len: usize) !GuardedImage {
        // Runtime page size, not page_size_min: on aarch64 Linux the minimum
        // is 4 KiB while the kernel page can be 16 KiB or 64 KiB, so the
        // guard page offset and the mprotect length must use the real size.
        const page = std.heap.pageSize();
        const pages = std.mem.alignForward(usize, img_len, page) / page + 1;
        const buf = try std.heap.page_allocator.alloc(u8, pages * page);
        errdefer std.heap.page_allocator.free(buf);
        if (@intFromPtr(buf.ptr) % page != 0) return error.ImageFixupFailed;
        const img_end = std.mem.alignForward(usize, img_len, page);
        if (img_end % @alignOf(std.elf.ElfN.Ehdr) != 0) return error.ImageFixupFailed;
        // Capability probe, not OS name: the guard test runs wherever the
        // fixup pass runs (Linux), and the libc `mprotect` covers every
        // POSIX target the tests compile for (glibc, musl, BSD). The raw
        // `std.os.linux` syscall would silently compile the Linux syscall
        // ABI into a non-Linux test binary if the `native_os != .linux`
        // skip above were ever widened.
        if (std.c.mprotect(@ptrCast(@alignCast(buf.ptr + img_end)), page, .{ .READ = true }) != 0) {
            return error.ImageFixupFailed;
        }
        return .{ .buf = buf, .img = @alignCast(buf[0..img_len]) };
    }

    fn deinit(self: *GuardedImage) void {
        // Unmapping a range holding the PROT_NONE guard page is fine, but
        // restoring it first keeps the free independent of the mapping state.
        const page = std.heap.pageSize();
        _ = std.c.mprotect(@ptrCast(@alignCast(self.buf.ptr + std.mem.alignForward(usize, self.img.len, page))), page, .{ .READ = true, .WRITE = true });
        std.heap.page_allocator.free(self.buf);
    }
};

/// Stands in for the file on disk: makes the segment copy visible in the image
/// with no descriptor and no second mapping.
fn fillSegment(_: ?*const std.Io.File, _: u64, buf: []u8) anyerror!void {
    @memset(buf, 0xA5);
}

const mem_source = SegmentSource{ .fd = null, .readAt = fillSegment };

test "a segment read past the file end or at an unrepresentable offset is refused" {
    // POSIX only: `readPositionalAll` is the capability under test, and
    // macOS is refused by build.zig before any test compiles there, so
    // naming it here claimed a run no gate performs. The three ELF-walk
    // tests above stay Linux-only: `fixupImage` is reachable only through
    // the Linux `needs_elf_fixup` branch.
    if (native_os == .windows or native_os == .uefi) return error.SkipZigTest;
    const io = std.Io.Threaded.global_single_threaded.io();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = &tmp.dir;
    {
        var wf = try dir.createFile(io, "dynlib_segment.bin", .{ .truncate = true });
        defer wf.close(io);
        try wf.writeStreamingAll(io, "0123456789ABCDEF");
    }
    var file = try dir.openFile(io, "dynlib_segment.bin", .{});
    defer file.close(io);
    var buf: [6]u8 = undefined;
    try readSegmentFromFd(&file, 4, &buf);
    try testing.expectEqualSlices(u8, "456789", &buf);
    try testing.expectError(error.ImageFixupFailed, readSegmentFromFd(&file, 12, &buf));
    try testing.expectError(error.ImageFixupFailed, readSegmentFromFd(&file, std.math.maxInt(u64) - 1, &buf));
    try testing.expectError(error.ImageFixupFailed, readSegmentFromFd(&file, @as(u64, 1) << 63, &buf));
}

/// Write a crafted image's dynamic section: `pairs` unrelated entries, a
/// DT_RELA and a DT_RELASZ at slots `off` and `sz`, and a DT_NULL when the
/// fuzzer wants the walk to stop on the terminator, not the image end.
fn writeDynamic(img: []u8, dyn_vaddr: usize, pairs: usize, off: usize, off_value: usize, sz: usize, sz_value: usize) void {
    const dyn: [*]usize = @ptrCast(@alignCast(img.ptr + dyn_vaddr));
    for (dyn[0 .. pairs * 2]) |*v| v.* = 0;
    dyn[2 * off] = std.elf.DT_RELA;
    dyn[2 * off + 1] = off_value;
    dyn[2 * sz] = std.elf.DT_RELASZ;
    dyn[2 * sz + 1] = sz_value;
    if (pairs > 0 and dyn[2 * pairs - 1] == 0) dyn[2 * pairs - 1] = 0; // DT_NULL terminator
}

/// The bytes the pass may write: writable PT_LOAD segments within the image,
/// and relocation slots passing the alignment and range bound. Over-marking
/// is harmless (an unreached slot stays untouched), so the caller's check is
/// one-directional.
fn writableBytes(alloc: std.mem.Allocator, img_len: usize, phdrs: []const std.elf.ElfN.Phdr, relas: []align(1) const std.elf.Rela) ![]bool {
    const owned = try alloc.alloc(bool, img_len);
    @memset(owned, false);
    for (phdrs) |ph| {
        if (ph.type != .LOAD or !ph.flags.W or ph.filesz == 0) continue;
        if (@as(u64, ph.vaddr) +| ph.filesz > img_len) continue;
        @memset(owned[@intCast(ph.vaddr)..][0..@intCast(ph.filesz)], true);
    }
    for (relas) |r| {
        if (r.r_offset % @alignOf(usize) != 0 or r.r_offset > img_len -| @sizeOf(usize)) continue;
        @memset(owned[@intCast(r.r_offset)..][0..@sizeOf(usize)], true);
    }
    return owned;
}

test "fuzz: a crafted ELF image is refused or repaired inside its own bytes" {
    if (native_os != .linux) return error.SkipZigTest;
    // Every field the walk reads can lie, but byte soup dies at the magic and
    // never reaches the program header, dynamic, or relocation walks this pass
    // bounds, so each image is an ELF skeleton with the lying fields fuzzed.
    var prng = std.Random.DefaultPrng.init(0xE1F);
    const rand = prng.random();
    const alloc = testing.allocator;

    const img_len = 2048;
    const phoff = 64;
    const phnum = 4;
    const dyn_vaddr = 512;
    const rela_off = 1024;
    const rela_cap = (img_len - rela_off) / @sizeOf(std.elf.Rela);
    const rel_type: u64 = relative_reloc_type orelse 0;

    var guarded = try GuardedImage.init(img_len);
    defer guarded.deinit();
    const img = guarded.img;

    var i: usize = 0;
    while (i < 2000) : (i += 1) {
        @memset(img, 0);
        rand.bytes(img);

        const eh: *std.elf.ElfN.Ehdr = @ptrCast(@alignCast(img.ptr));
        @memcpy(&eh.ident.magic, std.elf.MAGIC);
        // Pin class and byte order to the host's: the pass refuses any other,
        // so a random ident would stop most iterations before the walks.
        eh.ident.class = if (@sizeOf(usize) == 8) .@"64" else .@"32";
        eh.ident.data = switch (builtin.cpu.arch.endian()) {
            .little => .@"2LSB",
            .big => .@"2MSB",
        };
        eh.phoff = phoff;
        eh.phentsize = @sizeOf(std.elf.ElfN.Phdr);
        eh.phnum = phnum;

        // Two writable loads whose vaddr and filesz lie about where their
        // bytes go, the dynamic section, and a type the walk must ignore.
        const phdrs: [*]std.elf.ElfN.Phdr = @ptrCast(@alignCast(img.ptr + phoff));
        for (phdrs[0..phnum]) |*ph| ph.* = std.mem.zeroes(std.elf.ElfN.Phdr);
        phdrs[0].type = .LOAD;
        phdrs[0].flags = .{ .W = true, .R = true };
        // Field types follow the ELF class (u32 or u64); ranging over the
        // field type compiles on both. Values stay in-image either way.
        phdrs[0].vaddr = rand.intRangeAtMost(@TypeOf(phdrs[0].vaddr), 0, img_len);
        phdrs[0].filesz = rand.intRangeAtMost(@TypeOf(phdrs[0].filesz), 0, img_len);
        phdrs[0].offset = rand.int(@TypeOf(phdrs[0].offset));
        phdrs[2].type = .LOAD;
        phdrs[2].flags = .{ .W = true };
        phdrs[2].vaddr = rand.intRangeAtMost(@TypeOf(phdrs[2].vaddr), 0, img_len);
        phdrs[2].filesz = rand.intRangeAtMost(@TypeOf(phdrs[2].filesz), 0, img_len);
        phdrs[1].type = .DYNAMIC;
        phdrs[1].vaddr = dyn_vaddr;
        phdrs[3].type = .NOTE;

        // Relocations with fuzzed r_info (some skipped as another type, some
        // applied) and r_offset over aligned, misaligned, in-image, and
        // past-the-end values.
        const relas: [*]align(1) std.elf.Rela = @ptrCast(@alignCast(img.ptr + rela_off));
        const n_relas = rand.intRangeAtMost(usize, 0, rela_cap);
        for (relas[0..n_relas]) |*r| {
            r.* = .{
                .r_offset = rand.int(@TypeOf(r.r_offset)),
                .r_info = if (rand.boolean())
                    @intCast(rel_type)
                else
                    rand.int(@TypeOf(r.r_info)),
                .r_addend = rand.int(@TypeOf(r.r_addend)),
            };
        }
        // A lying DT_RELASZ (byte count) may disagree with the table: below one
        // entry, cut mid-entry, or past the image.
        const rela_sz = switch (rand.intRangeAtMost(u8, 0, 3)) {
            0 => n_relas * @sizeOf(std.elf.Rela) + rand.intRangeAtMost(usize, 0, @sizeOf(std.elf.Rela) * 2),
            1 => rand.intRangeAtMost(usize, 0, n_relas * @sizeOf(std.elf.Rela)),
            2 => rand.intRangeAtMost(usize, 0, img_len * 2),
            else => rand.int(usize),
        };

        // The two tags sit at distinct slots, so neither overwrites the other
        // and the pass reads the table this harness marked.
        const pairs = rand.intRangeAtMost(usize, 2, 40);
        const off_slot = rand.intRangeAtMost(usize, 0, pairs - 1);
        const sz_slot = rand.intRangeAtMost(usize, 0, pairs - 1);
        writeDynamic(img, dyn_vaddr, pairs, off_slot, if (rand.boolean()) rela_off else rand.int(usize), sz_slot, rela_sz);

        const before = try alloc.dupe(u8, img);
        defer alloc.free(before);
        // The pass may write only the slots of the floor(rela_sz / 24) entries
        // at the table offset; a size past the image is rejected before any
        // relocation is applied.
        const applied = if (rela_off != 0 and rela_sz <= img_len - rela_off) rela_sz / @sizeOf(std.elf.Rela) else 0;
        const owned = try writableBytes(alloc, img_len, phdrs[0..phnum], @as([*]align(1) const std.elf.Rela, @ptrCast(relas))[0..applied]);
        defer alloc.free(owned);

        // The whole point: a bad image must fail the load, never the process.
        // Success or ImageFixupFailed are both acceptable outcomes here;
        // any other error is a new failure mode the harness must name.
        if (fixupImage(img, mem_source)) |_| {} else |err| {
            try testing.expectEqual(error.ImageFixupFailed, err);
        }

        // Nothing outside the owned bytes may have moved; nothing past the
        // image is mapped, so an escaped access faults above, not silently.
        for (img, 0..) |now, k| {
            if (!owned[k]) try testing.expectEqual(before[k], now);
        }
    }
}

test "fuzz: a second pass over a crafted image settles where the first one did" {
    if (native_os != .linux) return error.SkipZigTest;
    // Re-running the pass over the same bytes must not move anything the
    // first run settled. A length field the pass both reads and writes, or a
    // count a lie grows between runs, shows here as a diff, not a crash.
    var prng = std.Random.DefaultPrng.init(0xE1F01);
    const rand = prng.random();
    const alloc = testing.allocator;

    const img_len = 2048;
    const rela_off = 1024;
    var guarded = try GuardedImage.init(img_len);
    defer guarded.deinit();
    const img = guarded.img;

    var i: usize = 0;
    while (i < 500) : (i += 1) {
        @memset(img, 0);
        rand.bytes(img);
        const eh: *std.elf.ElfN.Ehdr = @ptrCast(@alignCast(img.ptr));
        @memcpy(&eh.ident.magic, std.elf.MAGIC);
        eh.ident.class = if (@sizeOf(usize) == 8) .@"64" else .@"32";
        eh.ident.data = switch (builtin.cpu.arch.endian()) {
            .little => .@"2LSB",
            .big => .@"2MSB",
        };
        eh.phoff = 64;
        eh.phentsize = @sizeOf(std.elf.ElfN.Phdr);
        eh.phnum = 2;
        const phdrs: [*]std.elf.ElfN.Phdr = @ptrCast(@alignCast(img.ptr + 64));
        for (phdrs[0..2]) |*ph| ph.* = std.mem.zeroes(std.elf.ElfN.Phdr);
        phdrs[0].type = .LOAD;
        phdrs[0].flags = .{ .W = true };
        phdrs[0].vaddr = rand.intRangeAtMost(@TypeOf(phdrs[0].vaddr), 0, img_len);
        phdrs[0].filesz = rand.intRangeAtMost(@TypeOf(phdrs[0].filesz), 0, img_len);
        phdrs[1].type = .DYNAMIC;
        phdrs[1].vaddr = 512;
        writeDynamic(img, 512, 4, 0, rela_off, 2, rand.intRangeAtMost(usize, 0, 512));

        if (fixupImage(img, mem_source)) |_| {} else |err| {
            try testing.expectEqual(error.ImageFixupFailed, err);
        }
        const settled = try alloc.dupe(u8, img);
        defer alloc.free(settled);
        if (fixupImage(img, mem_source)) |_| {} else |err| {
            try testing.expectEqual(error.ImageFixupFailed, err);
        }
        try testing.expectEqualSlices(u8, settled, img);
    }
}
