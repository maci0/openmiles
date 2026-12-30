# Contributing

## Setup

Thirteen version-pinned tools (exact pins refuse any other version; floors refuse older):

| Tool | Version | Declared in | Notes / Install |
|------|---------|-------------|-----------------|
| Zig | 0.17.1 | `build.zig.zon` `.minimum_zig_version` | Verify tarball (`sha256sum -c`) against `ZIG_LINUX_SHA256` / `ZIG_WINDOWS_SHA256` in `Makefile` |
| uv | 0.14.0 | `Makefile` `UV_VERSION` | Verify tarball against `UV_SHA256` (no unverified `/install.sh`) |
| ruff | 0.17.8 | `Makefile` `RUFF_VERSION` | `make setup-tools` (`.venv-tools/`, `--require-hashes`) |
| yamllint | 1.38.0 | `Makefile` `YAMLLINT_VERSION` | `make setup-tools` |
| shellcheck | 0.9.0 | `Makefile` `SHELLCHECK_VERSION` | Verify tarball against `SHELLCHECK_SHA256` |
| objdump | 2.42 | `Makefile` `OBJDUMP_VERSION` | binutils 2.42 (release PE smoke) |
| readelf | 2.42 | `Makefile` `OBJDUMP_VERSION` | binutils 2.42 (`check-install-set` ELF) |
| Python | 3.12 | `Makefile` `PYTHON_VERSION`, `.python-version` | `python3` or `python` on PATH |
| zip | 3.0 | `Makefile` `ZIP_VERSION` | Info-ZIP 3.0 (`package_release.sh`) |
| git | 2.43.0 | `Makefile` `GIT_MIN_VERSION` (`>=`) | Full history (`git fetch --unshallow` if shallow) |
| tar | 1.35 | `Makefile` `TAR_MIN_VERSION` (GNU `>=`, BSD ok) | Tarball extraction, `check-repro` |
| coreutils | 9.4 | `Makefile` `COREUTILS_MIN_VERSION` (GNU `>=`, BSD ok) | `dd`/`od`/`sha256sum` (`shasum`) |
| gh | 2.40.0 | `Makefile` `GH_MIN_VERSION` (`>=`; release pins `GH_VERSION` 2.45.0 / `GH_SHA256`) | Release job only |

With `uv`, `zig`, `shellcheck`, and Python 3.12 on PATH, run `make setup` (`check-setup` -> `setup-tools` -> `check-setup`; Make prepends `.venv-tools/bin` or `.venv-tools/Scripts` automatically).

Linux x86_64 host install (Makefile digests below are Linux x86_64 only; macOS: use macOS tarballs/digests + `shasum -a 256 -c`; Windows: install `.exe` from release pages):

```bash
unset TAR_OPTIONS GZIP XZ_DEFAULTS XZ_OPT  # ambient tar steering must not reach extraction (see Makefile)
version=$(sed -n 's/^[[:space:]]*\.minimum_zig_version[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' build.zig.zon)
sha256=$(sed -n 's/^ZIG_LINUX_SHA256 := //p' Makefile)
curl -q -fsSL --retry 3 --retry-connrefused --retry-all-errors --connect-timeout 30 --max-time 300 --proto '=https' --proto-redir '=https' -o /tmp/zig.tar.xz "https://ziglang.org/download/${version}/zig-x86_64-linux-${version}.tar.xz"
printf '%s  %s\n' "$sha256" /tmp/zig.tar.xz | sha256sum -c -
mkdir -p ~/.local/zig-dist
tar -xJf /tmp/zig.tar.xz -C ~/.local/zig-dist --strip-components=1 --no-same-owner --no-same-permissions
mkdir -p ~/.local/bin   # a clean machine may not have it yet; `install` fails without it
ln -sf ~/.local/zig-dist/zig ~/.local/bin/zig   # symlink, not a copy: zig finds lib/ beside the real binary, so a copied exe fails with 'unable to find zig installation directory'; add ~/.local/bin to PATH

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

Optional `make parity` (not part of CI or `make check`; needs uncommitted ref DLLs in `references/`):
```bash
make setup-parity
source .venv/bin/activate        # POSIX shells (Linux/macOS/MSYS2/Git Bash)
# .venv\Scripts\activate.bat    # Windows cmd; .venv/Scripts/Activate.ps1 in PowerShell
```

Optional `test_media/` (`test.wav`, `test.mid`, `test.sf2`) installs beside test binaries when present; tests skip otherwise.

## The Dev Loop

```bash
make setup                  # check-setup -> setup-tools -> check-setup
make check-setup            # report missing/unpinned tools
make build                  # ReleaseFast library + mss.h
make compile-all            # compile all artifacts in Debug (no install)
make list-tests             # list all declared test names
make test FILTER=redbook    # filtered Debug test (or: make test1 redbook [MODE=shipped|baseline|v4|sanitize])
make test                   # full Debug suite
make test-shipped           # full ReleaseFast suite
make test-v4                # pre-5.0 surface (-Dmss-version=4)
make test-baseline          # ReleaseFast PCM tests at x86-windows baseline ISA (SSE2)
make check-tests-collected  # assert every src/ test is imported
make check-install-set      # assert exact native install set + ELF hardening
make sanitize               # Debug suite with C UBSan (-Dsanitize)
make harnesses              # install and run native_rib_test from zig-out/bin
make check                  # full Ubuntu CI suite (requires clean git tree)
```

Judge `make test` by exit code and `N/N tests passed` (Zig 0.17.1 prints `failed command: ... --listen=-` on exit 0 if a test writes stderr). Set `OPENMILES_DEBUG=1` to trace tests. `make check-build-modes` enforces `ReleaseFast` on timed/run/shipped commands.

## Before Pushing

Run `make check` on a clean tree (refuses untracked files; gitignored paths excluded). It mirrors Ubuntu CI (`lint`, `build`, `compile-all`, `test`, `test-shipped`, `test-v4`, `test-baseline`, `check-tests-collected`, `check-install-set`, `sanitize`, `harnesses`, `cross`, `cross-targets`, `check-repro`, `zig build harnesses -Doptimize=ReleaseFast`, native rebuild, artifact check). Windows CI builds/tests + `zig build test-baseline` without make. Require both `Build and Test (ubuntu-24.04)` and `Build and Test (windows-2025)` in branch protection.

- **Hosts:** `zig build` runs on Ubuntu/Windows (native macOS refused; use Wine). `zig build test` needs x86/x86_64. Make needs POSIX `sh`, `sed`, `shellcheck`, Python 3.12 (`bash` for two `scripts/*.sh`; MSYS2/Cygwin/Git Bash on Windows; Python gates run natively on Windows).
- **`make lint`:** `zig fmt --check`, `ruff`, `shellcheck` (`scripts/*.sh` + `.github` `run:`), `yamllint .github`, and all header/example/version/release/vendored/SBOM/threat-model/config/archive/pin gates. `make format` formats Zig and Python.
- **Releases:** Add notes under `## [Unreleased]`. On cut: bump `build.zig.zon` `.version`, move notes to `## [<version>] - <date>` with compare links, bump `TEST_VERSION` in `tests/test_utils.h`, and run `make update-sbom` in one commit (`make check-release-version`).

## Harnesses in `tests/`

A change needs a Zig test (`src/` test blocks in `src/test_root.zig` / `src/engine_test_root.zig`); a harness does not replace one. `make harnesses` installs and runs `native_rib_test` from `zig-out/bin` (only `dlopen` coverage of `plugins/mock.asi`).

Four Windows C harnesses (`play_test`, `midi_test`, `full_suite`, `rib_test`) load `mss32.dll` via `LoadLibrary`; neither CI nor local gates run them (`make check` compile-checks them via `zig build harnesses -Doptimize=ReleaseFast`; Linux builds compile but cannot run because `windows_stub.h` resolves no exports). Manual Windows run:
```
zig build -Dtarget=x86-windows -Doptimize=ReleaseFast
zig build harnesses -Dtarget=x86-windows -Doptimize=ReleaseFast
cp "$(find .zig-cache -name full_suite.exe | head -n 1)" zig-out/bin/
cd zig-out/bin && full_suite.exe
```
`play_test`/`midi_test` take positional `test_media/` paths; `full_suite` defaults omitted paths; `rib_test` takes none. All four: `-h`/`--help` -> stdout (0), bad args -> stderr (2).

## Change Checklist

- `CHANGELOG.md` entry (cut with `.version` bump), Zig tests (failing test first for fixes), `docs/API_STATUS.md`/`README.md` updates if status changed, new exports in `src/mss.h` (`make check-header`), vendored updates per `deps/README.md`.

## Website & Atlas

Built by `.github/workflows/pages.yml` from `site/`, `docs/statemachines/`, `docs/API_STATUS.md`, `src/main.zig` using [Bun](https://bun.sh) (`site/.bun-version`). From `site/`:
```bash
bun install --frozen-lockfile
bun run validate                      # every machine definition and its citations
bun run build                         # writes site/dist
bun test                              # after a build: links, simulator, citations
```
Update atlas machines if `src/` edits break `bun run validate`. Rules: [docs/statemachines/AUTHORING.md](https://github.com/maci0/openmiles/blob/main/docs/statemachines/AUTHORING.md), [site/DESIGN.md](https://github.com/maci0/openmiles/blob/main/site/DESIGN.md).
