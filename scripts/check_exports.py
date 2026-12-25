#!/usr/bin/env python3
"""Export-parity checker: diff our built mss32.dll against a real Miles DLL.

The real DLL's decorated export table (e.g. `_AIL_init_sample@8`) is the ABI
ground truth: the import library games linked against resolves exactly those
names, stdcall byte-count decoration included. We must export the same names
with the same `@N`.
"""

import re
import sys

from gate_common import ROOT, gate_parser, main_guard

try:
    import pefile
except ImportError:
    # Deferred, not fatal, so `--check-deps` answers the Makefile's parity
    # preflight without a `python -c` one-liner there. Every other path
    # reports the same missing package.
    pefile = None

EXIT_OK = 0
PROG = "check_exports.py"
# 1: a parity difference or a check that could not run (unreadable DLL, not a
# PE image). As in every sibling gate, 2 is kept for a bad invocation, so a
# broken reference DLL is distinguishable from a command-line typo.
EXIT_FAIL = 1
# argparse's own exit code, for a missing or misspelled argument.
EXIT_USAGE = 2


_UV_INSTALL = (
    "UV_INDEX= UV_INDEX_URL= UV_EXTRA_INDEX_URL= UV_FIND_LINKS= UV_DEFAULT_INDEX= "
    "uv pip install --no-config --require-hashes "
    "--default-index https://pypi.org/simple -r scripts/requirements.txt"
)

DEPS_HINT = f"pefile not importable; {_UV_INSTALL}"


# The version scripts/requirements.txt pins (==, with hashes). A successful
# import does not prove the release: a stale or hand-populated venv may carry
# a pefile whose export parsing differs. --check-deps and the diff path refuse
# any other release, as make refuses any other ruff/yamllint/zig. Read from
# the requirements file so a bump moves one place.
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
        return f"pefile reports no __version__ (pinned {PINNED_PEFILE_VERSION}); {_UV_INSTALL}"
    if have != PINNED_PEFILE_VERSION:
        return (
            f"pefile {have} installed, {PINNED_PEFILE_VERSION} pinned in "
            f"scripts/requirements.txt; {_UV_INSTALL}"
        )
    return None


def exports(path: str) -> set[str]:
    """Return the export names of a PE image.

    Raises:
        ValueError: naming the bad input.

    """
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
                    # PE export names are ASCII by specification; decode
                    # explicitly so a stray byte fails here by name, not
                    # by the locale default.
                    try:
                        out.add(e.name.decode("utf-8", errors="strict"))
                    except UnicodeDecodeError as exc:
                        msg = f"{path} carries a non-UTF-8 export name ({e.name!r})"
                        raise ValueError(msg) from exc
        return out
    finally:
        pe.close()


def norm(n: str) -> str:
    """Strip leading underscore and trailing @N, ignoring stdcall decoration."""
    return re.sub(r"@\d+$", "", n.lstrip("_"))


def main(  # ruff: ignore[complex-structure, too-many-branches]
    argv: list[str] | None = None,
) -> int:
    """Diff two export tables, or report whether pefile is importable."""
    # Before argparse: the preflight passes no DLLs and only asks whether the
    # third-party import resolved.
    if argv is None:
        argv = sys.argv[1:]
    if argv == ["--check-deps"]:
        problem = dep_problem()
        if problem is not None:
            print(f"{PROG}: {problem}", file=sys.stderr)
            return EXIT_FAIL
        return EXIT_OK
    # --check-deps answers only as the sole argument, beside anything else
    # it is a bad invocation naming it, not silently ignored. Only tokens
    # before -- are flags: after it --check-deps is a DLL name. A stray
    # sole-flag beside it (e.g. `--check-deps --help`) falls through to
    # gate_parser/version_scan, which names the first -h/--help/--version
    # token in argv order, as in every other gate.
    head = argv[: argv.index("--")] if "--" in argv else argv
    if (
        "--check-deps" in head
        and "-h" not in head
        and "--help" not in head
        and "--version" not in head
    ):
        print(
            "usage: check_exports.py [-h] [--version] [--check-deps] [--names-only] "
            "[--strict] OURS.dll REFERENCE.dll",
            file=sys.stderr,
        )
        print(f"{PROG}: --check-deps takes no other arguments", file=sys.stderr)
        return EXIT_USAGE

    parser = gate_parser(
        PROG,
        "Exit status: 0 export tables match, 1 discrepancies found or a DLL "
        "could not be read, 2 bad invocation.",
        description="Diff a built mss32.dll export table against a real Miles DLL.",
        argv=argv,
    )
    if isinstance(parser, int):
        return parser
    parser.usage = (
        "%(prog)s [-h] [--version] [--check-deps] [--names-only] [--strict] OURS.dll REFERENCE.dll"
    )
    # Optional here so an unrecognized flag is named as the error; required
    # positionals make argparse report the missing DLLs first and never name
    # the mistyped flag (`check_exports.py --bogus`). The check below keeps
    # exit 2 and the same messages.
    parser.add_argument("ours", nargs="?", metavar="OURS.dll", help="DLL we built")
    parser.add_argument("reference", nargs="?", metavar="REFERENCE.dll", help="real Miles DLL")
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
    if args.ours is None or args.reference is None:
        missing = ", ".join(
            name
            for name, value in (("OURS.dll", args.ours), ("REFERENCE.dll", args.reference))
            if value is None
        )
        parser.error(f"the following arguments are required: {missing}")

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

    diffs = len(missing) + len(deco) + (len(extra) if args.strict else 0)
    # A mismatch is an error, not data: the report goes to stderr and stdout
    # stays empty on failure (the counts above are the finding).
    stream = sys.stderr if diffs else sys.stdout
    print(f"ours={len(ours)}  reference={len(ref)}", file=stream)
    print(f"MISSING (in reference, absent from ours): {len(missing)}", file=stream)
    if not args.names_only:
        for k in missing:
            print(f"    {rn[k]}", file=stream)
    print(f"DECORATION MISMATCH (wrong @N or underscore): {len(deco)}", file=stream)
    if not args.names_only:
        for k in deco:
            print(f"    reference={rn[k]:44} ours={on[k]}", file=stream)
    print(f"EXTRA (in ours, not in reference): {len(extra)}", file=stream)
    if not args.names_only:
        for k in extra:
            print(f"    {on[k]}", file=stream)

    return EXIT_FAIL if diffs else EXIT_OK


if __name__ == "__main__":
    main_guard(PROG, main, EXIT_FAIL)
