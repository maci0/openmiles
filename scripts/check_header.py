#!/usr/bin/env python3
"""Check src/mss.h against the export table src/main.zig actually builds.

main.zig is the single source of truth for the mss32 export table: every
symbol with its stdcall stack size (4 bytes per argument on x86) and MSS
version range. mss.h declares a subset of it in C and can drift: a renamed
return type, a wrong argument count, or a declaration for a symbol a given
-Dmss-version build never exports all compile, then corrupt the stack or fail
to link.

The header's version guards are resolved once per supported version; each
resulting declaration is checked for:

  UNDECLARED  the header declares a symbol the export table never provides
  RETURN      the declared return type disagrees with the implementation
  PARAM       a scalar parameter's kind (S32/U32/F32, or a pointer to one)
              disagrees with the implementation; same stack size, so ARITY
              cannot see it, but the DLL reads the other kind's bits
  ARITY       the declared argument count does not match the export's stack size
  CONVENTION  the header's calling convention disagrees with the export's
  RANGE       the symbol is declared for a version range that does not export it
  NOTEXPORTED the symbol is never emitted, or is dropped from 8.0 on
  UNDEFINED   a macro is used in the header but never defined
  LAYOUT      a shared struct's field order disagrees with the implementation
  COMPILE     the header, with that version's guards resolved, is not valid C99

Symbols the header does not declare are listed at the end as a coverage count.
The header is a documented core subset, so that part is informational.
"""

import re
import subprocess
import sys
import tempfile
from pathlib import Path

from gate_common import (
    ROOT,
    checked_zig,
    deterministic_env,
    gate_parser,
    main_guard,
    prefix_map_flags,
)

PROG = "check_header.py"


MAIN_ZIG = ROOT / "src" / "main.zig"
MSS_H = ROOT / "src" / "mss.h"
ROOT_ZIG = ROOT / "src" / "root.zig"
# AILSOUNDINFO is defined in the utils leaf (root re-exports it).
SOUNDINFO_ZIG = ROOT / "src" / "utils" / "soundinfo.zig"

# Every value -Dmss-version accepts, as major*10+minor: the list mss.h
# validates OPENMILES_MSS_VERSION against; compile_problems catches drift.
SUPPORTED_VERSIONS = [30, 40, 50, 60, 61, 65, 66, 70, 80, 90]

# Plausible consumer values naming no build (a nonexistent minor, past the
# newest, an uninitialized define reading 0): each must fail to compile.
UNSUPPORTED_VERSIONS = [0, 45, 62, 91, 100]

# The encoding of 8.0: the first release that drops the symbols in
# REMOVED_AT_80 and switches MSS_RIB_CALL to __cdecl.
V8_0 = 80

# 9.0 renumbered the preference table; mss.h spells the layouts either side.
V9_CUTOFF = 90

# One entry per open #if in resolve_header: PENDING until a branch matches,
# TAKEN while it is live, DONE after so the rest of the chain is skipped.
PENDING, TAKEN, DONE = 0, 1, 2

# Name substrings main.zig's export loop drops from 8.0 on; declaring one is a
# link error. (Never-emitted names are main.zig's `never_export`, read by
# parse_never_export.)
REMOVED_AT_80 = [
    "redbook",
    "quick",
    "sequence",
    "DLS",
    "midiOut",
    "XMIDI",
    "midi_driver",
    "register_beat",
    "register_trigger",
    "register_sequence",
    "register_timbre",
    "register_prefix",
    "register_ICA",
    "channel_notes",
    "lock_channel",
    "release_channel",
    "send_channel_voice",
    "send_sysex",
    "controller_value",
    "branch_index",
    "wave_synthesizer",
    "map_sequence",
    "true_sequence",
]

DECL_RE = re.compile(
    r"^\s*(\S+)\s+(MSS_CALLBACK|MSS_RIB_CALL|MSS_CDECL)\s+"
    r"([A-Za-z0-9_]+)\((.*)\);\s*$"
)
IF_RE = re.compile(r"#if\s+(.*)$")
IF_ELIF_RE = re.compile(r"#(if|elif)\s+(.*)$")
ELIF_RE = re.compile(r"#elif\s+")
ELIF_STRIP_RE = re.compile(r"^#elif\s+")
GUARD_AT_LEAST_RE = re.compile(r"MSS_AT_LEAST\((\d+)\)")
GUARD_BEFORE_RE = re.compile(r"MSS_BEFORE\((\d+)\)")
GUARD_RANGE_RE = re.compile(r"MSS_AT_LEAST\((\d+)\)\s*&&\s*MSS_BEFORE\((\d+)\)")
EXPORT_NAME_RE = re.compile(r'\.name = "([A-Za-z0-9_]+)"')
EXPORT_STACK_RE = re.compile(r"\.stack_size = (\d+)")
EXPORT_VER_RE = re.compile(r"\.ver = (\d+)")
EXPORT_VER_MAX_RE = re.compile(r"\.ver_max = (\d+)")
EXPORT_SYMBOL_RE = re.compile(r'\.symbol = "([A-Za-z0-9_]+)"')
ZIG_FN_RE = re.compile(
    r"^pub fn ([A-Za-z0-9_]+)\(.*?callconv\(\.winapi\)\s+(.+?)\s*\{",
    re.MULTILINE,
)


def parse_exports(text):
    """Return {name: [(arity, ver, ver_max, cdecl), ...]} from main.zig.

    A name can repeat (AIL_init_sample changes arity across versions, RIB_*
    changes calling convention at 8.0), so every entry is kept and matched by
    version range. `symbol` is the implementing function of an alias.
    """
    exports = {}
    for line in text.splitlines():
        if ".name =" not in line:
            continue
        m = EXPORT_NAME_RE.search(line)
        if not m:
            continue
        name = m.group(1)
        stack = EXPORT_STACK_RE.search(line)
        if not stack:
            continue
        ver = EXPORT_VER_RE.search(line)
        ver_max = EXPORT_VER_MAX_RE.search(line)
        symbol = EXPORT_SYMBOL_RE.search(line)
        exports.setdefault(name, []).append(
            (
                int(stack.group(1)) // 4,
                int(ver.group(1)) if ver else 30,
                int(ver_max.group(1)) if ver_max else 999,
                ".cdecl = true" in line,
                symbol.group(1) if symbol else name,
            )
        )
    return exports


def eval_guard(expr, version):
    """Evaluate one MSS_AT_LEAST/MSS_BEFORE guard for `version`."""
    expr = expr.strip()
    m = GUARD_AT_LEAST_RE.fullmatch(expr)
    if m:
        return version >= int(m.group(1))
    m = GUARD_BEFORE_RE.fullmatch(expr)
    if m:
        return version < int(m.group(1))
    m = GUARD_RANGE_RE.fullmatch(expr)
    if m:
        return int(m.group(1)) <= version < int(m.group(2))
    # Not a version guard (e.g. _WIN32): include it so its declarations are
    # still checked.
    return True


# PLR0912: one branch per preprocessor directive, as cpp reads the file;
# fewer branches would have to reconstruct the #if/#elif/#else nesting.
def resolve_header(text, version):  # ruff: ignore[too-many-branches, complex-structure]
    """Return the declarations mss.h makes when OPENMILES_MSS_VERSION is `version`."""
    decls = []
    stack = []
    for raw in text.splitlines():
        line = raw.strip()
        m = IF_RE.match(line)
        if m:
            outer_live = all(s != DONE for s in stack)
            stack.append(TAKEN if (outer_live and eval_guard(m.group(1), version)) else PENDING)
            continue
        if ELIF_RE.match(line):
            if stack:
                if stack[-1] == PENDING and eval_guard(ELIF_STRIP_RE.sub("", line), version):
                    stack[-1] = TAKEN
                elif stack[-1] == TAKEN:
                    stack[-1] = DONE
            continue
        if line == "#else":
            if stack and stack[-1] == PENDING:
                stack[-1] = TAKEN
            elif stack:
                stack[-1] = DONE
            continue
        if line == "#endif":
            if stack:
                stack.pop()
            continue
        if any(s != TAKEN for s in stack):
            continue
        d = DECL_RE.match(raw)
        if d:
            decls.append((d.group(1), d.group(2), d.group(3), d.group(4)))
    return decls


def slot_count(params):
    """Stack slots `params` occupies on the x86 stdcall ABI.

    One argument is one four-byte slot, except a 64-bit value, which takes
    two. The v8/v9 event API passes queue IDs and instance filters as U64 by
    value; counting parameters alone would demand a `lo, hi` split.
    """
    params = params.strip()
    if params in {"", "void"}:
        return 0
    return sum(slot_width(arg) // 4 for arg in split_args(params))


def slot_width(arg):
    """Bytes one top-level parameter occupies: 8 for a U64, 4 otherwise."""
    declared_type = arg.strip().split(" ")[0].strip().rstrip("[]").lstrip("*")
    return 8 if declared_type == "U64" else 4


def split_args(params):
    """The top-level parameters of a declaration, commas inside ()/[]/{} ignored."""
    args = []
    depth = 0
    current = ""
    for ch in params:
        if ch in "([":
            depth += 1
        elif ch in ")]}":
            depth -= 1
        if ch == "," and depth == 0:
            args.append(current)
            current = ""
        else:
            current += ch
    args.append(current)
    return args


def parse_never_export(text):
    m = re.search(r"const never_export = \[_\]\[\]const u8\{(.*?)\};", text, re.DOTALL)
    if not m:
        return set()
    return set(re.findall(r'"([A-Za-z0-9_]+)"', m.group(1)))


def emitted(exports, never_export, name, version):
    """True when main.zig's export loop emits `name` for `version`."""
    if name in never_export:
        return False
    if version >= V8_0 and any(tok in name for tok in REMOVED_AT_80):
        return False
    return any(v[1] <= version <= v[2] for v in exports.get(name, ()))


def zig_returns():
    """Return {name: {return-class, ...}} for the winapi exports in src/api.

    The return class is what a C caller observes: char* declared void loses
    the value, and a signed -1 failure declared U32 reads as 4294967295.
    Pointer vs scalar matters; the specific pointer typedef does not.
    """
    rets = {}
    for src in sorted((ROOT / "src" / "api").glob("*.zig")):
        for m in ZIG_FN_RE.finditer(src.read_text(encoding="utf-8")):
            ret = m.group(2).strip()
            if ret == "void":
                cls = "void"
            elif ret == "i32":
                cls = "signed"
            elif ret == "u32":
                cls = "unsigned"
            elif ret == "f32":
                # Own class: the level, cutoff and distance getters return
                # F32, which "pointer" would misreport as a mismatch.
                cls = "float"
            else:
                cls = "pointer"
            rets.setdefault(m.group(1), set()).add(cls)
    return rets


# Scalar kinds whose C and Zig spellings must agree per parameter slot: an
# S32/F32 swap keeps the stack size, so ARITY passes while the DLL reads
# integer bits as a float (or the reverse) and every level is garbage.
PARAM_KINDS = {
    "S32": "i32",
    "U32": "u32",
    "F32": "f32",
    "S64": "i64",
    "U64": "u64",
}
ZIG_FN_PARAMS_RE = re.compile(
    r"^pub fn ([A-Za-z0-9_]+)\((.*?)\)\s+callconv\(\.winapi\)",
    re.MULTILINE,
)


def zig_param_kinds() -> dict[str, list[set[str]]]:
    """Return {name: [{kind, ...} per parameter]} for the winapi exports.

    Only exact scalar spellings are recorded (`name: i32`, `name: ?*f32`);
    handles, `anyopaque` and comptime parameters record an empty slot
    (unknown), so a header spelling the gate cannot map is never flagged.
    One entry per signature, merged by position when a name has variants.
    """
    kinds = {}
    for src in sorted((ROOT / "src" / "api").glob("*.zig")):
        for m in ZIG_FN_PARAMS_RE.finditer(src.read_text(encoding="utf-8")):
            slots = kinds.setdefault(m.group(1), [])
            for i, arg in enumerate(split_args(m.group(2))):
                kind = _zig_param_kind(arg)
                while len(slots) <= i:
                    slots.append(set())
                if kind is not None:
                    slots[i].add(kind)
    return kinds


def _zig_param_kind(arg: str) -> str | None:
    try:
        _name, ty = arg.split(":", 1)
    except ValueError:
        return None
    ty = ty.strip()
    if ty in {"i32", "u32", "f32", "i64", "u64"}:
        return ty
    if ty.startswith("?*") and ty[2:] in {"i32", "u32", "f32", "i64", "u64"}:
        return "*" + ty[2:]
    return None


def _c_param_kind(arg: str) -> str | None:
    """The Zig kind a header parameter spells, or None when unmapped."""
    arg = arg.strip()
    if not arg or arg == "void":
        return None
    is_ptr = "*" in arg
    declared = arg.split(" ")[0].lstrip("*")
    base = PARAM_KINDS.get(declared)
    if base is None:
        return None
    return "*" + base if is_ptr else base


def param_problems(version, name, params, impl_names, param_kinds) -> list[str]:
    """PARAM findings for one declaration against its live implementations."""
    if params.strip() in {"", "void"}:
        return []
    args = split_args(params)
    header_kinds = [_c_param_kind(a) for a in args]
    for impl in impl_names:
        slots = param_kinds.get(impl)
        if slots is None:
            continue
        for i, want in enumerate(header_kinds):
            if want is None or i >= len(slots) or not slots[i]:
                continue
            if want not in slots[i]:
                taken = "/".join(sorted(slots[i]))
                declared = args[i].strip()
                head = f"v{version} PARAM       {name} parameter {i + 1} '{declared}'"
                return [head + f" but the implementation takes '{taken}'"]
    return []


def c_return_class(ret):
    return {
        "void": "void",
        "S32": "signed",
        "U32": "unsigned",
        "F32": "float",
    }.get(ret, "pointer")


def undefined_macros(text):
    """Macros the header uses in a declaration but never #defines.

    A declaration guarded by or spelled with one still parses here, so only the
    missing definition reveals it; in C it is a syntax error or a calling
    convention silently expanding to nothing.
    """
    defined = set(re.findall(r"^#\s*define\s+([A-Za-z_][A-Za-z0-9_]*)", text, re.MULTILINE))
    used = set(re.findall(r"\bMSS_[A-Z][A-Z0-9_]*\b", text))
    return sorted(used - defined)


def decl_problems(version, decl, tables):
    """Return the problems one mss.h declaration has for `version`.

    `decl` is resolve_header's (return, convention, name, params) tuple.
    Checks run in the module docstring's order; the first missing-export
    finding ends the declaration, so it is reported once, not five times.
    """
    ret, conv, name, params = decl
    if name in tables["never_export"]:
        return [
            (
                f"v{version} NOTEXPORTED {name} is declared but main.zig lists it in "
                "never_export, so no build provides it"
            )
        ]
    if version >= V8_0 and any(tok in name for tok in REMOVED_AT_80):
        return [
            (f"v{version} NOTEXPORTED {name} is declared but main.zig drops '{name}' from 8.0 on")
        ]
    variants = tables["exports"].get(name)
    if not variants:
        return [f"v{version} UNDECLARED  {name} is not in the export table"]
    live = [v for v in variants if v[1] <= version <= v[2]]
    if not live:
        return [f"v{version} RANGE       {name} is declared but no v{version} export provides it"]

    problems = []
    arities = {v[0] for v in live}
    header_slots = slot_count(params)
    if header_slots not in arities:
        problems.append(
            f"v{version} ARITY       {name} takes {header_slots} stack slots in the header, "
            f"export expects {'/'.join(str(a) for a in sorted(arities))}"
        )
    impl = set()
    for v in live:
        impl |= tables["rets"].get(v[4], set())
    want = c_return_class(ret)
    if impl and want not in impl:
        problems.append(
            f"v{version} RETURN      {name} is declared '{ret}' but the implementation "
            f"returns {'/'.join(sorted(impl))}"
        )
    problems += param_problems(version, name, params, [v[4] for v in live], tables["param_kinds"])
    want_cdecl = any(v[3] for v in live)
    # MSS_RIB_CALL is version-conditional in the header; resolve it as cpp does.
    has_cdecl = version < V8_0 if conv == "MSS_RIB_CALL" else conv == "MSS_CDECL"
    if want_cdecl and not has_cdecl:
        problems.append(
            f"v{version} CONVENTION  {name} is exported __cdecl but the header declares it stdcall"
        )
    if not want_cdecl and has_cdecl:
        problems.append(
            f"v{version} CONVENTION  {name} is exported __stdcall but the header "
            "declares it __cdecl"
        )
    return problems


def zig_struct_fields(text, name):
    """Return {cutoff: [field, ...]} for the version-branched Zig extern struct `name`.

    utils/soundinfo.zig spells the two MSS layouts as
    `pub const X = if (@import("build_options").mss_version >= 80)
    extern struct { ... } else extern struct { ... };`
    so the cutoff and each side's fields (the ABI's field order) are
    recoverable. The key is the version from which that branch applies.
    """
    version = r'(?:mss_version|@import\("build_options"\)\.mss_version)'
    branch = r" = if \(" + version + r" >= (\d+)\) extern struct \{(.*?)\}"
    pattern = r"pub const " + re.escape(name) + branch + r"\s*else extern struct \{(.*?)\};"
    m = re.search(pattern, text, re.DOTALL)
    if not m:
        return None
    cutoff, modern, legacy = int(m.group(1)), m.group(2), m.group(3)
    return {
        cutoff: re.findall(r"^\s*(\w+):", modern, re.MULTILINE),
        cutoff - 1: re.findall(r"^\s*(\w+):", legacy, re.MULTILINE),
    }


def c_struct_fields(text, tag):
    """Return the field names of the C struct typedef'd on `_tag`."""
    m = re.search(r"typedef struct " + re.escape(tag) + r" \{(.*?)\}", text, re.DOTALL)
    if not m:
        return None
    # Handles `S32 format;` and `void const* data_ptr;` (qualifier and star
    # between type and name).
    return re.findall(
        r"^\s*[A-Za-z_][A-Za-z0-9_]*(?:\s+const)?\s*\*?\s*\*?([A-Za-z_]\w*)\s*;",
        m.group(1),
        re.MULTILINE,
    )


def live_header_lines(text, version):
    """The header's lines with every MSS_AT_LEAST/MSS_BEFORE guard resolved.

    resolve_header's #if/#elif/#else/#endif walk, keeping lines rather than
    declarations, to find a struct typedef in the branch `version` compiles.
    """
    lines = []
    stack = []
    for raw in text.splitlines():
        line = raw.strip()
        directive = IF_ELIF_RE.match(line)
        if directive:
            outer_live = all(s != DONE for s in stack)
            live = outer_live and eval_guard(directive.group(2), version)
            stack.append(TAKEN if live else PENDING)
            continue
        if line == "#else":
            if stack:
                stack[-1] = PENDING if stack[-1] == TAKEN else TAKEN
            continue
        if line == "#endif":
            if stack:
                stack.pop()
            continue
        if all(s == TAKEN for s in stack):
            lines.append(raw)
    return lines


def layout_problems(header):
    """Field-order agreement between AILSOUNDINFO in utils/soundinfo.zig and in mss.h.

    AILSOUNDINFO crosses the boundary by pointer (AIL_set_sample_info,
    AIL_compress_ADPCM, AIL_decompress_ADPCM) and the DLL reads it by offset,
    so a missing or misplaced header field is a silent runtime misread. The
    v8/v9 layout differs from the v3-v7 one.
    """
    zig = zig_struct_fields(SOUNDINFO_ZIG.read_text(encoding="utf-8"), "AILSOUNDINFO")
    if zig is None:
        return [
            (
                "LAYOUT    the version-branched AILSOUNDINFO struct was not found"
                " in src/utils/soundinfo.zig"
            )
        ]
    cutoff = max(k for k in zig)

    problems = []
    for version in SUPPORTED_VERSIONS:
        branches = c_struct_fields("\n".join(live_header_lines(header, version)), "_AILSOUNDINFO")
        if not branches:
            problems.append(f"v{version} LAYOUT     the _AILSOUNDINFO typedef is not declared")
            continue
        want = zig[cutoff] if version >= cutoff else zig[cutoff - 1]
        if want != branches:
            problems.append(
                f"v{version} LAYOUT     AILSOUNDINFO fields {branches} do not match "
                f"the implementation's {want}"
            )
    return problems


def zig_preference_slots(text):
    """The preference slot numbers root.zig names, {name: number}.

    The 3.x..8.x table is the `Pref` enum; the 9.x one (renumbered in 9.0) is
    seeded inline (`p[3] = 64; // DIG_MIXER_CHANNELS`) as the disassembly
    pinned. A name the table lacks has no number, which the header is checked
    against.
    """
    enum = re.search(r"pub const Pref = enum\(u32\) \{(.*?)\};", text, re.DOTALL)
    if enum is None:
        return None
    slots = {
        name: int(num)
        for name, num in re.findall(r"^\s*(\w+) = (\d+),", enum.group(1), re.MULTILINE)
    }
    seeded = re.findall(r"^\s*p\[(\d+)\] = -?\d+;\s*//\s*(\w+)", text, re.MULTILINE)
    if not slots or not seeded:
        return None
    return slots, V9_CUTOFF, {name: int(num) for num, name in seeded}


def c_preference_slots(lines):
    """The preference names a preprocessed header defines, {name: number}.

    Only between the preference-slot markers: other #defines (SMP_*, SEEK_*,
    DIG_F_*) are different constant spaces, not slots.
    """
    block = "\n".join(lines)
    m = re.search(
        r"/\* BEGIN preference slots.*?\*/(.*?)/\* END preference slots",
        block,
        re.DOTALL,
    )
    if not m:
        return {}
    defines = re.findall(r"^#define\s+([A-Z][A-Z0-9_]+)\s+(\d+)\s*$", m.group(1), re.MULTILINE)
    return {name: int(value) for name, value in defines}


def preference_problems(header, root_zig_text):
    """Agreement between mss.h's preference numbers and the table root.zig reads.

    AIL_get_preference / AIL_set_preference take a bare number, so callers
    reach slots only through the header's names, and 9.0 renumbered every one.
    A drifted number silently targets a neighbouring setting and still returns
    a plausible value.
    """
    parsed = zig_preference_slots(root_zig_text)
    if parsed is None:
        return ["PREF       the preference table in src/root.zig was not found"]
    legacy, v9_cutoff, modern = parsed

    problems = []
    for version in SUPPORTED_VERSIONS:
        want = modern if version >= v9_cutoff else legacy
        declared = c_preference_slots(live_header_lines(header, version))
        if not declared:
            problems.append(f"v{version} PREF       no preference names are declared in mss.h")
            continue
        for name, number in sorted(declared.items()):
            if name not in want:
                problems.append(
                    f"v{version} PREF       {name} is not a preference slot in src/root.zig"
                )
            elif want[name] != number:
                problems.append(
                    f"v{version} PREF       {name} is {number} in mss.h "
                    f"and {want[name]} in src/root.zig"
                )
        problems.extend(
            f"v{version} PREF       {name} is a slot in src/root.zig and unnamed in mss.h"
            for name in sorted(set(want) - set(declared))
        )
    return problems


def compile_problems():
    """Compile mss.h once per version, the way a consumer's compiler does.

    The text checks above miss a declaration that parses but does not compile
    (a macro expanding to nothing, a typedef used before declaration, a stray
    comma). All ten guard resolutions are compiled with `zig cc`, the required
    toolchain, to an object file, so no DLL is needed.

    Values no -Dmss-version build produces must fail: the guards compare with
    >= or <, so an unsupported value selects a declaration set of no release
    (a link error, or a misdescribed struct layout). mss.h rejects those with
    #error against the SUPPORTED_VERSIONS list, so drift fails here.
    """
    problems = []
    zig = checked_zig()
    for version in SUPPORTED_VERSIONS:
        proc = compile_version(zig, version)
        if proc.returncode != 0:
            problems.append(
                f"v{version} COMPILE    mss.h does not compile as C99: "
                + " ".join(proc.stderr.split())[:400]
            )
    for version in UNSUPPORTED_VERSIONS:
        proc = compile_version(zig, version)
        if proc.returncode == 0:
            problems.append(
                f"v{version} COMPILE    mss.h accepts OPENMILES_MSS_VERSION="
                f"{version}, which names no -Dmss-version build; the guards "
                "pick a declaration set belonging to no release instead of "
                "rejecting it"
            )
    return problems


# S603: a fixed argv list, no shell, running the caller's resolved zig; the
# only path is the temp file compile_version wrote, nothing from the repo.
#
# The warning set copies build.zig's c_flags (build.zig owns it;
# scripts/check_toolchain_pins.py asserts they agree), so what the build
# rejects fails here too. -O2 goes with _FORTIFY_SOURCE=2: build.zig passes
# that define only outside Debug, because glibc's features.h #warnings
# (promoted by -Werror) when it is set at -O0, failing every TU that includes
# a libc header on gnu targets but not musl. Compile only; nothing runs.
class _CompileRun:
    """CompletedProcess stand-in when zig cc cannot run: nonzero, named."""

    def __init__(self, exc: BaseException) -> None:
        self.returncode = 1
        self.stdout = ""
        self.stderr = f"zig cc could not run: {exc}"


def compile_header(zig, tu, out_dir):
    return subprocess.run(  # ruff: ignore[subprocess-without-shell-equals-true]
        [
            zig,
            "cc",
            "-O2",
            "-c",
            "-std=c99",
            "-Wall",
            "-Wextra",
            "-Werror",
            "-Wpedantic",
            "-Wno-c11-extensions",
            "-Wshadow",
            "-Wstrict-prototypes",
            "-Wold-style-definition",
            "-Wvla",
            "-Wformat=2",
            "-Wno-format-nonliteral",
            "-Wwrite-strings",
            "-Wenum-conversion",
            "-Winit-self",
            "-Wredundant-decls",
            "-Wnested-externs",
            "-Wpointer-arith",
            "-Wstrict-overflow=5",
            "-Wno-gcc-install-dir-libstdcxx",
            "-Wjump-misses-init",
            "-Wtautological-compare",
            "-Wnull-dereference",
            "-Wmisleading-indentation",
            "-Wstrict-aliasing=2",
            "-Wshadow-all",
            "-Wunused",
            "-Wunused-but-set-variable",
            "-Wunused-but-set-parameter",
            "-Wmissing-declarations",
            "-Wdate-time",
            "-Wtautological-bitwise-compare",
            "-Wself-assign",
            "-Wassign-enum",
            "-Wconstant-conversion",
            "-Widiomatic-parentheses",
            "-Wbool-conversion",
            "-Wdocumentation",
            "-Wparentheses",
            "-Wsign-compare",
            "-Wunreachable-code",
            "-Wthread-safety",
            "-Wnarrowing",
            "-Wint-conversion",
            "-Wfloat-overflow-conversion",
            "-Wconditional-uninitialized",
            "-Wenum-compare-switch",
            "-Winfinite-recursion",
            "-Wover-aligned",
            "-Wextra-semi",
            "-Wshift-sign-overflow",
            "-Wnonnull",
            "-Wstack-protector",
            "-Wformat-security",
            "-Wint-to-pointer-cast",
            "-Wpointer-to-int-cast",
            "-Wshadow-field",
            "-Wsizeof-pointer-memaccess",
            "-Wzero-as-null-pointer-constant",
            "-Warray-bounds",
            "-Walloca",
            "-Wcast-align",
            "-Wcast-qual",
            "-Wdouble-promotion",
            "-Wfloat-equal",
            "-Wfloat-conversion",
            "-Wimplicit-fallthrough",
            "-Wimplicit-int-conversion",
            "-Wint-in-bool-context",
            "-Wmissing-format-attribute",
            "-Wshorten-64-to-32",
            "-Wtautological-unsigned-zero-compare",
            "-Wuninitialized",
            "-Wcomma",
            "-Wundef",
            "-Wbad-function-cast",
            "-Wcast-function-type",
            "-Wswitch-enum",
            "-Wsign-conversion",
            "-D_FORTIFY_SOURCE=2",
            # Without prefix maps the DWARF comp_dir names this checkout and
            # temp dir, so bytes differ per machine (see
            # gate_common.prefix_map_flags).
            *prefix_map_flags(ROOT, tu.parent),
            str(tu),
            "-o",
            str(Path(out_dir) / "header_check.o"),
        ],
        capture_output=True,
        # Compiler output is UTF-8 regardless of the Windows console code page.
        encoding="utf-8",
        errors="replace",
        check=False,
        env=deterministic_env(),
        timeout=60,
    )


def compile_version(zig, version):
    """Compile mss.h with OPENMILES_MSS_VERSION `version` and report the run."""
    with tempfile.TemporaryDirectory() as tmp:
        tu = Path(tmp) / "header_check.c"
        # newline="\n": text mode would write CRLF on Windows; see
        # check_examples.py.
        tu.write_text(
            f"#define OPENMILES_MSS_VERSION {version}\n"
            # as_posix(): on Windows str(MSS_H) spells the path with
            # backslashes, and a header-name carrying them only resolves
            # by lexer/OS accident; forward slashes name the same file
            # on every host compiler.
            f'#include "{MSS_H.as_posix()}"\n'
            "int main(void) { return 0; }\n",
            encoding="utf-8",
            newline="\n",
        )
        try:
            return compile_header(zig, tu, tmp)
        except (OSError, subprocess.TimeoutExpired) as exc:
            # A zig that cannot run or times out is not a successful
            # compile: returning it as a failed run keeps every version
            # named instead of a traceback that names none.
            return _CompileRun(exc)


def main():
    parser = gate_parser(
        PROG,
        "Exit status: 0 header and export table agree, 1 they disagree, 2 bad invocation.",
        description=__doc__,
    )
    if isinstance(parser, int):
        return parser
    parser.add_argument(
        "--verbose",
        action="store_true",
        help="report the undeclared-symbol count per version too",
    )
    args = parser.parse_args()

    main_zig = MAIN_ZIG.read_text(encoding="utf-8")
    exports = parse_exports(main_zig)
    never_export = parse_never_export(main_zig)
    tables = {
        "exports": exports,
        "never_export": never_export,
        "rets": zig_returns(),
        "param_kinds": zig_param_kinds(),
    }
    header = MSS_H.read_text(encoding="utf-8")

    problems = []
    declared_by_version = {}

    problems += layout_problems(header)

    problems += preference_problems(header, ROOT_ZIG.read_text(encoding="utf-8"))

    problems += [
        f"UNDEFINED   macro {macro} is used but never #defined in mss.h"
        for macro in undefined_macros(header)
    ]

    for version in SUPPORTED_VERSIONS:
        decls = resolve_header(header, version)
        declared_by_version[version] = {d[2] for d in decls}
        for decl in decls:
            problems += decl_problems(version, decl, tables)

    problems += compile_problems()

    for p in problems:
        print(p, file=sys.stderr)

    # Coverage is the passing summary; on failure it joins the problems on
    # stderr, so stdout stays empty when the check fails.
    stream = sys.stderr if problems else sys.stdout
    for version in SUPPORTED_VERSIONS:
        provided = {name for name in exports if emitted(exports, never_export, name, version)}
        covered = len(provided & declared_by_version[version])
        print(
            f"v{version}: {covered}/{len(provided)} exported symbols declared in mss.h"
            + (f" ({len(provided) - covered} undeclared)" if args.verbose else ""),
            file=stream,
        )

    return 1 if problems else 0


if __name__ == "__main__":
    main_guard(PROG, main)
