#!/usr/bin/env python3
"""Export-parity checker: diff our built mss32.dll against a real Miles DLL.

The real DLL's decorated export table (e.g. `_AIL_init_sample@8`) is the ABI
ground truth — it is exactly what the import library games linked against
resolves by name, including the stdcall byte-count decoration. A faithful
reimplementation must export the same names with the same `@N`.
"""

import argparse
import re
import sys
from pathlib import Path

try:
    import pefile
except ImportError:
    # Deferred rather than fatal so `--check-deps` can answer the question the
    # Makefile's parity preflight asks without a `python -c` one-liner in the
    # Makefile itself, which is a second language in a command that belongs to
    # one. Every other path reports the same missing package.
    pefile = None

EXIT_OK = 0
PROG = "check_exports.py"
ROOT = Path(__file__).resolve().parent.parent
# 1 covers both a parity difference and a check that could not run at all: an
# unreadable DLL, or a file that is not a PE image. The invocation was fine in
# both cases, which is what every sibling gate means by 1 and what keeps 2 for
# a bad invocation alone, so a script reading the code can tell a broken
# reference DLL from a typo on the command line.
EXIT_FAIL = 1
# argparse's own exit code, for a missing or misspelled argument.
EXIT_USAGE = 2


DEPS_HINT = "pefile not importable; uv pip install --require-hashes -r scripts/requirements.txt"


# The one version scripts/requirements.txt pins (==, with hashes). Import alone
# proves nothing about which release resolved: a venv built before a pin bump,
# or one a developer populated by hand, carries another pefile whose export
# parsing may differ, and the parity verdict then compares against a parser no
# pin named. --check-deps and the diff path refuse any other release, the same
# way make refuses any other ruff/yamllint/zig. Read out of the requirements
# file rather than restated here, so a bump moves one place.
def _pinned_pefile_version() -> str | None:
    req = ROOT / "scripts" / "requirements.txt"
    match = re.search(r"^pefile==(\S+)", req.read_text(encoding="utf-8"), re.MULTILINE)
    return match.group(1).rstrip("\\") if match else None


PINNED_PEFILE_VERSION = _pinned_pefile_version()


def dep_problem() -> str | None:
    """None when the imported pefile is the pinned release, else the reason."""
    if pefile is None:
        return DEPS_HINT
    if PINNED_PEFILE_VERSION is None:
        return "scripts/requirements.txt pins no pefile version"
    have = getattr(pefile, "__version__", None)
    if have is None:
        return (
            f"pefile reports no __version__ (pinned {PINNED_PEFILE_VERSION}); "
            "uv pip install --require-hashes -r scripts/requirements.txt"
        )
    if have != PINNED_PEFILE_VERSION:
        return (
            f"pefile {have} installed, {PINNED_PEFILE_VERSION} pinned in "
            "scripts/requirements.txt; uv pip install --require-hashes "
            "-r scripts/requirements.txt"
        )
    return None


def exports(path):
    """Export names of a PE image, or raise ValueError naming the bad input."""
    problem = dep_problem()
    if problem is not None:
        raise ValueError(problem)
    try:
        pe = pefile.PE(path, fast_load=True)
    except OSError as exc:
        msg = f"cannot read {path}: {exc.strerror}"
        raise ValueError(msg) from exc
    except pefile.PEFormatError as exc:
        msg = f"{path} is not a PE image"
        raise ValueError(msg) from exc
    try:
        pe.parse_data_directories(
            directories=[pefile.DIRECTORY_ENTRY["IMAGE_DIRECTORY_ENTRY_EXPORT"]]
        )
        out = set()
        if hasattr(pe, "DIRECTORY_ENTRY_EXPORT"):
            for e in pe.DIRECTORY_ENTRY_EXPORT.symbols:
                if e.name:
                    out.add(e.name.decode())
        return out
    finally:
        pe.close()


def norm(n):
    """Strip leading underscore and trailing @N so the same function compares
    equal regardless of stdcall decoration."""
    return re.sub(r"@\d+$", "", n.lstrip("_"))


def _version_scan(_argv: list[str]) -> int | None:
    """Answer a sole --version (exit 0), reject a stray one (exit 2), else None.

    -h/--help wins over a stray --version, mirroring the C harnesses in
    tests/test_utils.h; tokens after -- are positionals, not flags.
    """
    if "--" in _argv:
        _argv = _argv[: _argv.index("--")]
    if _argv == ["--version"]:
        print(f"{PROG} {(ROOT / 'build.zig.zon').read_text(encoding='utf-8').split(chr(34))[1]}")
        return 0
    if "--version" in _argv and "-h" not in _argv and "--help" not in _argv:
        print(f"{PROG}: --version takes no other arguments", file=sys.stderr)
        return 2
    return None


def main(argv=None):
    # Before argparse: the preflight runs this with no DLL arguments at all, and
    # it only wants to know whether the third-party import resolved.
    if argv is None:
        argv = sys.argv[1:]
    if argv == ["--check-deps"]:
        problem = dep_problem()
        if problem is not None:
            print(f"{PROG}: {problem}", file=sys.stderr)
            return EXIT_FAIL
        return EXIT_OK
    # --help anywhere wins over a missing positional scatter: argparse handles
    # it, but only once past the preflight above, and `--check-deps --help`
    # must not demand the DLLs first. Likewise a stray positional beside
    # --check-deps is a bad invocation, not a silent ignore.
    if "--check-deps" in argv and "-h" not in argv and "--help" not in argv:
        print(f"{PROG}: --check-deps takes no other arguments", file=sys.stderr)
        return EXIT_USAGE

    _rc = _version_scan(sys.argv[1:] if argv is None else list(argv))
    if _rc is not None:
        return _rc
    parser = argparse.ArgumentParser(
        prog=PROG,
        allow_abbrev=False,
        formatter_class=argparse.RawDescriptionHelpFormatter,
        description="Diff a built mss32.dll export table against a real Miles DLL.",
        epilog=(
            "Exit status: 0 export tables match, 1 discrepancies found or a DLL "
            "could not be read, 2 bad invocation."
        ),
    )
    parser.add_argument(
        "--version",
        action="store_true",
        help="show this script's version",
    )
    parser.add_argument("ours", metavar="OURS.dll", help="DLL we built")
    parser.add_argument("reference", metavar="REFERENCE.dll", help="real Miles DLL")
    parser.add_argument(
        "--check-deps",
        action="store_true",
        help="report whether pefile is importable, and exit (pass it alone)",
    )
    parser.add_argument(
        "--names-only",
        action="store_true",
        help="print the discrepancy counts only, not the symbol names",
    )
    parser.add_argument(
        "--strict",
        action="store_true",
        help="fail on EXTRA too (we export symbols the reference lacks)",
    )
    args = parser.parse_args(argv)

    try:
        ours = exports(args.ours)
        ref = exports(args.reference)
    except ValueError as exc:
        print(f"{PROG}: {exc}", file=sys.stderr)
        return EXIT_FAIL

    on = {norm(x): x for x in ours}
    rn = {norm(x): x for x in ref}

    missing = sorted(k for k in rn if k not in on)
    deco = sorted(k for k in (set(rn) & set(on)) if rn[k] != on[k])
    extra = sorted(k for k in on if k not in rn)

    print(f"ours={len(ours)}  reference={len(ref)}")
    print(f"MISSING (in reference, absent from ours): {len(missing)}")
    if not args.names_only:
        for k in missing:
            print(f"    {rn[k]}")
    print(f"DECORATION MISMATCH (wrong @N or underscore): {len(deco)}")
    if not args.names_only:
        for k in deco:
            print(f"    reference={rn[k]:44} ours={on[k]}")
    print(f"EXTRA (in ours, not in reference): {len(extra)}")
    if not args.names_only:
        for k in extra:
            print(f"    {on[k]}")

    diffs = len(missing) + len(deco) + (len(extra) if args.strict else 0)
    return EXIT_FAIL if diffs else EXIT_OK


if __name__ == "__main__":
    try:
        sys.exit(main())
    except BrokenPipeError:
        # The reader closed the pipe (`| head`): not a finding and not a
        # traceback. 141 is 128 + SIGPIPE, the code a shell reports for
        # a process killed that way; stderr is left alone so nothing is
        # written into a second closed pipe on the way out.
        sys.stdout = None  # type: ignore[assignment]
        sys.exit(141)
    except (OSError, ValueError) as exc:
        # A DLL named on the command line is missing or unparsable: the
        # invocation was fine, the check could not run. 1, the code the
        # sibling gates use for the same condition, not a traceback.
        print(f"{PROG}: {exc}", file=sys.stderr)
        sys.exit(EXIT_FAIL)
