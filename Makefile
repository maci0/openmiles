.PHONY: all build test check clean setup-tools check-setup lint format check-header check-examples check-versions check-release-version check-pins check-python check-yaml check-threat-model update-threat-model check-config check-release-archive check-workflow-shell check-tests-collected check-test-skips check-install-set test-shipped check-toolchain check-host-tools check-interpreter check-parity-tools check-vendored check-sbom update-sbom cross parity sanitize harnesses check-repro help

# The one toolchain this project builds with. build.zig.zon carries
# .minimum_zig_version, but that is a floor, not the version the output was
# verified against; a stray zig on PATH would silently build anyway. Read the
# version from build.zig.zon so it is declared once: CI and the release
# workflow read the same field, and nothing has to be kept in sync by hand.
ZIG_VERSION := $(shell sed -n 's/^[[:space:]]*\.minimum_zig_version[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' build.zig.zon)

# The gate interpreter, resolved rather than assumed: `python3` is the name on
# Linux and macOS, `python` the one a Windows install puts on PATH, and a
# shebang line is not honoured by every shell that can run make. The gates are
# invoked as `$(PYTHON) scripts/...` so one resolution covers every call site.
PYTHON := $(shell command -v python3 2>/dev/null || command -v python 2>/dev/null)

# Deterministic gate runs: PYTHONHASHSEED=0 makes hash iteration order stable
# across runs (scripts/gen_sbom.py imports check_vendored; set/dict order leaks
# into messages and any generated output otherwise), and DONTWRITEBYTECODE
# keeps the tree clean of __pycache__ written next to the checked-in gates.
# LC_ALL=C/TZ=UTC pin sort order and any formatted dates in gate/build output
# so a run under a different locale or timezone compares identically
# (reproducible-builds.org practice); a command-line assignment still wins.
export PYTHONHASHSEED = 0
export PYTHONDONTWRITEBYTECODE = 1
export LC_ALL := C
export TZ := UTC

# The pinned linters live in .venv-tools (see `make setup-tools`); put that
# venv's bin on PATH for recipe shells only when it exists, so a contributor
# who ran setup-tools needs no activation step and no global install. It is
# prepended, not appended: a stray global ruff/yamllint earlier on PATH would
# otherwise shadow the pinned pair, and `make setup-tools` then fixes nothing
# (`check-setup` refuses the wrong version it finds first). The venv wins
# whenever it exists, CI's ~/.local/bin symlinks included. On Windows the
# venv is .venv-tools/Scripts.
ifneq ($(wildcard .venv-tools/bin/ruff),)
export PATH := $(CURDIR)/.venv-tools/bin:$(PATH)
endif
ifneq ($(wildcard .venv-tools/Scripts/ruff.exe),)
export PATH := $(CURDIR)/.venv-tools/Scripts:$(PATH)
endif

# The harness binary carries a .exe suffix on a Windows host, where the file
# name the build installs is native_rib_test.exe. Resolved rather than assumed
# so the same recipe runs under MSYS2, Cygwin, and Git Bash. Each of those
# reports a different `uname -s` family (MINGW*, MSYS*, CYGWIN*), and a
# findstring naming only the first left Cygwin and an MSYS2 msys shell
# running ./native_rib_test against a name that does not exist.
HOST_OS := $(shell uname -s 2>/dev/null)
EXE_SUFFIX := $(if $(filter MINGW% MSYS% CYGWIN% Windows%,$(HOST_OS)),.exe,)

# Exported so the `test` and `sanitize` recipes read FILTER from the
# environment rather than splicing a caller's argument into the recipe text.
export FILTER

# Pin locale and timezone for every recipe shell, as package_release.sh
# already does for the archive: an ambient LC_ALL/TZ reaching zig or the
# gates would make a local build differ from CI's for no source reason
# (collation in sort-backed gates, local dates in diagnostics). Exported,
# not per-recipe, so a new target cannot forget it.
export LC_ALL := C
export TZ := UTC

# SOURCE_DATE_EPOCH pinned to the HEAD commit time when the caller has not
# set it, so every `make` invocation stamps archives and any toolchain
# honoring the variable (__DATE__/__TIME__ in clang) identically on this
# checkout and in CI (ci.yml pins the same value). An empty result (not a
# git checkout) leaves the variable unset rather than stamping a fabricated
# epoch; package_release.sh then refuses to package without one.
ifeq ($(origin SOURCE_DATE_EPOCH),undefined)
SOURCE_DATE_EPOCH := $(shell git log -1 --format=%ct 2>/dev/null)
endif
ifneq ($(SOURCE_DATE_EPOCH),)
export SOURCE_DATE_EPOCH
endif

all: build

# Fail before any compile work, with a clear message, rather than letting an
# unpinned zig produce artifacts nobody compared against the references.
check-toolchain:
	@[ -n "$(ZIG_VERSION)" ] || { echo "error: no .minimum_zig_version in build.zig.zon" >&2; exit 1; }
	@command -v zig >/dev/null 2>&1 || { echo "error: zig $(ZIG_VERSION) not found on PATH" >&2; exit 1; }
	@v=`zig version`; [ "$$v" = "$(ZIG_VERSION)" ] || { echo "error: zig $(ZIG_VERSION) required, found $$v" >&2; exit 1; }

build: check-toolchain
	zig build

# make test FILTER=<substring> runs only the tests whose name contains it;
# the full suite takes minutes, the filtered run seconds.
#
# A filter that matches no test name is a typo, not a green run, and zig
# reports a zero-test run as success, so build.zig rejects such a filter before
# any compile work; the check lives there so `zig build test -Dtest-filter=...`
# is covered on its own, not just through this recipe. FILTER reaches zig as
# a quoted shell argument read from the environment, so a value carrying
# spaces or shell metacharacters is passed through rather than re-split.
#
# The unfiltered run asks for --summary all. Zig 0.17.1 prints a "failed
# command: ... --listen=-" line after a test artifact writes to stderr and
# exits 0, so a green full run otherwise ends on a line that reads as a
# failure; the summary's "N/N tests passed" is what settles it. A filtered run
# asks for it too, through the same flag on each filtered command below: a
# quiet filtered pass names no count, so a filter the build accepted but the
# runner matched nothing in would read as a green edit-test loop. The summary
# is per binary for the two test roots, and a filter that matches in one
# binary only still ends on a count that settles what ran. A cached run
# prints no count at all, so the recipes match the filter against the
# declared test names in each root's files before the run
# (scripts/filter_roots.py) and name the binary that runs zero tests
# there; grepping the summary's wording for that note fired on every
# cached run, both-binary filters included, and a Zig upgrade renaming
# the line would retire it silently.
#
# One test asserts a wall-clock bound that only holds in the shipped
# ReleaseFast mode (src/engine/midi.zig, "a swap whose bank ..."), and
# skips in every other mode. Asked for by name through the single-test
# loop it must not pass with nothing run, so build.zig refuses a filter
# whose only match is that test (any substring naming it alone, not
# only ones containing "a swap whose bank") and names the shipped
# route; the Debug (`test`) and sanitizer recipes keep the identical
# refusal for the full needle so `make test` names `make test-shipped`
# rather than a raw zig line. The unfiltered run leaves it out and the
# skip note above says so (the shipped recipe below drops that note,
# since there the test runs).
#
# The summary's skipped count names none of the tests behind it, so the
# unfiltered run names every conditional skip that fires in this
# configuration before the run: scripts/print_test_skips.sh lists the
# SkipZigTest sites under src/ (the soundfont fixture, the three Miles
# 6.0/6.1 measurements the default mss-version 9 build skips, the
# Windows-only stream test, and the dynlib engine tests) and prints one
# only where its condition holds here. A filtered run prints the notes
# whose test name contains the filter: a filter can name a test whose
# body then skips (the Miles 6 measurements at the default mss-version),
# and a cached run's summary prints no count at all, so without the note
# that pass reads as the test having run. Its summary still prints.
test: check-toolchain check-interpreter
	@if [ -n "$$FILTER" ]; then \
	  case "$$FILTER" in *"a swap whose bank"*) echo "error: 'a swap whose bank...' asserts its wall-clock bound only in the shipped ReleaseFast mode and skips in Debug; run: make test-shipped FILTER='a swap whose bank'" >&2; exit 1 ;; esac; \
	  notes=$$(sh scripts/print_test_skips.sh) || { printf '%s\n' "$$notes"; exit 1; }; \
	  printf '%s\n' "$$notes" | grep -F -- "$$FILTER" || true; \
	  $(PYTHON) scripts/filter_roots.py "$$FILTER"; \
	  out=$$(zig build test -Dtest-filter="$$FILTER" --summary all 2>&1); rc=$$?; \
	  printf '%s\n' "$$out"; \
	  exit $$rc; \
	else \
	  sh scripts/print_test_skips.sh; \
	  zig build test --summary all; \
	fi

# The shipped mode, because Debug cannot see two things ReleaseFast does:
# safety checks off (an overflow or out-of-bounds read Debug traps on is
# silent UB optimized) and every optimization (a branch on the optimize
# mode, an assertion the optimizer removes). `test` is Debug, so a failure
# that only the shipped shape has reaches a player first. ReleaseSafe keeps
# the safety checks and drops only the optimization, so it covers neither.
# -Doptimize=ReleaseFast on the same test binaries, FILTER works here too.
test-shipped: check-toolchain check-interpreter
	@if [ -n "$$FILTER" ]; then \
	  notes=$$(sh scripts/print_test_skips.sh) || { printf '%s\n' "$$notes"; exit 1; }; \
	  printf '%s\n' "$$notes" | grep -F -- "$$FILTER" | grep -v "a swap whose bank" || true; \
	  $(PYTHON) scripts/filter_roots.py "$$FILTER"; \
	  out=$$(zig build test -Doptimize=ReleaseFast -Dtest-filter="$$FILTER" --summary all 2>&1); rc=$$?; \
	  printf '%s\n' "$$out"; \
	  exit $$rc; \
	else \
	  notes=$$(sh scripts/print_test_skips.sh) || { printf '%s\n' "$$notes"; exit 1; }; \
	  printf '%s\n' "$$notes" | grep -v "a swap whose bank" || true; \
	  zig build test -Doptimize=ReleaseFast --summary all; \
	fi

# The undefined-behaviour sanitizer build. Separate from `test` on purpose: it
# rebuilds every C translation unit with instrumentation, so it is minutes
# slower than a plain run and CI runs it as its own job rather than making every
# pull request pay for it. FILTER works here too. Zig's own safety checks are
# already on in the Debug build `test` uses; what this adds is UB in the C
# sources and the vendored headers translate-C pulls in, which is where the
# interpreter code in src/ actually lives.
sanitize: check-toolchain check-interpreter
	@if [ -n "$$FILTER" ]; then \
	  case "$$FILTER" in *"a swap whose bank"*) echo "error: 'a swap whose bank...' asserts its wall-clock bound only in the shipped ReleaseFast mode and skips under -Dsanitize (Debug); run: make test-shipped FILTER='a swap whose bank'" >&2; exit 1 ;; esac; \
	  notes=$$(sh scripts/print_test_skips.sh) || { printf '%s\n' "$$notes"; exit 1; }; \
	  printf '%s\n' "$$notes" | grep -F -- "$$FILTER" || true; \
	  $(PYTHON) scripts/filter_roots.py "$$FILTER"; \
	  out=$$(zig build test -Dsanitize -Dtest-filter="$$FILTER" --summary all 2>&1); rc=$$?; \
	  printf '%s\n' "$$out"; \
	  exit $$rc; \
	else \
	  sh scripts/print_test_skips.sh; \
	  zig build test -Dsanitize --summary all; \
	fi

# Everything .github/workflows/ci.yml runs, in the same order, so a failure
# here is the same failure CI would give. `zig build harnesses` compiles the
# four C harnesses the `harnesses` target below never builds (it installs and
# runs native_rib_test only): off the default target since the harnesses left
# it, nothing else compiles them, so a broken one would surface on Windows,
# by hand, rather than here. It installs nothing.
#
# The aggregate is a recipe, not a prerequisite list: several steps install
# to the same zig-out paths (build, the test binaries, install-harness, the
# cross DLL all write there), so prerequisites of one target under `make -j`
# would run concurrently and race on those paths. As a recipe the steps run
# in order however make was invoked, while zig's own job pool still
# parallelizes each step's compiles. Each step prints its elapsed seconds
# (start kept per step, end-start on the line after it): hosted CI keeps
# step times itself, but a local `make check` kept none, so which step grew
# stayed a guess. A failed step still fails the recipe at once; its timing
# line is printed first.
check:
	@start=$$(date +%s); $(MAKE) --no-print-directory lint; rc=$$?; echo "timing: lint $$(( $$(date +%s) - start ))s"; exit $$rc
	@start=$$(date +%s); $(MAKE) --no-print-directory build; rc=$$?; echo "timing: build $$(( $$(date +%s) - start ))s"; exit $$rc
	@start=$$(date +%s); $(MAKE) --no-print-directory test; rc=$$?; echo "timing: test $$(( $$(date +%s) - start ))s"; exit $$rc
	@start=$$(date +%s); $(MAKE) --no-print-directory test-shipped; rc=$$?; echo "timing: test-shipped $$(( $$(date +%s) - start ))s"; exit $$rc
	@start=$$(date +%s); $(MAKE) --no-print-directory check-tests-collected; rc=$$?; echo "timing: check-tests-collected $$(( $$(date +%s) - start ))s"; exit $$rc
	@start=$$(date +%s); $(MAKE) --no-print-directory check-install-set; rc=$$?; echo "timing: check-install-set $$(( $$(date +%s) - start ))s"; exit $$rc
	@start=$$(date +%s); $(MAKE) --no-print-directory sanitize; rc=$$?; echo "timing: sanitize $$(( $$(date +%s) - start ))s"; exit $$rc
	@start=$$(date +%s); $(MAKE) --no-print-directory harnesses; rc=$$?; echo "timing: harnesses $$(( $$(date +%s) - start ))s"; exit $$rc
	@start=$$(date +%s); $(MAKE) --no-print-directory cross; rc=$$?; echo "timing: cross $$(( $$(date +%s) - start ))s"; exit $$rc
	@start=$$(date +%s); zig build harnesses; rc=$$?; echo "timing: zig build harnesses $$(( $$(date +%s) - start ))s"; exit $$rc

# The shipped artifact. A build that only passes natively can still fail to
# link as a 32-bit stdcall DLL, so check what ships. Gated on the toolchain for
# the same reason `build` is: a stray zig would produce a cross-compiled DLL
# nobody compared against the references, and this is the output that ships.
cross: check-toolchain
	zig build -Dtarget=x86-windows -Doptimize=ReleaseFast

# Local double-build proof, as release.yml runs it: rebuild the shipped DLL
# from a pristine copy (git ls-files, so zig-out/ and .zig-cache/ in this tree
# cannot leak in) under a different path, timezone and locale, and cmp the
# two images byte for byte. The global zig cache stays warm on purpose
# (content-addressed); the local cache is the mirror's own. Needs git, tar
# and cmp on PATH; fails named when any is missing rather than as a cmp diff.
check-repro: check-toolchain
	@command -v git >/dev/null 2>&1 || { echo "error: git not found on PATH (needed to stage a pristine copy for check-repro)" >&2; exit 1; }
	@command -v tar >/dev/null 2>&1 || { echo "error: tar not found on PATH (needed to stage a pristine copy for check-repro)" >&2; exit 1; }
	@command -v cmp >/dev/null 2>&1 || { echo "error: cmp not found on PATH (needed to compare the two builds for check-repro)" >&2; exit 1; }
	zig build -Dtarget=x86-windows -Doptimize=ReleaseFast
	@mirror=$$(mktemp -d) || exit 1; \
	trap 'rm -rf "$$mirror"' EXIT; \
	git ls-files -z | tar --null -T - -cf - | tar -xf - -C "$$mirror" || exit 1; \
	(cd "$$mirror" && TZ=Asia/Tokyo LC_ALL=C.UTF-8 zig build -Dtarget=x86-windows -Doptimize=ReleaseFast) || exit 1; \
	cmp "$$mirror/zig-out/bin/mss32.dll" zig-out/bin/mss32.dll || { echo "error: mss32.dll differs between paths/timezone/locale (see check-repro)" >&2; exit 1; }; \
	echo "check-repro: mss32.dll byte-identical from a second path, timezone and locale"

# The one harness in tests/ the host can actually run. native_rib_test links
# the native C runtime, so it reaches the dlopen path that `zig build test`
# cannot: the test bundle links musl statically, where dlopen is a stub. The
# other four harnesses load the built mss32.dll and only run on Windows.
#
# It has to run from zig-out/bin, because the plugin it loads is found in
# ./plugins next to the executable, so the recipe cds rather than naming the
# path. `zig build install-harness` installs native_rib_test + mock.asi (and
# test_media/ when present) and nothing else: a plain `zig build` no longer
# installs the harnesses, so depending on `build` alone would run against a
# leftover from an earlier install or fail on a clean tree. The install is
# also what re-places the native mock.asi: `cross` puts a PE image at that
# same path, so a run ordered after it would dlopen an executable of the
# wrong format and report a plugin failure that is really a leftover.
harnesses: check-toolchain
	zig build install-harness
	cd zig-out/bin && ./native_rib_test$(EXE_SUFFIX)

# The test binaries collect tests by import (`_ = @import(...)` in
# test_root.zig / engine_test_root.zig), so a test block in a file nothing
# imports runs nowhere and a green run still says so. This gate compares
# every `test "name"` a source declares with the names the two test
# binaries printed, read from the binaries themselves, so a dropped import
# fails here instead of at the next regression. It reads the names
# embedded in the two test binaries rather than re-running the suite
# `test` just ran, so it is its own target rather than part of `make test`
# only because the comparison, not the execution, is what it adds. See
# scripts/check_test_collection.py.
check-tests-collected: check-interpreter
	$(PYTHON) scripts/check_test_collection.py

# The default install collects by rule (build.zig's installArtifact +
# installFile), so a new artifact on the default step would ride into
# every consumer prefix unnoticed: the parity sweep asserts its own
# Windows set, but nothing asserted the plain native install every
# contributor and `zig build` consumer gets. Install into a fresh
# prefix and compare the whole set with the declared deliverables
# (libmss32.so + include/mss.h native). A name-pattern check would let
# other additions through.
check-install-set: check-toolchain
	@prefix=$$(mktemp -d); trap 'rm -rf "$$prefix"' EXIT; \
	if ! zig build --prefix "$$prefix" >/dev/null; then echo "error: native install build failed (see zig output above)" >&2; exit 1; fi; \
	installed=$$(find "$$prefix" -type f | sed "s|^$$prefix/||" | LC_ALL=C sort); \
	want=$$(printf 'include/mss.h\nlib/libmss32.so\n'); \
	if [ "$$installed" != "$$want" ]; then echo "error: native install set mismatch (expected: include/mss.h, lib/libmss32.so)" >&2; printf '  installed: %s\n' "$$(printf '%s' "$$installed" | tr '\n' ' ')" >&2; exit 1; fi; \
	echo "native install set exact: include/mss.h, lib/libmss32.so"

# Every gate under scripts/ needs an interpreter, and $(PYTHON) is resolved
# when make reads the makefile, so on a machine with neither name the recipe
# would run the script as a program and fail with the shell's own error (exit
# 127), naming neither the missing tool nor the fix. `make lint` catches this
# through check-host-tools; the individual targets are what a contributor runs
# while iterating, so they ask first. The message is the one the sibling
# preflights use.
# PYTHON_VERSION (below, beside the other tool pins) is the exact minor
# the gates run on: check-interpreter asserts the resolved interpreter is
# that minor, so a host resolving a different one fails here by name rather
# than running a gate variant nobody else ran.
check-interpreter:
	@[ -n "$(PYTHON)" ] || { echo "error: neither python3 nor python found on PATH; the scripts/*.py gates need one" >&2; exit 1; }
	@v=`$(PYTHON) --version 2>&1`; v=`printf %s "$$v" | sed 's/^Python //' | cut -d. -f1-2`; [ "$$v" = "$(PYTHON_VERSION)" ] || { echo "error: python $(PYTHON_VERSION) required, found $$v; the scripts/*.py gates are pinned to it (see PYTHON_VERSION)" >&2; exit 1; }

# src/mss.h declares the C surface; src/main.zig is the export table it must
# agree with, and src/root.zig the struct layouts, for every -Dmss-version.
# See scripts/check_header.py.
check-header: check-interpreter
	$(PYTHON) scripts/check_header.py

# The C snippets in the documentation are what a consumer copies first, so they
# are compiled against src/mss.h at the version each one names.
# See scripts/check_examples.py.
check-examples: check-interpreter
	$(PYTHON) scripts/check_examples.py

# Every -Dmss-version value must be swept against a reference DLL or declared
# unswept with a reason, and the five places that list the values must agree.
# See scripts/check_versions.py.
check-versions: check-interpreter
	$(PYTHON) scripts/check_versions.py

# build.zig.zon .version is the single source of truth; the changelog section
# and footer links and SBOM.cdx.json restate it. Assert they agree, and that
# .version advances past the last v* tag once Unreleased carries entries, so
# a forgotten bump fails here rather than at tag time. See
# scripts/check_release_version.py.
check-release-version: check-interpreter
	$(PYTHON) scripts/check_release_version.py

# deps/ holds vendored upstream headers, not package-manager downloads, so
# deps/SHA256SUMS is the only record of which bytes were reviewed.
check-vendored: check-interpreter
	$(PYTHON) scripts/check_vendored.py

# The CycloneDX inventory of the third-party code this release carries, derived
# from deps/README.md, deps/SHA256SUMS, scripts/requirements.txt,
# scripts/requirements-tools.txt, and build.zig.zon. It is checked, not written, here: a header swap or a pip bump
# that does not regenerate it fails the gate rather than publishing a stale
# inventory. See scripts/gen_sbom.py.
check-sbom: check-interpreter
	$(PYTHON) scripts/gen_sbom.py --check

# Regenerate SBOM.cdx.json (the write side of check-sbom): a vendored-header
# or pip-pin change that does not regenerate it fails check-sbom in
# `make lint`. Same generator the docs name as
# `python3 scripts/gen_sbom.py`, run under the pinned interpreter.
update-sbom: check-interpreter
	$(PYTHON) scripts/gen_sbom.py

# The gate scripts are the linter, so ruff checks them too: ruff.toml pins the
# rule set, and a script that crashes or stops reporting fails the gate
# silently. Pinned for the same reason as the zig above, so a newer local ruff
# cannot turn the tree red against a green CI.
RUFF_VERSION := 0.16.4

# Same reasoning for yamllint over .github. A workflow is the one file whose
# mistakes stay invisible until CI or a release is already running, and
# dependabot.yml decides which tool versions CI runs, so it is linted beside
# the workflows rather than left out of a directory-scoped run.
YAMLLINT_VERSION := 1.38.0

# uv is the third-party installer the two linters above arrive through, and it
# is a dependency like any other: a uv that resolves or builds a wheel
# differently is a different tree than the one the gate was reviewed against.
# ci.yml and release.yml each install it, so the version is declared here and
# both workflows read it, the same way they read the two linters above.
UV_VERSION := 0.12.19

# shellcheck is an analyzer in the lint gate, and the only one that
# arrived unpinned from the runner image, so its version drifted with the
# image rather than with a deliberate bump. Pinned like ruff/yamllint above;
# check-host-tools refuses any other version, and both workflows install it.
SHELLCHECK_VERSION := 0.9.0

# The optional shellcheck checks `make lint` enables, declared once here:
# the lint recipe and scripts/check_workflow_shell.py (which reads this
# line) must run the same set, or scripts/*.sh and the workflow run blocks
# are held to different standards and green-local turns red-remote.
SHELLCHECK_ENABLE := avoid-nullary-conditions,check-unassigned-uppercase,deprecate-which,quote-safe-variables,add-default-case,check-set-e-suppressed,check-extra-masked-returns

# The gate interpreter, pinned to a minor version like the tools above: the
# scripts/*.py gates run on whatever python3 the host resolves, and a host
# that resolves a different minor runs a gate nobody else ran. The minor is
# the pin, not the patch: ruff.toml's py310 floor stays the compatibility
# floor, and a patch bump within 3.12 does not change gate semantics the way
# a minor bump (new stdlib behaviour, new deprecations) can. Both workflows
# read it from here (check-pins holds them to that) and assert the runner's
# interpreter matches before `make lint` runs.
PYTHON_VERSION := 3.12

# objdump (binutils) is the PE reader the release smoke step gates the shipped
# DLL on. It was the last verification tool taken from the runner image
# unpinned: a binutils bump that changed header parsing would silently change
# what "32-bit PE with DYNAMIC_BASE/NX_COMPAT" means on release day. Pinned
# here; release.yml asserts it before it reads the DLL.
OBJDUMP_VERSION := 2.42

# zip (Info-ZIP) writes the release archive, so its version is part of what a
# byte-identical rebuild is compared against: a different compressor can emit
# different bytes for the same staged entries, and the release workflow's
# repackaging check would then fail on the tool rather than the tree.
# scripts/package_release.sh asserts this pin before it stages anything;
# release.yml asserts it too, before the first packaging run. Zip 3.0 is the
# long-stable 2008 build every host in the tree's support range ships, so the
# pin refuses a surprise rather than chasing a newer release.
ZIP_VERSION := 3.0

# git reads this clone's history for the release-version gate
# (scripts/check_release_version.py: git describe/log/rev-parse/merge-base).
# It stays host-installed like objdump/zip, but unlike them it carried no
# version floor: any git on PATH served, so the gate's verdict depended on a
# tool nobody recorded. A floor, not an exact pin, because history reads do
# not change gate semantics the way a compiler or analyzer version does; the
# floor is the oldest release whose output the gate was verified against,
# and it is also the SBOM version (gen_sbom.py inventories it as a system
# tool). check-setup and check-host-tools refuse only below the floor.
GIT_MIN_VERSION := 2.43.0

# The SHA-256 of the release tarball named by SHELLCHECK_VERSION above
# (shellcheck-v0.9.0.linux.x86_64.tar.xz, byte-identical across machines and
# listed independently by Spack and Hermit). Upstream publishes no digest
# beside the asset, so this pin is the integrity record: both workflows hash
# the download against it (sha256sum -c) before extracting, so a substituted
# or truncated tarball fails the install instead of running unverified.
# Bump it with SHELLCHECK_VERSION, from the new release's artifact.
SHELLCHECK_SHA256 := 700324c6dd0ebea0117591c6cc9d7350d9c7c5c287acbad7630fa17b1d4d9e2f

# The SHA-256 of the uv release tarball named by UV_VERSION above
# (uv-x86_64-unknown-linux-gnu.tar.gz from astral-sh/uv v0.12.19, as listed
# in astral-sh/versions). uv bootstraps itself in both workflows, so its
# bytes are hash-checked (sha256sum -c) before extraction, the same way
# shellcheck's are: a version pin alone does not say which bytes ran, and
# pipx-resolving uv unverified left the installer of every hash-pinned tool
# itself unverified. Bump it with UV_VERSION, from the new release's asset.
UV_SHA256 := 23bf5552d220e0842b65c862097b2ebaeba0064b74eda5e565e77fd25969d8c8

# The SHA-256 digests of the Zig release archives named by the
# .minimum_zig_version pin in build.zig.zon, as listed in Zig's official
# download/index.json and verified by downloading and hashing the assets
# (zig-x86_64-linux-<ver>.tar.xz and zig-x86_64-windows-<ver>.zip). Zig is
# the compiler that produces the shipped DLL, so its bytes are hashed
# (sha256sum -c) before extraction in both workflows, the same way uv's
# and shellcheck's are: a version pin alone does not say which bytes ran,
# and goto-bus-stop/setup-zig resolving and downloading the compiler
# tarball itself left the one tool that compiles the tree unverified.
# Bump with a .minimum_zig_version bump, from the new release's index.json
# entries for the x86_64-linux and x86_64-windows assets.
ZIG_LINUX_SHA256 := 3581863e3cbcfd0fce0efc682ce7e9e93da96668a977791d356a26d2a7e9b17a
ZIG_WINDOWS_SHA256 := b03f477a1943673e02aca0f570e8030dffd536ce1f45cbc4d3326ec31159562e

# The SHA-256 of scripts/requirements-tools.txt, which pins ruff and yamllint
# with every artifact hash, transitives included. The pins gate holds it to
# the file, and both workflows hash the file against it before installing
# either tool, so a pin edited without its digests (or the reverse) fails
# before the install, not after a tool has run unverified. Bump it with
# RUFF_VERSION/YAMLLINT_VERSION, from the regenerated file.
TOOLS_REQUIREMENTS_SHA256 := 88c792c15952e0a87bc9c813c338a17fae2fe10c03b6afcb8fb1c5a4c2bd495e

# The SHA-256 of scripts/requirements.txt, which pins pefile with every
# artifact hash. The pins gate holds it to the file, and check-parity-tools
# hashes the file against it before the parity sweep runs, so a pin edited
# without its digests (or the reverse) fails before pefile is imported, not
# after a tampered file has been installed unchecked. Bump it with the
# pefile pin, from the regenerated file.
REQUIREMENTS_SHA256 := aec39642f13bfd73341f326cfed82160020e6dbbeaf8f1a731a5998c182d9ab2

# The Zig pin lives in build.zig.zon and the ruff, yamllint, uv, shellcheck,
# objdump, zip, and git-floor pins here; ci.yml and release.yml read them from here
# rather than repeating them, and check-pins fails a workflow that types one
# of its own.
check-pins: check-interpreter
	$(PYTHON) scripts/check_toolchain_pins.py

# The threat model names a file:line and an anchor for every control it claims
# exists. Edits move those lines, so a stale reference is a mitigation claim
# nobody re-verified, which reads the same as a real one. Assert the anchors
# still sit where the model says they do.
check-threat-model: check-interpreter
	$(PYTHON) scripts/check_threat_model_refs.py

# Regenerate the threat-model anchors (the write side of check-threat-model):
# re-aims each stale `path:line anchor` at the line its anchor moved to and
# prints every rewrite; a reference the majority shift does not account for
# is left alone and reported, so read that list before committing.
update-threat-model: check-interpreter
	$(PYTHON) scripts/check_threat_model_refs.py --update

# The configuration the library reads is constants in the sources, and every
# value of it is a number or a default written down in the README and the
# threat model. Widening a limit in a Zig source leaves both documents quoting
# the old one, which sends an operator down a path the library has stopped
# taking, and no other gate compares the two. See scripts/check_config_docs.py.
check-config: check-interpreter
	$(PYTHON) scripts/check_config_docs.py

# The release archive stages what package_release.sh lists, and nothing checks
# that what it stages can be verified by whoever unpacks it. Assert the archive
# carries every file deps/SHA256SUMS records and every file the shipped docs
# link, read out of the packager's own entry list. See
# scripts/check_release_archive.py.
check-release-archive: check-interpreter
	$(PYTHON) scripts/check_release_archive.py

# The shell inside a workflow's `run:` blocks is the same language
# scripts/*.sh is written in and does the same job: it pins the toolchain,
# cross-checks build.zig.zon against the tag, and reads the shipped PE. yamllint
# reads those blocks as YAML, so a quoting mistake there parses cleanly and
# fails on the runner instead, where the fix is a re-run of a release rather
# than a commit. Extract every run block and shellcheck it as bash; the tree
# passes today, so this is coverage, not a cleanup. See
# scripts/check_workflow_shell.py.
check-workflow-shell: check-interpreter
	$(PYTHON) scripts/check_workflow_shell.py

# The unfiltered runs name their conditional skips through
# scripts/print_test_skips.sh, and that list is hand-kept: a new
# SkipZigTest site nobody lists goes back to showing only as a count in
# the summary, which names none of them. Assert every site under src/ is
# named there, and every note still names a declared test. See
# scripts/check_test_skips.py.
check-test-skips: check-interpreter
	$(PYTHON) scripts/check_test_skips.py

check-python:
	@command -v ruff >/dev/null 2>&1 || { echo "error: ruff $(RUFF_VERSION) not found on PATH; run 'make setup-tools' (needs uv $(UV_VERSION)) or put .venv-tools/bin (.venv-tools/Scripts on Windows) on PATH" >&2; exit 1; }
	@v=`ruff --version | cut -d' ' -f2`; [ "$$v" = "$(RUFF_VERSION)" ] || { echo "error: ruff $(RUFF_VERSION) required, found $$v; run 'make setup-tools' (needs uv $(UV_VERSION)) or put .venv-tools/bin (.venv-tools/Scripts on Windows) on PATH" >&2; exit 1; }
	ruff check .
	ruff format --check .

# .yamllint carries the rule set, so the gate reads the same file CI does.
# --strict promotes warning-level rules to failures: the tree passes clean
# today, and a warning nobody reads is a finding that merges unseen.
check-yaml:
	@command -v yamllint >/dev/null 2>&1 || { echo "error: yamllint $(YAMLLINT_VERSION) not found on PATH; 'make lint' checks .github with it, run 'make setup-tools' (needs uv $(UV_VERSION))" >&2; exit 1; }
	@v=`yamllint --version | cut -d' ' -f2`; [ "$$v" = "$(YAMLLINT_VERSION)" ] || { echo "error: yamllint $(YAMLLINT_VERSION) required, found $$v; run 'make setup-tools' (needs uv $(UV_VERSION)) or put .venv-tools/bin (.venv-tools/Scripts on Windows) on PATH" >&2; exit 1; }
	yamllint --strict .github

# One-command preflight for a fresh clone: name every missing or unpinned
# contributor tool in a single run, instead of failing at the first one
# `make lint` reaches and sending the contributor through eight round trips.
# Reports only; installs nothing. `make setup-tools` after this fixes the
# two Python linters; zig, uv, shellcheck, Python, and git stay host-installed
# (CONTRIBUTING.md Setup names each install; git is held to
# GIT_MIN_VERSION, a floor rather than an exact pin, because the
# release-version gate only reads history through it and fails closed on
# unreadable history). Exit 1 if anything it names is missing, below its
# floor, or at the wrong exact version.
check-setup:
	@fail=0; \
	if ! command -v zig >/dev/null 2>&1; then echo "missing: zig $(ZIG_VERSION) not found on PATH (see .minimum_zig_version in build.zig.zon; CONTRIBUTING.md Setup)" >&2; fail=1; \
	elif [ "`zig version`" != "$(ZIG_VERSION)" ]; then echo "wrong version: zig `zig version` found, zig $(ZIG_VERSION) required (see .minimum_zig_version in build.zig.zon)" >&2; fail=1; fi; \
	if ! command -v uv >/dev/null 2>&1; then echo "missing: uv $(UV_VERSION) not found on PATH (needed by 'make setup-tools'; see CONTRIBUTING.md Setup)" >&2; fail=1; \
	elif [ "`uv --version | cut -d' ' -f2`" != "$(UV_VERSION)" ]; then echo "wrong version: uv `uv --version | cut -d' ' -f2` found, uv $(UV_VERSION) required (see UV_VERSION)" >&2; fail=1; fi; \
	if [ -z "$(PYTHON)" ]; then echo "missing: neither python3 nor python found on PATH (the scripts/*.py gates need Python $(PYTHON_VERSION); see .python-version)" >&2; fail=1; \
	elif [ "`$(PYTHON) --version 2>&1 | sed 's/^Python //' | cut -d. -f1-2`" != "$(PYTHON_VERSION)" ]; then echo "wrong version: python `$(PYTHON) --version 2>&1 | sed 's/^Python //' | cut -d. -f1-2` found, Python $(PYTHON_VERSION) required (see PYTHON_VERSION and .python-version)" >&2; fail=1; fi; \
	for tool in ruff yamllint; do \
	  if [ "$$tool" = ruff ]; then want="$(RUFF_VERSION)"; else want="$(YAMLLINT_VERSION)"; fi; \
	  if ! command -v $$tool >/dev/null 2>&1; then echo "missing: $$tool $$want not found on PATH; run 'make setup-tools' (needs uv $(UV_VERSION))" >&2; fail=1; \
	  elif [ "`$$tool --version | cut -d' ' -f2`" != "$$want" ]; then echo "wrong version: $$tool `$$tool --version | cut -d' ' -f2` found, $$tool $$want required; run 'make setup-tools'" >&2; fail=1; fi; \
	done; \
	if ! command -v shellcheck >/dev/null 2>&1; then echo "missing: shellcheck $(SHELLCHECK_VERSION) not found on PATH; install the pinned binary (versioned download in .github/workflows/ci.yml)" >&2; fail=1; \
	elif [ "`shellcheck --version | sed -n 's/^version: //p'`" != "$(SHELLCHECK_VERSION)" ]; then echo "wrong version: shellcheck `shellcheck --version | sed -n 's/^version: //p'` found, shellcheck $(SHELLCHECK_VERSION) required; install the pinned binary (versioned download in .github/workflows/ci.yml)" >&2; fail=1; fi; \
	if ! command -v git >/dev/null 2>&1; then echo "missing: git not found on PATH; 'make lint' reads this clone's history through it (scripts/check_release_version.py fails closed without it)" >&2; fail=1; \
	else have=`git --version | sed -n 's/^git version //p' | cut -d' ' -f1`; if ! awk -v have="$$have" -v want="$(GIT_MIN_VERSION)" 'BEGIN{split(have,h,"."); split(want,w,"."); for(i=1;i<=3;i++){hi=h[i]+0; wi=w[i]+0; if(hi<wi) exit 1; if(hi>wi) exit 0} exit 0}'; then echo "too old: git $$have found, $(GIT_MIN_VERSION) or newer required (see GIT_MIN_VERSION; CONTRIBUTING.md Setup)" >&2; fail=1; fi; fi; \
	if [ $$fail -eq 0 ]; then echo "setup ok: zig $(ZIG_VERSION), uv $(UV_VERSION), python $(PYTHON_VERSION), ruff $(RUFF_VERSION), yamllint $(YAMLLINT_VERSION), shellcheck $(SHELLCHECK_VERSION), git $(GIT_MIN_VERSION)+"; else echo "run 'make setup-tools' for the Python linters, then re-run 'make check-setup'; zig/uv/shellcheck/Python/git installs are in CONTRIBUTING.md Setup" >&2; exit 1; fi

check-host-tools:
	@command -v shellcheck >/dev/null 2>&1 || { echo "error: shellcheck $(SHELLCHECK_VERSION) not found on PATH; 'make lint' shellchecks scripts/*.sh and the workflow run blocks" >&2; exit 1; }
	@v=`shellcheck --version | sed -n 's/^version: //p'`; [ "$$v" = "$(SHELLCHECK_VERSION)" ] || { echo "error: shellcheck $(SHELLCHECK_VERSION) required, found $$v; install the pinned shellcheck binary (versioned download in .github/workflows/ci.yml)" >&2; exit 1; }
	@command -v ruff >/dev/null 2>&1 || { echo "error: ruff $(RUFF_VERSION) not found on PATH; 'make lint' lints scripts/*.py with it, run 'make setup-tools' (needs uv $(UV_VERSION))" >&2; exit 1; }
	@v=`ruff --version | cut -d' ' -f2`; [ "$$v" = "$(RUFF_VERSION)" ] || { echo "error: ruff $(RUFF_VERSION) required, found $$v; run 'make setup-tools' (needs uv $(UV_VERSION)) or put .venv-tools/bin (.venv-tools/Scripts on Windows) on PATH" >&2; exit 1; }
	@command -v yamllint >/dev/null 2>&1 || { echo "error: yamllint $(YAMLLINT_VERSION) not found on PATH; 'make lint' checks .github with it, run 'make setup-tools' (needs uv $(UV_VERSION))" >&2; exit 1; }
	@v=`yamllint --version | cut -d' ' -f2`; [ "$$v" = "$(YAMLLINT_VERSION)" ] || { echo "error: yamllint $(YAMLLINT_VERSION) required, found $$v; run 'make setup-tools' (needs uv $(UV_VERSION)) or put .venv-tools/bin (.venv-tools/Scripts on Windows) on PATH" >&2; exit 1; }
	@[ -n "$(PYTHON)" ] || { echo "error: neither python3 nor python found on PATH; the scripts/*.py gates need one" >&2; exit 1; }
	@command -v git >/dev/null 2>&1 || { echo "error: git not found on PATH; 'make lint' reads this clone's history through it (scripts/check_release_version.py fails closed without it)" >&2; exit 1; }
	@v=`git --version | sed -n 's/^git version //p' | cut -d' ' -f1`; awk -v have="$$v" -v want="$(GIT_MIN_VERSION)" 'BEGIN{split(have,h,"."); split(want,w,"."); for(i=1;i<=3;i++){hi=h[i]+0; wi=w[i]+0; if(hi<wi) exit 1; if(hi>wi) exit 0} exit 0}' || { echo "error: git $(GIT_MIN_VERSION) or newer required, found $$v; 'make lint' reads this clone's history through it (see GIT_MIN_VERSION)" >&2; exit 1; }

# The parity sweep alone needs a third-party package. `make lint` deliberately
# does not depend on it, so CI and a contributor without the reference DLLs
# never have to install anything; `make parity` checks for it here instead of
# failing later on an import.
check-parity-tools:
	@[ -n "$(PYTHON)" ] || { echo "error: neither python3 nor python found on PATH; the scripts/*.py gates need one" >&2; exit 1; }
	@if command -v sha256sum >/dev/null 2>&1; then printf '%s  %s\n' "$(REQUIREMENTS_SHA256)" scripts/requirements.txt | sha256sum -c - >/dev/null; elif command -v shasum >/dev/null 2>&1; then printf '%s  %s\n' "$(REQUIREMENTS_SHA256)" scripts/requirements.txt | shasum -a 256 -c - >/dev/null; else echo "error: neither sha256sum nor shasum found on PATH (needed to verify scripts/requirements.txt)" >&2; exit 1; fi || { echo "error: scripts/requirements.txt digest does not match REQUIREMENTS_SHA256; bump it with the pefile pin" >&2; exit 1; }
	@$(PYTHON) scripts/check_exports.py --check-deps >/dev/null 2>&1 || { echo "error: pefile not found; 'uv venv --no-config --python $(PYTHON_VERSION) --no-python-downloads --clear', then activate '.venv' (.venv/Scripts/activate.bat on Windows, '.venv/bin/activate' elsewhere), 'uv pip install --no-config --require-hashes --default-index https://pypi.org/simple -r scripts/requirements.txt'" >&2; exit 1; }

# check-toolchain comes first because `zig fmt` is part of this gate: a stray
# zig on PATH would format-check the tree with a formatter no other step
# compares against, and a green run would mean nothing.
lint: check-toolchain check-host-tools check-interpreter
	zig fmt --check .
	shellcheck --enable=$(SHELLCHECK_ENABLE) scripts/*.sh
	$(PYTHON) scripts/check_header.py
	$(PYTHON) scripts/check_examples.py
	$(PYTHON) scripts/check_versions.py
	$(PYTHON) scripts/check_release_version.py
	$(PYTHON) scripts/check_vendored.py
	$(PYTHON) scripts/gen_sbom.py --check
	$(PYTHON) scripts/check_threat_model_refs.py
	$(PYTHON) scripts/check_config_docs.py
	$(PYTHON) scripts/check_release_archive.py
	$(PYTHON) scripts/check_workflow_shell.py
	$(PYTHON) scripts/check_test_skips.py
	@$(MAKE) --no-print-directory check-python
	@$(MAKE) --no-print-directory check-yaml
	@$(MAKE) --no-print-directory check-pins

format: check-toolchain
	@command -v ruff >/dev/null 2>&1 || { echo "error: ruff $(RUFF_VERSION) not found on PATH; run 'make setup-tools' (needs uv $(UV_VERSION)) or put .venv-tools/bin (.venv-tools/Scripts on Windows) on PATH" >&2; exit 1; }
	@v=`ruff --version | cut -d' ' -f2`; [ "$$v" = "$(RUFF_VERSION)" ] || { echo "error: ruff $(RUFF_VERSION) required, found $$v; run 'make setup-tools' (needs uv $(UV_VERSION)) or put .venv-tools/bin (.venv-tools/Scripts on Windows) on PATH" >&2; exit 1; }
	zig fmt .
	ruff format .

# One-command tools bootstrap: hash-pinned ruff+yamllint into .venv-tools,
# the project-local venv the error messages above name. The venv is created
# at the pinned Python minor, so `make lint`'s interpreter check and the
# linters agree. Needs uv on PATH at UV_VERSION; zig/shellcheck stay
# host-installed (check-toolchain/check-host-tools name them). Re-running
# is idempotent: the venv is recreated and uv pip re-installs the same pins.
setup-tools:
	@command -v uv >/dev/null 2>&1 || { echo "error: uv $(UV_VERSION) not found on PATH; see CONTRIBUTING.md Setup" >&2; exit 1; }
	@v=`uv --version | cut -d' ' -f2`; [ "$$v" = "$(UV_VERSION)" ] || { echo "error: uv $(UV_VERSION) required, found $$v; the .venv-tools tree is pinned to it (see UV_VERSION); see CONTRIBUTING.md Setup" >&2; exit 1; }
	@if command -v sha256sum >/dev/null 2>&1; then printf '%s  %s\n' "$(TOOLS_REQUIREMENTS_SHA256)" scripts/requirements-tools.txt | sha256sum -c - >/dev/null; elif command -v shasum >/dev/null 2>&1; then printf '%s  %s\n' "$(TOOLS_REQUIREMENTS_SHA256)" scripts/requirements-tools.txt | shasum -a 256 -c - >/dev/null; else echo "error: neither sha256sum nor shasum found on PATH (needed to verify scripts/requirements-tools.txt)" >&2; exit 1; fi || { echo "error: scripts/requirements-tools.txt digest does not match TOOLS_REQUIREMENTS_SHA256; bump it with the tool pins" >&2; exit 1; }
	uv venv --no-config .venv-tools --python $(PYTHON_VERSION) --no-python-downloads --clear
	VIRTUAL_ENV=.venv-tools uv pip install --no-config --require-hashes --default-index https://pypi.org/simple -r scripts/requirements-tools.txt
	@echo "tools ready in .venv-tools (ruff, yamllint; .venv-tools/bin, or .venv-tools/Scripts on Windows); make lint finds them automatically"

clean:
	rm -rf zig-out .zig-cache .venv .venv-tools
	rm -f openmiles-*-win32.zip openmiles-*-win32.zip.sha256

# Per-version export-parity sweep; needs the reference DLLs under references/.
parity: check-parity-tools
	./scripts/check_all_versions.sh

# A name that is not a target gets make's own "No rule to make target", which
# names the mistake and nothing else, on a makefile that carries twenty of
# them. Printing the list turns the dead end into the same answer `make help`
# gives. 2 is make's own code for the same condition.
.DEFAULT:
	@printf 'error: no target %s\n' "'$@'" >&2
	@echo "run 'make help' for the list." >&2
	@$(MAKE) --no-print-directory help >&2
	@exit 2

help:
	@echo "Usage: make <target> [VAR=value ...]"
	@echo ""
	@echo "Targets:"
	@echo "  build      build and install the library only (zig build); harnesses compile via 'zig build harnesses'"
	@echo "  test       run the test suite (zig build test); FILTER=<substr> runs a subset"
	@echo "  sanitize   run the test suite with the C undefined-behaviour sanitizer (-Dsanitize)"
	@echo "  test-shipped  run the test suite in the shipped mode (-Doptimize=ReleaseFast)"
	@echo "  harnesses  run the native plugin harness in tests/, the one that reaches the dlopen path"
	@echo "  check      run every CI check in order: lint, build, test, test-shipped, check-tests-collected, sanitize, harnesses, cross, zig build harnesses"
	@echo "  lint       pinned zig fmt, ruff, shellcheck, yamllint, header/vendored/archive parity, workflow shell, pin agreement"
	@echo "  format     apply zig fmt and ruff format"
	@echo "  cross      cross-compile the shipped x86-windows DLL"
	@echo "  check-repro  rebuild the shipped DLL from a pristine copy under a different path/TZ/locale and cmp byte for byte"
	@echo "  parity     diff every -Dmss-version export table against its reference DLL (needs scripts/requirements.txt)"
	@echo "  setup-tools  create .venv-tools with the pinned ruff/yamllint (needs uv)"
	@echo "  check-setup  name every missing or unpinned contributor tool in one run (reports only)"
	@echo "  clean      remove zig-out, .zig-cache, .venv, .venv-tools and local release archives"
	@echo "  help       show this message"
	@echo ""
	@echo "Individual checks:"
	@echo "  check-setup         name every missing or unpinned tool (zig, uv, Python, ruff, yamllint, shellcheck, git) in one run"
	@echo "  check-toolchain     assert zig on PATH is the pinned build.zig.zon version"
	@echo "  check-host-tools    assert pinned shellcheck, ruff, yamllint, a Python 3 interpreter, and git at GIT_MIN_VERSION or newer are installed"
	@echo "  check-header        assert src/mss.h matches the export table and struct layouts per -Dmss-version"
	@echo "  check-examples      compile every C snippet in README.md and docs/ against src/mss.h"
	@echo "  check-versions      assert every -Dmss-version is parity-swept or declared unswept"
	@echo "  check-release-version  assert .version, the changelog section and footer links, and SBOM.cdx.json agree"
	@echo "  check-vendored      assert deps/ matches the digests in deps/SHA256SUMS, that each vendored entry names its upstream commit and states the version its own header carries, and that README.md's dependency table agrees with deps/README.md"
	@echo "  check-sbom          assert SBOM.cdx.json matches the vendored deps and the declared pip pins"
	@echo "  update-sbom         regenerate SBOM.cdx.json (the write side of check-sbom)"
	@echo "  check-threat-model  assert every file:line anchor in docs/THREAT_MODEL.md resolves"
	@echo "  update-threat-model re-anchor stale threat-model references (the write side of check-threat-model)"
	@echo "  check-config        assert the documented configuration values are the ones the code reads"
	@echo "  check-release-archive  assert the release archive carries every file deps/SHA256SUMS records and every file the shipped docs link"
	@echo "  check-workflow-shell  shellcheck every \`run:\` block in .github as bash"
	@echo "  check-python        assert ruff on PATH is the pinned version, then lint and format-check"
	@echo "  check-yaml          assert yamllint on PATH is the pinned version, then lint .github"
	@echo "  check-tests-collected  assert every test a source declares ran in a test binary"
	@echo "  check-test-skips    assert every conditional skip site is named in scripts/print_test_skips.sh"
	@echo "  check-install-set   assert the plain native install carries exactly libmss32.so + include/mss.h"
	@echo "  check-interpreter   assert the resolved Python is the pinned PYTHON_VERSION minor"
	@echo "  check-parity-tools  assert pefile is importable (only make parity needs it)"
	@echo "  check-pins          assert the zig, uv, ruff, yamllint, shellcheck, and git-floor pins agree across the tree, no workflow repeats one, the C warning set matches c_flags, and the interpreter meets ruff.toml's floor"
	@echo ""
	@echo "These targets take no arguments, so 'make check-header --help' is make's own"
	@echo "help and the check does not run. The Python gates behind them print their own"
	@echo "usage on --help, as 'python3 scripts/check_header.py --help' ('python' where that"
	@echo "is the name on PATH; make resolves the same way, via \$$PYTHON)."
