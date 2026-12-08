# Contributing

## Setup

Nine tools, all version-pinned in the tree:

| Tool | Version | Declared in | Install (any equivalent works) |
|------|---------|-------------|---------------------------------|
| Zig | 0.17.1 | `.minimum_zig_version` in `build.zig.zon` | <https://ziglang.org/download/> |
| uv | 0.12.19 | `UV_VERSION` in the `Makefile` | pinned tarball from `https://github.com/astral-sh/uv/releases/download/${UV_VERSION}/${UV_ASSET}` with the asset named per platform, verified with `sha256sum -c` against `UV_SHA256` in the `Makefile` before unpacking (the order `.github/workflows/ci.yml` asserts; the `/install.sh` at <https://docs.astral.sh/uv/getting-started/installation/> fetches this same binary but is never itself verified, so it is not prescribed here) |
| ruff | 0.16.4 | `RUFF_VERSION` in the `Makefile` | `make setup-tools` (or `uv venv --no-config .venv-tools --python 3.12 --no-python-downloads --clear && VIRTUAL_ENV=.venv-tools uv pip install --no-config --require-hashes --default-index https://pypi.org/simple -r scripts/requirements-tools.txt`, then no activation needed: `make` puts `.venv-tools/bin` (`.venv-tools/Scripts` on Windows) on PATH) |
| yamllint | 1.38.0 | `YAMLLINT_VERSION` in the `Makefile` | `make setup-tools` (same venv as ruff; see above) |
| shellcheck | 0.9.0 | `SHELLCHECK_VERSION` in the `Makefile` | pinned binary download in `.github/workflows/ci.yml` (a package-manager build at any other version is refused by `make lint`) |
| objdump | 2.42 | `OBJDUMP_VERSION` in the `Makefile` | binutils 2.42 (`release.yml` refuses any other version when it smoke-tests the shipped DLL) |
| Python | 3.12 | `PYTHON_VERSION` in the `Makefile`, restated in `.python-version` for pyenv/uv/mise (`make check-pins` holds the two together) | any 3.12.x named `python3` or `python` on PATH (`make lint` and the `scripts/*.py` gates refuse any other minor) |
| zip | 3.0 | `ZIP_VERSION` in the `Makefile` | Info-ZIP 3.0 (`scripts/package_release.sh` refuses any other version when it writes the release archive) |
| git | 2.43.0 | `GIT_MIN_VERSION` in the `Makefile` (a floor, `>=`) | <https://git-scm.com/downloads> (`make lint` reads this clone's history through it and refuses any older release) |

`uv` is only the installer for the two pinned linters (CI brings it in the same
way), so nothing else in the tree needs it. `make setup-tools` creates
`.venv-tools/` (gitignored) at the pinned Python minor (`.python-version`, read by pyenv/uv/mise) with both linters
hash-pinned; the Makefile puts the venv's bin directory (`.venv-tools/bin`, or `.venv-tools/Scripts` on Windows) on PATH for its recipes
when it exists, so no activation or global install is needed afterwards.

`make` reads the Zig version out of `build.zig.zon` and refuses to build on
any other one; `make check-pins` (part of `make lint`) fails when a workflow
types a tool version instead of reading it out of the Makefile, when the
Makefile and `build.zig.zon` disagree, and when the C warning set in
`scripts/check_header.py` drifts from `c_flags` in `build.zig`. Nothing else is
fetched: every dependency is a vendored header under `deps/`, verified by
`make check-vendored` against `deps/SHA256SUMS`, and listed for consumers in
`SBOM.cdx.json`, which `make check-sbom` compares without writing (regenerate it with `make update-sbom`, i.e. `python3 scripts/gen_sbom.py` under the pinned interpreter). `make lint` also needs full git history: the release-version gate fails closed on a shallow clone (`git clone --depth 1`), so unshallow with `git fetch --unshallow` if it reports it cannot find a cut commit.

`make parity` is the one exception. It diffs each `-Dmss-version` build against
a reference DLL under `references/`, which is copyrighted and not distributed,
so it never runs in CI and is not part of `make check`. It also needs one
third-party Python package, declared in `scripts/requirements.txt`. `uv pip
install` refuses to run outside a virtual environment, so the environment comes
first; activating the venv is what puts its `python3` (named `python.exe` on
Windows) on PATH, which is the one `make parity` and
`scripts/check_all_versions.sh` resolve:

```bash
uv venv --no-config --python 3.12 --no-python-downloads
source .venv/bin/activate        # POSIX shells (Linux/macOS/MSYS2/Git Bash)
# .venv\Scripts\activate.bat    # Windows cmd; .venv/Scripts/Activate.ps1 in PowerShell
uv pip install --no-config --require-hashes --default-index https://pypi.org/simple -r scripts/requirements.txt
```

Deactivate with `deactivate` when you are done. `.venv/` is gitignored.

Optional: a `test_media/` directory holding `test.wav`, `test.mid`, and
`test.sf2`. The build installs it next to the test binaries and the fixtures
that need it skip themselves when it is absent, so a clone without it still
builds and tests green.

## The loop

```bash
make check-setup        # name every missing/unpinned tool in one run (fresh clone: run first)
make setup-tools        # .venv-tools with pinned ruff/yamllint (once, needs uv)
make build                # zig build (library + mss.h only)
make test FILTER=redbook  # one test, by substring of its name
make test                 # the whole suite (minutes)
make test-shipped         # the same suite in the shipped ReleaseFast mode
make check-tests-collected  # every declared test ran in a test binary
make check-install-set    # plain native install is exactly libmss32.so + include/mss.h
make sanitize             # the same suite with the C undefined-behaviour sanitizer
make harnesses            # the native plugin harness in tests/
make check                # everything CI runs, in CI's order
```

`make help` lists every target. A filtered run is the edit-test loop: it
rebuilds only the test artifacts and skips the rest of the suite, and a filter
that matches no test name is refused rather than reported as a pass. Test output
is quiet by default; set `OPENMILES_DEBUG=1` to get the engine trace and the
`openmiles.log` it writes.

An unfiltered `make test` ends with a `failed command: ... --listen=-` line and
still exits 0 whenever a test wrote to stderr. Zig 0.17.1 emits it for a run
that passed (reproducible in an empty project whose only test prints a line),
so the exit status and the `N/N tests passed` summary the recipe asks for are
what decide the outcome, not that line.

`make test-shipped` is `zig build test -Doptimize=ReleaseFast`: the suite in
the mode that ships. Debug keeps the safety checks, so an overflow it traps
on is silent UB in the shipped DLL and a branch on the optimize mode runs
differently there; this is the only gate that sees either. It takes longer
to compile than `make test`, so it is its own step.

`make check-tests-collected` compares the test names embedded in the suite's
two test binaries with every `test "name"` declared under `src/`: tests
are collected by import (`_ = @import(...)` in `src/test_root.zig` and
`src/engine_test_root.zig`), so a file nothing imports runs nowhere while
the suite stays green. See `scripts/check_test_collection.py`.

`make sanitize` is `zig build test -Dsanitize`: it instruments every C
translation unit (the bindings, the vendored headers translate-C pulls in, the
`tests/*.c` harnesses) with the undefined-behaviour sanitizer and forces Debug.
Zig's own safety checks are already on in the Debug build `make test` uses; this
adds the UB the C code and the vendored third-party code can hit. It takes
noticeably longer than a plain run, so it is its own CI step rather than part of
`make test`.

## Before you push

`make check` runs `make lint`, `make build`, `make test`,
`make test-shipped`, `make check-tests-collected`, `make check-install-set`, `make sanitize`,
`make harnesses`, the x86-windows cross-compile, and `zig build harnesses`
(compile-checking the four C harnesses), which is what
`.github/workflows/ci.yml` runs on Ubuntu. CI additionally runs the build and
tests on Windows; nothing in the library is Linux-only, but a change that only
builds on one host shows up there rather than locally.

The library builds on every Zig host, aarch64 included, through `zig build`;
it tests on x86 and x86_64 hosts (32-bit x86 included), but not on aarch64,
riscv64, or 32-bit ARM, through `zig build test`. Zig maps `callconv(.winapi)` to
`aapcs_win` by architecture, not by target OS, and stage2 does not implement
it, so an aarch64 host compiles the library (no stdcall export is emitted
off x86-Windows) but fails to compile the test binaries, whatever its
operating system; the README's note on that is the one to read before filing a
bug against an ARM machine. The `make` targets and the two `scripts/*.sh` gates
need more: a POSIX shell (`sh`, GNU make, `sed`, `command -v`), plus `bash`,
`shellcheck`, and Python 3.12 (the pinned minor; see `PYTHON_VERSION` in the
`Makefile`) named either `python3` or `python`. The
two shell gates carry a `#!/usr/bin/env bash` shebang and use bash arrays, so
`sh` covers `make` and the recipe shells, not those two. On Windows that means
MSYS2, Cygwin, or Git Bash, none of which the Windows runner has, which is why
CI runs `make lint` on Ubuntu only. The gates themselves are ordinary Python and
are invoked as `$(PYTHON) scripts/<name>.py`, so they run unchanged under a
Windows Python; only their launcher is platform-specific.

`make lint` is `zig fmt --check`, `ruff check`, `ruff format --check`,
`shellcheck scripts/*.sh`, `shellcheck` over every `run:` block in `.github`,
`yamllint .github`, plus the header-parity, example-compile, version-sweep,
release-version, vendored-checksum, SBOM-drift, threat-model-reference,
configuration-documentation, release-archive, and pin-agreement checks.
`make format` applies the two formatters.

A change that goes under `## [Unreleased]` must bump `.version` in
`build.zig.zon`, move the notes under `## [<version>] - <date>`, and
regenerate `SBOM.cdx.json` (`make update-sbom`) in the same
commit; `make check-release-version` (in `make lint`) fails otherwise.

## The harnesses in `tests/`

`make test` runs the Zig test binaries only. A change needs a Zig test; a
harness in `tests/` covers ground the Zig binaries cannot and does not replace
one. Of the five, `native_rib_test` is the only one the host runs, and it has a
target:

```bash
make harnesses            # installs native_rib_test, then runs it from zig-out/bin
```

It is in `make check` and in CI, and it is the only coverage of the plugin
`dlopen` path: the test binaries link musl statically, where `dlopen` is a
stub. It finds `plugins/mock.asi` next to its own executable, so it has to run
from `zig-out/bin`, which is what the recipe does. `make cross` installs a PE
plugin at that same path, so the target installs its own native copy first
(`zig build install-harness`); run it in that order and nothing is left over
from a Windows build. A plain `zig build` no longer installs the harnesses:
`zig build harnesses` compiles all five (so they cannot break unnoticed) and
`zig build install-harness` installs `native_rib_test` plus `mock.asi`.

The other four, `play_test`, `midi_test`, `full_suite`, and `rib_test`, are
Windows harnesses that `LoadLibrary` the built `mss32.dll` and call its
exports. Nothing runs them, here or in CI, so a change to them is verified by
hand on Windows, from `zig-out/bin` so each finds `mss32.dll` next to itself.
They are compiled by `zig build harnesses`, which installs nothing, so a
broken one fails to compile here rather than on Windows. `make check` runs
that step after `make cross`: its `make harnesses` step runs only
`zig build install-harness`, which installs `native_rib_test` plus
`mock.asi` and never builds the four C harnesses, so the `zig build
harnesses` line in the `check` target is what compile-checks them. Running one on Windows
needs its exe next to the DLL, which no step installs; copy it from the
cache beside `mss32.dll`:

```
zig build -Dtarget=x86-windows -Doptimize=ReleaseFast
zig build harnesses -Dtarget=x86-windows -Doptimize=ReleaseFast
cp "$(find .zig-cache -name full_suite.exe | head -n 1)" zig-out/bin/
cd zig-out/bin && full_suite.exe
```

`install-harness` installs only `native_rib_test.exe` and `plugins/mock.asi`
for that target, never the four C harnesses.

`play_test` and `midi_test` take the fixture paths as required positional
arguments (`test_media/test.wav`, `test_media/test.mid`,
`test_media/test.sf2`) and report the missing file when it is absent;
`full_suite` takes the same three, in that order, and defaults each to the
fixture when it is left out. `rib_test` takes none.

All four answer the command line the same way: `-h` or `--help` prints the
usage on stdout and exits 0, a mistyped flag or a surplus argument prints it
on stderr and exits 2, and the checks themselves report on stdout while the
diagnostic that stops a run goes to stderr, so a piped report never carries the
reason a run could not finish. On Linux they build but cannot run:
`deps/windows_stub.h` resolves no export, so every call is a null pointer.

## What a change is expected to carry

- A changelog entry under `## [Unreleased]` in `CHANGELOG.md`, in the
  Keep-a-Changelog section for its kind.
- Tests. A bug fix gets the failing test first; the Zig tests live in the
  `test` blocks of the module they cover, with the module-level suites in
  `src/test_root.zig` and `src/engine_test_root.zig`. The harnesses in `tests/`
  are a separate thing, described above.
- An entry in `docs/API_STATUS.md` when a function's implementation status
  changes, and the relevant table in `README.md` when a coverage claim does.

## Generated and vendored files

`deps/` is vendored upstream source, pinned by `deps/SHA256SUMS`; the update
procedure is in `deps/README.md`. `src/mss.h` is checked against the export
table in `src/main.zig` for every `-Dmss-version` by `make check-header`, so
adding an export means declaring it in the header in the same change.
