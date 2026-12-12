//! Pure path-safety gates for caller-named paths and file names.
//!
//! Leaf module: imports only std and builtin, so callers that must not pull
//! in the stateful root hub (and its mutable global allocator) can name a
//! gate directly. Same pattern as limits.zig and soundinfo.zig. `root.zig`
//! re-exports the public names (`openmiles.isSafeWritePath`,
//! `openmiles.isSafeProviderLibraryPath`, `openmiles.isSafePluginFilename`,
//! `openmiles.isPluginExtension`) so api/ and the tests keep their spelling.

const std = @import("std");
const builtin = @import("builtin");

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
        if (cp >= 0x206a and cp <= 0x206f) return true;
        if (cp == 0x2028 or cp == 0x2029) return true;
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
/// `~` directory component, an interior `.`/empty component, and a
/// drive-relative spelling depending on process state, not the name.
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
            // Interior "."/empty names the dir itself ("sub/./out.bin",
            // "a//b.bin") while reading otherwise; leading "" of a
            // POSIX-absolute path stays accepted, as provider gate below.
            if (component.len == 0 and component.ptr == path.ptr) continue;
            if (component.len == 0) return false;
            if (std.mem.eql(u8, component, ".")) return false;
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

const testing = std.testing;

test "provider library path and plugin filename gates refuse spoofed spellings" {
    // Security gates: each refused spelling names a different file (or
    // device) than it appears to, so admitting one loads attacker-chosen
    // code. The accept list pins the ordinary anchored plugin paths.
    for ([_][]const u8{
        "decoder.asi", // bare name: loader search order, not the named dir
        "./decoder.asi",
        "C:decoder.asi", // drive-relative: hangs off the cwd on that drive
        "\\decoder.asi", // root-relative on Windows
        "~/plugins/decoder.asi",
        "~root/plugins/decoder.asi",
        "sub:stream/decoder.asi",
        "plugins/decoder.asi:payload",
        "plugins/../decoder.asi",
        "plugins//decoder.asi",
        "plugins/./decoder.asi",
        "plugins/decoder.txt", // not a plugin extension
        "plugins/NUL.asi",
        "plugins/con .asi",
        "plugins/decoder.asi ",
        "plugins/decoder.asi.",
        "\\\\server\\share\\decoder.asi",
        "",
    }) |p| {
        try testing.expect(!isSafeProviderLibraryPath(p));
    }
    try testing.expect(isSafeProviderLibraryPath("plugins/decoder.asi"));
    try testing.expect(isSafeProviderLibraryPath("C:\\Games\\decoder.asi"));
    try testing.expect(isSafeProviderLibraryPath("C:/Games/decoder.asi"));
    if (@import("builtin").os.tag != .windows and @import("builtin").os.tag != .uefi) {
        try testing.expect(isSafeProviderLibraryPath("/opt/plugins/decoder.asi"));
    }
    for ([_][]const u8{
        "NUL.asi",      "con .asi",        "COM1.asi",     "lpt9.asi",     "decoder.asi:payload",
        "decoder..asi", "dir/decoder.asi", "decoder.asi ", "decoder.asi.", "sub\u{202e}decoder.asi",
    }) |n| {
        try testing.expect(!isSafePluginFilename(n));
    }
    try testing.expect(isSafePluginFilename("decoder.asi"));
    try testing.expect(isSafePluginFilename("COM0.asi")); // COM0/LPT0 name no device
    try testing.expect(isSafePluginFilename("console.asi"));
    try testing.expect(isPluginExtension("decoder.asi"));
    try testing.expect(isPluginExtension("decoder.ASI"));
    try testing.expect(!isPluginExtension("decoder.txt"));
    try testing.expect(!isPluginExtension("decoder"));
    try testing.expect(isPluginExtension(".asi")); // extension-only suffix still carries the extension
}

test "plugin filename gate refuses line-separator and deprecated bidi spellings" {
    // U+2028 splits log/display lines; U+206E reshapes digits. Same spoof
    // class as the U+202E case above, so the gate refuses both.
    try testing.expect(!isSafePluginFilename("sub\u{2028}decoder.asi"));
    try testing.expect(!isSafePluginFilename("sub\u{206e}decoder.asi"));
    try testing.expect(!isSafePluginFilename("sub\u{2029}decoder.asi"));
}
