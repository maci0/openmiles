.PHONY: all build compile-all test test1 check clean setup setup-tools setup-parity check-setup lint format check-header check-examples check-versions check-release-version check-pins check-python check-yaml check-threat-model update-threat-model check-config check-release-archive check-workflow-shell check-build-modes check-tests-collected check-test-skips check-install-set test-shipped test-baseline test-v4 list-tests check-toolchain check-host-tools check-interpreter check-parity-tools check-vendored check-sbom update-sbom cross cross-targets parity sanitize harnesses check-repro help

# The one toolchain this project builds with, read from build.zig.zon's
# .minimum_zig_version so it is declared once (CI and the release workflow read
# the same field). That field is a floor, so check-toolchain enforces the exact
# version: a stray zig on PATH would otherwise silently build.
ZIG_VERSION := $(shell sed -n 's/^[[:space:]]*\.minimum_zig_version[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' build.zig.zon)

# The gate interpreter: `python3` on Linux and macOS, `python` on Windows, and
# not every shell that runs make honours a shebang. Gates run as
# `$(PYTHON) scripts/...` so one resolution covers every call site.
PYTHON := $(shell command -v python3 2>/dev/null || command -v python 2>/dev/null)

# Deterministic gate runs: PYTHONHASHSEED=0 stabilises hash iteration order
# (scripts/gen_sbom.py imports check_vendored; set/dict order would leak into
# messages and generated output), DONTWRITEBYTECODE keeps __pycache__ out of
# the tree. LC_ALL=C/TZ=UTC pin sort order and formatted dates in gate/build
# output across locales and timezones (reproducible-builds.org practice); a
# command-line assignment still wins.
export PYTHONHASHSEED = 0
export PYTHONDONTWRITEBYTECODE = 1
# PYTHONUTF8=1: LC_ALL=C alone leaves Python's stdout/stderr in ASCII on
# POSIX, so a gate printing a non-ASCII path or test name crashes with
# UnicodeEncodeError instead of its finding. UTF-8 mode pins the encoding
# the gates already read and write explicitly.
export PYTHONUTF8 = 1
export LC_ALL := C
export TZ := UTC
# Sanitizer verdicts must not depend on the caller's environment: the
# `sanitize` target exports halt_on_error for both runtimes so a finding
# always fails the run (Zig's own ubsan_rt already panics unconditionally;
# the pin covers the clang/ASan surface a bump could switch to recover
# mode). Exported for every recipe, like LC_ALL/TZ, so direct `zig build
# test -Dsanitize` under make inherits the same verdict. build.zig pins
# the same values into its own subprocess environment on that path.
export UBSAN_OPTIONS = halt_on_error=1:print_stacktrace=1
export ASAN_OPTIONS = halt_on_error=1:detect_leaks=1

# The pinned linters live in .venv-tools (`make setup-tools`; .venv-tools/
# Scripts on Windows). When it exists its bin is prepended to PATH for recipe
# shells, so no activation or global install is needed and no stray global
# ruff/yamllint (or CI's ~/.local/bin symlinks) shadows the pinned pair
# (`check-setup` would refuse the wrong version it finds first, and
# setup-tools would fix nothing).
ifneq ($(wildcard .venv-tools/bin/ruff),)
export PATH := $(CURDIR)/.venv-tools/bin:$(PATH)
endif
ifneq ($(wildcard .venv-tools/Scripts/ruff.exe),)
export PATH := $(CURDIR)/.venv-tools/Scripts:$(PATH)
endif

# The harness is native_rib_test.exe on a Windows host. MSYS2, Cygwin and Git
# Bash each report a different `uname -s` family (MINGW*, MSYS*, CYGWIN*), so
# all are matched; matching only MINGW* ran a nonexistent ./native_rib_test
# under Cygwin and the MSYS2 msys shell.
HOST_OS := $(shell uname -s 2>/dev/null)
EXE_SUFFIX := $(if $(filter MINGW% MSYS% CYGWIN% Windows%,$(HOST_OS)),.exe,)

# Exported so recipes read FILTER from the environment instead of splicing
# the caller's argument into recipe text.
export FILTER

# FILTER set-but-empty is a misconfiguration, not "no filter": `make test
# FILTER=` must not silently run the whole suite behind a narrowed-looking
# spelling, as a raw `-Dtest-filter=` is refused in build.zig. Only an unset
# FILTER selects the unfiltered run. Refused at parse time so every test
# recipe agrees without repeating the check.
ifeq ($(origin FILTER),command line)
ifeq ($(FILTER),)
FILTER_EMPTY := 1
endif
endif
ifeq ($(origin FILTER),environment)
ifeq ($(FILTER),)
FILTER_EMPTY := 1
endif
endif
# `export FILTER` puts the variable in every sub-make's environment, even
# when the user never set it, so an environment-origin empty value counts as
# set only at the top level: `make check` spawning `make test` must not trip
# on its own export, while a user's `FILTER= make test` (top level) refuses.
ifeq ($(MAKELEVEL),0)
ifdef FILTER_EMPTY
$(error FILTER is set but empty; run without FILTER= to run the whole suite, or set FILTER=<substring> to run a subset)
endif
endif

# Ambient zig cache overrides would silently reuse objects built under
# another zig or from another path, defeating check-toolchain and the
# reproducibility gates; keep them out of every recipe shell. The stdlib
# and libc overrides are kept out for the same reason: `zig version`
# still reports the pinned version under a hostile ZIG_LIB_DIR, so the
# pin check cannot see a substituted stdlib, and ZIG_LIBC chooses the
# libc include/lib paths the compiled C sees.
unexport ZIG_GLOBAL_CACHE_DIR ZIG_LOCAL_CACHE_DIR ZIG_LOCAL_PKG_DIR ZIG_LIB_DIR ZIG_LIBC

# Ambient C-steering variables reach `zig cc`/translate-C (CPATH/
# C_INCLUDE_PATH add include dirs, LIBRARY_PATH lib dirs, CFLAGS-family
# flags; verified: CPATH injects a directory ahead of the target headers,
# so an ambient stdio.h hijacks the compile) and so can change what a
# build compiles against, while `zig version` still reports the pin.
# make's own CFLAGS/CPPFLAGS/LDFLAGS defaults are empty, so `unexport`
# drops only the environment's: a caller who wants local flags sets them
# on the command line instead. build.zig refuses the same list, so raw
# `zig build` agrees with make, and gate_common drops the same set for
# gate subprocesses; unexport them so a make-driven build compiles
# identically on every host. ZIPOPT/ZIP ride this line too: Info-ZIP
# reads them on every run (ZIPOPT=-0 changes compression, ZIP names the
# archive), so a make-driven packaging must not inherit them either.
unexport CFLAGS CPPFLAGS LDFLAGS CC CXX CPATH C_INCLUDE_PATH CPLUS_INCLUDE_PATH OBJC_INCLUDE_PATH LIBRARY_PATH NIX_CFLAGS_COMPILE NIX_CFLAGS_LINK NIX_LDFLAGS SOURCE_DATE_EPOCH_LOCAL PKG_CONFIG PKG_CONFIG_PATH PKG_CONFIG_LIBDIR PKG_CONFIG_SYSTEM_LIBRARY_PATH PKG_CONFIG_SYSTEM_INCLUDE_PATH PKG_CONFIG_ALLOW_SYSTEM_CFLAGS PKG_CONFIG_ALLOW_SYSTEM_LIBS PYTHONPATH PYTHONHOME PYTHONSTARTUP PYTHONEXECUTABLE BUILD_PATH_PREFIX_MAP ZERO_AR_DATE TAR_OPTIONS GZIP XZ_DEFAULTS XZ_OPT SHELLCHECK_OPTS ZIPOPT ZIP

# Ambient tar steering reaches every `tar` the build runs (check-repro's
# `git archive | tar -xf` mirror): GNU tar parses TAR_OPTIONS before the
# command line (verified: an invalid value fails the extraction, a valid
# one such as --absolute-names steers it), and its gzip/xz children read
# GZIP/XZ_DEFAULTS/XZ_OPT the same way (`tar -xzf`/`-xJf` in CI extraction
# run those children). They sit on the C-steering unexport line above so
# the five-copy drift check holds this set to the same list; unexport so
# extraction runs the reviewed flags only, and the workflows unset the
# same set before their tar extractions.

# Ambient git location overrides would redirect every gate's `git` (the
# SOURCE_DATE_EPOCH default below, status and history in the release
# checks) at another repository or a nonexistent one, naming a false repo
# instead of refusing to run; make always runs in this tree, so keep them
# out of recipe shells (`unexport` removes them from recipe environments;
# the parse-time `$(shell)` below strips them itself, as `unexport` does
# not reach `$(shell)` children, and an exported empty value is fatal to
# git rather than ignored). The GIT_CONFIG_*/GIT_TRACE* families are
# dropped the same way: GIT_CONFIG_COUNT/KEY_*/VALUE_* and
# GIT_CONFIG_GLOBAL/SYSTEM inject arbitrary config (`core.fsmonitor`
# runs on `git status`), and the trace family writes to an attacker path
# on any verb. `env -u` cannot glob, so the parse-time probe names them.
unexport GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_COMMON_DIR GIT_NAMESPACE GIT_CEILING_DIRECTORIES GIT_DISCOVERY_ACROSS_FILESYSTEM GIT_CONFIG GIT_CONFIG_COUNT GIT_CONFIG_PARAMETERS GIT_CONFIG_GLOBAL GIT_CONFIG_SYSTEM GIT_CONFIG_LOCAL GIT_CONFIG_NOSYSTEM GIT_TRACE GIT_TRACE2 GIT_TRACE2_EVENT GIT_TRACE2_PERF GIT_TRACE_PERFORMANCE GIT_TRACE_SETUP GIT_TRACE_PACK_ACCESS

# Ambient uv/pip cache, tool and install-target steering (UV_CACHE_DIR,
# UV_TOOL_DIR, PIP_CACHE_DIR, PIP_TARGET, PIP_USER) points resolution at an
# ambient directory the way CPATH points a compile at an ambient header, so
# a make-driven install must not inherit it either; gate_common drops the
# same set for gate subprocesses, held by gate_index_env_problems. The
# workflows export UV_CACHE_DIR deliberately for their run-scoped wheel
# cache and clear or override it before any install they prescribe.
unexport UV_CACHE_DIR UV_TOOL_DIR PIP_CACHE_DIR PIP_TARGET PIP_USER

# SOURCE_DATE_EPOCH defaults to the HEAD commit time, so archives and any
# toolchain honoring it (__DATE__/__TIME__ in clang) stamp identically here and
# in CI (ci.yml pins the same value). Outside a git checkout it stays unset
# rather than fabricated; package_release.sh then refuses to package. The
# probe goes to a side variable first: assigning an empty shell result to
# SOURCE_DATE_EPOCH itself makes its origin defined, and the validation
# below would then refuse the very tree the comment promises to build with
# a misleading set-but-empty error.
ifeq ($(origin SOURCE_DATE_EPOCH),undefined)
_HEAD_EPOCH := $(shell env -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE -u GIT_OBJECT_DIRECTORY -u GIT_ALTERNATE_OBJECT_DIRECTORIES -u GIT_COMMON_DIR -u GIT_NAMESPACE -u GIT_CEILING_DIRECTORIES -u GIT_DISCOVERY_ACROSS_FILESYSTEM -u GIT_CONFIG -u GIT_CONFIG_COUNT -u GIT_CONFIG_PARAMETERS -u GIT_CONFIG_GLOBAL -u GIT_CONFIG_SYSTEM -u GIT_CONFIG_LOCAL -u GIT_CONFIG_NOSYSTEM -u GIT_TRACE -u GIT_TRACE2 -u GIT_TRACE2_EVENT -u GIT_TRACE2_PERF -u GIT_TRACE_PERFORMANCE -u GIT_TRACE_SETUP -u GIT_TRACE_PACK_ACCESS git log -1 --format=%ct 2>/dev/null)
ifneq ($(_HEAD_EPOCH),)
SOURCE_DATE_EPOCH := $(_HEAD_EPOCH)
endif
endif
# A set-but-empty or non-integer SOURCE_DATE_EPOCH (environment or command
# line) is a misconfiguration, not "use the commit time": `SOURCE_DATE_EPOCH=
# make build` must not silently fall back to a different stamp than the one
# the caller named, as FILTER= is refused above. A sub-make inheriting the
# top level's export (MAKELEVEL>0, environment origin) must not refuse the
# value this Makefile itself exported, so the check binds only at the top
# level. Validated at parse time so every recipe agrees.
ifeq ($(MAKELEVEL),0)
ifeq ($(SOURCE_DATE_EPOCH),)
# Empty and unset are both "no value": $(error) fires only for a set origin,
# so an exported-but-empty value at the top level is refused here.
ifneq ($(origin SOURCE_DATE_EPOCH),undefined)
$(error SOURCE_DATE_EPOCH is set but empty; run without SOURCE_DATE_EPOCH= to use the HEAD commit time, or set it to a non-negative integer epoch)
endif
else
# Strip each digit in turn; anything left is not a non-negative integer.
# (filter-out matches whole words, so it cannot test characters.)
_epoch_digits := $(SOURCE_DATE_EPOCH)
_epoch_digits := $(subst 0,,$(_epoch_digits))
_epoch_digits := $(subst 1,,$(_epoch_digits))
_epoch_digits := $(subst 2,,$(_epoch_digits))
_epoch_digits := $(subst 3,,$(_epoch_digits))
_epoch_digits := $(subst 4,,$(_epoch_digits))
_epoch_digits := $(subst 5,,$(_epoch_digits))
_epoch_digits := $(subst 6,,$(_epoch_digits))
_epoch_digits := $(subst 7,,$(_epoch_digits))
_epoch_digits := $(subst 8,,$(_epoch_digits))
_epoch_digits := $(subst 9,,$(_epoch_digits))
ifneq ($(_epoch_digits),)
$(error SOURCE_DATE_EPOCH is not a non-negative integer; set it to seconds since the Unix epoch, e.g. SOURCE_DATE_EPOCH=1750000000, or unset it to use the HEAD commit time)
endif
# Past the zip year field (2107-12-31) the packager refuses this value; refuse
# here too so a build never proceeds under a stamp packaging would reject.
# expr canonicalizes leading zeros and awk compares as a number, so a
# huge digit string cannot overflow a shell-arithmetic comparison into
# acceptance. No 1980 floor: builds stamp no zip entry.
_epoch_over := $(shell expr '$(SOURCE_DATE_EPOCH)' + 0 2>/dev/null | awk '{ if ($$1+0 > 4354819198) print "over" }')
ifeq ($(_epoch_over),over)
$(error SOURCE_DATE_EPOCH is outside 0..4354819198 (1970-01-01..2107-12-31); set it to a non-negative integer epoch within that range, or unset it to use the HEAD commit time)
endif
endif
endif
ifneq ($(SOURCE_DATE_EPOCH),)
export SOURCE_DATE_EPOCH
endif

all: build

# Fail before any compile work rather than let an unpinned zig produce
# artifacts nobody compared against the references.
check-toolchain:
	@[ -n "$(ZIG_VERSION)" ] || { echo "error: no .minimum_zig_version in build.zig.zon" >&2; exit 1; }
	@command -v zig >/dev/null 2>&1 || { echo "error: zig $(ZIG_VERSION) not found on PATH" >&2; exit 1; }
	@v=`zig version`; [ "$$v" = "$(ZIG_VERSION)" ] || { echo "error: zig $(ZIG_VERSION) required, found $$v" >&2; exit 1; }

build: check-toolchain
	zig build -Doptimize=ReleaseFast

# Compile every artifact in the unoptimized (Debug) mode the edit loop uses,
# from the build graph, installing nothing. A Debug-only error or compiler
# crash then fails here instead of in the next person's single-test run;
# `make check` runs it beside the shipped-mode gates.
compile-all: check-toolchain
	zig build compile-all --summary all

# Every declared test name, one per line, for picking a FILTER substring
# without grepping src/ by hand. Names print unescaped, as the runner
# prints them and FILTER matches them: `\\` in source is one backslash
# here, so a listed name used verbatim as FILTER runs that test. No 141
# allowance: a closed pipe (`| head`) fails the recipe instead of reading
# as a complete list, as it does on the other data-printing CLIs.
list-tests: check-interpreter
	@$(PYTHON) scripts/list_test_names.py

# One test by positional substring, e.g. `make test1 redbook`: the loop
# `make test FILTER=...` spells with a variable, as a single command a
# contributor copies from `make list-tests` output. Every word after the
# goal joins the filter (`make test1 caller PCM` matches the test named
# "... caller PCM ..."). MODE picks the suite
# (`make test1 redbook MODE=shipped|baseline|v4|sanitize`; Debug `test`
# by default). No filter refuses here rather than reaching the suite as
# an unfiltered run. A filter with shell metacharacters beyond spaces
# needs the FILTER= spelling.
TEST1_FILTER := $(strip $(wordlist 2,999,$(MAKECMDGOALS)))
# `make test1 <filter>`: the filter words are not targets. Stub each word
# with a rule of its own, and only when test1 is a goal: stubbing every
# other goal gave each an empty rule, so `.DEFAULT` never fired and
# `make <unknown>` read as "Nothing to be done" with exit 0 instead of
# the declared 2. The stubs stay in MAKECMDGOALS (not filtered out) so
# make runs them after test1; each stub recipe prints nothing, so the
# run ends on the test summary instead of "Nothing to be done" for the
# filter word. One rule per word, not one rule naming every word: a word
# containing `%` would turn a multi-target rule into a pattern rule and
# swallow the other words' targets. The filter reaches the recipe quoted
# from the environment, never as recipe text. A word naming a real target
# (help, clean, test, ...) is refused instead of stubbed: stubbing it
# overrode that target's recipe, so `make test1 clean` silently replaced
# clean with a no-op and `make test1 help` ran the filter first and help
# second; use FILTER= for a filter word that collides with a target name.
ifneq ($(filter test1,$(MAKECMDGOALS)),)
_T1_REAL := all build check check-build-modes check-config check-examples check-header check-host-tools check-install-set check-interpreter check-parity-tools check-pins check-python check-release-archive check-release-version check-repro check-sbom check-setup check-tests-collected check-test-skips check-threat-model check-toolchain check-vendored check-versions check-workflow-shell check-yaml clean compile-all cross cross-targets format harnesses help lint list-tests parity sanitize setup setup-parity setup-tools test test1 test-baseline test-shipped test-v4 update-sbom update-threat-model
ifneq ($(filter $(_T1_REAL),$(wordlist 2,999,$(MAKECMDGOALS))),)
$(error test1 filter word names a real target (only the first collision is named; use FILTER='<substring>' with make test for such a filter): $(firstword $(filter $(_T1_REAL),$(wordlist 2,999,$(MAKECMDGOALS)))))
endif
undefine _T1_REAL 2>/dev/null || true
define _t1_stub
.PHONY: $(1)
$(1):
	@:
endef
$(foreach _t1w,$(wordlist 2,999,$(MAKECMDGOALS)),$(eval $(call _t1_stub,$(_t1w))))
undefine _t1_stub
endif

test1: check-toolchain check-interpreter
	@if [ -z "$(TEST1_FILTER)" ]; then echo "error: usage: make test1 <filter substring> [MODE=shipped|baseline|v4|sanitize] (pick one from 'make list-tests'; use FILTER='<substring>' with make test for a filter containing shell metacharacters)" >&2; exit 1; fi
	@case " $(or $(MODE),test) " in \
	  *" test "*) $(MAKE) --no-print-directory test FILTER="$(TEST1_FILTER)" ;; \
	  *" shipped "*) $(MAKE) --no-print-directory test-shipped FILTER="$(TEST1_FILTER)" ;; \
	  *" baseline "*) $(MAKE) --no-print-directory test-baseline FILTER="$(TEST1_FILTER)" ;; \
	  *" v4 "*) $(MAKE) --no-print-directory test-v4 FILTER="$(TEST1_FILTER)" ;; \
	  *" sanitize "*) $(MAKE) --no-print-directory sanitize FILTER="$(TEST1_FILTER)" ;; \
	  *) echo "error: MODE=$(MODE) not understood; use shipped, baseline, v4, or sanitize (Debug test by default)" >&2; exit 1 ;; \
	esac

# make test FILTER=<substring> runs only tests whose name contains it
# (seconds instead of minutes).
#
# zig reports a zero-test run as success, so build.zig rejects a filter that
# matches no test name before any compile work; it lives there so
# `zig build test -Dtest-filter=...` is covered too. FILTER reaches zig as a
# quoted argument from the environment, so spaces and shell metacharacters
# pass through unsplit.
#
# Every run asks for --summary all: Zig 0.17.1 prints a "failed command: ...
# --listen=-" line after a test artifact writes to stderr and exits 0, so a
# green run otherwise ends on a line that reads as a failure; "N/N tests
# passed" settles it. The summary is per binary for the two test roots, and a
# cached run prints no count, so a filter matching nothing in one root would
# read green. The recipes therefore first match the filter against each
# root's declared test names (scripts/filter_roots.py): filtered runs invoke
# only the per-root step(s) that collect a match (test-main/test-engine, or
# test-baseline-main/test-baseline-engine), so a one-root filter never pays
# the other binary's compile; a filter matching nowhere prints no step and
# the build.zig no-match refusal below still fails it. Grepping the
# summary's wording fired on every cached run and would retire silently if
# a Zig upgrade renamed the line.
#
# The summary counts skips without naming them. scripts/print_test_skips.sh
# lists src/ SkipZigTest sites and reports active skips: the soundfont fixture,
# three Miles 6.0/6.1 measurements on default v9,
# the preference-defaults test, the Windows-only stream test, and on Windows
# the symlink tests; dynlib engine tests skip only off their own host OS/CPU.
# Filtered runs print matching skip notes
# and the summary, so a test that skips in its body cannot appear to have
# run when a cached summary omits counts. A filter matching no skip note
# prints the 0-named line, and filter_roots.py --notes prints the zero-run
# note for each binary it matches nothing in, so neither skip is silent.
test: check-toolchain check-interpreter
	@if [ -n "$$FILTER" ]; then \
	  notes=$$(sh scripts/print_test_skips.sh) || { printf '%s\n' "$$notes"; exit 1; }; \
	  roots=$$( $(PYTHON) scripts/filter_roots.py "$$FILTER" --targets --notes ) || exit 1; \
	  printf '%s\n' "$$roots" | grep '^note:' || true; \
	  matched=$$(printf '%s\n' "$$notes" | grep -F -- "$$FILTER" || true); \
	  if [ -n "$$matched" ]; then printf '%s\n' "$$matched"; else echo "note: filter '$$FILTER' matched no conditional-skip note (0 skipped tests named for this filter in this configuration)"; fi; \
	  steps=$$(printf '%s\n' "$$roots" | grep -v '^note:' || true); \
	  if [ -z "$$steps" ]; then zig build test -Dtest-filter="$$FILTER" --summary all; exit $$?; fi; \
	  for s in $$steps; do zig build "$$s" -Dtest-filter="$$FILTER" --summary all || exit 1; done; \
	else \
	  notes=$$(sh scripts/print_test_skips.sh) || { printf '%s\n' "$$notes"; exit 1; }; \
	  printf '%s\n' "$$notes"; \
	  zig build test --summary all; \
	fi

# The shipped mode. Debug (`test`) misses two things ReleaseFast does: safety
# checks off (an overflow or out-of-bounds read Debug traps on is silent UB)
# and every optimization (a branch on the optimize mode, an assertion the
# optimizer removes); without this, such a failure reaches a player first.
# ReleaseSafe keeps the checks and drops only the optimization, so it covers
# neither. Same test binaries at -Doptimize=ReleaseFast; FILTER works here.
test-shipped: check-toolchain check-interpreter
	@if [ -n "$$FILTER" ]; then \
	  notes=$$(sh scripts/print_test_skips.sh) || { printf '%s\n' "$$notes"; exit 1; }; \
	  roots=$$( $(PYTHON) scripts/filter_roots.py "$$FILTER" --targets --notes ) || exit 1; \
	  printf '%s\n' "$$roots" | grep '^note:' || true; \
	  matched=$$(printf '%s\n' "$$notes" | grep -F -- "$$FILTER" || true); \
	  if [ -n "$$matched" ]; then printf '%s\n' "$$matched"; else echo "note: filter '$$FILTER' matched no conditional-skip note (0 skipped tests named for this filter in this configuration)"; fi; \
	  steps=$$(printf '%s\n' "$$roots" | grep -v '^note:' || true); \
	  if [ -z "$$steps" ]; then zig build test -Doptimize=ReleaseFast -Dtest-filter="$$FILTER" --summary all; exit $$?; fi; \
	  for s in $$steps; do zig build "$$s" -Doptimize=ReleaseFast -Dtest-filter="$$FILTER" --summary all || exit 1; done; \
	else \
	  notes=$$(sh scripts/print_test_skips.sh) || { printf '%s\n' "$$notes"; exit 1; }; \
	  printf '%s\n' "$$notes"; \
	  zig build test -Doptimize=ReleaseFast --summary all; \
	fi

# The shipped instruction-set level. The DLL ships at Zig's baseline for
# x86-windows (no -Dcpu in any release recipe: SSE2, no AVX/FMA), while the
# native test target resolves the host CPU, so a native-only run compiles
# the vendored SSE2 conversions under a wider ISA than ships and proves
# nothing about the shipped bits. This target runs the conversion tests at
# baseline in ReleaseFast; FILTER selects within them (a filter matching
# nothing there still fails via build.zig). The unfiltered branch states
# the engine-binary note itself: its test-baseline-main step runs the main
# binary only, so the summary count alone would read as the whole baseline
# suite having run.
test-baseline: check-toolchain check-interpreter
	@if [ -n "$$FILTER" ]; then \
	  notes=$$(sh scripts/print_test_skips.sh) || { printf '%s\n' "$$notes"; exit 1; }; \
	  roots=$$( $(PYTHON) scripts/filter_roots.py "$$FILTER" --targets --step test-baseline --notes ) || exit 1; \
	  printf '%s\n' "$$roots" | grep '^note:' || true; \
	  matched=$$(printf '%s\n' "$$notes" | grep -F -- "$$FILTER" || true); \
	  if [ -n "$$matched" ]; then printf '%s\n' "$$matched"; else echo "note: filter '$$FILTER' matched no conditional-skip note (0 skipped tests named for this filter in this configuration)"; fi; \
	  steps=$$(printf '%s\n' "$$roots" | grep -v '^note:' || true); \
	  if [ -z "$$steps" ]; then zig build test-baseline -Doptimize=ReleaseFast -Dtest-filter="$$FILTER" --summary all; exit $$?; fi; \
	  for s in $$steps; do zig build "$$s" -Doptimize=ReleaseFast -Dtest-filter="$$FILTER" --summary all || exit 1; done; \
	else \
	  echo "note: filter 'vendored PCM conversion' matched no test in test_engine (0 run there); baseline run is test-baseline-main only, summary count is that binary only"; \
	  zig build test-baseline-main -Doptimize=ReleaseFast -Dtest-filter="vendored PCM conversion" --summary all; \
	fi

# The undefined-behaviour sanitizer build. Separate from `test` because it
# rebuilds every C translation unit instrumented (minutes slower); CI runs it
# as its own job. FILTER works here too. Zig's safety checks are already on in
# `test`'s Debug build; this adds UB detection in the C sources and the
# vendored headers translate-C pulls in, where src/'s interpreter code lives.
sanitize: check-toolchain check-interpreter
	@if [ -n "$$FILTER" ]; then \
	  notes=$$(sh scripts/print_test_skips.sh) || { printf '%s\n' "$$notes"; exit 1; }; \
	  roots=$$( $(PYTHON) scripts/filter_roots.py "$$FILTER" --targets --notes ) || exit 1; \
	  printf '%s\n' "$$roots" | grep '^note:' || true; \
	  matched=$$(printf '%s\n' "$$notes" | grep -F -- "$$FILTER" || true); \
	  if [ -n "$$matched" ]; then printf '%s\n' "$$matched"; else echo "note: filter '$$FILTER' matched no conditional-skip note (0 skipped tests named for this filter in this configuration)"; fi; \
	  steps=$$(printf '%s\n' "$$roots" | grep -v '^note:' || true); \
	  if [ -z "$$steps" ]; then zig build test -Dsanitize -Dtest-filter="$$FILTER" --summary all; exit $$?; fi; \
	  for s in $$steps; do zig build "$$s" -Dsanitize -Dtest-filter="$$FILTER" --summary all || exit 1; done; \
	else \
	  notes=$$(sh scripts/print_test_skips.sh) || { printf '%s\n' "$$notes"; exit 1; }; \
	  printf '%s\n' "$$notes"; \
	  zig build test -Dsanitize --summary all; \
	fi

# The pre-5.0 plugin-scan surface. Default builds pin mss-version 9, so
# only this runs the version-gated tests the default skips (Miles 6
# measurements, pre-9 preference defaults) and skips the v8+ ones
# (channel_mask). ci.yml runs the same suite as its mss-version 4 step;
# scripts/check_test_skips.py holds both copies to the same skip notes.
# FILTER works here (the summary settles a zero-match). The channel_mask
# note is this run's skip: unfiltered it prints always; filtered it prints
# only when the filter names that test, or it would read as a pass.
test-v4: check-toolchain check-interpreter
	@if [ -n "$$FILTER" ]; then \
	  notes=$$(sh scripts/print_test_skips.sh) || { printf '%s\n' "$$notes"; exit 1; }; \
	  roots=$$( $(PYTHON) scripts/filter_roots.py "$$FILTER" --targets --notes ) || exit 1; \
	  printf '%s\n' "$$roots" | grep '^note:' || true; \
	  matched=$$(printf '%s\n' "$$notes" | grep -F -- "$$FILTER" | grep -v "Miles 6" | grep -v "preference defaults" || true); \
	  cm_note="note: 'AIL_set_sample_info channel_mask round-trips via channel_count' skipped: mss_version < 80 in this build (v8+ field only)"; \
	  case "AIL_set_sample_info channel_mask round-trips via channel_count" in *"$$FILTER"*) if [ -n "$$matched" ]; then matched=$$(printf '%s\n%s\n' "$$matched" "$$cm_note"); else matched="$$cm_note"; fi;; esac; \
	  if [ -n "$$matched" ]; then printf '%s\n' "$$matched"; else echo "note: filter '$$FILTER' matched no conditional-skip note (0 skipped tests named for this filter in this configuration)"; fi; \
	  steps=$$(printf '%s\n' "$$roots" | grep -v '^note:' || true); \
	  if [ -z "$$steps" ]; then zig build test -Dmss-version=4 -Dtest-filter="$$FILTER" --summary all; exit $$?; fi; \
	  for s in $$steps; do zig build "$$s" -Dmss-version=4 -Dtest-filter="$$FILTER" --summary all || exit 1; done; \
	else \
	  notes=$$(sh scripts/print_test_skips.sh) || { printf '%s\n' "$$notes"; exit 1; }; \
	  printf '%s\n' "$$notes" | grep -v "Miles 6" | grep -v "preference defaults" || true; \
	  echo "note: 'AIL_set_sample_info channel_mask round-trips via channel_count' skipped: mss_version < 80 in this build (v8+ field only)"; \
	  zig build test -Dmss-version=4 --summary all; \
	fi

# Every check .github/workflows/ci.yml runs on Ubuntu, plus `test-baseline`
# (CI runs it on Windows only), so a failure here matches CI's. Two steps run
# earlier than in CI: `compile-all` fails fast locally instead of after the
# suites, and `test-baseline` joins here for the same reason; the rest keep
# CI's order. The final rebuild and artifact check mirror CI's last steps:
# `cross` and `cross-targets` leave a foreign-arch or Windows image in
# zig-out, so the native library is rebuilt in shipped mode and every
# uploaded path is asserted non-empty before this gate passes. `zig build
# harnesses` compiles the four C harnesses the `harnesses` target never
# builds (it installs and runs native_rib_test only); they are off the
# default target, so nothing else compiles them and a broken one would
# surface on Windows, by hand. It installs nothing.
#
# A recipe, not a prerequisite list: build, the test binaries,
# install-harness and the cross DLL all write the same zig-out paths, and
# prerequisites under `make -j` would race on them. The recipe runs steps in
# order; zig's job pool still parallelizes each step's compiles. Each step
# prints its elapsed seconds, since a local run otherwise records no step
# times. A failed step fails the recipe at once, after its timing line.
#
# check-repro's clean-tree refusal needs git status before any minute-long
# step runs, so the recipe names it first instead of discovering it after
# the suites. It is a preflight only: a dirty tree refuses here, but the
# check-repro step below still re-checks (a step could dirty the tree).
check:
	@if command -v git >/dev/null 2>&1 && git rev-parse --verify HEAD >/dev/null 2>&1 && [ -n "$$(git status --porcelain)" ]; then echo "error: check-repro compares against 'git archive HEAD', so it needs a clean tree with no untracked files; commit, stash, or gitignore the working changes first (gitignored paths such as test_media/ and build outputs do not count)" >&2; exit 1; fi
	@start=$$(date +%s); $(MAKE) --no-print-directory lint; rc=$$?; echo "timing: lint $$(( $$(date +%s) - start ))s"; exit $$rc
	@start=$$(date +%s); $(MAKE) --no-print-directory build; rc=$$?; echo "timing: build $$(( $$(date +%s) - start ))s"; exit $$rc
	@start=$$(date +%s); $(MAKE) --no-print-directory compile-all; rc=$$?; echo "timing: compile-all $$(( $$(date +%s) - start ))s"; exit $$rc
	@start=$$(date +%s); $(MAKE) --no-print-directory test; rc=$$?; echo "timing: test $$(( $$(date +%s) - start ))s"; exit $$rc
	@start=$$(date +%s); $(MAKE) --no-print-directory test-shipped; rc=$$?; echo "timing: test-shipped $$(( $$(date +%s) - start ))s"; exit $$rc
	@start=$$(date +%s); $(MAKE) --no-print-directory test-v4; rc=$$?; echo "timing: test-v4 $$(( $$(date +%s) - start ))s"; exit $$rc
	@start=$$(date +%s); $(MAKE) --no-print-directory test-baseline; rc=$$?; echo "timing: test-baseline $$(( $$(date +%s) - start ))s"; exit $$rc
	@start=$$(date +%s); $(MAKE) --no-print-directory check-tests-collected; rc=$$?; echo "timing: check-tests-collected $$(( $$(date +%s) - start ))s"; exit $$rc
	@start=$$(date +%s); $(MAKE) --no-print-directory check-install-set; rc=$$?; echo "timing: check-install-set $$(( $$(date +%s) - start ))s"; exit $$rc
	@start=$$(date +%s); $(MAKE) --no-print-directory sanitize; rc=$$?; echo "timing: sanitize $$(( $$(date +%s) - start ))s"; exit $$rc
	@start=$$(date +%s); $(MAKE) --no-print-directory harnesses; rc=$$?; echo "timing: harnesses $$(( $$(date +%s) - start ))s"; exit $$rc
	@start=$$(date +%s); $(MAKE) --no-print-directory cross; rc=$$?; echo "timing: cross $$(( $$(date +%s) - start ))s"; exit $$rc
	@start=$$(date +%s); $(MAKE) --no-print-directory cross-targets; rc=$$?; echo "timing: cross-targets $$(( $$(date +%s) - start ))s"; exit $$rc
	@start=$$(date +%s); $(MAKE) --no-print-directory check-repro; rc=$$?; echo "timing: check-repro $$(( $$(date +%s) - start ))s"; exit $$rc
	@start=$$(date +%s); zig build harnesses -Doptimize=ReleaseFast; rc=$$?; echo "timing: zig build harnesses -Doptimize=ReleaseFast $$(( $$(date +%s) - start ))s"; exit $$rc
	@start=$$(date +%s); zig build -Doptimize=ReleaseFast; rc=$$?; echo "timing: rebuild-native-shipped $$(( $$(date +%s) - start ))s"; exit $$rc
	@start=$$(date +%s); case "`uname -s`" in Linux*) test -s zig-out/lib/libmss32.so && test -s zig-out/bin/mss32.dll && test -s zig-out/lib/mss32.lib && test -s zig-out/include/mss.h || { echo "error: shipped artifacts missing or empty in zig-out (lib/libmss32.so, bin/mss32.dll, lib/mss32.lib, include/mss.h)" >&2; exit 1; } ;; MINGW*|MSYS*|CYGWIN*|Windows*) test -s zig-out/bin/mss32.dll && test -s zig-out/lib/mss32.lib && test -s zig-out/include/mss.h || { echo "error: shipped artifacts missing or empty in zig-out (bin/mss32.dll, lib/mss32.lib, include/mss.h)" >&2; exit 1; } ;; *) echo "note: shipped-artifact check skipped on '`uname -s`' host (asserted on Linux and Windows in CI)" ;; esac; rc=$$?; echo "timing: verify-artifacts $$(( $$(date +%s) - start ))s"; exit $$rc

# The shipped artifact: a native-only pass can still fail to link as a 32-bit
# stdcall DLL. Toolchain-gated like `build`, so a stray zig cannot produce the
# shipped DLL unverified against the references.
cross: check-toolchain
	zig build -Dtarget=x86-windows -Doptimize=ReleaseFast

# The other targets README claims build, compiled as libraries only (tests
# are x86-only; see the aarch64 note there). CI runs this same target so a
# vendored-header or atomic break on a non-x86 target fails by the same
# command locally, not only after a push. stdout is replayed only on
# failure, so a pass stays quiet and a failure names the compiler error,
# not only the target. Each target installs into a throwaway prefix under
# zig-out (trap-cleaned, as check-install-set does), never the default
# zig-out/lib: successive targets share one library name there, so the
# last target (thumb-linux) would otherwise leave a foreign-arch
# libmss32.so at the native path and CI's artifact upload would ship it
# whenever a later step did not reinstall the native library. The trailing
# 32-bit x86 targets are the README-claimed full-suite pair (x86-linux)
# and the shipped DLL arch (x86-windows): both broke on 64-bit-only
# atomics/casts when only the non-x86 list was gated.
CROSS_TARGETS := aarch64-linux aarch64-windows riscv64-linux arm-linux-musleabihf thumb-linux-musleabihf x86-linux x86-windows
cross-targets: check-toolchain
	@mkdir -p zig-out && prefix=$$(mktemp -d zig-out/cross-targets.XXXXXX) || exit 1; trap 'rm -rf "$$prefix" "$$outdir"' EXIT; \
	outdir=$$(mktemp -d zig-out/cross-targets-out.XXXXXX) || exit 1; \
	for t in $(CROSS_TARGETS); do \
	  out="$$outdir/log"; \
	  if zig build --prefix "$$prefix" -Dtarget="$$t" -Doptimize=ReleaseFast >"$$out" 2>"$$out.err"; then \
	    rm -f "$$out" "$$out.err"; \
	  else \
	    cat "$$out" "$$out.err" >&2; rm -f "$$out" "$$out.err"; \
	    echo "claimed target $$t no longer builds (see README aarch64 note)" >&2; exit 1; \
	  fi; \
	done; echo "cross-targets: $(CROSS_TARGETS) build"

# Local double-build proof, as in release.yml: rebuild the shipped DLL from a
# pristine copy (git archive HEAD, so zig-out/ and .zig-cache/ cannot leak in)
# under a different path, timezone and locale, and cmp the images byte for
# byte. The mirror is HEAD, so refuse a dirty tree first: against an
# unexported or modified working tree the cmp would compare two different
# sources and fail (or, worse, pass on stale binaries) without naming why.
# The global zig cache stays warm on purpose (content-addressed); the
# mirror has its own local cache. Needs git, tar and cmp; names a missing one
# or a tree with no git history (an archive export has no HEAD to archive),
# before either build runs.
# git archive + plain `tar -xf` avoids GNU tar's `--null`/`-T -` list mode,
# which BSD tar (macOS, FreeBSD) rejects.
# The native ReleaseFast library is compared the same way: it ships to
# consumers (check-install-set installs libmss32.so) and a path, timezone or
# locale leak into its DWARF or build-id would otherwise go unnoticed, since
# only the DLL was rebuilt-and-compared. On a non-Linux host there is no
# libmss32.so to compare, so that half is skipped with a note.
# The import library a Windows build emits beside the DLL (lib/mss32.lib)
# ships to consumers too (README: link against it), so the cross half
# compares it as well: its archive members could carry a timestamp, path or
# ordering leak the DLL compare cannot see. The mirror inherits the warm
# global cache; objects are content-addressed, and a hit still links in
# the mirror tree, so a path leak at link time still shows.
check-repro: check-toolchain
	@command -v git >/dev/null 2>&1 || { echo "error: git not found on PATH (needed to stage a pristine copy for check-repro)" >&2; exit 1; }
	@if [ -n "$$(git status --porcelain)" ]; then echo "error: check-repro compares against 'git archive HEAD', so it needs a clean tree with no untracked files; commit, stash, or gitignore the working changes first (gitignored paths such as test_media/ and build outputs do not count)" >&2; exit 1; fi
	@command -v tar >/dev/null 2>&1 || { echo "error: tar not found on PATH (needed to stage a pristine copy for check-repro)" >&2; exit 1; }
	@command -v cmp >/dev/null 2>&1 || { echo "error: cmp not found on PATH (needed to compare the two builds for check-repro)" >&2; exit 1; }
	@git rev-parse --verify HEAD >/dev/null 2>&1 || { echo "error: no git history here (needed to stage a pristine copy for check-repro); run it from a git clone, not an archive export" >&2; exit 1; }
	zig build -Dtarget=x86-windows -Doptimize=ReleaseFast
	zig build -Doptimize=ReleaseFast
	@mkdir -p zig-out && mirror=$$(mktemp -d zig-out/repro-mirror.XXXXXX) || exit 1; \
	trap 'rm -rf "$$mirror"' EXIT; \
	git archive HEAD | tar -xf - -C "$$mirror" --no-same-owner --no-same-permissions || exit 1; \
	(cd "$$mirror" && TZ=Asia/Tokyo LC_ALL=C.UTF-8 zig build -Dtarget=x86-windows -Doptimize=ReleaseFast) || exit 1; \
	cmp "$$mirror/zig-out/bin/mss32.dll" zig-out/bin/mss32.dll || { echo "error: mss32.dll differs between paths/timezone/locale (see check-repro)" >&2; exit 1; }; \
	echo "check-repro: mss32.dll byte-identical from a second path, timezone and locale"; \
	if [ -f zig-out/lib/mss32.lib ]; then \
	  cmp "$$mirror/zig-out/lib/mss32.lib" zig-out/lib/mss32.lib || { echo "error: mss32.lib differs between paths/timezone/locale (see check-repro)" >&2; exit 1; }; \
	  echo "check-repro: mss32.lib byte-identical from a second path, timezone and locale"; \
	else \
	  echo "check-repro: no mss32.lib on this host; import-library comparison skipped"; \
	fi; \
	if [ -f zig-out/lib/libmss32.so ]; then \
	  (cd "$$mirror" && TZ=Asia/Tokyo LC_ALL=C.UTF-8 zig build -Doptimize=ReleaseFast) || exit 1; \
	  cmp "$$mirror/zig-out/lib/libmss32.so" zig-out/lib/libmss32.so || { echo "error: libmss32.so differs between paths/timezone/locale (see check-repro)" >&2; exit 1; }; \
	  echo "check-repro: libmss32.so byte-identical from a second path, timezone and locale"; \
	else \
	  echo "check-repro: no native libmss32.so on this host; native comparison skipped"; \
	fi

# The one harness in tests/ the host can run. native_rib_test reaches the
# dlopen path `zig build test` cannot: the test binaries are static-pie, so
# they cannot dlopen a plugin. The other four harnesses load the built
# mss32.dll and run only on Windows.
#
# It runs from zig-out/bin because it loads its plugin from ./plugins beside
# the executable. `zig build install-harness` installs native_rib_test +
# mock.asi (and test_media/ when present); plain `zig build` does not install
# harnesses, so depending on `build` would run a leftover or fail on a clean
# tree. The install also restores the native mock.asi: `cross` puts a PE
# image at that path, which a later run would fail to dlopen.
# ReleaseFast, the shipped mode (as `cross` and `test-shipped` select above):
# this is the dlopen path `zig build test` cannot reach, so it must run the
# shipped bits, not a Debug compile of the same code. The Debug compile of
# every artifact stays covered by `compile-all`.
harnesses: check-toolchain
	zig build install-harness -Doptimize=ReleaseFast
	cd zig-out/bin && ./native_rib_test$(EXE_SUFFIX)

# The test binaries collect tests by import (`_ = @import(...)` in
# test_root.zig / engine_test_root.zig), so a test in a file nothing imports
# runs nowhere while the run stays green. This gate compares every
# `test "name"` a source declares with the names embedded in the two test
# binaries, so a dropped import fails here. It reads the binaries rather than
# re-running the suite, hence its own target. See
# scripts/check_test_collection.py.
check-tests-collected: check-interpreter
	$(PYTHON) scripts/check_test_collection.py

# The default install collects by rule (build.zig's installArtifact +
# installFile), so a new artifact on the default step would reach every
# consumer prefix unnoticed. Install into a fresh prefix and compare the
# whole set with the native deliverables (the platform library, plus the
# Windows import library, plus include/mss.h); a name-pattern check would
# let other additions through. The deliverables are the platform library
# (libmss32.so under lib/ on Linux; mss32.dll
# under bin/ plus its mss32.lib import library under lib/ on Windows)
# plus include/mss.h, named here rather than globbed from the install:
# a glob would accept a second library under a new name as a deliverable.
# The
# prefix is relative to the tree: an MSYS2/Cygwin `mktemp` prefix
# (/tmp/...) names nothing a native Windows zig.exe can open, and
# `find` under such a shell prints MSYS paths a native prefix would
# not strip, so the recipe normalizes separators (`tr '\\' '/'`) before
# stripping. `zig-out` must exist for the relative template, so the
# recipe creates it. The shipped ReleaseFast ELF is asserted too
# (GNU_RELRO, BIND_NOW, RW GNU_STACK, no TEXTREL): build.zig states those flags, but
# a named opt-out or a Zig bump that dropped them would ship silently
# where `make check-install-set` is the only ELF gate (release.yml
# asserts the PE bits, not these). The installed test mock plugin
# (bin/plugins/mock.asi, from `zig build install-harness`) is asserted
# the same way when present: build.zig states the same flags on it, but
# nothing read the image back, so a bump dropping its RELRO shipped a
# partial-RELRO test plugin beside a hardened library unnoticed.
# readelf is probed at the Makefile's OBJDUMP_VERSION pin, like objdump:
# its output wording is the assertion, so a binutils bump must re-pin it.
check-install-set: check-toolchain
	@mkdir -p zig-out && prefix=$$(mktemp -d zig-out/install-set.XXXXXX) || exit 1; trap 'rm -rf "$$prefix"' EXIT; \
	if ! out=$$(zig build --prefix "$$prefix" -Doptimize=ReleaseFast 2>&1); then printf '%s\n' "$$out" >&2; echo "error: native install build failed" >&2; exit 1; fi; \
	installed=$$(cd "$$prefix" && find . -type f | tr '\\' '/' | sed 's|^\./||' | LC_ALL=C sort); \
	case "`uname -s`" in \
	  Linux*) lib="lib/libmss32.so" ;; \
	  Darwin*) echo "note: native macOS builds are refused by build.zig (untested, need the macOS SDK); native install-set skipped" >&2; exit 0 ;; \
	  MINGW*|MSYS*|CYGWIN*|Windows*) lib="bin/mss32.dll" ;; \
	  *) echo "note: unknown host '`uname -s`'; native install-set skipped (asserted on Linux and Windows hosts)" >&2; exit 0 ;; \
	esac; \
	[ -f "$$prefix/$$lib" ] || { echo "error: native install carries no $$lib" >&2; printf '  installed: %s\n' "$$(printf '%s' "$$installed" | tr '\n' ' ')" >&2; exit 1; }; \
	import_lib=$$(cd "$$prefix" && find ./lib -type f -name '*.lib' 2>/dev/null | tr '\\' '/' | sed 's|^\./||' | LC_ALL=C sort); \
	want=$$(printf 'include/mss.h\n%s\n' "$$lib"); \
	if [ -n "$$import_lib" ]; then want=$$(printf '%s%s\n' "$$want" "$$import_lib"); fi; \
	want=$$(printf '%s\n' "$$want" | LC_ALL=C sort); \
	if [ "$$installed" != "$$want" ]; then echo "error: native install set mismatch (expected: include/mss.h, $$lib$$(printf '%s' "$$import_lib" | sed 's/^/, /'))" >&2; printf '  installed: %s\n' "$$(printf '%s' "$$installed" | tr '\n' ' ')" >&2; exit 1; fi; \
	echo "native install set exact: include/mss.h, $$lib$$(printf '%s' "$$import_lib" | sed 's/^/, /')"; \
	if ! out=$$(zig build --prefix "$$prefix" -Doptimize=ReleaseFast 2>&1); then printf '%s\n' "$$out" >&2; echo "error: ReleaseFast install build failed" >&2; exit 1; fi; \
	if ! out=$$(zig build install-harness --prefix "$$prefix" -Doptimize=ReleaseFast 2>&1); then printf '%s\n' "$$out" >&2; echo "error: install-harness build failed" >&2; exit 1; fi; \
	case "$$lib" in \
	  *.so) \
	    elf="$$prefix/$$lib"; \
	    command -v readelf >/dev/null 2>&1 || { echo "error: readelf not found on PATH (needed to assert ELF hardening; see OBJDUMP_VERSION)" >&2; exit 1; }; \
	    rv=`readelf --version | head -1 | grep -oE '[0-9]+\.[0-9]+' | head -1`; \
	    [ "$$rv" = "$(OBJDUMP_VERSION)" ] || { echo "error: readelf $(OBJDUMP_VERSION) required, found $$rv (see OBJDUMP_VERSION)" >&2; exit 1; }; \
	    prog=`readelf -lW "$$elf"`; \
	    printf '%s\n' "$$prog" | grep -q 'GNU_RELRO' || { echo "error: $$lib has no GNU_RELRO segment (full RELRO lost)" >&2; exit 1; }; \
	    stack=`printf '%s\n' "$$prog" | grep 'GNU_STACK'`; \
	    [ -n "$$stack" ] || { echo "error: $$lib has no GNU_STACK segment" >&2; exit 1; }; \
	    case "$$stack" in \
	      *RWE*) echo "error: $$lib GNU_STACK is executable (RWE)" >&2; exit 1 ;; \
	    esac; \
	    readelf -dW "$$elf" | grep -q 'BIND_NOW' || { echo "error: $$lib lacks BIND_NOW (full RELRO lost)" >&2; exit 1; }; \
	    if readelf -dW "$$elf" | grep -q 'TEXTREL'; then echo "error: $$lib has TEXTREL dynamic relocations (text segment must stay read-only)" >&2; exit 1; fi; \
	    echo "ELF hardening exact: GNU_RELRO, BIND_NOW, non-executable GNU_STACK, no TEXTREL on $$lib"; \
	    mock="$$prefix/bin/plugins/mock.asi"; \
	    if [ -f "$$mock" ]; then \
	      mprog=`readelf -lW "$$mock"`; \
	      printf '%s\n' "$$mprog" | grep -q 'GNU_RELRO' || { echo "error: bin/plugins/mock.asi has no GNU_RELRO segment (full RELRO lost)" >&2; exit 1; }; \
	      mstack=`printf '%s\n' "$$mprog" | grep 'GNU_STACK'`; \
	      [ -n "$$mstack" ] || { echo "error: bin/plugins/mock.asi has no GNU_STACK segment" >&2; exit 1; }; \
	      case "$$mstack" in \
	        *RWE*) echo "error: bin/plugins/mock.asi GNU_STACK is executable (RWE)" >&2; exit 1 ;; \
	      esac; \
	      readelf -dW "$$mock" | grep -q 'BIND_NOW' || { echo "error: bin/plugins/mock.asi lacks BIND_NOW (full RELRO lost)" >&2; exit 1; }; \
	      if readelf -dW "$$mock" | grep -q 'TEXTREL'; then echo "error: bin/plugins/mock.asi has TEXTREL dynamic relocations (text segment must stay read-only)" >&2; exit 1; fi; \
	      echo "ELF hardening exact: GNU_RELRO, BIND_NOW, non-executable GNU_STACK, no TEXTREL on bin/plugins/mock.asi"; \
	    else \
	      echo "error: install-harness installed no bin/plugins/mock.asi; its ELF hardening is asserted here, not skipped" >&2; exit 1; \
	    fi ;; \
	  *) echo "note: $$lib is not an ELF shared object; ELF hardening (GNU_RELRO, BIND_NOW, GNU_STACK, TEXTREL) skipped here (asserted only on a .so install, e.g. the Ubuntu CI leg)" ;; \
	esac

# With neither python3 nor python, $(PYTHON) is empty and a gate recipe would
# fail with the shell's exit 127, naming neither the tool nor the fix.
# `make lint` catches this via check-host-tools; the individual targets
# contributors iterate with ask here first, with the sibling preflights'
# message. It also asserts the interpreter is the PYTHON_VERSION minor
# (pinned below), so a different one fails by name rather than running a
# gate variant nobody else ran.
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
# unswept with a reason, and the places that list the values must agree.
# See scripts/check_versions.py.
check-versions: check-interpreter
	$(PYTHON) scripts/check_versions.py

# build.zig.zon .version is the single source of truth; the changelog section,
# footer links and SBOM.cdx.json restate it. Assert they agree, and that
# .version passes the last v* tag once Unreleased has entries, so a forgotten
# bump fails here, not at tag time. See scripts/check_release_version.py.
check-release-version: check-interpreter
	$(PYTHON) scripts/check_release_version.py

# deps/ holds vendored upstream headers, not package-manager downloads, so
# deps/SHA256SUMS is the only record of which bytes were reviewed.
check-vendored: check-interpreter
	$(PYTHON) scripts/check_vendored.py

# Check the CycloneDX release inventory without writing. scripts/gen_sbom.py
# reads deps/README.md, deps/SHA256SUMS, scripts/requirements.txt,
# scripts/requirements-tools.txt and build.zig.zon. Header or pip changes
# without regeneration fail before publishing stale inventory.
check-sbom: check-interpreter
	$(PYTHON) scripts/gen_sbom.py --check

# After vendored-header or pip-pin changes, regenerate SBOM.cdx.json with
# `python3 scripts/gen_sbom.py` under the pinned interpreter.
update-sbom: check-interpreter
	$(PYTHON) scripts/gen_sbom.py

# ruff checks the gate scripts too (ruff.toml pins the rule set): a gate that
# crashes or stops reporting fails silently. Pinned like zig, so a newer local
# ruff cannot turn the tree red against a green CI.
RUFF_VERSION := 0.17.6

# Same for yamllint over .github: workflow mistakes stay invisible until CI or
# a release runs, and dependabot.yml decides CI's tool versions, so it is
# linted with the workflows.
YAMLLINT_VERSION := 1.38.0

# uv installs the two linters above and is pinned like any dependency: a uv
# that resolves or builds a wheel differently yields a different tree than the
# one reviewed. ci.yml and release.yml both install it and read the version
# from here.
UV_VERSION := 0.12.19

# shellcheck, the lint analyzer that used to drift with the runner image.
# Pinned like ruff/yamllint; check-host-tools refuses any other version, and
# both workflows install it.
SHELLCHECK_VERSION := 0.9.0

# The optional shellcheck checks `make lint` enables, declared once: the lint
# recipe and scripts/check_workflow_shell.py (which reads this line) must hold
# scripts/*.sh and the workflow run blocks to the same set.
# require-variable-braces is the last style check off `shellcheck --enable=all`
# that the tree can pass; require-double-brackets stays off because the bash
# scripts' pre-guard sections must parse under POSIX sh (`sh script --help`
# answers before bash is required), where `[[ ]]` is a syntax error. Braces
# are POSIX, so that guard keeps working with the braces on.
SHELLCHECK_ENABLE := avoid-nullary-conditions,check-unassigned-uppercase,deprecate-which,quote-safe-variables,add-default-case,check-set-e-suppressed,check-extra-masked-returns,require-variable-braces

# The gate interpreter's minor version: a host resolving a different minor
# runs a gate nobody else ran. Minor, not patch: a patch bump does not change
# gate semantics the way a minor (new stdlib behaviour, deprecations) can;
# ruff.toml's py310 floor stays the compatibility floor. Both workflows read
# it from here (check-pins enforces) and assert the runner's interpreter
# matches before `make lint`.
PYTHON_VERSION := 3.12

# objdump (binutils) is the PE reader the release smoke step gates the shipped
# DLL on: a binutils bump that changed header parsing would silently change
# what "32-bit PE with DYNAMIC_BASE/NX_COMPAT" means. release.yml asserts this
# pin before reading the DLL.
OBJDUMP_VERSION := 2.42

# zip (Info-ZIP) writes the release archive: a different build can emit
# different bytes for the same entries, failing release.yml's repackaging
# check on the tool rather than the tree. scripts/package_release.sh asserts
# this pin before staging; release.yml before the first packaging run. Zip 3.0
# is the long-stable 2008 build every supported host ships, so the pin refuses
# a surprise rather than chasing a newer release.
ZIP_VERSION := 3.0

# tar extracts every hash-verified toolchain tarball and check-repro's
# pristine mirror. A floor, like git's below: the gates use only plain
# extraction flags either tar accepts, so BSD tar (which carries no
# comparable version) is accepted beside it; the floor names the oldest
# GNU tar verified. gen_sbom.py inventories it as a system tool.
TAR_MIN_VERSION := 1.35

# Coreutils supplies dd/od (the packager's PE field reads) and sha256sum
# (every digest check). Same shape as tar's floor: the gates avoid
# GNU-only dd/od flags, so BSD dd/od are accepted beside it.
COREUTILS_MIN_VERSION := 9.4

# git reads this clone's history for the release-version gate
# (scripts/check_release_version.py: git describe/log/rev-parse/merge-base).
# Host-installed like objdump/zip. A floor, not an exact pin: history reads do
# not change gate semantics the way a compiler or analyzer can. The floor is
# the oldest release the gate was verified against and the SBOM version
# (gen_sbom.py inventories it as a system tool). check-setup and
# check-host-tools refuse only below it.
GIT_MIN_VERSION := 2.43.0

# The GitHub CLI release.yml views, deletes, and publishes the draft with,
# under a write token. A floor, not an exact pin: the runner image rolls its
# gh, and the steps consume only the release view/delete/edit verbs, whose
# JSON flag output is stable across releases; release.yml refuses any older
# gh before its first call. No local target uses gh, so nothing here fails
# a contributor checkout for lacking it.
GH_MIN_VERSION := 2.40.0

# gh, the release job's publisher: it deletes stale drafts, publishes, and
# deletes unpublished drafts. ubuntu-24.04 ships it, but the image version
# drifts with the runner image, unlike every tool above (exact pins, not
# floors, where the tool's output gates or publishes). Exact pin, hash-
# verified before extraction as release.yml does for uv/shellcheck/zig.
# release.yml installs this pin and also holds it to GH_MIN_VERSION above,
# so a pin below the floor is refused before the first gh call.
GH_VERSION := 2.45.0

# SHA-256 of the SHELLCHECK_VERSION tarball
# (shellcheck-v0.9.0.linux.x86_64.tar.xz, byte-identical across machines and
# listed independently by Spack and Hermit). Upstream publishes no digest, so
# this is the integrity record: both workflows check the download against it
# (sha256sum -c) before extracting, so a substituted or truncated tarball
# fails the install. Bump with SHELLCHECK_VERSION, from the new artifact.
SHELLCHECK_SHA256 := 700324c6dd0ebea0117591c6cc9d7350d9c7c5c287acbad7630fa17b1d4d9e2f

# SHA-256 of the UV_VERSION tarball (uv-x86_64-unknown-linux-gnu.tar.gz from
# astral-sh/uv v0.12.19, as listed in astral-sh/versions). Both workflows
# check it (sha256sum -c) before extraction, like shellcheck: a version pin
# alone does not say which bytes ran, and uv installs every other hash-pinned
# tool. Bump with UV_VERSION, from the new release's asset.
UV_SHA256 := 23bf5552d220e0842b65c862097b2ebaeba0064b74eda5e565e77fd25969d8c8

# SHA-256 of the Zig archives for build.zig.zon's .minimum_zig_version
# (zig-x86_64-linux-<ver>.tar.xz and zig-x86_64-windows-<ver>.zip), as listed
# in Zig's official download/index.json and verified by downloading and
# hashing the assets. Zig compiles the shipped DLL, so both workflows check it
# (sha256sum -c) before extraction, like uv and shellcheck, instead of letting
# a resolver action (goto-bus-stop/setup-zig) fetch it unverified. Bump with
# .minimum_zig_version, from the new release's index.json x86_64-linux and
# x86_64-windows entries.
ZIG_LINUX_SHA256 := 3581863e3cbcfd0fce0efc682ce7e9e93da96668a977791d356a26d2a7e9b17a
ZIG_WINDOWS_SHA256 := b03f477a1943673e02aca0f570e8030dffd536ce1f45cbc4d3326ec31159562e

# SHA-256 of the GH_VERSION tarball (gh_2.45.0_linux_amd64.tar.gz, from the
# gh_2.45.0_checksums.txt cli/cli v2.45.0 publishes). release.yml checks it
# (sha256sum -c) before extraction like uv/shellcheck/zig: a version pin
# alone does not say which bytes published the release. Bump with
# GH_VERSION, from the new release's checksums file.
GH_SHA256 := 79e89a14af6fc69163aee00e764e86d5809d0c6c77e6f229aebe7a4ed115ee67

# SHA-256 of scripts/requirements-tools.txt, which pins ruff and yamllint with
# every artifact hash, transitives included. The pins gate holds it to the
# file, and both workflows check the file before installing, so a pin edited
# without its digests (or the reverse) fails before any tool runs. Bump with
# RUFF_VERSION/YAMLLINT_VERSION, from the regenerated file.
TOOLS_REQUIREMENTS_SHA256 := db9cb648da76fc3f1f023fcc6655042f02fdf943b71a6d85df8798cff6284872

# SHA-256 of scripts/requirements.txt, which pins pefile with every artifact
# hash. The pins gate holds it to the file, and check-parity-tools checks the
# file before the parity sweep, so a pin edited without its digests (or the
# reverse) fails before pefile is imported. Bump with the pefile pin, from the
# regenerated file.
REQUIREMENTS_SHA256 := d1996ef2a3dae61cdf094ae480092f7e41dd1c29a113957d0d33a0e0229b5c93

# The Zig pin lives in build.zig.zon; ruff, yamllint, uv, shellcheck, objdump,
# zip, gh and the git floor here. ci.yml and release.yml read them, and
# check-pins fails a workflow that types its own.
check-pins: check-interpreter
	$(PYTHON) scripts/check_toolchain_pins.py

# Check each claimed threat-model control's file:line anchor so moved code
# cannot leave a stale citation that appears verified.
check-threat-model: check-interpreter
	$(PYTHON) scripts/check_threat_model_refs.py

# Rewrite stale `path:line anchor` references and print each move. Report
# references the majority shift cannot explain without rewriting them.
# Review those before committing.
update-threat-model: check-interpreter
	$(PYTHON) scripts/check_threat_model_refs.py --update

# The library's configuration is source constants, each documented in the
# README and the threat model. Widening a limit in a Zig source leaves both
# quoting the old value, and no other gate compares them. See
# scripts/check_config_docs.py.
check-config: check-interpreter
	$(PYTHON) scripts/check_config_docs.py

# Assert the release archive (package_release.sh's own entry list) carries
# every file deps/SHA256SUMS records and every file the shipped docs link, so
# whoever unpacks it can verify it. See scripts/check_release_archive.py.
check-release-archive: check-interpreter
	$(PYTHON) scripts/check_release_archive.py

# Workflow `run:` blocks are shell doing scripts/*.sh's job (pinning the
# toolchain, checking build.zig.zon against the tag, reading the shipped PE).
# yamllint sees only YAML, so a quoting mistake there fails on the runner,
# where the fix is a release re-run. Extract every run block and shellcheck it
# as bash. See scripts/check_workflow_shell.py.
check-workflow-shell: check-interpreter
	$(PYTHON) scripts/check_workflow_shell.py

# scripts/print_test_skips.sh is hand-kept: an unlisted SkipZigTest site shows
# only as an unnamed summary count. Assert every site under src/ is listed and
# every note names a declared test. See scripts/check_test_skips.py.
check-test-skips: check-interpreter
	$(PYTHON) scripts/check_test_skips.py

# A timing, run or shipped-compile command that names no mode defaults to
# Debug (`zig build`'s default), so it reads as shipped evidence while
# running unoptimized code. Assert every such command in the Makefile,
# workflows and scripts selects ReleaseFast or is a named unoptimized use
# (the Debug edit loop, compile-all, sanitize, baseline). See
# scripts/check_build_modes.py.
check-build-modes: check-interpreter
	$(PYTHON) scripts/check_build_modes.py

check-python:
	@command -v ruff >/dev/null 2>&1 || { echo "error: ruff $(RUFF_VERSION) not found on PATH; run 'make setup-tools' (needs uv $(UV_VERSION)) or put .venv-tools/bin (.venv-tools/Scripts on Windows) on PATH" >&2; exit 1; }
	@v=`ruff --version | cut -d' ' -f2`; [ "$$v" = "$(RUFF_VERSION)" ] || { echo "error: ruff $(RUFF_VERSION) required, found $$v; run 'make setup-tools' (needs uv $(UV_VERSION)) or put .venv-tools/bin (.venv-tools/Scripts on Windows) on PATH" >&2; exit 1; }
	ruff check .
	ruff format --check .

# .yamllint carries the rule set CI uses. --strict fails on warnings, which
# otherwise merge unseen.
check-yaml:
	@command -v yamllint >/dev/null 2>&1 || { echo "error: yamllint $(YAMLLINT_VERSION) not found on PATH; 'make lint' checks .github with it, run 'make setup-tools' (needs uv $(UV_VERSION))" >&2; exit 1; }
	@v=`yamllint --version | cut -d' ' -f2`; [ "$$v" = "$(YAMLLINT_VERSION)" ] || { echo "error: yamllint $(YAMLLINT_VERSION) required, found $$v; run 'make setup-tools' (needs uv $(UV_VERSION)) or put .venv-tools/bin (.venv-tools/Scripts on Windows) on PATH" >&2; exit 1; }
	yamllint --strict .github

# Fresh-clone preflight: names every missing or unpinned contributor tool in
# one run instead of failing at the first one `make lint` reaches. Reports
# only. `make setup-tools` then fixes the two Python linters; zig, uv,
# shellcheck, Python, objdump, readelf, zip, git and gh stay host-installed
# (CONTRIBUTING.md Setup; git is held to the GIT_MIN_VERSION floor, not an
# exact pin, because the release-version gate only reads history through it
# and fails closed on unreadable history; objdump, readelf, zip, gh, tar
# and coreutils gate only the release/install-set/extraction paths, so they are reported here but do not
# fail the preflight; tar and coreutils floors bind GNU builds only, BSD
# tar/dd/od accepted beside them).
# It also names a shallow clone and a tree with no git history: both make
# `make lint` fail closed in check_release_version.py, and naming them here
# beats the gate's MISSING line. Exit 1 if any mirrored tool is missing,
# below its floor, or at the wrong exact version.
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
	else have=`git --version | sed -n 's/^git version //p' | cut -d' ' -f1`; if ! awk -v have="$$have" -v want="$(GIT_MIN_VERSION)" 'BEGIN{split(have,h,"."); split(want,w,"."); for(i=1;i<=3;i++){hi=h[i]+0; wi=w[i]+0; if(hi<wi) exit 1; if(hi>wi) exit 0} exit 0}'; then echo "too old: git $$have found, $(GIT_MIN_VERSION) or newer required (see GIT_MIN_VERSION; CONTRIBUTING.md Setup)" >&2; fail=1; fi; \
	if [ "`git rev-parse --is-shallow-repository 2>/dev/null`" = "true" ]; then echo "note: shallow clone; 'make lint' may fail its release-version gate (run 'git fetch --unshallow')" >&2; \
	elif ! git rev-parse --git-dir >/dev/null 2>&1; then echo "note: no git repository here (archive export); 'make lint' fails its release-version gate, 'make build' and 'make test' do not need git" >&2; fi; fi; \
	if ! command -v gh >/dev/null 2>&1; then echo "note: gh not found on PATH; only release.yml needs it (see GH_MIN_VERSION; CONTRIBUTING.md Setup)" >&2; \
	elif ! awk -v have="`gh --version | sed -n 's/^gh version //p' | cut -d' ' -f1`" -v want="$(GH_MIN_VERSION)" 'BEGIN{split(have,h,"."); split(want,w,"."); for(i=1;i<=3;i++){hi=h[i]+0; wi=w[i]+0; if(hi<wi) exit 1; if(hi>wi) exit 0} exit 0}'; then echo "note: gh `gh --version | sed -n 's/^gh version //p' | cut -d' ' -f1` found, gh $(GH_MIN_VERSION) or newer required by release.yml (see GH_MIN_VERSION; CONTRIBUTING.md Setup)" >&2; fi; \
	if ! command -v objdump >/dev/null 2>&1; then echo "note: objdump $(OBJDUMP_VERSION) not found on PATH; only the release smoke test needs it (see OBJDUMP_VERSION; CONTRIBUTING.md Setup)" >&2; \
	elif [ "`objdump --version | head -1 | grep -oE '[0-9]+\.[0-9]+' | head -1`" != "$(OBJDUMP_VERSION)" ]; then echo "note: objdump `objdump --version | head -1 | grep -oE '[0-9]+\.[0-9]+' | head -1` found, objdump $(OBJDUMP_VERSION) required by the release smoke test (see OBJDUMP_VERSION)" >&2; fi; \
	if ! command -v readelf >/dev/null 2>&1; then echo "note: readelf $(OBJDUMP_VERSION) not found on PATH; only check-install-set needs it (see OBJDUMP_VERSION; CONTRIBUTING.md Setup)" >&2; \
	elif [ "`readelf --version | head -1 | grep -oE '[0-9]+\.[0-9]+' | head -1`" != "$(OBJDUMP_VERSION)" ]; then echo "note: readelf `readelf --version | head -1 | grep -oE '[0-9]+\.[0-9]+' | head -1` found, readelf $(OBJDUMP_VERSION) required by check-install-set (see OBJDUMP_VERSION)" >&2; fi; \
	if ! command -v zip >/dev/null 2>&1; then echo "note: zip $(ZIP_VERSION) not found on PATH; only scripts/package_release.sh needs it (see ZIP_VERSION; CONTRIBUTING.md Setup)" >&2; \
	elif [ "`zip -v 2>/dev/null | sed -n 's/^This is Zip \([^ ]*\).*/\1/p' | head -1`" != "$(ZIP_VERSION)" ]; then echo "note: zip `zip -v 2>/dev/null | sed -n 's/^This is Zip \([^ ]*\).*/\1/p' | head -1` found, zip $(ZIP_VERSION) required by scripts/package_release.sh (see ZIP_VERSION)" >&2; fi; \
	if ! command -v tar >/dev/null 2>&1; then echo "note: tar not found on PATH; only check-repro and the workflows' tarball extraction need it (see TAR_MIN_VERSION; CONTRIBUTING.md Setup)" >&2; \
	else have=`tar --version 2>/dev/null | sed -n 's/^tar (GNU tar) //p' | cut -d' ' -f1`; if [ -n "$$have" ]; then if ! awk -v have="$$have" -v want="$(TAR_MIN_VERSION)" 'BEGIN{split(have,h,"."); split(want,w,"."); for(i=1;i<=2;i++){hi=h[i]+0; wi=w[i]+0; if(hi<wi) exit 1; if(hi>wi) exit 0} exit 0}'; then echo "note: tar $$have found, tar $(TAR_MIN_VERSION) or newer required (GNU tar; see TAR_MIN_VERSION)" >&2; fi; fi; fi; \
	if ! command -v sha256sum >/dev/null 2>&1 && ! command -v shasum >/dev/null 2>&1; then echo "note: neither sha256sum nor shasum found on PATH; the digest checks need one (see CONTRIBUTING.md Setup)" >&2; \
	elif command -v sha256sum >/dev/null 2>&1; then have=`sha256sum --version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+' | head -1`; if [ -n "$$have" ]; then if ! awk -v have="$$have" -v want="$(COREUTILS_MIN_VERSION)" 'BEGIN{split(have,h,"."); split(want,w,"."); for(i=1;i<=2;i++){hi=h[i]+0; wi=w[i]+0; if(hi<wi) exit 1; if(hi>wi) exit 0} exit 0}'; then echo "note: coreutils $$have found, coreutils $(COREUTILS_MIN_VERSION) or newer required (see COREUTILS_MIN_VERSION)" >&2; fi; fi; \
	elif command -v od >/dev/null 2>&1; then have=`od --version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+' | head -1`; if [ -n "$$have" ]; then if ! awk -v have="$$have" -v want="$(COREUTILS_MIN_VERSION)" 'BEGIN{split(have,h,"."); split(want,w,"."); for(i=1;i<=2;i++){hi=h[i]+0; wi=w[i]+0; if(hi<wi) exit 1; if(hi>wi) exit 0} exit 0}'; then echo "note: coreutils $$have found, coreutils $(COREUTILS_MIN_VERSION) or newer required (see COREUTILS_MIN_VERSION)" >&2; fi; fi; fi; \
	if [ $$fail -eq 0 ]; then echo "setup ok: zig $(ZIG_VERSION), uv $(UV_VERSION), python $(PYTHON_VERSION), ruff $(RUFF_VERSION), yamllint $(YAMLLINT_VERSION), shellcheck $(SHELLCHECK_VERSION), git $(GIT_MIN_VERSION)+"; elif ! command -v uv >/dev/null 2>&1; then echo "install uv $(UV_VERSION) first (CONTRIBUTING.md Setup), then run 'make setup-tools', then re-run 'make check-setup'" >&2; exit 1; else echo "run 'make setup-tools' for the Python linters, then re-run 'make check-setup'; zig/uv/shellcheck/Python/git installs are in CONTRIBUTING.md Setup" >&2; exit 1; fi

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
	@command -v tar >/dev/null 2>&1 || { echo "error: tar not found on PATH; needed to extract the hash-verified tool tarballs (see TAR_MIN_VERSION)" >&2; exit 1; }
	@v=`tar --version 2>/dev/null | sed -n 's/^tar (GNU tar) //p' | cut -d' ' -f1`; if [ -n "$$v" ]; then awk -v have="$$v" -v want="$(TAR_MIN_VERSION)" 'BEGIN{split(have,h,"."); split(want,w,"."); for(i=1;i<=2;i++){hi=h[i]+0; wi=w[i]+0; if(hi<wi) exit 1; if(hi>wi) exit 0} exit 0}' || { echo "error: tar $$v found, tar $(TAR_MIN_VERSION) or newer required (GNU tar; see TAR_MIN_VERSION)" >&2; exit 1; }; fi
	@if command -v sha256sum >/dev/null 2>&1; then v=`sha256sum --version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+' | head -1`; if [ -n "$$v" ]; then awk -v have="$$v" -v want="$(COREUTILS_MIN_VERSION)" 'BEGIN{split(have,h,"."); split(want,w,"."); for(i=1;i<=2;i++){hi=h[i]+0; wi=w[i]+0; if(hi<wi) exit 1; if(hi>wi) exit 0} exit 0}' || { echo "error: coreutils $$v found, coreutils $(COREUTILS_MIN_VERSION) or newer required (see COREUTILS_MIN_VERSION)" >&2; exit 1; }; fi; \
	elif command -v shasum >/dev/null 2>&1; then :; \
	else echo "error: neither sha256sum nor shasum found on PATH; the digest checks need one" >&2; exit 1; fi

# Only the parity sweep needs a third-party package (pefile); `make lint` does
# not, so CI and contributors without the reference DLLs install nothing.
# `make parity` checks for it here instead of failing on an import.
check-parity-tools:
	@[ -n "$(PYTHON)" ] || { echo "error: neither python3 nor python found on PATH; the scripts/*.py gates need one" >&2; exit 1; }
	@if command -v sha256sum >/dev/null 2>&1; then printf '%s  %s\n' "$(REQUIREMENTS_SHA256)" scripts/requirements.txt | sha256sum -c - >/dev/null; elif command -v shasum >/dev/null 2>&1; then printf '%s  %s\n' "$(REQUIREMENTS_SHA256)" scripts/requirements.txt | shasum -a 256 -c - >/dev/null; else echo "error: neither sha256sum nor shasum found on PATH (needed to verify scripts/requirements.txt)" >&2; exit 1; fi || { echo "error: scripts/requirements.txt digest does not match REQUIREMENTS_SHA256; bump it with the pefile pin" >&2; exit 1; }
	@$(PYTHON) scripts/check_exports.py --check-deps >/dev/null 2>&1 || { echo "error: pefile not found; run 'make setup-parity' (needs uv $(UV_VERSION)), then activate '.venv' (.venv/Scripts/activate.bat on Windows, '.venv/bin/activate' elsewhere), then re-run 'make parity'" >&2; exit 1; }

# Verify the Zig pin before trusting `zig fmt`.
lint: check-toolchain check-host-tools check-interpreter
	zig fmt --check .
	shellcheck --norc --enable=$(SHELLCHECK_ENABLE) scripts/*.sh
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
	$(PYTHON) scripts/check_build_modes.py
	@$(MAKE) --no-print-directory check-python
	@$(MAKE) --no-print-directory check-yaml
	@$(MAKE) --no-print-directory check-pins

format: check-toolchain
	@command -v ruff >/dev/null 2>&1 || { echo "error: ruff $(RUFF_VERSION) not found on PATH; run 'make setup-tools' (needs uv $(UV_VERSION)) or put .venv-tools/bin (.venv-tools/Scripts on Windows) on PATH" >&2; exit 1; }
	@v=`ruff --version | cut -d' ' -f2`; [ "$$v" = "$(RUFF_VERSION)" ] || { echo "error: ruff $(RUFF_VERSION) required, found $$v; run 'make setup-tools' (needs uv $(UV_VERSION)) or put .venv-tools/bin (.venv-tools/Scripts on Windows) on PATH" >&2; exit 1; }
	zig fmt .
	ruff format .

# Recreate .venv-tools at lint's pinned Python minor and reinstall hash-pinned
# ruff and yamllint. Requires UV_VERSION. Zig and ShellCheck stay host-installed
# (checked by check-toolchain and check-host-tools). check-interpreter runs
# first: --no-python-downloads refuses to fetch a missing minor, so name the
# absent Python 3.12 here instead of leaving uv to report it.
setup-tools: check-interpreter
	@command -v uv >/dev/null 2>&1 || { echo "error: uv $(UV_VERSION) not found on PATH; see CONTRIBUTING.md Setup" >&2; exit 1; }
	@v=`uv --version | cut -d' ' -f2`; [ "$$v" = "$(UV_VERSION)" ] || { echo "error: uv $(UV_VERSION) required, found $$v; the .venv-tools tree is pinned to it (see UV_VERSION); see CONTRIBUTING.md Setup" >&2; exit 1; }
	@if command -v sha256sum >/dev/null 2>&1; then printf '%s  %s\n' "$(TOOLS_REQUIREMENTS_SHA256)" scripts/requirements-tools.txt | sha256sum -c - >/dev/null; elif command -v shasum >/dev/null 2>&1; then printf '%s  %s\n' "$(TOOLS_REQUIREMENTS_SHA256)" scripts/requirements-tools.txt | shasum -a 256 -c - >/dev/null; else echo "error: neither sha256sum nor shasum found on PATH (needed to verify scripts/requirements-tools.txt)" >&2; exit 1; fi || { echo "error: scripts/requirements-tools.txt digest does not match TOOLS_REQUIREMENTS_SHA256; bump it with the tool pins" >&2; exit 1; }
	UV_INDEX= UV_INDEX_URL= UV_EXTRA_INDEX_URL= UV_FIND_LINKS= UV_DEFAULT_INDEX= uv venv --no-config .venv-tools --python $(PYTHON_VERSION) --no-python-downloads --clear
	UV_INDEX= UV_INDEX_URL= UV_EXTRA_INDEX_URL= UV_FIND_LINKS= UV_DEFAULT_INDEX= VIRTUAL_ENV=.venv-tools uv pip install --no-config --require-hashes --default-index https://pypi.org/simple -r scripts/requirements-tools.txt
	@echo "tools ready in .venv-tools (ruff, yamllint; .venv-tools/bin, or .venv-tools/Scripts on Windows); make lint finds them automatically"

# Fresh-clone entry point: name every missing host tool (check-setup),
# install the two Python linters (setup-tools, needs uv), then name any
# remaining host tool. The first check-setup is informational only (`|| true`):
# as a prerequisite it failed on every fresh clone (ruff/yamllint missing
# until setup-tools creates them), aborting before the install that fixes it.
# The strict check-setup runs again after the install. Adding setup above the
# check-setup/setup-tools line numbers below would stale the threat-model
# anchors into this file, so it sits after them; `make help` lists it in the
# setup group regardless.
setup:
	@$(MAKE) --no-print-directory check-setup || true
	@if ! command -v uv >/dev/null 2>&1 || [ "`uv --version | cut -d' ' -f2`" != "$(UV_VERSION)" ]; then echo "error: uv $(UV_VERSION) is required before 'make setup-tools' can run; install it first (CONTRIBUTING.md Setup), then re-run 'make setup'" >&2; exit 1; fi; $(MAKE) --no-print-directory setup-tools
	@$(MAKE) --no-print-directory check-setup

# Create .venv (make parity's pefile) at the pinned Python minor and
# reinstall hash-pinned requirements.txt, as setup-tools does for
# .venv-tools. Requires UV_VERSION; check-interpreter first, so a missing
# Python 3.12 is named here instead of by uv. Activate .venv afterward
# (POSIX: .venv/bin/activate, Windows: .venv/Scripts/activate), or put its
# bin on PATH, so check-parity-tools imports pefile. Sits after the
# threat-model anchors for the same reason setup does.
setup-parity: check-interpreter
	@command -v uv >/dev/null 2>&1 || { echo "error: uv $(UV_VERSION) not found on PATH; see CONTRIBUTING.md Setup" >&2; exit 1; }
	@v=`uv --version | cut -d' ' -f2`; [ "$$v" = "$(UV_VERSION)" ] || { echo "error: uv $(UV_VERSION) required, found $$v; the .venv tree is pinned to it (see UV_VERSION); see CONTRIBUTING.md Setup" >&2; exit 1; }
	@if command -v sha256sum >/dev/null 2>&1; then printf '%s  %s\n' "$(REQUIREMENTS_SHA256)" scripts/requirements.txt | sha256sum -c - >/dev/null; elif command -v shasum >/dev/null 2>&1; then printf '%s  %s\n' "$(REQUIREMENTS_SHA256)" scripts/requirements.txt | shasum -a 256 -c - >/dev/null; else echo "error: neither sha256sum nor shasum found on PATH (needed to verify scripts/requirements.txt)" >&2; exit 1; fi || { echo "error: scripts/requirements.txt digest does not match REQUIREMENTS_SHA256; bump it with the pefile pin" >&2; exit 1; }
	UV_INDEX= UV_INDEX_URL= UV_EXTRA_INDEX_URL= UV_FIND_LINKS= UV_DEFAULT_INDEX= uv venv --no-config .venv --python $(PYTHON_VERSION) --no-python-downloads --clear
	UV_INDEX= UV_INDEX_URL= UV_EXTRA_INDEX_URL= UV_FIND_LINKS= UV_DEFAULT_INDEX= VIRTUAL_ENV=.venv uv pip install --no-config --require-hashes --default-index https://pypi.org/simple -r scripts/requirements.txt
	@echo "parity venv ready in .venv (pefile); activate it, then 'make parity'"

# No `git clean`: it would also delete uncommitted work. The global zig
# cache goes too: its path beside ~/.cache/zig is the one `make clean`
# previously left to a contributor to find and remove by hand.
clean:
	rm -rf zig-out .zig-cache .zig-global-cache .venv .venv-tools release scripts/__pycache__ __pycache__ .ruff_cache
	rm -f openmiles-*-win32.zip openmiles-*-win32.zip.sha256

# Per-version export-parity sweep; needs the reference DLLs under references/.
parity: check-parity-tools
	./scripts/check_all_versions.sh

# An unknown target prints the `make help` list instead of make's bare "No
# rule to make target"; exit 2 is make's own code for that. A failed stderr
# write exits 1 (the `help` recipe's map), never the declared 2: the nested
# `help` under `|| true` swallowed both a closed stderr (141) and a full
# one (1), so either read as a clean bad invocation.
.DEFAULT:
	@printf 'error: no target %s\n' "'$(subst ','\'',$(subst \,\\\\,$@))'" >&2 || exit 1
	@echo "run 'make help' for the list." >&2 || exit 1
	@$(MAKE) --no-print-directory help >&2 || exit 1
	@exit 2

help:
	@printf '%s\n' 'Usage: make <target> [VAR=value ...]' '' 'Targets:' '  all        build the library (the default target, same as build)' '  build      build and install the library only (zig build); harnesses compile via '\''zig build harnesses'\''' '  compile-all  compile every artifact in Debug, installing nothing' '  test       run the test suite (zig build test); FILTER=<substr> runs a subset' '  test1      run one filtered test by positional substring (make test1 redbook); MODE=shipped|baseline|v4|sanitize' '  sanitize   run the test suite with the C undefined-behaviour sanitizer (-Dsanitize)' '  test-shipped  run the test suite in the shipped mode (-Doptimize=ReleaseFast)' '  list-tests  print every declared test name, one per line (pick a FILTER substring from it)' '  test-baseline  run the conversion tests at the shipped baseline ISA level' '  test-v4    run the test suite at the pre-5.0 surface (-Dmss-version=4)' '  harnesses  run the native plugin harness in tests/, the one that reaches the dlopen path' '  check      run every Ubuntu CI check (compile-all and test-baseline early): lint, build, compile-all, test, test-shipped, test-v4, test-baseline, check-tests-collected, check-install-set, sanitize, harnesses, cross, cross-targets, check-repro, zig build harnesses, rebuild-native-shipped, verify-artifacts' '  lint       pinned zig fmt, ruff, shellcheck, yamllint, header/vendored/archive parity, workflow shell, pin agreement' '  format     apply zig fmt and ruff format' '  cross      cross-compile the shipped x86-windows DLL' '  cross-targets  cross-compile every other README-claimed target (library only)' '  check-repro  rebuild the shipped DLL (and the native library) from a pristine copy under a different path/TZ/locale and cmp byte for byte' '  parity     diff every -Dmss-version export table against its reference DLL (needs scripts/requirements.txt)' '  setup        fresh-clone setup: check-setup, then setup-tools, then check-setup again (host zig/uv/shellcheck installs stay manual; see CONTRIBUTING.md Setup)' '  setup-tools  create .venv-tools with the pinned ruff/yamllint (needs uv)' '  setup-parity create .venv with pefile for make parity (needs uv)' '  check-setup  name every missing or unpinned contributor tool in one run' '  clean      remove zig-out, .zig-cache, .zig-global-cache, .venv, .venv-tools, release staging, Python and ruff caches and local release archives' '  help       show this message' '' 'Individual checks:' '  check-setup         name every missing or unpinned tool (zig, uv, Python, ruff, yamllint, shellcheck, git, tar, coreutils, objdump, readelf, zip, gh) in one run' '  check-toolchain     assert zig on PATH is the pinned build.zig.zon version' '  check-host-tools    assert pinned shellcheck, ruff, yamllint, a Python 3 interpreter, git at GIT_MIN_VERSION or newer, tar present (GNU at TAR_MIN_VERSION or newer), and sha256sum/shasum present (GNU coreutils at COREUTILS_MIN_VERSION or newer) are installed' '  check-header        assert src/mss.h matches the export table and struct layouts per -Dmss-version' '  check-examples      compile every C snippet in README.md and docs/ against src/mss.h' '  check-versions      assert every -Dmss-version is parity-swept or declared unswept' '  check-release-version  assert .version, the changelog section and footer links, and SBOM.cdx.json agree' '  check-vendored      assert deps/ matches the digests in deps/SHA256SUMS, that each vendored entry names its upstream commit and states the version its own header carries, and that README.md'\''s dependency table agrees with deps/README.md' '  check-sbom          assert SBOM.cdx.json matches the vendored deps and the declared pip pins' '  update-sbom         regenerate SBOM.cdx.json (the write side of check-sbom)' '  check-threat-model  assert every file:line anchor in docs/THREAT_MODEL.md resolves' '  update-threat-model re-anchor stale threat-model references (the write side of check-threat-model)' '  check-config        assert the documented configuration values are the ones the code reads' '  check-release-archive  assert the release archive carries every file deps/SHA256SUMS records and every file the shipped docs link' '  check-workflow-shell  shellcheck every `run:` block in .github as bash' '  check-python        assert ruff on PATH is the pinned version, then lint and format-check' '  check-yaml          assert yamllint on PATH is the pinned version, then lint .github' '  check-tests-collected  assert every test a source declares ran in a test binary' '  check-test-skips    assert every conditional skip site is named in scripts/print_test_skips.sh' '  check-build-modes   assert every timed/run/shipped-compile command selects ReleaseFast or is a named unoptimized use' '  check-install-set   assert the plain native install carries exactly the platform library + include/mss.h' '  compile-all           compile every artifact in Debug, installing nothing' '  check-interpreter   assert the resolved Python is the pinned PYTHON_VERSION minor' '  check-parity-tools  assert pefile is importable (only make parity needs it)' '  check-pins          assert the zig, uv, ruff, yamllint, shellcheck, git-floor, and GNU tar/coreutils-floor pins agree across the tree, no workflow repeats one, the C warning set matches c_flags, and the interpreter meets ruff.toml'\''s floor' '' 'These targets take no arguments, so '\''make check-header --help'\'' is make'\''s own' 'help and the check does not run. The Python gates behind them print their own' 'usage on --help, as '\''python3 scripts/check_header.py --help'\'' ('\''python'\'' where that' 'is the name on PATH; make resolves the same way, via $$PYTHON).' '' 'Exit status: 0 help printed, 1 a write failed, 2 make'\''s own bad invocation' 'or unknown target (its help list goes to stderr).' | cat; rc=$$?; test $$rc -eq 0 -o $$rc -eq 141
