#!/usr/bin/env python3
"""Shared plumbing for the scripts/*.py gates: project root and --version."""

import argparse
import contextlib
import os
import re
import shutil
import signal
import string
import subprocess
import sys
import unicodedata
from collections.abc import Callable
from pathlib import Path

# Python ignores SIGPIPE, so a closed reader (`| head`) raises BrokenPipeError.
# The gates' handlers catch that only for output flushed during the run; a
# smaller report flushes at interpreter shutdown, outside the handler, exiting
# 120 with an "Exception ignored" fragment on stderr. The default disposition
# makes the kernel kill the gate on flush (exit 141, no stderr) for every
# output size and --help. It only covers pipes: other sinks (a full disk)
# still raise OSError on flush, so main_guard flushes and closes both
# streams itself and maps a failed flush to fail_code instead of 120.
# Windows has no SIGPIPE; the BrokenPipeError handlers still apply there.
# Only gate processes import this module.
if hasattr(signal, "SIGPIPE"):
    signal.signal(signal.SIGPIPE, signal.SIG_DFL)

# Walk up for the project marker so a gate runs the same from the repo root,
# scripts/, or a build dir.
for ROOT in Path(__file__).resolve().parents:
    if (ROOT / "build.zig.zon").is_file():
        break
else:  # pragma: no cover - the scripts always live inside the repository
    # 1, not 2: the invocation is fine, the check cannot run. 2 is reserved
    # for a bad argument. os._exit: a full stderr must not turn this into 120.
    with contextlib.suppress(OSError):
        print("error: build.zig.zon not found above scripts/", file=sys.stderr)
    os._exit(1)


_USAGE = (
    "usage: gate_common.py (shared module, no command line)\n"
    "gate_common.py: import it from a scripts/*.py gate; it takes no arguments"
)


def _refuse_as_cli() -> None:
    # Shared module, never a command: silence here read as a passing gate.
    # A lone -h/--help still answers like every gate's (stdout, exit 0);
    # any other invocation, --help beside another token included, is a bad
    # invocation (stderr, exit 2), as in the C harnesses
    # (tests/test_utils.h). A failed write exits 1, never 120.
    if __name__ == "__main__":
        code = 2
        if len(sys.argv) == 2 and sys.argv[1] in {"-h", "--help"}:  # ruff: ignore[magic-value-comparison]
            # The print itself can raise on an unbuffered full sink,
            # before any flush: exit 1 here, never 120.
            try:
                print(_USAGE)
            except BrokenPipeError:
                sys.stdout = None  # type: ignore[assignment]
                sys.exit(141)
            except OSError:
                sys.stdout = None  # type: ignore[assignment]
                sys.stderr = None  # type: ignore[assignment]
                os._exit(1)
            code = 0
        if code != 0:
            try:
                print(_USAGE, file=sys.stderr)
            except BrokenPipeError:
                sys.stdout = None  # type: ignore[assignment]
                sys.exit(141)
            except OSError:
                sys.stdout = None  # type: ignore[assignment]
                sys.stderr = None  # type: ignore[assignment]
                os._exit(1)
        # Inline flush: _flush_streams is defined below this early call.
        try:
            sys.stdout.flush()
            sys.stderr.flush()
        except BrokenPipeError:
            sys.stdout = None  # type: ignore[assignment]
            sys.exit(141)
        except OSError:
            sys.stdout = None  # type: ignore[assignment]
            sys.stderr = None  # type: ignore[assignment]
            os._exit(1)
        sys.exit(code)


_refuse_as_cli()

# 2107-12-31T23:59:58Z, the last time a zip entry can stamp (2-second resolution).
_MAX_SOURCE_DATE_EPOCH = 4354819198

# Variables deterministic_env pins or drops, named once so its `extra`
# guard and its pin/drop loops cannot disagree about the set.
_PINNED_OR_DROPPED_ENV = frozenset(
    {
        "FILTER",
        "LC_ALL",
        "TZ",
        "PYTHONHASHSEED",
        "PYTHONUTF8",
        "SOURCE_DATE_EPOCH",
        "CFLAGS",
        "CPPFLAGS",
        "LDFLAGS",
        "CC",
        "CXX",
        "CPATH",
        "C_INCLUDE_PATH",
        "CPLUS_INCLUDE_PATH",
        "OBJC_INCLUDE_PATH",
        "LIBRARY_PATH",
        "NIX_CFLAGS_COMPILE",
        "NIX_CFLAGS_LINK",
        "NIX_LDFLAGS",
        "ZIG_GLOBAL_CACHE_DIR",
        "ZIG_LOCAL_CACHE_DIR",
        "ZIG_LOCAL_PKG_DIR",
        "ZIG_LIB_DIR",
        "ZIG_LIBC",
        "SOURCE_DATE_EPOCH_LOCAL",
        "PKG_CONFIG",
        "PKG_CONFIG_PATH",
        "PKG_CONFIG_LIBDIR",
        "PKG_CONFIG_SYSTEM_LIBRARY_PATH",
        "PKG_CONFIG_SYSTEM_INCLUDE_PATH",
        "PKG_CONFIG_ALLOW_SYSTEM_CFLAGS",
        "PKG_CONFIG_ALLOW_SYSTEM_LIBS",
        "PYTHONPATH",
        "PYTHONHOME",
        "PYTHONSTARTUP",
        "PYTHONEXECUTABLE",
        "BUILD_PATH_PREFIX_MAP",
        "ZERO_AR_DATE",
        "TAR_OPTIONS",
        "GZIP",
        "XZ_DEFAULTS",
        "XZ_OPT",
        "SHELLCHECK_OPTS",
        "ZIPOPT",
        "ZIP",
        "GIT_DIR",
        "GIT_WORK_TREE",
        "GIT_INDEX_FILE",
        "GIT_OBJECT_DIRECTORY",
        "GIT_ALTERNATE_OBJECT_DIRECTORIES",
        "GIT_COMMON_DIR",
        "GIT_NAMESPACE",
        "GIT_CEILING_DIRECTORIES",
        "GIT_DISCOVERY_ACROSS_FILESYSTEM",
        "UV_INDEX",
        "UV_INDEX_URL",
        "UV_EXTRA_INDEX_URL",
        "UV_FIND_LINKS",
        "UV_DEFAULT_INDEX",
        "UV_NO_CONFIG",
        "UV_CACHE_DIR",
        "UV_TOOL_DIR",
        "PIP_CACHE_DIR",
        "PIP_TARGET",
        "PIP_USER",
        "PIP_INDEX_URL",
        "PIP_EXTRA_INDEX_URL",
        "PIP_FIND_LINKS",
        "PIP_NO_INDEX",
    }
)


def rel_display(path: Path) -> str:
    r"""Repo-relative path spelled with `/`, for gate diagnostics.

    `str(Path.relative_to(ROOT))` uses the host separator: on Windows a
    finding reads `src\\engine\\asi.zig`, which matches neither the
    `src/engine/asi.zig` spelling the docs and threat-model pins use nor
    a substring check against it. Diagnostics only; filesystem access
    keeps the native `Path`.
    """
    try:
        return path.relative_to(ROOT).as_posix()
    except ValueError:
        return path.as_posix()


def _pinned_epoch(env: dict[str, str]) -> str:
    """Return the ambient epoch validated, or "0" when unset.

    Raises:
        ValueError: the epoch is set but empty or not a non-negative integer.

    """
    if "SOURCE_DATE_EPOCH" not in env:
        return "0"
    epoch = env["SOURCE_DATE_EPOCH"]
    if not epoch:
        msg = (
            "SOURCE_DATE_EPOCH is set but empty; run without SOURCE_DATE_EPOCH= "
            "to use 0 for gate subprocesses, or set it to a non-negative integer epoch"
        )
        raise ValueError(msg)
    if not epoch.isascii() or not epoch.isdigit():
        msg = (
            f"SOURCE_DATE_EPOCH={epoch!r} is not a non-negative integer; "
            "set it to seconds since the Unix epoch, e.g. SOURCE_DATE_EPOCH=1750000000, "
            "or unset it"
        )
        raise ValueError(msg)
    # Past the zip year field (2107-12-31) the packager refuses this value
    # and a wrapping stamp would be silently wrong; refuse it here too so
    # every entry point names the bound. The unset default "0" stays valid:
    # gate subprocesses stamp no zip entry, so no 1980 floor applies here.
    if int(epoch) > _MAX_SOURCE_DATE_EPOCH:
        msg = (
            f"SOURCE_DATE_EPOCH={epoch!r} is outside 0..{_MAX_SOURCE_DATE_EPOCH} "
            "(1970-01-01..2107-12-31); set it to a non-negative integer epoch "
            "within that range, or unset it"
        )
        raise ValueError(msg)
    return epoch


def _check_extra(extra: dict[str, str]) -> None:
    """Refuse `extra` names this module pins or drops.

    Raises:
        ValueError: `extra` names a pinned or dropped variable.

    """
    pinned_or_dropped = _PINNED_OR_DROPPED_ENV
    for var in extra:
        if var in pinned_or_dropped or var.startswith(("GIT_CONFIG", "GIT_TRACE")):
            msg = (
                f"deterministic_env extra names {var!r}, which this function "
                "pins or drops; rename the caller variable instead"
            )
            raise ValueError(msg)


def deterministic_env(extra: dict[str, str] | None = None) -> dict[str, str]:
    """Environment for gate subprocesses, pinned like the Makefile.

    A gate run directly (`python3 scripts/check_header.py`) inherits the
    host's LC_ALL/TZ/SOURCE_DATE_EPOCH and CFLAGS-family variables, so its
    verdict can differ from `make lint`. Pin collation and timezone, pin an
    unset epoch to 0 (gate objects are throwaway; -Wdate-time rejects
    __DATE__ anyway), drop common compiler-steering variables so the direct
    and make paths compile identically, and drop ambient git repository
    selection (GIT_DIR and kin): a stray GIT_DIR once changed
    check_release_version.py's verdict outright, reading a different
    repository than the checkout it gates.
    """
    # `extra` must not reintroduce what this function pins or drops: a
    # caller naming a dropped steering variable (or a pinned LC_ALL/TZ/
    # epoch) would silently undo the pin, so refuse it here, the one
    # place every gate subprocess builds its environment.
    if extra:
        _check_extra(extra)
    env = dict(os.environ)
    # FILTER is `make`'s test-subset knob, exported into every recipe
    # shell: a gate subprocess must not inherit it, or a `make check`
    # spawning gates reads a narrower-looking environment than a direct
    # gate run (the Makefile refuses a set-but-empty FILTER at parse
    # time for the same reason).
    env.pop("FILTER", None)
    env.update({"LC_ALL": "C", "TZ": "UTC", "PYTHONHASHSEED": "0", "PYTHONUTF8": "1"})
    # An exported epoch is a deliberate choice, like the Makefile's: keep a
    # valid integer and pin an unset one to 0 (gate objects are throwaway;
    # -Wdate-time rejects __DATE__ anyway). A set-but-empty or malformed one
    # is refused, not silently replaced with 0: the caller named a stamp, and
    # stamping gate objects at the epoch while `make` refuses the same export
    # would let a direct gate run pass over a misconfiguration `make lint`
    # rejects at parse time.
    epoch = _pinned_epoch(env)
    env["SOURCE_DATE_EPOCH"] = epoch
    for var in (
        "CFLAGS",
        "CPPFLAGS",
        "LDFLAGS",
        "CC",
        "CXX",
        "CPATH",
        "C_INCLUDE_PATH",
        "CPLUS_INCLUDE_PATH",
        "OBJC_INCLUDE_PATH",
        "LIBRARY_PATH",
        "NIX_CFLAGS_COMPILE",
        "NIX_CFLAGS_LINK",
        "NIX_LDFLAGS",
        "ZIG_GLOBAL_CACHE_DIR",
        "ZIG_LOCAL_CACHE_DIR",
        "ZIG_LOCAL_PKG_DIR",
        "ZIG_LIB_DIR",
        "ZIG_LIBC",
        "SOURCE_DATE_EPOCH_LOCAL",
        "PKG_CONFIG",
        "PKG_CONFIG_PATH",
        "PKG_CONFIG_LIBDIR",
        "PKG_CONFIG_SYSTEM_LIBRARY_PATH",
        "PKG_CONFIG_SYSTEM_INCLUDE_PATH",
        "PKG_CONFIG_ALLOW_SYSTEM_CFLAGS",
        "PKG_CONFIG_ALLOW_SYSTEM_LIBS",
        "PYTHONPATH",
        "PYTHONHOME",
        "PYTHONSTARTUP",
        "PYTHONEXECUTABLE",
        "BUILD_PATH_PREFIX_MAP",
        "ZERO_AR_DATE",
        # Ambient tar steering: GNU tar parses TAR_OPTIONS before the
        # command line (e.g. --absolute-names) and its gzip/xz children
        # read GZIP/XZ_DEFAULTS/XZ_OPT, so a gate subprocess extraction
        # must not inherit them; the Makefile unexports and the shell
        # paths unset the same set.
        "TAR_OPTIONS",
        "GZIP",
        "XZ_DEFAULTS",
        "XZ_OPT",
        # SHELLCHECK_OPTS steers every shellcheck invocation the same way
        # CFLAGS steers a compile (verified: `--severity=error` suppresses
        # findings wholesale), so a gate subprocess must not inherit it;
        # the shellcheck invocations also pass --norc, for the rc-file half.
        "SHELLCHECK_OPTS",
        # Info-ZIP reads ZIPOPT (flags, e.g. -0 changes compression) and
        # ZIP (the archive path) on every run, so a gate subprocess must
        # not inherit them; the Makefile unexports and the shell paths
        # unset the same set.
        "ZIPOPT",
        "ZIP",
        "GIT_DIR",
        "GIT_WORK_TREE",
        "GIT_INDEX_FILE",
        "GIT_OBJECT_DIRECTORY",
        "GIT_ALTERNATE_OBJECT_DIRECTORIES",
        "GIT_COMMON_DIR",
        "GIT_NAMESPACE",
        "GIT_CEILING_DIRECTORIES",
        "GIT_DISCOVERY_ACROSS_FILESYSTEM",
    ):
        env.pop(var, None)
    # Ambient package resolution steering reaches any uv/pip a gate
    # subprocess might spawn: UV_INDEX / UV_DEFAULT_INDEX and the PIP_*
    # index variables widen resolution past the named index the same way
    # CPATH widens a compile, and UV_CACHE_DIR / UV_TOOL_DIR /
    # PIP_CACHE_DIR / PIP_TARGET / PIP_USER point the cache, tool and
    # install targets at ambient directories, so the direct and make
    # paths must drop them here as the prescribed installs clear the
    # index set. A separate loop: the set above is the five-copy
    # ambient-steering list check-pins holds byte-equal across build.zig,
    # the Makefile and the shell paths, which never resolve packages.
    for var in (
        "UV_INDEX",
        "UV_INDEX_URL",
        "UV_EXTRA_INDEX_URL",
        "UV_FIND_LINKS",
        "UV_DEFAULT_INDEX",
        "UV_NO_CONFIG",
        "UV_CACHE_DIR",
        "UV_TOOL_DIR",
        "PIP_CACHE_DIR",
        "PIP_TARGET",
        "PIP_USER",
        "PIP_INDEX_URL",
        "PIP_EXTRA_INDEX_URL",
        "PIP_FIND_LINKS",
        "PIP_NO_INDEX",
    ):
        env.pop(var, None)
    # Ambient git config/trace steering, by prefix: GIT_CONFIG_COUNT/
    # KEY_*/VALUE_* (and GIT_CONFIG_PARAMETERS) inject arbitrary config
    # (`core.fsmonitor` runs on `git status`), GIT_CONFIG_GLOBAL/SYSTEM
    # point at a crafted config file with the same effect, and the
    # GIT_TRACE/GIT_TRACE2 family redirect trace output to an attacker
    # file path on any verb (verified on this host). Location vars above
    # name another repository; these name code or a write target.
    for var in list(env):
        if var.startswith(("GIT_CONFIG", "GIT_TRACE")):
            env.pop(var, None)
    if extra:
        env.update(extra)
    return env


def prefix_map_flags(*paths: Path) -> list[str]:
    """Clang flags mapping each given absolute path to `.` in debug info.

    `zig cc -c` records source and include paths in the object's DWARF
    (comp_dir, file table), so one TU compiled from two checkout paths or
    `$TMPDIR`s yields different objects. Mapping the tree root and scratch
    directory out makes gate objects path-independent (the
    `-ffile-prefix-map` half of reproducible-builds.org practice); shipped
    binaries get this from `.strip`.
    """
    return [f"-ffile-prefix-map={path.resolve()}=." for path in paths]


def zig_unescape(name: str) -> str:
    r"""Fold Zig string escapes the way the test runner prints the name.

    Decodes the escapes Zig allows in a string literal (`\n`, `\r`, `\t`,
    `\\`, `\"`, `\'`, `\xHH`, `\u{...}`); an unknown escape keeps the
    escaped character, so it reports as missing, not as a pass. Folding
    every escape to its second character would read `\n` as `n` and a
    doubled backslash as one backslash only by accident of position.

    The result is NFC: a name authored in NFD (macOS editors) and the
    runner's spelling (or a captured listing) name one test, and every
    consumer of this fold compares names by equality.
    """
    simple = {"n": "\n", "r": "\r", "t": "\t", "\\": "\\", '"': '"', "'": "'"}
    out: list[str] = []
    i = 0
    while i < len(name):
        if name[i] == "\\" and i + 1 < len(name):
            esc = name[i + 1]
            if esc in simple:
                out.append(simple[esc])
                i += 2
            elif (
                esc == "x"
                and len(name[i + 2 : i + 4]) == 2  # ruff: ignore[magic-value-comparison]
                and all(c in string.hexdigits for c in name[i + 2 : i + 4])
            ):
                out.append(chr(int(name[i + 2 : i + 4], 16)))
                i += 4
            elif esc == "u" and i + 2 < len(name) and name[i + 2] == "{":
                end = name.find("}", i + 3)
                if end != -1:
                    try:
                        out.append(chr(int(name[i + 3 : end], 16)))
                    except ValueError:
                        out.append(name[i : end + 1])
                    i = end + 1
                else:
                    out.append(esc)
                    i += 2
            else:
                out.append(esc)
                i += 2
        else:
            out.append(name[i])
            i += 1
    return unicodedata.normalize("NFC", "".join(out))


def version_scan(  # ruff: ignore[complex-structure, too-many-branches]
    prog: str, root: Path, argv: list[str]
) -> int | None:
    """Answer a sole --version (exit 0), reject a stray sole-flag (exit 2), else None.

    -h/--help and --version answer only as the sole argument, mirroring the
    C harnesses in tests/test_utils.h and the shell gates: beside any other
    token either is a bad invocation naming the first such token in argv
    order, never help or a version. A sole --help is left to argparse (it
    prints the gate's full help on stdout, exit 0); a stray --help must be
    refused here first, or argparse would answer it wherever it sits.
    Tokens after -- are positionals, not flags, so a flag word there is
    never the flag and a lone trailing -- beside a leading --version still
    counts as another argument.
    """
    head = argv[: argv.index("--")] if "--" in argv else list(argv)
    # A clustered short flag whose first letter is -h (`-hv`, `-hfoo`) is
    # not the sole -h argparse would answer while ignoring the rest of the
    # cluster; it names the whole token, as the shell gates name `-hv`.
    # `-h` alone is handled below, and a `-` cluster starting otherwise
    # (`-vh`) falls through to argparse's unrecognized-argument error.
    for arg in head:
        if arg.startswith("-h") and arg != "-h":
            try:
                print(f"{prog}: {arg} takes no other arguments", file=sys.stderr)
            except BrokenPipeError:
                sys.stdout = None  # type: ignore[assignment]
                sys.exit(141)
            except OSError:
                _die(1)
            if not _flush_streams():
                _die(1)
            return 2
    if argv == ["--version"]:
        # `.version` by name, as check_release_version.py reads it: the first
        # quoted string in the file breaks if a quoted field ever precedes it.
        match = re.search(
            r'^\s*\.version\s*=\s*"([^"]*)"',
            (root / "build.zig.zon").read_text(encoding="utf-8"),
            re.MULTILINE,
        )
        if match is None:
            print(f"{prog}: no .version in build.zig.zon", file=sys.stderr)
            _die(1)
        # The print itself can raise on an unbuffered full sink; a failed
        # write exits 1 here, never 120 at shutdown.
        try:
            print(f"{prog} {match.group(1)}")
        except BrokenPipeError:
            sys.stdout = None  # type: ignore[assignment]
            sys.exit(141)
        except OSError:
            _die(1)
        if not _flush_streams():
            _die(1)
        return 0
    if argv in (["-h"], ["--help"]):
        return None
    for token in head:
        if token in {"-h", "--help", "--version"}:
            try:
                print(f"{prog}: {token} takes no other arguments", file=sys.stderr)
            except BrokenPipeError:
                sys.stdout = None  # type: ignore[assignment]
                sys.exit(141)
            except OSError:
                _die(1)
            if not _flush_streams():
                _die(1)
            return 2
    return None


def gate_parser(
    prog: str, epilog: str, *, description: str | None, argv: list[str] | None = None
) -> argparse.ArgumentParser | int:
    """Build the ArgumentParser every gate builds, or return version_scan's exit code.

    Pass `argv` (sys.argv[1:] when None) for importable mains that take an
    explicit argv. The --version flag is declared here, so a sole --version
    is answered before parsing and a stray -h/--help/--version rejected, as
    version_scan did.
    """
    rc = version_scan(prog, ROOT, sys.argv[1:] if argv is None else list(argv))
    if rc is not None:
        return rc
    parser = _GateParser(
        prog=prog,
        allow_abbrev=False,
        formatter_class=argparse.RawDescriptionHelpFormatter,
        description=description,
        epilog=epilog,
    )
    parser.add_argument("--version", action="store_true", help="show this script's version")
    return parser


class _GateParser(argparse.ArgumentParser):
    """ArgumentParser that accepts a lone trailing `--`.

    Argparse rejects a trailing `--` ("unrecognized arguments: --") on a
    parser with no positional, while the shell gates and the C harnesses
    accept it and run. Dropping a sole trailing separator (no earlier
    `--`) here makes every gate agree; tokens after a `--` are untouched.
    """

    def parse_args(
        self, args: list[str] | None = None, namespace: argparse.Namespace | None = None
    ) -> argparse.Namespace:
        """Parse, dropping a sole trailing `--` first."""
        raw = list(sys.argv[1:] if args is None else args)
        if raw[-1:] == ["--"] and "--" not in raw[:-1]:
            raw.pop()
        return super().parse_args(raw, namespace)


def checked_zig() -> str:
    """Path to zig, requiring the version build.zig.zon pins.

    The verdict depends on the bundled clang, so a stray zig would apply an
    unaudited warning set or build binaries with an unaudited runner. Exit 1
    (not 2): the invocation is fine, the check cannot run.
    """
    zig = shutil.which("zig")
    if zig is None:
        print(
            "error: zig not found on PATH; `make check-toolchain` names the version",
            file=sys.stderr,
        )
        sys.exit(1)
    want_m = re.search(
        r'\.minimum_zig_version\s*=\s*"([^"]+)"',
        (ROOT / "build.zig.zon").read_text(encoding="utf-8"),
    )
    if want_m is None:
        print("error: no .minimum_zig_version in build.zig.zon", file=sys.stderr)
        sys.exit(1)
    # S603: a fixed argv list with no shell, running the zig resolved above.
    # env=deterministic_env(): `zig version` reports the pin even under an
    # ambient ZIG_LIB_DIR, so probe it the way the compiles below run.
    have_zig = subprocess.run(  # ruff: ignore[subprocess-without-shell-equals-true]
        [zig, "version"],
        env=deterministic_env(),
        capture_output=True,
        encoding="utf-8",
        errors="replace",
        timeout=60,
        check=False,
    ).stdout.strip()
    if have_zig != want_m.group(1):
        print(
            f"error: zig {want_m.group(1)} required, found {have_zig or 'unreadable'} "
            "(see .minimum_zig_version in build.zig.zon)",
            file=sys.stderr,
        )
        sys.exit(1)
    return zig


def _die(code: int) -> None:
    """Exit with `code` without the interpreter retrying a broken flush.

    Detaching sys.stdout/sys.stderr and calling sys.exit is not enough:
    the exit still flushes on shutdown and overwrites the code with 120.
    os._exit skips that flush (nothing is buffered past this point).
    """
    os._exit(code)


def _flush_streams() -> bool:
    """Flush stdout and stderr; False means a write failed.

    The caller exits via _die; this only reports. A broken pipe still
    exits 141, as before.
    """
    failed = False
    for stream in (sys.stdout, sys.stderr):
        try:
            stream.flush()
        except BrokenPipeError:  # ruff: ignore[try-except-in-loop]
            sys.stdout = None  # type: ignore[assignment]
            sys.stderr = None  # type: ignore[assignment]
            sys.exit(141)
        except OSError:
            failed = True
    if failed:
        sys.stdout = None  # type: ignore[assignment]
        sys.stderr = None  # type: ignore[assignment]
        return False
    return True


def main_guard(prog: str, main: Callable[[], int], fail_code: int = 1) -> None:
    """Run `main`, mapping a closed pipe to 141 and an unreadable input to `fail_code`.

    141 is 128 + SIGPIPE; stderr stays untouched so nothing is written to a
    second closed pipe. SubprocessError covers a bounded subprocess (zig
    version/compile) timing out or failing to exec (TimeoutExpired is a
    SubprocessError, not an OSError). Output is flushed here, inside the
    handler: a report that only fails on the interpreter's shutdown flush
    would otherwise exit 120, a code no gate declares.

    Raises:
        SystemExit: re-raised from `main` (argparse --help/bad invocation).

    """
    try:
        code = main()
    except SystemExit:
        # argparse exits itself (0 for --help, 2 for a bad invocation) from
        # inside main; its text is already written, so flush it here too.
        if not _flush_streams():
            _die(fail_code)
        raise
    except BrokenPipeError:
        sys.stdout = None  # type: ignore[assignment]
        sys.exit(141)
    except (OSError, ValueError, subprocess.SubprocessError) as exc:
        # The error print itself can raise on a full stderr; the exit code
        # is the report either way.
        with contextlib.suppress(OSError):
            print(f"{prog}: {exc}", file=sys.stderr)
        _die(fail_code)
    if not _flush_streams():
        _die(fail_code)
    sys.exit(code)
