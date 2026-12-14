# OpenMiles threat model

Last reviewed: 2026-12-13. Scope: `mss32.dll` deployed next to a game
executable, the C exports in `src/api/`, the engine in `src/engine/`, the RIB
plugin loader in `src/rib/`, the vendored headers in `deps/`, and the tagged
release workflow `.github/workflows/release.yml` that produces the shipped zip.

This pass (2026-12-13, l1-lane-9) corrected drift since `c992758` and
recorded its post-cut controls: every Darwin target (macOS, iOS, tvOS,
watchOS, visionOS) is refused by `isDarwin()`, not macOS alone
(`build.zig:661 isDarwin`, `build.zig:662 Darwin`), so the bank-path
fold below widens to all Darwin spellings, not only a native macOS
target; a `SOURCE_DATE_EPOCH` past the zip year field (4354819198,
2107-12-31) is refused at the `make`, gate, and shell-rebuild entries
(`Makefile:195 _epoch_over`, `Makefile:197 outside`,
`scripts/gate_common.py:218 epoch`,
`scripts/check_all_versions.sh:119 _epoch_digits`, packager bound at
`scripts/package_release.sh:189 max_epoch`), while a raw `zig build`
still refuses only a non-integer epoch (`build.zig:747 SOURCE_DATE_EPOCH`)
and stamps no zip entry, so no ceiling binds there; GNU tar (>=1.35)
and coreutils (>=9.4) floors bind beside accepted BSD builds and are
inventoried in the SBOM (`Makefile:777 TAR_MIN_VERSION`,
`Makefile:782 COREUTILS_MIN_VERSION`, `scripts/gen_sbom.py:206 TAR_MIN_VERSION`,
`scripts/check_toolchain_pins.py:95 TAR_MIN_VERSION`); the shipped
32-bit x86 targets join `CROSS_TARGETS`, gated in the throwaway-prefix
sweep rather than only the Windows DLL build (`Makefile:492 CROSS_TARGETS`);
a repeated `AIL_schedule_start_sample` arming the mix time already on a
started voice is a no-op, and only a different time restarts it
(`src/api/v9.zig:312 AIL_schedule_start_sample`,
`src/api/v9.zig:327 v9_schedule_time`); a sequence load and a seek seed
every tsf channel's pitch range from the clamped
`MDI_DEFAULT_BEND_RANGE` preference, dropping a predecessor file's
range and never exponentiating an out-of-domain slot to Inf
(`src/root.zig:1504 mdiDefaultBendRange`, `src/root.zig:1505 semitones`,
`src/engine/midi.zig:1980 tsf_channel_set_pitchrange`,
`src/engine/midi.zig:2212 tsf_channel_set_pitchrange`); the MIDI tail
clock advances by the clamped effective rate, not the raw fade ratio
(`src/engine/midi.zig:1729 clock_ms`); the mono downmix floors odd
negative sums instead of truncating toward zero (`src/api/digital.zig:1007 divFloor`);
and multi-word `make test1` filters join every word after the goal
with per-word silent stubs, the filter reaching the recipe quoted
from the environment (`Makefile:242 TEST1_FILTER`). No
`SECURITY.md` claim was contradicted; each control is recorded at its
boundary below.

This pass (2026-12-13, l1) closed the gap since `dde7f81`: concurrent
repeat sample resumes are claimed once, as starts were
(`src/engine/digital.zig:2679 cmpxchgStrong`,
`src/engine/digital.zig:3734 cmpxchgStrong`); a repeat Miles event-system
install or append splices nothing a second time, so the `g_root` walk
cannot cycle (`src/engine/miles_events.zig:995 systemListed`,
`src/engine/miles_events.zig:1003 installSystem`); timer bulk operations
and MIDI-driver close snapshot their capped registries on the stack, with
no heap copy whose failure left an alternate path
(`src/engine/timer.zig:318 snapshotTimers`, `src/root.zig:1842 snapshot_buf`);
a shipped-mode exemption narrowed to the bare or `=true` sanitize spelling
and the whole-value v4 spelling, and single-quoted Python `zig build`
argv lists no longer dodge that gate
(`scripts/check_build_modes.py:99 _UNOPTIMIZED_VERSION_RE`,
`scripts/check_build_modes.py:100 _SANITIZE_RE`,
`scripts/check_build_modes.py:192 _python_argv_lines`); a gate test
declared twice fails collection instead of masking the uncollected copy,
a plain `return;` guard at a test top fails the skip gate instead of
passing unnamed, and the Windows skip report names each Ubuntu-only step
by its timing label, with the POSIX dynlib double-close skip probed by
install path (`scripts/check_test_collection.py:98 duplicate_tests`,
`scripts/check_test_skips.py:581 plain_return_problems`,
`scripts/check_test_skips.py:252 double_close_problems`,
`scripts/check_test_skips.py:195 timing`); every Python gate
accepts a lone trailing `--` as the shell gates do
(`scripts/gate_common.py:536 _GateParser`); `filter_roots.py` refuses
`--notes` without `--targets` (`scripts/filter_roots.py:234 parser.error`);
install-set listings strip the prefix by listing from inside it, not by a
regex over the prefix (`Makefile:616 find`);
`package_release.sh` reads the epoch with GNU `date -d @` before BSD
`date -r`, so a cwd file named like the epoch cannot be stamped instead
(`scripts/package_release.sh:335 stamp`); and the mock-plugin test
install states `ReleaseFast` explicitly (`CONTRIBUTING.md:257 install-harness`).
It also corrected unmitigated threat 2: the snapshot-failure fallback it
named no longer exists, because `unpublishProvider` snapshots by stack
copy (`src/root.zig:840 snapshot_buf`). No `SECURITY.md` claim was
contradicted; the new controls are internal build/test gates and
in-process repeat-call guards, outside its disclosure scope.

This pass (2026-12-13, l9) closed the gap since `d06d1e6`: caller C
strings are bounded at every game-facing entry point, not only attribute
names (`boundedCString` in `src/utils/limits.zig:57 boundedCString`);
concurrent repeat soundfont load/unload and sample start are claimed
once (`src/engine/midi.zig:807 loadSoundfont`,
`src/engine/digital.zig:2549 cmpxchgStrong`); SBOM components key to
upstream `pkg:github` repositories
(`scripts/gen_sbom.py:338 purl`); a raw `zig build` refuses an
invalid `SOURCE_DATE_EPOCH` (`build.zig:747 SOURCE_DATE_EPOCH`); and an
unknown `make` target exits 2 (`Makefile:1058 exit`). No
`SECURITY.md` claim was contradicted; its `AIL_set_error` sentence is
widened to the general caller-string bound.

This pass (2026-12-13, l8) closed the gap since commit `081523e`: the
IMA ADPCM `fact` sample count is no longer trusted to size allocations or
reports, the mixer copies/decodes only the reached source prefix, the
attribute-name entry points read their names through a bounded terminator
search, the SMF sizer returns a typed measured/unmeasurable result, and the
release/gate steering hardening landed in `1b31125`/`e3b6e16`/`f7afe8b` is
recorded. No `SECURITY.md` claim was contradicted by these changes.

This pass (2026-12-13) corrected two false mitigation claims and recorded
controls landed after the 2026-12-12 pass that the model did not name: the
Windows debug stream is capped at 64 MiB of wide units and silent past it,
not uncapped (`src/utils/logger.zig:24 max_debug_stream_units`,
`src/utils/logger.zig:1017 debug_stream_offset`), so `SECURITY.md` no longer
states otherwise; an unset `TMPDIR` uses `/tmp` silently while a set but
unusable, empty, or relative value is reported on stderr and refused before
the game-directory fallback (`src/api/rib.zig:259 TMPDIR`,
`src/api/rib.zig:277 configuredTempDir`), not already at unset; both
`mallocPcmWavOut` twins refuse a payload whose 44-byte WAV header would wrap
or pass the 256 MiB bound before allocating (`src/api/rib.zig:865 mallocPcmWavOut`,
`src/api/digital.zig:1201 mallocPcmWavOut`); a `-Dsanitize` build refuses an
ambient `UBSAN_OPTIONS`/`ASAN_OPTIONS` other than the pinned halt-on-error
spellings and pins them for its children (`build.zig:797 UBSAN_OPTIONS`,
`Makefile:36 UBSAN_OPTIONS`); gate subprocesses drop the uv/pip index
environment beside the C steering set, held by a drift check
(`scripts/check_toolchain_pins.py:1281 gate_index_env_problems`,
`scripts/gate_common.py:245 deterministic_env`); an unpinned resolver
prescription (`uvx`, `pip install`, `wget`) in a copied setup block or
workflow is rejected by the pin gate (`scripts/check_toolchain_pins.py:1473 wget`);
gate failures go to stderr, never as a pass on stdout, and a clustered `-h`
(`-hv`) is a bad invocation, not a help answer
(`scripts/gate_common.py:49 _refuse_as_cli`,
`scripts/gate_common.py:472 startswith`); and the Sequence data source
answers seek-to-zero, cursor, and length for miniaudio instead of failing
them (`src/engine/midi.zig:1755 onSeek`, `src/engine/midi.zig:1777 onGetCursor`,
`src/engine/midi.zig:1791 onGetLength`). Each is recorded at its boundary
below (sections 1, 2, 3, 4, 7, History).

This pass (2026-12-12) re-anchored 78 references drifted by the
orphaned-sample cleanup (`a9c8af0`) with no line-shift residue, and recorded
controls landed after the pass below it that the model did not name:
`AIL_mem_read`/`AIL_mem_prints` refuse a count or string past the 256 MiB
bound whole, as `AIL_mem_write` already did, instead of clamping to the
bound and copying toward it over a short caller buffer
(`src/api/v8.zig:641 max_file_load_bytes`,
`src/api/v8.zig:630 max_file_load_bytes`); a repeat `AIL_lock_channel` by an
owner already holding a channel returns the held channel, so a retried init
cannot claim all 15 lockable channels for one driver
(`src/engine/midi.zig:1006 lockChannel`); orphaning at driver close now
uninits and destroys a sample's reverb/low-pass nodes and deinits a
streaming sample's `StreamSource` while the engine lives, instead of
leaking one node allocation per orphaned sample (`src/engine/digital.zig:388 orphanAtDriverClose`,
`src/engine/digital.zig:410 reverb_node`, `src/engine/digital.zig:429 stream_active`),
and `persistClear` deinits its backing array instead of retaining 512 KiB
at the 65536 ceiling past the clear (`src/engine/miles_events.zig:506 persistClear`,
`src/engine/miles_events.zig:512 g_persists.deinit`); the offline mixer and
`copyLePcm16Owned` name an omitted 16-bit or lying-length ADPCM source in
the log (and `AIL_last_error` for the mixer) instead of reading as silence
from a mix reporting success (`src/api/digital.zig:770 decodeAdpcmSource`,
`src/api/digital.zig:841 AIL_process_digital_audio`,
`src/engine/audio_encoding.zig:85 copyLePcm16Owned`); shellcheck and
contributor setup verification is scoped to its own tarball, so the Zig or
uv check can no longer cover an unverified shellcheck extraction
(`scripts/check_toolchain_pins.py:492 shellcheck_verify_problems`,
`scripts/check_toolchain_pins.py:782 contributing_problems`); filter
attribute names plus `AIL_find_filter` fold Unicode case plus NFC like the
other identity registries (`src/engine/filter.zig:399 eqlFolded`,
`src/api/v7.zig:464 AIL_find_filter`), as do the 3D-sample attribute
dispatchers (the last exact-byte compares, via `attrEql` at
`src/api/3d.zig:14 attrEql`), the DLS preference setters
(`src/api/dls.zig:86 cutoff`), and the builtin-filter name check
(`src/api/v7.zig:475 eqlFolded`); and `AIL_ftoa` retries finite extremes
in scientific form instead of returning an empty string
(`src/api/v8.zig:491 bufPrint`). It also corrected section 4: five
plugin entry points, not four; `RIB_load_application_providers` scans any
game-named directory and was missing from that count (a caller-named
directory scan exported from v5,
`src/api/rib.zig:64 RIB_load_application_providers`,
`src/main.zig:140 RIB_load_application_providers`, bounded by
`boundedPluginString` at `max_path_bytes`
(`src/api/rib.zig:65 boundedPluginString`) and the scan's 256-name ceiling
and final-component check, with no `isSafeProviderLibraryPath` gate on the
directory and no in-function version test beyond its v50 export row), and
`SECURITY.md` names that scan in scope wherever the game points it. Each
is recorded at its boundary below (sections 1, 4, 7, 8, History). No owner
or review cadence is defined in this repository; none is invented here.

This pass (2026-12-12) recorded two controls landed after the pass below
it that the model misstated or did not name: `pathEql` folds Unicode case
plus NFC on macOS as on Windows (default APFS is case-insensitive; a
case-sensitive volume reads two distinct case-differing files as one
identity here, refusing the second load), while non-Windows, non-macOS
targets compare after NFC with case preserved, and every Darwin target
is refused in `build.zig` by `isDarwin()` today, so the fold shapes the Wine host path
and any future native build (`src/utils/fs_compat.zig:165 pathEql`,
`src/utils/textkey.zig:425 eqlNormalized`, `build.zig:661 isDarwin`); and the
shared file-open seam refuses a non-regular path (directory, FIFO, or
device) by pre-open stat and post-open kind check on the handle (and on
the case-resolver retry), so `readWholeFile`, `AIL_file_read`, and
`Sample.loadFromFile` cannot block opening a FIFO or load a directory's
stat length; a symlink to a regular file still opens
(`src/utils/fs_compat.zig:382 openFile`, `src/utils/limits.zig:41 isRegularKind`).
`isRegularKind` now refuses `.unknown` on every target, Windows included:
a junction or other non-surrogate reparse point stats as `.unknown`
there, so the earlier acceptance admitted a junction through the
staged-rename and logger append gates (`src/utils/limits.zig:41 isRegularKind`).
Each is recorded at its boundary below (sections 1, 2, 4, 7). No owner or
review cadence is defined in this repository; none is invented here.

This pass (2026-12-12) recorded controls landed after the pass below
it that the model did not name or misstated: the shared file-open
seam refuses a non-regular path (directory, FIFO, device) by a
pre-open stat and by a post-open kind check on the opened handle, a
symlink to a regular file still opening, so `readWholeFile`,
`AIL_file_read`, and `Sample.loadFromFile` cannot block opening a
FIFO or load a directory's stat length as a file image
(`src/utils/fs_compat.zig:382 openFile`,
`src/utils/limits.zig:41 isRegularKind`, test
`src/utils/fs_compat.zig:695 test`); `isRegularKind` now refuses an
unclassified `.unknown` kind on every target, closing a Windows
junction (a non-surrogate reparse point statting `.unknown`) through
the staged-write and logger append gates it guards, where it was
previously accepted (`src/utils/limits.zig:41 isRegularKind`); and
`pathEql` folds case on macOS as well as Windows (default APFS only:
a case-sensitive APFS volume reads two case-differing files as one
identity here, erring toward refusing a second load of a
same-spelled bank), so the off-Windows case-preserved claim below
holds only off Windows and macOS (`src/utils/fs_compat.zig:165 pathEql`).
Each is recorded at its boundary below (sections 2, 7, History).

This pass (2026-12-12) recorded controls landed after the pass below
it that the model did not name: the ELF fixup refuses a dynamic plugin
image on an architecture with no named `RELATIVE` relocation instead of
loading it half-repaired, writable segments recopied with pointers still
at link-time addresses (`src/utils/dynlib.zig:219 relative_reloc_type`,
`src/utils/dynlib.zig:220 rel_type`); `make setup-parity` creates the
parity venv with the same uv-index clearing, `--no-config`,
`--require-hashes`, and `REQUIREMENTS_SHA256` digest check as
`setup-tools`, so the pefile tree is not installed from ambient index
steering on a manual path (`Makefile:1055 setup-parity`,
`Makefile:1058 REQUIREMENTS_SHA256`, `Makefile:1056 uv`); the installed
test mock plugin states its PE hardening explicitly (ASLR
`linker_dynamicbase`, text read-only `link_z_notext`) like the shipped
library, instead of relying on an LLD default a Zig bump could flip for
that one installed library (`build.zig:1431 linker_dynamicbase`,
`build.zig:1432 link_z_notext`); gate diagnostics spell repo-relative
paths with `/` on Windows (`scripts/gate_common.py:176 rel_display`), so
a finding matches the `file:line` spelling the docs and threat-model
pins use; and a reused sequence handle clears the predecessor file's
bank select and controller shadow on load, a seek past a bank select
updates the reported bank, and `AIL_register_ICA_array` records its
controllers like every other CC entry point (`src/engine/midi.zig:1965 channel_bank`,
`src/engine/midi.zig:2193 channel_bank`, `src/api/midi.zig:478 recordController`).
Each is recorded at its boundary below (sections 1, 4, 7). No owner or
review cadence is defined in this repository; none is invented here.

This pass (2026-12-12) recorded controls landed after the passes below
it that the model did not name or misstated: interface and entry names in
the RIB registry fold Unicode case plus NFC for registration, dedup,
unregister, enumeration, and token lookup, so a decomposed or differently
cased spelling resolves the same registration instead of missing it by byte
equality (`src/api/rib.zig:75 RIB_enumerate_providers`,
`src/api/rib.zig:101 eqlFolded`, `src/rib/provider.zig:375 eqlFolded`);
`AIL_open_soundbank` compares the bank's raw `SoundBankName[4]` field bytes
folded instead of the character-cut read-back, so bytes past the cut are
alphabet, not the cut (`src/api/v8.zig:721 AIL_open_soundbank`,
`src/api/v8.zig:754 nameField`, `src/engine/soundbank.zig:314 nameField`);
the redist directory refuses a path at the `MAX_PATH` unit limit, counting
an astral character as its surrogate pair (260 UTF-16 units, not 260 bytes
or codepoints) (`src/root.zig:1297 redistPathFits`,
`src/root.zig:1283 redist_max_path_units`); the shipped-library linker
hardening is stated explicitly in `build.zig` rather than left to linker
defaults (full RELRO plus `BIND_NOW`, PE `DYNAMIC_BASE`, non-executable
stack text) (`build.zig:1080 link_z_relro`, `build.zig:1081 link_z_lazy`,
`build.zig:1085 linker_dynamicbase`, `build.zig:1091 link_z_notext`);
off Windows and macOS `pathEql` compares after NFC with case preserved, so
an NFD/NFC spelling pair is one path on a case-sensitive filesystem while
differently cased files stay distinct; macOS folds case like Windows
(default APFS), so two case-differing files on a case-sensitive volume
read as one identity and the second load is refused, and every Darwin
target is refused in `build.zig` today (`build.zig:661 isDarwin`)
(`src/utils/fs_compat.zig:165 pathEql`,
`src/utils/textkey.zig:425 eqlNormalized`), and WAV cue marker labels
compare with the folded identity key (`src/api/v8.zig:280 eqlFolded`);
caller allocation exports refuse a claim past the shared 256 MiB load bound
instead of asking `malloc` for GiBs, `AIL_mem_free_lock` takes a null as a
no-op, and `AIL_set_error` bounds an unterminated caller string at the error
buffer (`src/api/memory.zig:17 AIL_mem_alloc_lock`,
`src/api/v9.zig:142 AIL_mem_alloc_lock_info`, `src/api/memory.zig:62 AIL_mem_free_lock`,
`src/api/digital.zig:1092 AIL_set_error`); `AIL_file_size` on the direct
branch refuses a non-regular file (directory, device, FIFO) whose POSIX
stat length a caller would size a buffer from
(`src/root.zig:431 ailFileSize`, `src/root.zig:477 isRegularKind`,
`src/utils/limits.zig:41 isRegularKind`); a group-operation match
collection that fails its heap spill acts on the matches collected so far
and logs, instead of stalling the audio path on allocation failure
(`src/api/v9.zig:420 GroupMatches`, `src/api/v9.zig:418 heap_failed`); and
the build/CI gates fail closed on an unreadable gate input (a missing
export-binary read, a non-UTF-8 export name, a failed UML compile probe, an
unreadable test source, a missing `git merge-base` answer, a failed
unoptimized-step scan) rather than passing on a swallowed error
(`scripts/check_exports.py:105 carries`, `scripts/check_header.py:812 _CompileRun`,
`scripts/check_test_collection.py:77 _read_src`,
`scripts/check_release_version.py:348 _is_ancestor`,
`scripts/check_build_modes.py:262 missing_unoptimized_steps`). Each is
recorded at its boundary below (sections 1, 2, 4, 7).

This pass (2026-12-12) recorded controls landed after the pass below it
that the model did not name, and one false claim it carried: the v7-only
`AIL_sample_stage_attribute*` / `AIL_set_sample_stage_preference*` /
`AIL_enumerate_sample_stage_attributes*` spellings are gated by stage index
(`src/api/v7.zig:1003 isFilterStage`,
`src/api/v7.zig:1006 AIL_sample_stage_attribute_v7`): filter stages 1-8
(`src/api/v7.zig:1001 sp_filter_first`) route to the sample's attached filter,
decoder (0) and merge (9) stages are no-ops (the property spelling reports
not-found). They are not "stored but never invoked" stubs; only in-process
callers reach them, because no exported call attaches a filter
(`AIL_set_sample_filter` is `never_export` at `src/main.zig:866 never_export`),
so an external game caller still reads 0 through them. The pass also records:
`RIB_register_interface` failures now set `AIL_last_error` instead of reading
as success (`src/api/rib.zig:47 setLastErrorFmt`); Windows logger init
failures (env-name conversion, opened-log `stat`) now report on stderr and
keep the build default / console-only rather than reading as unset or
silently dropping. The `OPENMILES_LOG_PATH` conversion failures report on
stderr directly (their own line, not `reportDebugIgnored`, which is the
`OPENMILES_DEBUG` path) and fall back to the default name in the current
directory; the opened-log `stat` failure closes the file and logs
console-only (`src/utils/logger.zig:398 reportDebugIgnored`,
`src/utils/logger.zig:353 stat`); pre-v7 `HMSSENUM` walks seeded with
`MSS_FIRST` (-1) now start at the first entry through the shared
`enumCursorIndex` (`src/root.zig:340 enumCursorIndex`,
`src/root.zig:338 mss_first`) instead of returning an empty walk, matching
the v8 and Miles walks; MIDI prefix/trigger/sequence/event/timbre callbacks
are snapshotted once per render buffer, so a mid-buffer re-registration
takes effect next buffer (`src/engine/midi.zig:1566 prefix_callback_raw`,
`src/engine/midi.zig:1570 timbre_callback_raw`), registration writes those
atomics without `state_mutex`, unlike `setChannelMap`; contributor tool
downloads in `CONTRIBUTING.md` are held to the same transport bar as the
workflows (https-only proto, total `--max-time`, no `-k`/`http://`) by
`download_transport_problems` (`scripts/check_toolchain_pins.py:1438 download_transport_problems`,
`CONTRIBUTING.md:43 curl`); and the dynlib double-close test now opens the
installed mock plugin on POSIX, so it runs on musl targets instead of
skipping on a fixed glibc soname (`src/utils/dynlib.zig:424 test`,
`src/utils/dynlib.zig:439 mock`).

This pass (2026-12-12) recorded three build-boundary controls landed
after the pass below it that the model did not name: ambient tar
steering (`TAR_OPTIONS`, and `GZIP`/`XZ_DEFAULTS`/`XZ_OPT` in tar's
gzip/xz children) is unexported by `make` and unset before workflow
tar extractions, so extraction runs the reviewed flags only
(`Makefile:110 unexport`, `.github/workflows/ci.yml:92 unset`,
`.github/workflows/release.yml:91 unset`), held since to the same
five-copy drift check as the C-steering set; the Linux ELF hardening
gate also rejects a `TEXTREL` dynamic relocation, keeping the text
segment read-only (`Makefile:646 TEXTREL`); and `make check-build-modes`
fails any timed, run, or shipped-compile command that does not select
the shipped `ReleaseFast` mode (or a named unoptimized use), so a
Debug figure cannot read as shipped evidence
(`Makefile:907 check-build-modes`,
`scripts/check_build_modes.py:65 SHIPPED`). Each is recorded at its
boundary below (sections 4, 7). It also removed a false claim from
section 9: no triage priority is documented anywhere in this
repository.

This pass also corrected the "stored but never invoked" claim for the
stage-attribute spellings to match the code above; the other stored-but-
never-invoked setters named in section 1 are unchanged. Each new control is
recorded at its boundary below (sections 1, 3, 4, 7, 9).

The prior pass (2026-12-12) recorded two controls landed after the pass below it
that the model did not name: concurrent `Sample3D.setAutoUpdate` enables claim
one auto-list entry, the repeat check now under `registry_mutex`
(`src/engine/digital.zig:3427 setAutoUpdate`,
`src/engine/digital.zig:3434 auto_update`, concurrent test at
`src/main_test.zig:9212 test`, reached from
`src/api/3d.zig:494 AIL_auto_update_3D_position` and
`src/api/3d.zig:594 AIL_3D_auto_update_position`), and the resolved log
configuration echo names the file as appended to only when this run opened
it, rendered outside the per-record budget so the longest accepted path
still echoes on a logging-off run (`src/utils/logger.zig:566 max_config_echo_bytes`,
`src/utils/logger.zig:591 would`,
`src/utils/logger.zig:657 max_config_echo_bytes`).
Each is recorded at its boundary below (sections 1, 3, 7). It also recorded
Unicode case-plus-NFC identity folding for bank/event names and Windows (and macOS) bank
paths (`src/utils/textkey.zig:338 eqlFolded`,
`src/engine/soundbank.zig:383 eqlFolded`, `src/utils/fs_compat.zig:165 pathEql`),
and the ELF segment read refusing an offset at or past 2^63 instead of the
raw Linux `pread` (`src/utils/dynlib.zig:124 at_sum`), corrected
`SECURITY.md` to match the code (a failed capture stop is reported recording
so the stop retries), and re-anchored the drifted `Sample3D` loader caps.
No owner or review cadence is defined in this repository; none is invented here.

The prior pass (2026-12-12) recorded controls landed after the registry-cap pass
below it: the plugin directory scan stops at 256 retained names
(`src/root.zig:556 max_scanned_plugin_names`, `src/root.zig:583 max_scanned_plugin_names`),
the mixer callback block count saturates before narrowing and a zero
effective rate refuses to seek (`src/engine/digital.zig:1112 total`,
`src/engine/digital.zig:345 effective`), the console log sink is gated off
when logging is off (`src/utils/logger.zig:1049 debug_enabled`), and the CI
artifact upload rebuilds the native library in shipped mode first with
cross-targets installing to a throwaway prefix, never the native path
(`.github/workflows/ci.yml:480 Rebuild`, `Makefile:494 prefix`).

The prior pass (2026-12-12) corrected drift from the controls landed after the
2026-12-11 registry-cap pass and the pass before it: the hardened Windows
plugin load now fails closed with no plain-`LoadLibraryW` fallback (section
4), `AIL_file_size` refuses past-cap files on both branches (section 2),
`Provider.load` refuses a non-regular final component (section 4), ambient
C-steering including the `PKG_CONFIG` family, uv-index, and git-location
environment variables are stripped or refused at the build boundary
(section 4), the resampled mixer count ceilings rather than truncates
(section 7), text copies cut on UTF-8 boundaries (section 1), the v9
pending-enqueue token map capped at 256 live tokens, past which a start
returns its token untracked (sections 1, 7, 8), `OPENMILES_LOG_PATH`
device refusals, the log-drain cap, and the staged-write rename re-check
(sections 1, 3, 7), and a failed capture stop leaving capture recording
rather than reporting stopped (sections 1, 6). Each item is recorded at
its boundary below. No owner or review cadence is defined in this repository;
none is invented here.

The prior pass (2026-12-11) closed the registry-cap drift left by bounding the
live driver, device, and stream handle registries: the caps below now name
drivers, capture devices, Redbook handles, ASI streams, memory streams,
event constructs, and the Miles event-system/cache/persist/label ceilings,
plus miniaudio's `MA_NO_AVX2` exclusion and the repeat-close handle
registry. Each addition is recorded at its boundary below. That pass also
re-verified the built-in ASI stream decoder, the length-less
`AIL_register_ICA_array` grid read, the inert `stream_background`,
`DllMain`, and v8 debug no-op exports, miniaudio's generation and
resource-manager exclusions, and the release PE-hardening asserts.

`make lint` runs `scripts/check_threat_model_refs.py` to verify each
`path:line anchor`. After moving code, run
`scripts/check_threat_model_refs.py --update` (or `make update-threat-model`
under the pinned interpreter) and review its reported line moves before
committing.

OpenMiles runs in an unprivileged, single-user desktop process. It opens no
listening sockets, serves no HTTP or RPC, and has no database, multi-tenant
or remote-admin surface. `src/` references none of `ws2_32`, `winhttp` or
`wininet`. The model covers **game process to DLL**, **file system or game
VFS to DLL**, **environment**, and **deployment artifact** boundaries. The
last includes plugin code loaded and executed from scanned
`.asi`/`.m3d`/`.flt` files and paths passed directly by callers. The shipped
vendored surface is three single-header libraries compiled in
`src/bindings/c_impl.c`: miniaudio (audio decode/playback, wrapped by
`src/engine/digital.zig:2269 loadFromFile`), TinySoundFont (`tsf.h`, via
`tsf_load_memory` at `src/engine/midi.zig:861 tsf_load_memory`), and
TinyMidiLoader (`tml.h`, via `tml_load_memory` at
`src/engine/midi.zig:1883 tml_load_memory`). Miniaudio is built with
`MA_NO_ENCODING` (`src/bindings/c_impl.c:1 MA_NO_ENCODING`),
`MA_NO_GENERATION` (`src/bindings/c_impl.c:2 MA_NO_GENERATION`), and
`MA_NO_RESOURCE_MANAGER`
(`src/bindings/c_impl.c:3 MA_NO_RESOURCE_MANAGER`), and `MA_NO_AVX2`
(`src/bindings/c_impl.c:8 MA_NO_AVX2`), so the encoder,
waveform-generation, resource-manager, and AVX2 paths are not compiled in;
all four defines are set on the translate-C declaration view
(`build.zig:593 tma`). `deps/tsf_tml.h` is a first-party translation unit
including `tsf.h`/`tml.h` for `addTranslateC` (`build.zig:597 ttsf`), and
`deps/windows_stub.h` is compiled only into the C tests
(`tests/test_utils.h:4 windows_stub.h`), not the shipped DLL.
Its built-in MP3/WAV/FLAC decoders are compiled in; Ogg Vorbis is not (no
`stb_vorbis.h` is vendored),
so `.ogg` streams remain with an external `.asi` plugin
(`src/engine/asi.zig:35 Ogg`). `TSF_NO_STDIO` and `TML_NO_STDIO` are defined
(`src/bindings/c_impl.c:12 TSF_NO_STDIO`, `src/bindings/c_impl.c:16 TML_NO_STDIO`),
so the filename loaders in `deps/tsf.h`/`deps/tml.h` are not compiled in
either; only the memory paths above are shipped. No other vendored decoder is shipped.

The repository defines neither a security owner nor a review cadence. A
security owner must set both.

## Risk-ranked summary

| # | Threat | Boundary | Impact | Status |
|---|--------|----------|--------|--------|
| 1 | Untrusted plugin image written to the temp directory and `LoadLibrary`'d | file/env to process | Code execution as the game user | Mitigated: unpredictable name, exclusive create (`src/api/rib.zig:400 randomNameBytes`, `src/api/rib.zig:511 exclusive`); Windows load uses restricted search and fails closed, no fallback (`src/utils/dynlib.zig:397 LoadLibraryExW`) |
| 2 | `.asi`/`.m3d`/`.flt` files in the game directory, or a game-named redist directory, loaded and executed at startup | file to process | Code execution as the game user | Unmitigated by design: the host game's own directory is trusted. See [Deployment](#4-deployment-artifact-boundary) |
| 3 | `RIB_load_provider_library` loads a game-named path as code | game to DLL | Code execution as the game user, from an anchored plugin path a data-controlled string can name | Partial: path gate and already-loaded dedup (`src/utils/path_safety.zig:143 isSafeProviderLibraryPath`, `src/api/rib.zig:655 isSafeProviderLibraryPath`, `src/root.zig:751 findLoadedProviderByPath`); plugin still unsigned; a fresh load is adopted into the application list and refcounted, so repeats dedup and one free does not unload a module another answer still names |
| 3a | `RIB_load_static_provider_library` invokes a caller-supplied `RIB_Main` function pointer as plugin code (`src/api/v7.zig:930 callStaticRibMain`) | game to DLL | Code execution as the game user, from a function pointer a data-controlled call can name; no path gate applies | Partial by ABI: caller is in-process and trusted for memory safety, but bypasses the `RIB_load_provider_library` path gate entirely; adopted as a provider (`src/api/v7.zig:907 RIB_load_static_provider_library`) and then called back like a file-loaded plugin |
| 4 | Plugin image parsed by the ELF fixup on a Linux build with no libc or static musl (`src/utils/dynlib.zig:26 needs_elf_fixup`, `src/utils/dynlib.zig:146 applyElfFixups`) | file to process | Crash, in-process memory corruption | Partial: wrong-class/wrong-endian images refused before any walk (`src/utils/dynlib.zig:181 native_class`, `src/utils/dynlib.zig:186 native_data`); program header table, dynamic-section walk, and `DT_RELA` slots bounded in `u64`/image space (`src/utils/dynlib.zig:88 programHeaderTableFits`, `src/utils/dynlib.zig:229 dyn_entries`); a dynamic image on an arch with no named `RELATIVE` value refused instead of loaded half-repaired (`src/utils/dynlib.zig:219 relative_reloc_type`) |
| 5 | `AIL_WAV_file_write` / `AIL_file_write` create or truncate a game-named path | game to DLL, DLL to disk | Overwrite of any file the game user can write | Partial: oversized length and `isSafeWritePath`-refused names (`..`, forbidden codepoints, DOS-device/NTFS-stream/trailing-dot-or-space basenames, a leading `~`, a UNC path) refused (`src/api/digital.zig:1149 max_file_load_bytes`, `src/api/file.zig:42 max_file_load_bytes`, `src/utils/path_safety.zig:82 isSafeWritePath`), writes staged through an entropy-named neighbour that renames over the destination only when complete, so a failed write stores nothing and leaves any previous file intact, and a non-regular final component (symlink, junction, FIFO, device, directory) refused without following it, by `isRegularKind` (`src/utils/fs_compat.zig:323 writeWholeFile`, `src/utils/limits.zig:41 isRegularKind`); absolute caller path still overwrites, no extension check (`src/api/digital.zig:1132 AIL_WAV_file_write`, `src/api/file.zig:30 AIL_file_write`) |
| 5a | Audio capture device opened and sampled (`AIL_open_input` -> capture `ma_device_init`); `AIL_input_info` returns only a frame count and exposes no PCM accessor | device/OS to process | Microphone audio captured into process memory; no shipped export returns the PCM bytes to a caller, so export-side disclosure is by count only; privacy boundary | Partial: ~1s ring bounds retention (`src/engine/input.zig:33 max_buffer_bytes`, `src/engine/input.zig:146 captureCallback`), at most 16 live devices (`src/engine/input.zig:18 max_open_inputs`); no consent or indicator control in module, OS prompt only. Internal spellings `AIL_input_open`/`AIL_input_close` are never exported (`src/main.zig:866 never_export`); the exported count spelling is also `AIL_get_input_info` |
| 5b | Built-in ASI stream decoder opens a game/plugin-named file by path (`ma_decoder_init_memory`) | file to process | Crash, memory exhaustion in vendored miniaudio decode | Partial: one bounded whole-file read at the shared 256 MiB cap, empty or past-cap refused and a grown/short read refused (`src/engine/asi.zig:67 readWholeFile`, `src/utils/file_io.zig:184 max_file_load_bytes`, `src/utils/file_io.zig:197 sameLengthAfterRead`), at most 256 live streams (`src/engine/asi.zig:30 max_open_asi_streams`); decode delegated to miniaudio (`src/engine/asi.zig:75 ma_decoder_init_memory`). Formats MP3/WAV/FLAC only (`src/engine/asi.zig:33 ASI`); within bound the decoder extent is the allocation, never a header claim |
| 6 | Malformed soundbank / event bytecode (`.BANK`) | file to process | Crash, in-process memory corruption, audio DoS | Partial: bounds chokepoint `src/engine/soundbank.zig:297 rdU32`, step decode bounded in `src/engine/event.zig:512 copyString` |
| 7 | Malformed XMIDI / MIDI sequence | file to process | Crash, memory exhaustion | Partial: saturating cursor arithmetic, fixed loop stack (`src/engine/xmidi.zig:388 xmidiToSmf`, `src/engine/midi.zig:1220 xmidi_loop_stack`), per-buffer jump budget (`src/engine/midi.zig:1099 max_xmidi_jumps_per_buffer`); converted SMF parsed by vendored `tml.h` with no in-tree bounds chokepoint (`src/engine/midi.zig:1883 tml_load_memory`) |
| 8 | Malformed or oversized audio file (MP3/OGG/WAV/FLAC) | file to process | Crash, memory exhaustion | Partial: declared-size caps in `src/engine/audio_detect.zig:23 max_declared_image_size`, whole-file cap in `src/engine/digital.zig:2285 limits.max_file_load_bytes`; decode delegated to miniaudio and TinySoundFont (`src/engine/digital.zig:2269 loadFromFile`); Ogg Vorbis has no decoder compiled in and stays with an external `.asi` plugin (`src/engine/asi.zig:35 Ogg`) |
| 9 | App VFS callback reports an arbitrary file size, or `AIL_file_size` answers past the read cap | game to DLL | Heap exhaustion in the game process; a caller sizing a buffer from a past-cap answer copies past the bound the read refuses | Mitigated: same 256 MiB cap as the direct path (`src/utils/limits.zig:14 max_file_load_bytes`); `AIL_file_size` refuses past-cap on both the VFS and direct branches (`src/root.zig:454 max_file_load_bytes`, `src/root.zig:489 max_file_load_bytes`) |
| 9a | `AIL_enqueue_event_start` tokens held in the pending-enqueue map (`src/api/v9.zig:567 AIL_enqueue_event_start`) | game to DLL | Memory exhaustion in the game process from repeated starts never ended or cancelled | Mitigated: at most 256 live tokens (`src/engine/miles_events.zig:1300 max_pending_enqueues`), past which the token is returned untracked with an error and no entry retained (`src/engine/miles_events.zig:1300 max_pending_enqueues`); entries removed only by end or cancel (`src/engine/miles_events.zig:1292 g_pending_enqueue`), and shutdown clears leftovers (`src/engine/miles_events.zig:1352 clearPendingEnqueues`) |
| 10 | Caller-supplied pointer/length pairs trusted as extent within cap | game to DLL | Read/write of game memory on a bad call within 256 MiB | Partial: oversized lengths refused on most sample/file paths (section 1); extent unprovable in ABI within cap |
| 11 | Debug logging enabled by environment variable | environment to process | Verbose internal logging to disk, paths and asset names disclosed; on Windows also via the debug stream to any local debug listener | Partial: opt-in, 64 MiB caps on both sinks (`src/utils/logger.zig:17 max_log_bytes`, `src/utils/logger.zig:24 max_debug_stream_units`); the stream goes silent at its cap (`src/utils/logger.zig:1017 debug_stream_offset`) |
| 12 | `TMPDIR` (POSIX) redirects the ASI image write; on Windows `GetTempPathW` confines it to the per-user `TEMP` | environment to process | PE image written into an attacker-chosen directory (POSIX) or the per-user temp directory (Windows) | Unmitigated on POSIX (`src/api/rib.zig:257 TMPDIR`); per-user on Windows (`src/api/rib.zig:222 GetTempPathW`). Unset uses `/tmp` silently; a set but empty, relative, or too-long value is reported on stderr and refused (`src/api/rib.zig:277 configuredTempDir`, `src/api/rib.zig:324 reportTempDir`), then the open falls back to `./om_asi_*.dll` in the game directory (`src/api/rib.zig:421 om_asi_`); an accepted `TMPDIR` that is missing or unwritable falls back the same way at create time; an overlong Windows temp path likewise falls back to the game directory (`src/api/rib.zig:201 pathFitsUnitLimit`) |
| 13 | Release zip substituted/stale before reaching users | build to user | Unverifiable DLL installed as trusted component | Mitigated (tagged): provenance before draft publish (`.github/workflows/release.yml:655 provenance`, `.github/workflows/release.yml:677 draft`), and an unpublished draft is deleted on failure or cancellation (`always()` guard at `.github/workflows/release.yml:693 always`); non-tagged builds unattested |

## 1. Game process boundary

Everything crossing this boundary arrives through a C export in `src/api/`. The
host game is in-process and fully trusted for memory safety: these are the ABI
contract, not remote attack vectors.

- Raw pointer plus length pairs: length is trusted as extent (the ABI carries
  no proof), but most paths refuse lengths past the 256 MiB file-load bound
  before slicing: `AIL_file_write` (`src/api/file.zig:42 max_file_load_bytes`),
  `AIL_load_sample_buffer` via `Sample.load`/`loadStreamBuffer`
  (`src/engine/digital.zig:2285 limits.max_file_load_bytes`,
  `src/engine/digital.zig:2366 limits.max_file_load_bytes`),
  `AIL_set_sample_address` via `setAddress`
  (`src/engine/digital.zig:2330 limits.max_file_load_bytes`),
  `AIL_quick_load_mem` (`src/api/quick.zig:113 max_file_load_bytes`;
  `AIL_quick_load_named_mem` at `src/api/quick.zig:135 AIL_quick_load_named_mem`
  forwards to it), `AIL_file_type` (`src/api/file.zig:27 max_file_load_bytes`)
  and `AIL_decompress_ASI` (`src/api/rib.zig:945 max_file_load_bytes`). A
  `size==0`/negative form falls to header-derived detection. The in-memory
  stream family does the same refusal whole (no clamp-and-copy): a count or
  string past the bound in `AIL_mem_read` (`src/api/v8.zig:641 max_file_load_bytes`),
  `AIL_mem_prints` (`src/api/v8.zig:630 max_file_load_bytes`) or
  `AIL_mem_write` (`src/api/v8.zig:668 max_file_load_bytes`) transfers
  nothing (the write also flags its truncated-write error); within the
  bound a lying count still copies toward the valid length only, so a
  short destination remains caller-contract (threat 10).
- Length-less fixed-grid read: `AIL_register_ICA_array`
  (`src/api/midi.zig:466 AIL_register_ICA_array`) has no length argument; the
  16 x 128-byte grid is the contract, so the walk reads exactly 2048 bytes
  (`src/api/midi.zig:476 val`), records it through the controller shadow
  (`src/api/midi.zig:478 recordController`), and forwards each
  non-zero controller byte to TinySoundFont. A smaller caller buffer is an
  out-of-contract read within threat 10; unlike the SysEx scan below it has no
  scan stop to bound a short buffer. In-process caller trust, not a file entry point.
- `AIL_file_read` (`src/api/file.zig:14 AIL_file_read`) returns a whole file
  the caller must `AIL_mem_free_lock`, or writes it into a caller-supplied
  `dest` of unknown size. With `dest` null the VFS read lands in the returned
  `malloc` directly (`src/utils/file_io.zig:112 fileCallbackReadAllMalloc`): one
  allocation, bounded by the 256 MiB cap. A `dest` smaller than the file is
  overrun: the copy is a raw `@memcpy` with no length.
- Game-supplied VFS function pointers installed as globals and called by the
  loader: `AIL_set_file_callbacks` (`src/api/file.zig:70 AIL_set_file_callbacks`)
  and its v9 spelling `AIL_file_callbacks` (`src/api/v9.zig:89 AIL_file_callbacks`),
  which installs the same shared VFS state, so a v9 game's later reads route
  through its callbacks, not disk. `AIL_set_file_async_callbacks`
  (`src/api/file.zig:79 AIL_set_file_async_callbacks`) discards the async
  callback and delegates to the synchronous form, so installed async callbacks
  are invoked synchronously.
- Game-supplied callbacks stored but never invoked: `AIL_set_mem_callbacks`
  (`src/api/memory.zig:78 AIL_set_mem_callbacks`), `AIL_mem_use_malloc`
  (`src/api/memory.zig:70 AIL_mem_use_malloc`). A custom allocator is silently
  ignored; the module allocates from its own heap.
- Game-supplied `[*:0]` strings at every game-facing entry point read
  through `boundedCString` (`src/utils/limits.zig:57 boundedCString`), a
  byte-wise bounded terminator search capped at `max_caller_string_bytes`
  (64 KiB, `src/utils/limits.zig:55 max_caller_string_bytes`) for identity
  strings and `std.fs.max_path_bytes` for paths, in place of the former
  unbounded `std.mem.span` scans; an unterminated or over-long string
  refuses with the entry point's failure value (0 / no-op / not found),
  never a matched name. This covers attribute names
  (`AIL_filter_attribute`/`AIL_set_filter_attribute`
  (`src/api/filter.zig:44 AIL_filter_attribute`), the stream/v7/stage/DLS/3D
  forms and `AIL_find_filter`), filenames and paths, event/sound/bank
  names, and label queries, including the log lines that formatted the
  raw pointer. Within the cap the caller buffer is still trusted (threat
  10); past it the scan no longer runs away. `AIL_DLS_open`'s `libname` is
  bounded the same way at the path cap
  (`src/api/dls.zig:277 bounded_name`), a filename, not an attribute token.
  Plugin-supplied names keep their separate bound
  (`boundedPluginString` in `src/rib/provider.zig:62 boundedPluginString`).
  The remaining `std.mem.span` sites scan only strings this process
  terminates itself: the builtin filter name constant
  (`src/api/v7.zig:478 span`), its own slot list
  (`src/engine/event.zig:1027 span`), and miniaudio's own description
  (`src/utils/ma_result.zig:19 span`); the `src/engine/soundbank.zig`
  sites are test-only. A cue label returns its bounded in-chunk slice
  (`src/api/v8.zig:183 cueLabel`), not a sentinel pointer for a later
  `span`, and the POSIX `OPENMILES_DEBUG`/`OPENMILES_LOG_PATH` reads are
  bounded like `TMPDIR` (`src/utils/logger.zig:484 boundedCString`).
- Path inputs: `AIL_set_redist_directory` (`src/api/digital.zig:69 AIL_set_redist_directory`),
  `AIL_quick_load` (`src/api/quick.zig:80 AIL_quick_load`), `RIB_load_application_providers`
  (`src/api/rib.zig:64 RIB_load_application_providers`).
- `AIL_WAV_file_write` (`src/api/digital.zig:1132 AIL_WAV_file_write`) creates
  or truncates the file at a game-supplied filename, then writes a WAV built
  from a game-supplied `(data, len)` pair
  (`src/api/digital.zig:1185 writeWholeFile`). It is the only export that
  writes audio output to disk, and it overwrites rather than appends, so a
  caller-chosen name replaces whatever was there. Partial guard: oversized
  `len` and any `isSafeWritePath`-refused name (`..`, forbidden codepoints, a
  DOS-device/NTFS-stream/trailing-dot-or-space basename, a leading `~`, or a
  UNC path) are refused (`src/api/digital.zig:1149 max_file_load_bytes`,
  `src/api/digital.zig:1153 isSafeWritePath`, `src/utils/path_safety.zig:82 isSafeWritePath`),
  and a symlink final component is refused without following it, checked
  before staging and again just before the rename over it
  (`src/utils/fs_compat.zig:323 writeWholeFile`); no extension check,
  no prompt, and an absolute or
  other caller-chosen path without `..` still overwrites (staged, so only
  once the write completes). `AIL_file_write`
  (`src/api/file.zig:30 AIL_file_write`) reaches the same staged path for
  arbitrary bytes.

There is no `AIL_open_file`/`AIL_close_file`/`HSFILE` handle API. The file
service surface is `src/api/file.zig`, the v9 spellings
(`src/api/v9.zig:89 AIL_file_callbacks`, `src/api/v9.zig:103 AIL_file_read_info`,
`src/api/v9.zig:111 AIL_file_size_info`); `AIL_file_size_info` forwards to
the capped size core (section 2), `AIL_file_read_info` to the same
uncapped-`dest` write), and the callback VFS in
`src/utils/file_io.zig:39 setFileCallbacks`. Both write exports create or overwrite a
caller-named path: `AIL_WAV_file_write` above and `AIL_file_write`
(`src/api/file.zig:30 AIL_file_write`), which reaches the same staged
path (`src/api/file.zig:54 writeWholeFile`) with no extension allowlist
but the same oversized-`len` and `isSafeWritePath` refusals
(`src/api/file.zig:42 max_file_load_bytes`, `src/api/file.zig:46 isSafeWritePath`).
The temp-image sweep after an `AIL_open_ASI_provider` call also writes to this
boundary: it deletes `om_asi_<16 hex>.dll` names in the target temp (cwd
fallback) directory, chosen by exact-length hex pattern plus a regular-file
kind check (`src/api/rib.zig:431 isTempImageName`, `src/api/rib.zig:375 file`),
so a symlink of that shape is never unlinked through.

Callbacks are a second game-to-DLL-to-game boundary, larger than the four named
above. Stored and later invoked, several on the audio thread:
`AIL_register_EOS_callback` (`src/api/digital.zig:209 AIL_register_EOS_callback`),
`AIL_register_EOB_callback` (`src/api/digital.zig:625 AIL_register_EOB_callback`),
`AIL_register_SOB_callback` (`src/api/digital.zig:629 AIL_register_SOB_callback`),
`AIL_register_mix_callback` (`src/api/v9.zig:291 AIL_register_mix_callback`),
`AIL_set_sample_processor` (`src/api/digital.zig:633 AIL_set_sample_processor`),
`AIL_register_stream_callback` (`src/api/stream.zig:206 AIL_register_stream_callback`),
`AIL_register_beat_callback` (`src/api/midi.zig:425 AIL_register_beat_callback`),
`AIL_register_sequence_callback` (`src/api/midi.zig:170 AIL_register_sequence_callback`),
`AIL_register_event_callback` (`src/api/midi.zig:432 AIL_register_event_callback`),
`AIL_register_prefix_callback` (`src/api/midi.zig:438 AIL_register_prefix_callback`),
`AIL_register_trigger_callback` (`src/api/midi.zig:444 AIL_register_trigger_callback`),
`AIL_register_timbre_callback` (`src/api/midi.zig:451 AIL_register_timbre_callback`),
`AIL_register_3D_EOS_callback` (`src/api/3d.zig:231 AIL_register_3D_EOS_callback`),
and `AIL_register_EOF_callback` (`src/api/stream.zig:368 AIL_register_EOF_callback`),
the stream spelling that swaps the same `eos_callback` slot.

The MIDI prefix, trigger, sequence, event, and timbre callbacks are
snapshotted once per render buffer (`src/engine/midi.zig:1566 prefix_callback_raw`,
`src/engine/midi.zig:1570 timbre_callback_raw`, used at
`src/engine/midi.zig:1600 timbre_raw` and `src/engine/midi.zig:1649 prefix_raw`):
registration writes those atomics without `state_mutex`
(`src/api/midi.zig:441 prefix_callback`, `src/api/midi.zig:454 timbre_callback`),
so that lock alone does not freeze them mid-callback. A callback
re-registered by another thread (or from an earlier callback in the same
buffer) is picked up next buffer, the one-buffer delay already documented
for `beat_callback`; `setChannelMap` does take `state_mutex` (held via
`tryLock` for the whole callback), so channel slots stay frozen.

Stored but never called back: the processor setters `AIL_set_stream_processor`
(`src/api/stream.zig:372 AIL_set_stream_processor`), `AIL_set_digital_driver_processor`
(`src/api/digital.zig:717 AIL_set_digital_driver_processor`), and
`AIL_set_DLS_processor` (`src/api/dls.zig:305 AIL_set_DLS_processor`); no
invocation site reads `sample_processors`, `driver_processors`, or
`dls_processor` outside the setters and their v7 getters.
`AIL_set_async_callbacks` (`src/api/v9.zig:401 AIL_set_async_callbacks`)
discards all seven arguments. `AIL_configure_logging`
(`src/api/v9.zig:79 AIL_configure_logging`) stores its trace callback in
`g_trace_cb` with no invocation site, `AIL_register_falloff_function_callback`
(`src/api/v8.zig:806 AIL_register_falloff_function_callback`) only installs
`falloff_cb`, and `AIL_register_trace_callback`
(`src/api/v8.zig:814 AIL_register_trace_callback`) discards its argument; a
game registering any of these three is not handed the callback the SDK
contract implies. The v7 sample-stage attribute spellings are not in this
group: `AIL_sample_stage_attribute` (`src/api/v7.zig:510 AIL_sample_stage_attribute`)
reads the sample's attached filter (0.0 with none attached),
`AIL_set_sample_stage_preference` (`src/api/v7.zig:521 AIL_set_sample_stage_preference`)
writes it, and the v7 stage-indexed forms gate on the stage
(`src/api/v7.zig:1003 isFilterStage`, `src/api/v7.zig:1006 AIL_sample_stage_attribute_v7`):
filter stages 1-8 (`src/api/v7.zig:1001 sp_filter_first`) route to the
attached filter, decoder (0) and merge (9) stages leave the filter and the
caller's read slot untouched, matching the v8 stage-property spelling's
not-found answer. In-process caller trust (threat 10) still applies, and
no exported call attaches a filter (`AIL_set_sample_filter` is
`never_export`), so an external caller reads 0 through these spellings.
The Miles setters are the same shape: `MilesRegisterRand`
(`src/api/miles.zig:448 MilesRegisterRand`), `MilesSetEventErrorCallback`
(`src/api/miles.zig:449 MilesSetEventErrorCallback`),
`MilesEventSetAuditionFunctions` (`src/api/miles.zig:450 MilesEventSetAuditionFunctions`),
`MilesUseTelemetry` (`src/api/miles.zig:458 MilesUseTelemetry`), and
`MilesUseTmLite` (`src/api/miles.zig:459 MilesUseTmLite`) discard their
argument; `MilesSetBankFunctions` (`src/api/miles.zig:455 MilesSetBankFunctions`)
stores into `stored_bank_functions` (`src/api/miles.zig:451 stored_bank_functions`)
and `MilesGetBankFunctions` (`src/api/miles.zig:452 MilesGetBankFunctions`)
returns it, but no invocation site calls it. Like the invoked callbacks, these are ABI contract, not
attack vectors: the module calls back into the game that loaded it, and a
plugin that has run already holds the game's authority. They are listed for
the boundary count, not as threats. The Miles event registries are the same
shape in miniature: a restart (`MilesStartupEventSystem`, clearing
cache/persist/limits at `src/api/miles.zig:85 cacheClear`) must not inherit a
previous session's saved event names, and clears them on fresh start.

The v9 enqueue builders are live state, not stubs: `AIL_enqueue_event_start`
(`src/api/v9.zig:567 AIL_enqueue_event_start`) records one pending entry per
token (`src/engine/miles_events.zig:1292 g_pending_enqueue`); context and buffer setters
mutate that entry, `AIL_enqueue_event_variablef`
(`src/api/v9.zig:585 AIL_enqueue_event_variablef`) applies the variable to the
resolved event system, and `AIL_enqueue_event_end_named`
(`src/api/v9.zig:576 AIL_enqueue_event_end_named`) removes the entry and
enqueues the named event (`src/engine/miles_events.zig:1115 enqueueParse`), returning its
queued id. The map is capped at 256 live tokens
(`src/engine/miles_events.zig:1300 max_pending_enqueues`): a start past the ceiling returns
its token untracked, with an error set and no entry retained
(`src/engine/miles_events.zig:1300 max_pending_enqueues`), so its builders no-op and its end
enqueues against the root system. Entries leave only on end
(`src/engine/miles_events.zig:1292 g_pending_enqueue`) or cancel
(`src/engine/miles_events.zig:1292 g_pending_enqueue`); a null name also ends the builder
(`src/api/v9.zig:576 AIL_enqueue_event_end_named`), and shutdown clears any
leftovers (`src/engine/miles_events.zig:1352 clearPendingEnqueues`) (section 8). `AIL_minimum_sample_buffer_size`
(`src/api/digital.zig:424 AIL_minimum_sample_buffer_size`) scales with rate
and format (about 46 ms, floored at 2048 bytes) instead of a constant.
The 3D auto-update toggles `AIL_auto_update_3D_position`
(`src/api/3d.zig:494 AIL_auto_update_3D_position`) and
`AIL_3D_auto_update_position` (`src/api/3d.zig:594 AIL_3D_auto_update_position`)
reach `Sample3D.setAutoUpdate` (`src/engine/digital.zig:3427 setAutoUpdate`):
the repeat check runs under `registry_mutex`
(`src/engine/digital.zig:3434 auto_update`), so two concurrent enables claim
one `auto_samples_3d` entry and one count increment, not two appends whose
first slot a later disable would miss; the concurrent-enable test pins one
entry surviving repeated toggles (`src/main_test.zig:9212 test`).
A direct write to the `auto_update` flag bypasses the list and count, so
`serve()` does not advance such a handle; game-thread callers must use the
exports. In-process caller trust (threat 10): the risk is a duplicate entry
outliving a disable and a count that never returns to zero, a
memory/availability shape, not code execution. The same claim now covers
resumes: concurrent `AIL_resume_sample` / `AIL_resume_3D_sample` repeats
each read `is_started=false` on a paused, stopped, fresh, or done voice
(`pause()` clears `is_started`), and both called `ma_sound_start`; the
claim is one CAS in `Sample.resumePlayback`
(`src/engine/digital.zig:2679 cmpxchgStrong`) and `Sample3D.resumePlayback`
(`src/engine/digital.zig:3734 cmpxchgStrong`), the loser falling out, with
a failed or uninitialized start releasing the claim unchanged so a retry
can still start. A repeat Miles event-system install or append is likewise
a no-op when the system is already listed (`systemListed` at
`src/engine/miles_events.zig:995 systemListed`, checked in
`installSystem` at `src/engine/miles_events.zig:1003 installSystem` and
`appendSystem` at `src/engine/miles_events.zig:1014 appendSystem`):
splicing it ahead of itself cycled `g_root`, hanging every walk and
double-freeing at shutdown (test `src/engine/miles_events.zig:1639 test`).

`AIL_sprintf` (`src/bindings/c_impl.c:55 AIL_sprintf`) is a C varargs export with
no buffer-length argument: it formats into a fixed 4096-byte stack buffer and
refuses output that does not fit the documented 4096-byte caller buffer whole
(`src/bindings/c_impl.c:49 AIL_SPRINTF_MAX`), writing nothing past the NUL, so
a long formatted value cannot overrun a documented-size buffer; a caller with
a smaller buffer than documented still overruns on short output, which no
length-less ABI can prevent.
`AIL_debug_printf` (`src/bindings/c_impl.c:51 AIL_debug_printf`) is a no-op in
every build. Both are exported only from MSS 5.0 on (`src/main.zig:947 AIL_sprintf`).
The v8 debug helpers are the same shape: `AIL_debug`
(`src/api/v8.zig:385 AIL_debug`), `AIL_debug_log` (`src/api/v8.zig:386 AIL_debug_log`),
`AIL_indent` (`src/api/v8.zig:528 AIL_indent`), and `AIL_sys_debug`
(`src/api/v8.zig:1163 AIL_sys_debug`) each discard their argument and return
nothing; `MSSDisableThreadLibraryCalls` (`src/api/v8.zig:1235 MSSDisableThreadLibraryCalls`)
likewise discards its module handle. DllMain (`src/main.zig:13 DllMain`) returns
TRUE and does nothing else, so loader calls do not invoke module code at load,
attach, or detach. `AIL_mem_printf` (`src/bindings/c_impl.c:79 AIL_mem_printf`), the third C
varargs export, formats into a 4096-byte stack buffer and appends to the memory
stream; longer output is refused whole, not truncated.

Audio capture is a device boundary: `AIL_open_input`
(`src/api/input.zig:17 AIL_open_input`) opens a capture device, `AIL_set_input_state`
(`src/api/input.zig:38 AIL_set_input_state`) starts or stops it, and
`AIL_input_info` (`src/api/input.zig:50 AIL_input_info`) returns only the
captured frame count: `getInfo` swaps the ring into an internal snapshot and
returns `snapshot.items.len / bytes_per_frame`
(`src/engine/input.zig:185 getInfo`); no export returns the snapshot pointer
or bytes. Start and stop report the state the device actually reached:
`start` stores recording only on a successful device start, and `stop`
stores stopped only on a successful device stop, so a failed stop leaves
capture recording and reported recording, and `AIL_set_input_state` retries
it instead of wedging on its already-in-state no-op
(`src/engine/input.zig:132 stop`). The 5.0g..5.0r spellings
`AIL_input_open`/`AIL_input_close` are internal only
(`never_export` at `src/main.zig:866 never_export`), like
`AIL_open_ASI_provider`.

`AIL_register_timer` (`src/api/timer.zig:6 AIL_register_timer`) spawns a
module-owned thread (`src/engine/timer.zig:156 std.Thread.spawn`) that invokes
a game function pointer on a stack the game does not own. The miniaudio audio
device thread is a second module-owned thread: the capture callback runs on
it (`src/engine/input.zig:56 dataCallback`,
`src/engine/input.zig:146 captureCallback`), as does playback rendering.
Neither is an IPC endpoint, so the "no IPC endpoint" claim in
[Environment boundary](#3-environment-boundary) holds. The Windows debug log
is a third out-of-process sink: every enabled record is also sent through
`OutputDebugStringW` (`src/utils/logger.zig:108 OutputDebugStringW`,
`src/utils/logger.zig:1014 OutputDebugStringW`), readable by any local process
with a debug listener on the session, sanitized and capped at the same
64 MiB of wide units as the on-disk log (`src/utils/logger.zig:24 max_debug_stream_units`). The logger header names the sinks (`src/utils/logger.zig:992 emit`).
`emit` runs on game and audio threads (161 call sites): no record waits on
disk there. Records stage in a bounded 8 KiB buffer, spill past it in order
(bounded at 4 stages + 4 records), and drop, counted once on stderr, only when
the spill is full or the logger lock is contended; either buffer drains at
`deinit` (`src/utils/logger.zig:68 log_stage_bytes`, `src/utils/logger.zig:76 log_spill_bytes`, `src/utils/logger.zig:999 tryLock`, `src/utils/logger.zig:963 spillLocked`). A crash before `deinit` therefore loses staged records the old per-record write would have kept: the residual trade is a thinner trail, not a stalled render. Error-string copies cut on a UTF-8 boundary, never mid-sequence (`src/utils/logger.zig:268 scrubErrorCopy`), and the debug-stream sink falls back to the valid prefix plus a truncation marker (`src/utils/logger.zig:1029 utf8PrefixValid`), so a multi-byte character at a buffer edge cannot emit invalid UTF-8. The console copy is gated on logging being enabled (`src/utils/logger.zig:1049 debug_enabled`), except when no file sink exists at all (`log_file == null`, the pre-init direct-emit case), so a staged record with logging off cannot flood stderr; the Windows debug-stream sink is not gated this way.

Live MIDI sends are a game-to-DLL boundary the file tables do not cover:
`AIL_send_channel_voice_message` (`src/api/midi.zig:323 AIL_send_channel_voice_message`)
forwards caller status/data bytes to TinySoundFont (masking the data bytes to
7 bits at `src/api/midi.zig:336 b1`), and `AIL_send_sysex_message`
(`src/api/midi.zig:368 AIL_send_sysex_message`) scans a length-less buffer
capped at 512 bytes (`src/api/midi.zig:375 i`) for a GM/GS/XG reset. Both are
in-process caller trust (threat 10); the length-less SysEx scan is a
section 2 pointer shape with a hard stop, not a file entry point.
The ICA grid read (section 1) is the same trust class with no scan stop: a caller
buffer shorter than 2048 bytes is read past, and its bytes go straight to
TinySoundFont as controller values. It needs in-process caller misuse, so it
stays threat 10, but a new length-less export should copy the SysEx hard stop
shape rather than the fixed-grid shape.
`MilesAsyncStartup`/`MilesAsyncFileRead` and siblings are no-op stubs
(`src/api/miles.zig:466 MilesAsyncStartup`, `src/api/miles.zig:472 MilesAsyncFileRead`
returns 0 for every request), so the v9 async file surface reads nothing and
spawns no thread; a future port reopens it.

## 2. File system to process

Data files opened by the game and handed to the DLL: the inputs a hostile file,
download, or mod pack reaches.

| Input | Entry point | Notes |
|-------|-------------|-------|
| Audio file | `AIL_open_stream` / `AIL_quick_load` / `AIL_quick_load_and_play` -> `Sample.loadFromFile` (`src/engine/digital.zig:2269 loadFromFile`) | Rejects zero length and anything above the shared 256 MiB cap (`src/engine/digital.zig:2285 limits.max_file_load_bytes`), then allocates the whole file. That check covers the direct-filesystem branch only: with a VFS installed, the same three entry points read through `fileCallbackReadAll` (`src/utils/file_io.zig:97 fileCallbackReadAll`), capped there (`src/utils/file_io.zig:87 max_file_load_bytes`). The shared open seam underneath both direct branches refuses a non-regular path (directory, FIFO, device) by pre-open stat and by post-open kind check on the opened handle, a symlink to a regular file still opening, so a FIFO cannot block the caller thread and a directory's stat length cannot load as a file image (`src/utils/fs_compat.zig:382 openFile`, at `src/utils/file_io.zig:168 openFile` and `src/engine/digital.zig:2273 openFile`; test `src/utils/fs_compat.zig:695 test`). |
| File size query | `AIL_file_size` (`src/api/file.zig:17 AIL_file_size`) -> `ailFileSize` (`src/root.zig:431 ailFileSize`) | Refuses empty and past-256-MiB files on both branches: the VFS branch (`src/root.zig:454 max_file_load_bytes`) and the direct branch (`src/root.zig:489 max_file_load_bytes`), returning 0 with an oversized-file error. The direct branch also refuses a non-regular file (directory, device, FIFO) whose POSIX stat length a caller would size a buffer from (`src/root.zig:431 ailFileSize`, `src/root.zig:477 isRegularKind`, `src/utils/limits.zig:41 isRegularKind`). `isRegularKind` accepts only a proven `.file` kind everywhere: an unclassified `.unknown` (a Windows junction or other non-surrogate reparse point) is refused, not accepted as where std.Io cannot classify. A caller sizing a buffer from the answer therefore stays within the bound the read enforces. The v9 `AIL_file_size_info` spelling forwards to the same core. |
| Audio in memory | `Sample.load` (`src/engine/digital.zig:2316 load`) | A positive caller length past the 256 MiB cap is refused before slicing (`src/engine/digital.zig:2285 limits.max_file_load_bytes`); within cap it is trusted as extent. The cap is repeated inside `Sample.loadFromMemory` and `Sample.loadFromOwnedMemory` (and both `Sample3D` forms) before any copy it sizes (`src/engine/digital.zig:2232 limits.max_file_load_bytes`, `src/engine/digital.zig:2077 limits.max_file_load_bytes`, `src/engine/digital.zig:3571 limits.max_file_load_bytes`, `src/engine/digital.zig:3548 limits.max_file_load_bytes`), so a caller that slices first still hits it. A zero or negative length falls to `loadFromUnownedMemoryUnknownSize`, which derives a bounded image from the header; on that bounded-pointer path the WAV source-format hint is parsed in place from the capped head, never copied whole from a header-declared extent the allocation may not back (`src/engine/digital.zig:2215 wavSourceFormat`, guard-page test `src/main_test.zig:4531 test`). `AIL_set_sample_file` passes -1 there; `AIL_set_named_sample_file` (`src/api/digital.zig:142 AIL_set_named_sample_file`) reaches `load`/`setAddress` with caller size. |
| Audio in memory, via the ABI | `AIL_set_sample_file` (`src/api/digital.zig:295 AIL_set_sample_file`), `AIL_allocate_file_sample` (`src/api/digital.zig:443 AIL_allocate_file_sample`) | The `Sample.load` row above reached from a bare pointer. `AIL_allocate_file_sample` takes its length from `detectAudioSize`, so a lying header sets the slice end; `AIL_set_sample_file` passes a negative length and lands on the unknown-size path. Neither takes a file name, so neither is reachable from a data file. |
| XMIDI / MIDI | `AIL_init_sequence` -> `xmidiToSmf` (`src/engine/xmidi.zig:388 xmidiToSmf`) | Declared extents clamped to the buffer with saturating arithmetic; VLQ value saturates past 4 bytes and later continuation bytes are consumed without shifting in, keeping the cursor aligned (`src/engine/xmidi.zig:114 bytes_read`); FOR/NEXT loop stack fixed at 8 with a depth check (`src/engine/midi.zig:1219 xmidi_loop_depth`); converted-SMF byte and event counts capped at the shared 256 MiB bound (`src/engine/xmidi.zig:100 max_converted_image_bytes`, `src/engine/xmidi.zig:240 max_events_in_conversion`). `Sequence.load` refuses a non-positive or past-256-MiB caller length before slicing (`src/engine/midi.zig:2291 limits.max_file_load_bytes`). The converted SMF is then parsed by vendored `tml.h` (`src/engine/midi.zig:1892 tml_load_memory`); like miniaudio and TinySoundFont it has no bounds chokepoint in this tree, so a malformed SMF that survives conversion reaches vendored code directly. |
| BANK soundbank | `AIL_open_soundbank` (`src/api/v8.zig:721 AIL_open_soundbank`), `AIL_open_soundbank_v8` (`src/api/v8.zig:1220 AIL_open_soundbank_v8`), `MilesAddSoundBank` (`src/api/miles.zig:498 MilesAddSoundBank`) -> `loadFromMemory` (`src/engine/soundbank.zig:644 loadFromMemory`) | Tag and version validated before any allocation; every offset read goes through the bounds-checked `rdU32` (`src/engine/soundbank.zig:297 rdU32`); metadata NUL-terminated by an allocated sentinel. `meta_size` is checked after a path dupe and a registry reserve (`src/engine/soundbank.zig:652 dupeResolvedPathZ`, `src/engine/soundbank.zig:60 registryReserve`), so not before the first allocation; both are sized by the caller's path, not file content. The registry lookup folds separator, Unicode case, and NFC on Windows and macOS (`src/utils/fs_compat.zig:165 pathEql`, used at `src/engine/soundbank.zig:97 pathEql`), so an alternate spelling dedups there; off Windows and macOS it compares after NFC with case preserved (`src/utils/fs_compat.zig:165 pathEql`, `src/utils/textkey.zig:425 eqlNormalized`), so an NFD/NFC pair is one path while differently cased files stay distinct. On macOS the case fold assumes default (case-insensitive) APFS: a case-sensitive volume's two case-differing files read as one identity and the second load is refused; a native macOS target is refused in `build.zig` today (`build.zig:661 isDarwin`), so the fold shapes the Wine host path and any future native build. Bank entry names fold the same way in both index and scan (`src/engine/soundbank.zig:383 eqlFolded`). The `AIL_open_soundbank` name check compares the raw `SoundBankName[4]` field bytes folded (`src/api/v8.zig:754 nameField`, `src/api/v8.zig:760 folded_match`, `src/engine/soundbank.zig:314 nameField`), not the character-cut read-back, so a decomposed caller spelling opens the bank whose field is precomposed (and vice versa) where bytes past the character-cut are alphabet, not the cut. |
| Bank asset path | `AIL_sound_asset_info` (`src/api/v9.zig:214 AIL_sound_asset_info`) -> `soundAssetInfo` (`src/engine/soundbank.zig:587 soundAssetInfo`) | Writes `*<bank file name><sound file name>`, two names from the bank file, into a caller buffer the ABI passes no size for. The module bounds it: a pair over `max_asset_path_bytes` is reported unresolved and nothing is written (`src/engine/soundbank.zig:239 max_asset_path_bytes`). `AIL_sound_asset_filename` (`src/api/v8.zig:1143 AIL_sound_asset_filename`) is a no-op stub. |
| Event bytecode | `AIL_next_event_step` (`src/api/v8.zig:702 AIL_next_event_step`) -> `nextStep` (`src/engine/event.zig:696 nextStep`) | Step type range-checked before the enum conversion, header chain depth-limited, string copies refuse to pass `wlimit` (`src/engine/event.zig:512 copyString`). |
| DLS container | `AIL_extract_DLS` / `AIL_find_DLS` / `AIL_list_DLS` / `AIL_merge_DLS_with_XMI` / `AIL_filter_DLS_with_XMI` (`src/api/dls.zig:111 AIL_filter_DLS_with_XMI`) | Pointer images capped at 256 MiB (`src/engine/dls_container.zig:89 max_ptr_image_size`); merged image size checked with `std.math.add`. `AIL_list_DLS` takes a pointer with no length and derives one from the header, so a lying RIFF size could drive a scan past the caller's buffer; only a 64 KiB prefix of the declared image is dereferenced (`src/api/dls.zig:429 list_dls_scan_limit`, `src/api/dls.zig:431 AIL_list_DLS`). The `cmemdup` paths read up to the declared 256 MiB from a bare pointer. |
| DLS / SF2 soundfont load | `AIL_DLS_load_file` (`src/api/dls.zig:23 AIL_DLS_load_file`), `AIL_DLS_load_memory` (`src/api/dls.zig:142 AIL_DLS_load_memory`) | VFS read capped by the shared 256 MiB cap; the memory form takes a declared size and rejects only what exceeds `maxInt(c_int)`. Before either reaches TinySoundFont, `validateSf2Hydra` (`src/engine/midi.zig:509 validateSf2Hydra`) requires every hydra index tsf dereferences to name a record inside its table in ascending order, including the GenSampleID sample index tsf does not bound-check, and every sample header's start/end and loop points to lie inside the first `smpl` chunk (signed Start/End/StartLoop/EndLoop address offsets bounded to the same length), since tsf trusts those extents at render time; the parse itself stays delegated to TinySoundFont. |
| WAV cue markers | `AIL_WAV_marker_count` (`src/api/v8.zig:238 AIL_WAV_marker_count`), `AIL_WAV_marker_by_index` (`src/api/v8.zig:247 AIL_WAV_marker_by_index`), `AIL_WAV_marker_by_name` (`src/api/v8.zig:259 AIL_WAV_marker_by_name`) | Full RIFF chunk walk over a length-less image, bounded by the 256 MiB declared-size cap, not the caller's buffer. Labels compare with the folded identity key, so a decomposed or differently cased query answers the same marker (`src/api/v8.zig:280 eqlFolded`). |
| WAV header | `AIL_WAV_info` (`src/api/digital.zig:1119 AIL_WAV_info`) -> `wavInfoBounded` (`src/engine/audio_detect.zig:294 wavInfoBounded`) | Also a length-less pointer; passes the declared-image ceiling explicitly rather than inheriting it, so a lying RIFF size stops at 256 MiB (`src/api/digital.zig:1127 max_declared_image_size`). |
| Event string enqueue | `MilesEnqueueEvent` (`src/api/miles.zig:171 MilesEnqueueEvent`), `MilesEnqueueEventByName` (`src/api/miles.zig:180 MilesEnqueueEventByName`), `MilesStartSoundInstance` (`src/api/miles.zig:207 MilesStartSoundInstance`) | Separate from `AIL_next_event_step`; reaches the same event decoder. Covered by the Miles fuzz harness (`src/fuzz_native_test.zig:1681 test`). |
| SMF conversion and listing | `AIL_MIDI_to_XMI` (`src/api/midi.zig:206 AIL_MIDI_to_XMI`), `AIL_list_MIDI` (`src/api/midi.zig:235 AIL_list_MIDI`) | `AIL_list_MIDI` has a 14-byte header floor and refuses a `midi_size` past the shared bound before slicing (`src/api/midi.zig:245 max_file_load_bytes`); `AIL_MIDI_to_XMI` sizes its output from the caller's input length, capped at the shared bound (`src/api/midi.zig:218 max_file_load_bytes`). |
| File type sniffing | `AIL_file_type` (`src/api/file.zig:20 AIL_file_type`), `AIL_file_type_named` (`src/api/v8.zig:448 AIL_file_type_named`) -> `detectFileType` (`src/engine/audio_detect.zig:180 detectFileType`) | Walks WAV/AIFF/MIDI/MP3/OGG/FLAC headers of a caller buffer. The SMF sizer `AIL_init_sequence` reaches (`src/api/midi.zig:58 detectMidiSize`) returns the typed `MidiSize` (`src/engine/audio_detect.zig:105 MidiSize`): `.sized` is a measured extent (even exactly the 16 MiB sentinel, `src/engine/audio_detect.zig:16 streaming_sentinel_size`, now accepted where the flat-`usize` sentinel refused it), `.unmeasurable` carries no length and `AIL_init_sequence` refuses it. The bound is the 16 MiB sentinel, not the 256 MiB declared-image cap of the DLS pointer path. |
| Handle-named stream | `AIL_open_stream` (`src/api/stream.zig:30 AIL_open_stream`) -> `handleFromStreamName` (`src/api/stream.zig:143 handleFromStreamName`), `readRiffFromHandle` (`src/api/stream.zig:168 readRiffFromHandle`) | A filename of two or four backslashes plus decimal is parsed as a raw Win32 handle integer and `ReadFile`d from its current position; the handle stays the caller's. Refused unless `GetFileType` reports a disk file, so a pipe/console/device handle is not consumed as RIFF bytes. Bounded only by the RIFF body check (`src/api/stream.zig:173 BadRiffSize`, 256 MiB). A handle-shaped name never reaches the filesystem branch. |
| ASI stream file open | Built-in ASI stream open (`src/engine/asi.zig:101 openmiles_ASI_stream_open`) -> `ASI_Stream_Impl.open` (`src/engine/asi.zig:54 open`) -> `ma_decoder_init_memory` (`src/engine/asi.zig:75 ma_decoder_init_memory`) | The startup provider publishes "ASI stream open" as a RIB function token (`src/engine/asi.zig:168 ASI`), so a game or plugin holding that interface opens streamed (not whole-file) decode by path. Unlike the whole-file loaders it stats first and refuses an empty file or one past the shared 256 MiB cap (`src/engine/asi.zig:67 readWholeFile`) before miniaudio opens it; within cap the decoder trusts the file. Advertised input types are `.mp3`/`.wav`/`.flac` only (token at `src/engine/asi.zig:173 Input`); `.ogg` has no decoder compiled in. |
| In-memory decompress | `AIL_decompress_ASI` (`src/api/rib.zig:934 AIL_decompress_ASI`) -> `ma_decoder_init_memory` (`src/api/rib.zig:943 ma_decoder_init_memory`) | Length-carrying image decoded by vendored miniaudio to PCM WAV. Decoded output in `all_pcm` (`src/api/rib.zig:966 all_pcm`) is capped at the shared 256 MiB bound, so a small compressed image cannot expand without limit; the decoder length-hint reservation is capped at the same bound (`src/api/rib.zig:978 hint`). Same hint cap, at half the bound, on the `decodeWavToPcm` path (`src/engine/audio_encoding.zig:428 hint`). |
| ADPCM / ASI compress and decompress | `AIL_compress_ADPCM` (`src/api/digital.zig:1226 AIL_compress_ADPCM`), `AIL_decompress_ADPCM` (`src/api/digital.zig:1295 AIL_decompress_ADPCM`), `AIL_compress_ASI` (`src/api/rib.zig:893 AIL_compress_ASI`), `AIL_decompress_ASI` output (`src/api/rib.zig:1043 mallocPcmWavOut`) | All three cap the declared source at 256 MiB before reading (`src/api/digital.zig:1235 max_file_load_bytes`, `src/api/digital.zig:1314 max_file_load_bytes`, `src/api/rib.zig:900 max_file_load_bytes`); `AIL_decompress_ADPCM` also caps the samples-derived output. The IMA `fact` sample count is header-controlled at every caller: `wavInfoBounded` clamps it to the block-derived maximum (`src/engine/audio_detect.zig:392 derived_max`, applied at `src/engine/audio_detect.zig:404 samples`), `wrapAdpcmInWav` refuses a total the blocks cannot hold (`src/engine/audio_encoding.zig:131 max_total`, `src/engine/audio_encoding.zig:132 max_total`), and `AIL_decompress_ADPCM` never zero-extends past the decoded frames (`src/api/digital.zig:1352 target_bytes` clamped by `decoded.len`), so a lying count sizes neither the wrap header nor the output. The mixer source path decodes/copies only the reached prefix (`src/api/digital.zig:761 reachedFrames`, decode frame-limited at `src/engine/audio_encoding.zig:411 decodeWavToPcmFrameLimit`). Both WAV-output twins refuse a payload whose 44-byte header would wrap `u32` or pass the 256 MiB bound before allocating (`src/api/digital.zig:1201 mallocPcmWavOut`, `src/api/rib.zig:865 mallocPcmWavOut`), so neither copy can wrap into an undersized `malloc` in ReleaseFast or truncate `outsize`. `AIL_compress_DLS` (`src/api/dls.zig:315 AIL_compress_DLS`) always fails and reads nothing. |
| Legacy stream open | `AIL_open_stream_ex` (`src/api/stream.zig:13 AIL_open_stream_ex`) | v3-only spelling (in `never_export` at `src/main.zig:887 AIL_open_stream_ex`); forwards to `AIL_open_stream`, so same caps as the Audio file row. `AIL_open_stream_by_sample` is likewise never exported and is a null stub. |
| Redbook (CD) device | `AIL_redbook_open` (`src/api/redbook.zig:6 AIL_redbook_open`), `AIL_redbook_eject` (`src/api/redbook.zig:57 AIL_redbook_eject`) | Software emulation only: no drive is opened, `AIL_redbook_tracks` is always 0 (`src/api/redbook.zig:52 AIL_redbook_tracks`), eject/retract are no-ops. No file, device, or network surface; the `drive` index is only logged. Handle count capped at 16 (`src/engine/redbook.zig:19 max_open_redbooks`). |
| MP3 frame walk | `AIL_inspect_MP3` (`src/api/v7.zig:884 AIL_inspect_MP3`), `AIL_enumerate_MP3_frames` (`src/api/v7.zig:903 AIL_enumerate_MP3_frames`) | Frame walk bounded by image, not frame count (`src/engine/mp3.zig:190 enumerateFrames`). |
| Provider/filter/3D enumeration walks | `RIB_enumerate_providers` (`src/api/rib.zig:75 RIB_enumerate_providers`), `AIL_enumerate_filters` (`src/api/filter.zig:62 AIL_enumerate_filters`), `AIL_enumerate_3D_providers` (`src/api/3d.zig:19 AIL_enumerate_3D_providers`), `RIB_enumerate_interface` (`src/api/rib.zig:704 RIB_enumerate_interface`) | Pre-v7 callers seed `next` with `MSS_FIRST` (-1); the shared `enumCursorIndex` (`src/root.zig:340 enumCursorIndex`, sentinel `src/root.zig:338 mss_first`) maps it to index 0 so the walk starts instead of ending empty. A cursor past the table end still ends the walk (`idx < len` checked before indexing in each walk); a caller-supplied cursor is never trusted as a pointer into module tables beyond that index check. |

Amplification and quotas: the module has no rate limit, process quota, or
frame-count cap; the per-allocation caps here and in section 7 are the only
bounds, and whole-file reads scale with the input. The 256 MiB cap is per
allocation, not per process. `AIL_merge_DLS_with_XMI` sums two capped images
but refuses a merged size past the bound, so its single `malloc`
(`src/api/dls.zig:522 std.math.add`, `src/api/dls.zig:535 std.c.malloc`) stays
within it; `AIL_file_read` holds one copy of the file at a time
(`src/utils/file_io.zig:112 fileCallbackReadAllMalloc`). The one amplifying
reservation, the XMIDI event list, is capped rather than sized from the chunk:
`ensureTotalCapacity` takes `@min(evnt.len / 2, max_preallocated_events)`
(`src/engine/xmidi.zig:231 ensureTotalCapacity`) against a 64K-event ceiling
(`src/engine/xmidi.zig:93 max_preallocated_events`), and the list grows on
demand past it. Mixer buses are one caller-loop registry count-capped per
driver: 64 buses (`src/engine/digital.zig:884 max_mixer_buses`), enforced in
`allocateBus` (`src/engine/digital.zig:884 max_mixer_buses`); with no per-bus
release, only `freeAllBusses` (`src/engine/digital.zig:1199 freeAllBusses`),
the cap is what bounds the node graph against an allocate loop. The 256 MiB
bounds are single-sourced from `limits.max_file_load_bytes`
(`src/utils/limits.zig:14 max_file_load_bytes`): the declared-image
(`src/engine/audio_detect.zig:23 max_declared_image_size`), pointer-image
(`src/engine/dls_container.zig:89 max_ptr_image_size`), and converted-SMF
(`src/engine/xmidi.zig:100 max_converted_image_bytes`) caps derive from it, and
a comptime assert holds declared-image equal to it
(`src/root.zig:175 max_declared_image_size`), so they cannot drift apart
silently.

## 3. Environment boundary

Four environment names are read from the process environment, with no
validated config file: `OPENMILES_DEBUG` and `OPENMILES_LOG_PATH` everywhere,
`TMPDIR` on POSIX only, and `TMP`/`TEMP` on Windows only through `GetTempPathW`
(which falls back to the system profile directory). `TMPDIR` and `TMP`/`TEMP`
are never read on the same platform. Each configured value is checked before
use, and a rejected one is reported on stderr with the reason; the Windows temp
path is the platform call's own result, checked for length and UTF-8
convertibility at `src/api/rib.zig:222 GetTempPathW`.

- Windows env-name conversion failures keep the build default and are
  reported on stderr (`src/utils/logger.zig:398 reportDebugIgnored`): an
  `OPENMILES_LOG_PATH` the platform call cannot convert no longer reads as
  unset (the default `openmiles.log` in the current directory is used and
  the refusal is named), and an opened log that cannot be stat-verified is
  closed and logged console-only with the reason on stderr
  (`src/utils/logger.zig:353 stat`, `src/utils/logger.zig:328 stat` for the pre-open stat, which returns
  null and leaves the process console-only). The echo below states the
  resolved sink; these init reports are separate direct stderr lines.
- `OPENMILES_DEBUG` (`src/utils/logger.zig:430 GetEnvironmentVariableW`):
  enables verbose logging, capped at 64 MiB (`src/utils/logger.zig:17 max_log_bytes`).
  Debug builds enable it by default (`src/utils/logger.zig:96 builtin.mode`),
  so a debug build in a shared directory discloses asset names, file paths, and
  internal state to any local user who can read the file. A value outside the
  documented set is refused, not read as off, so a typo cannot silently
  suppress the only trace a failure leaves (`src/utils/logger.zig:122 parseDebugFlag`).
- `OPENMILES_LOG_PATH` (`src/utils/logger.zig:453 GetEnvironmentVariableW`):
  chooses the debug log file. Surrounding whitespace is trimmed before use,
  as for `OPENMILES_DEBUG` and `TMPDIR`. Unset, empty (after trimming), or
  1024 bytes or longer keeps `openmiles.log` in the current directory. A
  value naming a device is
  refused lexically, before any open, and keeps the default: a DOS/Windows
  device stem (`CON`, `PRN`, `AUX`, `NUL`, `CLOCK$`, `COM1`-`COM9`,
  `LPT1`-`LPT9`) or a `/dev` node (`null`, `zero`, `full`, `stdout`,
  `stderr`, `stdin`, `tty`, `console`, `ptmx`, `random`, `urandom`,
  `ttyN`, `pts/`/`fd/` trees), because an open of a FIFO can block the
  caller and an open of a null device silently discards the only trace a
  failure leaves (`src/utils/logger.zig:180 isDeviceLogPath`,
  applied at `src/utils/logger.zig:241 isDeviceLogPath`). Otherwise any
  regular path the process can write is followed, so the log can live
  outside a shared game directory. A
  freshly created log is owner-only (0600, not the umask default; Windows uses
  the default file permissions), and an existing file keeps its permissions
  (`src/utils/logger.zig:292 log_file_permissions`). A pre-planted symlink or
  non-regular file at that path is refused without following it, and the
  opened handle is re-checked by inode, so a failure leaves the process
  console-only (`src/utils/logger.zig:306 openLog`); the kind check refuses
  `.unknown` on every target, so a Windows junction at that path is refused
  here too (`src/utils/limits.zig:41 isRegularKind`, checked at
  `src/utils/logger.zig:318 isRegularKind`).
- `TMPDIR` (`src/api/rib.zig:257 TMPDIR`): the non-Windows directory the
  in-memory ASI image is written to. Any process that can set the game's
  environment chooses where a PE image is written and loaded from. Surrounding
  whitespace is trimmed before use, as for `OPENMILES_DEBUG`; an empty (after
  trimming), too long, or relative `TMPDIR` is refused and reported once on
  stderr (`src/api/rib.zig:277 configuredTempDir`,
  `src/api/rib.zig:324 reportTempDir`), and an accepted one that is missing
  or unwritable falls back at create time to the cwd-relative
  `./om_asi_*.dll` form (`src/api/rib.zig:421 om_asi_`), i.e. the game
  directory. Unset uses `/tmp` silently (no report: nothing was
  misconfigured). Unmitigated.
- `GetTempPathW` (`src/api/rib.zig:222 GetTempPathW`): on Windows `TEMP` is
  per-user, so the write is confined to the user's profile. A directory leaving
  no room for the file name under `MAX_PATH` (decided by the long-path opt-in,
  not the process) falls back to the game directory instead of failing the load
  (`src/api/rib.zig:201 pathFitsUnitLimit`). Every fallback to the game
  directory from a resolved directory (absent, too full for the name, or
  unwritable) is reported on stderr (`src/api/rib.zig:324 reportTempDir`), not only the
  debug log, so whoever runs the game sees the choice the environment made.
- No registry, no network configuration, no service installation, no scheduled
  job, no IPC endpoint. The only out-of-process sinks are the debug log file,
  stderr, and the Windows debug stream (section 1); none accepts input.

A run that exports `OPENMILES_DEBUG` or `OPENMILES_LOG_PATH` also gets the
effective configuration on stderr once, whether the value turned the log on
or off (`src/utils/logger.zig:652 echoConfigOnce`); `off` has no log to read
it from. The stderr echo renders outside the per-record body budget
(`src/utils/logger.zig:566 max_config_echo_bytes`,
`src/utils/logger.zig:657 max_config_echo_bytes`), so the longest accepted
log path still renders there on a logging-off run; the in-log configuration
record stays inside that budget (`src/utils/logger.zig:636 max_log_body_bytes`).
The line carries the build mode, the build version, the `mss_version` the
image was built for, and the log path, named as appended to only when this
run opened it (logging on and a log handle open), otherwise named as the
file that would be appended to (`src/utils/logger.zig:591 would`):
a logging-off run appends nowhere, and claiming otherwise would misstate
which file a support report should diff. No secret is carried, since the
library takes only paths and a boolean, and the path is scrubbed of control
characters first (`src/utils/logger.zig:580 writeConfigLine`).

## 4. Deployment artifact boundary

Five entry points load plugin code. Four end at the `Provider.load` choke
point, which hands the path to the OS loader; the fifth takes a function
pointer and never touches a path. A v3 or v4 build (`-Dmss-version` below
`first_plugin_version`, `src/root.zig:76 first_plugin_version`) runs none of
the directory scans: the startup, redist, and application scans are gated
in `startup` (`src/root.zig:1656 first_plugin_version`), in redist
recording (`src/root.zig:1336 first_plugin_version`), and at driver open
(`src/root.zig:1730 first_plugin_version`), and
`RIB_load_application_providers` (entry 4 below) is exported only from v5
(`.ver = 50` at `src/main.zig:140 RIB_load_application_providers`), so no
scan runs there either. The direct loads (3, 5) gate on their own export
version.

1. `AIL_startup` (`src/api/digital.zig:26 AIL_startup`) reaches `startup()`,
   which scans the current working directory: `loadApplicationProviders(".")`
   (`src/root.zig:604 loadApplicationProviders`).
2. `AIL_set_redist_directory` (`src/api/digital.zig:69 AIL_set_redist_directory`)
   records a game-supplied directory, and `loadAllAsi` scans it
   (`src/engine/digital.zig:1280 loadAllAsi`) on a directory change
   (`src/root.zig:1343 loadAllAsi`) and when a digital driver opens
   (`src/root.zig:1736 loadAllAsi`). The game may name any path, so a redist
   directory pointing at a download or per-user shared folder extends plugin
   execution to every plugin extension found there.
3. `RIB_load_provider_library` (`src/api/rib.zig:644 RIB_load_provider_library`,
   and its stdcall alias `src/api/rib.zig:1081 RIB_load_provider_library_std`)
   gates a game-supplied path, answers a repeat load of a held module with that
   module, and otherwise calls `Provider.load` directly
   (`src/api/rib.zig:655 isSafeProviderLibraryPath`,
   `src/api/rib.zig:660 findLoadedProviderByPath`,
   `src/api/rib.zig:664 Provider.load`). Exported from v5 through v9 and
   reachable from a stock game with no scan, no `AIL_startup`, and no redist
   directory. See [Plugin load without a scan](#4a-plugin-load-without-a-scan).
4. `RIB_load_application_providers` (`src/api/rib.zig:64 RIB_load_application_providers`)
   bounds its directory argument with `boundedPluginString` at
   `max_path_bytes` (`src/api/rib.zig:65 boundedPluginString`,
   `src/rib/provider.zig:62 boundedPluginString`), so the unbounded
   string is refused past `max_path_bytes` before the scan, then scans
   whatever directory the caller names through `loadApplicationProviders`
   (`src/root.zig:604 loadApplicationProviders`), the same scan
   `AIL_startup` runs on `.` (`src/root.zig:604 loadApplicationProviders`),
   with the same filename, extension, cap, and dedup controls below: the
   `sortedPluginNames` scan as entries 1 and 2, with its 256-name ceiling
   and already-loaded dedup. Unlike entry 3 it applies no
   `isSafeProviderLibraryPath` gate to the directory itself (the scan
   cannot escape it: entries are vetted basenames joined onto it, and
   `Provider.load` refuses a non-regular final component), and the export
   carries no in-function version test; only its v50-only export-table row
   (`src/main.zig:140 RIB_load_application_providers`) keeps it out of
   v3/v4 builds. A game passing a data-built directory, or pointing it at
   a download or per-user shared folder, hands plugin execution to every
   vetted-extension file there, exactly as entry 2.
5. `RIB_load_static_provider_library` (`src/api/v7.zig:907 RIB_load_static_provider_library`)
   casts a caller-supplied pointer to `RIB_Main`, calls it
   (`src/api/v7.zig:930 callStaticRibMain`), and adopts the result as a
   provider. There is no path to gate: the pointer is the entry point. Exported
   from v6.5 (`src/main.zig:600 RIB_load_static_provider_library`).

Controls on the directory scans (entries 1, 2, and 4):

- Extension allowlist `.asi`, `.m3d`, `.flt` (`src/utils/path_safety.zig:13 isPluginExtension`).
- Filename rejection of `..`, `/`, `\`, a trailing dot or space, `:` (an NTFS
  named stream), and the DOS device names `CON`, `PRN`, `AUX`, `NUL`, `CLOCK$`,
  `COM1`-`COM9`, `LPT1`-`LPT9`, so a directory entry cannot escape the scan
  directory or name a device the loader resolves instead of a file. The device
  name is matched after the path parser's trailing-space strip, so `con .asi`
  is rejected as `CON`, not read as a file `con `
  (`src/root.zig:582 isSafePluginFilename`).
- The scan retains at most 256 plugin names
  (`src/root.zig:556 max_scanned_plugin_names`, enforced at
  `src/root.zig:583 max_scanned_plugin_names`): a directory with millions of
  plugin-named files stops (logged) at the ceiling instead of allocating
  without bound before `adoptPlugin` can refuse past its own 256-per-list
  cap; further plugins in such a directory are not loaded.
- A rescan skips an already-loaded module, so one module loads once per
  process: `adoptPlugin` re-checks identity under `provider_mutex`
  (`src/root.zig:671 adoptPlugin`, via `src/root.zig:713 isPluginAlreadyLoaded`),
  and the application scan checks both lists in one lock hold through
  `driverPluginLoaded` (`src/root.zig:738 driverPluginLoaded`, falling back to
  `src/root.zig:726 isPluginLoadedAnywhere` with no driver), while the driver
  scan checks its own driver plus the application list the same way, so
  neither scan loads a module the other holds.
- The loaded module runs in-process with the game's full authority. This is the
  original MSS design; plugins are unsigned.
- On Windows the loader uses `LoadLibraryExW` with system32, application-dir,
  and user-dir search only, with the plugin directory added per load via
  `AddDllDirectory` and removed after (`src/utils/dynlib.zig:385 AddDllDirectory`,
  flags at `src/utils/dynlib.zig:392 load_library_search_system32`). A plugin
  path is loaded by its absolute form, since that search never reads the
  current directory (`src/utils/dynlib.zig:373 GetFullPathNameW`); a bare
  module name adds no directory. A failed
  hardened load fails closed: there is no fallback to plain `LoadLibraryW`,
  whose cwd/PATH search order would let a plant satisfy a dependency name
  the vetted plugin imports (`src/utils/dynlib.zig:393 LoadLibraryW`,
  `src/utils/dynlib.zig:397 LoadLibraryExW`). The non-Windows loader is
  `std.DynLib.open` (`src/utils/dynlib.zig:65 open`).

Gaps:

- No signature check, no allowlist of known plugins, no prompt. Any file with a
  plugin extension in the game directory, or a directory the game points the
  redist search or `RIB_load_application_providers` at, executes with game
  privileges.
- `Provider.load` refuses any non-regular final component (symlink, FIFO,
  device, directory) by no-follow stat before the loader sees the path
  (`src/rib/provider.zig:243 statFile`), so a link in a scanned directory
  cannot redirect execution outside it; a missing file falls through to the
  loader's named error, and a stat failure other than not-found refuses
  the load.
- `Provider.load` resolves the path case-insensitively before loading
  (`src/rib/provider.zig:236 maybeResolveCaseInsensitivePath`), so an
  alternate-case name reaches whatever the resolver finds.
- Residual search-order surface: the restricted flags still search system32,
  the application directory, and the plugin's own directory (added per load),
  so a dependency name the vetted plugin imports can resolve to a plant in
  the application or plugin directory, though never cwd or PATH. The plugin
  path itself is not pinned to an absolute form by `Provider.load`; the scans
  join a vetted basename onto their directory, and
  `RIB_load_provider_library` refuses bare, root-relative, and
  drive-relative forms (`src/utils/path_safety.zig:143 isSafeProviderLibraryPath`), which
  bounds but does not remove this for the remaining relative-with-directory
  forms.
- A loaded plugin registers RIB interfaces the module then calls back with data
  files: a privilege transition. A plugin's codec entry points run with the
  game's full authority, and the module hands them pointers derived from
  untrusted files. A registration refusal inside `RIB_Main` is no longer
  silent success: `RIB_register_interface` (`src/api/rib.zig:30 RIB_register_interface`)
  logs it and sets `AIL_last_error` (`src/api/rib.zig:47 setLastErrorFmt`), so a
  plugin reporting success after a refused registration does not read as
  registered to a caller that checks. The void return cannot signal the
  plugin itself; it may still hand out the unregistered pointer.
- Release emergence (build to user): the tagged workflow attests the zip before
  draft publish (`.github/workflows/release.yml:655 provenance`,
  `.github/workflows/release.yml:677 draft`), with no inherited write token
  (`.github/workflows/release.yml:22 permissions`) and the tag validated before
  checkout (`.github/workflows/release.yml:59 TAG`). Local/CI builds are
  unattested; the zip has no Authenticode signature, and attestation binds the
  digest to the workflow only. CI uploads `zig-out` binaries as a workflow
  artifact (`actions/upload-artifact`, `.github/workflows/ci.yml:544 uses`,
  read-only token at `.github/workflows/ci.yml:17 permissions`); that artifact
  is not a release asset and carries no attestation, so treat a CI artifact
  DLL as unverified like any local build in threat 13. The upload step
  first rebuilds the native library in shipped mode
  (`.github/workflows/ci.yml:480 Rebuild`) and `make cross-targets` installs
  each target into a throwaway prefix under `zig-out`, never the default
  native path (`Makefile:494 prefix`; the list at `Makefile:492 CROSS_TARGETS`
  now includes the shipped 32-bit `x86-linux`/`x86-windows` pair), so a Debug
  or foreign-arch image left
  by an earlier step cannot be the file uploaded under the native name. An
  unpublished draft is deleted on failure or cancellation, not only on
  failure (`always()`
  guard at `.github/workflows/release.yml:693 always` with the publish-outcome
  check), so a cancelled run cannot strand a draft that looks like a release.
  The packager refuses an output name without a `.zip` suffix before staging
  any file (`scripts/package_release.sh:362 basename`).
- Build-environment steering (build to user): ambient C-steering variables
  (`CFLAGS`/`CPPFLAGS`/`LDFLAGS`, `CC`/`CXX`, `CPATH` and the
  `*_INCLUDE_PATH`/`LIBRARY_PATH`/Nix family, `SOURCE_DATE_EPOCH_LOCAL`,
  and the `PKG_CONFIG` family: `PKG_CONFIG` names the executable a
  `linkSystemLibrary` lookup runs, and the `PKG_CONFIG_PATH`/`LIBDIR` and
  system include/library variables steer which `.pc` files it reads),
  analyzer steering (`SHELLCHECK_OPTS`, which loosens every shellcheck
  verdict the same way, with `--norc` closing the `.shellcheckrc` half),
  and Zig cache/stdlib redirection variables are refused by a direct
  `zig build` (`build.zig:735 environ_map`), unexported by `make`
  (`Makefile:110 unexport`), and dropped for gate subprocesses
  (`scripts/gate_common.py:239 deterministic_env`,
  `scripts/gate_common.py:270 env.pop`), held to one set across all five
  copies by `ambient_steering_problems`
  (`scripts/check_toolchain_pins.py:193 AMBIENT_STEERING`). No module calls
  `linkSystemLibrary` today (only `link_libc`), so the pkg-config refusal
  is preventive: a bump adding such a lookup cannot silently inherit
  ambient steering. Ambient git-location variables
  (`GIT_DIR` family) and the `GIT_CONFIG_*`/`GIT_TRACE*` config-and-trace
  families are unexported by `make` (`Makefile:134 unexport`) and dropped
  by prefix in `deterministic_env`, so a gate cannot be pointed at
  another repository and ambient config cannot inject executed settings
  (`core.fsmonitor`) or trace-to-file writes. Workflow and `make` uv
  installs clear the ambient `UV_INDEX*` environment and pass `--no-config`
  (`Makefile:1027 uv`, `Makefile:1056 uv` for `make setup-parity` at
  `Makefile:1055 setup-parity`, `.github/workflows/ci.yml:228 uv`), enforced by
  `uv_workflow_ambient_problems` (`scripts/check_toolchain_pins.py:1081 uv_workflow_ambient_problems`),
  so a job-level index variable cannot widen resolution past the pinned
  PyPI default. Ambient tar steering reaches every `tar` the build runs
  (the `check-repro` `git archive | tar -xf` mirror and the workflows'
  `-xzf`/`-xJf` extractions, whose gzip/xz children read the same
  variables; each download also carries `curl -q`, so `~/.curlrc` cannot
  steer it): GNU tar parses `TAR_OPTIONS` before the command line, and
  a valid value such as `--absolute-names` steers the extraction. `make`
  unexports the set (`Makefile:110 unexport`) and both workflows unset
  it before their extractions (`.github/workflows/ci.yml:92 unset`,
  `.github/workflows/release.yml:91 unset`), so extraction runs the
  reviewed flags only; the tar names ride the `AMBIENT_STEERING` lists
  (`scripts/check_toolchain_pins.py:193 AMBIENT_STEERING`), so a tar
  variable added to one copy only fails that drift check. The tar and
  coreutils that run those extractions and digest reads are themselves
  floored: GNU tar at 1.35 and GNU coreutils at 9.4 are required by
  `make` beside accepted BSD tar/dd/od (`Makefile:777 TAR_MIN_VERSION`,
  `Makefile:782 COREUTILS_MIN_VERSION`), the floors ride the pin gate
  (`scripts/check_toolchain_pins.py:95 TAR_MIN_VERSION`), and both are
  inventoried in the SBOM with a GNU-or-BSD constraint so a scanner does
  not read the floor as a requirement on every host
  (`scripts/gen_sbom.py:206 TAR_MIN_VERSION`). Ambient zip
  steering rides the same set: Info-ZIP reads `ZIPOPT` (flags, e.g. `-0`
  changes compression; verified: steered archive bytes differ) and `ZIP`
  (the archive path) on every run, so a direct `zig build` refuses both
  (`build.zig:735 environ_map`), `make` unexports them
  (`Makefile:110 unexport`), `deterministic_env` drops them
  (`scripts/gate_common.py:270 env.pop`), and both shell rebuild paths
  unset them, held to the same five-copy drift check. `make check` runs
  each step under `set -o pipefail` semantics in its recipes
  (`Makefile:452 check`), so a piped step failure is not masked
  by a trailing echo. The contributor setup copy in `CONTRIBUTING.md` is held
  to the same download transport bar as the workflows: https-only proto
  (including redirects), a total `--max-time` beside `--connect-timeout`,
  and no `-k`/`http://`, enforced by `download_transport_problems`
  (`scripts/check_toolchain_pins.py:1438 download_transport_problems`) over
  both workflows and `CONTRIBUTING.md` (`CONTRIBUTING.md:43 curl`,
  `CONTRIBUTING.md:60 curl`). A fetch added outside those three files is
  outside this gate. The same pin gate rejects an unpinned resolver
  prescription retyped into those files: a command-form `uvx`, `pip install`,
  or `wget` names no version or digest, so it bypasses every pin above
  (`scripts/check_toolchain_pins.py:1473 wget`); prose naming a command is
  not a prescription. A `-Dsanitize` build likewise refuses an ambient
  `UBSAN_OPTIONS`/`ASAN_OPTIONS` other than the pinned halt-on-error
  spellings and pins them for its children (`build.zig:797 UBSAN_OPTIONS`,
  `Makefile:36 UBSAN_OPTIONS`), so steering cannot soften the sanitizer
  verdict into print-and-pass. Gate failures themselves go to stderr, never
  as a pass on stdout, and a clustered `-h` (`-hv`, `-hfoo`) is a bad
  invocation beside another token, not a help answer
  (`scripts/gate_common.py:49 _refuse_as_cli`,
  `scripts/gate_common.py:472 startswith`). Every Python gate parser accepts
  a lone trailing `--` as the shell gates and C harnesses do instead of
  rejecting it as unrecognized (`_GateParser` at
  `scripts/gate_common.py:536 _GateParser`), and `filter_roots.py` refuses
  `--notes` without `--targets` rather than reporting notes for no target
  (`scripts/filter_roots.py:234 parser.error`). The workflow `SOURCE_DATE_EPOCH`
  pins clear the ambient `GIT_*` set before reading the commit time
  (`.github/workflows/ci.yml:69 GIT_`, `.github/workflows/release.yml:114 GIT_`),
  so a job-level `GIT_DIR`/`GIT_OBJECT_DIRECTORY` cannot make the pinned epoch
  (and the repro check that depends on it) read a different repository;
  `package_release.sh` drops the `GIT_CONFIG_*`/`GIT_TRACE*` families before
  any git it runs (`scripts/package_release.sh:249 GIT_CONFIG_`) and reads PE
  fields through a `pipefail`-guarded `dd|od` pipeline (`scripts/package_release.sh:313 pe_read`),
  so a failed `dd` cannot pass as the short/empty output the caller would
  reject on length alone. Its epoch stamp tries GNU `date -d @` before BSD
  `date -r` (`scripts/package_release.sh:335 stamp`), so on GNU date a cwd
  file named like the epoch cannot be stamped with its own mtime instead. `deterministic_env` refuses an `extra` naming a
  pinned/dropped steering variable (`scripts/gate_common.py:101 _PINNED_OR_DROPPED_ENV`,
  checked at `scripts/gate_common.py:235 pinned_or_dropped`), so a gate caller
  cannot silently reintroduce what the pin dropped. Past the zip year
  field, a set `SOURCE_DATE_EPOCH` above 4354819198 (2107-12-31) is refused
  at every entry that stamps the shipped zip (`Makefile:195 _epoch_over`,
  `Makefile:197 outside`,
  `scripts/gate_common.py:218 epoch`,
  `scripts/check_all_versions.sh:119 _epoch_digits`, packager bound
  `scripts/package_release.sh:189 max_epoch`) and at the gate default in
  `deterministic_env` alike, so no entry can wrap a stamp to 1980-2064
  silently; the unset default (HEAD commit time, 0 for gate subprocesses)
  is unchanged, and no 1980 floor binds where nothing stamps a zip entry.
  A raw `zig build`
  (no `make`) likewise refuses a set-but-invalid `SOURCE_DATE_EPOCH`
  instead of silently dropping it to a wall-clock build
  (`build.zig:747 SOURCE_DATE_EPOCH`); it holds no 2107 ceiling, and
  stamps no zip entry, so none of its artifacts can carry the wrapped
  stamp. And `check-install-set` sorts
  both sides of its comparison under `LC_ALL=C`
  (`Makefile:624 sort`), so locale collation cannot make a sorted
  expected list differ from the installed files and mask a missing or
  extra artifact. Install-set listings strip the prefix by listing from
  inside it (`Makefile:616 find`, `scripts/check_all_versions.sh:299 find`),
  not by a `sed` regex over the prefix, whose `.` would match any byte and
  could strip a name the prefix does not hold. An unknown `make` target exits 2 with usage on stderr
  (`Makefile:1079 DEFAULT`, `Makefile:1083 exit`), so a mistyped
  target cannot read as a silent pass.

## 4a. Plugin load without a scan

`RIB_load_provider_library` is a code-execution entry point. It performs no
directory scan but takes the gate a scan gets for free, spelled out for a whole
game-supplied path:

| Control | Applies to a scan | Applies to `RIB_load_provider_library` |
|---------|-------------------|-------------------------------------------|
| Extension allowlist `.asi`/`.m3d`/`.flt` | `src/utils/path_safety.zig:13 isPluginExtension`, applied in `sortedPluginNames` (`src/root.zig:581 isPluginExtension`) | Yes: `isPluginExtension` on the basename under either separator (`src/utils/path_safety.zig:196 isPluginExtension`); other extensions are refused before `Provider.load` |
| Filename safety: `..`, NTFS streams, DOS device names, trailing dot/space | `src/utils/path_safety.zig:201 isSafePluginFilename`, applied in `sortedPluginNames` (`src/root.zig:582 isSafePluginFilename`) | Yes, on the basename (`src/utils/path_safety.zig:201 isSafePluginFilename`), plus a whole-path `..` refusal (`src/utils/path_safety.zig:194 indexOf`), a whole-path forbidden-codepoint refusal covering directory components (`src/utils/path_safety.zig:22 hasForbiddenCodepoint`), a colon refusal in any component but the drive prefix (`src/utils/path_safety.zig:52 hasNtfsStreamColon`), and a per-component refusal of `.`, empty, and trailing-dot-or-space components (`src/utils/path_safety.zig:168 component`), which a scan does not need because it joins a vetted basename onto its directory |
| Anchored path (no OS search-order resolution) | Yes by construction: the scan joins the basename onto its directory | Yes: bare names, `.`/`..`-first, root-relative, drive-relative, and UNC forms are refused (`src/utils/path_safety.zig:180 first_sep`, `src/utils/path_safety.zig:46 isUncPath`); a relative path with a real first directory component is accepted |
| Already-loaded dedup, one module per process | `src/root.zig:675 isPluginAlreadyLoaded`, `src/root.zig:738 driverPluginLoaded` (application scan; `src/root.zig:726 isPluginLoadedAnywhere` fallback) | Yes for a repeat: `findLoadedProviderByPath` returns the held module (`src/root.zig:751 findLoadedProviderByPath`, called at `src/api/rib.zig:660 findLoadedProviderByPath`) instead of loading a second copy |
| Random exclusive temp file | `src/api/rib.zig:511 exclusive` | No: it never takes the in-memory image path |
| Adoption into a provider list | Scans adopt via `adoptPlugin` (`src/root.zig:671 adoptPlugin`) | Yes: a fresh load is adopted into the application list (`src/api/rib.zig:673 adoptPlugin`) with one file reference, so a second call for the same path is answered with that module; each answer takes a `file_refs` reference (`src/root.zig:751 findLoadedProviderByPath`) and only the free dropping the last one unpublishes and unloads it (`src/api/rib.zig:687 unpublishProvider`) |
| Function-pointer entry (no path) | N/A | `RIB_load_static_provider_library` bypasses every row above, handing the caller's pointer straight to `RIB_Main` (`src/api/v7.zig:930 callStaticRibMain`). In-process caller trust is the only control; a data-built pointer is code execution with no gate to bypass. |

`Provider.load` itself validates no path components. It takes the basename
as the display name, resolves the path case-insensitively, refuses a
non-regular final component by no-follow stat
(`src/rib/provider.zig:243 statFile`), and opens it
(`src/rib/provider.zig:222 load`). That file-kind refusal is its only
validation: extension, traversal, stream, and device checks live at the two
scans and this gate, not in the shared choke point, so a future caller of
`Provider.load` inherits none of them.

Assessment: the caller is in-process and trusted for memory safety, as in
[Game process boundary](#1-game-process-boundary), so this is ABI contract, not
a remote vector. It stays threat #3, Partial, because a game that builds an
*anchored* plugin path from a data file (a mod directory, a downloaded content
folder, a save file) still turns a data-controlled string into code execution
with no signature check; the gate removes the any-extension, any-path, and
repeat-load forms that made it strictly weaker than a scan. Residual gaps for
sec-review: `RIB_free_provider_library` on a driver-list provider unlinks it
from every live digital driver's list as well as the application list and
startup slot (`src/root.zig:847 removeFirst`, via `unpublishProvider` at
`src/root.zig:818 unpublishProvider`); the walk snapshots the driver table
into a stack buffer capped at `max_tracked_drivers` (no allocation, so no
failure fall-back) and unlinks under `provider_mutex`. A
fresh direct load is list-adopted and refcounted (see table), closing the
repeat-load and enumeration forms of the gap.

## 5. In-memory ASI image boundary

`AIL_open_ASI_provider` (`src/api/rib.zig:442 AIL_open_ASI_provider`) writes an
in-memory PE image to a temporary file and loads it. It is in `never_export`
(`src/main.zig:866 never_export`): no shipped build exports it (no reference
DLL or SDK header names it), so a game loading `mss32.dll` by name cannot reach
it; only in-process callers/tests linking the symbol can. It is modelled
because the temp-write surface matters if that filter is lifted. Re-check the
filter before treating this as a shipped entry point.

Controls present:

- The file name is `om_asi_<random>.dll` with 64 bits of entropy from
  `openmiles.randomNameBytes`, which draws from the run's seeded PRNG under a
  simulation and otherwise from `io.randomSecure`; failure to obtain entropy
  fails closed, never falling back to a guessable name
  (`src/root.zig:1603 randomNameBytes`, called from
  `src/api/rib.zig:400 randomNameBytes`).
- The file is created with `.exclusive = true` (`src/api/rib.zig:511 exclusive`),
  so a planted name cannot be opened for overwrite and a racing replacement
  loses.
- The file is deleted after the module unloads (`src/rib/provider.zig:314 deinit`).
  Removal goes through the file I/O fault seam
  (`src/utils/fs_compat.zig:489 deleteFile`), so the locked-image case, where
  the file stays on disk for the life of the process, is reproducible by replay
  without a real load.
- Orphaned images from a dead process are swept on each open, before the new
  image is created: `sweepOrphanTempImages` (`src/api/rib.zig:362 sweepOrphanTempImages`)
  deletes every regular file matching the exact `om_asi_<16 hex>.dll` shape
  (`src/api/rib.zig:431 isTempImageName`) in the directory this open will use
  (temp dir, or cwd fallback). A live provider's loaded image cannot be deleted
  on Windows and survives, reported rather than forced; a game-owned file
  matching the exact shape would be deleted, which is why the shape is
  exact-length hex and nothing wider.

Gaps:

- A same-user local process can still list the temp directory and race between
  create and load. Closing this on Windows needs a section-backed or
  `LOCKFILE_EXCLUSIVE` handle held open across the load.
- `TMPDIR` (above) chooses the directory.
- The non-Windows fallback writes `./om_asi_*.dll` into the current directory
  (`src/api/rib.zig:421 om_asi_`), i.e. the game directory, more visible than a
  temp directory.
- The image is checked only for an `MZ` signature before being written and
  loaded (`src/api/rib.zig:457 raw`); no further validation is possible, since
  the caller wants arbitrary code to run.
- A repeated open of the same image is answered from the open-image registry
  (`src/rib/provider.zig:511 publishImage`) with the already-loaded module, and
  the copy built for the repeat is unloaded before the open returns, so a retry
  leaves one module and one temp image, not one per attempt. The key is the
  image content, so it holds whatever the caller supplies; the registry is
  process state, not a trust decision, and the image behind an entry passed the
  same checks as the first.

## 6. Assets and impact

- **Host process integrity.** The DLL runs inside the game. Memory corruption
  in a parser is code execution as the game user, reaching whatever that user
  can: save files, documents, the game directory, network sessions the game
  holds. This is the highest-impact outcome.
- **Availability.** A decoder crash takes down the game. A crafted bank or
  XMIDI that allocates past its per-read caps exhausts the machine's
  available memory; the caps bound one allocation, not the process
  (section 2, section 8).
- **Audio output.** Corrupted 3D or reverb state is a functional defect, not a
  security one.
- **Local confidentiality.** The debug log and the temp plugin file are the only
  places the module writes data it chose. `AIL_WAV_file_write` and
  `AIL_file_write` also write to a caller-named path, both as truncating
  creates. None holds credentials: OpenMiles stores no secrets or keys. The
  exposure is overwrite of a file the game user can write, not disclosure.
- **Captured microphone audio.** `AIL_open_input` (`src/api/input.zig:17 AIL_open_input`)
  opens a capture device (`src/engine/input.zig:40 init`); `AIL_set_input_state`
  (`src/api/input.zig:38 AIL_set_input_state`) starts or stops it; `AIL_input_info`
  (`src/api/input.zig:50 AIL_input_info`) returns only the captured frame
  count; no export hands the snapshot bytes to a caller (section 1). The
  module holds live mic PCM in process memory (an
  earlier revision wrongly claimed it holds no user data). Consent is the OS
  device prompt only; the module has no indicator. A failed stop does not
  report stopped: capture stays recording and `stop` leaves the state at
  recording so a repeated `AIL_set_input_state` stop is retried rather than
  no-oped away (`src/engine/input.zig:132 stop`).
- **Caller buffers formatted present length (`AIL_sprintf`).** Output past the
  documented 4096-byte caller buffer is refused whole; a smaller caller buffer
  than documented still overruns on fitting output (`src/bindings/c_impl.c:49 AIL_SPRINTF_MAX`).
- **No remote assets, no network egress.** The module never opens a socket.

## 7. Mitigation map

| Control | Where | Covers |
|---------|-------|--------|
| Plugin scan name ceiling, 256 retained names | `src/root.zig:556 max_scanned_plugin_names`, `src/root.zig:583 max_scanned_plugin_names` | A plugin directory with millions of plugin-named files allocating without bound in `sortedPluginNames` before the adoption cap is ever consulted; scan stops logged at the ceiling, plugins past it not loaded |
| Mixer callback block count saturated; zero-rate seek refused | `src/engine/digital.zig:1112 total`, `src/engine/digital.zig:345 effective` | An unchecked frame_count-times-channels multiply panicking (safe builds) or wrapping (ReleaseFast) before the narrowing cast on the audio thread; a decoder reporting rate 0 with no target rate rewinding to frame 0 on seek as if the caller asked for 0 ms |
| Console log sink gated when logging off | `src/utils/logger.zig:1049 debug_enabled` | A staged record reaching stderr with logging off, flooding the console and adding a spurious failure line; gated on debug_enabled, except the no-file-sink pre-init case where the record has nowhere else to go; the Windows debug-stream sink stays ungated |
| RIB registration failure sets `AIL_last_error` | `src/api/rib.zig:47 setLastErrorFmt` | A plugin `RIB_Main` reporting success after `registerInterface` refused (`src/rib/provider.zig:398 registerInterface`), so the game trusts an interface that was never registered; the wrapper keeps logging and now records the failure in the last-error string a caller can read |
| Windows logger init failures report on stderr, defaults kept | `src/utils/logger.zig:398 reportDebugIgnored`, `src/utils/logger.zig:353 stat` | An unconvertible `OPENMILES_LOG_PATH` name or an un-stattable opened log reading as unset or silently dropping records; the failure is named on stderr, the build default still decides, and a failed opened-log stat closes the file and logs console-only |
| Pre-v7 `HMSSENUM` walks start at first entry for `MSS_FIRST` | `src/root.zig:340 enumCursorIndex`, `src/root.zig:338 mss_first` | A pre-v7 caller seeding `next` with `MSS_FIRST` (-1) getting an empty walk and missing every provider/filter/interface; the shared helper maps the sentinel to index 0 and is used by the shared walks in `src/api/rib.zig:75 RIB_enumerate_providers`, `src/api/filter.zig:62 AIL_enumerate_filters`, `src/api/3d.zig:19 AIL_enumerate_3D_providers`, and the v7 stage-attribute walk `src/api/v7.zig:526 AIL_enumerate_sample_stage_attributes`. It does not bound a caller cursor past the table end; each walk still checks `idx < len` before indexing. Interface lookup folds the probe (Unicode case plus NFC), so a decomposed or differently cased spelling resolves the same registration and token (`src/api/rib.zig:101 eqlFolded`, `src/api/rib.zig:126 eqlFolded`, `src/rib/provider.zig:687 tokenFor`) |
| MIDI callbacks snapshotted once per buffer | `src/engine/midi.zig:1566 prefix_callback_raw`, `src/engine/midi.zig:1570 timbre_callback_raw`, `src/engine/midi.zig:1600 timbre_raw`, `src/engine/midi.zig:1649 prefix_raw` | A mid-buffer re-registration changing which callback fires for later events in the same buffer, or a torn read of the slot; the audio thread loads each slot once into a raw snapshot and dispatches from it, so a re-registration applies next buffer. Registration writes are atomic stores without `state_mutex` (`src/api/midi.zig:438 AIL_register_prefix_callback`, `src/api/midi.zig:451 AIL_register_timbre_callback`), so the snapshot, not that lock, is the freeze |
| Contributor tool downloads held to https + total `--max-time` | `scripts/check_toolchain_pins.py:1438 download_transport_problems`, `CONTRIBUTING.md:43 curl`, `CONTRIBUTING.md:60 curl` | A retyped setup curl without `--proto '=https'` (redirect downgrade), with `-k`/`http://`, or with only `--connect-timeout` (peer accepts then stalls to the job timeout); the same bar as the workflow downloads, now including the copy a contributor runs verbatim |
| Whole-file read cap, 256 MiB | `src/utils/limits.zig:14 max_file_load_bytes` | Oversized allocation on every whole-file read path: VFS branch at `src/utils/file_io.zig:87 max_file_load_bytes`, direct branch at `src/utils/file_io.zig:184 max_file_load_bytes`, `AIL_file_read` before its `malloc` at `src/root.zig:394 max_file_load_bytes` |
| Shared open seam refuses non-regular paths | `src/utils/fs_compat.zig:382 openFile`, `src/utils/limits.zig:41 isRegularKind` | A directory, FIFO, or device at a game-named path blocking the caller thread on open (FIFO waits for a writer) or answering a stat length a caller sizes a buffer from; pre-open stat refuses by path and post-open stat on the handle (and on the case-resolver retry) re-proves the opened object. `readWholeFile`, `AIL_file_read`, and `Sample.loadFromFile` all open through this seam; a symlink to a regular file still opens. `isRegularKind` refuses `.unknown` on every target, Windows included, so a junction (non-surrogate reparse point, `.unknown` there) cannot pass the staged-rename or logger append gates that build on it |
| File-size query cap, 256 MiB (both branches) | `src/root.zig:454 max_file_load_bytes`, `src/root.zig:489 max_file_load_bytes` | `AIL_file_size` answering past the read bound (`AIL_file_size` at `src/api/file.zig:17 AIL_file_size`, core `ailFileSize` at `src/root.zig:431 ailFileSize`) so a caller sizes a buffer from the answer and copies past the bound the read refuses; past-cap returns 0 with an oversized-file error on the VFS and direct branches alike; the direct branch also refuses a non-regular file (directory, device, FIFO) by `isRegularKind` (`src/utils/limits.zig:41 isRegularKind`, checked at `src/root.zig:477 isRegularKind`) whose POSIX stat length a caller would otherwise size a buffer from |
| Windows plugin load restricted search, fail closed | `src/utils/dynlib.zig:397 LoadLibraryExW`, `src/utils/dynlib.zig:393 LoadLibraryW` | A dependency plant in cwd or on PATH satisfying an import of an already-vetted plugin; the plugin directory is added per load only (`src/utils/dynlib.zig:385 AddDllDirectory`) and a failed hardened load returns an error instead of falling back to plain search |
| Plugin final-component regular-file refusal | `src/rib/provider.zig:243 statFile` | A symlink, FIFO, device, or directory at the final component redirecting execution outside the vetted directory; a missing file falls through to the loader error, any other stat failure refuses the load (section 4) |
| Resampled mixer point count ceilinged, dest-bounded | `src/api/digital.zig:939 pts128`, `src/api/digital.zig:1060 scaled` | Downsampling truncating a 1-point source to zero points in `AIL_process_digital_audio` (`src/api/digital.zig:841 AIL_process_digital_audio`) and its size query `AIL_size_processed_digital_audio` (`src/api/digital.zig:1033 AIL_size_processed_digital_audio`); output frames are `ceil(points*dest/rate)` in u128, saturated, and still capped by `dest_size` |
| Minimum sample buffer scaled, floored | `src/api/digital.zig:424 AIL_minimum_sample_buffer_size` | A constant minimum letting a high-rate/multichannel format under-allocate; about 46 ms at the caller's rate/format, floored at 2048 bytes (`src/api/digital.zig:441 maxInt`), 0 for a null driver |
| Text copies cut on UTF-8 boundaries | `src/utils/logger.zig:268 scrubErrorCopy`, `src/utils/logger.zig:1029 utf8PrefixValid` | A multi-byte character split at a fixed-buffer edge emitting invalid UTF-8 to a log, error string, or the Windows debug stream; the stream sink emits the valid prefix plus a truncation marker instead (`src/utils/logger.zig:1030 marker`) |
| Bank registry path folding | `src/utils/fs_compat.zig:165 pathEql`, `src/engine/soundbank.zig:97 pathEql` | One bank/provider/soundfont loaded twice under alternate spellings accumulating duplicate metadata. On Windows and macOS the fold is separator, Unicode case, plus NFC via `eqlFolded` (`src/utils/textkey.zig:338 eqlFolded`), so NFD/NFC and accented-case spellings dedup; off Windows and macOS case still distinguishes files on a case-sensitive filesystem, but spellings compare after NFC via `eqlNormalized` (`src/utils/textkey.zig:425 eqlNormalized`), so the NFD name macOS stores and the NFC spelling a bank or config carries are one path. The macOS case fold assumes default APFS and cannot probe volume case sensitivity: on a case-sensitive volume two case-differing files read as one identity and the second load is refused; every Darwin target is refused in `build.zig` today (`build.zig:661 isDarwin`), so the fold shapes the Wine host path and any future native build |
| Identity-name folding (Unicode case + NFC) | `src/utils/textkey.zig:338 eqlFolded`, `src/engine/soundbank.zig:383 eqlFolded`, `src/engine/miles_events.zig:597 eqlFolded`, `src/api/v8.zig:280 eqlFolded`, `src/api/rib.zig:101 eqlFolded`, `src/rib/provider.zig:687 tokenFor`, `src/engine/filter.zig:399 eqlFolded`, `src/api/v7.zig:464 AIL_find_filter`, `src/api/v7.zig:475 eqlFolded` | One bank/event/marker/interface/entry name spelled precomposed, decomposed, or upper-case with accented letters reading as absent in the scan or as a second name in the index; scan and index fold the same way (interface registration dedups and unregisters on the folded key at `src/rib/provider.zig:375 eqlFolded` and `src/rib/provider.zig:471 eqlFolded`, token lookup folds the probe at `src/rib/provider.zig:687 tokenFor`), invalid UTF-8 passes through byte-for-byte. `AIL_open_soundbank` folds the raw field bytes (`src/api/v8.zig:754 nameField`). Filter attribute names (`cutoff`/`order`) and `AIL_find_filter` fold the same way, as do the 3D-sample attribute dispatchers (the last exact-byte compares: a differently cased `obstruction` preference silently no-opped until `attrEql` at `src/api/3d.zig:14 attrEql`, dispatch at `src/api/3d.zig:366 Obstruction`), the filter property setters (`src/engine/filter.zig:396 setAttribute`), the DLS preference setters (`src/api/dls.zig:86 cutoff`), and the builtin-filter name check (`src/api/v7.zig:475 eqlFolded`), so a decomposed or differently cased spelling reaches the same filter, attribute, or preference as the enumerated ASCII name. A new name registry keying on raw bytes reopens a silent absent/duplicate split here too |
| Concurrent auto-update toggle claims one entry | `src/engine/digital.zig:3434 auto_update`, test `src/main_test.zig:9212 test` | Two concurrent `AIL_auto_update_3D_position` enables appending twice outside the lock, orphaning the first `auto_samples_3d` slot so disable never removes it and `serve()` ticks a manual handle; the repeat check runs under `registry_mutex` |
| Repeat MIDI channel lock claims one channel | `src/engine/midi.zig:1006 lockChannel`, `src/api/midi.zig:417 AIL_lock_channel` | A retried `AIL_lock_channel` (retry or double lock during init) allocating a second channel per call, one driver claiming all 15 lockable channels and every other driver's lock answering -1 for the process life; the repeat check runs first under `locked_channels_mutex`, so racing repeat locks still claim at most one slot |
| Driver-close orphans released at close; persist clear frees its backing | `src/engine/digital.zig:388 orphanAtDriverClose`, `src/engine/miles_events.zig:506 persistClear` | A sample orphaned by driver close (never released by the game) leaking its reverb/low-pass node and, for a streaming sample, its `StreamSource` for the process life, unreachable by the later release because `driver_is_dead` skips the rewire; `orphanAtDriverClose` uninits and destroys each node and deinits the stream source while the engine still lives. `persistClear` deinits `g_persists` instead of `clearRetainingCapacity`, so the 65536-ceiling backing (512 KiB of pointers) does not outlive the clear until the next persist grows it again |
| `AIL_ftoa` finite extremes retry in scientific form | `src/api/v8.zig:491 bufPrint` | A finite value whose decimal expansion exceeds the 32-byte caller buffer (`floatMax(f32)` needs 39 bytes, the smallest subnormal 47) reading back as an empty string with no reason anywhere downstream; the `{e}` retry emits the SDK `%g`-family form instead, and only a value fitting neither reports, logs, and sets `AIL_last_error` (`src/api/v8.zig:495 AIL_ftoa`) |
| ELF segment read refuses offset past 2^63 | `src/utils/dynlib.zig:124 at_sum` | A segment offset plus progress at or past 2^63 panicking in Debug under the portable positional read (the kernel answers EINVAL); refused as a truncated image before the read, with no Linux-syscall ABI compiled in |
| Release draft cleaned on cancel; packager suffix refusal | `.github/workflows/release.yml:693 always`, `scripts/package_release.sh:362 basename` | An unpublished draft stranded by a cancelled run looking like a release; an output archive name without `.zip` destroying an existing file for an archive Info-ZIP would write elsewhere |
| Build-environment steering refused or stripped | `build.zig:735 environ_map`, `Makefile:110 unexport`, `Makefile:134 unexport`, `scripts/gate_common.py:245 deterministic_env`, `scripts/check_toolchain_pins.py:193 AMBIENT_STEERING` | Ambient C-steering (`CPATH`, `*_INCLUDE_PATH`, `LIBRARY_PATH`, Nix family, the `PKG_CONFIG` family naming the lookup executable and steering its `.pc` search), Zig cache/stdlib redirection, and git-location variables changing what is compiled or which tree gates read while `zig version` still reports the pin; direct `zig build` refuses, `make` unexports, gates drop the same set, and a drift check holds the five literal copies to one set; the ambient zip steering names (`ZIPOPT`/`ZIP`) ride the same set and drift check (section 4) |
| uv index environment cleared, config closed | `Makefile:1027 uv`, `Makefile:1027 uv`, `.github/workflows/ci.yml:228 uv`, `scripts/check_toolchain_pins.py:1081 uv_workflow_ambient_problems`, `scripts/check_toolchain_pins.py:1281 gate_index_env_problems`, `scripts/gate_common.py:245 deterministic_env` | A job-level `UV_INDEX*` variable or stray `uv.toml` widening resolution past the named PyPI `--default-index` despite `--require-hashes` (hashes prove bytes against the pinned file, not the index they came from); a gate run directly also spawns subprocesses through `deterministic_env`, which scrubs the index set beside the C steering set, held to the prescribes' set by `gate_index_env_problems` so the direct and `make` paths cannot diverge; `make setup-parity` (`Makefile:1055 setup-parity`) installs the pefile tree under the same clearing with a `REQUIREMENTS_SHA256` digest check first (`Makefile:1058 REQUIREMENTS_SHA256`), so the manual parity path is not the unguarded copy of `setup-tools` |
| Unpinned resolver prescription rejected; sanitizer verdict unsteerable; gate failures off stdout | `scripts/check_toolchain_pins.py:1473 wget`, `build.zig:797 UBSAN_OPTIONS`, `Makefile:36 UBSAN_OPTIONS`, `scripts/gate_common.py:49 _refuse_as_cli`, `scripts/gate_common.py:472 startswith` | A retyped `uvx`/`pip install`/`wget` in a setup block or workflow resolving unreviewed bytes past every pin; an ambient `UBSAN_OPTIONS`/`ASAN_OPTIONS` (`halt_on_error=0`, `detect_leaks=0`) softening a `-Dsanitize` verdict to print-and-pass (any value other than the pinned spellings is refused, the pins are put into children); a gate failure printed to stdout reading as a pass to a piped consumer, or a clustered `-hv` answered as help while the rest of the cluster is ignored |
| Whole-file read cap on the sample loader | `src/engine/digital.zig:2285 limits.max_file_load_bytes` | Oversized audio file through `AIL_open_stream` / `AIL_quick_load` on the direct-filesystem branch; the VFS branch is covered by the shared cap above |
| Shared open seam refuses a non-regular path | `src/utils/fs_compat.zig:382 openFile`, `src/utils/limits.zig:41 isRegularKind` | A FIFO, device, or directory at a whole-file read path (`readWholeFile` at `src/utils/file_io.zig:168 openFile`, `AIL_file_read` at `src/root.zig:385 openFile`, `Sample.loadFromFile` at `src/engine/digital.zig:2273 openFile`) blocking the caller thread on open or loading a directory's stat length as a file image; refused by pre-open stat and by post-open kind check on the opened handle (and its case-insensitive retry), a symlink to a regular file still opening (test `src/utils/fs_compat.zig:695 test`). `isRegularKind` accepts only a proven `.file`; an unclassified `.unknown` (a Windows junction) is refused everywhere, closing the staged-write pre-rename stat and the logger append gate it also guards |
| ASI stream whole-file read cap, 256 MiB | `src/engine/asi.zig:67 readWholeFile` | An ASI-stream file past the shared image bound (or empty) reaching miniaudio `ma_decoder_init_memory`, whose header/stat-derived allocation had no cap on this path; the decoder extent is the capped allocation (`src/utils/file_io.zig:184 max_file_load_bytes`), a short read is refused (`src/utils/file_io.zig:191 ReadFailed`) and a file grown past its stat during the read is refused (`src/utils/file_io.zig:197 sameLengthAfterRead`), never decoded truncated |
| WAV hint parsed in place on the bounded-pointer load | `src/engine/digital.zig:2215 wavSourceFormat`, `src/main_test.zig:4531 test` | A header-declared RIFF extent the caller's allocation does not back driving a fixed-size head copy past an unmapped page; the hint reads only the capped head the decoder already read, in place, and the guard-page test pins a buffer ending at a no-access page |
| Sample memory/owned-memory loader caps, 256 MiB | `src/engine/digital.zig:2232 limits.max_file_load_bytes`, `src/engine/digital.zig:2077 limits.max_file_load_bytes`, `src/engine/digital.zig:3571 limits.max_file_load_bytes`, `src/engine/digital.zig:3548 limits.max_file_load_bytes` | Oversize caller-sliced extent reaching the copy or decoder before the call-site cap (`Sample.load`/`setAddress`); each loader refuses past the bound itself |
| Caller-length cap before slicing, 256 MiB | `src/engine/digital.zig:2285 limits.max_file_load_bytes`, `src/engine/digital.zig:2330 limits.max_file_load_bytes`, `src/engine/digital.zig:2366 limits.max_file_load_bytes`, `src/engine/midi.zig:2291 limits.max_file_load_bytes` | Lying `Sample.load`/`setAddress`/`loadStreamBuffer`/`Sequence.load` length past cap driving slice/decoder/audio-thread reads past caller buffer |
| Write-export length + `isSafeWritePath` refusal | `src/api/digital.zig:1149 max_file_load_bytes`, `src/api/file.zig:42 max_file_load_bytes`, `src/utils/path_safety.zig:82 isSafeWritePath` | Oversized write length reading past caller buffer; `..`, forbidden codepoints, DOS-device/NTFS-stream/trailing-dot-or-space basenames, a leading `~`, and a UNC path refused. Absolute path passing the gate still overwrites, via a staged neighbour renamed over only when complete, so a failed write leaves the previous file intact; the final component is refused if non-regular both before staging and again just before the rename, so a symlink swapped in while the neighbour was written is not replaced by the rename (residual: the rename itself replaces a link entry, never its target); a Windows junction stats `.unknown` and is refused by the same check on every target (`src/utils/fs_compat.zig:323 writeWholeFile`, `src/utils/limits.zig:41 isRegularKind`) |
| Quick-load-mem length cap, 256 MiB | `src/api/quick.zig:113 max_file_load_bytes` | `AIL_quick_load_mem`/`AIL_quick_load_named_mem` copying up to 4 GiB from bare pointer |
| Caller allocation exports capped at the load bound; null free is a no-op | `src/api/memory.zig:17 AIL_mem_alloc_lock`, `src/api/v9.zig:142 AIL_mem_alloc_lock_info`, `src/api/memory.zig:40 MSS_alloc_info`, `src/api/memory.zig:62 AIL_mem_free_lock` | A game/asset-derived size asking `malloc` for GiBs through the allocation exports (`AIL_mem_alloc_lock`, `AIL_mem_alloc_lock_info`, `MSS_alloc_info`); a claim past `max_file_load_bytes` is refused whole (null) instead of honouring it, and freeing a failed allocation's null result is a no-op as in C `free(NULL)` |
| `AIL_set_error` unterminated-string bound | `src/api/digital.zig:1092 AIL_set_error` | An unterminated caller string scanning past its allocation into the stored error message; the span is bounded at the error buffer's capacity, and the stored message is cut to 255 bytes regardless |
| Group match collection: heap-spill failure acts on collected matches | `src/api/v9.zig:414 GroupMatches`, `src/api/v9.zig:418 heap_failed` | OOM during `AIL_start_sample_group` (and the stop/unpause spellings) match collection stalling the audio path or acting on a torn set; the stack tier holds the first 32 matches with no allocation, a failed heap spill stops collecting, logs the count acted on, and acts on the matches collected so far |
| Build/CI gates fail closed on unreadable inputs | `scripts/check_exports.py:105 carries`, `scripts/check_header.py:812 _CompileRun`, `scripts/check_test_collection.py:77 _read_src`, `scripts/check_release_version.py:348 _is_ancestor`, `scripts/check_build_modes.py:262 missing_unoptimized_steps` | A shipped-mode gate passing on a swallowed read failure: a missing export-binary read or a non-UTF-8 export name, a failed UML compile probe, an unreadable test source, a missing `git merge-base` answer, or a failed unoptimized-step scan; each now exits nonzero or is refused rather than reading as a pass |
| Duplicate test declaration fails collection | `scripts/check_test_collection.py:98 duplicate_tests` | Two declarations of one test name masking each other under the suffix-matched set comparison: the collected copy satisfies the check while the other site runs nowhere (a dropped import stays green), and `-Dtest-filter` runs whichever copy the roots collect; each extra site is named |
| Plain-return test guard fails the skip gate; skip reports name each step | `scripts/check_test_skips.py:581 plain_return_problems`, `scripts/check_test_skips.py:195 timing`, `scripts/check_test_skips.py:252 double_close_problems` | A `return;` as a test's first statement passing as passed with no skipped count and no note, so a rewrite to `error.SkipZigTest` is required and then named; a Windows skip report naming steps by prose instead of the timing label each prints, so a new Ubuntu-only step could be skipped unnamed; the POSIX dynlib double-close skip (mock plugin absent) going unnamed in a run without the test-step install, now probed at the path the test opens |
| Timer and sequence registry snapshots on the stack | `src/engine/timer.zig:318 snapshotTimers`, `src/root.zig:1842 snapshot_buf` | A heap snapshot of the capped timer registry (or sequence table at MIDI-driver close) failing under memory pressure and skipping the bulk operation, or falling back to stopping sequences under the registry lock; both registries are capped (`max_registered_timers`, `max_tracked_sequences`), so the stack copy always fits and no allocation-failure path remains |
| Event-system install and append idempotent | `src/engine/miles_events.zig:995 systemListed`, `src/engine/miles_events.zig:1003 installSystem`, `src/engine/miles_events.zig:1014 appendSystem`, test `src/engine/miles_events.zig:1639 test` | A retried install splicing a system ahead of itself (`sys.next = sys`): every `g_root` walk (`systemCount`, `resolveSystem`) hangs and shutdown double-frees it; a repeat append linking the tail to a member cycles the list the same way. A system already listed changes nothing |
| Gate diagnostics spell paths with `/` on Windows | `scripts/gate_common.py:176 rel_display` | A Windows gate finding naming `src\engine\asi.zig`, matching neither the docs/`file:line` spelling nor a substring check against it; diagnostics only, filesystem access keeps the native path |
| Sequence controller/bank state reset on load and seek | `src/engine/midi.zig:1965 channel_bank`, `src/engine/midi.zig:2193 channel_bank`, `src/api/midi.zig:478 recordController` | A reused sequence handle reporting the predecessor file's bank select (the `AIL_controller_value` shadow cleared with it) or a seek past a bank select leaving the old bank reported to the timbre callback; `AIL_register_ICA_array` now records its controllers like every other CC entry point instead of reaching only the synth |
| Sequence bend range seeded from preference at load and seek | `src/root.zig:1504 mdiDefaultBendRange`, `src/root.zig:1505 semitones`, `src/engine/midi.zig:1980 tsf_channel_set_pitchrange`, `src/engine/midi.zig:2212 tsf_channel_set_pitchrange` | A reused sequence handle keeping the predecessor file's RPN 0 range (tsf's hard-coded 2 semitones) past a `MDI_DEFAULT_BEND_RANGE`/seek the game set otherwise, and an out-of-domain raw slot (a game can set any i32) exponentiated by tsf to Inf pitch; the slot is clamped to 0..127 and read live at load and at seek, so a seek past an RPN 0 event rebuilds from the preference before the replay, like a load |
| MIDI tail clock advances by clamped effective rate | `src/engine/midi.zig:1729 clock_ms` | The tail chunk advancing by the raw unclamped fade ratio while the event chunks advance by the clamped product, so under a fade below the 0.01 floor the tail clock diverged from the event clocks and beat callbacks fired off the wrong tempo; the tail now advances by `@max(tempo_ratio, 0.01)`, the same effective rate |
| Mono downmix floors odd negative sums | `src/api/digital.zig:1007 divFloor`, `src/api/digital.zig:1018 divFloor` | `AIL_process_digital_audio` truncating `(L+R)/2` toward zero, biasing every odd negative sum up by half a unit ((32767+-32768)/2 gave 0, not -1); both mono forms now floor |
| Repeat schedule-start with armed time is a no-op | `src/api/v9.zig:312 AIL_schedule_start_sample`, `src/api/v9.zig:327 v9_schedule_time` | A retried or replayed `AIL_schedule_start_sample` re-running `start()` (rewind, re-fire SOB) for the mix time already armed on a started voice, where `AIL_start_sample` twice is a no-op; the armed time is the dedup token, a different time still starts anew, and `start()`/`stop()`/`end()` clear the token with the voice so a later schedule of a used time starts |
| Sequence data-source seek, cursor, length answered | `src/engine/midi.zig:1755 onSeek`, `src/engine/midi.zig:1777 onGetCursor`, `src/engine/midi.zig:1791 onGetLength`, `src/engine/midi.zig:79 velocityGain` | The miniaudio sound wrapping a `Sequence` failing every seek, cursor, and length query (start, position, duration reads as broken/absent downstream); seek accepts frame 0 and rejects the rest instead of replaying under `state_mutex` from the vtable hook, cursor and length derive from the file-tempo clock with rate 0 reporting 0, saturating. Note-on velocity bytes above 127 clamp at full gain in the same pass instead of scaling past unity (255 gave 2.0) |
| Declared container size cap, 256 MiB | `src/engine/audio_detect.zig:23 max_declared_image_size` | Lying RIFF/FORM headers |
| Pointer image cap, 256 MiB | `src/engine/dls_container.zig:89 max_ptr_image_size` | Lying DLS container sizes over bare pointers |
| Bounds-checked offset read | `src/engine/soundbank.zig:297 rdU32` | Every BANK offset and count |
| Bank asset-path cap, MAX_PATH | `src/engine/soundbank.zig:239 max_asset_path_bytes` | A bank naming a sound with an arbitrarily long file name writing past a game buffer sized from the requirement `AIL_sound_asset_info` returned |
| ELF wrong-class/wrong-endian refusal + dynamic-section walk bounded by the image; unrelocatable-arch dynamic image refused | `src/utils/dynlib.zig:181 native_class`, `src/utils/dynlib.zig:186 native_data`, `src/utils/dynlib.zig:229 dyn_entries`, `src/utils/dynlib.zig:219 relative_reloc_type` | A plugin image of the other ELF class/byte order read through native casts into garbage bounds; a plugin image with no `DT_NULL` inside its mapping driving the relocation scan past the end of the map; a dynamic image on an architecture with no named `RELATIVE` value loading half-repaired (writable segments recopied, pointers still at link-time addresses) and crashing on first dereference, now refused unless it has no `DYNAMIC` segment to rebase (`src/utils/dynlib.zig:220 rel_type`) |
| Bounded `AIL_list_DLS` scan, 64 KiB | `src/api/dls.zig:429 list_dls_scan_limit` | A lying DLS header size driving a scan past a length-less caller pointer |
| Saturating cursor arithmetic and clamped chunk ends | `src/engine/xmidi.zig:388 xmidiToSmf` | Lying XMIDI chunk sizes |
| XMIDI event pre-allocation ceiling, 64K events | `src/engine/xmidi.zig:93 max_preallocated_events` | A file-controlled EVNT chunk sizing a multi-gigabyte reservation |
| Fixed loop stack with depth check | `src/engine/midi.zig:1220 xmidi_loop_stack` | XMIDI FOR/NEXT recursion |
| Per-buffer XMIDI jump budget, 256 | `src/engine/midi.zig:1099 max_xmidi_jumps_per_buffer` | A zero-frame FOR/NEXT body spinning the audio thread; a full loop stack degrades to a log line, not an out-of-bounds write |
| Unpredictable exclusive temp file | `src/api/rib.zig:511 exclusive` | Temp-file pre-planting and name race |
| Orphan temp-image sweep on open, exact shape only | `src/api/rib.zig:362 sweepOrphanTempImages`, `src/api/rib.zig:431 isTempImageName` | Dead-process temp images accumulating; a wider glob would delete game-owned files, and a symlink with the orphan shape would delete its target. Sweep skips non-regular files (`src/api/rib.zig:375 file`), so a symlink with that shape is never unlinked through |
| Driver-list unlink on provider free, every live driver | `src/root.zig:847 removeFirst` | Freed scan module handed out again or freed twice from any live driver's list; the driver-table snapshot is a stack copy capped at `max_tracked_drivers`, so it cannot fail |
| Release PE hardening asserted, stack canaries | `build.zig:573 stackCanariesFor`, `.github/workflows/release.yml:497 DYNAMIC_BASE` | Memory-corruption exploitability in the shipped x86-windows ReleaseFast DLL: ASLR (`DYNAMIC_BASE`) and NX (`NX_COMPAT`) asserted on the built image before publish, stack canaries on non-Debug builds; the shipped-library linker settings are stated explicitly in `build.zig` rather than left to linker defaults (`build.zig:1080 link_z_relro`, `build.zig:1081 link_z_lazy`, `build.zig:1085 linker_dynamicbase`, `build.zig:1091 link_z_notext`), so a Zig bump flipping a default fails review instead of shipping unhardened; the installed test mock plugin states the same PE flags (`build.zig:1431 linker_dynamicbase`, `build.zig:1432 link_z_notext`), so that one installed library does not rely on the LLD default either. GUARD_CF is asserted absent (no Zig 0.17.1 option; `.github/workflows/release.yml:508 GUARD_CF`), so control-flow guard is a named gap on a toolchain bump, not a claimed control |
| Release ELF hardening asserted (Linux `.so`) | `build.zig:1080 link_z_relro`, `Makefile:613 check-install-set`, `Makefile:639 GNU_RELRO`, `Makefile:645 BIND_NOW`, `Makefile:646 TEXTREL` | Memory-corruption exploitability in the shipped Linux ReleaseFast library: full RELRO (`GNU_RELRO` + `BIND_NOW`) and a non-executable `GNU_STACK` asserted with a pinned `readelf` (`OBJDUMP_VERSION`) before the install set is accepted, and a `TEXTREL` dynamic relocation refused so the text segment stays read-only; stated explicitly in `build.zig` (`build.zig:1080 link_z_relro`, `build.zig:1081 link_z_lazy`, `build.zig:1091 link_z_notext`), so a Zig bump flipping the linker default fails review instead of shipping unhardened. The installed test mock plugin (`bin/plugins/mock.asi`, built into the same throwaway prefix by the `install-harness` step) is asserted the same way in the same gate, so its stated flags (`build.zig:1402 mock_asi`) are read back, not trusted. `readelf` is declared in the SBOM and setup gates (`scripts/gen_sbom.py:870 main`) |
| Ambient tar steering dropped before extraction | `Makefile:110 unexport`, `.github/workflows/ci.yml:92 unset`, `.github/workflows/release.yml:91 unset`, `scripts/check_toolchain_pins.py:193 AMBIENT_STEERING` | A job-level `TAR_OPTIONS` (for example `--absolute-names`) or `GZIP`/`XZ_DEFAULTS`/`XZ_OPT` steering `tar -xf`/`-xzf`/`-xJf` past the reviewed flags in the repro mirror or a toolchain download extraction; `make` unexports and both workflows unset the same set, and the names ride the five-copy `AMBIENT_STEERING` drift check (section 4), so a tar variable added to one copy only fails `make check-pins` |
| Shipped-mode gate for timed/run compiles | `Makefile:907 check-build-modes`, `scripts/check_build_modes.py:65 SHIPPED` | A timing, benchmark, profile, or run command (`zig build` defaults to Debug) reading as shipped evidence while running unoptimized code, or a shipped-compile command silently losing `-Doptimize=ReleaseFast`; the gate fails it unless the step is a named unoptimized use (`scripts/check_build_modes.py:89 UNOPTIMIZED_OK`: the Debug edit loop, `compile-all`, sanitize, baseline-ISA). The sanitize and v4 exemptions are token-bounded (`_SANITIZE_RE` at `scripts/check_build_modes.py:100 _SANITIZE_RE`: bare or `=true` only, so `=false` exempting nothing; `_UNOPTIMIZED_VERSION_RE` at `scripts/check_build_modes.py:99 _UNOPTIMIZED_VERSION_RE`: the whole `4` value, either separator spelling, so `4x`/`44` exempt nothing), and single-quoted Python `zig build` argv lists are read like double-quoted ones (`_python_argv_lines` at `scripts/check_build_modes.py:192 _python_argv_lines`) |
| Release attested pre-publish, draft, fail-on-unmatched | `.github/workflows/release.yml:655 provenance`, `.github/workflows/release.yml:677 draft` | Substituted/stale zip unverifiable; SHA256SUMS proves consistency, not origin |
| Token minimization, tag validation | `.github/workflows/release.yml:22 permissions`, `.github/workflows/release.yml:59 TAG` | Build job gaining write scopes; dispatch tag steering publish |
| Redist rescan only on an actual path change | `src/root.zig:1329 unchanged` | Repeated directory walks and double plugin loads from a game that re-sets the same redist path |
| Redist path length refusal, MAX_PATH (260 UTF-16 units, 780 bytes UTF-8, astral characters counting as their surrogate pair) | `src/root.zig:1297 redistPathFits`, `src/root.zig:1283 redist_max_path_units` | An overlong redist path stored as its byte prefix, moving the plugin search to a parent directory the game never named; the unit count refuses a path whose byte length fits but whose UTF-16 length does not; refusal keeps the previous directory and loads nothing |
| Bank registry returns the loaded bank for a repeated path | `src/engine/soundbank.zig:110 registryAcquireBySource` | Duplicate copies of one bank accumulating on reload |
| Stream ring depth clamped to the SDK range | `src/engine/stream_buffer.zig:127 clamped` | Caller-supplied buffer count turning into an oversized ring |
| Mixer bus count capped per driver, 64 | `src/engine/digital.zig:884 max_mixer_buses`, `src/engine/digital.zig:1164 max_mixer_buses` | `AIL_allocate_bus` loop holding one node-graph sound group per call for the driver's life (no per-bus release, only `freeAllBusses` at `src/engine/digital.zig:1199 freeAllBusses`) |
| Registry count caps, per driver/list/process (not byte caps) | samples 1024 (`src/engine/digital.zig:889 max_digital_samples`), 3D samples 4096 (`src/engine/digital.zig:895 max_3d_samples`), timers 256 (`src/root.zig:862 max_registered_timers`), sequences 256 (`src/root.zig:868 max_tracked_sequences`), providers 256 per list (`src/root.zig:874 max_tracked_providers`), bare providers 8192 (`src/rib/provider.zig:92 max_live_providers`), drivers 64 per table (`src/root.zig:880 max_tracked_drivers`), MIDI drivers 64 (`src/root.zig:881 max_tracked_midi_drivers`), interfaces 256 per provider (`src/rib/provider.zig:80 max_registered_interfaces`), interface entries 65536 per interface (`src/rib/provider.zig:49 max_interface_entries`), interface-name bytes 1024 (`src/rib/provider.zig:55 max_interface_name_bytes`), open in-memory images 64 (`src/rib/provider.zig:86 max_open_images`), open filters 64 (`src/engine/filter.zig:22 max_open_filters`), pending bank closes 16 (`src/engine/midi.zig:95 max_pending_bank_closes`), Miles instances 4096 (`src/engine/miles_events.zig:54 max_tracked_instances`), Miles event systems 64 (`src/engine/miles_events.zig:60 max_event_systems`), Miles cached sounds 65536 (`src/engine/miles_events.zig:420 max_cached_sounds`), Miles persisted names 65536 (`src/engine/miles_events.zig:421 max_persisted_count`), Miles label limits 65536 (`src/engine/miles_events.zig:422 max_label_limits`), Miles event variables 65536 (`src/engine/miles_events.zig:423 max_event_variables`), capture devices 16 (`src/engine/input.zig:18 max_open_inputs`), Redbook handles 16 (`src/engine/redbook.zig:19 max_open_redbooks`), ASI streams 256 (`src/engine/asi.zig:30 max_open_asi_streams`), memory streams 256 (`src/api/v8.zig:18 max_open_mem_streams`), event constructs 256 (`src/api/v8.zig:19 max_open_event_constructs`), pending enqueue tokens 256 (`src/engine/miles_events.zig:1300 max_pending_enqueues`) | Register/load-without-release loops growing one registry without bound; each cap bounds slots, not retained bytes, and provider/image/driver caps are per list/table as named |
| Repeat-close handle registry, live 8192 / released 8192 (evict-oldest) | `src/utils/handle_registry.zig:49 max_tracked_handles`, `src/utils/handle_registry.zig:50 max_released_handles`, `src/utils/handle_registry.zig:192 claimHandleRelease` | A repeat close freeing freed memory again: the first close claims by address (`claimHandleRelease`), repeats are refused; past the live cap a handle is untracked and claims once by absence, so repeat-close forgiveness, not the close itself, is what the cap bounds; `Provider.load` registers as live before returning (`src/rib/provider.zig:310 trackLiveHandle`), so a provider loaded at a released provider's reused address still unloads instead of inheriting the stale release record |
| 256 MiB bounds single-sourced, comptime equality assert | `src/utils/limits.zig:14 max_file_load_bytes`, `src/root.zig:175 max_declared_image_size` | Declared/pointer/converted caps drifting apart as independent literals |
| Plugin extension allowlist and separator rejection | `src/utils/path_safety.zig:13 isPluginExtension` | Directory traversal in the CWD plugin scan |
| Direct provider-load path gate: anchored `.asi`/`.m3d`/`.flt`, no `..`/forbidden codepoint/NTFS stream in any component/DOS device/UNC/`.`-or-empty-or-trailing-dot-or-space component, already-loaded dedup | `src/utils/path_safety.zig:143 isSafeProviderLibraryPath`, `src/api/rib.zig:655 isSafeProviderLibraryPath`, `src/root.zig:751 findLoadedProviderByPath` | A data-built path reaching `RIB_load_provider_library` as an arbitrary extension, a search-order-relative or UNC name, a traversal/codepoint/stream/device name, or a second copy of a held module |
| Log-record forge neutralization: CR/LF/ESC/C1/bidi controls in names scrubbed, only the call-site terminator survives | `src/utils/logger.zig:682 sanitizeText`, `src/utils/logger.zig:750 neutralizeCodepoint`, `src/utils/logger.zig:904 formatRecord` | A crafted asset/VFS name forging a second log line or driving a terminal escape when the debug log is read. The same sanitized record is the one sent to the Windows debug stream (`src/utils/logger.zig:1014 OutputDebugStringW`). |
| Step-type range check, header depth limit, `wlimit`-bounded string copies | `src/engine/event.zig:512 copyString` | Crafted event bytecode |
| Vendored-header provenance gate (40-hex commit, approved host and repository, digest, SBOM in lint) | `scripts/check_vendored.py:63 COMMIT_RE`, `scripts/check_vendored.py:92 SOURCE_HOSTS`, `scripts/check_vendored.py:93 SOURCE_REPOS` | Swapped header shipping silently. Digest proves bytes, not origin; commit+host+repo bind reviewed upstream. Rewriting digests to match is a reviewed-diff gate, not prevented by code alone. |
| SBOM components keyed to upstream `pkg:github` repositories | `scripts/gen_sbom.py:338 purl`, `scripts/gen_sbom.py:761 purl`, `SBOM.cdx.json:280 purl` | A `pkg:generic` component naming no repository a GHSA/OSV scanner can match, so a known-vulnerable vendored header reads clean; the unversioned `c89atomic` section claiming a fabricated `@unknown` release instead of a versionless purl. Owner/repo come from the recorded Source (already host/repo-restricted); a non-GitHub source fails generation rather than losing its namespace |
| Capture ring bounded, pre-allocated, no allocation on audio thread | `src/engine/input.zig:33 max_buffer_bytes`, `src/engine/input.zig:146 captureCallback` | Unbounded mic retention, callback allocator stall. Does not mitigate consent/privacy. |
| Handle-stream RIFF size rejection, 256 MiB | `src/api/stream.zig:173 BadRiffSize` | Handle-named stream allocating past cap from lying RIFF body. Handle itself is caller-trusted. |
| `AIL_sprintf` output ceiling, 4096 | `src/bindings/c_impl.c:49 AIL_SPRINTF_MAX` | Unbounded formatted output length. Over-long output refused whole (empty result); a caller buffer smaller than the documented 4096 still overruns on short output, which the length-less ABI cannot prevent. |
| Log cap, 64 MiB; staged/spill emit (no per-record disk write) | `src/utils/logger.zig:17 max_log_bytes`, `src/utils/logger.zig:68 log_stage_bytes`, `src/utils/logger.zig:76 log_spill_bytes`, `src/utils/logger.zig:992 emit` | Unbounded debug log growth (capped on disk) and a synchronous disk wait per record on game/audio threads. Records stage (8 KiB), spill in order past a full stage, and drop counted once on stderr when the spill is full or the lock is contended (`src/utils/logger.zig:999 tryLock`); both buffers drain only at `deinit`, so a crash loses staged records, and at drain the cap is re-checked so bytes staged while under it cannot write past `max_log_bytes` (over-cap bytes drop whole, no split record) (`src/utils/logger.zig:943 flushStageLocked`). The Windows `OutputDebugStringW` sink (`src/utils/logger.zig:1014 OutputDebugStringW`) is capped at the same 64 MiB of wide units (`src/utils/logger.zig:24 max_debug_stream_units`, spent counted at `src/utils/logger.zig:1017 debug_stream_offset`, reset by `deinit` at `src/utils/logger.zig:543 debug_stream_offset`) and goes silent past the cap while file and console continue; records there go to any local debug listener, sanitized like the file. |
| `AIL_mem_write` owned-growth cap, 256 MiB | `src/api/v8.zig:681 max_file_load_bytes` | Owned in-memory stream doubling realloc past the file-load bound; close copy in `AIL_mem_close` then bounded by capped length |
| `AIL_mem_read`/`AIL_mem_prints` past-bound refusal, whole | `src/api/v8.zig:641 max_file_load_bytes`, `src/api/v8.zig:630 max_file_load_bytes`, `src/api/v8.zig:668 max_file_load_bytes` | A lying read count or over-long string clamping to the 256 MiB bound and copying toward it past a short caller destination (the write side already refused whole); within the bound the copy is still sized by the count, so destination extent stays caller-contract |
| Repeat `AIL_lock_channel` returns held channel | `src/engine/midi.zig:1006 lockChannel` | A retried or double lock during init allocating a second slot per call until one driver claims all 15 lockable channels (channel 9 excluded) and every other driver's lock answers -1 for the process life; the repeat check runs first under the same lock, so racing repeats still claim at most one slot |
| Orphaned sample nodes/source released at driver close; persist backing freed on clear | `src/engine/digital.zig:388 orphanAtDriverClose`, `src/engine/digital.zig:410 reverb_node`, `src/engine/digital.zig:429 stream_active`, `src/engine/miles_events.zig:512 g_persists.deinit` | A sample orphaned by driver close leaking its reverb/low-pass node allocations (later release cannot reach them, `driver_is_dead` skips the rewire) or deiniting a streaming base whose sound is gone; a cleared Miles persist list retaining its 512 KiB backing array at the 65536 ceiling until the next grow |
| Omitted mixer source named, not silent | `src/api/digital.zig:770 decodeAdpcmSource`, `src/api/digital.zig:841 AIL_process_digital_audio`, `src/engine/audio_encoding.zig:85 copyLePcm16Owned` | A 16-bit source whose copy is refused/OOM or a lying-length ADPCM source omitted from `AIL_process_digital_audio` reading as silence from a mix still reporting success; the refusal now logs the source (mixer also sets `AIL_last_error`), and `copyLePcm16Owned` logs its allocation failure |
| Shellcheck/contributor verify scoped to own tarball | `scripts/check_toolchain_pins.py:492 shellcheck_verify_problems`, `scripts/check_toolchain_pins.py:782 contributing_problems` | Deleting shellcheck's own `sha256sum -c` passing because the first (Zig) verify/extract pair in the file satisfied an unscoped search; same shape for the contributor setup block, where the uv check covered shellcheck's tar. Both now anchor `sha256sum -c` and `tar` between that tarball's download and extraction |
| ADPCM/ASI compress+decompress declared-size caps, 256 MiB | `src/api/digital.zig:1235 max_file_load_bytes`, `src/api/digital.zig:1314 max_file_load_bytes`, `src/api/rib.zig:900 max_file_load_bytes` | Header-derived `data_len`/`samples` driving slice reads or output allocation past the bound |
| IMA `fact` count clamped/refused to block-derived extent | `src/engine/audio_detect.zig:392 derived_max`, `src/engine/audio_encoding.zig:131 max_total`, `src/api/digital.zig:1352 target_bytes` | A lying `fact` sample count inflating the wrapped header alone (decoder then trusts it over the blocks present), sizing the decompress output/zero-extension past the decoded frames, or reporting a sample count the data cannot hold; `wavInfoBounded` clamps the report, `wrapAdpcmInWav` refuses an unholdable total, `AIL_decompress_ADPCM` caps its target at `decoded.len` |
| Mixer source copy/decode bounded to reached prefix | `src/api/digital.zig:761 reachedFrames`, `src/engine/audio_encoding.zig:411 decodeWavToPcmFrameLimit` | Whole-source copy/decode per `AIL_process_digital_audio` call for frames past the dest-bounded output the mix can reach; sequential decode stops at the frame limit, yielding the same prefix bits, so a long source costs decode/copy only to the reached extent |
| Caller C strings read with bounded terminator search at every game-facing entry point | `src/utils/limits.zig:57 boundedCString`, `src/utils/limits.zig:55 max_caller_string_bytes`, `src/api/filter.zig:47 boundedCString` | An unterminated or over-long game-supplied `[*:0]` string (filename, event/sound/bank name, label query, attribute name) scanning past the caller's buffer via unbounded `span`; `boundedCString` is byte-wise, caps identity strings at 64 KiB and paths at `std.fs.max_path_bytes`, and refuses with the entry point's failure value instead of matching. `AIL_DLS_open`'s filename is bounded at the path cap (`src/api/dls.zig:277 bounded_name`). Plugin names keep `boundedPluginString` (`src/rib/provider.zig:62 boundedPluginString`); remaining `span` sites scan only self-terminated strings (builtin name constant, own slot list, miniaudio description; cue label returns its bounded in-chunk slice `src/api/v8.zig:183 cueLabel`, POSIX env reads are bounded `src/utils/logger.zig:484 boundedCString`) |
| Soundfont load/unload serialized, size read under same lock | `src/engine/midi.zig:807 loadSoundfont`, `src/engine/midi.zig:885 loadSoundfontImage`, `src/engine/midi.zig:991 unloadAllSoundfont`, `src/engine/midi.zig:397 soundfontSize`, `src/api/dls.zig:224 soundfontSize` | Two concurrent repeat loads passing the already-loaded check twice, installing a second bank, closing the handle the game holds and resetting refs; an unload/load interleaving between check and swap; `AIL_DLS_get_info` tearing the recorded size against a concurrent swap. One hold covers check+load+install (filename and image forms), unload clears source+size in one hold, displaced close waits outside; size reads through the same lock |
| Sample start claimed once by compare-exchange | `src/engine/digital.zig:2549 cmpxchgStrong`, `src/engine/digital.zig:3652 cmpxchgStrong`, `src/api/digital.zig:330 AIL_start_sample`, `src/api/3d.zig:146 AIL_start_3D_sample` | Concurrent duplicate `AIL_start_sample`/`AIL_start_3D_sample` calls both reading `is_started=false`, each rewinding/re-seeding loops and firing SOB (one play per thread). The claim is one CAS, not load-then-store; loser falls out. Pinned by `src/main_test.zig:4796 test` |
| Sample resume claimed once by compare-exchange | `src/engine/digital.zig:2679 cmpxchgStrong`, `src/engine/digital.zig:3734 cmpxchgStrong` | Concurrent duplicate resumes of a paused, stopped, fresh, or done voice (`pause()` clears `is_started`, so the paused case claims here too) each calling `ma_sound_start` on one voice; the claim is one CAS as in start, and a failed or uninitialized start releases it with the flags unchanged so a retry can still start |
| Typed MIDI size (measured vs unmeasurable) | `src/engine/audio_detect.zig:105 MidiSize`, `src/engine/audio_detect.zig:110 detectMidiSize`, `src/api/midi.zig:58 detectMidiSize` | A flat-`usize` sentinel conflating a measured 16 MiB image with `unmeasurable`, refusing the valid image and misreporting it streaming; `.sized` is usable at any measured extent (sentinel included), `.unmeasurable` has no length to slice and is refused |
| Decoder length-hint reservation capped at decoded bound | `src/api/rib.zig:978 hint`, `src/engine/audio_encoding.zig:428 hint` | Header claiming hours of PCM in a kilobyte image driving `ensureTotalCapacity` to commit the claimed extent up front; append loop alone never bounded the reservation |
| Miles event-variable name caps | `src/engine/miles_events.zig:67 max_vars_per_system`, `src/engine/miles_events.zig:423 max_event_variables` | Distinct game/bank-supplied variable names growing one owned key per name for process life; new names refused past cap, updates to stored names still work |
| Whole-file write sync before success report | `src/utils/fs_compat.zig:277 writeAll` | `close` is void, so failed flush at close reading as stored bytes for `AIL_file_write`/WAV/temp-image writers reporting through this return |
| 3D auto-update toggle repeat check under `registry_mutex` | `src/engine/digital.zig:3427 setAutoUpdate`, `src/engine/digital.zig:3434 auto_update`, `src/api/3d.zig:494 AIL_auto_update_3D_position`, `src/api/3d.zig:594 AIL_3D_auto_update_position` | Two concurrent enables appending twice to `auto_samples_3d`: the second `auto_list_index` orphans the first slot, a later disable misses it, `serve()` walks a manual handle, and the count never returns to zero. Repeat off still no-ops; direct flag writes bypass the list by design (`src/engine/digital.zig:947 auto_samples_3d`) |
| Log configuration echo outside the per-record budget; truthful append claim | `src/utils/logger.zig:566 max_config_echo_bytes`, `src/utils/logger.zig:591 would`, `src/utils/logger.zig:657 max_config_echo_bytes` | The longest accepted `OPENMILES_LOG_PATH` dropping the only resolved-configuration record a logging-off run gets, and a logging-off or open-failed run claiming to append to a file it never wrote, misdirecting support diffs. The in-log record stays inside `max_log_body_bytes` (`src/utils/logger.zig:636 max_log_body_bytes`) |
| Fuzz harness over every export that takes input | `src/fuzz_all_test.zig:34 test` | Regression coverage on the export surface |
| Native-path fuzz harness | `src/fuzz_native_test.zig:243 test` | Regression coverage on non-Windows paths |
| Miles event-enqueue fuzz harness | `src/fuzz_native_test.zig:1681 test` | Crafted event strings driving the instance list, the cache and persist sets, and the per-label caps |
| Export-parity and unit suites | `src/main_test.zig:24 test`, `src/api_coverage_test.zig:67 test` | ABI regressions |

Single points of failure:

- `fileCallbackReadAll` (`src/utils/file_io.zig:97 fileCallbackReadAll`) turns a
  VFS-reported file length into an allocation (`fileCallbackReadAllMalloc`
  at `src/utils/file_io.zig:112 fileCallbackReadAllMalloc` for the `AIL_file_read`
  null-`dest` form); the direct-filesystem branch of `readWholeFile`
  (`src/utils/file_io.zig:160 readWholeFile`) carries its own check, and
  `fileCallbackReadAllInto` (`src/utils/file_io.zig:128 fileCallbackReadAllInto`)
  is the `dest` form with no destination length. `fileCallbackReadAll`
  re-checks
  `max_file_load_bytes` itself (`src/utils/file_io.zig:87 max_file_load_bytes`)
  instead of inheriting a cap from `readWholeFile`
  (`src/utils/file_io.zig:160 readWholeFile`), which returns the VFS result at
  `src/utils/file_io.zig:166 fileCallbackReadAll` before its own direct-path check at
  `src/utils/file_io.zig:184 max_file_load_bytes`. The duplication is deliberate and is
  what to re-verify: a cap added only to `readWholeFile` would leave the VFS
  boundary open, and a new whole-file read path that skips this function
  inherits no cap.
- `Provider.load` (`src/rib/provider.zig:222 load`) is the single choke point
  for every code-execution path, whether the module came from disk or the temp
  file; it validates only the final component's file kind
  (`src/rib/provider.zig:243 statFile`), so each caller-side gate (scan,
  direct-load path gate, temp-image write) is what stands in front of it for
  path safety. The pending-enqueue map (`src/engine/miles_events.zig:1292 g_pending_enqueue`)
  follows the section 7 pattern: capped at 256 live tokens
  (`src/engine/miles_events.zig:1300 max_pending_enqueues`), so a start-without-end loop
  stops gaining entries at the ceiling.
- The ELF fixup (`src/utils/dynlib.zig:146 applyElfFixups`) is the only
  in-tree parser that runs on a just-loaded plugin image before the OS
  loader returns; its bounds (`src/utils/dynlib.zig:88 programHeaderTableFits`,
  `src/utils/dynlib.zig:229 dyn_entries`) carry threat 4 alone.
- SBOM generation (`scripts/gen_sbom.py:870 main`) derives the inventory
  from `deps/README.md` provenance, `deps/SHA256SUMS` digests, the pip pins,
  the Makefile pins, and the workflow actions; a vendored file that stops
  recording provenance fails generation, and `--check` fails lint on a stale
  inventory.
- The C ABI shape: several exports take `(pointer, length)` with no way to
  validate the length, so those calls are only as safe as the game.

## 8. Abuse cases

Business-logic abuse, not memory corruption: an in-process caller behaving
correctly but against the module's interest. The module has no process quota,
rate limit, or per-session budget; the count caps below (banks, mixer buses,
and the registry caps in section 7) bound individual registries, not the process.

- **Aggregate bank memory is count-capped, not byte-capped, across distinct
  files.** The 256 MiB cap is per whole-file read, not per process. The bank
  registry refuses a new distinct bank past 256 loaded
  (`src/engine/soundbank.zig:46 max_loaded_banks`, enforced in
  `src/engine/soundbank.zig:80 max_loaded_banks`), bounding the slot count but
  not the bytes: 256 held banks retain 256 parsed metadata blocks
  (`src/engine/soundbank.zig:259 meta`), each up to the per-read cap. Repeating
  the *same* file does not accumulate: a second load of one path returns the
  loaded bank (`src/engine/soundbank.zig:110 registryAcquireBySource`), so the
  residual abuse needs 256 distinct paths with every handle kept open.
- **A redist directory pointed at a shared or download folder widens plugin
  execution.** `AIL_set_redist_directory` (`src/api/digital.zig:69 AIL_set_redist_directory`)
  records whatever the game passes and `loadAllAsi`
  (`src/engine/digital.zig:1280 loadAllAsi`) loads every plugin extension
  there. The game is not restricted to its own directory, so a game honouring a
  per-user or downloaded content path opens a plugin execution path the user
  did not install. The rescan-on-change check (`src/root.zig:1329 unchanged`)
  skips re-walking a re-set identical path, but a game alternating between two
  paths re-walks both.
- **Write-path abuse through `AIL_WAV_file_write`.** The export creates or
  overwrites a caller-named file (`src/api/digital.zig:1185 writeWholeFile`).
  A game that builds the name from a level or save name turns a
  data-file-controlled string into a path: `isSafeWritePath` refuses `..`,
  forbidden codepoints, DOS-device/NTFS-stream/trailing-dot-or-space
  basenames, a leading `~`, and a UNC path
  (`src/api/digital.zig:1153 isSafeWritePath`, `src/utils/path_safety.zig:82 isSafeWritePath`),
  but an absolute or plain caller-chosen name without `..` still overwrites. The
  caller is in-process, so this is a confused-deputy case, not a remote one:
  the module becomes the write primitive for a string it did not validate.
- **Concurrent duplicate starts and repeat soundfont loads no longer
  double-fire.** Two threads racing `AIL_start_sample`
  (`src/api/digital.zig:330 AIL_start_sample`) once each read
  `is_started=false` outside any lock, each rewinding the voice and
  firing SOB; the claim is now one CAS
  (`src/engine/digital.zig:2549 cmpxchgStrong`) and the loser falls out.
  Concurrent repeat resumes raced the same way on a paused/stopped voice
  and each called `ma_sound_start`; resume claims by the same CAS
  (`src/engine/digital.zig:2679 cmpxchgStrong`,
  `src/engine/digital.zig:3734 cmpxchgStrong`), and a repeat event-system
  install/append no longer cycles the `g_root` list
  (`src/engine/miles_events.zig:995 systemListed`).
  Two concurrent repeat soundfont loads once both passed the
  already-loaded check and installed a second bank, closing the handle
  the game holds; loads/unloads now serialize under `soundfont_mutex`
  (`src/engine/midi.zig:807 loadSoundfont`). Both are in-process caller
  races (threat 10 scope), recorded here because a hostile but
  authenticated-adjacent caller is exactly the party that can race them;
  a caller that controls threads still cannot exceed the one-claim and
  one-bank outcomes. A repeat `AIL_schedule_start_sample` arming the mix
  time already on a started voice joined the same family: it re-ran
  `start()` (rewind, re-fire SOB) where `AIL_start_sample` twice is a
  no-op, so a retried or replayed schedule double-fired; it now no-ops
  on the armed time (`src/api/v9.zig:327 v9_schedule_time`), and only a
  different time starts anew.
- **Write-path abuse through `AIL_file_write`** (same shape, arbitrary bytes):
  the export overwrites a caller-named file (`src/api/file.zig:54 writeWholeFile`)
  with no extension allowlist, so a data-built name writes arbitrary bytes where
  `AIL_WAV_file_write` writes only a WAV. Ranked below the WAV form only
  because both need the same confused-deputy game.
- **No client-side-only enforcement exists to trust.** The module is neither a
  browser nor a wire protocol, so the "trust the client to enforce" class does
  not apply. `stream_background` (the undocumented MSS 6.1/6.5/6.6 export,
  `src/main.zig:967 stream_background`) is inert rather than trusted: it
  resolves to `mss_stream_background_stub`
  (`src/bindings/c_impl.c:95 mss_stream_background_stub`), an empty function no
  game references, so calling it changes no state. The nearest equivalent is
  the game trusting the module's own validation, which is why the parser bounds in
  [Mitigation map](#7-mitigation-map) are the whole file-input defence.
- **Microphone capture without module consent.** Any in-process caller reaching
  `AIL_open_input` (`src/api/input.zig:17 AIL_open_input`) and `AIL_set_input_state`
  (`src/api/input.zig:38 AIL_set_input_state`) can start capture; `AIL_input_info`
  (`src/api/input.zig:50 AIL_input_info`) returns only the frame count, so no
  shipped export reads the PCM out (section 1); the only gate is
  the OS capture prompt for the host process. A game or plugin never meant to
  record inherits the mic.
- **Unbounded work per call, bounded work per process.** Stream ring depth is
  clamped to the SDK range (`src/engine/stream_buffer.zig:127 clamped`) and mix
  operations are capped (`src/api/digital.zig:833 max_mix_operations`), but a
  caller can still make a decode take arbitrarily long with an arbitrarily long
  file within the 256 MiB cap; there is no timeout anywhere in the module.
  The caller-allocation exports are the partial exception: a claim past the
  256 MiB load bound is refused whole instead of reaching `malloc`
  (`src/api/memory.zig:17 AIL_mem_alloc_lock`), so an asset-derived size
  cannot drive a GiB allocation through those three exports, though repeated
  at-bound allocations still accumulate (section 7).
- **Plugin scan names are ceilinged before adoption.** `sortedPluginNames`
  retains at most 256 plugin names (`src/root.zig:556 max_scanned_plugin_names`);
  past the ceiling the scan stops logged
  (`src/root.zig:583 max_scanned_plugin_names`) and further plugins in that
  directory are not loaded, so a hostile directory cannot grow scan
  allocations past the adoption cap it would hit anyway. Residual: only the
  first 256 names in directory order are retained, so a plugin past the
  ceiling in a crowded directory never loads (one log line).
- **Mixer-bus exhaustion is bounded.** Before the cap, an `AIL_allocate_bus`
  loop (`src/api/v9.zig:250 AIL_allocate_bus`) grew the per-driver bus list
  without bound, one sound group per call, releasable only by
  `AIL_free_all_busses`. Allocation now stops at 64 per driver
  (`src/engine/digital.zig:884 max_mixer_buses`); past it `allocateBus` returns
  null (`src/engine/digital.zig:884 max_mixer_buses`). Residual: the cap is
  per driver, so multiple drivers multiply it, and 64 held groups stay retained
  until freed.
- **Pending enqueue tokens are capped at 256 live.** Each
  `AIL_enqueue_event_start` (`src/api/v9.zig:567 AIL_enqueue_event_start`)
  inserts one entry into `g_pending_enqueue`
  (`src/engine/miles_events.zig:1292 g_pending_enqueue`) until 256 live tokens
  (`src/engine/miles_events.zig:1300 max_pending_enqueues`); past the ceiling the token is
  returned untracked, with an error set and no entry retained
  (`src/engine/miles_events.zig:1300 max_pending_enqueues`). Entries leave only via
  `AIL_enqueue_event_end_named` (`src/engine/miles_events.zig:1292 g_pending_enqueue`) or
  null-name end, or `AIL_enqueue_event_cancel`
  (`src/engine/miles_events.zig:1292 g_pending_enqueue`), and shutdown clears leftovers
  (`src/engine/miles_events.zig:1352 clearPendingEnqueues`). A caller that starts and never
  ends/cancels holds at most 256 small entries, not an unbounded map.
- **Three blocking calls can hang the calling thread with no timeout.** Each
  hands control to code outside the module and blocks as long as that code does:
  - `LoadLibraryExW` (`src/utils/dynlib.zig:397 LoadLibraryExW`, in `open` at
    `src/utils/dynlib.zig:349 open`). A plugin whose `DllMain`
    blocks, or that imports a DLL blocking on load, never returns.
  - `ma_device_init` (`src/engine/input.zig:61 init`). A capture device another
    process holds exclusively can leave the open outstanding.
  - `FindFirstFileW` (`src/utils/fs_compat.zig:51 maybeResolveCaseInsensitivePath`).
    A network-mounted or unresponsive directory blocks the rescan calling it.

  Each reports its failure through `AIL_last_error` and a log line once it
  returns, and the load's cause is carried as a Win32 code rather than a
  bare "File not found"; none is bounded in time. The module has no timeout
  knob, so no configured value exists and none is invented here: a bound needs
  the call moved to a worker thread and joined, which changes what a game
  observes (a late return rather than an error) and is a design decision, not a
  patch. The proposed default, if added, is 5 s for the plugin load and 2 s for
  the device open and the directory walk, each logging the timeout and the
  abandoned operation.

- A hardened load falling back to plain search. Fixed: `DynLib.open` on
  Windows now uses restricted `LoadLibraryExW` flags and fails closed
  (`src/utils/dynlib.zig:397 LoadLibraryExW`); any future fallback reopens
  cwd/PATH dependency planting against an already-vetted plugin.
- A size query answering past the read bound. Fixed: `AIL_file_size` refuses
  past-cap on both branches (`src/root.zig:454 max_file_load_bytes`,
  `src/root.zig:489 max_file_load_bytes`); a new size spelling must forward
  to `ailFileSize` (`src/root.zig:431 ailFileSize`), not stat unchecked.
- Plugin scan allocations sized by directory contents. Fixed: the scan
  stops at 256 retained names (`src/root.zig:556 max_scanned_plugin_names`);
  a new directory-walking entry point that collects names before consulting
  a downstream cap reopens it.
- Unchecked multiply-and-narrow on the audio thread. Fixed: the mixer
  callback saturates the block count before narrowing
  (`src/engine/digital.zig:1112 total`), and a zero effective rate refuses
  to seek rather than rewinding to frame 0
  (`src/engine/digital.zig:345 effective`); a new callback-side count
  product needs the same saturating shape.
- Text cut mid-sequence at a buffer edge. Fixed: error copies and the debug
  sink cut on UTF-8 boundaries (`src/utils/logger.zig:268 scrubErrorCopy`,
  `src/utils/logger.zig:1029 utf8PrefixValid`); new fixed-buffer text copies
  need the same boundary rule.
- Concurrent duplicate toggle outside the lock. Fixed: `setAutoUpdate`
  re-checks the flag under `registry_mutex`
  (`src/engine/digital.zig:3434 auto_update`); a new toggle-then-append shape
  needs the repeat check inside the lock, not before it.
- Identity spelled three ways. Fixed: bank/event names and Windows (and
  macOS) bank paths fold Unicode case plus NFC (`src/utils/textkey.zig:338 eqlFolded`);
  a new identity lookup must fold, not ASCII-lower, or precomposed and
  decomposed spellings diverge between index and scan.

## 9. Response readiness

- Security-relevant events leave one trace: the debug log (`openmiles.log` on
  disk, plus stderr and, on Windows, the debug stream), off by default in
  release builds. No audit record names which bank, soundbank, or
  plugin image was loaded, and a failed load leaves only a log line.
  Startup failures that used to vanish now say so on stderr even with
  logging off: a `RIB_register_interface` refusal sets `AIL_last_error`
  (`src/api/rib.zig:47 setLastErrorFmt`), and a Windows log-init failure
  (unconvertible `OPENMILES_LOG_PATH` name, un-stattable opened log) reports
  on stderr (`src/utils/logger.zig:398 reportDebugIgnored` for the debug
  flag; the log-path failures print their own direct line and fall back to
  the default name) instead of reading as unset. With logging off there is still no persisted
  record to investigate from; stderr is the only trace.
- [SECURITY.md](../SECURITY.md) defines intake via private GitHub security
  advisory, required report contents, supported versions and scope.
  `CONTRIBUTING.md` requires landed changes to carry a changelog entry, tests
  and a `docs/API_STATUS.md` update. No triage priority is documented
  anywhere in this repository. Response
  still has no owner, triage SLA, disclosure deadline or embargo policy.

## Unmitigated threats, ranked

1. Unsigned plugin execution from the game directory (`src/root.zig:604 loadApplicationProviders`)
   and from any directory the game hands to `AIL_set_redist_directory`
   (`src/engine/digital.zig:1280 loadAllAsi`). Inherent to the compatibility
   target; a documented deployment note is the available mitigation.
2. `RIB_load_provider_library` loads a game-named anchored plugin path as code
   (`src/api/rib.zig:644 RIB_load_provider_library`). The path gate and
   already-loaded dedup match a scan
   (`src/utils/path_safety.zig:143 isSafeProviderLibraryPath`,
   `src/root.zig:751 findLoadedProviderByPath`); what remains is unsigned code
   execution from a data-built anchored path. (`RIB_free_provider_library` on
   a driver-list provider unlinks it from every live driver's list; the
   driver-table walk is a stack copy capped at `max_tracked_drivers`
   (`src/root.zig:840 snapshot_buf`), so no snapshot-failure fallback leaves
   a freed entry behind.) See
   [Plugin load without a scan](#4a-plugin-load-without-a-scan).
3. `AIL_WAV_file_write` overwrites a caller-named path
   (`src/api/digital.zig:1185 writeWholeFile`) with no extension check
   and no append; oversized length and `isSafeWritePath`-refused names are
   refused (`src/api/digital.zig:1149 max_file_load_bytes`, `src/utils/path_safety.zig:82 isSafeWritePath`),
   but an absolute caller-chosen path still overwrites. A hostile in-process
   caller already has the game's authority, so the exposure is a buggy or
   confused game overwriting a file it did not mean to name.
4. `AIL_file_read` writes the whole file into a caller-supplied `dest` with a
   raw `@memcpy` and no length argument (`src/root.zig:403 std.c.malloc` path
   and the `dest` branch above it), so a short buffer is overrun by the file
   length. The ABI passes no destination capacity, so the module cannot close
   this. `AIL_file_read_info` (`src/api/v9.zig:103 AIL_file_read_info`)
   forwards to the same write.
5. Loaded banks are capped (`src/engine/soundbank.zig:46 max_loaded_banks`): a
   new distinct bank past 256 is refused, so an unbounded stream of distinct
   `.BANK` files cannot grow the registry without bound. Each bank's metadata
   block is retained while held, and per-read 256 MiB is not a process budget
   for those bytes.
6. Pending v9 enqueue tokens are capped at 256 live
   (`src/engine/miles_events.zig:1300 max_pending_enqueues`,
   `src/api/v9.zig:567 AIL_enqueue_event_start`): one map entry per start
   until the ceiling, past which the token is returned untracked with an
   error and no entry retained (`src/engine/miles_events.zig:1300 max_pending_enqueues`),
   removed only by end or cancel (`src/engine/miles_events.zig:1292 g_pending_enqueue`).
   Residual: 256 small entries can be held for the process life by a game
   looping starts from data; shutdown clears them
   (`src/engine/miles_events.zig:1352 clearPendingEnqueues`).
7. No frame-count or duration limit on MP3 enumeration
   (`src/engine/mp3.zig:190 enumerateFrames`): bounded by the caller's loop, not
   the module.
8. `TMPDIR` chooses the directory the ASI image is written to
   (`src/api/rib.zig:257 TMPDIR`).
9. Debug logging of paths and asset names. A freshly created log is owner-only
   (`0600` on POSIX; `src/utils/logger.zig:292 log_file_permissions`), so a
   second local user cannot read it; a pre-existing log file keeps its
   permissions.
10. The `AIL_mem_*` in-memory stream family (`src/api/v8.zig:533 AIL_mem_close`)
   copies the whole stream into a second `malloc` on close. Owned growth is
   capped at 256 MiB in `AIL_mem_write` (`src/api/v8.zig:683 max_file_load_bytes`),
   bounding the close copy for owned streams; a view over caller memory
   (`AIL_mem_open` / `AIL_mem_create_from_existing`) is sized by the caller's
   pointer+length and uncapped. The residual is the caller-length shape of
   summary threat 10, not an unbounded grow.
11. `RIB_free_provider_library` on a driver-list provider unlinks it from
    every live driver's list (`src/root.zig:847 removeFirst`, via
    `unpublishProvider` at `src/root.zig:818 unpublishProvider`); the
    driver-table snapshot is a stack copy capped at `max_tracked_drivers`
    (`src/root.zig:840 snapshot_buf`), so it cannot fail and leave a freed
    entry in a non-last driver's list (`DigitalDriver.init` direct form).

## Threats per boundary (STRIDE)

Concrete classes per boundary above. A class absent for a boundary means no
entry point in the code makes it applicable.

- Game to DLL (section 1): spoofing, tampering, elevation not applicable
  in-process; caller holds game authority (threat 10). Repudiation absent,
  no audit record (section 9). Disclosure: `AIL_file_read` unbounded dest
  copy. DoS: audio-thread callbacks, timer thread.
- File or VFS to DLL (section 2): tampering is the whole surface;
  file-controlled lengths reach bounds chokepoints (`rdU32`, `copyString`,
  declared caps) or, for vendored decoders, none in this tree. DoS: per-read
  256 MiB caps bound one allocation, not the process (section 8). Disclosure:
  length-less pointer APIs reading to a header-declared bound past the caller
  buffer.
- Environment to process (section 3): tampering via TMPDIR/TMP/TEMP (threat
  12); disclosure via OPENMILES_DEBUG + OPENMILES_LOG_PATH (threat 11).
- Deployment artifact (sections 4, 4a, 5): elevation is the defining threat,
  unsigned plugin code runs as the game user (threats 2, 3). Tampering:
  temp-image write, sweep deletes by name shape. Spoofing: case-insensitive
  resolution in Provider.load can reach another file; the final component
  itself must be a regular file (`src/rib/provider.zig:243 statFile`). Identity: interface/entry names fold case plus NFC for
  registration, dedup, and lookup, so alternate spellings resolve the same
  registration (`src/api/rib.zig:101 eqlFolded`); a redist path past
  `MAX_PATH` units is refused whole, not stored as a prefix
  (`src/root.zig:1297 redistPathFits`).
  Tampering (build): ambient C-steering including the `PKG_CONFIG` family,
  uv-index, and git-location env steering a build or gate (section 4).
  DoS: blocking
  DllMain.
- Build to user (threat 13): tampering/spoofing via substituted zip;
  attestation before draft publish is the control, non-tagged builds have none.
  CI workflow artifacts (`upload-artifact`, `.github/workflows/ci.yml:544 uses`)
  are the same unattested class, not a release channel.

## History the code already demonstrates

Fixed classes likely to recur where the same shape survives:

- Unbounded registries refilled by distinct inputs. Bank registry capped at
  `src/engine/soundbank.zig:46 max_loaded_banks`; provider lists deduped after
  repeat loads accumulated `src/root.zig:751 findLoadedProviderByPath`;
  mixer buses capped per driver at `src/engine/digital.zig:884 max_mixer_buses`
  after an allocate loop could grow the node graph without per-bus release.
  Miles event variables capped per system (`src/engine/miles_events.zig:67 max_vars_per_system`).
  The same shape recurred in the live driver/device/stream tables and was
  capped the same way: drivers 64 per table (`src/root.zig:880 max_tracked_drivers`),
  capture devices 16 (`src/engine/input.zig:18 max_open_inputs`), Redbook
  handles 16 (`src/engine/redbook.zig:19 max_open_redbooks`), ASI streams 256
  (`src/engine/asi.zig:30 max_open_asi_streams`); a new open-without-close
  registry without a ceiling reopens it. The v9 pending-enqueue token map
  (`src/engine/miles_events.zig:1292 g_pending_enqueue`) is the capped instance: 256 live
  tokens (`src/engine/miles_events.zig:1300 max_pending_enqueues`), one entry per
  `AIL_enqueue_event_start` until the ceiling. Repeat-close forgiveness is bounded
  separately and evicts oldest-first (`src/utils/handle_registry.zig:49 max_tracked_handles`).
- Clamp-to-bound instead of refusal on a length-less read. `AIL_mem_read`
  and `AIL_mem_prints` clamped a lying count/string to the 256 MiB bound and
  copied toward it, where `AIL_mem_write` already refused whole; both now
  refuse past-bound whole (`src/api/v8.zig:641 max_file_load_bytes`,
  `src/api/v8.zig:630 max_file_load_bytes`). A new bounded copy that clamps
  before checking the destination extent reopens the overrun.
- Repeat-acquire exhausting a fixed slot table. A retried `AIL_lock_channel`
  allocated a second of the 15 lockable MIDI channels per call for one
  driver, answering -1 to every other driver for the process life; a repeat
  lock by the same owner now returns the held channel
  (`src/engine/midi.zig:1006 lockChannel`). A new acquire that does not check
  idempotence under its lock reopens it.
- Header-declared sizes trusted past a bare pointer. Bounded by type across
  DLS/WAV pointer paths (section 2); a new length-less export reopens it. Same
  shape in reservations: decoder-reported PCM length is capped before
  `ensureTotalCapacity` on both decode paths (`src/api/rib.zig:970 hint`,
  `src/engine/audio_encoding.zig:428 hint`); append-loop caps alone did not
  bound the upfront reservation.
- Temp/plugin path validation arriving after the loader. Exclusive owner-only
  temp creation, the sweep, and `isSafeProviderLibraryPath` post-date
  `Provider.load` `src/rib/provider.zig:222 load`, which then validated
  nothing itself (section 4a) and now refuses only a non-regular final
  component (`src/rib/provider.zig:243 statFile`); the gate later widened to whole-path
  codepoint/colon/UNC/component checks
  (`src/utils/path_safety.zig:22 hasForbiddenCodepoint`, `src/utils/path_safety.zig:52 hasNtfsStreamColon`, `src/utils/path_safety.zig:46 isUncPath`, `src/utils/path_safety.zig:168 component`).
- Discarded-argument setters. `MilesRegisterRand`
  (`src/api/miles.zig:448 MilesRegisterRand`) and siblings accept a pointer
  and drop it, repeating the stored-but-never-invoked callback shape above;
  a new setter added the same way inherits the silent no-op.
- Write-path gates arriving after the create. `writeWholeFile`
  (`src/utils/fs_compat.zig:323 writeWholeFile`) now stages through an
  entropy-named neighbour and refuses a symlink final component, re-checked
  just before the rename so a link swapped in during staging is not
  replaced, but `isSafeWritePath` (`src/utils/path_safety.zig:82 isSafeWritePath`)
  is still the only name gate in front of the staged write; a new
  write export that skips it reopens the traversal/UNC/`~` refusals.
- Log-path and log-cap checks arriving after the first open or drain.
  `OPENMILES_LOG_PATH` device names are now refused lexically before any
  open (`src/utils/logger.zig:180 isDeviceLogPath`), because the regular-file
  re-check runs only after an open that can block on a FIFO; staged log
  bytes now re-check the cap at drain rather than at emit alone
  (`src/utils/logger.zig:943 flushStageLocked`). A new sink or drain path
  that checks only at enqueue reopens either shape.
- Silent failure modes. Swallowed startup/temp/load errors recur; controls
  now report on stderr `src/api/rib.zig:324 reportTempDir` or AIL_last_error.
  `RIB_register_interface` logged its refusal but returned as if registered;
  it now also sets `AIL_last_error` (`src/api/rib.zig:47 setLastErrorFmt`), and
  Windows logger init failures (env-name conversion, opened-log `stat` at
  `src/utils/logger.zig:353 stat`) report on stderr (`reportDebugIgnored` at
  `src/utils/logger.zig:398 reportDebugIgnored` for `OPENMILES_DEBUG`; direct
  lines for `OPENMILES_LOG_PATH`) and keep the build default, the default
  log name, or the console-only sink. A new init path that swallows its error return
  reopens it.
- Enumeration cursor seeded past the table. Pre-v7 walks took the caller's
  `HMSSENUM` verbatim as an index, so `MSS_FIRST` (-1) read as a huge index
  and returned an empty walk; the shared `enumCursorIndex`
  (`src/root.zig:340 enumCursorIndex`) maps the sentinel
  (`src/root.zig:338 mss_first`) to 0. A new walk that indexes with the raw
  cursor reopens it.
- Callback slot re-read per event on the audio thread. MIDI prefix/trigger/
  sequence/event/timbre slots were loaded per event; they now snapshot once
  per render buffer (`src/engine/midi.zig:1566 prefix_callback_raw`,
  `src/engine/midi.zig:1600 timbre_raw`), so a mid-buffer re-registration
  applies next buffer. A new audio-thread callback read inside the event
  loop without a buffer snapshot reopens it.
- Transport check that covered workflows but not the setup copy. Curl
  `--proto`/insecure/`--max-time` hardening held the workflow downloads;
  `CONTRIBUTING.md`'s verbatim setup block was outside it. It is now in
  `download_transport_problems` (`scripts/check_toolchain_pins.py:1438 download_transport_problems`),
  so a bare `curl -fsSL` in the setup copy fails lint like a bare workflow
  curl. A new fetch placed outside the scanned files reopens it.
- Header-declared extent copied whole past a bare pointer. The WAV hint on the
  bounded-pointer load copied a fixed head from a size-less pointer whose RIFF
  size the allocation did not back (`src/engine/digital.zig:2215 wavSourceFormat`);
  it now parses the capped head in place, pinned by a guard-page test
  (`src/main_test.zig:4531 test`). A new size-less hint that copies a fixed head
  reopens it.
- Stale release record at a reused address. `Provider.load`
  (`src/rib/provider.zig:222 load`) returned without registering live, so a
  provider allocated at a released provider's address was never unloaded
  (`src/rib/provider.zig:310 trackLiveHandle`); a new load path that skips the
  live registration reopens the leak.
- Repeat close of a loaded library. std's close undefines the handle, so a
  second `DynLib.close` munmaps/dlcloses poisoned state; the `closed` flag
  (`src/utils/dynlib.zig:63 closed`) makes a repeat close a no-op. Its
  POSIX test pinned a fixed glibc soname and skipped on musl targets; it now opens
  the installed mock plugin (`src/utils/dynlib.zig:424 test`,
  `src/utils/dynlib.zig:439 mock`), so the double-close runs on musl too.
  A filtered binary without the install still skips rather than failing.
- Check-then-act outside the lock guarding the list it mutates. Concurrent
  `Sample3D.setAutoUpdate` enables checked the flag before `registry_mutex`,
  so both appended, the second `auto_list_index` orphaned the first slot, and
  a disable missed the duplicate (`src/engine/digital.zig:3434 auto_update`);
  the repeat check now runs under the lock, pinned by a concurrent-enable
  test (`src/main_test.zig:9212 test`). A new toggle that reads its
  flag before the lock reopens it.
- Configuration echo claiming the resolved file unconditionally. The log
  configuration line named the resolved path as appended to even on a
  logging-off run, which appends nowhere; it now distinguishes appending
  from would-append by whether this run opened the file
  (`src/utils/logger.zig:591 would`), and the stderr echo renders
  outside the per-record budget so the longest accepted path is not dropped
  (`src/utils/logger.zig:566 max_config_echo_bytes`). A new diagnostic that
  states resolved state as applied state reopens it.
- Unreadable gate input reading as a pass. Build/CI checks that swallowed
  a read failure (a missing export binary, a failed UML compile probe, an
  unreadable test source, a missing `git merge-base` answer, a failed
  unoptimized-step scan) passed as if the check had run; each now fails
  closed or refuses (`scripts/check_exports.py:105 carries`,
  `scripts/check_header.py:812 _CompileRun`,
  `scripts/check_test_collection.py:77 _read_src`,
  `scripts/check_release_version.py:348 _is_ancestor`,
  `scripts/check_build_modes.py:262 missing_unoptimized_steps`). A new gate
  that catches and continues reopens it.
- Directory/device stat length answering a size query. `ailFileSize` on
  the direct branch returned a directory's POSIX stat length, which a
  caller sizes a buffer from before the read fails on it; it now refuses a
  non-regular kind by `isRegularKind` (`src/root.zig:431 ailFileSize`,
  `src/root.zig:477 isRegularKind`, `src/utils/limits.zig:41 isRegularKind`).
  A new size spelling that stats without the kind check reopens it.
- Non-regular file at a whole-file read path, and unclassified stat
  kind accepted as regular. The shared open seam opened a FIFO (blocking
  the caller thread until a writer appears) or a directory (loading its
  stat length as a file image) at `readWholeFile` / `AIL_file_read` /
  `Sample.loadFromFile`; it now refuses a non-regular path by pre-open
  stat and by post-open kind check on the opened handle
  (`src/utils/fs_compat.zig:382 openFile`), a symlink to a regular file
  still opening. `isRegularKind` accepted `.unknown` where std.Io cannot
  classify, admitting a Windows junction through the staged-write
  pre-rename stat and the logger append gate; it now accepts only a
  proven `.file` (`src/utils/limits.zig:41 isRegularKind`). A new open
  path that bypasses the seam, or a kind predicate that accepts
  `.unknown`, reopens it.
- Allocation failure on the audio path. Group match collection allocated
  per call on the gameplay-frequency group operations; a failed heap spill
  now stops collecting, logs, and acts on the matches collected so far
  (`src/api/v9.zig:420 GroupMatches`, `src/api/v9.zig:418 heap_failed`)
  instead of stalling. A new per-call collection on that path without a
  no-alloc tier reopens it.
- Byte equality for identity names. Bank, event, WAV marker, and RIB
  interface/entry names compared byte-for-byte, so decomposed or
  differently cased spellings read as absent or as a second registration;
  they now fold Unicode case plus NFC (`src/utils/textkey.zig:338 eqlFolded`),
  with the bank name check folding the raw field bytes
  (`src/api/v8.zig:754 nameField`) and off-Windows, off-macOS paths folding NFC with
  case preserved (`src/utils/fs_compat.zig:165 pathEql`,
  `src/utils/textkey.zig:425 eqlNormalized`); macOS paths fold case like
  Windows (default APFS assumed, unprobeable here), so a case-sensitive
  volume's second case-differing load is refused (`build.zig:661 isDarwin`
  refuses every Darwin target today). A new name registry that keys
  on raw bytes reopens it.
- Sequence state carried across a reused handle. Loading a new file into an
  existing sequence handle reported the predecessor's bank select and
  controller shadow, and a seek past a bank select left the old bank
  reported; load now clears both (`src/engine/midi.zig:1965 channel_bank`),
  the seek arm feeds `channel_bank` (`src/engine/midi.zig:2193 channel_bank`),
  and `AIL_register_ICA_array` records controllers through the same shadow
  (`src/api/midi.zig:478 recordController`). A new load/seek path that
  skips the reset reopens it. The bend range rode the same reused
  handle and the same seek replay: a load kept the predecessor file's
  RPN 0 range (tsf's hard-coded 2), a seek past an RPN 0 event kept the
  range playback had reached, and the raw preference slot could be set
  past the RPN 0 domain for tsf to exponentiate to Inf; load and seek
  now seed every channel from the clamped preference
  (`src/root.zig:1504 mdiDefaultBendRange`,
  `src/engine/midi.zig:1980 tsf_channel_set_pitchrange`,
  `src/engine/midi.zig:2212 tsf_channel_set_pitchrange`). A new
  load/seek path that skips the bend seed reopens it.
- Half-repaired ELF image on an unnamed architecture. The fixup recopied
  writable segments on every Linux target but silently skipped rebasing
  where `relative_reloc_type` is null, loading pointers at link-time
  addresses; it now refuses a dynamic image there
  (`src/utils/dynlib.zig:219 relative_reloc_type`). A new arch-independent
  repair pass that skips silently reopens it.
- Unguarded manual install path beside a guarded one. `setup-tools` cleared
  uv index steering and checked its requirements digest, while the parity
  venv had only a manual recipe; `make setup-parity` now carries the same
  clearing and digest check (`Makefile:1055 setup-parity`,
  `Makefile:1058 REQUIREMENTS_SHA256`, `Makefile:1056 uv`). A new manual
  venv/install target without them reopens it.
- Host-separator path in gate diagnostics. Windows findings spelled
  `src\\engine\\asi.zig`, matching neither docs nor substring checks; gates
  now spell repo-relative paths with `/` via `rel_display`
  (`scripts/gate_common.py:176 rel_display`), filesystem access unchanged.
  A new diagnostic that formats a `Path` directly reopens it.
- Repeat lock allocating a fresh slot per call. A retried
  `AIL_lock_channel` allocated a second MIDI channel each time, so one
  driver retrying setup could claim all 15 lockable channels and every
  other driver's lock answered -1 for the process life; the repeat check
  now runs first under `locked_channels_mutex`
  (`src/engine/midi.zig:1006 lockChannel`). A new claim-then-check pool
  reopens it.
- Resources stranded by a dead driver, and cleared state retaining its
  backing. `orphanAtDriverClose` stopped the voice but left the orphaned
  sample's reverb/low-pass nodes and streaming source allocated and
  unreachable (`src/engine/digital.zig:388 orphanAtDriverClose`); it now
  releases them at close. Clearing the Miles persist list retained its
  ceiling backing (`src/engine/miles_events.zig:506 persistClear`); it
  now deinits. A new teardown that skips nodes reachable only through a
  dead graph, or a clear that retains capacity, reopens it.
- Fixed-buffer format failing silently at extreme finite values.
  `AIL_ftoa` returned an empty string for a finite float whose decimal
  expansion exceeds the 32-byte caller buffer; it now retries in
  scientific form and reports the residue (`src/api/v8.zig:491 bufPrint`,
  `src/api/v8.zig:495 AIL_ftoa`). A new fixed-buffer formatter
  without a shorter-form retry reopens it.
- Header sample count trusted over the bytes present. A lying IMA `fact`
  count inflated the wrapped WAV header alone and sized allocations/reports
  past what the blocks could decode; `wavInfoBounded` now clamps to the
  block-derived maximum (`src/engine/audio_detect.zig:392 derived_max`),
  `wrapAdpcmInWav` refuses an unholdable total
  (`src/engine/audio_encoding.zig:131 max_total`), and `AIL_decompress_ADPCM`
  never zero-extends past the decoded frames
  (`src/api/digital.zig:1352 target_bytes`). A new header-derived count that
  sizes an allocation or report without a block-derived ceiling reopens it.
- Unbounded `span` on a caller name pointer. The attribute-name exports
  scanned an unterminated `[*:0]` name with `std.mem.span` past the caller
  buffer; they now read through `boundedCString`
  (`src/utils/limits.zig:57 boundedCString`), capped at the 64 KiB
  caller-string bound and reading unknown past it. A new length-less name
  export that spans unbounded reopens it; `AIL_DLS_open`'s filename is
  bounded at the path cap (`src/api/dls.zig:277 bounded_name`). The same
  class then generalized: every game-facing filename, event/sound/bank
  name, and label query that used `std.mem.span` now reads through
  `boundedCString` at the identity (64 KiB) or path cap, including the
  log lines that formatted the raw pointer, so a new export spanning a
  caller `[*:0]` string unbounded reopens it. Remaining `span` sites
  scan only self-terminated strings (builtin name constant, own slot
  list, miniaudio description; a cue label returns its bounded in-chunk
  slice `src/api/v8.zig:183 cueLabel` and the POSIX env reads are
  bounded `src/utils/logger.zig:484 boundedCString`).
- Check-then-act race on a held object. Two concurrent repeat soundfont
  loads both passed the already-loaded check and installed a second
  bank, closing the handle the game holds and resetting refs; a racing
  unload/load could interleave between check and swap. Loads, unloads,
  and the recorded-size read are now serialized under `soundfont_mutex`
  (`src/engine/midi.zig:807 loadSoundfont`,
  `src/engine/midi.zig:991 unloadAllSoundfont`,
  `src/engine/midi.zig:397 soundfontSize`). A new soundfont path that
  checks-then-installs outside that lock reopens it.
- Load-then-store start claim. Two threads calling `AIL_start_sample`
  at once each read `is_started=false`, each rewinding the voice and
  firing SOB (one play per thread); the claim is now one CAS
  (`src/engine/digital.zig:2549 cmpxchgStrong`,
  `src/engine/digital.zig:3652 cmpxchgStrong`). A new start/stop flag
  written by load-then-store outside a CAS reopens it. The same race on
  resume (paused/stopped voices read `is_started=false` too) is now the
  same CAS (`src/engine/digital.zig:2679 cmpxchgStrong`,
  `src/engine/digital.zig:3734 cmpxchgStrong`); a new resume-shaped entry
  point that loads then stores reopens it.
- Repeat install splicing a list into itself. A retried Miles
  event-system install set `sys.next = sys`, cycling `g_root`: every walk
  hung and shutdown double-freed the system (a repeat append linking the
  tail to a member did the same). Both now no-op when the system is
  already listed (`src/engine/miles_events.zig:995 systemListed`,
  `src/engine/miles_events.zig:1003 installSystem`,
  `src/engine/miles_events.zig:1014 appendSystem`, test
  `src/engine/miles_events.zig:1639 test`). A new list-insert entry point
  that links before checking membership reopens it.
- Heap snapshot whose failure kept an alternate path. Snapshotting the
  capped timer registry (bulk start/stop/release) or the sequence table
  (MIDI-driver close) by heap copy meant an allocation failure skipped
  the operation or stopped sequences under the registry lock; both
  snapshots are now stack copies sized at the registry ceiling
  (`src/engine/timer.zig:318 snapshotTimers`, `src/root.zig:1842 snapshot_buf`),
  so no failure path remains. A new snapshot of a capped registry by heap
  copy reopens it.
- Gate exemption broader than its spelling, and a test gate that
  under-counted. `-Dsanitize=false` and `-Dmss-version=4x` exempted a
  shipped-mode run (now token-bounded:
  `scripts/check_build_modes.py:99 _UNOPTIMIZED_VERSION_RE`,
  `scripts/check_build_modes.py:100 _SANITIZE_RE`), single-quoted Python
  `zig build` argv dodge-read as no command
  (`scripts/check_build_modes.py:192 _python_argv_lines`), a duplicated
  test name masked its uncollected copy
  (`scripts/check_test_collection.py:98 duplicate_tests`), and a plain
  `return;` test guard passed unnamed
  (`scripts/check_test_skips.py:581 plain_return_problems`, with the
  Windows skip report now keyed by timing label at
  `scripts/check_test_skips.py:195 timing` and the POSIX double-close skip
  probed at `scripts/check_test_skips.py:252 double_close_problems`).
  A new exemption matched by substring, a new skip with no note, or a
  new declaration reusing a name reopens it.
- Sentinel-sized measured value refused as unmeasurable. The flat-`usize`
  MIDI sizer returned the 16 MiB streaming sentinel both for unmeasurable
  and for a measured image of exactly that size, so `AIL_init_sequence`
  refused the valid image; the typed `MidiSize`
  (`src/engine/audio_detect.zig:105 MidiSize`) separates the two. A new
  size-or-sentinel `usize` overloading refusal with a measurement reopens it.
- Mixer work scaled by source length, not output length.
  `AIL_process_digital_audio` copied/decoded each whole source though the
  dest-bounded mix reads only a prefix; it now bounds copy/decode to
  `reachedFrames` (`src/api/digital.zig:761 reachedFrames`). A new
  per-source decode/copy without a reached-prefix bound reopens the
  CPU/allocation amplification.
- Steering reintroduced through a gate helper parameter, and a PE field
  read whose pipeline failure read as short output. `deterministic_env`
  now refuses an `extra` naming a pinned/dropped variable
  (`scripts/gate_common.py:101 _PINNED_OR_DROPPED_ENV`); the packager
  `pe_read` runs pipefail so a failed `dd` surfaces instead of passing as
  empty output (`scripts/package_release.sh:313 pe_read`), and both workflow
  epoch pins clear ambient `GIT_*` first
  (`.github/workflows/ci.yml:69 GIT_`,
  `.github/workflows/release.yml:114 GIT_`). A new helper parameter or
  shell field-read trusting its input or command status reopens it.
- Epoch ceiling checked at some entries, not others, and a toolchain
  floor with no inventory. A `SOURCE_DATE_EPOCH` past the zip year field
  was refused by the packager alone, so `make`, the gates, and the shell
  rebuilds proceeded under a stamp packaging would reject (and a wrapping
  stamp would read silently wrong); the 4354819198 ceiling is now refused
  at `make`, in `deterministic_env`, and in `check_all_versions.sh` beside
  the packager (`Makefile:195 _epoch_over`,
  `scripts/gate_common.py:218 epoch`,
  `scripts/check_all_versions.sh:119 _epoch_digits`), with no 1980 floor
  where nothing stamps a zip entry and no ceiling on the raw `zig build`
  path, which stamps none. GNU tar and coreutils ran every extraction and
  digest check with no floor and no SBOM entry; both now carry floors
  beside accepted BSD builds and an SBOM component
  (`Makefile:777 TAR_MIN_VERSION`, `scripts/gen_sbom.py:206 TAR_MIN_VERSION`).
  A new entry point consuming an epoch or invoking tar/coreutils without
  the ceiling/floor reopens it.
- Single-word assumption on a multi-word filter. `make test1 <filter>`
  took only the second word, so `make test1 caller PCM` filtered on
  `caller` alone and dropped the rest to make's own error; every word
  after the goal now joins the filter, stubbed per-word with silent
  rules and reaching the recipe quoted from the environment, never as
  recipe text (`Makefile:242 TEST1_FILTER`). A new positional-filter
  goal that takes one word reopens it.
