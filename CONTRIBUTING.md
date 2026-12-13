# Contributing

## Setup

Thirteen tools, all version-pinned in the tree:

| Tool | Version | Declared in | Install (any equivalent works) |
|------|---------|-------------|---------------------------------|
| Zig | 0.17.1 | `.minimum_zig_version` in `build.zig.zon` | pinned tarball from `https://ziglang.org/download/${version}/zig-x86_64-linux-${version}.tar.xz`, where `version` is read from `.minimum_zig_version` in `build.zig.zon` as `.github/workflows/ci.yml` does, verified with `sha256sum -c` against `ZIG_LINUX_SHA256` (Windows: `zig-x86_64-windows-${version}.zip` against `ZIG_WINDOWS_SHA256`) in the `Makefile` before unpacking (the order `.github/workflows/ci.yml` asserts) |
| uv | 0.12.19 | `UV_VERSION` in the `Makefile` | pinned tarball from `https://github.com/astral-sh/uv/releases/download/${version}/uv-x86_64-unknown-linux-gnu.tar.gz`, where `version` is read from `UV_VERSION` in the `Makefile` as `.github/workflows/ci.yml` does, verified with `sha256sum -c` against `UV_SHA256` in the `Makefile` before unpacking (the order `.github/workflows/ci.yml` asserts; the `/install.sh` at <https://docs.astral.sh/uv/getting-started/installation/> fetches this same binary but is never itself verified, so it is not prescribed here) |
| ruff | 0.17.6 | `RUFF_VERSION` in the `Makefile` | `make setup-tools` (or `UV_INDEX= UV_INDEX_URL= UV_EXTRA_INDEX_URL= UV_FIND_LINKS= UV_DEFAULT_INDEX= uv venv --no-config .venv-tools --python 3.12 --no-python-downloads --clear && UV_INDEX= UV_INDEX_URL= UV_EXTRA_INDEX_URL= UV_FIND_LINKS= UV_DEFAULT_INDEX= VIRTUAL_ENV=.venv-tools uv pip install --no-config --require-hashes --default-index https://pypi.org/simple -r scripts/requirements-tools.txt`) |
| yamllint | 1.38.0 | `YAMLLINT_VERSION` in the `Makefile` | `make setup-tools` (same venv as ruff; see above) |
| shellcheck | 0.9.0 | `SHELLCHECK_VERSION` in the `Makefile` | pinned binary download in `.github/workflows/ci.yml`, verified with `sha256sum -c` against `SHELLCHECK_SHA256` in the `Makefile` before unpacking (as in `ci.yml`; a package-manager build at any other version is refused by `make lint`) |
| objdump | 2.42 | `OBJDUMP_VERSION` in the `Makefile` | binutils 2.42 (`release.yml` refuses any other version when it smoke-tests the shipped DLL) |
| readelf | 2.42 | `OBJDUMP_VERSION` in the `Makefile` | binutils 2.42, same pin as objdump (`make check-install-set` refuses any other version when it asserts the ELF hardening) |
| Python | 3.12 | `PYTHON_VERSION` in the `Makefile`, restated in `.python-version` for pyenv/uv/mise (`make check-pins` holds the two together) | any 3.12.x named `python3` or `python` on PATH (`make lint` and the `scripts/*.py` gates refuse any other minor) |
| zip | 3.0 | `ZIP_VERSION` in the `Makefile` | Info-ZIP 3.0 (`scripts/package_release.sh` refuses any other version when it writes the release archive) |
| git | 2.43.0 | `GIT_MIN_VERSION` in the `Makefile` (a floor, `>=`) | <https://git-scm.com/downloads> (`make lint` reads this clone's history through it and refuses any older release) |
| tar | 1.35 | `TAR_MIN_VERSION` in the `Makefile` (a GNU floor, `>=`; BSD tar accepted beside it) | GNU tar 1.35 (`make check-setup` refuses any older GNU tar; every toolchain tarball and `make check-repro`'s pristine mirror are extracted through it) |
| coreutils | 9.4 | `COREUTILS_MIN_VERSION` in the `Makefile` (a GNU floor, `>=`; BSD dd/od accepted beside it) | GNU coreutils 9.4 (`make check-setup` refuses any older GNU coreutils; `scripts/package_release.sh` reads PE fields through `dd`/`od`, and every digest check runs `sha256sum` or `shasum`) |
| gh | 2.40.0 | `GH_MIN_VERSION` in the `Makefile` (a floor, `>=`); `release.yml` installs the exact `GH_VERSION` (2.45.0) tarball, verified with `sha256sum -c` against `GH_SHA256` in the `Makefile` before unpacking | <https://cli.github.com/> (`release.yml` refuses any older release before it views, deletes, or publishes the release draft; release job only, a local release also needs it on PATH) |

The tree needs `uv` only to install the two hash-pinned linters, locally and
in CI. Once `uv` (and `zig`, `shellcheck`, Python 3.12) are on PATH,
`make setup` runs `make check-setup`, `make setup-tools`, then
`make check-setup` again. `make setup-tools` creates the gitignored `.venv-tools/`
at the Python minor pinned in `.python-version` (read by pyenv/uv/mise).
Make adds `.venv-tools/bin` (`.venv-tools/Scripts` on Windows) to its recipes'
PATH when present, so activation and global installs are unnecessary.

On Linux x86_64 the three host binaries a fresh clone lacks install in order
(`ZIG_LINUX_SHA256`/`UV_SHA256`/`SHELLCHECK_SHA256` from the `Makefile` are
the Linux x86_64 digests; this snippet is Linux x86_64 only. On macOS,
substitute that platform's tarball and digest from the same release pages
and use `shasum -a 256 -c` in place of `sha256sum -c` (BSD `sha256sum` is
absent there); on Windows install `zig.exe`, `shellcheck.exe` and `uv.exe`
from their release pages: none of the digests below covers those platforms):

```bash
unset TAR_OPTIONS GZIP XZ_DEFAULTS XZ_OPT  # ambient tar steering must not reach extraction (see Makefile)
version=$(sed -n 's/^[[:space:]]*\.minimum_zig_version[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' build.zig.zon)
sha256=$(sed -n 's/^ZIG_LINUX_SHA256 := //p' Makefile)
curl -q -fsSL --retry 3 --retry-connrefused --retry-all-errors --connect-timeout 30 --max-time 300 --proto '=https' --proto-redir '=https' -o /tmp/zig.tar.xz "https://ziglang.org/download/${version}/zig-x86_64-linux-${version}.tar.xz"
printf '%s  %s\n' "$sha256" /tmp/zig.tar.xz | sha256sum -c -
mkdir -p ~/.local/zig-dist
tar -xJf /tmp/zig.tar.xz -C ~/.local/zig-dist --strip-components=1 --no-same-owner --no-same-permissions
mkdir -p ~/.local/bin   # a clean machine may not have it yet; `install` fails without it
install -m 0755 ~/.local/zig-dist/zig ~/.local/bin/zig   # keep lib/ beside it; add ~/.local/bin to PATH

version=$(sed -n 's/^UV_VERSION := //p' Makefile)
sha256=$(sed -n 's/^UV_SHA256 := //p' Makefile)
curl -q -fsSL --retry 3 --retry-connrefused --retry-all-errors --connect-timeout 30 --max-time 300 --proto '=https' --proto-redir '=https' -o /tmp/uv.tar.gz "https://github.com/astral-sh/uv/releases/download/${version}/uv-x86_64-unknown-linux-gnu.tar.gz"
printf '%s  %s\n' "$sha256" /tmp/uv.tar.gz | sha256sum -c -
tar -xzf /tmp/uv.tar.gz -C /tmp --strip-components=1 uv-x86_64-unknown-linux-gnu/uv
mkdir -p ~/.local/bin   # a clean machine may not have it yet; `install` fails without it
install -m 0755 /tmp/uv ~/.local/bin/uv   # any dir already on PATH

version=$(sed -n 's/^SHELLCHECK_VERSION := //p' Makefile)
sha256=$(sed -n 's/^SHELLCHECK_SHA256 := //p' Makefile)
curl -q -fsSL --retry 3 --retry-connrefused --retry-all-errors --connect-timeout 30 --max-time 300 --proto '=https' --proto-redir '=https' -o /tmp/shellcheck.tar.xz "https://github.com/koalaman/shellcheck/releases/download/v${version}/shellcheck-v${version}.linux.x86_64.tar.xz"
printf '%s  %s\n' "$sha256" /tmp/shellcheck.tar.xz | sha256sum -c -
tar -xJf /tmp/shellcheck.tar.xz -C /tmp --strip-components=1 "shellcheck-v${version}/shellcheck"
mkdir -p ~/.local/bin   # a clean machine may not have it yet; `install` fails without it
install -m 0755 /tmp/shellcheck ~/.local/bin/shellcheck
```

Make accepts only the Zig version in `build.zig.zon`. `make check-pins`
(part of `make lint`) rejects inline workflow tool pins, disagreement
between the Makefile and `build.zig.zon`, and C warnings in
`scripts/check_header.py` that differ from `c_flags` in `build.zig`.

No build dependencies are fetched. `make check-vendored` verifies the
vendored `deps/` headers against `deps/SHA256SUMS`. `make check-sbom`
compares the consumer inventory `SBOM.cdx.json` without writing. Regenerate
with `make update-sbom` (`python3 scripts/gen_sbom.py` under the pinned
interpreter). `make lint` requires full git history. The release-version
gate fails closed on shallow clones (`git clone --depth 1`). Run
`git fetch --unshallow` if it cannot find a cut commit.

`make parity` diffs each swept `-Dmss-version` build against a copyrighted
reference DLL under `references/`. These DLLs are undistributed, so CI and
`make check` omit parity. Its one third-party Python package is declared in
`scripts/requirements.txt`. Create a venv because `uv pip install` requires
one. Activate it so `make parity` and `scripts/check_all_versions.sh` find
its `python3` (`python.exe` on Windows) on PATH.

```bash
UV_INDEX= UV_INDEX_URL= UV_EXTRA_INDEX_URL= UV_FIND_LINKS= UV_DEFAULT_INDEX= uv venv --no-config .venv --python 3.12 --no-python-downloads --clear
source .venv/bin/activate        # POSIX shells (Linux/macOS/MSYS2/Git Bash)
# .venv\Scripts\activate.bat    # Windows cmd; .venv/Scripts/Activate.ps1 in PowerShell
UV_INDEX= UV_INDEX_URL= UV_EXTRA_INDEX_URL= UV_FIND_LINKS= UV_DEFAULT_INDEX= uv pip install --no-config --require-hashes --default-index https://pypi.org/simple -r scripts/requirements.txt
```

The empty assignments clear an ambient index environment, so resolution
cannot fall through past PyPI; `--default-index` alone does not close an
extra index (PowerShell: clear those variables with
`Remove-Item Env:UV_INDEX` etc., or set each to an empty string).

Run `deactivate` when done. `.venv/` is gitignored.

The build installs optional `test_media/` (`test.wav`, `test.mid`,
`test.sf2`) beside the test binaries. Tests that need it skip when it is
absent, so a clone can build and pass without it.

## The loop

```bash
make setup              # fresh clone entry point: check-setup, setup-tools, check-setup again (once uv is on PATH; zig/uv/shellcheck installs stay manual, see Setup above)
make check-setup        # name every missing/unpinned tool in one run (run first on a fresh clone without uv)
make setup-tools        # .venv-tools with pinned ruff/yamllint (once, needs uv)
make build                # zig build -Doptimize=ReleaseFast (library + mss.h only)
make compile-all          # compile every artifact in Debug, installing nothing
make list-tests           # every declared test name (pick a FILTER substring from it)
make test FILTER=redbook  # one test, by substring of its name
make test                 # the whole suite (minutes)
make test-shipped         # the same suite in the shipped ReleaseFast mode
make test-v4              # the same suite at the pre-5.0 surface (-Dmss-version=4)
make test-baseline        # the conversion tests at the shipped baseline ISA level
make check-tests-collected  # every declared test ran in a test binary
make check-install-set    # plain native install is exactly the platform library + include/mss.h
make sanitize             # the same suite with the C undefined-behaviour sanitizer
make harnesses            # the native plugin harness in tests/
make check                # every Ubuntu CI check (compile-all/test-baseline early)
```

`make help` lists every target. For the edit-test loop, a filter rebuilds only
the test binary whose declared names match, runs only matching tests and
fails if none match. `make test1 <substring>` spells that loop with the
filter as a positional argument (add `MODE=shipped|baseline|v4|sanitize`
for those suites; every word after `test1` joins the filter, so
`make test1 caller PCM` works, and a filter with shell metacharacters
beyond spaces keeps the `FILTER=` spelling).
`zig build compile-all` (Debug by default) compiles
every artifact and installs nothing; `make list-tests` prints every
declared test name to pick the substring from. Tests run quietly by
default. Set `OPENMILES_DEBUG=1` to enable tracing and write
`openmiles.log`.

Judge unfiltered `make test` by its exit status and requested
`N/N tests passed` summary. Zig 0.17.1 prints
`failed command: ... --listen=-` even when a run exits 0 if a test writes to
stderr. An otherwise empty project with one test that prints a line reproduces it.

`make test-shipped` runs `zig build test -Doptimize=ReleaseFast`, the shipped
mode. Only this gate sees silent UB from checks Debug would trap (for example
overflow) and optimize-mode branch differences. Slower compilation makes
it a separate step. `make harnesses` and the `zig build harnesses` step in
`make check`/CI select ReleaseFast for the same reason (the dlopen path
`zig build test` cannot reach); `make check-build-modes` fails any timed,
run or shipped-compile command that names no mode, Debug edit-loop and
compile-all uses excepted by name.

The shipped DLL builds at Zig's baseline for x86-windows (no `-Dcpu` in any
release recipe: SSE2, no AVX/FMA), while the native test target resolves
the host CPU. `make test-baseline` runs the vendored PCM conversion tests
at that baseline level in ReleaseFast, so a bit difference between the
native and shipped levels fails there instead of passing unseen.

`make check-tests-collected` compares names embedded in both test binaries
with every `test "name"` under `src/`. Collection relies on imports
(`_ = @import(...)` in `src/test_root.zig` and `src/engine_test_root.zig`),
so an unimported file can silently skip its tests. See
`scripts/check_test_collection.py`.

`make sanitize` runs `zig build test -Dsanitize` in Debug. It adds the
undefined-behaviour sanitizer to every C translation unit (bindings, vendored
headers pulled in by translate-C, and `tests/*.c` harnesses). Debug
`make test` already enables Zig safety checks. C instrumentation takes
longer, so CI runs it separately.

## Before you push

`make check` refuses a dirty tree first, untracked files included
(`make check-repro` compares against `git archive HEAD`; gitignored paths
such as `test_media/` do not count), then runs `make lint`, `make build`, `make compile-all`, `make test`, `make test-shipped`,
`make test-v4`, `make test-baseline`, `make check-tests-collected`,
`make check-install-set`, `make sanitize`, `make harnesses`, the
x86-windows cross-compile, `make cross-targets` (the other README-claimed
targets), `make check-repro`, `zig build harnesses`
(compile-checking the four C harnesses), a shipped-mode native rebuild, and
the shipped-artifact check: what `.github/workflows/ci.yml` runs
on Ubuntu, except that `compile-all` and `test-baseline` run earlier here
to fail fast. The mss-version 4 run (`make test-v4`) is the only gate on the
pre-5.0 plugin-scan surface the default mss-version 9 build skips
(Miles 6 measurements, pre-9 preference defaults); the baseline run is
the shipped-ISA proof above. CI also builds and tests on Windows, and
there runs the shipped-baseline conversion tests (`zig build
test-baseline`) without make; the Ubuntu-only steps (lint, shipped-mode
and mss-version 4 suites, collected-test and install-set checks,
sanitizer, harness, cross-compile, reproducibility) still do not run
there. Nothing in the library is Linux-only, but a change that builds on
only one host shows up there rather than locally.

`zig build` builds the library on the CI hosts (Ubuntu and Windows) and
cross-compiles to other targets such as aarch64; a native macOS build is
refused by name in `build.zig` (untested, needs the macOS SDK), so macOS
is a Wine host only, never a native build or test host.
`zig build test` supports x86 (including 32-bit) and x86_64.
It excludes aarch64, riscv64 and 32-bit ARM. On any aarch64 OS, Zig maps
`callconv(.winapi)` to `aapcs_win` by architecture, which stage2 lacks.
Only x86-Windows emits stdcall exports, so the aarch64 library builds but
the test binaries do not. Read the README before reporting an ARM build bug.

Make recipes need POSIX tooling (`sh`, GNU make, `sed`, `command -v`),
`shellcheck` and Python 3.12 (`PYTHON_VERSION` in the `Makefile`), named
`python3` or `python`. Two of the three `scripts/*.sh` gates also
require `bash` for arrays (`#!/usr/bin/env bash`); the third
(`print_test_skips.sh`) is POSIX `sh`. Windows needs MSYS2, Cygwin
or Git Bash for the shell tooling. The Windows runner lacks them, so CI
runs `make lint` on Ubuntu only. The Python gates
(`$(PYTHON) scripts/<name>.py`) run unchanged on Windows Python. Only the
launcher is platform-specific.

`make lint` is `zig fmt --check`, `ruff check`, `ruff format --check`,
`shellcheck scripts/*.sh`, `shellcheck` over every `run:` block in `.github`,
`yamllint .github`, plus the header-parity, example-compile, version-sweep,
release-version, vendored-checksum, SBOM-drift, threat-model-reference,
configuration-documentation, release-archive, and pin-agreement checks.
`make format` applies the two formatters.

No host-side setting substitutes for the required status checks on
`main`: branch protection lives in the GitHub repository settings, not in
this tree, so a tree that forgets to note it can merge with a red or absent
`Build and Test (ubuntu-24.04)` / `Build and Test (windows-2025)` check.
Require both matrix legs (plus a passing `make check` locally) before
merging; the release workflow re-runs `make lint` and the suites at the
tag, but it publishes from that tag alone and cannot retroactively reject
a merge.

An entry belongs under `## [Unreleased]` only until its release is cut: cut
it in the same commit by bumping `.version` in `build.zig.zon` past the last
tagged release, moving the notes under `## [<version>] - <date>` with footer
compare links, bumping the `TEST_VERSION` fallback in `tests/test_utils.h`,
and running `make update-sbom`. The gate also fails a consumer-facing change
that lands after its section is cut with no later changelog entry
(`make check-release-version`, in `make lint`), so a post-cut change belongs
under `## [Unreleased]` of the next version, cut with that bump, never in
the cut section.

## The harnesses in `tests/`

`make test` runs the Zig test binaries only. A change needs a Zig test; a
harness in `tests/` covers ground the Zig binaries cannot but does not replace
one. Of the five, `native_rib_test` is the only one the host runs, and it has a
target:

```bash
make harnesses            # installs native_rib_test, then runs it from zig-out/bin
```

It is in `make check` and CI, and it is the only coverage of the plugin
discovery path that loads a real `.asi` file from disk: the `zig build test`
binaries are static-pie, so they cannot `dlopen` a plugin, and their
`DynLib.open` test skips when the open fails. It finds
`plugins/mock.asi` next to its own executable, so it must run
from `zig-out/bin`, as the recipe does. `make cross` installs a PE plugin at
that same path, so the target first installs its own native copy
(`zig build install-harness -Doptimize=ReleaseFast`); in that order nothing is left over from a
Windows build. A plain `zig build` does not install the harnesses:
`zig build harnesses -Doptimize=ReleaseFast` compiles all four C harnesses plus `native_rib_test`
and `mock.asi` (so they cannot break unnoticed) and
`zig build install-harness -Doptimize=ReleaseFast` installs `native_rib_test` plus `mock.asi`
(and `test_media/` when present).

The four Windows C harnesses (`play_test`, `midi_test`, `full_suite`, and
`rib_test`) use `LoadLibrary` to call exports from the built `mss32.dll`.
Neither local gates nor CI run them. `make check` compile-checks them with
`zig build harnesses -Doptimize=ReleaseFast` after `make cross`, since `make harnesses` only runs
`zig build install-harness -Doptimize=ReleaseFast`, which never builds them. No step installs their
executables (for x86-windows, `install-harness` installs
`native_rib_test.exe` and `plugins/mock.asi`, plus `test_media/` when
present). To verify changes by hand on Windows, copy the executable from
the cache beside `mss32.dll` and run it from `zig-out/bin`:

```
zig build -Dtarget=x86-windows -Doptimize=ReleaseFast
zig build harnesses -Dtarget=x86-windows -Doptimize=ReleaseFast
cp "$(find .zig-cache -name full_suite.exe | head -n 1)" zig-out/bin/
cd zig-out/bin && full_suite.exe
```

`play_test` and `midi_test` require positional fixture paths
(`test_media/test.wav`, `test_media/test.mid`, `test_media/test.sf2`) and
name missing files. `full_suite` takes those paths in that order and uses
the fixture for each omitted path. `rib_test` takes no arguments.

All four print usage to stdout and exit 0 for `-h` or `--help`. Bad flags
or extra arguments print usage to stderr and exit 2. Checks report to stdout,
keeping fatal diagnostics on stderr and outside piped reports. Linux builds
compile but cannot run because `deps/windows_stub.h` resolves no exports and
every call would use a null pointer.

## What a change is expected to carry

- A changelog entry in `CHANGELOG.md`, cut under `## [<version>] - <date>`
  in the same commit as its `.version` bump (see above), in the
  Keep-a-Changelog section for its kind.
- Tests. A bug fix gets the failing test first; Zig tests live in the `test`
  blocks of the module they cover, with the module-level suites in
  `src/test_root.zig` and `src/engine_test_root.zig`. The harnesses in `tests/`
  are separate, described above.
- An entry in `docs/API_STATUS.md` when a function's implementation status
  changes, and the relevant `README.md` table when a coverage claim does.

## Generated and vendored files

`deps/SHA256SUMS` pins vendored source under `deps/`. Follow
`deps/README.md` to update it. Declare new exports in `src/mss.h` in the
same change. `make check-header` compares it with `src/main.zig`'s export
table for every `-Dmss-version`.
