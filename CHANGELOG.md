# Changelog

OpenMiles records notable changes using
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and releases using
[Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## Release process

- `build.zig.zon`'s `.version` is the single source of truth; bump it in the
  same commit as the change, never on the tag.
- Tag check requires `v<version>` to match `.version` exactly and
  `CHANGELOG.md` to have a non-empty `## [<version>]` (`## [Unreleased]`
  cannot substitute); workflow publishes that section verbatim.
- Before packaging, CI runs `make lint`, test suite, cross-compile, and checks
  for a 32-bit PE with core exports.
- Published versions are immutable. Retry pre-publication failures with
  `workflow_dispatch` on the same tag; both dispatch and tag pushes refuse
  already-released tags to preserve archives and `SHA256SUMS`. Ship fixes as
  new versions.
- Compatibility is per `-Dmss-version`. Swept builds
  (`scripts/check_all_versions.sh`: `3`, `4`, `5`, `6.1`, `6.5`, `7`, `8`,
  `9`) match reference `mss32.dll` with zero missing exports; lower counts
  break compatibility and must be listed under **Breaking**. `6`/`6.6` (66)
  and `6.0` (60) lack reference DLLs; `scripts/check_header.py` checks them
  against the export table and `scripts/check_versions.py` requires every
  value to be swept or listed unswept with a reason.
- Under `0.x`, SemVer promises no stability: minor or patch bumps may break
  behaviour (0.10.16 broke the Zig API in a patch). The export table is the
  contract (`make check-header`, `make check-versions`). Name breaks and
  migrations in **Breaking**. From `1.0`, every `-Dmss-version` surface and
  `mss.h` struct layout is stable; changes require a major bump and
  **Breaking** entry.

## [Unreleased]

## [0.16.0] - 2026-12-28

### Added

- Website at <https://maci0.github.io/openmiles/>, built from `site/`. Its
  "Check a game" window reads a game's original `mss32.dll` or its program in
  the browser and names the `-Dmss-version` build it needs.
- State machine atlas: 77 machines under `docs/statemachines/`, each step
  cited to its source line, runnable at
  <https://maci0.github.io/openmiles/atlas/>.

### Changed

- The README opens with the installation steps and says that the release zip
  holds the MSS 9 build. No API, export or runtime behavior change since
  0.15.0.

## [0.15.0] - 2026-12-25

### Changed

- Condensed source comments, script headers and documentation, and re-aimed
  the threat model's line references to match. No API, export or runtime
  behavior change since 0.14.38.

## [0.14.38] - 2026-12-22

### Fixed

- Windows plugins at a relative path (a relative redist directory, or the
  test suite's `zig-out\bin\plugins\mock.asi`) load again. The restricted
  `LoadLibraryExW` search never looks in the current directory, so `open` now
  loads the absolute path; a bare module name stays a search and no longer
  adds the current directory as a DLL directory.
- The unterminated-string test hands `AIL_set_redist_directory` a run sized to
  the path limit. On Windows that limit exceeds the 64 KiB run it was given,
  so the bounded scan reached the guard page.

### Dependencies

- uv 0.14.0, ruff 0.17.8, PyYAML 6.0.5.

## [0.14.37] - 2026-12-15

### Fixed

- `RIB_type_string` on a `RIB_STRING` value copies the string, bounded,
  into its result buffer instead of returning the caller's pointer, so an
  unterminated string is no longer scanned past its allocation; it returns
  an empty string and logs when no terminator is in reach. Plugin
  interface names are scanned byte-wise to their bound instead of through
  a full-bound slice (`9e7f6d5`).
- `OPENMILES_DEBUG`, `OPENMILES_LOG_PATH` and `TMPDIR` are trimmed of
  Unicode spaces (no-break space, em space and the other separators), not
  only ASCII ones, so a padded export reads as its value (`c60ad15`,
  recorded here after the `0.14.36` cut).
- The gate scripts pass `ruff check` and `ruff format --check` again.

### Dependencies

- uv 0.13.15, ruff 0.17.7.

## [0.14.36] - 2026-12-13

### Changed

- Note-on velocity in `AIL_send_channel_voice_message` now reads the
  bit-identical `velocityGain` table (exported from `engine/midi.zig`
  through `root.zig`) instead of dividing `@min(b2,127)/127.0` per call.
  No behavior change: the table test in `engine/midi.zig` pins the
  lookup bits to the division for every byte value.

## [0.14.35] - 2026-12-13

### Fixed

- Re-anchor 81 stale `docs/THREAT_MODEL.md` references in
  `src/engine/digital.zig` (shift +2 from `dc7bdcf`) with
  `make update-threat-model`; all 1248 references now resolve.
- Correct the agent rules in `AGENTS.md` and
  `.github/copilot-instructions.md`: `make lint` runs
  `scripts/check_threat_model_refs.py` and
  `scripts/check_release_version.py` directly, not the
  `check-threat-model` / `check-release-version` make targets; the
  release-version gate also fails a tree with no git history (a
  `git archive` export), not only a shallow clone; and a post-cut
  change is cut by bumping `.version` in `build.zig.zon`, moving the
  notes under `## [<next>] - <date>` with footer compare links, and
  running `make update-sbom`, in the same commit.

## [0.14.34] - 2026-12-13

### Fixed

- The `MDI_DEFAULT_BEND_RANGE` preference (slot 26 in 9.x, 8 pre-9.0) now
  takes effect: a sequence load and a `setMsPosition` seek seed every
  tsf channel's pitch range from it (`mdiDefaultBendRange` in
  `src/root.zig`, clamped to the RPN 0 domain 0..127) instead of tsf's
  hard-coded 2 semitones, and a reload drops the predecessor file's
  RPN 0 range back to the preference the way it already resets the
  bank-select shadow. The default 2 is unchanged; only a game that
  sets the slot before loading (or seeking) now hears blends at the
  range it asked for.
- The Darwin-target refusal in `build.zig` now names every Darwin OS it
  refuses (macOS, iOS, tvOS, watchOS, visionOS), matching the
  `isDarwin()` check it guards, instead of reporting an iOS/tvOS/
  watchOS/visionOS target as an untested macOS build.
- The mixer source-points cast now states the bound that lets it fit
  `usize` on 32-bit x86-windows (`bd9cc3b`, recorded here after the
  `0.14.33` cut). No behaviour change.

### Changed

- Name division rounding and positive index guards (`dc7bdcf`, landed
  after the `0.14.32` cut with no entry before the `0.14.33` cut) and
  collapse copied fold, lookup, and fixture blocks (`dab0b30`):
  `@divFloor` spellings, `idx < len` guards, `routedChannel`, and
  `zeroWav16`. No behaviour change intended.

## [0.14.33] - 2026-12-13

### Fixed

- `SOURCE_DATE_EPOCH` past 2107-12-31 (4354819198), which the release
  packager refused as a zip stamp that wraps to 1980-2064, is now refused
  at parse/entry time by `make`, `scripts/gate_common.py` gates, and
  `scripts/check_all_versions.sh` too, with the same bound named; the
  unset default (HEAD commit time, 0 for gate subprocesses) is unchanged.
- A MIDI file with a zero header division (ticks per beat) is refused
  instead of dividing by zero for milliseconds-per-tick, whose undefined
  cast aborted sanitizer builds
- A SoundFont whose pdta LIST declares a size under its type, or whose
  chunks carry RIFF pad bytes tsf does not skip, is refused up front
  instead of validated as a different image than tsf parses; tsf itself
  now skips sample and instrument indexes past their tables instead of
  reading heap past the allocation as sample bounds

### Changed

- The README configuration table now names the `OPENMILES_LOG_PATH`
  refusals the code already applied: a device name (`NUL`, `CON`,
  `/dev/null`) is refused instead of writing the log there, and an
  existing symlink or non-regular file at the path is refused and leaves
  logging console-only. `make check-config` pins both refusals in code
  and README so either can no longer drift alone.

## [0.14.32] - 2026-12-13

### Fixed

- `make test1 caller PCM` now runs the test whose name contains both words
  instead of the first word only, and a successful `make test1` ends on the
  test summary rather than a stray `Nothing to be done` line for the filter
  word.

### Changed

- Move the elapsed counters (`getMsCount`/`getUsCount` and the 64-bit
  forms, with `useVirtualClock`/`useRealClock` and the startup-time base)
  from `src/root.zig` into the leaf `src/utils/clock.zig`, following the
  `limits.zig`/`error_state.zig` pattern. `src/engine/miles_events.zig`
  no longer imports the root hub (it needed only `getMsCount64`, for the
  instance stamp the api/ expiry polls pass in); `src/root.zig` re-exports
  every moved name under its public spelling. No behaviour change.

## [0.14.31] - 2026-12-13

### Fixed

- 32-bit x86 targets (`x86-linux`, `x86-windows`) build again, for every
  `-Dmss-version` (3, 4, 5, 6, 6.0, 6.1, 6.5, 6.6, 7, 8, 9): the
  sequence volume-fade key used a 64-bit atomic that does not compile
  without native 64-bit atomics, and a mixer source length assigned a
  `u64` count to a `usize` field. `Sequence.volume_fade_key` moves to
  the split-halves `AtomicU64.claim` seeklock, so a repeated faded
  `AIL_set_sequence_volume` still arms only one fade, and
  `AIL_process_digital_audio` casts the copied-points count to `usize`
  (it is bounded by the source length). The Darwin refusal now covers every
  Darwin OS (ios/tvos/watchos/visionos), not only macos.
- Playback rates stay exact and frame conversions round to nearest:
  the app-set rate is held as an integer (`target_rate`) instead of
  an `f32`, which lost whole Hz above 2^24 (16777217 read back as
  16777216, `maxInt(i32)` as 2^31), and the sequence cursor/length
  and the instance start-offset conversions round instead of
  truncating (1.9 ms at 44100 is 83.79 frames, 22073 samples is
  500.5 ms). Recorded here, in the next version after the
  `0.14.30` cut, for the change that landed before that cut with
  no entry (`b63e4eb`).

## [0.14.30] - 2026-12-13

### Fixed

- Ambient uv/pip cache, tool and install-target steering
  (`UV_CACHE_DIR`, `UV_TOOL_DIR`, `PIP_CACHE_DIR`, `PIP_TARGET`,
  `PIP_USER`) is now dropped for gate subprocesses and unexported by
  `make`, beside the index steering already cleared, so a poisoned
  cache cannot satisfy a hash-pinned install without a fetch.
- POSIX `OPENMILES_DEBUG` and `OPENMILES_LOG_PATH` reads in
  `init` (`src/utils/logger.zig`) now use the bounded terminator
  search (`boundedCString` in `src/utils/limits.zig`, capped at
  `max_echoed_debug_value` characters and `max_log_path_bytes`
  respectively) instead of an unbounded `std.mem.span`: an
  unterminated or oversized export no longer scans past the
  environment block. Oversized values are refused the same way as
  on Windows (an ignored-debug notice, or the `>= max_log_path_bytes`
  refusal arm).
- `cueLabel` (`src/api/v8.zig`) now returns a bounded slice ending at
  the in-chunk NUL instead of a `[*:0]const u8` a later `mem.span`
  rescanned: a lying RIFF length can no longer drive the
  `AIL_WAV_marker_by_name` compare past the caller's buffer. The
  by-index caller re-derives the sentinel pointer from that slice,
  whose NUL is inside the chunk, so `AIL_WAV_marker_by_index` output
  is unchanged.
- Repeating `AIL_schedule_start_sample` with the mix time already armed
  no longer restarts the sample or re-fires its start-of-buffer
  callback; a different mix time still starts anew.

## [0.14.29] - 2026-12-13

### Fixed

- Re-running `MilesStartupEventSystem`/`MilesAddEventSystem` helpers
  (`installSystem`/`appendSystem`) and sample resumes is now safe:
  installing an already-listed event system no longer splices it into
  the list twice (a cycle hanging later walks and double-freeing at
  shutdown), and concurrent `AIL_resume_sample`/`AIL_resume_3D_sample`
  calls claim one start instead of each calling `ma_sound_start` on the
  same voice.

### Changed

- `tickAllTimers`, `startAllTimers`/`stopAllTimers`/`releaseAllTimers`
  and the `closeMidiDriver` sequence walk and the timer and sequence
  registry snapshots copy into fixed-size stack buffers (the registries
  are capped at `max_registered_timers` and `max_tracked_sequences`)
  instead of allocating per call, so no allocation-failure early-out
  or stop-under-lock fallback remains on those paths. Output unchanged.

## [0.14.28] - 2026-12-13

### Fixed

- Cut in `9af8b10` for the event-system install and sample-resume
  repeat safety above, previously recorded here.

## [0.14.27] - 2026-12-13

### Fixed

- Whole-file reads now name a failed re-stat separately from a size
  change (`sameLengthAfterRead` in `src/utils/limits.zig` returns
  `error.StatFailed`): `Sample.loadFromFile`, `readWholeFile` and
  `ailFileRead` (behind `AIL_file_read`) log "cannot re-stat" for the
  former and "changed size" for the latter. Both still refuse the image.
  ELF fixup failures in `src/utils/dynlib.zig` now log the cause (open,
  read, magic, class, byte order, header table, segment recopy) instead
  of one generic line.

- RIB interface lookups log a failed name fold instead of reading it as
  a miss: `Interface.tokenFor`/`tokenForType` in `src/rib/provider.zig`
  log the lookup name and the fold error when a name past the 128-byte
  stack scratch cannot be folded (out of memory), so a registered entry
  is distinguishable from an absent one in the log.
- An unterminated C-string field in an event step now logs why the step
  is refused: `EventConstruct.fieldCStr` routes the refusal through
  `markFailed`, so `close()` still refuses the truncated build and the
  log names the cause instead of dropping the step silently.

### Changed

- `tickAllTimers` copies the timer registry into a fixed stack buffer
  instead of allocating a snapshot per call. Output unchanged.
- `ailFileRead` uses one re-stat outcome for the caller-buffer and
  owned-buffer cases. Output unchanged. The dead `openmiles.atomic64`
  re-export is gone; `src/utils/atomic64.zig` stays for its direct
  importers.

## [0.14.26] - 2026-12-13

### Fixed

- `SBOM.cdx.json`: vendored and bundled headers now key to their
  upstream repositories (`pkg:github/...`), and the unversioned
  `c89atomic` section no longer claims a fabricated `@unknown` release.
  `deps/README.md` records the SFZero credit in `tsf.h`'s banner.
- Attribute-name entry points (`AIL_filter_attribute`,
  `AIL_set_filter_attribute`, the stream/v7/stage/DLS/3D forms, and
  `AIL_find_filter`) read the game-supplied name with the bounded
  terminator search (`boundedCString` in `src/utils/limits.zig`, capped at
  64 KiB) instead of an unbounded `std.mem.span`: an unterminated name
  used to scan past the caller's buffer and now reads as an unknown
  attribute (0 / no-op / not found).
- Serialize `MidiDriver` soundfont loads and unloads under
  `soundfont_mutex`: a concurrent repeat load of the same file or image no
  longer passes the already-loaded check twice and installs a second bank
  (closing the handle the game holds and resetting the reference count),
  and a racing unload/load cannot interleave between the check and the
  swap. `AIL_DLS_get_info` reads the recorded size through the same lock.
- `AIL_process_digital_audio` copies/decodes only the source prefix the
  output can reach, not each whole source. Output bytes unchanged.
- A lying IMA ADPCM `fact` sample count no longer sizes allocations or
  reports: `wavInfoBounded` clamps it to what the blocks present can
  decode, `wrapAdpcmInWav` refuses a total the blocks cannot hold, and
  `AIL_decompress_ADPCM` never zero-extends past the decoded frames.
- A repeated `AIL_start_sample` from two threads at once claimed one play
  per thread, rewinding the voice and firing SOB twice; the start claim
  is now one compare-exchange, so concurrent duplicates start once.
- Threat model now records the post-0.14.24 controls it had not named:
  IMA `fact` count clamped/refused to the block-derived extent, mixer
  copy/decode bounded to the reached prefix, attribute names read through
  a bounded terminator search, typed MIDI measured/unmeasurable size, and
  the packager/gate steering hardening (`pe_read`, `deterministic_env`
  refusal, workflow `GIT_*` clearing). Anchors re-resolved after the
  intervening source drift.

## [0.14.25] - 2026-12-13

### Fixed

- Caller C strings no longer scan unbounded: every entry point that read a
  filename, event/sound/bank name, label query, or attribute name with
  `std.mem.span` now uses a bounded terminator search (`boundedCString`
  in `src/utils/limits.zig`, capped at `std.fs.max_path_bytes` for paths
  and 64 KiB for identity strings). An unterminated or over-long string
  refuses with the entry point's failure value instead of faulting or
  leaking past the caller's allocation, and the several log lines that
  formatted the raw pointer read the bounded slice. Game-supplied names
  now match the bound plugin-supplied names already had.

## [0.14.24] - 2026-12-13

### Fixed

- Threat-model `path:line anchor` references into `src/main_test.zig` and
  `src/utils/dynlib.zig` drifted by the lock/dynlib/skip-gate test
  tightening and now resolve again (`make update-threat-model`), so
  `make check-threat-model` no longer fails its nine stale anchors,
  naming the concurrent `setAutoUpdate`, guard-page WAV-hint, and
  dynlib double-close tests at their current lines.
- ASI stream attributes now fold like every other name registry
  (case-folded plus NFC): `output bits` answers the same as
  `OUTPUT BITS` instead of a silent 0.
- A raw `zig build` now refuses a set-but-invalid `SOURCE_DATE_EPOCH`
  (empty or non-integer), as the Makefile, `gate_common.py`,
  `package_release.sh`, and `check_all_versions.sh` already did: the
  bundled clang honours a valid epoch for `__DATE__`/`__TIME__` and
  silently ignores an invalid one (verified: both built green), so a
  misconfigured stamp fell back to the host clock unnamed. Shipped
  Markdown (`*.md`) is now pinned `eol=lf` in `.gitattributes` beside
  the SBOM: it rides the release zip and the `zig fetch` package
  verbatim, and a CRLF checkout (`core.autocrlf=true`) changed those
  bytes for identical sources.
- The release-version gate was red on a clean tree: `## [0.14.23]` was
  cut in `3dc404b`, but consumer-facing commit `f45d70f` (the
  `RIB_DATA_SUBTYPE` closed set in `src/api/rib.zig`,
  `src/rib/provider.zig`, and `src/root.zig`) landed after
  `## [0.14.22]` was cut in `c19d76f` with no CHANGELOG.md entry at or
  after it before the `0.14.23` cut, so the pre-cut check reports the
  section outrun by the code it claims to describe. This section
  records it in the next version instead of extending the cut
  section, and bumps `.version` past `0.14.23` in the same change,
  with the `TEST_VERSION` fallback and the SBOM regenerated to match
  (`build.zig.zon`, `tests/test_utils.h`, `SBOM.cdx.json`), as the
  Release process above prescribes. The change records the
  `RIB_DATA_SUBTYPE` naming (`f45d70f`), and the contributor-path
  fixes below. No runtime behaviour change in the `RIB_DATA_SUBTYPE`
  naming: the six subtypes keep their backing values and
  `RIB_type_string` formats them as before.
- CONTRIBUTING.md's Setup now carries a verified Zig install snippet
  beside the uv/shellcheck ones, so a fresh clone has one runnable
  route to the pinned compiler instead of hand-assembling the
  tarball URL and digest from the setup table and the Makefile.
- `make test1 <filter>` runs one filtered test with the filter as a
  positional argument, so a single-test loop needs no `FILTER=`
  variable spelling and covers `test`, `test-shipped`, and
  `test-baseline` through one name.

- Fix `make lint` failures: wrap the two 131-character workflow lines
  (`ci.yml`/`release.yml` `GIT_CONFIG_*`/`GIT_TRACE*` unset loops, now
  failing closed with `|| exit 1`) under yamllint's 120 limit, drop the
  `|| return 1` `pe_read` calls in `scripts/package_release.sh` that
  disabled errexit for `require_i386_pe` (SC2310; each read now rejects
  on width/value), capture `zip -v`/`objdump --version` before `head`
  so `pipefail` cannot SIGPIPE the version pins, clean the repeat
  archive on every exit in `release.yml`, and clear the seven ruff
  findings (extracted trap/judge helpers in `check_build_modes.py`,
  `list.extend` in `check_test_skips.py`, scoped ignores and a
  non-`token` loop name in the gate helpers).

### Changed

- `RIB_type_string` now switches on the named closed set
  `RIB_DATA_SUBTYPE` (`RIB_DEC`/`RIB_HEX`/`RIB_FLOAT`/`RIB_PERCENT`/
  `RIB_BOOL`/`RIB_STRING`, exported from `src/root.zig`) instead of
  bare subtype literals; any other word still takes the decimal arm,
  so no export or formatting behaviour changes.
- Extract the error buffers (`setLastError`/`setFileError` and friends) and
  the VFS whole-file reader (`readWholeFile`, `setFileCallbacks`) from
  `src/root.zig` into the leaf modules `src/utils/error_state.zig` and
  `src/utils/file_io.zig`, following the `limits.zig`/`clock.zig` pattern.
  `src/engine/asi.zig` no longer imports the root hub, and
  `src/engine/miles_events.zig` reaches the error setters by leaf path
  (its `getMsCount64` hub import stays: the expiry base is root's).
  `root.zig` re-exports every moved name under its public spelling;
  `last_error_buf`/`last_file_error_buf` are now pointer aliases to the
  leaf buffers (the `clock`/`global_allocator` pattern), so test reads
  take the alias directly instead of `&openmiles.last_error_buf`.
- Register `src/utils/error_state.zig` and `src/utils/file_io.zig` in
  `src/engine_test_root.zig` so their tests are collected.

## [0.14.23] - 2026-12-13

### Fixed

- Ambient `ZIPOPT`/`ZIP` Info-ZIP steering now rides the canonical
  ambient set held to one list across `build.zig`, `Makefile`,
  `gate_common.py`, `package_release.sh`, and `check_all_versions.sh`:
  `ZIPOPT=-0` changed archive compression (verified: steered bytes
  differ) and `ZIP` names the archive path, so a raw `zig build` refuses
  both, `make` unexports them, and gate subprocesses drop them, as the
  packager already unset them locally. `make check-install-set` now
  reads back the installed test mock plugin's ELF hardening
  (`bin/plugins/mock.asi`: `GNU_RELRO`, `BIND_NOW`, non-executable
  `GNU_STACK`, no `TEXTREL`) beside the shipped library's, so a bump
  dropping its stated RELRO flags fails the gate instead of shipping a
  partial-RELRO test plugin unnoticed.
- `Sample3D.deinit` no longer carries a second, unreachable
  `auto_update_count` decrement after `leaveAutoListLocked` already
  released the count: the trailing branch keyed on `auto_update`, which
  `deinit` clears before that call, so it could only be dead or a
  double-decrement.
- Both `mallocPcmWavOut` twins (`src/api/digital.zig`,
  `src/api/rib.zig`) now refuse a payload past the file-load ceiling or
  `u32` before `payload_len + 44`, instead of wrapping the total into an
  undersized `malloc` or truncating the reported output size, as the
  `AIL_decompress_ASI` call site already did.

## [0.14.22] - 2026-12-13

### Fixed

- `zig fetch` of a local tree no longer carries
  `scripts/__pycache__/*.pyc` in the fetched package:
  `build.zig.zon's` `.paths` lists `scripts/` file by file instead of
  as a directory, so bytecode a direct `python3 scripts/<gate>.py` run
  writes (only `make` runs pin `PYTHONDONTWRITEBYTECODE`) cannot ride
  along and change the package hash for identical sources.
  `make check-pins` now holds the list to the directory both ways. A
  direct `scripts/check_all_versions.sh` run also refuses a
  set-but-invalid `SOURCE_DATE_EPOCH`, as the Makefile and the release
  packager already did.
- A repeated faded `AIL_set_sequence_tempo` or `AIL_set_sequence_volume`
  no longer rebases or re-arms the running fade; a duplicate of the same
  request keeps the transition in progress.
- A padded `OPENMILES_LOG_PATH` (`" /tmp/om.log "`) is now trimmed before
  use, as `OPENMILES_DEBUG` and `TMPDIR` already trim theirs, instead of
  naming a file carrying the launcher's spaces; the length limit applies
  to the trimmed path.
- Ambient `GIT_CONFIG_*`/`GIT_TRACE*` environment no longer reaches any
  gate `git`: injected config (`core.fsmonitor` runs on `git status`)
  and trace-to-file redirection are dropped by `make`, the gate
  subprocess environment, and both shell rebuild paths, as the
  git-location variables already were. The Windows `OutputDebugString`
  log sink is capped at the file log's cap instead of running uncapped.

- The release-version gate was red on a clean tree: `## [0.14.21]` was
  cut in `75d34d8`, folding consumer-facing commits `2b73d65`,
  `360cb4f`, `621568a`, and `e30dd46` into its new section with no
  CHANGELOG.md entry at or after them before the cut, so the pre-cut
  check reports the section outrun by the code it claims to describe
  (`2b73d65` had landed after `## [0.14.20]` was cut in `4f20932`).
  Consumer-facing commits `b6f26ef`, `c657a16`, and `928bb2b` then
  landed after the cut and were folded into the frozen `0.14.21`
  section, and consumer-facing commit `39ce49b` likewise landed after
  the cut with no later CHANGELOG.md entry, so the post-cut check
  reports that section outrun too. This section records them in the
  next version instead of extending the cut section, and bumps
  `.version` past `0.14.21` in the same change, with the
  `TEST_VERSION` fallback and the SBOM regenerated to match
  (`build.zig.zon`, `tests/test_utils.h`, `SBOM.cdx.json`), as the
  Release process above prescribes. The changes recorded are the MIDI
  velocity clamp and filter `Order` rounding (`b6f26ef`), the
  digital-driver re-open ceiling (`c657a16`), and the sanitizer/linker
  hardening (`928bb2b`). This entry also records the SF2 validator
  bound (`1ad462b`), a consumer-facing commit in `src/engine/midi.zig`
  that landed after the cut with no CHANGELOG.md entry at or after it,
  the gate-index scrub (`f9a1aaf`, `scripts/gate_common.py`), the
  Zig-download verification and `c89atomic` SBOM inventory (`a3e65f3`,
  below), and the WAV chunk-walk alignment (`39ce49b`, below).

- The SF2 validator now bounds each region's summed address offsets
  the way tsf sums them (preset generators merged over instrument
  generators, coarse forms shifted by 15), refuses a zero-record
  table and a terminal instrument/sample operand tsf would read past,
  and refuses an empty extent whose summed end is zero (`1ad462b`).
  A malformed SF2 whose preset and instrument offsets each fit alone
  but together wrapped the start below zero previously reached tsf
  unchecked; it is now refused at load.
- A gate run directly no longer inherits ambient package-index
  steering (`UV_INDEX*`, `PIP_INDEX_URL`, and siblings) into its
  subprocesses: `deterministic_env` in `scripts/gate_common.py` drops
  the index set beside the C/tar/git steering sets, and
  `make check-pins` holds it there (`f9a1aaf`). No runtime behaviour
  change.
- The CONTRIBUTING Zig install row now names the pinned tarball and
  its `sha256sum -c` verification against the Makefile pins, as CI
  does, and the SBOM inventories the `c89atomic` section bundled in
  `deps/miniaudio.h` (unversioned, under the parent digest) beside
  the `dr_*` decoders (`a3e65f3`). No runtime behaviour change.
- A zero-size WAV chunk now advances by its header alone in both
  chunk walks (`39ce49b`), so `fmt ` and `data` searches reach the
  chunks past it instead of stopping.

- MIDI note-on velocity bytes above 127 scaled past unity gain (255 gave
  2.0); the velocity table and the raw MIDI path now clamp at 127.
- The filter `Order` attribute truncated its float value (2.9 gave order
  2); it now rounds to the nearest order.
- Re-opening the digital driver has a ceiling (`max_digital_driver_refs`):
  an open-without-close retry loop grew `DigitalDriver.refs` without
  bound and wrapped it to 0, where the next close freed a device still
  logically open. Past the ceiling the re-open returns null and leaves
  the count unchanged.
- Sanitizer steering via an ambient `UBSAN_OPTIONS`/`ASAN_OPTIONS` can no
  longer soften the `make sanitize` verdict: the Makefile pins
  `halt_on_error=1` for both runtimes, and a raw
  `zig build test -Dsanitize` refuses any other value, so a finding
  cannot print and pass. Test and harness executables now state
  `link_z_notext`/`linker_dynamicbase` like the shipped library, so a Zig
  default flip cannot silently drop text read-only/ASLR there either.
  No runtime behaviour change.

## [0.14.21] - 2026-12-13

### Fixed

- `AIL_set_error` copies at most the stored error-string length, so a
  null-terminated error string cannot run the copy past the global buffer;
  the bounds test is deterministic (`2b73d65`, `ff7198a`).
- A log path naming a device through an NTFS stream spelling (`"CON:stream"`)
  is refused as a device, its stem ending at `:` as at `.` (`360cb4f`).
- Active-sample polling, filter detach, and ended-token unmark each scan
  once instead of rescanning or shifting the list tail (`621568a`).
- `readWholeFile` logs the underlying open cause before narrowing it to
  `FileOpenFailed` (`e30dd46`).

## [0.14.20] - 2026-12-13

### Fixed

- The release-version gate was red on a clean tree: `## [0.14.19]` was
  cut in `9cbdd9a`, and consumer-facing commit `1a2d96e` landed after
  it with no later CHANGELOG.md entry, so the post-cut check reports
  the section outrun by the code it claims to describe. This section
  records that commit in the next version instead of extending the
  cut section, and bumps `.version` past `0.14.19` in the same change,
  with the `TEST_VERSION` fallback and the SBOM regenerated to match
  (`build.zig.zon`, `tests/test_utils.h`, `SBOM.cdx.json`), as the
  Release process above prescribes. This change also lands the
  security-review fixes recorded under `## [0.14.17]` below.

- The release packager's PE check now reads fields with `dd` + `od`
  (`scripts/package_release.sh`): `od -j`/`-N` are GNU-only, so a BSD/macOS
  host failed the check despite its `shasum`/`touch -t` fallbacks. A POSIX
  `TMPDIR` unset now defaults to `/tmp` instead of the game directory
  (`src/api/rib.zig`), matching `P_tmpdir`; a set-but-invalid `TMPDIR` is
  still reported and refused.

## [0.14.19] - 2026-12-12

### Fixed

- Path identity compares no longer allocate per compare: `pathEql` unifies
  separators in stack scratch on the short-path branch, and
  `eqlNormalized` folds into stack scratch like `eqlFolded`, both falling
  through to the owned heap fold past the scratch with the same result.
  No caller-visible behaviour change.
- The release-version gate was red on a clean tree: `## [0.14.18]` was
  cut in `6ef4f98`, and consumer-facing commit `b387762` landed after
  the `## [0.14.17]` cut in `f27ef16` with no CHANGELOG.md entry at or
  after it before the `0.14.18` cut, so the pre-cut check reports the
  section outrun by the code it claims to describe. This section records
  that commit in the next version instead of extending the cut section,
  and bumps `.version` past `0.14.18` in the same change, with the
  `TEST_VERSION` fallback and the SBOM regenerated to match
  (`build.zig.zon`, `tests/test_utils.h`, `SBOM.cdx.json`), as the
  Release process above prescribes. The change recorded is: a size-only
  decompress query no longer leaks the decoded WAV (`b387762`).

## [0.14.18] - 2026-12-12

### Fixed

- A padded `OPENMILES_LOG_PATH` naming a device (`" NUL"`, `"NUL "`,
  `"\t/dev/null"`) is now refused as a device instead of being installed
  as a log file: the device check reads the trimmed value, as
  `OPENMILES_DEBUG` and `TMPDIR` already trim their exports. Padding on a
  regular path is still kept. A gate subprocess no longer inherits
  `make`'s exported `FILTER`, so a direct gate run and a `make`-driven
  run drop the same ambient variables.

## [0.14.17] - 2026-12-12

### Fixed

- The offline mixer 8-bit destination forms now compute the floor codes
  by arithmetic shift instead of division (`afca343`, `src/api/digital.zig`):
  stereo writes `(v >> 8) + 128` per channel and mono writes it for the
  averaged frame, the same codes `@divFloor(v, 256) + 128` wrote. No
  caller-visible behaviour change; recorded here because `afca343`
  landed after the `## [0.14.16]` cut in `1975617` with no entry in
  `0.14.16`. This section also records the post-cut docs/test commits
  on this branch (`8088b56`, `c43ad97`, `2e1eeca`) and bumps `.version`
  past `0.14.16` in the same change, with the `TEST_VERSION` fallback
  and the SBOM regenerated to match (`build.zig.zon`,
  `tests/test_utils.h`, `SBOM.cdx.json`), as the Release process above
  prescribes.

- Whole-file writes and creates through an absolute path now take the
  same routes as their siblings: `createFile` retries the on-disk
  spelling on an absolute path as it already did on a relative one, and
  `writeWholeFile` renames through the absolute route instead of
  joining a rooted destination onto the current-directory handle. On
  Windows an absolute game path (`C:\Juegos\x.wav`) written at a
  differently-cased directory failed where the same relative spelling
  succeeded.
- `AIL_load_sample_buffer` no longer clamps an oversized whole-image length
  to `maxInt(i32)` before slicing the caller's buffer; a length past the
  256 MiB load bound refuses with -1, like the streaming path.
- The vendored TinySoundFont and TinyMidiLoader parsers refuse a
  file-controlled count whose byte size overflows `size_t` (reachable on
  32-bit builds) instead of allocating undersized, and an SF2 with an empty
  `phdr` table refuses the load instead of a negative preset count.

## [0.14.16] - 2026-12-12

### Fixed

- Ambient tar steering (`TAR_OPTIONS`, `GZIP`, `XZ_DEFAULTS`, `XZ_OPT`)
  is now held to the same five-copy drift check as the C-steering set:
  `AMBIENT_STEERING` in `scripts/check_toolchain_pins.py` names it, the
  Makefile carries it on the one `unexport` line, `gate_common.py` drops
  it for gate subprocesses, `build.zig` refuses it on a raw `zig build`,
  and both shell rebuild paths unset it (`package_release.sh` already
  did; `check_all_versions.sh` now does on a direct run, not only under
  `make`). A tar variable added to one copy only fails `make check-pins`
  instead of silently steering one path's extraction.
- `AIL_ftoa` returned an empty string for finite values whose decimal
  expansion exceeds 32 bytes (`floatMax(f32)` needs 39, the smallest
  subnormal 47): it now retries in scientific form, as the SDK's `%g`
  emits for such magnitudes, before reporting the buffer too small.
- Orphaned samples at driver close release their reverb/low-pass nodes
  and streaming source; `persistClear` frees its backing array.
- A reused sequence handle and a seek backward no longer report the
  predecessor's bank/controller state; `AIL_set_error` copies its
  message scalar-wise without reading past the stored length.
- The release-version gate was red on a clean tree: `## [0.14.15]` was
  cut in `eaf8ef2`, and consumer-facing commit `390083f` (comment-only
  wording in `src/engine/audio_detect.zig` plus the `src/fuzz_test.zig`
  suite header, and a plugin-scan correction in `docs/MSS_PLUGINS.md`)
  landed after the `## [0.14.14]` cut in `06aa881` with no CHANGELOG.md
  entry at or after it before the `0.14.15` cut, so the pre-cut check
  reports the section outrun by the code it claims to describe. This
  section records that commit in the next version instead of extending
  the cut section, and bumps `.version` past `0.14.15` in the same
  change, with the `TEST_VERSION` fallback and the SBOM regenerated to
  match (`build.zig.zon`, `tests/test_utils.h`, `SBOM.cdx.json`), as the
  Release process above prescribes. No behaviour change: the engine and
  test edits are comment wording only.

## [0.14.15] - 2026-12-12

### Breaking

- Zig API only (no exported C symbol changes; `make check-header` and
  `make check-versions` still pass): `openmiles.miles_events.matchFilter`
  was removed in `a016609`; it was `pub` at `v0.12.0` with no replacement
  under that spelling. C and DLL consumers are unaffected. Migrate:
  `matchFilter(inst, labels, filter)`, where `labels` was a
  null-terminated query or null, becomes
  `matchFilterSpan(inst, query, filter)`, where `query` is the spanned
  slice (`std.mem.span(labels)`), or `""` for null/empty (all). This break
  shipped in `a016609` after the `## [0.14.11]` cut with no entry in
  `0.14.12`/`0.14.13`/`0.14.14`; while `0.x`, a minor or patch bump may
  carry a break, and it is named here rather than inferred from the digit
  (see Release process).

### Fixed

- The offline mixer 8-bit destination forms now write the floor-shifted
  codes directly instead of through the removed `writeSample` helper
  (`607eed9`, `src/api/digital.zig`): stereo format 2 writes
  `divFloor(v,256)+128` per channel and mono format 0 writes it for the
  averaged frame, the same codes the branch it replaced wrote per sample.
  No caller-visible behaviour change; recorded here because `607eed9`
  landed after the `## [0.14.11]` cut with no entry in
  `0.14.12`/`0.14.13`/`0.14.14`.

## [0.14.14] - 2026-12-12

### Breaking

- Zig API only (no exported C symbol changes; `make check-header` and
  `make check-versions` still pass): `openmiles.ensureStartupTime` was
  de-published in `9d68c01` (now a private `fn` in `src/root.zig`); it was
  `pub` at `v0.12.0` with no replacement under that spelling. C and DLL
  consumers are unaffected. Migrate: startup time is established by
  `openmiles.startup()` and the clock entry points, which call it
  internally; drop external `ensureStartupTime()` calls. This break is
  recorded here rather than inferred from the patch digit (see Release
  process: while `0.x`, a minor or patch bump may carry a break, and it
  is named in **Breaking** with a migration).
- `Sample3D.resumePlayback` (and the C `AIL_resume_3D_sample` over it) no
  longer requires the paused flag: it starts a paused, stopped, fresh or
  done 3D sample (any state with `is_started` clear, as 2D
  `Sample.resumePlayback` does), where the pre-`f5253bd` body started
  only a paused one. A caller that relied on resume being a no-op for a
  stopped or done 3D sample now restarts it in place (`ma_sound_start`,
  no rewind; use `AIL_start_3D_sample` / `Sample3D.start` to rewind).
  The paired stop change is internal to the C surface:
  `AIL_stop_3D_sample` now calls `Sample3D.stop` instead of
  `Sample3D.pause`, but there is no exported `AIL_pause_3D_sample`, 3D
  paused and stopped both report `SMP_STOPPED`, and resume continued in
  place under both, so a C caller's status query and continue-after-stop
  are unchanged; the only C-visible difference is above, that
  `AIL_resume_3D_sample` also starts a done/fresh 3D sample, exactly as
  `AIL_resume_sample` starts a done/fresh 2D one. Migration: guard a
  resume you mean as pause-only with a status check, or (Zig) call
  `Sample3D.pause` directly (commit `f5253bd`).

### Fixed

- The release-version gate was red on a clean tree: `## [0.14.13]` was cut
  in `3f6fe2e`, and consumer-facing commits `f5253bd` (`AIL_stop_3D_sample`
  stop + bank-asset cursor), `879074c` (dead parameters dropped, duplicated
  walks collapsed) and `69f8f25` (hot-path copies) landed after that cut
  and were folded into the `0.14.13` section, so the section was outrun by
  the code it claims to describe. This section records them in the next
  version instead of extending the cut section, and bumps `.version` past
  `0.14.13` in the same change, with the `TEST_VERSION` fallback and the
  SBOM regenerated to match (`build.zig.zon`, `tests/test_utils.h`,
  `SBOM.cdx.json`), as the Release process above prescribes. The changes
  recorded are:
  - `AIL_stop_3D_sample` stops instead of pausing (see **Breaking** above);
    the bank asset enumerators also clear the walk cursor on exhaustion,
    as the filter property walk already did (`f5253bd`).
  - Internal refactors with no caller-visible behaviour change: dead
    parameters dropped and duplicated walks collapsed (`879074c`).
  - Hot-path copies no longer re-scan per sample: the little-endian PCM
    copy is one memcpy on native-endian targets (byte-wise fold kept
    unaligned-safe), the capture ring trim is one overlapping memmove,
    the XMIDI conversion fills its exactly sized SMF by offset instead of
    nine checked appends out of a second allocation, the ended-token
    ledger drops its head with one memmove, and `AIL_stricmp` folds short
    names into stack scratch instead of two page-allocator folds per
    compare (`69f8f25`).
- The documented native `zig build` now selects `ReleaseFast`, matching
  `make build`, instead of installing a Debug library into `zig-out/`.
- `check_build_modes` now judges a step timed by an EXIT trap whose
  label names another step (or no step), a `$ZIG`-spelled build, and a
  Python argv list whose zig element is a variable or `checked_zig()`
  call, instead of reading each as no shipped-mode command.
- The toolchain-pin gate now scopes shellcheck's (and the documented
  setup downloads') hash check to its own tarball, so deleting that check
  fails lint instead of passing on the Zig download's earlier check.
- 3D sample/provider attribute dispatch, `AIL_find_filter`, the low-pass
  filter's `Cutoff`/`Order` attributes, and the DLS filter preference axes
  now compare names by the tree's identity fold (Unicode case folding plus
  NFC) like bank/event and RIB names, instead of exact bytes or ASCII-only
  case, so a differently cased or decomposed spelling of an enumerated name
  drives the same attribute instead of silently no-oping.
- Offline-mixer source omissions are now reported: a 16-bit source that
  cannot be copied (and a lying-length ADPCM source) logs, sets
  `AIL_last_error` naming the source, and group-match collection failures
  log the cause, instead of the omitted source reading as silence from a
  mix that still reports success.
- `make lint`'s Python, YAML, threat-model and test-skip gates pass again:
  the 21 ruff findings left by the gate-script refactors are fixed or
  named-suppressed (docstring moods, `D301`, `SIM105`, `FURB156`, `F841`,
  `PERF401`, plus named `C901`/`PLR0911`/`PLR0912`/`PLR0914`/`PLR0915`/
  `PERF203` where the functions stay as they are), the workflow echo at
  `ci.yml:534` wraps under the 120-character yamllint cap (same output),
  the threat-model anchors re-resolve after the `v8.zig`/`digital.zig`/
  `v7.zig` shifts, and `print_test_skips.sh` names the `openFile` symlink
  skip. No behaviour change beyond the one `check_workflow_shell.py`
  reformat `ruff format` already wanted at HEAD.
- Sound-instance and Redbook status are now closed enums matching their
  `mss.h` codes: `MilesSoundStatus` (pending/playing/complete) replaces the
  bare bitmask word on a tracked instance, and the Redbook error variant joins
  stopped/playing/paused so `REDBOOK_ERROR` is an enum variant like
  `SMP_*`/`SEQ_*`. No caller-visible value changed; the `STATUS_*` mask
  constants and `redbook_status_error` keep their spellings.

## [0.14.13] - 2026-12-12

### Fixed

- `AIL_quick_startup` now reports a driver that did not open: the digital
  and MIDI arms are checked individually, and a failed arm's last-error
  text survives the other arm instead of being cleared by it.
- Sequence, stream-source, soundfont and MIDI-sequence load failures now
  log the miniaudio result or rejected size at the failure point, instead
  of returning a generic error with no cause.
- `AIL_mem_read` and `AIL_mem_prints` now refuse a count or string past
  the file-load bound, as `AIL_mem_write` already did, instead of
  clamping to the bound and copying toward it (a lying count over a
  short buffer wrote past the caller's allocation).
- `pathEql` folds Unicode case plus NFC on macOS as on Windows (default
  APFS assumed; a case-sensitive volume's second case-differing load is
  refused), and the shared file-open seam's regular-file predicate
  refuses unclassified stat kinds (`.unknown`, e.g. a Windows junction)
  on every target, so a junction cannot pass the staged-write rename or
  log-append gates. No caller-visible behaviour change on supported
  targets.

## [0.14.12] - 2026-12-12

### Fixed

- Driver close now orphans digital samples and 3D samples like MIDI
  sequences: a handle stopped mid-play reports
  `SMP_PLAYINGBUTRELEASED` / `SEQ_PLAYINGBUTRELEASED` (16), stays
  queryable, and frees itself when the game releases it, instead of
  dangling over the freed driver.
- The Python gates under `scripts/` now refuse `-h`/`--help` beside any
  other argument (exit 2, usage error on stderr) instead of printing help
  and exiting 0, as the shell gates and C/Zig harnesses already did; a
  sole `-h`/`--help` still prints help on stdout, exit 0.
- Internal dependency direction: `src/engine/asi.zig`,
  `src/engine/midi.zig` and `src/engine/digital.zig` name
  `RIB_INTERFACE_ENTRY`, `Sample.MsPosition`, `Provider` and `Filter`
  from their owning modules instead of through the `root.zig` hub,
  and the Miles 9.x queue/instance sweeps and counts moved from
  `src/api/miles.zig` into `src/engine/miles_events.zig`, so the ABI
  file holds wrappers only and no longer mutates the owner's
  `g_instances`/`g_root`/`g_cached`/`g_persists` storage. No
  caller-visible behaviour change.
- The shared file-open seam (`src/utils/fs_compat.zig`) refuses a
  non-regular path (directory, FIFO, or device) by pre-open stat and by
  post-open kind check, so `readWholeFile`, `AIL_file_read`, and
  `Sample.loadFromFile` cannot block on opening a FIFO or load a
  directory's stat length as a file image. A symlink to a regular file
  still opens.

## [0.14.11] - 2026-12-12

### Fixed

- A close past the last digital-driver open no longer spends a phantom
  open: the count floors at the live opens and the teardown claims the
  table entry once, so a repeated close cannot wrap the count and strand
  the device open, nor race a second teardown.
- A `TMPDIR` with surrounding whitespace is trimmed before use, as
  `OPENMILES_DEBUG` is, instead of being refused as not absolute and
  sending the ASI image to the game directory.
- Internal dependency direction: `src/engine/filter.zig` names
  `DigitalDriver`/`Sample`/`Provider` from their owning modules instead
  of through the `root.zig` hub it is imported back by, and
  `src/engine/midi.zig` takes `satI32` from `utils/saturate.zig` directly.
  No caller-visible behaviour change.
- A balanced `RIB_load_provider_library` and
  `RIB_free_provider_library` pair on a scan-loaded plugin no longer
  unloads the scan's copy: adoption by a provider list now counts as
  one file reference, so the direct load's free drops only its own.
- Gate scripts spell the paths they report with forward slashes on
  Windows, so a reported path matches the path a caller passes back in.
- The mock ASI plugin states its ASLR and text-relocation flags
  explicitly; `make setup-parity` creates the parity venv (`pefile`)
  with the same hash pins as `make setup-tools`.
- The regular-file check refuses an unclassified stat kind on every
  target: `std.Io` classifies a plain file `.file` on Windows too, so
  accepting `.unknown` there admitted a junction through the
  symlink-safe write and log-append gates.
- One path identity key folds case on macOS as on Windows, matching
  default APFS, instead of treating a case-folded respelling of one
  bank or plugin as a second file.

### Changed

- Documentation corrections: the logger comment no longer states a
  stale call-site count, the export-parity note states the v9 total as
  the table names plus the two variadic `/EXPORT:` directives, and the
  API status table lists the 6.5-6.6 stream volume/pan and
  reverb-level functions.

## [0.14.10] - 2026-12-12

### Fixed

- The Linux plugin loader (`src/utils/dynlib.zig`) refutes a dynamic
  plugin image on an architecture with no named RELATIVE relocation
  (for example s390x) instead of loading it half-repaired: writable
  segments are recopied but pointers stayed at link-time addresses, so
  the first dereference crashed. An image with no DYNAMIC segment has
  nothing to rebase and still loads.
- The release-version gate was red on a clean tree: consumer-facing
  commits after `## [0.14.9]` was cut landed with no CHANGELOG.md entry
  at or after them before publication. This section records them
  in the next version instead of extending the cut section, and bumps
  `.version` past `0.14.9` in the same
  change, with the `TEST_VERSION` fallback and the SBOM regenerated to
  match (`build.zig.zon`, `tests/test_utils.h`, `SBOM.cdx.json`), as
  the Release process above prescribes. The changes recorded are:
  - Sequence controller state no longer leaks across loads
    (`src/engine/midi.zig`, `src/api/midi.zig`); bank and RIB names
    fold the same way as bank paths (`src/api/rib.zig`,
    `src/api/v8.zig`, `src/engine/soundbank.zig`,
    `src/rib/provider.zig`); gate inputs fail closed on unread files
    (`scripts/check_build_modes.py`, `scripts/check_exports.py`,
    `scripts/check_header.py`, `scripts/check_release_version.py`,
    `scripts/check_test_collection.py`); and the linker hardening
    defaults are stated explicitly (`build.zig`).
  - The `gh` tarball extraction in `.github/workflows/release.yml`
    now passes `--no-same-owner --no-same-permissions` like every
    other workflow extraction, so a tarball entry cannot restore
    owner or setuid bits, and both workflow `uv venv` builds pass
    `--clear` so a stale `tools-venv` from an earlier step or cache
    cannot leak an unpinned interpreter or package into the gate.
  - Stale threat-model anchors are re-aimed: references into
    `src/utils/logger.zig`, `src/api/rib.zig`, `src/main_test.zig`,
    `src/engine/midi.zig`, `scripts/package_release.sh` and
    `.github/workflows/release.yml` had drifted, so
    `make check-threat-model` (in `make lint`) failed on a clean
    clone. Regenerated with `make update-threat-model`
    (`docs/THREAT_MODEL.md`); the two `setAutoUpdate` references the
    shift does not explain were re-aimed by hand to the concurrent
    toggle test (`src/main_test.zig`).
- A whitespace-only `TMPDIR` or `OPENMILES_LOG_PATH` export (a launcher
  padding the variable) is reported and ignored as the empty export it is,
  instead of a relative-path refusal or a file named `" "`.
- `package_release.sh` drops ambient `TAR_OPTIONS`, `XZ_DEFAULTS` and
  `XZ_OPT` with the existing `GZIP` set, so a host export cannot steer the
  release tarball's member names.
- The release-version gate now fails closed on unread gate inputs and
  groups its OOM stall (`scripts/check_release_version.py`,
  `scripts/check_build_modes.py`, `scripts/check_exports.py`,
  `scripts/check_header.py`, `scripts/check_test_collection.py`).
- The shipped linker hardening defaults are stated explicitly in
  `build.zig` (`link_z_lazy`, `linker_dynamicbase`, `link_z_notext`), so a
  Zig default flip cannot silently ship partial RELRO or a non-ASLR image.

## [0.14.9] - 2026-12-12

### Removed

- Dead `fitsFolded` and test-only `writeFolded` from `src/utils/textkey.zig`
  (with their sole-caller scratch helpers); the tests now assert through
  `writeFoldedIfFits`, the one fold-into-buffer path production uses. No
  caller-visible behaviour change.

### Fixed

- Bare RIB providers are now bounded (`max_live_providers` in
  `src/rib/provider.zig`): `RIB_alloc_provider_handle` and static loads
  via `Provider.init` claim a live slot dense-loaded plugins never need,
  so an alloc-without-free loop stops at the ceiling instead of growing
  untracked. Interface entry totals are bounded the same way.
- Repeated `AIL_play_event` and enqueue-end delivery run once per
  hand-off (`src/engine/miles_events.zig`, `src/api/quick.zig`): the
  enqueue-end callback no longer re-fires on a second call.
- The release-version gate was red on a clean tree: consumer-facing
  commit `2673d34` landed after `## [0.14.7]` was cut with no
  CHANGELOG.md entry at or after it before `## [0.14.8]` was cut, and
  commits after that cut (`11a3b64`, `8e4c1c7`, `9f7206a`, `0160f89`)
  had no later entry; the WAV marker entry also sat under
  `## [Unreleased]` above the cut `0.14.8` section. This section
  records them in the next version instead of extending a cut
  section, as the Release process prescribes. `.version` is bumped
  past `0.14.8` in the same change as this section, with the
  `TEST_VERSION` fallback and the SBOM regenerated to match
  (`build.zig.zon`, `tests/test_utils.h`, `SBOM.cdx.json`). The
  changes recorded are:
  - Engine I/O and the handle registry are now taken from their owners
    (`src/engine/asi.zig`, `src/engine/digital.zig`,
    `src/engine/filter.zig`, `src/engine/midi.zig`,
    `src/engine/miles_events.zig`, `src/engine/timer.zig`) instead of
    threaded through call sites.
  - The WAV marker and non-Windows path fold (`efc9d43`): cue marker
    labels compare with the same case-folded, NFC identity key as bank
    and event names, so `AIL_WAV_marker_by_name` no longer answers a
    decomposed (NFD) or differently cased query with not-found where
    the label in the image was precomposed, and vice versa; off
    Windows `pathEql` compares paths after NFC normalization (case
    preserved), so the NFD filename macOS stores and the NFC spelling
    a bank or config carries are one file, while distinct-case files
    on a case-sensitive filesystem stay distinct.
  - The volume-curve, header-scope, and `src/mss.h` corrections
    (`a233150`): the perceptual curve is named for MSS 6.5 with the
    pre-6.5 linear table stated, undeclared exports are described as a
    class the header gate reports rather than a fixed list, and the
    redist ceiling states its bound.
  - IMA ADPCM encoding hoists the step terms and skips per-sample bounds
    tests on full blocks (`src/engine/audio_encoding.zig`); output
    unchanged. Duplicated helpers in `src/utils/` (`atomic64`,
    `mss_math`, `textkey`) are collapsed, and the `fitsFolded`
    double-normalize path is dropped for `writeFoldedIfFits`
    (`src/engine/miles_events.zig`, `src/utils/textkey.zig`); no
    caller-visible behaviour change.
- Compare WAV cue marker labels with the same case-folded, NFC identity
  key as bank and event names: `AIL_WAV_marker_by_name` answered a
  decomposed (NFD) or differently cased query with not-found where the
  label in the image was precomposed, and vice versa. Off Windows,
  `pathEql` now compares paths after NFC normalization (case preserved):
  the NFD filename macOS stores and the NFC spelling a bank or config
  carries are one file, so a provider, bank, or soundfont is no longer
  loaded twice under two spellings, while distinct-case files on a
  case-sensitive filesystem stay distinct.
- The bank-name check in `AIL_open_soundbank` now compares the raw
  `SoundBankName[4]` field bytes folded, so a decomposed caller spelling
  opens the bank whose field is precomposed (and vice versa) where bytes
  past the character-cut read-back are alphabet, not the cut. Interface
  and entry names in the RIB registry fold the same way: a decomposed or
  differently cased spelling dedups, unregisters, and resolves the same
  registration and token instead of missing it by byte equality. A
  redist directory path is refused at the `MAX_PATH` unit limit, counting
  an astral character as its surrogate pair.
- A repeated `Filter.detachSample` after a sample moved to another filter
  no longer reroutes it off the new filter or clears its back-reference
  while the new filter still tracks it: detach is a no-op for a sample the
  filter does not hold.
- `AIL_file_size` refuses a directory: it answered with the directory's own
  stat length instead of 0 with a file error, so a caller sizing a read
  buffer from it read a buffer the read then failed on.
- A reused sequence handle no longer reports the predecessor file's
  controller state: `AIL_load_sequence`-family loads clear the bank select
  and controller shadow `AIL_controller_value` and the timbre callback
  read, `AIL_register_ICA_array` records its controllers like every other
  CC entry point, and a seek past a bank select updates the reported bank
  (`src/engine/midi.zig`, `src/api/midi.zig`).
- Caller allocations are now bounded and the error string is read safely:
  `AIL_mem_alloc_lock`, `AIL_mem_alloc_lock_info` and `MSS_alloc_info` refuse
  a size past the file-load ceiling instead of asking `malloc` for GiBs on
  an asset-derived claim (`src/api/memory.zig`, `src/api/v9.zig`);
  `AIL_mem_free_lock` takes an optional pointer, so freeing a failed
  allocation's null is a no-op instead of a trap/UB (`src/api/memory.zig`);
  and `AIL_set_error` bounds its `span` at the error buffer's capacity, so
  an unterminated caller string cannot over-read (`src/api/digital.zig`).
- Stale threat-model anchors are re-aimed: references into
  `src/api/digital.zig`, `src/api/v9.zig`, `src/api/memory.zig`,
  `src/engine/audio_encoding.zig` and `src/main_test.zig` had drifted after
  the edits above, so `make check-threat-model` (in `make lint`) failed on
  a clean clone. Regenerated with `make update-threat-model`
  (`docs/THREAT_MODEL.md`); every printed move was a majority shift in its
  file, and none was left unrewritten.

## [0.14.8] - 2026-12-12

### Fixed

- Unify the little-endian 16-bit PCM copy (`copyLePcm16Owned` in
  `audio_encoding`) so the compress/process paths cannot drift on
  alignment, endianness, or the load-size bound; merge the duplicated
  error arm in the ASI temp-path formatter; saturate the `tsf_set_output`
  rate instead of a panicking narrow cast, drop a redundant cast in the
  low-pass node config, refuse past-cap sequences before the TML cast
  (clamped, never panicking), and drop dead allocator parameters from the
  textkey decomposition helpers.
- `AIL_get_preference` / `AIL_set_preference` now refuse
  a slot past that era's `N_PREFS` table (46 pre-9.0, 40 at 9.x) instead of
  storing it in a fixed 512-slot table no MSS build has.
- Freeing a provider module now unlinks it from every live driver's list
  even when an allocation would fail: the driver-table snapshot in
  `unpublishProvider` is a stack copy capped at `max_tracked_drivers`, not
  a heap dupe whose failure left the freed pointer in older drivers'
  lists (a second free at that driver's deinit).
- Plugin-supplied interface and entry names in the RIB registration and
  lookup paths are now read with a bounded terminator search
  (`src/rib/provider.zig`, `src/api/rib.zig`), like the entry names on
  the registration callback already were. A name with no terminator
  within the bound (the pointer is the plugin's to point anywhere) now
  refuses the registration or lookup instead of an unbounded `span` read
  past the module's data. A caller that relied on an unterminated or
  over-long name resolves gets the refusal instead.
- The release-version gate was red on a clean tree: consumer-facing commits
  `08380c6` and `8020f5e` landed after `## [0.14.7]` was cut with no later
  CHANGELOG.md entry, so the post-cut check failed. This section records
  them in the next version instead of extending the cut section, as the
  Release process prescribes. `.version` is bumped past `0.14.7` in the
  same change as this section, with the `TEST_VERSION` fallback and the
  SBOM regenerated to match (`build.zig.zon`, `tests/test_utils.h`,
  `SBOM.cdx.json`). The changes recorded are:
  - A repeated DLS driver close now restores the displaced driver once
    (`src/api/dls.zig`, `src/root.zig`); the second close no longer
    re-registers the driver a later open displaced.
  - Virtual-clock spans past the i64 range now saturate instead of
    wrapping (`src/utils/clock.zig`, `src/engine/digital.zig`).
  - `MilesGetBankFunctions` (`src/mss.h`) now documents the stored table
    the setter keeps: it returns the last pointer given to
    `MilesSetBankFunctions`, or NULL before any set, instead of claiming
    it always returns NULL. No invocation site calls the table either way.
- The release packager and workflow smoke now refuse a ReleaseSafe DLL
  (`scripts/package_release.sh`, `.github/workflows/release.yml`): it
  carries the same `.buildid` Debug Directory record as ReleaseFast, so
  the packager stamped `ReleaseFast` in BUILDINFO.txt over ReleaseSafe
  bytes; the std safety-check panic strings now distinguish them.
- Ambient `BUILD_PATH_PREFIX_MAP` and `ZERO_AR_DATE` are refused on the
  raw `zig build` path and dropped by make, the gates, and the shell
  rebuild paths (`build.zig`, `Makefile`, `scripts/gate_common.py`,
  `scripts/check_toolchain_pins.py`, `scripts/package_release.sh`,
  `scripts/check_all_versions.sh`), held to one set by `check-pins`.

## [0.14.7] - 2026-12-12

### Fixed

- `make check` now matches what CI runs: it rebuilds the native library in
  shipped mode and asserts every shipped artifact is present and non-empty
  after the cross-compiles, as CI's final steps do, and its clean-tree
  refusal now counts untracked files, which `git archive HEAD` would omit
  from the reproducibility mirror (gitignored paths such as `test_media/`
  still do not count). Documentation no longer claims CI's exact order:
  `compile-all` and `test-baseline` run early locally to fail fast.


### Fixed

- The miniaudio declaration views now mirror `MA_NO_AVX2` (`build.zig`):
  consumer-facing commit `57062bc` landed after `## [0.14.5]` was cut
  with no CHANGELOG.md entry at or after it before `## [0.14.6]` was cut,
  so the pre-cut check failed. Without the define the translate-C view
  declared the AVX2 forms the implementation no longer provides.
  `.version` is bumped past `0.14.6` in the same commit as this section,
  with the `TEST_VERSION` fallback and the SBOM regenerated to match
  (`build.zig.zon`, `tests/test_utils.h`, `SBOM.cdx.json`).

## [0.14.6] - 2026-12-12

### Fixed

- Log records and error strings now neutralize U+2028/U+2029 line separators
  and deprecated bidi controls (U+206A to U+206F) in untrusted names, and the
  plugin-name gates refuse them; a pre-existing debug log is tightened to
  owner-only on its opened handle instead of keeping world-readable modes.
- The release-version gate was red on a clean tree: consumer-facing commit
  `c6fdf0e` landed after `## [0.14.4]` was cut with no CHANGELOG.md entry at
  or after it before `## [0.14.5]` was cut, so the pre-cut check failed.
  `.version` is bumped past `0.14.5` in the same commit as this section,
  with the `TEST_VERSION` fallback and the SBOM regenerated to match
  (`build.zig.zon`, `tests/test_utils.h`, `SBOM.cdx.json`).
- `AIL_strnicmp` and the Miles label glob now compare by Unicode identity
  key, like the name-key paths recorded under `## [0.14.3]`: full case
  folding plus NFC normalization (`src/api/v8.zig`,
  `src/engine/miles_events.zig`, `src/utils/textkey.zig`), so an accented
  uppercase letter, a decomposed spelling, and the Kelvin sign match
  their folded precomposed forms (`CAFÉ` matches `café`,
  `caf` + U+0301 matches `café`, `KICK` with U+212A matches `kick`).
  `AIL_strnicmp` now applies its byte budget `n` to the folded form, not
  to the raw bytes, so callers sizing `n` to raw uppercase bytes still
  compare; invalid UTF-8 keeps its legacy byte compare. ASCII names key
  exactly as before.
- Log records and error strings now neutralize invalid UTF-8 bytes and
  truncated sequences to `.`, so every sink reports valid UTF-8
  (`src/utils/logger.zig`): previously a broken byte passed through as
  it came in. The write-path gate now also refuses an interior `.`
  component and an empty component (`sub/./out.bin`, `a//b.bin` read
  differently from the name a reviewer sees); a leading empty component
  of a POSIX absolute path stays accepted (`src/utils/path_safety.zig`).
  A caller that relied on either spelling gets the gate's refusal
  instead of a write.
- Prescribed `uv` installs in `CONTRIBUTING.md`, the requirements
  headers, `scripts/check_exports.py` hints, the `Makefile` parity error,
  and the workflows now also clear the ambient `UV_DEFAULT_INDEX`, like
  the `UV_INDEX` family already cleared, and
  `scripts/check_toolchain_pins.py` holds every prescribed install to
  it. Hash pins bound the bytes either way; an ambient default index
  could still widen resolution past the named PyPI `--default-index`
  before the hash check.
- `Sample3D.setAutoUpdate` repeat-enables now recheck under the registry
  lock (`src/engine/digital.zig`): two concurrent enables claim one
  auto entry instead of appending twice and orphaning the first slot.
  A single-threaded enable or disable is unchanged.
- Identity-name folding no longer pays two page-allocator round trips
  per short key (`src/utils/textkey.zig`, `src/engine/miles_events.zig`,
  `src/engine/soundbank.zig`): a short key with the page allocator now
  folds in a fixed stack buffer and spills to the heap only past 512
  codepoints, with the same folded result. No exported behaviour change.
- The resolved log configuration line names the resolved file as
  appended to only on a run that opened it (logging on); a logging-off
  or failed-open run now reads `would append to '<path>'`
  (`src/utils/logger.zig`, `README.md`), and the stderr echo renders
  the longest accepted log path instead of dropping past the
  per-record budget. A failed `RIB_register_interface` now also sets
  `AIL_last_error`, and unreadable `OPENMILES_DEBUG` /
  `OPENMILES_LOG_PATH` values on Windows are reported on stderr
  instead of silently keeping the defaults (`src/api/rib.zig`,
  `src/utils/logger.zig`). Returned values are unchanged.
- MIDI render hoists its prefix, trigger, sequence, and driver callback
  loads to one per buffer (`src/engine/midi.zig`): a callback
  re-registered mid-buffer is now picked up next buffer, as the beat
  callback already was, instead of mid-buffer. Existing registrations
  are unchanged.
- The dynlib double-close test now opens the mock plugin the test step
  installs instead of the host glibc soname `libc.so.6`
  (`src/utils/dynlib.zig`), so it runs on musl test targets instead of
  skipping; an absent mock still skips. No exported behaviour change.

### Breaking

- Zig API only (no exported C symbol changes; `make check-header` and
  `make check-versions` still pass): `openmiles.claimSlot` and
  `openmiles.releaseSlot` were removed in `d36a16a` with no replacement
  under those spellings, and `openmiles.pref_dig_mixer_channels_v9` was
  removed in the same commit. C and DLL consumers are unaffected.
  Migrate: `openmiles.claimSlot(&live, cap)` becomes
  `openmiles.ceilings.claimSlot(&live, cap)`, and
  `openmiles.releaseSlot(&n)` becomes
  `openmiles.ceilings.releaseSlot(&n)`; a reader of
  `pref_dig_mixer_channels_v9` (value 3) uses the literal `3` on
  MSS 9.x or `openmiles.digMixerChannelsSlot()` in build-gated code.
  This release carries the break because the removal already shipped
  in `d36a16a` between the `## [0.14.4]` and `## [0.14.5]` cuts with no
  entry at the time; while `0.x` SemVer promises nothing (see Release
  process), the break is named here rather than inferred from the
  patch digit.

### Changed

- The pending-enqueue queue moved from the v9 API file to the engine
  (`src/api/v9.zig`, `src/engine/miles_events.zig`):
  `AIL_enqueue_event_*` wrappers now delegate to the engine enqueue
  helpers in `miles_events`, and `MilesShutdownEventSystem` clears
  the queue through the engine (`ev.clearPendingEnqueues()`) instead
  of importing its sibling. The 256-token ceiling, untracked-token
  behaviour, and returned ids are unchanged. Internal Zig-API only;
  no exported behaviour change.
- `.version` is bumped past `0.14.5` in the same commit as this
  section, with the `TEST_VERSION` fallback and the SBOM regenerated
  to match (`build.zig.zon`, `tests/test_utils.h`, `SBOM.cdx.json`):
  consumer-facing commits `eb9e806`, `9209669`, `6ae2a05`, `8323f64`,
  `d36a16a`, `a83859f`, `77b7d32`, `c6fdf0e`, `d8b2048`, `1d53264` and
  `33dc604` landed after the `## [0.14.4]` cut (`809a535`) with no
  CHANGELOG.md entry at or after them before the `## [0.14.5]` cut
  (`e411812`), so the pre-cut check fails on `0.14.5`; `33dc604`
  also landed after the `## [0.14.5]` cut with no later entry
  (`eb22292`, `4af70ab` touch no consumer path), so the post-cut
  check fails too. Entries for `d36a16a` (Breaking above) and the
  other unrecorded commits are folded into this section instead of
  amending the frozen `## [0.14.5]` section.

## [0.14.5] - 2026-12-12

### Fixed

- v7 sample-stage attributes now route filter stages (1-8) to the sample's
  attached filter instead of silently doing nothing; decoder/merge stages
  stay no-ops, as the v8 stage-property spelling already behaved.
- Pre-v7 `HMSSENUM` enumerators (`AIL_enumerate_filters`,
  `AIL_enumerate_3D_providers`, `RIB_enumerate_providers`, and the filter,
  3D, interface, and sample-stage attribute walks) now start a walk seeded
  with `MSS_FIRST` (-1) instead of returning an empty walk, matching the
  v8 and `Miles*` walks and the shared `HMSSENUM` cursor type.
- Release tar extraction ignores ambient tar steering (`TAR_OPTIONS`,
  `GZIP`, `XZ_DEFAULTS`, `XZ_OPT`): the `Makefile` unexports and the
  workflows unset them before extracting pinned tool tarballs, so host
  environment cannot steer extraction of the hash-verified archives.
- The ELF hardening gate also rejects a `TEXTREL` dynamic relocation.
- Timed and shipped builds now name ReleaseFast instead of relying on
  the Debug default: `make build`, the CI Build step, the native
  install-set build, and the check-build-modes gate fails every other
  bare `zig build` (the Debug edit loop, compile-all, sanitize,
  baseline, v4-surface and test-collection builds remain named uses).
- `.version` is bumped past `0.14.4` in the same commit as this section,
  with the `TEST_VERSION` fallback and the SBOM regenerated to match
  (`build.zig.zon`, `tests/test_utils.h`, `SBOM.cdx.json`):
  consumer-facing commits after the `## [0.14.4]` cut (`809a535`) also
  landed after the `## [0.14.3]` cut with no CHANGELOG.md entry at or
  after them before the `0.14.4` cut, so the release gate read both as
  unrecorded (the pre-cut check on `2ca893e`, the post-cut check on
  `d36a16a`).
- Name and label comparisons skip the full Unicode fold for all-ASCII
  inputs (`src/utils/textkey.zig`, `src/engine/miles_events.zig`,
  `src/api/miles.zig`): `eqlFolded` compared two ASCII names by folding
  and NFC-normalizing both sides on every call, and the Miles label
  filters re-scanned the query to its NUL for every instance passed.
  ASCII is its own NFC and ASCII folding is lowercasing, so both paths
  now answer without normalizing or re-spanning; a non-ASCII byte on
  either side still takes the full fold, and no exported behaviour
  changes.
- The release packager and the release workflow now refuse a Debug DLL
  (`scripts/package_release.sh`, `.github/workflows/release.yml`): a Debug
  PE carries no Debug Directory, so it passed the stripped check while
  `BUILDINFO.txt` named it ReleaseFast. A zero-size Debug Directory is
  now refused as a non-shipped-mode build in both.
- Ambient Python steering (`PYTHONPATH`, `PYTHONHOME`, `PYTHONSTARTUP`,
  `PYTHONEXECUTABLE`) is refused or dropped with the other build-steering
  variables (`build.zig`, `Makefile`, `scripts/gate_common.py`,
  `scripts/package_release.sh`, `scripts/check_all_versions.sh`): an
  ambient value redirected the gate interpreter's module search while
  `zig version` still reported the pin. No exported behaviour change.

## [0.14.4] - 2026-12-12

### Fixed

- Seeking a stream whose effective rate resolves to zero no longer
  rewinds to frame 0 (`src/engine/digital.zig`): a zero rate has no
  millisecond-to-frame mapping, so the seek is skipped instead of
  reading as a request for 0 ms. The mix dispatch block size saturates
  instead of overflowing on a hostile frame count, and a release-slot
  counter with no claim held saturates at 0 instead of wrapping, a
  segment-offset overflow in the ELF fixup reader fails closed, and
  `satU64` saturates at 2^64 rather than a decimal approximation below
  it (`src/utils/ceilings.zig`, `src/utils/dynlib.zig`,
  `src/utils/saturate.zig`).
- Test-name escape decoding is unified across the build and the Python
  gates (`build.zig`, `scripts/gate_common.py`): `\n`, `\xHH` and
  `\u{...}` in a declared test name now fold as the runner prints them
  instead of folding every escape to its second character, so a
  `-Dtest-filter` naming such a test matches it in `zig build test` as
  `make list-tests` lists it. No exported behaviour change.
- The `AIL_3D_sample_volume` fresh-sample default was already recorded
  under `## [0.14.2]`; the release-version gate was red again:
  consumer-facing commits `cc4b3f8`, `0cd268c` and `2ca893e` landed
  after `## [0.14.3]` was cut with no later CHANGELOG.md entry, so the
  post-cut check failed, and `cc4b3f8` also landed after `## [0.14.2]`
  was cut with no entry at or after it before the `## [0.14.3]` cut, so
  the pre-cut check failed. `.version` is bumped past `0.14.3` in the
  same commit as this section, with the `TEST_VERSION` fallback and the
  SBOM regenerated to match (`build.zig.zon`, `tests/test_utils.h`,
  `SBOM.cdx.json`).

## [0.14.3] - 2026-12-12

### Fixed

- The build and tests no longer assume a POSIX `sh` or native byte order
  (`build.zig`, `src/main_test.zig`): the missing-`test_media` note runs
  through `zig run` on a generated literal instead of `sh -c` (a native
  Windows host has no POSIX shell on PATH), and the streaming-sentinel
  test writes its size field little-endian instead of `std.mem.toBytes`
  (native order named a different body size on a big-endian host). No
  exported behaviour change.
- Identity text (bank event and sound names, Miles event-system variable,
  cache, persist, and label-limit names, labels, the Windows bank-registry
  path fold, and the bank-name check in `AIL_open_soundbank`) now compares
  by a Unicode identity key: full case folding plus NFC normalization
  (`src/utils/textkey.zig`). Previously ASCII-only folding made the NFC and
  NFD spellings of one accented name, and upper-case accented letters,
  read as different names, so a lookup missed an entry that was present.
  ASCII names key exactly as before; invalid UTF-8 keeps its bytes.

### Changed

- The release-version gate was red again: consumer-facing commit
  `af5066f` (the `sh`/native-endian fix above) landed after `## [0.14.1]`
  was cut with no CHANGELOG.md entry at or after it before the
  `## [0.14.2]` cut, so the pre-cut check failed. `.version` is bumped
  past `0.14.2` in the same commit as this section, with the
  `TEST_VERSION` fallback and the SBOM regenerated to match
  (`build.zig.zon`, `tests/test_utils.h`, `SBOM.cdx.json`).

## [0.14.2] - 2026-12-12

### Fixed

- A fresh 3D sample starts at `DIG_DEFAULT_VOLUME` like a fresh 2D sample
  (`src/engine/digital.zig`): `AIL_3D_sample_volume` no longer reports the
  hard 127 after the game set the preference, before any set. At the seeded
  default (127) the level is unchanged.
- `OPENMILES_LOG_PATH` naming a device (`NUL`, `CON`, `/dev/null`, a
  terminal) keeps the default log file instead of appending to the device
  (`src/utils/logger.zig`): the regular-file check runs only after an open
  that can block on a FIFO or silently discard records on a null device.
- Closing a loaded plugin library twice is now a no-op on its second
  close on Windows too (`src/utils/dynlib.zig`): the x86-windows close
  passed an undefined `HMODULE` to `FreeLibrary` instead of honouring
  the closed flag the double-close fix under 0.14.1 established. The
  first close releases the module as before; no exported behaviour
  change for a single close.
- Releasing a RIB provider twice is now a no-op on its second release
  (`src/rib/provider.zig`, `src/root.zig`, `src/utils/handle_registry.zig`):
  the released-address gate (`isHandleReleased`) runs before any field
  read, so a repeat `RIB_free_provider_handle` / `RIB_free_provider_library`
  / image release no longer unloads the module or frees the provider
  again. A first release releases as before.
- A failed image publish no longer leaves the provider claiming an image
  reference nobody tracks (`src/rib/provider.zig`): the publish claim is
  rolled back when the registry append fails, so the caller's close
  unloads this copy and a repeat open reloads it instead of leaking the
  module and its temp image.
- The log cap is enforced when staged and spill bytes drain
  (`src/utils/logger.zig`), and a staged whole-file write rechecks the
  destination's final component for a swapped-in link just before the
  rename (`src/utils/fs_compat.zig`): over-cap bytes drop whole instead
  of growing the log past `max_log_bytes`, and a link swapped in while
  the staging neighbour was written is refused instead of replaced.
- Teardown keeps live state after a failed step: buses allocated while
  a driver tears down are no longer cleared by a trailing clear
  (`src/engine/digital.zig`), and a failed capture stop leaves
  `Input` reporting recording (and retriable) instead of stopped
  (`src/engine/input.zig`). A successful teardown/stop is unchanged.
- Repeat play/resume is idempotent per operation: resuming a started
  voice and replaying a redbook range already playing no longer restart
  the clock or rewind the position (`src/engine/digital.zig`,
  `src/engine/redbook.zig`). A different range or a paused/stopped
  voice still starts as before.
- A plugin directory scan stops at the provider ceiling
  (`max_scanned_plugin_names`, 256; `src/root.zig`): a directory with
  more plugin-named files than providers can ever be adopted no longer
  allocates without bound before the ceiling is consulted. Adoptable
  counts are unchanged.
- Truncated multi-byte UTF-8 in a log record no longer aborts the scrub
  (`src/utils/logger.zig`): a lead byte whose continuations are missing
  is kept broken instead of tripping the decoder's lead-shape assert.
- The v9 pending-enqueue builder map is bounded at 256 tokens
  (`src/api/v9.zig`, `src/api/miles.zig`): past the ceiling the token is
  returned untracked (its builders no-op, its end enqueues against the
  root system) with the ceiling named in the error, a null-name end now
  cancels the token instead of leaving it pending forever, and event
  shutdown drops every pending token. Consumers who end or cancel every
  builder are unaffected.
- The logger console sink is gated when logging is off
  (`src/utils/logger.zig`): records emitted directly with logging off
  stage to the file sink only instead of also copying to the console,
  except before any sink exists, where the record still goes to the
  console. `log()` records are unchanged.

### Changed

- Ambient pkg-config steering (`PKG_CONFIG*`) is refused in every build
  path like the other C-steering variables (`Makefile`, `build.zig`,
  `scripts/gate_common.py`): an ambient `PKG_CONFIG` executable or
  `PKG_CONFIG_PATH`/`LIBDIR` family could substitute includes/libs while
  `zig version` still reports the pin. No module calls
  `linkSystemLibrary` today; the refusal only closes the path before a
  bump adds one.
- The handle-registry helpers drop their unused allocator parameter
  (`src/utils/handle_registry.zig`, `src/root.zig`, `src/engine/input.zig`,
  `src/engine/redbook.zig`): `openmiles.trackLiveHandle` /
  `claimHandleRelease` / `isHandleReleased` keep their spellings and
  behaviour. Internal Zig-API only; no exported behaviour change.
- 3D handle dispatch reads a lock-free slot mirror of the driver table
  instead of taking its mutex per frame (`src/root.zig`). No exported
  behaviour change.
- The release-version gate was red again: consumer-facing commits landed
  after `## [0.14.1]` was cut (and one consumer-facing commit landed
  after `## [0.14.0]` was cut with no entry before the 0.14.1 cut), so
  the post-cut and pre-cut checks failed. `.version` is bumped past
  `0.14.1` in the same commit as this section, with the `TEST_VERSION`
  fallback and the SBOM regenerated to match (`build.zig.zon`,
  `tests/test_utils.h`, `SBOM.cdx.json`).

## [0.14.1] - 2026-12-12

### Fixed

- Closing a loaded plugin library twice is now a no-op on its second
  close (`src/utils/dynlib.zig`): std's close undefines the handle, so a
  repeat close munmapped or `dlclose`d undefined memory, and a repeat
  Windows close passed an undefined `HMODULE` to `FreeLibrary`. The
  first close releases the module as before; no exported behaviour
  change for a single close.

### Changed

- The pure `AILMIXINFO` layout and the path-safety gates
  (`isSafeWritePath`, `isSafeProviderLibraryPath`, `isSafePluginFilename`,
  `isPluginExtension`) live in `src/utils/soundinfo.zig` and
  `src/utils/path_safety.zig` and are re-exported from `src/root.zig`
  under their existing `openmiles.*` spellings (`src/root.zig`,
  `src/utils/soundinfo.zig`, `src/utils/path_safety.zig`). Internal
  only; no exported behaviour change.
- The token-echo `AIL_*` stubs in the v8/v9 surfaces discard their
  arguments as unnamed parameters instead of assigning them away; each
  still returns its previous value (`src/api/v8.zig`, `src/api/v9.zig`).
  Internal only; no exported behaviour change.
- The release-version gate was red a different way: `## [0.14.0]` was cut
  in the same commit as the ambient-`uv` fix below, so the post-cut
  check found no consumer-facing commit after its cut, while the three
  consumer-facing commits immediately before that cut (the DynLib
  double-close fix, the `AILMIXINFO`/path-gate move, and the stub
  cleanup above) landed after `## [0.13.2]` with no entry under
  `## [Unreleased]` and were folded into no cut section. `.version` is
  bumped past `0.14.0` in the same commit as this section, with the
  `TEST_VERSION` fallback and the SBOM regenerated to match
  (`build.zig.zon`, `tests/test_utils.h`, `SBOM.cdx.json`).

## [0.14.0] - 2026-12-12

### Fixed

- Prescribed `uv` installs in `CONTRIBUTING.md`, the requirements
  headers, `scripts/check_exports.py` hints, and the `Makefile` parity
  error now clear the ambient `UV_INDEX` / `UV_INDEX_URL` /
  `UV_EXTRA_INDEX_URL` / `UV_FIND_LINKS` environment like the workflows
  already did, and `scripts/check_toolchain_pins.py` holds every
  prescribed install to it. Hash pins bound the bytes either way; an
  ambient index could still widen resolution past the named PyPI
  `--default-index` before the hash check.
- The native plugin harness and the harness compile-check in `make
  check`/CI now build at ReleaseFast, the shipped mode: a bare `zig build`
  defaulted both to Debug, so the dlopen path no other run reaches ran
  unoptimized code and the timed compile-check reported a Debug figure.
  `make check-build-modes` fails any timed, run or shipped-compile command
  that names no mode (the Debug edit loop, compile-all, sanitize and
  baseline runs excepted by name), and `make check-install-set` names the
  platform library instead of globbing any shared library in the prefix
  (`Makefile`, `.github/workflows/ci.yml`, `scripts/check_build_modes.py`).

## [0.13.2] - 2026-12-12

### Fixed

- Ambient C-steering variables (`CFLAGS`/`CPPFLAGS`/`LDFLAGS`, `CC`/`CXX`,
  `CPATH` and the `*_INCLUDE_PATH`/`LIBRARY_PATH`/Nix family,
  `SOURCE_DATE_EPOCH_LOCAL`) no longer reach a build: the Makefile
  unexports them, `build.zig` refuses them on the raw `zig build` path,
  and the gate scripts drop the same set, so a make-driven, direct and
  gate build compile identically on every host (`Makefile`, `build.zig`,
  `scripts/gate_common.py`, `scripts/check_all_versions.sh`,
  `scripts/package_release.sh`).
- `AIL_file_size` refuses a file past the 256 MiB load bound (returns 0
  with an oversized-file error) like `AIL_file_read`, so a caller cannot
  size a buffer from its answer and then copy past the bound; and a
  failed hardened plugin load no longer falls back to plain
  `LoadLibraryW`, whose cwd/PATH search order would discard the
  `LoadLibraryExW` search restrictions (`src/root.zig`,
  `src/utils/dynlib.zig`).
- `AIL_minimum_sample_buffer_size` scales with `rate`/`format` (about
  46 ms of audio, floored at 2048 bytes; 0 for a null sample) instead of
  returning a constant, and the `AIL_enqueue_event_*` builders now
  accumulate per-token context and apply variable settings, with
  `AIL_enqueue_event_end_named` enqueueing the named event and returning
  its queued id (`src/api/digital.zig`, `src/api/v9.zig`).
- `AIL_process_digital_audio` and `AIL_size_processed_digital_audio`
  ceiling the resampled point count (`ceil(points*dest/rate)`) instead of
  truncating, so a downsampled 1-point source reports and emits one
  point rather than zero (`src/api/digital.zig`).
- The release-version gate was red again: consumer-facing commits
  landed after `## [0.13.1]` was cut with no later changelog entry.
  `.version` is bumped past the last tag in the same commit as this
  section, with the `TEST_VERSION` fallback and the SBOM regenerated to
  match (`build.zig.zon`, `tests/test_utils.h`, `SBOM.cdx.json`).

## [0.13.1] - 2026-12-12

### Fixed

- The compressor now hoists its in-place test out of the per-frame loop
  (the comparison is constant over a block), and its envelope reset is
  dropped as unreachable: the entry guard leaves the envelope finite, so
  no frame can poison it (`src/engine/digital.zig`).
- Loaded RIB providers are tracked as live on load, so a provider loaded
  at an earlier, released provider's address still unloads on release
  instead of leaking with its module loaded (`src/rib/provider.zig`).
- `make check` now includes the cross-compile of every other
  README-claimed target (`make cross-targets`, library only), the same
  step CI ran inline, so a non-x86 break fails locally before a push;
  and it refuses a dirty tree at the first step instead of after the
  suites, since `check-repro` compares against `git archive HEAD`
  (`Makefile`, `.github/workflows/ci.yml`).
- The release-version gate was red again: consumer-facing commits
  landed after `## [0.13.0]` was cut with no later changelog entry.
  `.version` is bumped past the last tag in the same commit as this
  section, with the `TEST_VERSION` fallback and the SBOM regenerated to
  match (`build.zig.zon`, `tests/test_utils.h`, `SBOM.cdx.json`).
- New samples and sequences start at the configured default volume
  instead of a fixed level: a fresh or re-initialized sample reads
  `DIG_DEFAULT_VOLUME` and a fresh sequence reads `MDI_DEFAULT_VOLUME`
  (`9.x`: slot 23; pre-9.0 the `Pref` slots), so a preference set before
  `AIL_init_sample` / sequence creation is heard, and `AIL_sequence_volume`
  no longer reports a stale `1.0` before any set (`src/engine/digital.zig`,
  `src/engine/midi.zig`, `src/root.zig`). At the seeded defaults (127) the
  level is unchanged.
- Discarded miniaudio playback failures are logged with their result and
  description instead of being dropped: end-callback installs, stops and
  restarts in sample load/reset and reverb/low-pass removal (a failed stop
  now refuses the node removal, keeping the node installed under the
  playing voice), and the low-pass restore path (`src/engine/digital.zig`,
  `src/engine/input.zig`). Returned errors unchanged.
- Truncated error strings no longer end mid-character: `scrubErrorCopy`
  backs the cut off a split multi-byte UTF-8 sequence, and the soundfont
  already-loaded check compares paths through the platform folding
  (`fs_compat.pathEql`) like the sibling sites (`src/utils/logger.zig`,
  `src/engine/midi.zig`).

### Changed

- The log configuration line names the build version beside
  `mss_version` (`version {s}` from `build_options.version`), so two builds
  at the same `-Dmss-version` are distinguishable in a support report, and a
  malformed `SOURCE_DATE_EPOCH` is refused instead of parsed leniently
  (`src/utils/logger.zig`, `scripts/gate_common.py`). Documentation of the
  log format only on the logger side; no exported behaviour change.
- The ceiling helpers (`claimSlot`/`releaseSlot`) live in
  `src/utils/ceilings.zig` as the one definition every ceiling site shares,
  re-exported from `src/root.zig` as before; `src/utils/list.zig` keeps only
  the list edits. Internal only; no exported behaviour change.
- Documentation corrections with no exported behaviour change: redbook play
  takes millisecond offsets, the built-in filter's attachment is
  internal-only (`AIL_set_sample_low_pass_cut_off` is the external path),
  Bink audio naming, the soundbank lookup note, and the stale install /
  test-count claims (`README.md`, `CONTRIBUTING.md`, `docs/API_STATUS.md`,
  `docs/MSS_PLUGINS.md`, `docs/MSS_VERSION_HISTORY.md`, `src/api/miles.zig`,
  `src/engine/soundbank.zig`).

## [0.13.0] - 2026-12-12

### Fixed

- A size-less sample pointer whose RIFF header declares more bytes than
  the caller's buffer holds no longer reads past that buffer: the WAV
  format hint copied a fixed 4 or 8 KiB head from the pointer, which
  crashed when the buffer ended at an unmapped page (the Windows CI leg).
  The header is now parsed in place, touching only the bytes the decoder
  reads (`src/engine/digital.zig`).
- A RIB plugin loaded at the address of an earlier, released provider is
  unloaded on release again. `Provider.load` never registered its handle
  as live, so the earlier provider's release record made the later
  `deinit` a no-op, leaking the provider and keeping its module loaded
  (the Windows CI leak reports) (`src/rib/provider.zig`).

## [0.12.0] - 2026-12-12

### Changed

- First tagged release since 0.11.0. It ships every change listed under
  0.11.1 through 0.11.24, which were cut in `build.zig.zon` but never
  tagged or published.

## [0.11.24] - 2026-12-12

### Fixed

- Repeated RIB interface registration is a repeat, not a second copy:
  `registerInterface` keeps the first registration and returns its
  handle when the same name carries the same entries again, so a
  retried plugin load or a twice-run `RIB_Main` registration chunk no
  longer enumerates the interface twice; the same name with different
  entries stays a second registration (`src/rib/provider.zig`).
- The release-version gate (`make lint`) was red again: that
  consumer-facing commit landed after `## [0.11.23]` was cut with no
  later changelog entry. `.version` is bumped past the last tag in the
  same commit as this section, with the `TEST_VERSION` fallback and
  the SBOM regenerated to match (`build.zig.zon`,
  `tests/test_utils.h`, `SBOM.cdx.json`).

## [0.11.23] - 2026-12-12

### Fixed

- The shipped library's root module and the C test harnesses now carry
  the `-Dsanitize` C sanitizer flag (`sanitize_c`), as `c_impl` already
  did, so an instrumented build covers every C translation unit instead
  of only the bindings object (`build.zig`).
- The `gh` tarball download in the release workflow now carries
  `--max-time 300` beside `--connect-timeout 30`, like every other
  workflow download, so a peer that accepts and then stalls bytes
  fails the step instead of holding the job to its timeout
  (`.github/workflows/release.yml`).
- The release-version gate (`make lint`) was red again: the
  post-cut consumer-facing commits (`11b3b03`, enabling the passing DOC
  and float-conversion checks, and `6e74d04`) landed after
  `## [0.11.22]` was cut with no later changelog entry, so CI merge and
  release runs refused before any test ran. `.version` is bumped past
  the last tag in the same commit as this section, with the
  `TEST_VERSION` fallback and the SBOM regenerated to match
  (`build.zig.zon`, `tests/test_utils.h`, `SBOM.cdx.json`).
- `check-repro` and the release packager stage scratch trees under
  `zig-out/` with a relative `mktemp` template instead of the bare
  `mktemp -d` form, whose `/tmp/...` prefix names nothing a native
  Windows `zig.exe` can open under MSYS2/Cygwin (the fix
  `check-install-set` already applies) (`Makefile`,
  `scripts/package_release.sh`).
- `buildWavFromPcm` refuses a sample rate whose byte rate overflows the
  WAV header's 32-bit field instead of saturating the field to a value
  that disagrees with rate, channels and bytes per sample
  (`src/engine/audio_encoding.zig`); the v9 millisecond sample lookup
  keeps its effective rate in `f64`, so long positions no longer drop
  whole bytes at `f32` spacing (the large-factor saturation was already
  recorded under [0.11.20]) (`src/api/v9.zig`).
- `AIL_end_sample`, the 3D end and the v9 sample-group end are no-ops on
  an already-stopped sample: end fires only on the live-to-done
  transition, so a retried end after stop no longer fires the EOS
  callback or marks the sample done (`src/engine/digital.zig`,
  `src/api/v9.zig`).
- Decoder and sound-init failures in the sample, 3D-sample, sequence and
  WAV-decode load paths now log the miniaudio result and its description
  instead of returning a bare error the caller cannot diagnose, and a
  staged whole-file write that fails to remove its neighbour after a
  failed write, sync or short write logs the neighbour and destination
  it left on disk (`src/engine/digital.zig`, `src/engine/midi.zig`,
  `src/engine/audio_encoding.zig`, `src/utils/fs_compat.zig`).
  Returned errors unchanged.
- Sample re-initialisation clears the v9 playback delay, schedule time
  and scheduled start with the voice, so the delay/schedule getters no
  longer report a stale start on the re-initialized handle, and
  `Playback rate` joins the enumerated 3D sample attributes
  (`src/engine/digital.zig`, `src/root.zig`).
- The `mss.h` filter-property note names the `RIB_NOERR`/`RIB_NOT_FOUND`
  values (`0`/`2`) instead of the bare names (`src/mss.h`).
  Documentation only; no exported behaviour change.

### Changed

- CI passes the previously suppressed `DOC402` and `float-conversion`
  checks for the C test harnesses: the harness warning set gains
  `-Wfloat-conversion` and drops the no-longer-needed suppressions
  (`build.zig`), and the header/example gates now also error on
  float-to-int conversion (`scripts/check_header.py`,
  `scripts/check_examples.py`); the Python linter runs the docstring
  codes the tree passes (DOC102, DOC202, DOC402, DOC403, DOC502, D420,
  D421 in `ruff.toml`). No exported behaviour change.
- MIDI rendering snapshots the channel map once per buffer instead of
  loading a slot per event; the map cannot change mid-callback, so
  every event resolves as before (`src/engine/midi.zig`). No exported
  behaviour change.
- The atomic slot claims, the regular-file kind check and the error
  snapshot copies are shared helpers (`ceilings.claimSlot`/
  `releaseSlot`, `limits.isRegularKind`, `snapshotError`) instead of
  per-file copies, and the 64-bit seqlock types move to
  `src/utils/atomic64.zig` (`src/utils/ceilings.zig`,
  `src/utils/limits.zig`, `src/utils/atomic64.zig`, `src/utils/list.zig`,
  `src/root.zig`, `src/api/v8.zig`, `src/engine/asi.zig`,
  `src/engine/input.zig`, `src/engine/redbook.zig`,
  `src/engine/digital.zig`, `src/utils/fs_compat.zig`,
  `src/utils/logger.zig`). No exported
  behaviour change.

## [0.11.22] - 2026-12-11

### Changed

- Handle creation and release do O(1) work instead of scanning the
  live/released handle registries: `handle_registry` indexes each bounded
  set by (kind, address) with FIFO eviction through the same map, so
  tracking, claiming, and evicting at the 8192 caps no longer charge a
  full scan and an 8191-entry shift per call; the sets keep the fixed
  process-lifetime storage on a process-stable allocator, so a
  leak-checked test allocator still reports no registry growth
  (`src/utils/handle_registry.zig`).
  `filterForProvider` releases each driver's registry lock before the
  next instead of accumulating every one (via loop defers) until return
  (`src/root.zig`), and the v9 sample-group operations collect matches in
  a stack scratch for small groups instead of allocating per call
  (`src/api/v9.zig`). No exported behaviour change.

## [0.11.21] - 2026-12-11

### Fixed

- The release-version gate (`make lint`) was red on every checkout: the
  post-cut consumer-facing commit landed after `## [0.11.20]` was cut with
  no later changelog entry, so CI merge and release runs refused before
  any test ran. `.version` is bumped past the last tag in the same commit
  as this section, with the `TEST_VERSION` fallback and the SBOM
  regenerated to match (`build.zig.zon`, `tests/test_utils.h`,
  `SBOM.cdx.json`).
- The ELF fixup guard pages use the runtime page size
  (`std.heap.pageSize()`), not the 4 KiB minimum, so a 16 KiB or
  64 KiB kernel page on aarch64 Linux keeps the guard offset and
  `mprotect` length correct (`src/utils/dynlib.zig`).
- Reference DLL lookup in the version sweep falls back to a
  case-insensitive basename match, so a case-sensitive checkout
  finds `5.0b-mss32.DLL` instead of skipping it
  (`scripts/check_all_versions.sh`).

### Changed

- A native macOS target is refused by name at configure time, on any
  host, instead of failing deep in the vendored CoreAudio headers:
  the build is untested there and macOS is named only as a Wine host
  (`build.zig`).

## [0.11.20] - 2026-12-11

### Fixed

- `writeErrorLocked` zeroes the error-buffer tail past the NUL, so a
  shorter message leaves no readable trace of the previous, longer one
  (`src/root.zig`).
- Workflow and reproducibility archive extracts ignore archive ownership
  and permissions (`--no-same-owner --no-same-permissions`), so an
  archive carrying another user's ownership extracts cleanly
  (`.github/workflows/ci.yml`, `.github/workflows/release.yml`,
  `Makefile`).
- Filtered test runs no longer leak handle registries between
  filtered-out tests (`src/utils/handle_registry.zig`).
- The v9 millisecond sample lookup computes in `f64` from the start
  (a large finite rate factor no longer overflows to `Inf` in `f32`
  and saturates, and ordinary positions keep whole bytes), and the
  MIDI render guards a zero effective rate instead of dividing by
  zero (`src/api/v9.zig`, `src/engine/midi.zig`).
- `AIL_sprintf` formats into a fixed buffer and refuses output that does
  not fit the documented 4096-byte caller buffer whole, instead of
  overrunning a smaller buffer or truncating a compliant one
  (`src/bindings/c_impl.c`).
- Windows plugin DLLs load through `LoadLibraryExW` with the system,
  application and plugin directories searched and the current directory
  and `PATH` excluded, so a dependency plant in the working directory
  cannot shadow the vetted plugin's own DLL (`src/utils/dynlib.zig`).
  The ASI temp-directory stderr report scrubs its path and reason like a
  log record (`src/api/rib.zig`, `src/root.zig`).
- The Makefile no longer refuses a build with a misleading
  set-but-empty `SOURCE_DATE_EPOCH` error when `git` is missing or the
  tree has no history: the HEAD commit time is probed separately and
  the variable stays unset there, as documented (`Makefile`).
- The DLL loader refuses wrong-class/wrong-endian ELF images before any
  fixup walk (`src/utils/dynlib.zig`).

### Changed

- The shared path gates in `src/root.zig` are factored once and reused
  by the digital, soundbank and RIB provider callers; no exported
  behaviour change (`src/root.zig`, `src/api/digital.zig`,
  `src/engine/soundbank.zig`, `src/rib/provider.zig`).
- `make check-install-set` asserts ELF hardening (GNU_RELRO, BIND_NOW,
  non-executable GNU_STACK) on the shipped native library, and
  `make check-repro` byte-compares the COFF import library beside the
  DLL (`Makefile`, `build.zig`). `scripts/package_release.sh` records
  SHA-256 digests of the DLL and import library in `BUILDINFO.txt` and
  workflow/toolchain archives extract with `--no-same-owner
  --no-same-permissions` (`scripts/package_release.sh`,
  `.github/workflows/ci.yml`, `.github/workflows/release.yml`).

## [0.11.19] - 2026-12-11

### Fixed

- Processor setters and getters are atomic: sample, stream and driver
  processor slots swap/load with acquire-release ordering instead of
  plain reads/writes racing the audio thread, and filter cutoff/order
  updates serialize under one lock so the pair cannot interleave into a
  wrong node config or a torn 64-bit cutoff (`src/api/digital.zig`,
  `src/api/stream.zig`, `src/api/v7.zig`, `src/engine/filter.zig`).
- `AIL_last_error`, `AIL_file_error` and `RIB_error` return a
  thread-local snapshot copied under the error-buffer lock instead of
  the shared buffer, so a concurrent setter cannot rewrite a message
  mid-read (`src/root.zig`, `src/api/file.zig`, `src/api/rib.zig`).
  Logger once-only report flags are atomic (`src/utils/logger.zig`).
- `isSafeWritePath` now refuses the spellings the plugin gate already
  refused but the write gate accepted: a `~` component after a separator
  (`sub/~/out.wav`), a drive-relative name (`C:out.wav`), and a leading
  `.` component (`./out.wav`), each resolving against process state
  rather than the name a reviewer reads (`src/root.zig`).
- The enumeration perf gate now charges the trailing-star skip in
  `globMatch`, not only main-loop steps, and the per-term label sweep,
  so a tail-walking pattern or a shape that rescans per term cannot
  pass uncharged (`src/engine/miles_events.zig`).

### Changed

- Bus effect scans do less work per frame for the same output: the
  limiter and compressor fuse their quiet-prefix scan and per-sample
  loop into one pass, sample channel-level walks hoist the source
  channel count out of the per-entry loop, and the 5.1 volume/pan
  setter reuses its computed gain/pan terms instead of a second pow set
  (`src/engine/digital.zig`, `src/api/v7.zig`, `src/api/v8.zig`).
  No exported behaviour change.
- The threat model now names the live driver, device, and stream
  registry caps, the repeat-close handle registry, miniaudio's AVX2
  exclusion, and the test-only/build-only vendored units
  (`docs/THREAT_MODEL.md`).

## [0.11.18] - 2026-12-11

### Fixed

- `scripts/package_release.sh` refuses a set-but-empty `SOURCE_DATE_EPOCH`
  instead of silently stamping the HEAD commit time, as the `Makefile`
  already refuses it; only an unset variable uses that default.
- The enumeration perf gate now charges the labels-tokenize sweep
  `labelMatch` runs per query term, not only once per visited entry:
  with many query terms and long labels the inner tokenize rescans the
  labels per term, and charging once per entry read that shape as
  linear (`src/engine/miles_events.zig`, `src/main_test.zig`). The
  MThd perf gate likewise charges one fold unit per candidate, so a
  multi-byte compare re-read per candidate moves its counter instead
  of hiding inside the probe spans (`src/engine/audio_detect.zig`).
  Output unchanged.
- Name the MSS centre-pan factor once (`mss_math.pan_center_factor`) instead
  of repeating its literal at every centre and front/back site, and drop an
  orphaned doc block left on `createFileAbsolute` by the deleted
  `createFileTruncating`.
- Drain the loaded-soundbank registry in `shutdown()` (`closeAllBanks` in
  `src/engine/soundbank.zig`), so a bank the caller never released no longer
  leaks its registry entry and metadata copy on every startup/shutdown cycle.
- The exported `AIL_set_sample_low_pass_cut_off` /
  `AIL_set_stream_low_pass_cut_off` (and the quick spelling) only stored
  the normalized cutoff and forwarded it to an attached filter, but no
  exported call attaches one (`AIL_set_sample_filter` is never exported),
  so an external caller heard unfiltered audio at any cutoff. The setters
  now drive a built-in per-sample `ma_lpf_node` (`Sample.low_pass_node`,
  `src/engine/digital.zig`) whenever the cutoff is below fully open,
  composing ahead of an attached filter, reverb, or v9 bus instead of
  replacing them, and reopening the cutoff removes it. Occlusion, which
  drives the same cutoff, is muffled as documented.

### Changed

- Agent rules now point to the canonical release text in
  `CONTRIBUTING.md` "Before you push" and this file's "Release process"
  instead of restating it, so the two cannot drift; the comment-only
  edit rule names `zig fmt --check` comment indentation, which is what
  the gate checks (`AGENTS.md`).

## [0.11.17] - 2026-12-11

### Fixed

- The repeat-close handle registries (`src/utils/handle_registry.zig`) keep
  fixed process-lifetime storage and no longer grow a list from the
  caller's allocator, so a leak-checked test allocator no longer reports
  the registries' growth as that test's leaks and leaves the lists
  pointing into freed memory for the next test; a filtered
  `make test FILTER=redbook` crashed on that dangling list while the full
  suite passed by ordering. Output unchanged.
- Scrub the `AIL_last_error` and `AIL_file_error` buffers of control and bidi
  characters, so a game-named path cannot forge log lines or render reversed
  in the message a game logs or shows; stage the `AIL_file_write` and
  `AIL_WAV_file_write` whole-file writes through an entropy-named neighbour
  that renames over the destination only when complete, so a failed write
  stores nothing and leaves any previous file intact, and refuse a symlink
  final component without following it (`fs_compat.writeWholeFile`).

## [0.11.16] - 2026-12-11

### Changed

- MIDI and mix rendering do less work per event and frame for the same
  output: the mix clipping pass is one fused pass (each sample read once)
  instead of a scan then a re-clip of the tail, `tml_message` parameter
  fields are read in place instead of through per-event C thunks
  (`openmiles_tml_get_*` removed, `src/engine/midi.zig`,
  `src/bindings/c_impl.c`), and note-on velocity gain is a precomputed
  table bit-for-bit equal to the division it replaces
  (`src/engine/digital.zig`, `src/engine/midi.zig`). No exported behaviour
  change.

## [0.11.15] - 2026-12-11

### Fixed

- Live-handle registries that only grew now stop at a ceiling, so an
  open-without-close loop cannot accumulate engines, soundfonts, capture
  devices, decoder streams or event systems until the process dies:
  digital and MIDI drivers (64 each), capture inputs (16), ASI streams
  (256), memory streams and event constructs (256 each), Redbook handles
  (16) and Miles event systems (64) refuse new handles past the cap
  instead of growing without bound. `DigitalDriver.init` also deinitializes
  its reserved system-state stack before freeing the driver on the
  engine-init and untrackable paths, instead of through an errdefer that
  ran after the free.

## [0.11.14] - 2026-12-11

### Changed

- A direct `zig build` now refuses the ambient `ZIG_GLOBAL_CACHE_DIR`,
  `ZIG_LOCAL_CACHE_DIR`, `ZIG_LOCAL_PKG_DIR`, `ZIG_LIB_DIR` and `ZIG_LIBC`
  overrides (naming the variable), matching the Makefile, the gates and the
  packager, which already drop them. Verified builds are unaffected; a
  substituted stdlib or redirected cache no longer builds silently.
  `scripts/check_all_versions.sh` drops the same variables and pins
  `PYTHONHASHSEED=0` on a direct run, as it already pinned locale and
  timezone.

## [0.11.13] - 2026-12-11

### Fixed

- Instance enumeration now charges the bytes `labelMatch` sweeps, not
  probes alone: each visited entry charges the query and label bytes it
  tokenizes, so a growing query re-spanned per entry moves the counter
  instead of hiding in the visit charge (`src/engine/miles_events.zig`,
  `src/main_test.zig`).
- The enumeration perf gate now charges each `globMatch` loop step
  (star retries and `?` continuation skips included), not only the
  attempt, and its null-query walk carries the lower bound the MThd
  gate has: a glob body that rescans per retry passes the old gate on
  its short test labels whatever its cost on a long label, and a
  counter that never charges passed the first walk (`src/engine/
  miles_events.zig`, `src/main_test.zig`). The gate gains a long-label
  star-query walk bound the same way. Output unchanged.

## [0.11.12] - 2026-12-11

### Fixed

- A duplicate end-of-sound delivery no longer re-fires EOB/EOS: the
  `Sample` and `Sample3D` EOS bridges and `end()` claim the ended state
  with one compare-exchange, so a second bridge call (at-end re-fire, or
  the bridge racing `end()`) is a no-op and cannot restart the loop on
  the spent count (`src/engine/digital.zig`). A repeat bus limiter or
  compressor enable likewise keeps the installed node instead of
  removing and reinstalling it.

## [0.11.11] - 2026-12-11

### Fixed

- A malformed `SOURCE_DATE_EPOCH` is now refused at make parse time
  instead of silently stamping archives with the host or HEAD time:
  set-but-empty and non-integer values fail like `FILTER=` does, and
  the gate subprocess environment replaces a malformed epoch with 0
  instead of passing it through (`Makefile`,
  `scripts/gate_common.py`).
- The `TMPDIR` fallback report no longer claims a changed environment
  is never re-read: `tempDir` reads it on every open, so only the
  one-shot report mark is process-lifetime (`src/api/rib.zig`).
- Error buffers no longer leak a silently cut prefix or raw control
  characters: a message longer than the scratch or the 255-byte buffer
  reports "Error message too long", stored error text is scrubbed
  like a log record (`src/root.zig`, `src/utils/logger.zig`), and a
  raced symlink at the log name refuses (`src/utils/logger.zig`).
  Regular-file gates now refuse anything but a proven regular file:
  plugin loads (`src/rib/provider.zig`), overwrites through
  `createFileTruncating` (`src/utils/fs_compat.zig`), file opens, and
  the owner-only mode on the overwrite neighbour. The Windows
  MAX_PATH bound is shared across redistributable-directory handling
  (`src/root.zig`, `src/rib/provider.zig`).
- Contributor-path preflights name the fix before any work runs:
  `make check-repro` refuses a tree with no git history (an archive
  export) up front instead of building twice and failing in `tar`, and
  `make setup-tools` asserts the pinned Python first instead of leaving
  uv to report the missing minor. The `CONTRIBUTING.md` uv row names
  the pinned Linux x86_64 tarball (the asset CI verifies) instead of
  an undefined `${UV_ASSET}` placeholder.

### Added

- `make list-tests` prints every declared test name, one per line, so a
  `FILTER=` substring can be picked without grepping `src/` by hand.

### Changed

- Filtered test runs compile only the test binary whose declared names
  contain the filter (`test-main`/`test-engine`,
  `test-baseline-main`/`test-baseline-engine`), so a conversion-only
  baseline run and a single-root edit-loop run no longer recompile the
  other root's bundle to run zero tests. No exported behaviour change.
- A filtered test run (`-Dtest-filter`, `make test FILTER=`) now runs the
  tests it names instead of exiting 0 having run zero tests: the
  per-root filter scan (`scripts/filter_roots.py`) names the binary each
  filter matches in, and `build.zig` refuses a filter matching no
  declared test name before any compile work.
- `src/mss.h` declared `AIL_set_sample_volume_pan` as `(S32 volume, S32 pan)`
  and `AIL_quick_set_volume` as `(S32, S32)` at every version, but the DLL
  (and the implementations) take F32 levels from 6.5 and 6.2 respectively:
  a caller compiled against the header had its float arguments converted to
  small integers, which the DLL then read as denormal floats, so combined
  volume/pan was silence. The header now splits `AIL_quick_set_volume` at
  6.2, spells `AIL_set_sample_volume_pan` in F32, and declares the exported
  `AIL_set_stream_volume_pan` it omitted. `scripts/check_header.py` gains a
  PARAM gate comparing each declared scalar parameter kind (S32/U32/F32 or
  a pointer to one) against the implementation, which ARITY cannot see.

## [0.11.10] - 2026-12-11

### Fixed

- Shared state touched from more than one thread is now synchronized:
  filter sample lists are guarded against a concurrent detach during
  teardown, the system-state stack depth is updated under the driver
  registry lock, sample/provider user-data slots are atomic, the MIDI
  sample rate is one atomic load (no torn cached frame time on the audio
  thread), and the one-line temp-directory report cannot tear.
- The shipped x86-windows DLL cross-build failed again on 64-bit atomics:
  the sequence time fields used `std.atomic.Value(u64)`, which Zig 0.17.1
  rejects for x86-windows (`@atomicStore`/`@atomicLoad` accept at most
  32 bits), so `make cross`, `make check-repro`, the version parity sweep
  and CI's cross-build all broke while the native build passed. The
  sequence fields now use a split-halves seqlock atomic
  (`src/utils/atomic64.zig`), the same pattern `CapturedOnceI64` already
  uses for the virtual clock base.
- `make check-repro` now refuses a dirty working tree by name instead of
  comparing the working tree against `git archive HEAD` and failing (or
  passing on stale binaries) without naming why: the mirror is HEAD, so
  an uncommitted change made the two sides different sources.
- The debug log no longer follows a symlink planted at the log name after
  the pre-open stat: a missing log name is exclusive-created, so a raced
  link refuses instead of receiving log appends (`src/utils/logger.zig`).
  Stale threat-model anchors for the CI workflow moved with the file.
- Dead duplicate handle registry removed (`src/utils/handles.zig` was
  unreferenced; `src/utils/handle_registry.zig` is the live one), the
  loop-range clear shared by both no-loop arms of `applyLoopBlock` is
  one helper (`src/engine/digital.zig`), and `loadDLS` reports a bank
  concurrently swapped away as a load failure instead of panicking on
  the unwrap (`src/engine/midi.zig`).

### Changed

- Filtered test runs compile only the test binary whose declared names
  contain the filter, so a conversion-only baseline run and a
  single-root edit-loop run no longer recompile the other root's bundle
  to run zero tests. `zig build compile-all` and `make compile-all`
  compile every artifact from the build graph in Debug, installing
  nothing, so a Debug-only error fails in `make check` and CI instead
  of in the next single-test run. No exported behaviour change.

## [0.11.9] - 2026-12-11

### Fixed

- The bundled dr_wav, dr_flac and dr_mp3 decoders’ MIT-0 grant is now read
  from the file-tail license bytes in `deps/miniaudio.h` and checked
  against the project license, instead of being typed into the SBOM
  generator; a header swap dropping the tail grant fails `make lint`.
- Repeat soundbank close is safe: `registryRelease` no longer
  dereferences the bank to decide, tests membership by address under
  the registry lock, and only the last reference unregisters and frees
  (`src/engine/soundbank.zig`).
- Broken builds restored and zig env leaks sealed: digital engine and
  root registry fixes, `Makefile` and `scripts/package_release.sh`
  environment handling (`Makefile`, `scripts/gate_common.py`,
  `scripts/package_release.sh`, `src/engine/digital.zig`,
  `src/root.zig`).
- Saturate clock and 3D pitch overflow: virtual clock clamps at
  `maxInt(i64)`, Sample3D pitch saturates instead of storing an
  infinite ratio (`src/engine/digital.zig`, `src/utils/clock.zig`).
- Contributor-path preflights name the fix before any work runs:
  `make check-repro` refuses a tree with no git history (an archive
  export) up front instead of building twice and failing in `tar`, and
  `make setup-tools` asserts the pinned Python first instead of leaving
  uv to report the missing minor. The `CONTRIBUTING.md` uv row now
  names the pinned Linux x86_64 tarball (the asset CI verifies) instead
  of an undefined `${UV_ASSET}` placeholder.

- Whole-file reads refuse a file that changed size under the read:
  `readWholeFile`, `AIL_file_read`, and `Sample.loadFromFile` size from
  the stat, so a file still being written read whole at the old size and
  decoded truncated with no signal. Each reader re-stats the open handle
  after the read (`sameLengthAfterRead`, `src/utils/limits.zig`) and
  refuses a grown or shrunk file before any decoder sees it.
- The built-in ASI stream decoder reads its file once, in memory,
  instead of reopening the disk on every process and seek call: open
  goes through the bounded whole-file reader, and the image is freed
  after the decoder uninitialises (`src/engine/asi.zig`). A game thread
  filling a stream no longer waits on disk per chunk, and a file grown
  after its stat refuses at open instead of decoding truncated.
- A contended log record drops instead of blocking its caller: render
  path and audio callbacks log through the same mutex a staged flush
  holds across a disk write, so a callback waited for a journal write.
  `emit` now tries the lock and drops (counted once on stderr) when it
  is held (`src/utils/logger.zig`).
- The `MThd` scan verdict now charges bytes swept, not probes: the scan
  caches each case's next candidate (one sweep per case) and the counter
  charges each probe's span, so a tail rescan per candidate fails the
  bound instead of passing it (`src/engine/audio_detect.zig`,
  `src/main_test.zig`). Output unchanged.
- Sample buffer info resolves the buffer head instead of the newest
  segment's tail (`src/api/digital.zig`).

### Added

- `make list-tests` prints every declared test name, one per line, so a
  `FILTER=` substring can be picked without grepping `src/` by hand.

## [0.11.8] - 2026-12-11

### Fixed

- The vendored SSE2/NEON f32-to-s16 conversion now clips each lane to
  `[-1, 1]` before scaling, matching the scalar reference: pack saturation
  alone mapped below -1 to -32768 in the 8-wide batch while shorter batches
  clipped to -32767 (`deps/miniaudio.h`, local patch recorded in
  `deps/README.md`). The vendored-conversion test now carries out-of-range
  lanes in the SIMD batch and a random sweep.
- `make test-v4 FILTER=...` filtered runs now name the `channel_mask`
  test they skip at mss-version 4 (`mss_version < 80`), instead of
  reporting only the summary's skip count; `make test` and
  `make sanitize` unfiltered runs now fail if the skip probe fails
  instead of running green unnamed. No gate saving: a filtered run
  that selects the v4-skipped test now states that skip.
- Vendored PCM conversion and gain smoothing now match their scalar
  references bit-for-bit on every format pair and channel layout:
  f32 to s16 clips out-of-range lanes before the saturating pack,
  u8 to s32 no longer shifts a negative value, and the gainer
  interpolates the remaining smoothing window (whole frames, twice-stepped
  stereo/5.1 unrolls) instead of running past it. No AVX2 form ships.
- `make test` compiles again: `src/engine/input.zig` and
  `src/engine/redbook.zig` called `root.trackLiveHandle` /
  `root.claimHandleRelease` with no `root` declared (0.11.7's handle
  idempotence change). Both now reach the registry through the
  `handle_registry` leaf (`src/utils/handle_registry.zig`).
- Virtual clock advance saturates at `maxInt(i64)` instead of overflowing:
  `Clock.advance` checks the addition (`@addWithOverflow`) and clamps,
  so a step past the top pins at the maximum in Debug and ReleaseFast alike
  (`src/utils/clock.zig`).
- Stale v9 loop-samples test corrected to the 0.11.6 frame contract:
  per-channel samples are frames, so 3 samples on stereo is frame 3,
  not frame 2 rounded from 1.5 (`src/main_test.zig`).
- Performance verdicts no longer ride on wall time or on a scan counter
  that missed the work it guarded: the sound-bank swap test's elapsed
  500 ms wait decides nothing (its counts and states still decide; it
  no longer skips outside ReleaseFast or asserts a wall-clock lower
  bound), the enumeration counter now charges each `labelMatch` glob
  attempt and each probe alongside visits, and the `MThd` scan gains a
  work-count test that fails if either case rescans its tail per
  candidate. No exported behaviour change.
- v9 loop samples on compressed formats land at the requested frames:
  `AIL_set_sample_loop_samples` now routes through the block-byte
  conversion instead of `frame * decoded bytes-per-frame`, which shifted
  IMA ADPCM loops blocks away from the request (`src/api/v9.zig`).
- Threat-model anchor for `AIL_set_async_callbacks` re-pointed at its
  current line after the `src/api/v9.zig` edit (`docs/THREAT_MODEL.md`).
  `make lint` passes again.
- 32-bit DLL target compiles again: `last_serve_ns` no longer uses
  a 64-bit atomic, which does not compile for x86-windows; it uses
  the 32-bit-halves locked cell (`src/engine/digital.zig`).
- Concurrent handle creation, system-state push/pop, sample attributes and
  once-only reports race plain shared state: the sample, sample-3D and
  filter ceilings are re-checked under the driver's registry lock so two
  racing opens cannot both take the last slot, the v9 system-state stack
  runs under the same lock, the v9 sample id, bus and level mask are atomic
  bits as in `Sequence`, and the temp-directory and refused-sleep reports
  claim their once-only mark atomically (`src/engine/digital.zig`,
  `src/engine/filter.zig`, `src/api/v9.zig`, `src/api/rib.zig`,
  `src/utils/clock.zig`). No exported behaviour change.

### Changed

- Agent and contributor rules corrected to the release gate's actual
  contract and tightened: the gate also fails a consumer-facing change
  landed after its section was cut with no later changelog entry, so
  post-cut changes belong under `## [Unreleased]` of the next version,
  never in the cut section; comment-only edits run `make lint` only
  (`make test` cannot see them) (`AGENTS.md`, `CONTRIBUTING.md`).
- Analysis gate tightened and release version un-staled: Ruff preview rules
  `PLR0914`, `PLR6201`, `S404`, `DOC402` and `RUF105` run in `make lint`
  (the S404/PLR0914 ratchets name the files/functions not yet clean, like
  the existing ANN/D ratchet), the renamed `TCH` selector is dropped for
  `TC`, and the post-0.11.7 consumer-facing commits are recorded here
  instead of extending the cut 0.11.7 section.

## [0.11.7] - 2026-12-11
### Changed

- The plugin scans no longer allocate a per-file provider-list snapshot to
  test for an already-loaded plugin: `driverPluginLoaded` reads the
  driver's list and the application list under `provider_mutex` in one
  hold (`src/root.zig`, `src/engine/digital.zig`). No exported behaviour
  change.
- The linear `MThd` scan resumes each case (`M`/`m`) past its own hits, so
  an image dense in one case no longer rescans its tail once per candidate
  (`src/engine/audio_detect.zig`). No exported behaviour change.
- Per-block audio loops skip redundant rescans and reloads
  (`src/engine/digital.zig`, `src/engine/midi.zig`): the limiter resumes
  its per-sample loop at the first loud sample instead of rescanning
  the proven-quiet prefix, the mix clipping pass likewise resumes at
  the first out-of-range sample, the MIDI render loop carries its
  playback clock in a local instead of re-loading the atomic per note
  and per beat, and the 3D auto-tick clamps each axis instead of
  classifying it. Output is byte-identical; no exported behaviour change.
- Per-frame and per-item loops do less work for the same output: the mix
  clip pass resumes at the first sample that needs clipping instead of
  rescanning the quiet prefix, and the MSS volume/pan power laws skip the
  libm call at exact 0 and 1 (`src/engine/digital.zig`, `src/api/v8.zig`,
  `src/utils/mss_math.zig`). `StreamSource.bufferInfo` reads both slots
  under one lock so the pair cannot straddle a drain
  (`src/engine/stream_buffer.zig`).

### Fixed

- Discarded reroute and file-operation failures are now named instead of
  dropped: bus and filter re-routes that fail log the sample or bus and
  the miniaudio result, a refused sequence stop is logged before uninit,
  and `AIL_file_read`/`AIL_file_size` stat, read and size errors name the
  path (and the size or limit where relevant) (`src/engine/digital.zig`,
  `src/engine/filter.zig`, `src/engine/midi.zig`, `src/root.zig`).
- Agent and contributor rules corrected to the gate's actual release
  contract: record under `## [Unreleased]`, then bump `.version` past the
  last tag and cut the section in the same commit; never extend a cut
  section (`AGENTS.md`, `CONTRIBUTING.md`). Duplicate `make test-v4` line
  in `CONTRIBUTING.md` dropped.
- Threat-model anchors re-pointed at the lines the plugin-scan and
  digital/load symbols moved to, and the scan-dedup control reworded for
  `driverPluginLoaded` (`docs/THREAT_MODEL.md`). `make lint` passes again.
- Gate Python pinned to UTF-8 (`PYTHONUTF8=1` in the `Makefile` and both
  workflows), so a gate under `LC_ALL=C` reports its finding instead of
  crashing with `UnicodeEncodeError` on a non-ASCII path or test name.
- Configuration spellings that silently picked one value now fail fast or
  report the refusal: setting both `-Dmss-version` and `-Dmss_version` to
  different values is refused instead of preferring the hyphenated spelling,
  `make test FILTER=` (set but empty) is refused instead of running the
  whole suite, an invalid `OPENMILES_DEBUG` still prints the resolved
  configuration line, and a rejected `TMPDIR` is reported once per process
  instead of on every in-memory provider open.

## [0.11.6] - 2026-12-11

### Breaking

- Zig API (`src/root.zig`): the dead re-exports `satU64`,
  `imaSamplesPerBlock`, `DecodedPcm`, `releaseAllChannels`,
  `HPROVIDER`, `RIB_alloc_provider_handle_ptr`,
  `RIB_register_interface_ptr`, `RIB_unregister_interface_ptr`,
  `ADPCMDATA`, `FileCallbacks`, `setOpenFileError`,
  `fileCallbackReadAllMalloc`, `fileCallbackReadAllInto`,
  `last_digital_driver`, `last_midi_driver`, `claimMidiDriverClose`,
  `destroyDigitalDriver`, and `destroyMidiDriver` are removed, and
  `Redbook.trackCount` is deleted. None had an in-tree caller by that
  spelling; the C ABI export tables are unchanged. Migration: name the
  defining leaf (`src/utils/saturate.zig`, `src/engine/audio_encoding.zig`,
  `src/engine/midi.zig`, `src/rib/provider.zig`), read the current driver
  through `lastDigitalDriver` / `lastMidiDriver`, and drop `trackCount`
  calls (a disc-less Redbook always reported 0).

### Fixed

- Threat-model drift after the plugin-scan snapshot removal: references
  re-anchored, the already-loaded scan checks updated to the single-lock
  `driverPluginLoaded` path, registry count caps and the unattested CI
  workflow artifact added. No exported behaviour change.
- The aarch64 library-build note now names the targets that actually build
  (`thumb-*-gnueabihf` has no `pthread.h` in vendored headers; macOS needs
  the SDK CoreAudio headers), and the ELF guard-page test uses libc
  `mprotect` instead of raw Linux syscalls.
- The tree builds again: `Provider.publishImage` logs through its leaf
  logger instead of the root hub it does not import, the saturating decoder
  seek test reaches its `pub` context and seek, and the virtual clock
  saturates at `maxInt(i64)` on advance instead of overflowing in safe
  builds.
- Repeating a handle release no longer frees freed memory: a second
  `AIL_release_sample_handle`, `AIL_release_3D_sample_handle`,
  `AIL_close_filter`, `AIL_release_timer_handle`, `AIL_close_input`,
  `AIL_redbook_close`, `AIL_mem_close`, `AIL_close_event`, or the ASI
  stream close ends in the state one release left (a repeat
  `AIL_mem_close` reports an empty buffer) instead of dereferencing the
  freed handle. Tracked by address only, so the freed fields are never
  touched.
- `AIL_set_sample_loop_samples` counts per-channel samples (frames), not
  bytes: a 100/200 count on a stereo sample now loops frames 100/200
  (reported in bytes as 400/800), where the channel divide placed it
  half as far.
- Mixer millisecond-to-frame and playback-delay conversions round to the
  nearest frame instead of truncating, and the clock, frame, beat, and
  decoder-seek arithmetic saturates instead of wrapping or panicking at
  the integer extremes; a NaN compressor envelope no longer silences
  later clean frames.
- `OPENMILES_DEBUG` ignores surrounding whitespace (`" 1 "` is on) instead
  of reporting a padded launcher value as invalid, and an unreadable
  `.version` in `build.zig.zon` fails the configure instead of baking an
  empty version into the build.
- The ADPCM and WAV builders and event construction refuse inputs past
  the shared 256 MiB load ceiling before allocating, instead of growing
  without limit.
- Gate CLIs pin Python to UTF-8 under `LC_ALL=C`.
- Documentation counts and bus/filter/startup descriptions match the code
  (`README.md`, `docs/API_STATUS.md`, `docs/MSS_PLUGINS.md`, `src/mss.h`).
- Numeric saturation: the virtual clock pins at `maxInt(i64)` instead of
  overflowing past it, Sample3D pitch saturates instead of storing an
  infinite ratio, and the engine test roots for input and redbook compile
  again.

### Changed

- A closed provider leaves the application list with `removeFirst`
  (swap-remove), so enumeration order after an unlink may change; the
  plugin scan reads the loaded lists under one lock instead of copying a
  per-file snapshot.
- Module boundaries: the library clock and the miniaudio result
  description live in `src/utils/clock.zig` and `src/utils/ma_result.zig`
  (re-exported from `src/root.zig` under their public names), and the
  duplicated result description in `audio_encoding.zig` is gone. Lint
  gates and C warning groups tightened (`-Wstrict-overflow=5`,
  `-Warray-bounds`, `-Walloca`); no exported behaviour change.

## [0.11.5] - 2026-12-11

### Fixed

- Post-cut consumer fixes: sample routing and spatialization restored on
  load, the v8 stage-property cursor cleared on empty walks. `make check`
  gains the CI `-Dmss-version=4` test run (`make test-v4`), and
  `make clean` now also removes the release staging tree, the zig global
  cache, and Python caches.
- Concurrent-preference, serve, sample-status, driver-factor and logger
  configuration races: preference read-modify-write is one atomic add
  (`addPreference`); `AIL_serve` claims its interval once and tracks its
  baseline and auto-source count atomically; sample paused/started/stopped
  state and the v6 master volume, 3D factors and v7 master-reverb state are
  atomic; the one-time configuration line is claimed and rendered under the
  logger lock so a racing `init` cannot tear the path or source it prints.

### Changed

- Input opening is deduplicated and partial-write cleanup is consolidated
  (`src/api/input.zig`, `src/api/file.zig`, `src/api/digital.zig`,
  `src/api/midi.zig`, `src/utils/fs_compat.zig`). No exported behaviour
  change.

## [0.11.4] - 2026-12-11

### Fixed

- A repeat `AIL_start_sample` / `AIL_start_3D_sample` (and their
  `AIL_start_sample_at`, scheduled-start and playback-delay twins) or
  `AIL_start_sequence` on a voice that is already playing no longer rewinds
  it or re-fires its start callback: the second start is the same operation.
  An explicit new start (an `AIL_start_sample_at` offset, a reschedule, or a
  changed playback delay) still restarts, and a stopped, paused-after-stop,
  or finished voice starts as before.
- Gate CLIs name a mistyped flag instead of the missing argument, answer
  `-h`/`--help` and `--version` under `sh`, and refuse to wait on a terminal
  stdin: `check_test_collection.py --no-run` now exits 2 naming the pipe to
  use instead of hanging for EOF.
- Threat model and `SECURITY.md` corrected where the code already
  disagreed: `AIL_input_info` returns only a frame count and no shipped
  export hands microphone PCM to a caller; `isSafeWritePath` also
  refuses a leading `~` and a UNC path; the Miles no-op setters
  (`MilesRegisterRand` and siblings) are now named as stored-but-never-
  invoked; and the single-point-of-failure and vendored-surface notes
  name the direct whole-file path, the `dest` VFS form, the ELF fixup,
  and SBOM generation. No code change.
- The built-in ASI stream provider no longer advertises `.ogg`: no Vorbis
  decoder is compiled in (miniaudio's stb_vorbis backend needs an
  `stb_vorbis.h` this tree does not vendor), so Ogg Vorbis streams stay
  with an external `Mssogg.asi`/`Ogg.asi` plugin when a game ships one.
  The `Input file types` attribute now lists only `.mp3`, `.wav`, `.flac`.
- CI no longer restores the Zig global cache by version prefix: a bumped
  compiler never restores another version's cache objects, matching the
  release workflow's exact-key cache.
- `make check-repro` now also rebuilds the native ReleaseFast library
  (`libmss32.so`) from a pristine copy under a different path, timezone and
  locale and compares it byte for byte, as it already did for the shipped
  DLL. A path, timezone or locale leak into the native image (DWARF,
  build-id) previously went unnoticed because only the DLL was compared.
  On a host with no native library the half is skipped with a note.
- `scripts/check_exports.py` usage line now matches `ruff format`, so
  `make lint` passes again.
- Provider, interface, in-memory image, and pending soundfont-close
  registries now stop at ceilings (256 tracked providers per list, 256
  interfaces per provider, 64 open images, 16 pending bank closes) instead
  of growing for the life of the process. A refused adoption unloads its
  module, a refused registration frees its interface, an image past the
  ceiling stays usable but untracked, and a bank past the pending ceiling
  is closed by the swapping call. Matches the existing sample, filter,
  timer, sequence, and bank ceilings.
- Sample, filter, timer, and sequence registries are now bounded: per-driver
  digital samples (1024), 3D samples (4096), open filters (64), and the global
  timer and tracked-sequence lists refuse new handles past their ceilings
  instead of growing without limit on a leaking or hostile caller. A freed
  slot admits a new handle again.
- Lint gates tightened: C warning groups the tree already passes
  (`-Wshadow-field`, `-Wsizeof-pointer-memaccess`,
  `-Wzero-as-null-pointer-constant` everywhere; `-Wcomma`, `-Wundef`,
  `-Wbad-function-cast`, `-Wcast-function-type`, `-Wswitch-enum` in the
  harness/header gates) are now errors, Python annotation/docstring rules
  run as a per-file ratchet instead of being off wholesale, and
  `tests/test_utils.h` gains its missing final newline.
- `AIL_digital_configuration` and `AIL_stream_info` report the
  `DIG_F_MULTICHANNEL_MASK` spelling on MSS 8.0+ for more than two channels
  (count in the high 16 bits), matching `AIL_WAV_file_write`; a wide driver
  or stream no longer reports stereo. Pre-8.0 keeps the stereo code.

### Changed

- Per-block audio loops (limiter, compressor, mix clipping, tempo-fade
  refresh) in the digital, MIDI, and stream engines
  (`src/engine/digital.zig`, `src/engine/midi.zig`,
  `src/engine/stream_buffer.zig`) skip redundant work: their per-frame
  branches and copies when the block is quiet or unchanged. No exported
  behaviour change.
- The MSS math helpers (`clampUnit`, `clampUnitOr`, `v6Scale128`,
  `mssVolumeToGain`, `gainToMssVolume`, `deg2rad`, `mss_epsilon`,
  `user_data_slots`, `userDataIndex`, and siblings) moved from
  `src/root.zig` to the leaf `src/utils/mss_math.zig`; `root.zig`
  re-exports every name, so the `openmiles.*` spellings are unchanged
  and engine files name them without the hub. A caller that imported
  the helpers by file path imports `src/utils/mss_math.zig` or the
  re-export instead. No exported behaviour change.
- Docs and comments only: corrected the release notes and stale counts
  (the threat-model corrections for the microphone and log sink stand as
  recorded under 0.11.2).
- `AIL_serve` now advances only the 3D sources with auto-update enabled
  instead of scanning every 3D handle on every call; sources no longer
  auto-updating drop out of the per-frame walk.
- Module boundaries: the library clock and the miniaudio result
  description live in `src/utils/clock.zig` and `src/utils/ma_result.zig`
  as std-only leaves (re-exported from `src/root.zig` under their public
  names), so `engine/redbook.zig`, `engine/soundbank.zig`,
  `engine/stream_buffer.zig`, `engine/input.zig`, `rib/provider.zig` and
  `engine/audio_encoding.zig` no longer import the stateful root hub
  only for a leaf symbol. The duplicated result description in
  `audio_encoding.zig` is gone; all callers name the one leaf.

## [0.11.3] - 2026-12-11

### Fixed

- v7 3D dead reckoning saturates on overflow: `AIL_update_sample_3D_position`
  and `AIL_update_listener_3D_position` no longer store infinity when finite
  velocity times `dt_ms` exceeds the f32 range, matching `Sample3D` dead
  reckoning. The setter would return the infinity verbatim, and it would
  poison every later position step.
- FLAC files are now classified by `AIL_file_type` as the OpenMiles-only
  `AILFILETYPE_FLAC` (25) instead of UNKNOWN; MSS has no FLAC type, but the
  built-in codec provider decodes FLAC.
- Miles 6 master volume 128 (full) is preserved end to end: the setter
  accepts 0..128, `v6Scale128` caps its output at 128, and only the getter
  still clamps to 127. A sample's Miles 6 gain now derives from its original
  volume, not the volume passed to the setter call.
- Digest-pinned requirements files and `SBOM.cdx.json` stay LF on Windows
  checkouts (`.gitattributes`), so CRLF conversion can no longer break
  `sha256sum -c` or the byte-for-byte SBOM check. The native macOS build is
  documented as untested (no CI matrix leg); README names macOS only as a
  Wine host.
- `check-repro` stages its pristine copy with `git archive` instead of
  GNU tar `--null`, which BSD tar rejects; the double-build proof now
  runs on macOS and FreeBSD tar as well as GNU tar.
- Gate scripts run with an isolated environment (`LC_ALL=C`, `TZ=UTC`,
  deterministic hash seed), and CI gains a reproducibility check, so gate
  output no longer depends on the caller locale or timezone.

## [0.11.2] - 2026-12-11

### Fixed

- `AIL_set_sample_volume_levels` with a negative level no longer reports
  silence from the float getter while the engine plays the other channel at
  full volume; the 5.1 levels setter got the same ratio clamp. A NaN 3D
  occlusion no longer silences the voice it is stored on.
- Defined shifts in the vendored PCM conversions: left-shifting a negative
  signed value and right-shifting into a signed type in the miniaudio
  `__reference` bodies and dr_wav A-law/mu-law converters was undefined
  behaviour. The shifts now run over the unsigned counterpart and cast
  back, with identical results. A `test-baseline` target runs the
  conversion tests at the shipped baseline ISA level.
- `AIL_enumerate_output_filter_driver_properties` and
  `AIL_enumerate_output_filter_sample_properties` now clear the caller's
  cursor on the empty (no output-filter driver) walk, like the v7
  attribute siblings.
- `AIL_file_type` now classifies FLAC (`fLaC`) files as the new
  `AILFILETYPE_FLAC` (25, OpenMiles-only: MSS has no FLAC type), instead of
  `AILFILETYPE_UNKNOWN` for a file the built-in codec provider decodes.
  Miles 6 master volume keeps its full 128 setting: the setter stores
  0..128 and the scale no longer overshoots full gain, while the getter
  still reports at most 127.
- Threat model corrected the microphone PCM handover claim: `AIL_input_info`
  returns only a frame count and no export exposes the captured bytes. The
  model and `SECURITY.md` now name the Windows debug-stream log sink, the
  live MIDI sends, the `MilesAsync*` no-op stubs, and the vendored `tml.h`
  parse of converted SMF.
- CLI exit codes and pipe handling align across gates and harnesses.
- Enumerate-visit counts replace a benchmark citation in the tests.
- Sized bare-pointer sample loads decode through bounded callbacks at the
  header-declared extent, so a lying RIFF size cannot slice past the
  caller's allocation.

### Changed

- The `scripts/*.py` gates' shared parser and pinned-zig lookup now live
  once in `scripts/gate_common.py` (`gate_parser`, `checked_zig`) instead
  of a copy in every `main()`; exit codes and `--help` output are
  unchanged. The five empty timer callbacks in `src/main_test.zig` now
  share the file's one `noopTimerCb`.

## [0.11.1] - 2026-12-11

### Changed

- README header logos upgraded to crisp SVGs (light/dark pair, plus new
  program icons under `docs/`). No exported behaviour change.
- MIDI beat callbacks skip the beat load when no beat is due; soundbank
  name lookup probes already-lowercase targets without copying.
- Test filter and collection gates refuse anonymous tests.

### Fixed

- The release archive now carries `docs/logo-dark.svg` and
  `docs/logo-light.svg`, which the shipped `README.md` references; it
  previously shipped only `docs/logo.svg`, so both picture sources 404ed
  on unpack. `scripts/check_release_archive.py` now also checks inline
  HTML `src`/`srcset` references, which its Markdown-link check missed.
- Event decoder: a CRLF bank file's inter-step line ending (`;\r\n` after a
  step, `\r\n` before the next type byte) ended the walk, dropping every
  following step. `nextStep` now skips the line ending at the step boundary;
  a CR before `;` inside a numeric field was already trimmed.
- `scripts/check_examples.py` and `scripts/check_header.py`: temp C files are
  written with `newline="\n"`, so text mode does not CRLF them on Windows.
- `-Dsanitize` with a non-Debug `-Doptimize` is now refused (exit 2) instead
  of silently downgrading to Debug with a note, matching invalid
  `-Dmss-version` and `-Dtest-filter` handling.
- The configuration line's stated build default is the applied default
  (Debug mode and the build flag), not the flag alone: a ReleaseFast build
  no longer claims "default on".
- Exporting `OPENMILES_LOG_PATH` alone prints the effective-configuration
  line to stderr once, as exporting `OPENMILES_DEBUG` already did.
- `scripts/check_config_docs.py` also pins the Windows temp-path unit limit
  and the stated `OPENMILES_DEBUG` default.
- CLI exit codes and pipe handling align across gates.
- Persist-name dedup in Miles event banks now uses a hash index instead of a
  linear scan: a crafted bank could force quadratic work up to the
  65536-entry persist cap.
- Whole-file overwrites verify the reopened file's inode against the temp
  file the rename landed, refusing a link swapped in between; the log open
  applies the same inode check to its append target.
- The default target now resolves to the baseline CPU instead of the build
  host's CPU model: a plain native build no longer varies with the compiling
  machine, while an explicit `-Dcpu` still wins. The musl test target keeps
  the resolved CPU model and features, and `mock.asi` now compiles its C
  source with PIC like the shipped library's object.

- Registry walks (`AIL_serve`, sample groups, doppler/rolloff pushes,
  master-volume rescale, limiter enable, bus allocation and lookup, filter
  membership) now run under a per-driver mutex, so a walk on one thread can
  no longer iterate a sample or bus list another thread is reallocating, or
  dereference a handle whose release already freed it. Group walks collect
  matches under the lock and act unlocked, so user callbacks fired by
  start/end never run under it.
- Sequence playback clock, duration and volume are atomic, so
  `AIL_sequence_position` and `AIL_sequence_volume` no longer read torn
  values while the audio thread advances playback.
- Preference writes, the enqueue-event token, and the memory/bank/trace
  callback round-trips are atomic exchanges; concurrent setters no longer
  lose updates or read the same previous value.
- The D3D speaker/receiver configuration setters and the bus effect-slot
  swaps are serialized; a torn receiver count or a double-installed limiter
  node is no longer possible.

## [0.11.0] - 2026-12-09

### Changed

- Docs and code comments condensed repo-wide; no code changed. `AGENTS.md`
  holds the writing rules.

### Dependencies

- ruff 0.17.6, actions/attest-build-provenance 4.2.2,
  softprops/action-gh-release 3.0.5.

### Fixed

- `mss.h`: the `AIL_get_preference` comment named `MSS_*` preference
  constants that do not exist; it now points at the preference slots block.

## [0.10.26] - 2026-12-08

### Breaking

- `-Dmss-version=4` now reproduces the 4.0g export table (213 exports, 0
  missing, 0 extra). It no longer exports the 12 cdecl `RIB_*` functions
  or `AIL_3D_sample_distances@20` / `AIL_set_3D_sample_distances@20`,
  which no 4.0 DLL has (RIB and the 3D sample API arrived in 5.0), and
  `mss.h` no longer declares the five `RIB_*` prototypes it carried at
  v4, so a C caller fails at compile time rather than link time.
  Migration: a caller using them from a v4 build uses `-Dmss-version=5`,
  which still exports and declares them.
- v3 and v4 builds no longer load plugin DLLs (`.asi`, `.m3d`, `.flt`)
  from the working directory at `AIL_startup` or from the redist
  directory: RIB first ships in 5.0, and the 3.6a, 4.0b and 4.0g DLLs
  contain no RIB symbol or plugin-extension string. Migration: a v3 or v4
  deployment that relied on such a plugin builds with `-Dmss-version=5`.

### Changed

- Relicensed from GPL-3.0-only to GPL-2.0-or-later (issue #14), with the
  agreement of every contributor. `LICENSE` is the verbatim GPLv2 text.
  Code from GPLv2-only projects can now be combined with OpenMiles, and a
  recipient may still take it under GPLv3. A vendored header now has to be
  redistributable under GPLv2 as well, so `scripts/gen_sbom.py` no longer
  accepts Apache-2.0.

### Fixed

- The v4 build exports what 4.0 had: 31 `AIL_*` functions previously
  gated to 5.0 (the `AIL_DLS_*` driver calls, `AIL_find_DLS`,
  `AIL_merge_DLS_with_XMI`, `AIL_MIDI_to_XMI`, `AIL_list_MIDI`, the
  `AIL_quick_*` millisecond calls, `AIL_quick_load_mem`, `AIL_quick_type`,
  the sample, stream and sequence `*_ms_position` calls, the ADPCM calls,
  `AIL_set_sample_adpcm_block_size`, `AIL_WAV_info`, `AIL_file_type`,
  `AIL_redbook_open_drive`, `AIL_sample_granularity`,
  `AIL_set_DirectSound_HWND` and `AIL_us_count`),
  the 10 `DLS*` exports, the 4.0 arities of `AIL_compress_DLS@12`,
  `AIL_extract_DLS@24`, `AIL_filter_DLS_with_XMI@20` and
  `AIL_list_DLS@16`, and the undecorated `AIL_startup`, `AIL_shutdown`,
  `AIL_get_preference` and `AIL_set_preference` aliases. `mss.h` declares
  the ones it carries from v4.
- The parity sweep diffs v4 against 4.0g. Its previous v4 reference,
  `4.0h-mss32.dll`, is byte-identical to 5.0h, so v4 was never compared
  with a 4.0 DLL: it failed against that file (135 missing) and was 45
  short of 4.0g.
- The parity sweep builds under `zig-out/parity` instead of `TMPDIR`.
- The release smoke test's stripped-DLL check reads `objdump -h` from a
  here-string: piped into `grep -q` under `pipefail`, an early match
  could SIGPIPE the writer, letting an unstripped DLL pass the debug-section
  test or failing a stripped one on the `.buildid` test.
- The x86_64-windows test build compiles again: `AIL_mem_printf` took its
  variadic arguments through Zig's `std.lang.VaList`, which Zig 0.17.1
  refuses on that target. It is now C in `src/bindings/c_impl.c`, as
  `AIL_sprintf` is, exported by a `/EXPORT:` directive; the v8 and v9
  export tables are unchanged and its behaviour (4096-byte ceiling, 0 for
  a null stream or format, empty or overlong output) is the same.
- The provider-path test no longer expects `/games/miles/filter.m3d` to
  be accepted on Windows, where it is root-relative and the code refuses
  it.
- `mss.h` names the two extra v5 `AIL_set_3D_sample_distances` arguments
  `unknown3` and `unknown4` instead of `cone_inner` and `cone_outer`: no
  SDK documents their meaning and the implementation ignores them.
- Docs date ASI compression to 5.0 and the exported input API to 6.x,
  and `docs/API_STATUS.md` no longer says all 36 `never_export` names are
  absent from every Miles table: 4 are later-5.0 exports.
  `docs/EXPORT_PARITY.md` lists all eight sweep references and marks its
  historical v4 figures as measured against the 5.0h file.

## [0.10.25] - 2026-12-08

### Fixed

- The release smoke test no longer reports a present export as missing:
  it piped the `objdump -p` dump into `grep -q`, which exits on its first
  match, so the writer took SIGPIPE and `pipefail` failed the check.
  v0.10.24 was tagged but its release run failed at that step and
  published nothing; this release carries its fixes and those of v0.10.23.

## [0.10.24] - 2026-12-08

### Fixed

- The CI and release workflows can download shellcheck again: a line
  continuation inside the quoted download URL kept the next line's indent,
  so curl rejected the URL. v0.10.23 was tagged but its release run failed
  at that step and published nothing; this release carries its fixes.

## [0.10.23] - 2026-12-08

### Fixed

- `AIL_controller_value` now reads back the value a controller was set
  with: CC 7 and CC 11 cube-root tsf's stored gain before rescaling (CC 7
  set to 64 read back as 16), and CC 7, 11 and 10 round to nearest instead
  of truncating (centre pan 64 read back as 63).
- `AIL_3D_sample_cone` clamps the reported outer volume to 0..127: an
  out-of-range cone volume (3.0 or -1.0) came back as 381 or -126.

## [0.10.22] - 2026-12-08

### Fixed

- Symlink-redirected writes, plugin loads, and handle streams are now
  refused: a pre-planted symlink at a whole-file write target, at a
  plugin load path, or at a stream handle's name is rejected without
  following it, so the trusted directory stays the boundary the load
  vetted. Also records the dependency-audit SBOM, installer, and cache
  findings fixed alongside (see `SBOM.cdx.json`, `CONTRIBUTING.md`).

## [0.10.21] - 2026-12-08

### Fixed

- Silent seeking, cursor, and read failures are now surfaced instead of
  swallowed: a failed sample seek or cursor query logs the miniaudio
  result and reports position 0 (or keeps the current position) rather
  than returning a stale cursor as if it were current, loop-range and
  master-volume failures log instead of applying silently, a malformed
  event version field is named before the step is refused, and a
  truncated or unreadable file image is refused with the failing read
  named rather than decoded as garbage.
- Lying caller lengths are refused before they are trusted: an MP3 image
  size or a mix destination size past the load bound (`max_file_load_bytes`)
  is rejected up front instead of licensing a read or write toward
  gigabytes past the caller's buffer.
- Shipped-mode skip notes are no longer masked: the release workflow
  states the steps the Windows leg did not run instead of letting a
  green leg read as a full gate run.

### Changed

- The elapsed clock snapshot is a seqlock instead of a mutex, so the
  per-frame `getMsCount`/`getUsCount` polls no longer pay an uncontended
  lock and serialize concurrent pollers; a torn pair is retried rather
  than locked. Concurrent-sound label eviction is a single scan with a
  bounded ring instead of a count-then-gather that tokenized every
  instance's labels twice and allocated on the steady-state path. No
  exported behaviour change.

## [0.10.20] - 2026-12-08

### Fixed

- Clearing stale state on reuse: loading a new file into a MIDI sequence
  now clears the predecessor's user tempo (`AIL_set_sequence_tempo`) and
  its tempo fade, so `recalcTempoRatio` no longer applies the old file's
  ratio and `AIL_sequence_tempo` no longer reports it; a plain sample
  start likewise clears the v9 schedule time, so
  `AIL_sample_schedule_time` no longer reports a start the voice no
  longer waits for after `AIL_schedule_start_sample`.
- Cone angles, reverb, and DLS preferences fail safe on non-finite
  input: a finite but huge cone angle saturates (`coneRadFromDeg` /
  `satConeRad` / `coneDegFromRad`) to a bounded value instead of
  storing ~1e38 degrees; a non-finite cone angle keeps the stored
  cone. A NaN reverb room type builds decay 0 rather than `clamp`'s
  upper bound 0.95 (the longest tail), and NaN wet/dry levels read as
  0/1 instead of full wet/dry; non-finite DLS filter preferences keep
  the current value per axis. Stored values the getters round-trip are
  unchanged where they already were.
- Partial whole-file writes no longer leave a file a later read can
  take for complete: `AIL_file_write` and `AIL_WAV_file_write` remove
  the partial file on a failed or short write (and log byte counts),
  `RIB_load_provider_library` never returns the provider `adoptPlugin`
  freed on its failure paths (a duplicate answers with the live module,
  an untrackable load fails), and the orphan temp-image sweep deletes
  through the opened directory handle instead of re-resolving the path.
- Path gates refuse more spellings whose on-disk target differs from
  the written name: `isSafeWritePath` now refuses UNC spellings
  (`\\server\share\...`, `//server/share/...`), a leading `~`, an NTFS
  named stream (`name:stream`) in any component, and a component
  ending in a dot or space in any component (not only the basename);
  `isSafeProviderLibraryPath` refuses a leading `~`; and the
  forbidden-codepoint check adds U+061C (Arabic letter mark) beside
  the bidi controls. The debug log refuses a pre-planted symlink or
  non-regular file at `OPENMILES_LOG_PATH` (checked without following
  links, and re-checked on the opened handle) and stays console-only
  rather than appending through it.
- Speaker and WAV-format edges: `AIL_sample_speaker_scale_factors`
  writes 0 for an unmapped or invalid speaker slot instead of leaving
  the caller's value untouched, and a sub-byte WAV `bits` field
  (< 8) yields no `bpf` rather than a present 0 stored as a known
  frame size.

### Changed

- Unused-parameter boilerplate in stubs (`_ = param;`) is dropped and
  the test-skip gates share `main_guard` instead of duplicating the
  `BrokenPipeError` handling. No exported behaviour change.

## [0.10.19] - 2026-12-08

### Fixed

- `AIL_mem_printf` formats its variadic arguments instead of writing the
  format string verbatim: the C varargs bridge (`openmiles_vformat_dup`)
  formats into a capped buffer and the formatted bytes are written, so
  `AIL_mem_printf(m, "x=%d", 42)` stores `x=42` and returns its length.
  A null stream or format writes nothing and reports 0, and a formatted
  result past the 4096-byte ceiling reports failure rather than
  truncating mid-conversion. No export-table change; a format with no
  conversion specifiers is written unchanged as before.

### Changed

- Per-frame audio loops hoist invariant conversions out of the hot path
  (the limiter processes both channels per frame iteration, and the
  MIDI sequence converts the chunk length once per chunk), with the
  same samples, order, and values. No exported behaviour change.
- The native install-set gate now surfaces the `zig build` output on
  failure instead of swallowing it, and a stale cache comment in the
  release workflow is corrected. No consumer-facing change.

## [0.10.18] - 2026-12-07

### Fixed

- Displaced soundfonts are never stranded when closing them fails: a bank
  held for a later close is closed outside the soundfont lock instead of
  being left pending with an empty queue, and a failed requeue reserves
  room for every displaced bank before moving any instead of collecting
  failures into a second list that could itself fail.
- The silent bank leak and the masked event/log failures are stopped:
  `AIL_mem_close` and `AIL_mem_write` failures are logged with the byte
  counts instead of reading as an unexplained short write, a non-finite
  or unparsable event float/decimal field refuses the step instead of
  decoding as 0, and a wide-char log conversion failure emits the
  truncated prefix and notes the spill once on stderr.
- The parity sweep report no longer masks a failing `entry_for` return
  and the sweep runs under bash 3.2, the SBOM records its version
  constraints and the toolchain-pins gate covers index transport, and
  the threat-model anchors are re-pointed at the lines the post-0.10.17
  edits moved them to.
- CI/CD wiring: `make setup-tools` now verifies
  `scripts/requirements-tools.txt` against `TOOLS_REQUIREMENTS_SHA256`
  before installing, matching CI, and `make check-install-set` runs in
  `make check` and on the Ubuntu CI leg instead of only by hand.

### Changed

- Enumerating sound instances and looking one up by id resume by binary
  search over the id-ordered instance list instead of rescanning and
  glob-matching every earlier entry per call, and the RIB entry-type
  and Miles status-filter conversions are shared instead of duplicated.
  No exported behaviour change.
- Plugin scratch directories in tests are per-test temporary directories
  instead of fixed working-directory names, so a leftover from a killed
  run cannot be silently reused, and the short-write pin for `writeAll`
  is registered before the asserts that follow it.
- Building with a fast-only test filter outside the shipped mode is
  refused in `build.zig` with the shipped route named, instead of passing
  with nothing run.

## [0.10.17] - 2026-12-07

### Fixed

- XMIDI conversion past a capped VLQ: continuation bytes past the fourth
  are consumed without shifting them in, so the cursor stays aligned and
  events after an overlong VLQ are no longer dropped when the fifth byte
  decoded as a status byte.
- Threat model re-anchored to shifted code; VLQ, `AIL_list_MIDI`,
  decoder length-hint, and Miles event-variable mitigations corrected
  against current code.
- The wall-clock soundbank-swap test asserts its bound only in the shipped
  ReleaseFast mode and skips elsewhere, with the Debug and sanitizer
  single-test routes naming the shipped one instead of passing with
  nothing run.
- The debug log's configuration-line omission is reported on stderr once
  per load instead of per render, so a run that renders per record (and
  the test that walks every accepted log-path length) no longer floods
  stderr with a few hundred identical lines.

### Changed

- The Miles sound-instance expire-and-reap sweep is deduped into the
  engine (`expireAndReapInstances`); the API layer calls it and the
  exported behaviour is unchanged.
- Analyzer strictness tightened and suppressions scoped; wall-clock
  swap test gated to shipped mode. No exported behaviour change.
- Per-frame invariant checks hoisted out of the hot loops: IMA encoding
  relies on the `0..88` step-index invariant its foot clamp maintains
  instead of clamping per sample, and the 3D auto-tick takes a
  frame-finite-checked path that skips the per-sample finite guard the
  public update keeps. No valid stream changes.

## [0.10.16] - 2026-12-07

### Breaking

- Zig API (source consumers only; the C ABI export tables are unchanged):
  `src/engine/speaker.zig` moved to `src/utils/speaker.zig`. A caller that
  imported the engine path by file path must import
  `openmiles.speaker` (the name is kept) or the new path; the
  `openmiles.speaker` surface and values are unchanged. `root.max_file_load_bytes`
  likewise now re-exports `utils/limits.zig`; the value (256 MiB) and name are
  unchanged.

### Fixed

- `Sequence.loadMidi` resets the reused handle's position state (loops
  remaining reseeded from `loop_count`, beat clock resynced to zero, XMIDI
  loop depth and tempo fade cleared), so a handle reloaded with a new file
  no longer reports the predecessor's beat/measure or remaining loops
  until started again.
- Decoder length hints in `AIL_decompress_ASI` and the WAV-to-PCM decode
  are capped at the decoded-output bound, so a crafted header claiming
  hours of audio in a small image no longer commits that extent up front
  via `ensureTotalCapacity`. Output beyond the bound is still refused by
  the existing decode caps; no valid stream changes.
- Reproducible-build hardening: `SOURCE_DATE_EPOCH` is pinned to the HEAD
  commit time by the Makefile and by CI (previously only the release
  workflow pinned it, so local and CI builds of one commit could stamp
  archive entries and date macros differently); the gate compilers in
  `scripts/check_header.py` / `scripts/check_examples.py` now run under a
  pinned environment (`LC_ALL=C`, `TZ=UTC`, compiler-steering variables
  dropped) instead of inheriting the host's; the Windows CI leg asserts
  the pinned Python minor before using it to extract Zig; and CI verifies
  each expected artifact file exists before upload instead of passing on
  any single matched glob.
- Post-cut refactors and CI cache isolation since 0.10.15 carry no
  exported behaviour change beyond the above: leaf limits and speaker
  tables moved to `utils/`, the Zig unescape helper deduped into
  `scripts/gate_common.py`, vacuous channel/redbook test asserts
  tightened, threat-model file:line anchors re-pointed at the shifted
  code (including `max_file_load_bytes` in `src/utils/limits.zig`), and
  the release workflow's caches isolated from CI cache entries.

## [0.10.15] - 2026-12-07

### Fixed

- Three stale threat-model anchors (`deleteFile`, `publishImage`,
  `maybeResolveCaseInsensitivePath`) that made `make lint` fail on a clean
  tree, re-anchored to the lines the code now sits on.
- Dependency audit fixes. Vendored-header provenance now binds the
  repository, not only the host: `scripts/check_vendored.py` approves
  `mackron/miniaudio` and `schellingb/TinySoundFont` specifically, so a
  `Source:` line on the approved host naming an unrelated repo fails too.
  Every prescribed `uv pip install`/`uv venv` now carries `--no-config`,
  and `scripts/check_toolchain_pins.py` refuses any `UV_INDEX` /
  `UV_EXTRA_INDEX_URL` / `UV_FIND_LINKS` / `UV_INDEX_URL` assignment, so
  resolution cannot silently fall through past the named PyPI index via the
  environment or a stray `uv.toml`/`pyproject.toml` beside
  `--require-hashes`. Git, previously unpinned and absent from
  `SBOM.cdx.json`, is now floored at `GIT_MIN_VERSION` 2.43.0 in the
  `Makefile` (refused below it by `check-setup`/`check-host-tools`, named
  in `CONTRIBUTING.md`, held to the pin by `check-pins`) and inventoried
  in the SBOM as a system tool.

## [0.10.14] - 2026-12-07

### Fixed

- Post-cut performance work since 0.10.13: the quadratic
  sound-instance reap on event creation and the per-load soundfont
  image rehash are removed (one-pass excess eviction in
  `src/engine/miles_events.zig`; pointer+length soundfont identity
  with `forgetSoundfontImage` covering the freed-buffer alias in
  `src/engine/midi.zig`). The gate main-guard dedupe
  (`scripts/gate_common.py`) and the threat-model re-anchor that
  follow it carry no exported behaviour change.
- The CycloneDX inventory now marks the vendored headers `required` and
  shipped-in-release, and every build/test tool `excluded`, so a scanner
  no longer reads a lint tool as a runtime dependency of the DLL; the
  root component depends on the vendored headers alone.
- The Windows Zig install extracts the hash-verified archive with the
  pinned Python's stdlib `zipfile` instead of the runner image's
  unpinned `unzip`.
- Oversized caller lengths are refused at the remaining load-bound gaps,
  unread git history fails the release gate closed, the formatting gate
  is green again, and the threat-model anchors for `src/engine/midi.zig`
  are re-anchored after the fmt fix.

## [0.10.13] - 2026-12-07

### Fixed

- The threat model is re-anchored to the code it describes: file:line
  references that drifted with intervening refactors resolve again, and
  the mitigations that landed after the 0.10.12 cut are recorded —
  wrong-class/wrong-endian ELF plugin refusal, whole-path codepoint,
  colon, UNC and component checks in the provider-load gate,
  `isSafeWritePath` write-export refusals, the `Sequence.load` length
  bound, and the MAX_PATH redist-directory refusal. `SECURITY.md`
  gate descriptions are corrected to match. No source behaviour
  changes.
- Uncapped caller lengths are refused at the remaining sample, file and
  RIB paths (`src/api/file.zig`, `src/api/rib.zig`, `src/api/v8.zig`,
  `src/api/v9.zig`), and a zero-size allocation no longer aliases a
  usable pointer (`src/api/memory.zig`).
- Post-cut refactoring and performance work since 0.10.12 is recorded
  here so the release-version gate no longer reports the section
  stale: direct engine imports for detect, encoding and XMIDI,
  prefix-map/RELRO pinning, one-pass stopped-instance compaction,
  fused per-frame sample counts with a cached engine format, a
  shared C-implementation object, pinned-tool shadowing fixes, a
  derived speaker inverse in place of hand-rolled readers, and
  corrected redist-limit/test-count documentation. No exported
  behaviour changes beyond the length caps above.
- The release-version gate fails closed on unread git history in every
  check it runs: the tagged-version probe now distinguishes "history read,
  no tag" from "history unread" (no git, a failed or timed-out call), so a
  stale `.version` cannot pass on a shallow or broken checkout. The gate,
  the Windows CI leg, and the release workflow also state in their logs
  which steps and caches each leg skipped or missed, and `make check`
  prints each step's elapsed seconds, so a green run names its gaps and
  its costs instead of leaving them to the summary counts.

## [0.10.12] - 2026-12-07

### Fixed

- The lint gate is green again: a `scripts/check_release_version.py` line
  the formatter splits now passes `ruff check` and `ruff format --check`,
  and the post-cut commits carry an entry here instead of sitting under
  the cut `[0.10.11]` section, so the release-version gate no longer
  reports the section stale.
- Plugin loading refuses an ELF image of the wrong class or byte order
  before any program-header walk, so a plugin for another machine fails
  the load instead of being read through this host's header layout.
- Error paths surface the swallowed cause instead of returning a generic
  failure (`src/root.zig`, `src/engine/digital.zig`, `src/api/miles.zig`,
  `src/api/rib.zig`; the build script's test-filter scan and the gate
  scripts' subprocess handling).
- Path-gate bypasses are closed and MIDI loading is bounded
  (`src/root.zig`, `src/api/file.zig`, `src/api/digital.zig`,
  `src/engine/midi.zig`); capped writes are tightened, so malformed
  file-type counts cannot mis-size a decode.
- ADPCM and PCM file-type counts are guarded by bit width
  (`src/api/digital.zig`, `src/engine/audio_detect.zig`).
- The release-version gate now reports an unreadable git history instead
  of passing on it, and the threat model anchors and capped-write claims
  are re-anchored to the code they describe.

### Changed

- Static analysis is stricter where the tree already passed: C compiles
  carry `-Wnonnull` and `-Wstack-protector` (in `build.zig` and the
  `scripts/check_header.py` / `scripts/check_examples.py` copies the pin
  gate holds to it), and `ruff.toml` selects the remaining stable
  docstring rules (`D100`–`D107`, `D200`–`D215` subset, `D300`, `D407`,
  `D417`). No source behaviour changes.

## [0.10.11] - 2026-12-07

### Fixed

- The ASI provider temp-image fallback now rebuilds the process-relative
  path before creating the image in the current directory, so an exhausted
  temp directory is not reused by mistake; WAV cue-marker chunk walks stop
  at a chunk claiming past the image instead of stepping into its payload.

## [0.10.10] - 2026-12-07

### Fixed

- The release-version gate (`scripts/check_release_version.py`) fails when
  git history cannot be read (no git, a failed or timed-out call) instead
  of reporting agreement on unread history, so a shallow or broken
  checkout cannot pass a stale changelog.
- Reproducibility comments in `build.zig` now scope the byte-identical
  claim to the stripped release modes; a Debug image is not
  byte-reproducible under zig 0.17.1. Threat-model `file:line` anchors
  re-anchored, and the bash harnesses (`scripts/check_all_versions.sh`,
  `scripts/package_release.sh`) refuse a non-bash shell by name. No
  runtime behaviour change.

## [0.10.9] - 2026-12-07

### Fixed

- 32-bit builds compile and plugin loading works on them (`src/utils/dynlib.zig`,
  `src/engine/midi.zig`), where plugin enumeration previously failed.
- Malformed SMF/WAV chunks no longer misalign chunk walks; SF2 sample
  extents are bounded before tsf renders them, so a truncated or hostile
  `.sf2` fails cleanly instead of reading past the sample data.
- Plugin names carrying bidi control characters are rejected, the ADPCM
  mix is bounded, and non-finite 3D doppler/rolloff factors are rejected
  at the API boundary instead of propagating NaN/Inf into the mixer.
- Tracked Miles sound instances are bounded (4096): at the cap the oldest
  tracked instance is evicted to make room, and a poll through
  `MilesGetEventSystemState` now reaps instances it expires to COMPLETE
  in the same pass instead of holding them until the next creation.
- `make test`, `make test-shipped`, and `make sanitize` fail the run when
  the conditional-skip notes cannot be printed, rather than reporting a
  pass whose skips were never named.
- Unsupported test architectures (aarch64, riscv64, 32-bit ARM) fail with
  a named preflight error in `build.zig` instead of dozens of
  `callconv(.winapi)` compile errors; library builds there are unaffected.
- The test-skip probe names the 32-bit architectures (`riscv32`, `x86`,
  `arm`, `powerpc`, `sparc`) that `relative_reloc_type` names, so it no
  longer claims their relocation tests are skipped.
- Threat-model `file:line` anchors re-anchored to current lines.

### Changed

- Single-use wrappers inlined and the filesystem retry deduplicated
  (`src/root.zig`, `src/utils/fs_compat.zig`, `src/engine/event.zig`,
  `src/engine/miles_events.zig`, `src/engine/digital.zig`). No behaviour
  change intended.
- Test assertions tightened and fixtures isolated so a test's result no
  longer depends on state a sibling test left behind.

## [0.10.8] - 2026-12-07

### Fixed

- Closed-pipe exits report 141 instead of the previous 120/false-success,
  so a truncated pipe cannot read as success.
- Test and harness executables link as position-independent executables
  on ELF (`Compile.pie`), not fixed-address `EXEC`: `Module.pic` alone
  left them non-PIE. The shipped DLL is unchanged (PE hardening was
  already asserted in `release.yml`).

### Changed

- Loop regexes hoisted and the 3D auto-tick serve predicate factored
  into a free function on primitive args, so `serve()` no longer needs
  the compiler to prove sample field stability mid-loop. No behaviour
  change.
- Dependency audit: every workflow tarball fetch now refuses non-HTTPS
  redirects, the CycloneDX inventory records the dependency graph, and
  the pip installs name PyPI explicitly instead of inheriting whatever
  index the host configures.
- Raw `zig build` pins `LC_ALL=C`, `TZ=UTC` and `PYTHONHASHSEED=0` in
  the build graph's environment, matching the Makefile and CI exports,
  so a direct invocation cannot take its locale from the host.
- `scripts/print_test_skips.sh` documents why it stays `set -eu`
  without `pipefail` (dash on POSIX `sh` hosts rejects it).

## [0.10.7] - 2026-12-07

### Fixed

- Mixer bus allocation is bounded per driver (64 buses), so an
  `AIL_allocate_bus` loop cannot grow the node graph without bound;
  freeing all buses reopens the slots.

### Changed

- Shared size and channel bounds are single-sourced from
  `max_file_load_bytes` and miniaudio's own constants, so the caps
  cannot drift apart as independent literals.
- Miles instance scans walk instances in id order instead of a
  per-call minimum search.
- ELF executables (test binaries, C harnesses, and `native_rib_test`)
  now link as PIE with full RELRO instead of fixed-address EXEC images
  with a writable GOT.
- CLI `--` separator honored and error exits cleaned up across the
  gate scripts and harnesses; aarch64 test block named, Python
  pinned in `.python-version`, and `make check-setup` added.
- Threat model re-anchored to current line numbers and updated for
  the bounded mixer-bus allocation and the single-sourced bounds.

## [0.10.6] - 2026-12-07

### Fixed

- RIB property queries on an unopened provider report not-found instead
  of a silent success.
- Miles and filter paths surface silent failure fallbacks instead of
  reporting success for a call that did nothing.

### Changed

- Threat model re-anchored to current line numbers and updated for the
  static provider loader, ADPCM/ASI codecs, Redbook emulation, processor
  callbacks, and the capped in-memory stream growth; SECURITY.md scope
  list now names every never-invoked callback.

## [0.10.5] - 2026-12-07

### Fixed

- Write and ASI image lengths are bounded before they size a write or an
  allocation, and freed providers are unlinked on every path that frees
  one, so a crafted length or a freed provider cannot drive an
  out-of-bounds write or a dangling enumeration.
- Pending soundfonts are closed and failed sample loads free their
  decoder, so a refused bank or a failed load leaves no open handle or
  allocation behind it.
- Every 3D provider attribute is enumerated, the shared saturate/IMA
  helpers are the single implementation their call sites use, and a
  velocity magnitude is taken the same way at every site.
- The parity sweep refuses a pefile release other than the one
  `scripts/requirements.txt` pins: importability alone let a stale or
  hand-installed pefile parse the reference DLLs with a parser no pin
  named, and the verdict now names the pinned version it requires.

### Changed

- Per-sample and per-event invariant work is hoisted out of the audio
  loops, and test collection is read from the built test binaries
  instead of re-running the suite, with no behaviour change.
- The CI shell is pinned on the Windows leg with no bash heredstrings
  in the workflow scripts, and the Zig pins are deduplicated with the
  SBOM inventory completed. No runtime behaviour change.

## [0.10.4] - 2026-12-07

### Fixed

- SF2 hydra indices are bounded before TinySoundFont loads a soundfont:
  `validateSf2Hydra` requires every preset, bag, generator, instrument
  and sample index tsf dereferences to name a record inside its table in
  ascending order (including the GenSampleID sample index tsf itself
  does not bound-check), and a bank whose indices name records past
  their tables is refused with the previous bank in place instead of
  reading fabricated records out of adjacent heap into synthesized audio.

## [0.10.3] - 2026-12-07

### Fixed

- Failed starts and VFS rewinds are no longer reported as success: a
  sample, 3D sample, or sequence whose `ma_sound_start` fails stays
  silent and reports done/stopped instead of playing, `Sample.start` logs
  a failed seek back to frame 0, `Filter.detachSample` keeps its
  back-reference on a failed reattach to the endpoint instead of dropping
  a still-attached sample, and `AIL_file_size` refuses (returns 0, closes
  the handle, sets the file error) when rewinding a zero-length-reporting
  VFS file to its start reports failure, instead of returning a length
  whose read would start at end-of-file.

## [0.10.2] - 2026-12-07

### Fixed

- Caller- and header-declared image sizes are bounded at the shared
  file-load cap before they slice or allocate: `AIL_compress_ADPCM`,
  `AIL_decompress_ADPCM`, `AIL_MIDI_to_XMI`, `AIL_quick_load_mem`,
  `AIL_compress_ASI`, and the sample load/address paths refuse a length
  past that cap instead of reading or copying up to 4 GiB from a pointer
  of unknown extent (or sizing a header-derived output allocation from a
  lying count), so a crafted size cannot drive an out-of-bounds read.
- A stale reverb delay is cleared on sample re-init.

### Changed

- The Zig toolchain download is hash-pinned like uv and shellcheck:
  both workflows fetch the release archive from ziglang.org and check it
  against `ZIG_LINUX_SHA256`/`ZIG_WINDOWS_SHA256` in the `Makefile`
  (`sha256sum -c`) before unpacking, replacing the unverified
  `setup-zig` fetch, and the Zig digests are inventoried in
  `SBOM.cdx.json`. No runtime behaviour change.
- Release publisher attestation now covers every release asset (the
  archive and both checksum files), not only the zip.
- The `harnesses` build step no longer installs the mock plugin it only
  compiles, and the test-collection gate classifies cached test binaries
  by embedded marker instead of re-running every superseded build.
- The pefile digest probe is portable (`sha256sum` or `shasum`) and ELF
  RELATIVE relocation coverage gains loongarch64 and sparc64.

## [0.10.1] - 2026-12-07

### Fixed

- Bare-pointer DLS and ASI loads are bounded again: `AIL_DLS_load_memory`
  refuses a streaming-format header (whose sentinel is a bound, not a
  length) instead of handing it to TinySoundFont as a 16 MiB image size
  past a shorter caller's buffer, bare-pointer DLS/SF2 image lengths are
  bounded before the soundfont loader reads them, and WAV/ASI/PCM decode
  expansion is capped at the shared file-load bound instead of growing
  owned memory without limit from a small compressed image, so a crafted
  size header cannot drive an out-of-bounds read.
- The MP3 frame inspector latches `protection_bit` with the other
  continuity fields, so a frame that flips the CRC-word presence is
  skipped as discontinuous instead of mis-sizing the next frame.
- The aarch64 support claim is corrected: a plain `zig build` of the
  library succeeds on aarch64 hosts (no stdcall export is emitted off
  x86-Windows); only `zig build test` is blocked there. The parity sweep
  and test-skip printer / version-sweep scripts are corrected for hosts
  without a `sh` on PATH and no longer interpolate `$TMPDIR` into
  `mktemp` templates, so a Windows-style `TMPDIR` cannot break them.
- Stale reaping, test-count, and export-parity claims in the docs are
  corrected to name the paths that actually free completed Miles
  instances (`MilesClearEventQueue`, `MilesStopSoundInstances`, the
  shutdown walk, per-label cap eviction) and the current counts, and
  threat-model anchors are re-pointed at the lines their symbols moved
  to (`make lint` passes again).

### Changed

- The pefile requirements file is digest-pinned (`REQUIREMENTS_SHA256` in
  the `Makefile`, checked before import by `make check-parity-tools`) and
  the Zig toolchain is inventoried in `SBOM.cdx.json` as an unshipped
  component. No runtime behaviour change.

## [0.10.0] - 2026-12-07

### Fixed

- The float and 0..127 views of a sample's volume/pan now agree after
  `AIL_set_sample_volume_levels`: a finite level pair moves both
  `AIL_sample_volume_pan` and `AIL_sample_volume`/`AIL_sample_pan`, where
  before only the float view moved. `AIL_sequence_loop_count` likewise
  reports the remaining plays, as the sample, stream, and 3D getters
  already did, instead of the count first set.
- A failed reverb-node rebuild no longer orphans the surviving delay node:
  when removing the old node failed to reattach to the endpoint, the new
  wet/dry/decay levels are applied to the surviving node in place instead
  of installing a second one over its slot.
- `make lint` and the clean-clone parity check are restored: the
  threat-model anchors again name the lines their symbols are on, the
  harness compile step in `make check` has a CI equivalent, and the
  version-aware test skips are named in filtered runs.

### Changed

- Performance only, no behaviour change: `AIL_serve` serves the sole
  digital driver unlocked, the invariant engine sample rate and WAV cue
  walks are hoisted out of per-call/per-marker scans, and repeated
  soundfont loads compare paths on the stack instead of copying the
  resolved name on the heap. Toolchain and packaging pins (uv, locale,
  `ZIPOPT`, release epoch, fortify-required header gates) are unchanged
  in effect.

## [0.9.2] - 2026-12-07

### Fixed

- Completed Miles sound instances are reaped at creation
  (`MilesStartSoundInstance` path), so a game that starts sounds without
  completing an event queue per frame no longer accumulates completed
  instances — and their name/label copies — without bound.

## [0.9.1] - 2026-12-07

### Breaking

- Zig API (`src/api/`): `max_3d_samples` (`src/api/3d.zig`),
  `max_mix_operations` (`src/api/digital.zig`), `output_speaker_order`
  (`src/api/v7.zig`), `SPK_MAX_INDEX`/`SPK_X`/`output_speaker_index`
  (`src/api/v8.zig`), and `MSSGraphPoint` (`src/api/v9.zig`) are no longer
  exported from their C-ABI modules. The speaker tables now live in
  `openmiles.speaker` (`src/engine/speaker.zig`, beside the forward map
  they invert); use `openmiles.speaker.output_speaker_order` /
  `output_speaker_index` and `openmiles.FalloffGraphPoint` for the graph
  point type. The remaining constants are internal caps (64, 256) with no
  replacement. The C ABI export tables are unchanged.

### Fixed

- Volume views and sequence loop count synced between the API and engine
  views, so setters and getters no longer disagree. Invariant engine rate
  and WAV cue walks hoisted out of hot loops (performance, no behaviour
  change intended).
- Threat model anchors re-verified against current code; model now covers
  the capture device, `AIL_sprintf` ceiling, handle-named streams,
  `AIL_decompress_ASI`, vendored-header provenance, and corrects the
  reachability of `AIL_open_ASI_provider` (internal only, `never_export`).
  `SECURITY.md` scope corrected to match (microphone capture is in-surface).

## [0.9.0] - 2026-12-07

### Added

- v7 filter properties (`-Dmss-version` 7/8/9 builds): `AIL_filter_property`
  and `AIL_sample_stage_property` (plus its v7 6-argument form) now answer
  over the sample's attached filter instead of returning failure for every
  call, and `AIL_enumerate_filter_properties`,
  `AIL_enumerate_filter_sample_properties`, and
  `AIL_enumerate_sample_stage_properties` now fill `RIB_INTERFACE_ENTRY`
  records (Cutoff/Order, `RIB_FLOAT` subtype) instead of name pointers.
  `RIB_load_static_provider_library` now loads a statically linked provider
  (`RIB_Main` called under the loading-provider context, the provider adopted
  into the application registry) instead of always returning null.
  Migration: callers compiled against the previous stub behaviour need no
  change; a caller that passed a name pointer to the property enumerators
  must now pass a `RIB_INTERFACE_ENTRY` as `mss.h` declares.

### Fixed

- Non-finite inputs no longer poison stored state: 3D position/cone angles,
  playback-rate factor, master volume, listener/sample positions, vector
  normalization, and 5.1/volume-pan stores keep the previous value (or the
  clamped fallback) per axis instead of storing NaN/Inf that every later
  getter handed back. Finite values are unchanged.
- Stream-buffer, soundfont, sample-load, and effect lifecycle: a rejected
  repeat stream-buffer submission no longer tears down the live stream;
  displaced soundfonts are queued instead of dropped; 3D state set before a
  sample load is re-applied to the new voice; tempo (BPM) rounding, cone
  Inf guards, and f64 position math replace truncated f32 position math;
  voice start/stop and effect reattach failures are logged with the sample
  state left unchanged instead of reporting a started/paused voice that
  never moved; memory writes are capped at the shared image cap and plugin
  image identity is SHA-256 (a crafted non-cryptographic hash collision could
  previously hand back the wrong module); `AIL_sprintf` tolerates a null
  buffer/format; millisecond positions round to nearest instead of
  truncating; `bytesPerFrame` never reports zero before a load.
- `AIL_file_callbacks` (v9) and `MilesSetSoundStartOffset` now install/apply
  instead of discarding their arguments, and `AIL_background_CPU_percent`
  reports the primary digital driver's load instead of always 0.
- Harness and gate scripts answer `--version` (naming the project version
  from `build.zig.zon`) and exit 141 rather than printing a traceback when
  their stdout pipe closes early.

## [0.8.0] - 2026-12-07

### Changed

- Lint gate: shellcheck now enables `add-default-case`,
  `check-set-e-suppressed`, and `check-extra-masked-returns` on
  `scripts/*.sh` (the first two also on workflow `run:` blocks), and ruff
  enables `T203`. `package_release.sh` captures each PE-header read before
  stripping it and restores errexit around its PE check, so a failed read
  fails the packaging step instead of reading as a wrong value.

## [0.7.0] - 2026-12-07

### Breaking

- Zig API (`src/root.zig`): `default_allocator` and `nextEntry` are removed.
  Use `global_allocator` for the default allocator; directory reads are inlined
  in `sortedPluginNames`, which logs a failed entry read and ends the scan.
- Zig API (`src/engine/soundbank.zig`): `containerFindEvent` is removed. Use
  `containerFindEventOwned`, which returns a `FoundEvent`; drop the reference
  with `found.bank.deinit()` when the walk is done.
- `RIB_load_provider_library` now refuses a path that is not an anchored
  `.asi`/`.m3d`/`.flt` path (a bare name, a `..` segment, or an NTFS stream
  suffix): the OS loader would otherwise resolve it through its search order
  rather than the directory named. Pass an anchored path. A repeat load of a
  module this process already holds now returns that provider instead of
  loading a second copy, and `RIB_free_provider_library` unpublishes it first.

### Added

- Zig API (`src/root.zig`, `src/engine/digital.zig`): `DigFormat`,
  `dig_f_16bits_mask`, `dig_f_stereo_mask`, `dig_f_using_asi_mask`,
  `dig_f_multichannel_mask`, `QuickStatus`, `isSafeProviderLibraryPath`, and
  `findLoadedProviderByPath`.
- `src/mss.h`: `DIG_F_16BITS_MASK`, `DIG_F_STEREO_MASK`,
  `DIG_F_USING_ASI` (pre-8.0) / `DIG_F_MULTICHANNEL_MASK` (8.0+),
  `QSTAT_DONE` / `QSTAT_LOADED` / `QSTAT_PLAYING` (the codes
  `AIL_quick_status` reports, correcting its previous SMP_* description),
  and `SMP_PLAYINGBUTRELEASED` / `SEQ_PLAYINGBUTRELEASED`.

### Changed

- `Sample.setType` derives the PCM layout from the `DIG_F_*` mask bits, so a
  format word carrying flag bits (for example bit 16) now classifies by those
  bits instead of by exact equality with 0..3.
- Errors that were swallowed now log and set `AIL_last_error` with context:
  quick-sample loads, ADPCM wrapping and WAV decoding, `AIL_WAV_file_write`,
  and MilesEvents name/instance storage failures.
- Release verification: the shellcheck tarball digest is checked before
  unpack, `objdump` is pinned, and the shipped DLL is asserted stripped
  before packaging.
- A plain `zig build` no longer installs the C test harnesses, the mock ASI
  plugin, or `test_media/`; it installs the library and `mss.h` only. Compile
  the harnesses with `zig build harnesses`, and install the one `make
  harnesses` runs with `zig build install-harness`.
- `scripts/check_release_version.py` (in `make lint`): this tree's `.version`,
  the `## [<version>]` changelog section and its footer compare links, and
  `SBOM.cdx.json` must agree, and `.version` must advance past the last `v*`
  tag once `## [Unreleased]` carries entries. A tree that forgets the bump
  fails here instead of tagging notes that still sit under Unreleased.

### Fixed

- `AIL_sample_processor` / `AIL_digital_driver_processor` now return the
  callback stored by the matching `AIL_set_*_processor` setter instead of
  always returning null, and `AIL_find_environment_preset` /
  `AIL_find_sound_preset` now resolve a bank asset by name instead of always
  returning null.
- `AIL_WAV_file_write` reports a short write as failure (return 0) instead of
  returning success for a truncated file.
- Log records: an LF inside a filename or name is now neutralized like CR, so
  it cannot forge a log line; only the record's own terminating LF survives.
  This hardens log parsing against game-supplied names. The same scrub now
  covers stderr diagnostics, not only the log file.
- XMIDI beat counts floor toward negative infinity instead of truncating
  toward zero, so a negative beat count saturates the same way in both
  directions; in-range non-negative counts are unchanged.
- Diagnostics that were swallowed on the load paths (soundbank registration
  and name-index reservation, ASI decompression reserve) now log with
  context instead of failing or continuing silently.

## [0.6.0] - 2026-12-07

### Changed

- Updated toolchain and codebase to Zig 0.17.1 (`build.zig.zon`, `build.zig`, `Makefile`, `README.md`, `CONTRIBUTING.md`, `docs/THREAT_MODEL.md`, and Zig sources/tests).

## [0.5.0] - 2026-12-07

Miles 6 compatibility fixes for LithTech games (NOLF, Aliens versus Predator 2, Primal Hunt): sample user-data retention, pre-6.5 volume/pan curves, Win32 handle streaming, resampler low-pass filtering, IMA ADPCM loop block offsets, native-rate ASI decoding, mixer full-scale clipping, and 3D provider attribute queries.

### Fixed

- `AIL_init_sample` keeps a reused handle's user data, as Miles 6.0i does,
  instead of zeroing it. A game that stores its own record in a slot when it
  allocates the handle and reads it back when a sound ends lost that record
  after one sound: NOLF's engine lost a voice with every sound, and its sound
  stopped once all were spent.
- Builds for Miles before 6.5 (`-Dmss-version` 3 to 6.1) work the sample
  volume, master volume and pan as Miles 6.0i does, measured from its
  `mss32.dll`: integer volumes over 128 (`v * 128 / 127`, rounded down),
  linear in amplitude, a sample's level `(sample * master) >> 7`, and a pan
  whose far side is its distance from that edge over 64.5. They used the
  `v^(10/6)` curve of 6.5 and later, so a quiet sample came out up to 20 dB
  too quiet (volume 32: -20 dB for -12), and NOLF's distant speakers were
  buried under its music. The two now agree within 0.1 dB at every volume,
  pan and master volume tried. `AIL_digital_master_volume` reads back the
  value set.
- `AIL_open_stream` on Windows takes Miles' `"\\<handle>"` names, an
  already-open Win32 file handle in decimal, and streams the RIFF file at the
  handle's current position, as many bytes as its header says, leaving the
  handle open and past the sound. It looked for a file called `\\<n>` on
  disk and failed: NOLF's engine streams its long sounds out of its `.rez`
  archives this way, so they never played (its opening-credits song among
  them).
- Each sound's resampler low-passes. miniaudio's engine leaves its pitch and
  Doppler resampler's filter off, so a sound at a lower rate than the mix was
  upsampled by bare linear interpolation: a 22050 Hz sound mixed at 44100 Hz
  carried its mirror image at 11-22 kHz, 17-45 dB down. The driver now opens
  the engine with the filter at miniaudio's highest order; the image is 58-86
  dB down, nothing below 9 kHz changes, and a playback rate changed every 5 ms
  leaves the output as steady as before.
- An IMA ADPCM sample's loop block is in bytes of its compressed blocks, as
  Miles counts it, looping at the start of the block each offset falls in;
  `AIL_sample_loop_block` reports it in the same bytes. The offsets were
  divided by the decoded frame size, which for 4-bit ADPCM put the loop at
  about an eighth of where it belongs: NOLF's crane, which loops bytes
  3709..9535 of 512-byte blocks, played its first 108 ms and then repeated a
  66 ms stretch of it, a loud rattle; it now loops frames 7119..18306, as
  Miles 6.0i does.
- `AIL_decompress_ASI` and the built-in ASI stream provider decode at the
  source's own channel count and rate, as Miles' MP3 decoder does, and the
  WAV header (or the `OUTPUT CHANNELS` / `OUTPUT RATE` attributes) says so.
  Both asked miniaudio for 16-bit stereo at 44100 Hz: a mono MP3 -- nearly
  every one NOLF and AvP2 ship, their dialogue and many effects -- came back
  upmixed to stereo, twice its size, and a 22050 Hz one (NOLF has 38, AvP2
  two in stereo) resampled too, four times its size, so a caller that reads
  the image's format got a different sound from the one it loaded.
- The mix is clipped to full scale before it leaves the mixer, a hard clip,
  as Miles 6 saturates its 32-bit mix into the output (`packssdw`, or
  compares against 0x7FFF / -0x8000, in its `mss32.dll`). The f32 mix went
  to the device as it was: AvP2's first Marine mission peaked at 1.21, past full
  scale on a float device; a NaN now mixes as silence.
- `AIL_open_stream` on Windows also accepts four-backslash `"\\\\<handle>"`
  names (used by AvP2 and Primal Hunt's LithTech engines alongside the
  two-backslash form). Three backslashes, or no digits after them, are still
  rejected.
- `AIL_3D_provider_attribute` now answers `"Maximum supported samples"` (64)
  and `"EAX environment selection"` (-1, no EAX) instead of leaving the caller's
  output buffer untouched.

## [0.4.0] - 2026-09-29

BUILDINFO release metadata, Windows test harness command-line contract, error recovery on audio and plugin paths, RISC-V and PPC64 plugin relocations, and comprehensive verification gates.

### Added

- The release archive carries a generated `BUILDINFO.txt` recording the Zig
  version, target and optimize mode the shipped DLL was built with, read from
  `build.zig.zon`. `deps/SHA256SUMS` and `SBOM.cdx.json` already said which
  third-party code the DLL carries and what the vendored headers hash to, but
  nothing in the archive said what compiled it, so a rebuild had no toolchain to
  reach for. Every field comes from the tree or from `SOURCE_DATE_EPOCH`, never
  from the packaging host, so the archive stays byte-identical across hosts.

### Changed

- The Quick API's three entry points that allocate a sample share one
  `newQuickSample` helper, and `AIL_quick_load`'s VFS-or-disk read is now
  `loadQuickSample`. Same handles, same last-error text, same log lines.
- The four Windows harnesses in `tests/` now answer their command line the same
  way: `-h` and `--help` print a usage on stdout and exit 0, a mistyped flag or
  a surplus positional print it on stderr and exit 2, and a missing required
  argument names itself on stderr. `rib_test` took no arguments and ignored
  any it was given, and `full_suite` accepted a fourth silently.
- A diagnostic that stops a harness run now goes to stderr rather than stdout.
  The checks themselves still report on stdout, so a piped run reads as a
  report with no failure text mixed into it.

### Fixed

- A loop restart that miniaudio refuses no longer reports success. The
  end-of-sound bridge dropped the result of `ma_sound_seek_to_pcm_frame` and
  `ma_sound_start` and returned "loop again", so a sample whose loop start lies
  past the end of the decoded image (a block `setLoopBlock` accepts, since it
  only checks that the block spans a frame) stayed `SMP_PLAYING` forever, never
  fired its end callback, and, on an infinite loop count, spun the audio thread
  for the life of the process. A failed seek or start is now named in the log
  and reported as the end of the sound.
- A truncated or foreign SMF is no longer measured as a complete image.
  `smfImageSize` answered `data.len` when its track walk ran out of data or met
  a chunk that was not `MTrk`, so `findXmi` handed the trailing DLS bank back as
  part of the music image and `AIL_merge_DLS_with_XMI` wrote the two out as one
  file. Those paths now report 0, matching what the sibling pointer-based walker
  already answered and what the module's contract says.
- `AIL_set_3D_sample_info` bounds `data_len` against the 256 MiB image cap before
  slicing, as every other untrusted image in the library is bounded. `channels`
  and `bits` were already clamped, so a game with a bad `AILSOUNDINFO` asked for
  a 4 GiB slice over a pointer of unknown extent.
- `LoadLibraryW` failures are no longer all reported as `FileNotFound`. A path
  that failed to convert to UTF-16, a plugin whose *imports* are missing, and a
  plugin whose `DllMain` refused now reach the caller as distinct errors, and
  the Win32 code is carried out to the load log beside the plugin name.
- A soundbank's name index that fails to build says so. The bank still loads and
  still answers every lookup, on the linear-scan path, but nothing recorded that
  the index was abandoned.
- `AIL_allocate_bus` names which of its three failures (allocation, miniaudio
  group init, list append) produced the null, and carries the `ma_result`
  description for the init failure. `AIL_list_DLS` records why it rejected an
  image instead of leaving `AIL_last_error` holding the previous failed call's
  message. `AIL_redbook_open` and `AIL_redbook_open_drive` log the error their
  `catch` was discarding.
- Capture chunks dropped by `Input.captureCallback` (contended lock, or a ring
  with no room) are counted and readable through `Input.droppedChunkCount`.
  Losing audio silently left a busy device indistinguishable from a quiet one.
- A case-insensitive path that resolves but still fails to open now logs both
  the first and the retry's error, instead of reporting only the retry's and
  losing a permission failure to a "File not found". `createFile` and
  `createFileAbsolute` get the retry the opens already had, so a name MSS
  resolves case-insensitively can be written as well as read.
- The three blocking external calls with no timeout (`LoadLibraryW`,
  `ma_device_init`, `FindFirstFileW`) are recorded in `docs/THREAT_MODEL.md`
  with the reason a bound is not inlined and the value one would take.
- `MilesSetSoundLabelLimits` and a `set_limits` step name every limit entry they
  could not parse or store, and record the count through `AIL_last_error`. The
  call still returns 1: the caps that parsed are applied, and a caller told
  "failed" for a partly applied string would not know which half is live.
- `scripts/check_all_versions.sh` sorted its unswept-version report with
  `sort -V`, a GNU extension BSD `sort` rejects, so the parity sweep died before
  printing a row on a macOS or BSD host. The order is now built from `awk`,
  `sort` and `cut`, and the same sequence comes out.
- The ELF plugin-image fixup applied no relocations on a 32-bit Linux target,
  and on a riscv64 or ppc64 one, because `relative_reloc_type` named only
  x86_64 and aarch64. The writable-segment repair still ran, so a plugin loaded
  on those targets kept link-time addresses in its data and crashed on the first
  dereference. riscv64 and ppc64 are now rebased as well; a 32-bit target still
  gets the segment repair without them, because std.elf names no `R_386`
  RELATIVE value to apply.
- `CONTRIBUTING.md` claimed the library builds on any host Zig supports. It
  does not on aarch64, on any operating system, and the README already said so.
  The claim now names the exclusion, and it states that the two `scripts/*.sh`
  gates need bash rather than the `sh` their shebangs are read as.
- The temporary ASI provider image is created with `Permissions.fromMode(0o600)`
  rather than a bare `0o600`. `std.Io.File.Permissions` is a non-exhaustive enum,
  not a mode integer, so the tree did not compile at all: every `zig build` and
  `make test` on a non-Windows target failed with `expected type
  'Io.File.Permissions__enum_2901', found 'comptime_int'`. The owner-only mode
  itself is unchanged.
- The parity setup steps in `CONTRIBUTING.md` and `scripts/requirements.txt`
  now create the virtual environment `uv pip install` requires, instead of
  naming an install command that stops with `No virtual environment found`.
  `.venv/` is gitignored, and `make check-parity-tools` names the same three
  steps.
- 90 of the 197 `file:line anchor` references in `docs/THREAT_MODEL.md` were
  stale, so `make lint` and CI failed on a clean checkout. All 197 resolve again.

### Added

- `scripts/package_release.sh` writes `<output.zip>.sha256` beside the archive,
  and the release attaches it. The `SHA256SUMS` a release already published
  names the files *inside* the zip, so a consumer who downloaded the archive
  and had not unpacked it had no record of the archive's own bytes to check
  them against.
- `scripts/check_workflow_shell.py`, in `make lint` and therefore in CI: every
  `run:` block in `.github` is extracted and shellchecked as bash. The shell in
  a workflow installs the pinned tools, cross-checks `build.zig.zon` against the
  tag, and reads the shipped PE header; yamllint read those blocks as YAML, so
  a quoting mistake in one passed lint and failed on the runner. A finding names
  the workflow and the step it came from.
- `scripts/check_config_docs.py`, in `make lint` and therefore in CI: the log
  cap, the log path limit, the `TMPDIR` limit, the default log file name, and
  the spellings `OPENMILES_DEBUG` accepts are constants in `src/`, and every
  one of them was also a number written out in the README and the threat model.
  Widening a limit in a source left both documents quoting the old one, so an
  operator setting a `OPENMILES_LOG_PATH` the library had stopped accepting read
  a document that said otherwise, with every gate green. The script reads the
  constants back and asserts the documents name them.
- `scripts/check_versions.py` also reads the accepted `-Dmss-version` set from
  the header's side. A value added to `src/mss.h` and to `check_header.py`
  without a matching entry in `build.zig` compiled for every consumer and for
  every version probe the header gate runs, because each of those selects a
  value `build.zig` does know, and the two lists were only compared with each
  other. The gate now rejects a header value no build encodes, and compares the
  two defaults it never read: `build.zig`'s `orelse "9"` and `mss.h`'s
  `OPENMILES_MSS_VERSION 90`, which is what a consumer that defines nothing
  gets. It also compares the `-Dmss-version=<...>` list and the default beside
  it in the README, which is where a consumer picks a version from ahead of
  `zig build --help`, and which nothing had read until now.
- `scripts/check_toolchain_pins.py` checks the Zig version in the README's build
  requirements against `.minimum_zig_version`. It was the one pin written in
  prose, and a bump that missed it left the front page asking for a compiler
  `make build` refuses, with every gate in the tree green.

### Changed

- `scripts/check_vendored.py` fails a `README.md` dependency table that
  disagrees with `deps/README.md` on a library's version, upstream, or license,
  and fails a vendored library the table does not list. The table is the first
  thing a reader of the repository, and of the release archive, sees, and it was
  the one copy of the version a scanner matches an advisory against that no gate
  checked: a header swap updated `deps/README.md`, `deps/SHA256SUMS` and
  `SBOM.cdx.json`, and left the front page naming the superseded version.
- `scripts/check_vendored.py` fails a vendored entry whose **Source** is not an
  `https` URL on an approved host. Version, upstream commit and digest were all
  verified, so a header arriving from a lookalike host carrying the right bytes
  and a plausible commit id passed every check; the commit names a revision, not
  a repository. Both upstreams resolve to `github.com`, named in `SOURCE_HOSTS`.
- `ci.yml` reads the `UV_VERSION`, `RUFF_VERSION` and `YAMLLINT_VERSION` pins out
  of the `Makefile` instead of repeating them, the way `release.yml` already
  did, and `make check-pins` now fails a workflow that types one of its own.
- XMIDI conversion orders a same-tick control or program change before a
  same-tick note-on. Sorting by raw status byte put the note-on first, and an
  XMIDI sequence opens at delta 0 with its volume, pan and reset-controllers
  writes ahead of the first note, so every sequence's first note rendered at the
  soundfont's default volume and pan.
- `make check-parity-tools` asks `scripts/check_exports.py --check-deps` whether
  `pefile` imported, instead of a `python -c 'import pefile'` one-liner in the
  makefile. The probe belongs to the script that owns the dependency, and a
  parity run launched without `pefile` now names the missing package instead of
  ending on an `ImportError` traceback.

### Fixed
- `src/api_coverage_test.zig` compiled again: the file/input coverage test built
  a `const` payload and `@ptrCast` it to `AIL_file_write`'s `void FAR *`, which
  discards the const qualifier, so `zig build test` failed to build the test
  binary at all.
- The Windows temporary directory is now reported for every reason it is
  refused. A `%TEMP%` longer than `MAX_PATH`, one that will not convert to a
  path this build can use, and an environment with no temporary directory were
  two of them the same "TMP, TEMP and the system profile directory are all
  unavailable", and the first two were silent: the image went to the game
  directory with nothing on stderr to say why. Each reports its own cause, and
  the too-long case names the variables to shorten.
- The configuration a run starts from no longer inherits the previous run's
  `OPENMILES_DEBUG` echo. `debug_from_env` was set when an export was read and
  never cleared, so a process that loaded the library twice, with the export
  gone the second time, printed a configuration line about a build default that
  nothing had asked about. `init()` and `deinit()` both reset it beside the
  build defaults they own.
- `docs/THREAT_MODEL.md` re-anchored at `src/engine/midi.zig`: the XMIDI loop
  stack, its depth check and the per-buffer jump budget had moved, so
  `make lint` failed `check-threat-model` on every run. The three mitigations
  the model cites were always in the file; only the line numbers were stale.
- `docs/THREAT_MODEL.md` re-anchored across `src/api/`, `src/engine/`,
  `src/root.zig` and `src/fuzz_native_test.zig`, which had drifted the same
  way: `make lint` failed `check-threat-model` on 90 references.
  `scripts/check_threat_model_refs.py --update` re-aimed each one at the line
  its anchor is on now.
- `AIL_set_3D_sample_loop_block` and `AIL_set_stream_loop_block` apply the SDK
  loop-block argument rules the 2D `AIL_set_sample_loop_block` already did:
  both offsets `-2` is a no-op, a single `-2` keeps that side's current
  offset, and a reversed pair is swapped. The 3D and stream entry points
  passed the pair straight through, so `-2` cleared the loop block instead of
  leaving it alone, and a game that gave the block the SDK way round (a common
  habit, since the 2D call accepts it) got a sample that played through once.
  The normalization is now `openmiles.resolveLoopBlock`, shared by all three.
- `AIL_stop_sequence` on a sequence that never reached a sound reports
  `SEQ_STOPPED`. `Sequence.status` returned `SEQ_DONE` for every sequence that
  was not initialized, which is checked before the stop flag, so a game that
  starts a sequence, falls back when the driver cannot play it, and then stops
  it could never observe `SEQ_STOPPED`.
- `AIL_set_sequence_ms_position` applies the tempo events it passes over even
  when the driver has no soundfont loaded. The seek consumes every event before
  the target whether or not it applies it, so the tempo in force at the seek
  point was being skipped, and beat and measure were recalculated from the
  file's initial tempo.
- `AIL_load_sample_buffer` leaves the ring's head cursor on the slot it names
  when the submission is refused. The cursor advanced before the feed, so a
  refusal left it one slot ahead, and the next `MSS_BUFFER_HEAD` call skipped
  the slot `AIL_sample_buffer_ready` had just reported as free.
- `AIL_enumerate_filter_attributes` clears the name on the terminal call, as
  its own comment says it does. It wrote the first attribute's name instead, so
  a caller reading the name before the return value got `"Cutoff"` back from a
  call that reported no attribute.

## [0.3.0] - 2026-09-28

Digital driver lifecycle counting, SoundFont thread safety, Miles event-system hardening, ASI codec fuzzing, reproducible release packaging.

### Breaking

The PE export table is unchanged, so a game that only drops in `mss32.dll` is
unaffected by everything below. The breaks are in the two surfaces a source
consumer compiles against: the Zig API under `src/` and `mss.h`.

Zig API, for a project that consumes the package as a dependency
(`b.dependency("openmiles", ...)`):

- `fileCallbackReadAll` takes the allocator it allocates from:
  `fileCallbackReadAll(filename)` is now
  `fileCallbackReadAll(allocator, filename)`. The returned buffer belongs to
  that allocator and must be freed with it, so a caller that passed only the
  filename no longer compiles, and one that freed the old buffer with its own
  allocator is now freeing across allocators.
- `parseSmfTimeSigNumerator` is gone, renamed `parseSmfBeatsPerMeasure`. It
  always returned the measure's quarter-note beat count (the time-signature
  denominator), never the numerator its old name promised, so the new name is
  what the return value already was.
- `unregisterSequence(seq)` is gone. `claimSequenceRelease(seq) bool` replaces
  it: the release is now a claim under the lock, and it reports whether the
  handle was still tracked. A handle it does not name has already been freed, so
  a caller that released twice now has to act on the `false` instead of freeing
  twice.
- `registerSequence(seq)` returns `bool`, reporting whether the handle was
  tracked. A caller that discards the result is unaffected; a caller that stored
  the function in a `*const fn (*Sequence) void` no longer type-checks. A
  `false` means the handle could not be tracked, and the caller owns tearing it
  down.
- `maybeResolveCaseInsensitivePath` moved from `openmiles` to
  `openmiles.fs_compat`, next to the other filesystem helpers that call it. The
  signature is unchanged.
- `satI32`, `satU32` and `removeFirst` are now re-exports of
  `utils/saturate.zig` and `utils/list.zig` rather than definitions in the
  module root. They keep their signatures, so `openmiles.satI32(v)` still
  compiles; a caller importing `openmiles/utils/saturate.zig` by path gets the
  same functions.

`mss.h`:

- `MilesSetVarI`, `MilesSetVarF`, `MilesGetVarI` and `MilesGetVarF` take
  `void* system` where they took `U32 system`. The handle is what
  `MilesStartupEventSystem` returns, so the new type is the one the rest of the
  event-system calls in the header already use. The parameter is one pointer
  wide on every target and the stdcall decoration is unchanged, so a binary
  linked against the old header still resolves and runs; a source consumer that
  copied the handle into its own `U32` must drop that copy.

### Added

- Coverage-guided fuzz targets for `AIL_decompress_ASI` and for the
  `AIL_compress_ASI` / `AIL_decompress_ASI` pair. The decompressor was the one
  untrusted-input surface with no harness: it takes an image of unknown
  provenance and hands back a buffer whose length is what bounds every later
  read, and nothing in the C ABI re-checks it. The targets plant a container
  tag or a WAV header with sizes the bytes behind them do not honour, and
  assert that a decode which reports success returns a PCM image whose data
  chunk lies inside the buffer its own length describes, and that a call
  which fails hands back no buffer at all. The round trip asserts the
  compressor's own output: the fact-chunk frame count, the data chunk inside
  the image, and that the decoder reads back what the encoder wrote.
- `AIL_serve` advances the 3D sources that asked for automatic position updating, by the time since the previous serve. The flag `AIL_auto_update_3D_position` sets had no effect before, and the call was a documented no-op.
- A `set_limits` step inside an event installs the per-label caps its text declares, the same call `MilesSetSoundLabelLimits` makes. Only the out-of-band call applied them.
- `mss.h` is installed to `zig-out/include/mss.h` and ships in the release
  archive next to `mss32.dll`. The header is the only thing a consumer
  compiles against, and until now a release archive handed a caller a DLL that
  no new code could call without pulling the source tree for the header.
- `mss.h` documents that `AIL_set_sample_file`'s `block` argument is not
  meaningful, since the call always reads a whole image out of memory.
- `openmiles.tickAllTimers()` fires every registered, running timer once and advances the virtual clock by the sum of their periods. A simulated run that starts the whole timer set through `AIL_start_all_timers` has no thread to wait on, so it had no way to reach those callbacks; it had to start and step the timers one handle at a time.
- `openmiles.startSimulation(seed)` logs the seed. The seed is a run's replay key and the caller is usually a test runner that reports only the failure, so a run whose seed was never written down could not be replayed.
- Every `openmiles.log` record opens with a fixed-width UTC timestamp
  (`2026-09-28T08:27:37.123Z`), milliseconds included. A record carried no time
  at all, so a log read after the session that produced it could say what
  happened but never when, and a log that hit the 64 MiB cap or interleaved
  lines from two engine instances could not be sorted back into order. The
  first line names the format.
- `-Dmss_version` is accepted as a spelling of `-Dmss-version`. `zig build`
  can only pass an option whose name has no hyphen through
  `b.dependency("openmiles", .{.mss_version = 9})`, because the struct field
  becomes a `-D` flag, so a project consuming the package as a Zig dependency
  could not select the version at all: the call failed on an unknown option, and
  without it the module always compiled as 9.0. The README's "Using the Zig
  module" section documents the dependency path.

### Changed

- The digital driver is reference counted, and `AIL_waveOutOpen` takes a
  reference on the one the process already has instead of building a second
  miniaudio engine. Both entry points name the same device, so a game that
  opens through one and closes through the other, or opens through both, used
  to get two audio devices on one output (the second open can fail outright)
  and two independent teardowns of a handle the other still held. Opens are
  counted, the device is torn down with the last close, and `AIL_shutdown`
  still forces it down whatever is outstanding.
- A miniaudio result code in a log line is printed with the text miniaudio
  returns for it, next to the code, rather than the code alone. `ma_engine_init
  failed: -1003` is unreadable to anyone who is not holding the miniaudio
  header, and a field log is read precisely when there is no one holding
  anything; no-playback-device under Wine is the common report, and it now
  names the reason. Every site that logged a `ma_result` uses the same
  `root.maResultDescription` helper.

- The C warning set gains six groups the tree already passes: `-Wenum-conversion`,
  `-Winit-self`, `-Wredundant-decls`, `-Wnested-externs`, `-Wpointer-arith` and
  `-Wstrict-overflow=2`. They are declared once in `build.zig` and repeated by
  `scripts/check_header.py` and `scripts/check_examples.py`, which
  `scripts/check_toolchain_pins.py` holds to the same list. A signed overflow
  that is only undefined once the optimizer assumes it cannot happen now fails
  the build rather than the release it reaches.
- `ruff.toml` selects `ASYNC`, `FA`, `FAST`, `PD`, `SLOT`, `TCH`, `TD` and
  `YTT`. They sat out because nothing in the tree could trip them yet, which is
  a reason to leave a rule off until it has something to say, not a reason to
  leave it off: the first script that blocks inside an async function, or leaves
  a `TODO` in the gate that is itself the gate, is what they were there to
  catch. `ANN` and `D` stay out, and say so.
- Both workflows run the test suite as `zig build test --summary all`, the
  invocation `make test` uses. Without the summary a green run ends on the
  `failed command: ... --listen=-` line zig prints after a test artifact writes
  to stderr, and the `N/N tests passed` line that settles it never appears.
- A release archive carries the security policy, the contributor guide, and the
  `docs/` its own README links, and the vendored attribution and digests keep
  the `deps/` paths the README links them by instead of a flat `VENDORED.md`
  and `DEPS-SHA256SUMS`. Every relative link in the shipped tree resolved to a
  file the archive did not hold.
- The `zig fetch` package carries `LICENSE`, the docs, and the scripts the
  vendored-dependency records name, and no longer lists `test_media/`.
  `zig fetch` of a local directory copies the working tree rather than the
  index, so listing a gitignored fixtures directory swept whatever media a
  developer had locally into the package.
- The release job runs the same analysis gate as `make lint` before it builds
  anything. A tag is published with no merge gate in between, so a release cut
  from a commit the CI gate refused, or re-run after a linter moved, could
  publish a tree the merge gate says is not shippable. The ruff and yamllint
  versions are read from the Makefile rather than repeated in the workflow.
- `make lint` lints `.github` rather than `.github/workflows`, so the dependabot
  config is checked beside the workflows it steers.
- The event-system completion sweep is a single pass over the live instances.
  `MilesGetEventSystemState` took the count of still-playing instances from
  the sweep rather than walking the list a second time, and
  `MilesEnumerateSoundInstances` expires each instance as it visits it against
  one clock reading rather than sweeping in a pass of its own, so a game
  polling state per frame over a few hundred live instances no longer reads the
  clock twice and sweeps the list twice per poll. Every instance is still
  visited and expired on every call, so a walk handed out in one call and
  resumed in the next sees the same statuses the separate sweep left behind.
- uv, which installs the two linters, is pinned to a `UV_VERSION` in the
  Makefile. `ci.yml` repeated a version of its own and `release.yml` repeated
  it a second time, and nothing compared the two, so a bump in one left the
  other installing a different installer. `scripts/check_toolchain_pins.py`
  now holds `ci.yml` to the Makefile and holds `release.yml` to reading it.

### Fixed

- 46 of the 192 `file:line anchor` references in `docs/THREAT_MODEL.md` named
  a line the anchor had moved off, so `scripts/check_threat_model_refs.py` and
  with it `make lint` and CI failed. Every one was re-anchored to the line its
  anchor now sits on, and `MilesAddSoundBank` (which moved without a uniform
  file shift) was re-aimed by hand.
- The first close of a digital driver tore the device down even when a second
  open was still outstanding. Opens are counted (`AIL_open_digital_driver` and
  `AIL_waveOutOpen` are two names for the one process-wide device), but the
  close path destroyed the driver instead of dropping one open, so a game
  holding the handle through both names lost its audio device, its mixer and
  its source list, and every later call through the surviving handle ran
  against a freed engine. The claim that guards against a repeated close now
  moves the open count and keeps the driver in the table an open still refers
  to; the device goes away with the last close, so a close of a handle the
  table no longer names is still ignored.
- Loading, unloading, or replacing a SoundFont could deadlock the process
  against its own audio thread. The swap published the replacement and then
  spun on the render-claim count while holding the driver lock, so a render
  inside a game callback that called back into a load blocked on that lock, and
  neither thread moved again. The publish now happens under the lock and the
  wait runs with it released, the wait is bounded
  (`MidiDriver.swap_wait_budget_ms`), and a bank the bound expires on is held
  back for the next swap rather than freed under a live render.
- The driver's SoundFont pointer was read as a plain field on the audio thread
  while a game thread wrote it, and the API entry points that call into the bank
  (`AIL_channel_notes`, `AIL_controller_value`, the channel-voice and sysex
  senders, `AIL_register_ICA_array`, `AIL_set_XMIDI_master_volume`) took no
  claim on it, so a concurrent swap could close the bank between the read and
  the call. The pointer is read through `MidiDriver.currentSoundfont()`, and
  those entry points claim the bank for the duration of the call. A newly
  loaded bank is given its output format before it is published rather than
  after, so no render can read a half-configured one.
- The debug log read its enabled flag, its configuration source, and the log
  path as plain globals from any thread that logged, while `init()` was writing
  them. The flag is read and written atomically, and the configuration record is
  rendered under the lock `init()` holds, so a record cannot name a path that is
  being overwritten.
- `AIL_close_digital_driver` tore the device down on the first close instead of
  the last. Opens are counted, and a second open through `AIL_open_digital_driver`
  or `AIL_waveOutOpen` takes a reference on the driver the first one built, but
  the close path ignored the count and destroyed the engine unconditionally. A
  game that opened the device through both names and closed it through either
  was left holding a handle to an uninitialised engine over freed memory, and
  its second close was reported as a close of a driver that was already gone. The
  close now drops one open and tears the device down only when it drops the
  last, leaving a driver another open still owns published and tracked.
- The release archive shipped `deps/SHA256SUMS` and `SBOM.cdx.json` without the
  vendored headers those records describe. Unpacking it and running
  `sha256sum -c deps/SHA256SUMS` failed on all five entries, and the SBOM's
  component digests resolved to nothing, so the archive's own verification
  records were decoration. The headers now ship beside them, which is what the
  README already told a consumer the archive was for.
- `make check-release-archive` (part of `make lint`, and so of both CI and the
  release job's gate) asserts the archive carries every file `deps/SHA256SUMS`
  records and every file the shipped docs link, reading the entry list back out
  of `package_release.sh`. The packager stages what its list names and never
  looked at what those files point at, so a header vendored or a doc written
  after the list was last edited produced an archive nobody noticed was
  incomplete until a consumer hit it.
- `AIL_open_soundbank`'s optional name check compared the caller's whole string
  against the bank's four-byte `SoundBankName` field. A name the field spells
  but that is longer than the field, or that the field's own read-back is
  shorter than because a character was cut in half (`"café"` stored as `caf`
  plus a lead byte), reported "Bank name mismatch" and refused a bank that was
  the one asked for. The compare now runs over the field's width.
- A plugin file whose stem ended in a space (`con .asi`, `com1 .m3d`) passed
  the plugin filename check, because the device name was matched against the
  untrimmed stem. The path parser strips the space before it resolves the name,
  so the entry the scan listed resolved to the device, not to a file. The stem
  is trimmed the same way before the device name is matched.
- A log record that was not valid UTF-8 (a caller-supplied path, a plugin RIB
  name, or a bank asset name spelled in a legacy code page) reached the file
  sink and was dropped whole by `OutputDebugStringW`, so the two sinks
  disagreed about what was logged. The debug stream now gets the record up to
  the first byte that is not a character.
- `zig build -Dtarget=x86-windows` did not compile. `MilesEnumerateSoundInstances`
  carries the instance id it is walking through the caller's `io_next` pointer
  and built that pointer from the 64-bit id, which a 32-bit target rejects, so
  the shipped DLL, the CI cross-compile step and `make cross` all failed. The
  id now travels through the target's address space, which the read on the way
  back in already assumed.
- `scripts/package_release.sh` accepted a `SOURCE_DATE_EPOCH` up to 9999 and
  stamped an archive no tool could reproduce. A zip entry's timestamp is 7 bits
  of years past 1980, so a later epoch is not clamped to the top of the range
  but wrapped: an entry asked to carry 9999-12-31 comes back out of the archive
  reading 2064. The accepted range now ends where the format does,
  2107-12-31T23:59:58Z. The BSD timestamp path also formatted a two-digit year,
  so on a host without `touch -d` any epoch past 2068 was stamped 1999 and
  produced an archive that differed from the one the GNU path built for the
  same input; it now stamps the four-digit year both touches accept.
- `make harnesses` named `./native_rib_test` on every Windows POSIX shell.
  The `.exe` suffix was resolved from a `findstring` that matched only the
  `MINGW` family, so Cygwin and an MSYS2 `msys` shell ran a name the build
  never installed. All four Windows families are matched now.
- `DigitalDriver.init` assigned to a field the struct no longer has, so the
  whole test suite stopped compiling. The first-serve baseline it was writing
  is taken by `serve` itself, which is where the nanosecond reading and the
  "already served" flag it belongs to now live.
- A temporary directory that was accepted and then turned out to be unusable
  (the platform resolves none, it leaves no room for the image name under the
  path limit, or the image cannot be written there) was reported only through
  the debug log, which is off unless the operator turned it on. Every one of
  them ends with the ASI image unpacked into the game directory, so an operator
  with a wrong `TMPDIR` learned nothing. They now go to stderr, as a rejected
  `TMPDIR` already did.
- `AIL_serve` integrated the process uptime into the first frame it advanced an
  auto-updated 3D source, because the previous-frame reading started at zero
  rather than at the driver's first serve. A host up for a day moved every
  moving source by `velocity * 86_400_000` on the driver's first tick. The first
  serve now only takes its reading, and the delta is carried in nanoseconds, so
  a frame shorter than a millisecond (a 240 Hz game loop) advances the source
  instead of truncating to no time at all.
- `AIL_set_sample_playback_delay` scheduled the voice from a whole-millisecond
  reading of the engine's PCM counter and converted it back to frames, which
  rounds the start point down to a millisecond (44 frames at 44.1 kHz) and can
  land it in the past, where the voice plays at once instead of waiting. The
  delay is now added to the engine's frame counter directly.
- `docs/THREAT_MODEL.md` named 48 file:line anchors that no longer sit on the
  line they point at, so `scripts/check_threat_model_refs.py` failed and
  `make lint` was red. Every reference now resolves; each was re-pointed at the
  code it describes rather than at the nearest line carrying the same name.
- On Windows, an `OPENMILES_DEBUG` set to the empty string, longer than the
  value buffer, or not valid UTF-8 was ignored without a word, where the other
  systems report it. `GetEnvironmentVariableW` returns 0 both for a variable
  that does not exist and for one set to nothing, and the two were read the
  same way, so an exported-but-empty setting left the build default in place
  silently. Both variables now classify the read the same way on every
  platform, and a rejected value that is too long to be worth echoing is
  reported by reason rather than by value.
- Forty-four further `file:line` anchors in `docs/THREAT_MODEL.md` that no
  longer resolved, which failed `make check-threat-model` and with it
  `make lint`.
- Four `file:line` references in `docs/THREAT_MODEL.md` pointed two lines above
  the code they claim, so `make lint` failed on a clean tree and the mitigation
  claims behind them were no longer checkable.
- The release workflow held a write token for every step in the job, and
  refused to overwrite a published release only on a manual re-run. The
  workflow token is now read-only for the job and granted write to the
  release-creation step alone, and the immutability check runs on a tag push
  too, so a re-pushed tag cannot replace the archive and `SHA256SUMS` a
  consumer already fetched.
- Sixteen `file:line` anchors in `docs/THREAT_MODEL.md` that no longer
  resolved, which failed `make check-threat-model` and with it `make lint` and
  the CI lint step. The anchors are refreshed to the lines the named code now
  sits on.
- `AIL_open_ASI_provider` loading a second copy of a module already open from
  the same image. Every other load path dedups on identity (a resolved plugin
  path, a soundbank file, a soundfont); this one had none, so a retried open
  wrote a second temp image, loaded a second copy, and answered provider
  queries through both until the process ended. The image's content is now the
  identity, a repeat open is answered with the module already loaded, and N
  opens need N closes: the module is unloaded and its temp image deleted by the
  last `AIL_close_ASI_provider`.
- Three claims in `docs/` that the code contradicts. `docs/EXPORT_PARITY.md`
  put the 6.5/6.6-only exclusion pair in the same ver 65-66 group as the ten
  other functions added in that pass; `src/main.zig` gates
  `AIL_set_3D_sample_exclusion` and `AIL_3D_sample_exclusion` at ver 61-66,
  because they first appear in the 6.1d patch. Both files also said the
  `never_export` wrappers stay reachable from the project's C harnesses; they
  are not, since those harnesses resolve entry points by name through
  `GetProcAddress` and `LOAD_FUNC_EX` aborts on a name the DLL does not export.
  `tests/midi_test.c`, `tests/full_suite.c`, and `tests/rib_test.c` name four of
  them, and named the v6.1 to v7.0 sequence surface as a requirement, so none of
  the three ran against a v8 or v9 build. A name no Miles release exported now
  loads optionally: the harnesses report it, skip the part that needs it, and
  exit 0, so a build without the sequence surface is a skip rather than a
  failure and `rib_test` still runs its provider scan.
- `AIL_send_channel_voice_message` sends the full 14-bit pitch bend (8192 centre). It masked the high byte to 6 bits, so a wheel at centre or full up reached the soundfont as a bend down.
- `AIL_resume_sample` on a sample that had finished clears SMP_DONE. The voice played again while its status still read done, so a game polling status saw a finished voice.
- `AIL_load_sample_buffer` reports a buffer that was refused (the slot still held an unsubmitted one) as -1 with the reason in `AIL_last_error`, and fires no SOB, instead of returning the slot as loaded. A null buffer ends the stream on a streaming sample and is refused on a whole-image one.
- `AIL_update_3D_position` advances a source whether or not automatic updating is on. A v6.1+ game that only called it never moved its source, while the v5 spelling of the same call did.
- `AIL_3D_provider_attribute` and `AIL_set_3D_provider_preference` resolve the open digital driver instead of casting the provider handle to one. An enumerated `HPROVIDER` is a RIB provider, so the pair read and wrote past the end of it.
- `AIL_set_3D_sample_preference` for "Minimum distance" and "Maximum distance" applies the SDK's min <= max swap, as `AIL_set_3D_sample_distances` does. Writing the field alone could leave the pair in the order the spatializer leaves undefined.
- `MilesAddSoundBank` accepts a name that differs from the bank's and drops it, as `mss.h` says, instead of failing the load with "Bank name mismatch".
- `AIL_set_input_state` returns 1 for a disable it carried out. It reported the state reached, which is 0, so a successful stop read as a failure.
- `AIL_open_ASI_provider` writes the plugin image to the game directory when the temp directory cannot hold it (unwritable, not a directory), instead of retrying the same absolute path and failing.
- `AIL_file_size` sets the file error when the app installed only part of the callback set, so a 0 can be told from a zero-length file.
- `AIL_DLS_close` stops the sequences allocated on the device before the driver they read through is destroyed.
- A soundfont loaded from memory renders at the open device's rate, as the file path does. It was fixed at 44100, so a 22050 Hz device played it an octave down.
- `AIL_redbook_play` takes millisecond offsets: `AIL_redbook_position` counts from the offset given, and `AIL_redbook_track` (a track number on a drive with no disc) stays 0 instead of reporting the offset as a track.
- `openmiles.clock.advance` ignores a negative step, as its contract says. A rewind put virtual time below the epoch, where every elapsed counter reads 0.
- A limits string naming the same label twice keeps the last count and no longer leaks the duplicate key.
- `tests/test_utils.h` declared `AIL_startup` as returning `void` while
  `mss.h` and the implementation both return `S32`, so the harness's view of
  the ABI disagreed with the one a consumer compiles against. `full_suite.c`
  now checks the startup result rather than discarding it.
- A soundfont loaded through the file callbacks is no longer keyed to the buffer the callback read it into. That buffer is released when `AIL_DLS_load_file` returns, so the next image the allocator handed out at the same address, with a size its header matched, was answered with the earlier bank instead of being loaded.
- `DLSUnloadAll` reports no size for a bank it has released. `AIL_DLS_get_info` answers with the size unconditionally, so a released bank kept reporting the length of an image it no longer held.
- A bank name that does not fit `SoundBankName[4]` keeps whole characters. The 4-byte field cut a name like `café` mid-character, and `AIL_open_soundbank` matches the result against the name the game asked for.
- The log neutralizes the C1 controls, the bidi embedding and override characters, the isolates, and the zero-width and BOM characters in a path, VFS name, or error string. A name carrying U+009B moved the cursor as one carrying ESC does, and U+202E rendered reversed in whatever reads the log.
- A GM/GS/XG reset SysEx names the channel and the controller of a reset control the soundfont could not apply. A rejected one leaves that channel half reset, with voices still sounding and the old volume and pan in place.
- A plugin module that opens but exports no `RIB_Main` is named in the log. The scan counted it and the provider was adopted, so every interface query answered absent with nothing saying why.
- The remaining `docs/THREAT_MODEL.md` anchors, the ones a commit since 0.2.0 moved, resolve again. `make check-threat-model`, and with it `make lint` and the release job's gate, was failing on a tree the changelog above says is clean.
- Two `file:line` anchors in the event-bytecode row of `docs/THREAT_MODEL.md`
  had drifted with the event decoder. The `nextStep` anchor no longer sat on the
  line that declares it, and the `copyString` anchor resolved only because a doc
  comment names the function, which is the false pass the check's own docstring
  warns about. Both now point at the definitions.
- The release-archive section of `README.md` described the archive as the DLL,
  the license, the README, the changelog, and the vendored attribution. It has
  also carried `mss.h` and `SBOM.cdx.json` since the header started shipping, so
  a reader had no way to learn from it that the archive holds the header they
  compile against.
- The Miles event-system registries were unguarded. The instance list, the id
  counter, the sound cache, the persists, the label limits and the system list
  are all process-global and all reachable from a Miles entry point, which a game
  may call from any thread, and none of the containers was safe under that
  split: an `ArrayListUnmanaged` append and a `StringHashMap` put each write a
  length and a capacity beside the storage they point at, so two threads in one
  list corrupt the heap rather than merely losing an entry; the id counter is a
  read-modify-write, so two instances took the same id and the resumable
  enumerate walk skipped and repeated entries; the system list walk read a
  half-linked list and handed back a freed system. One lock covers all of it,
  held outermost, since the leaf bank lookups take soundbank's registry lock and
  that file never calls back here. `MilesStartupEventSystem` now publishes
  under it, so two threads starting a system cannot both install one and strand
  the loser's handle where the shutdown walk cannot reach it.
- `RIB_type_string` and the v8 `AIL_ftoa` returned a pointer to a process-global
  buffer, so a game reading the string on one thread while another formatted a
  value had its characters rewritten mid-read. Both buffers are per-thread now,
  which keeps the SDK's own last-call-wins contract and stops the two threads
  from sharing it.
- `AIL_shutdown` closed one MIDI driver. Every `MidiDriver.init` took the same
  "current driver" slot, so the second device a game opened (`AIL_DLS_open`, a
  wave synthesizer) displaced the one it opened first and only the slot was
  reachable at teardown. The displaced driver kept its allocation, its soundfont
  and its sequences for the life of the process. Every live MIDI driver is
  tracked and closed at shutdown, as the digital table already was.
- `MilesShutdownEventSystem` cleared the instance list retaining its capacity,
  which handed the backing array to nobody: every session that started a sound
  leaked it. The list is returned to the allocator that grew it, and left as the
  empty slice the enumeration and the label eviction need rather than the
  undefined pointer `deinit` leaves.
- Every open failure reported "File not found", so an operator hunting a
  permission denial, a host-rejected name, or a path that is a directory was
  sent after a file that was there all along. `AIL_file_error` now names the
  cases a caller can act on, and carries the error name for the rest rather than
  folding them into absence.
- A failed audio-node attach was ignored, so the bus was silenced or the sample
  left dry while every later query reported the effect as installed and running.
  A `MixBus` slot whose node cannot take the bus's output is unlinked, the node
  destroyed and the slot left empty, and a `Sample.setReverb` whose delay node
  cannot be wired puts the sound back on the endpoint and drops the node. The
  queries read an empty slot as "effect off", which is now the truth.
- `Filter.setCutoff` and the "Order" attribute recorded the new value and left
  the LPF node on the old configuration when the rewire failed, so every later
  read reported a filter that was not in effect. Both keep the previous value and
  name the refusal in the log.
- `AIL_set_redist_directory` measured its path against a byte budget of 256 and
  refused anything longer. The SDK's buffer holds MAX_PATH, and one UTF-16 unit
  spells up to three UTF-8 bytes, so 200 CJK characters is 200 units and 600
  bytes: a path half the Windows limit long was reported as too long, the
  previous directory was kept, and no plugin was loaded. The bound is now
  MAX_PATH in UTF-16 units, with the store sized to hold it.
- `AIL_set_sample_playback_delay` scheduled the voice from the miniaudio engine
  counter, which the audio thread advances on wall time. Under a virtual clock
  that is the one playback deadline a step sequence cannot reproduce, since the
  same steps placed the voice at a different point on every run. The stepped
  library clock is read instead, counted from the first reading, so the frames
  a delay is added to are a function of the steps alone.
- Thirty-two `file:line` anchors in `docs/THREAT_MODEL.md` were stale again,
  and the threat-model check was failing `make lint` and with it the release
  job's gate. The shift that accounts for each file's references is re-applied
  and the remaining `MilesAddSoundBank` anchor, which the shift did not account
  for, points at the definition rather than at a call site that names it.

## [0.2.0] - 2026-09-28

CI and test fixes that landed after 0.1.0, plus the GitHub Actions bumps merged with them.

### Changed

- The Ubuntu CI job installs uv 0.12.19 before ruff and yamllint. The runner image has pipx and not uv, so the lint gate exited 127 before any check ran.
- The release workflow reads the changelog section by version prefix, so a heading with a date (`## [0.2.0] - 2026-09-28`) is the notes that ship. Matching the whole line against `## [v0.2.0]` published an empty body.
- `actions/checkout` is 7.0.1, `actions/cache` is 6.1.0, and `softprops/action-gh-release` is 3.0.3.

### Fixed

- The fuzz-all export sweep runs on a virtual clock, bounds the locked allocations it requests, and closes the driver `AIL_waveOutOpen` builds each round. On Windows those leaks exhausted the process commit charge and killed the test with no assertion.
- The timer self-stop test waits until `is_running` is clear before it restarts the timer. Restarting on the first fire could beat `stop()` and leave the timer stopped.
- The configured TMPDIR test expects the platform path separator, so a Windows run checks a trailing backslash instead of a hardcoded slash.

## [0.1.0] - 2026-09-27

First tagged release. While the version is `0.x`, a minor bump may carry a
behavioural change. The export table, not this version, is the compatibility
contract.

### Fixed

- `OPENMILES_LOG_PATH` chooses the debug log file, absolute or relative to the
  current directory. Unset, empty, or longer than 1024 bytes keeps
  `openmiles.log` in the current directory and says so. The log's first line
  names the path that was opened.
- `SOURCE_DATE_EPOCH` outside the range a zip entry can record
  (1980-01-01 through 9999-12-31), or not a non-negative integer, fails
  `scripts/package_release.sh` instead of clamping the stamp or reporting
  `invalid date`.
- `AIL_startup`'s use count and the decision that the last `AIL_shutdown`
  tears the engine down are one compare-exchange. Two threads shutting down
  the last use both used to pass the check and both run teardown.
- Sample EOS, EOB, and SOB callbacks are swapped atomically. The pointer a
  register call returns is the one it replaced, including when the audio
  thread is firing the previous callback.
- The four file VFS callbacks are installed and copied as one set. A load
  cannot open a file with one VFS and read or close it with the next set a
  concurrent `AIL_set_file_callbacks` installed.
- Replacing a soundfont publishes the new bank, waits until in-flight renders
  release the claim they took, and only then closes the bank it displaced.
- An XMIDI FOR/NEXT whose body never advances the clock stops after 256 jumps
  in one buffer. A count of 0 whose next message is the matching NEXT used to
  re-dispatch that NEXT forever, because a jump costs no frames.
- A RIB interface entry keeps the type and subtype it was registered with.
  `RIB_request_interface_entry` misses when the caller asks for the other
  type, and `RIB_enumerate_interface` reports the stored type and subtype
  instead of echoing the caller's filter and a subtype of 0.
- The per-sample falloff graphs are sized from `FalloffKind`, so adding a
  kind widens the arrays instead of writing past the last one.
- `AIL_set_redist_directory` stored a path longer than its 255-byte buffer
  truncated to that buffer, and then scanned the truncated prefix for `.asi`,
  `.m3d`, and `.flt` images to load and execute. A byte prefix of a long path is
  usually a different real directory, most often a parent of the intended one,
  so an over-long install path silently moved the plugin search somewhere the
  game and the operator never named. A path that does not fit is now refused:
  the previous directory stays, no plugins are loaded, and the refusal is
  reported on stderr. Paths that fit behave exactly as before.
- `AIL_WAV_info` and every `AIL_file_type` that inspects a WAV header computed
  the chunk-walk end as `riff_size + 8` without saturating, on a size read from
  four file-controlled bytes. On the 32-bit target `usize` is `u32`, so a file
  declaring a 0xffffffff RIFF body trapped the host process from a 12-byte
  header; the add now saturates and clamps to the known buffer length, matching
  the three sibling size computations in the same file.
- The event name-list bound in `AIL_next_event_step` summed the scratch
  cursor, the pointer array, and the field length without saturating. A
  bank-supplied string large enough to wrap the sum on the 32-bit target would
  pass the check and write outside the caller's scratch buffer. The chain now
  saturates, so a wrapped sum fails the bound instead of passing it.
- `AIL_set_sample_playback_delay` stored its value and read it back, and no
  start ever applied it, so a game that staggered sounds by a few hundred
  milliseconds heard them all at once. The delay is a sample attribute, so
  every `AIL_start_sample` now schedules the voice for `now + delay` on the
  engine's own clock (`DigitalDriver.engineTimeMs`, a mixer-millisecond reading
  of the engine PCM counter, so a system-time step cannot move it).
  `AIL_schedule_start_sample`, called after the start, still overrides with its
  absolute point. Before, `AIL_set_sample_playback_delay` followed by
  `AIL_start_sample` started the voice immediately; after, it starts once the
  delay has elapsed, which is what the SDK documents.
- `AIL_stream_info` reported a hardcoded `44100 * 2 * 2` datarate and a
  `DIG_F` value of 3 for any stream with no decoder attached, whatever the
  driver was actually opened at. A driver at 22050 described its streams as
  carrying twice the data they did, and a caller sizing a buffer from the
  datarate over-ran by that factor. The reported rate and `sndtype` now come
  from the driver's own sample rate and channel count (mono reports `1`,
  stereo and wider `3`), falling back to 44100 / 2 only when the driver reports
  neither.
- A NaN level or cone argument reached the spatializer. `AIL_set_3D_sample_cone`
  and the `AIL_set_3D_sample_preference` "Cone inner/outer angle" attributes
  stored NaN directly, `applyCone` handed it on, and the matching getter handed
  it back to the app. A NaN angle now leaves the stored (omnidirectional) cone
  alone, the same fail-safe the volume entry points use. `AIL_set_sample_51_volume_levels`
  clamped NaN to its upper bound, so a garbage level pair came out at full
  volume; it is silence now.
- `AIL_list_DLS` scanned the whole size the DLS header declares, and the ABI
  gives it a length-less pointer, so a header claiming more than it holds was
  read past the caller's buffer. The `colh` chunk a listing actually needs sits
  in the first few hundred bytes of any well-formed bank, so the scan is bounded
  to a 64 KiB prefix. The declared size is still what the function reports to the
  caller; only the scan window changed.
- The EVNT-to-SMF conversion reserved its event list straight from the chunk
  length. An EVNT chunk is file-controlled and the whole-file load cap still
  admits a 256 MiB image, which that ratio turned into a multi-gigabyte
  reservation that failed and aborted the load of a file that would otherwise
  convert. The reservation is capped at 64k events and the list grows on demand
  past that, as it already did whenever the estimate ran short.
- The debug log dropped records two ways. A record longer than the 1 KiB
  formatting buffer was discarded silently, and a write that failed was
  discarded silently, leaving the file as the only record of what the process
  did with no note that it had stopped. An oversized record now becomes a
  marker naming the failure and the format string, and a failing write is
  reported once on the console and leaves the handle in place. A log file whose
  length cannot be read is no longer appended to at all: records are written
  positionally from a known offset, so an offset of 0 overwrote the history
  that was already there and the run looked as if it had succeeded. That case
  now logs to the console only and says so.
- `AIL_load_sample_buffer` reported a rejected buffer as an ordinary failure. A
  whole-image load that failed returned -1 with `AIL_last_error` untouched, so a
  game checking the error saw a stale message or none. Both the ping-pong feed
  and the whole-image path now set `AIL_last_error` naming the buffer number and
  the reason.
- Resolving an event's step bytecode by name returned bytes owned by a soundbank
  that a concurrent `MilesReleaseSoundBank` could free under the caller still
  walking them, because the registry lock does not keep the bank alive past the
  lookup. `containerFindEventOwned` takes the reference under the same lock that
  resolves the name and hands back the bank to drop when the walk is done; the
  borrowing `containerFindEvent` stays for callers that already hold a reference.
- `openDigitalDriver` fell back to the shared redist path buffer when its private
  copy could not be allocated, and scanned from it, which is the race the copy
  existed to avoid. The snapshot is taken under the lock or not at all: a failed
  allocation now leaves the driver open with no plugin scan, and says so in the
  log. `openmiles.getRedistDirectoryCopy` is that snapshot for a caller that
  needs to hold the path.
- Both plugin scans held one path copy per plugin for the whole scan, because a
  `defer` in the loop body is scoped to the function, not the iteration. The body
  is scoped now, so a directory of N plugins holds one path at a time.
- `scripts/check_all_versions.sh` let the build's own chatter land on stdout
  between the rows of the machine-readable table it documents, and printed its
  unswept versions in whatever order bash's associative array happened to iterate
  them, so the report changed between runs. Build output goes to stderr and the
  unswept list is sorted by version.
- `scripts/check_exports.py` returned 2 for a reference DLL that could not be
  read, which is the same code a bad command line returns, so a broken reference
  read as a typo in the invocation. An unreadable or non-PE DLL is now 1, as the
  sibling gates report a check that could not run, and 2 stays a bad invocation.
- `openmiles.startup()` claimed the startup provider with an atomic load
  followed by a store, which is not one step. A game that called `AIL_startup`
  (or `AIL_quick_startup`) from a worker thread while its main thread did the
  same could have both calls read "no provider", build one each, and have the
  second store overwrite the first: the losing provider was unreachable from
  then on, so its interfaces and name stayed allocated for the life of the
  process while `AIL_shutdown` freed only the winner. The claim is made under a
  lock now, so the second call finds the published provider and returns.
  `openmiles.shutdown()` deliberately stays outside that lock: it joins the
  timer threads, and a timer callback is free to call `AIL_startup`, so holding
  the lock across the joins would deadlock that game.
- A plugin file whose name Windows resolves to a device rather than a file was
  scanned and loaded: `isSafePluginFilename` rejected `..`, `/` and `\` but
  accepted `NUL.asi`, `COM1.asi` and friends, which DOS and Windows resolve to
  the device, `decoder.asi:payload`, an NTFS named stream, and a name with a
  trailing dot or space, which the filesystem drops before storing it. Under
  Wine the game directory is a POSIX path, so such an entry is a real file that
  the scan lists and the loader then resolves to something else. The name check
  rejects all of them now.
- The ASI image was written under `%TEMP%` whatever the path length that made.
  `GetTempPathW` returns a directory of up to 259 units and the fixed file name
  adds more, and Windows opens a path over `MAX_PATH` only with the long-path
  opt-in, so a deep `%TEMP%` produced a path no create call could open and the
  provider failed to load. The temp directory is now used only while the
  composed path fits the platform's unit limit, and the game directory is the
  fallback, the same one a machine with no `TMPDIR` already got. The limit is
  measured in UTF-16 units, so a `%TEMP%` holding a non-ASCII character is not
  rejected for spending more bytes than it spends units.
- The 32-bit build that ships, `zig build -Dtarget=x86-windows`, did not
  compile: the per-provider interface handle counter was a `u64` assigned to a
  `usize` handle, which the x86 target cannot hold. The counter is pointer-sized
  now, and a counter that has run out of handles fails the registration instead
  of wrapping into a handle an earlier interface already had.
- `rib_register_interface` unwrapped a null interface on the error path, so a
  plugin that failed to register (a negative entry count, a null entry array, an
  OOM) crashed the host instead of being told 0. It returns 0, and
  `Provider.registerInterface` returns the interface it stored rather than an
  optional that is never null.
- Loading a sequence over a stopped one left it reporting `SEQ_STOPPED`; the
  load path cleared the playing, paused and done flags but not the stopped one.
  A reload now reports `SEQ_DONE`, as a fresh `init_sequence` does.
- The unregister callback a plugin is handed at `RIB_Main` did nothing:
  `rib_unregister_interface` discarded its handle, and `rib_register_interface`
  returned 0 or 1 rather than an interface handle, so a plugin that dropped an
  interface at shutdown left every one of its entries in the provider registry.
  `RIB_request_interface` and `AIL_ASI_provider_attribute` then resolved tokens
  for an interface the module had already torn down. `RIB_register_interface`
  now returns the handle of the interface it stored, and the callback removes
  exactly that interface. Handles come from a per-provider counter that never
  reuses a value, so a handle a plugin still holds cannot name a later
  registration. The host-side `RIB_unregister_interface(provider, name, ...)`
  export is unchanged.
- `docs/THREAT_MODEL.md`: the `path:line anchor` references had drifted off the
  lines they name, so `make check-threat-model` failed and took `make lint` and
  `make check` with it. The ASI temp-file controls now point at the entropy
  draw and the exclusive create as they are written today, and the
  plugin-scanning references at the current `loadApplicationProviders` and
  `loadAllAsi` call sites. The WAV write path, the sample loader and the mixer
  cap had drifted the same way; they now point at `AIL_WAV_file_write`,
  `createFile`, `max_mix_operations`, `Sample.loadFromFile`, `Sample.load` and
  the `root.max_file_load_bytes` check as they are written today.
- `make lint`: the gate ran `zig fmt --check` from whatever zig was on PATH,
  while `build` and `test` refused to run against anything but the version in
  `build.zig.zon`. A local format check now runs against the pinned toolchain
  too, so a green run means what CI's green run means.

### Breaking

- `Provider.init` takes only the allocator. It previously took a second
  `module: ?*anyopaque` argument and discarded it (`_ = module`), so a Zig
  caller passes one argument now instead of two. No `Provider` field changes,
  and the C export `RIB_alloc_provider_handle(module)` still takes the module
  pointer, so `mss32.dll`'s export table and every C consumer are unaffected.
  Both breaks in this release are Zig-only.
- `Provider.registerInterface` returns `!?*Interface`: the interface it
  stored, or null when the plugin's arguments were rejected. A Zig caller that
  discards the result needs an explicit `_ =`. The handle that comes with it is
  what the plugin's unregister callback takes, so this is how a caller reaches
  that path.

### Added

- `scripts/gen_sbom.py` checks each vendored header's license against the
  project's GPL-3.0-only grant instead of only recording it. Those headers are
  compiled into the shipped DLL, so a grant the project cannot redistribute
  under GPL is a compliance failure, and without the check it would reach the
  inventory looking like any other entry. `make check-sbom` fails on one.
- Fuzz coverage for the Miles event enqueue and the state it owns, in
  `src/fuzz_native_test.zig`: the fuzzer drives the shipped event constructor
  and then reads back the enqueued instances, the persisted count, and the cache
  bookkeeping, so a step that is accepted but not retained fails the run.

- `zig build test -Dsanitize`, `make sanitize`: the test suite with every C
  translation unit instrumented by the undefined-behaviour sanitizer. Zig's own
  safety checks are already on in the Debug build the plain suite uses; this
  adds the UB the bindings and the vendored `tsf.h` / `miniaudio.h` code can
  hit, which nothing in the tree looked for. `-Dsanitize` forces Debug, since
  the sanitizer reports against the safety checks and the debug info. CI runs
  it as its own step on the Linux leg, and `make check` includes it.

- C sources compile with the correctness and portability warning groups the
  tree already passes, on top of `-Wall -Wextra -Werror`: `-Wpedantic`,
  `-Wshadow`, `-Wstrict-prototypes`, `-Wold-style-definition`, `-Wvla`,
  `-Wformat=2` and `-Wwrite-strings`. Three counter-flags keep the vendored
  headers from failing the build, each for vendored code only: `tml.h` declares
  an anonymous union, `miniaudio.h` passes a format string through a parameter,
  and `tsf.h` computes member offsets from a null pointer.
- `make check-pins` fails when the C warning set in `scripts/check_header.py`
  drifts from `c_flags` in `build.zig`, so the header gate cannot compile
  `mss.h` under a weaker set than the one the build uses.
- `zig build` rejects a `-Dtest-filter` that names no test before it compiles
  anything, instead of running zero tests and exiting 0. The check used to live
  only in the `make test` recipe, so `zig build test -Dtest-filter=typo`
  reported a green run that had tested nothing.
- ruff's `BLE`, `PGH`, `SLF` and `T10` groups are selected in `ruff.toml`, so
  the gate scripts are checked for a swallowed `except`, a bare `# noqa` that
  silences every rule on the line, a reach into another object's private
  member, and a leftover breakpoint.
- ruff's `FLY` group is selected in `ruff.toml`, so a string join or an
  f-string with nothing to interpolate in it is caught as the runtime work it
  asks for on every call.
- `make check-pins` also fails when the C warning set in
  `scripts/check_examples.py` drifts from `c_flags` in `build.zig`, so a
  documentation snippet cannot compile under a weaker set than the build and
  the header gate use.
- `ruff.toml`'s `target-version` is `py310`, the floor the scripts actually
  need: `check_vendored.py` annotates a `NamedTuple` field as `str | None`,
  which a class body evaluates on import, so 3.9 raises `TypeError`. It read
  `py38`, so ruff was applying 3.8 rules to code that cannot run on 3.8.
  `make check-pins` fails when the interpreter running the gates is below the
  floor `ruff.toml` declares, which otherwise surfaces halfway through a gate
  as a `TypeError` with the sweep unrun.
- The file:line references in `docs/THREAT_MODEL.md` were stale: the functions
  and call sites they name had moved, so the controls the model reports as
  mitigated pointed at lines that no longer carry them. The anchors now resolve,
  which is what `make check-threat-model` asserts.
- `SBOM.cdx.json`: a CycloneDX inventory of the third-party code a release
  carries, generated by `scripts/gen_sbom.py` from `deps/README.md`,
  `deps/SHA256SUMS`, `scripts/requirements.txt`, and `build.zig.zon`, and
  shipped inside the release archive next to the attribution and digests.
  `make check-sbom` regenerates it and fails when the committed file no longer
  matches the tree, so a header swap or a pip bump cannot publish a stale
  inventory. Every component names the upstream package (`TinyMidiLoader`, not
  `tml.h`), which is what a CVE database matches on.
- One clock for the whole library (`openmiles.clock`). Every period, deadline,
  and elapsed counter now reads it, so a test or simulation can install a
  virtual one: `openmiles.useVirtualClock(0)` re-bases the elapsed counters,
  `openmiles.clock.advance(ns)` steps time, and `openmiles.sleep(d)` moves it
  instead of blocking. A `Timer` started under a virtual clock spawns no
  thread; `timer.tick()` fires one period at a time, so a run replays from its
  step sequence. `AIL_sleep` and `AIL_delay` follow the installed clock.
- File-fault injection at the library's only I/O seam (`fs_compat.fault`):
  a schedule can fail an open by path or cut a whole-file read short, which a
  real disk will not do on demand. Null in production.
- `mss.h` declares the file I/O surface: `AIL_file_error`, `AIL_file_read`,
  `AIL_file_size`, `AIL_file_write`, `AIL_file_type`, `AIL_file_type_named`,
  `AIL_set_file_callbacks` and `AIL_set_file_async_callbacks`, plus the
  `AIL_FILE_*` callback typedefs and the `SEEK_SET`/`SEEK_CUR`/`SEEK_END`
  constants the seek callback takes. A game that installs a VFS had no way to
  declare the calls it makes, and a file failure had no declaration for the
  only signal that reports it.
- `make check-header` now compares the `AILSOUNDINFO` field order in `mss.h`
  against `src/root.zig` for every `-Dmss-version`.
- `AIL_set_timer_divisor` for the legacy 8254 PIT timer rate.
- `openmiles.releaseAllChannels(owner)` drops every MIDI channel lock held by
  `owner` (`MidiDriver` and `Sequence` call it from their teardown). A lock
  outlived the handle that took it, so a game that closed a MIDI driver, or
  freed a sequence that had locked a channel, permanently spent one of the 15
  lockable channels until `AIL_lock_channel` answered -1 for the rest of the
  process.
- `AIL_last_error` and `AIL_file_error` hand back a raw pointer into a buffer any other thread may be rewriting. The writers are now serialized under `error_buf_mutex`, so two threads can no longer splice their messages together or leave one unterminated, but the pointer a caller holds is still into the live buffer and is not stable across a later `setLastError`.
- `make lint` runs yamllint over `.github/workflows`, with the rule set in
  `.yamllint` and the version pinned by `YAMLLINT_VERSION` the same way ruff
  is. `make check-pins` now fails when the Makefile and `ci.yml` disagree on
  it.
- ruff's `S` (flake8-bandit) group is selected in `ruff.toml`, so the gate
  scripts are checked for the insecure patterns bandit names, not only for
  style and correctness.
- CI runs the project's own `make lint` (zig fmt + ruff + shellcheck) and
  compiles C with warnings as errors.
- `ruff check` and `ruff format` over `scripts/`, so the lint gate's own
  scripts are linted; `ruff.toml` pins the rule set, including the ARG, ERA,
  FBT, ICN, and PYI groups.
- `make check-pins` (run by `make lint`) fails when the Zig and ruff versions
  named in the Makefile, `ci.yml`, and `build.zig.zon` disagree, and when a
  workflow that builds the tree stops taking its Zig from `build.zig.zon`.
- `make check-versions` (run by `make lint`) fails when a `-Dmss-version` value
  is not parity-swept, is not declared unswept with a reason, or is missing
  from the version set `scripts/check_header.py` resolves the header for.
  `scripts/check_all_versions.sh` prints the values it did not build.
- Fuzz targets for the event-step decoder, the XMIDI parser, the SoundBank
  loader, and the WAV container readers (`src/fuzz_native_test.zig`), the last
  two with size and count invariants checked after every input.
- Vendored dependency checksums are documented for `deps/`.
- `CONTRIBUTING.md`: pinned-tool setup, the edit-test loop, what a change is
  expected to carry, and how the vendored and generated files are checked.
- `scripts/requirements.txt` pins the one third-party Python package the
  gates need, `pefile`, which `scripts/check_exports.py` imports to read a
  reference DLL's export table. `make parity` checked for it up front and
  named the install command, and `CONTRIBUTING.md` documents it as the single
  exception to "nothing else is fetched": `make lint` and CI still need
  nothing beyond the standard library.
- The release archive and its checksum file, `*.zip` and `release/`, are
  ignored. `scripts/package_release.sh` writes both into the tree it runs in,
  and the release workflow publishes them, so a local run no longer leaves an
  artifact that can be committed by accident.
- The release workflow refuses a `workflow_dispatch` re-run of a tag that
  already has a release, so a retry after a failed run cannot republish over an
  archive a consumer has already fetched. A published version is republished
  only as a new version.

### Fixed

- A second `AIL_DLS_load_file` or `AIL_DLS_load_memory` of the source already
  loaded closed the bank the game was still holding and returned a second copy
  of it, so a retried load left one dangling handle per repeat. A load naming
  the bank already in place keeps it and returns that same handle, and the
  loads it took are counted: N loads of one bank need N unloads before it
  closes, so the state after load, load, unload, unload is the state one load
  and one unload left. A game that loaded a bank and then reloaded the same
  file and unloaded once no longer has a valid bank.
- `AIL_process_digital_audio` freed an exhausted source's decode buffer only
  when the source stayed in the stereo or mono partition. A mix call that
  outran the shortest source dropped it from the partition first, so its owned
  buffer was never freed and leaked on every such call.
- Reloading a sample leaked its reverb node: only `Sample.deinit` released it,
  so a game that gave a sample reverb and then reloaded the stream kept the
  delay node allocated and still wired to the engine, one per reload, for as
  long as it kept streaming. Every load path and `reset()` release it now, and
  the sound is rewired before it is uninitialised.
- `AIL_sequence_position` reported beat 1, measure 1 for the whole of a playing
  sequence unless the game had also registered a beat callback: the beat clock
  only advanced on the callback path. It now advances on its own, and resyncs to
  the derived position when one render buffer crosses more beats than the
  per-call budget allows, instead of leaving the clock permanently behind.
- `AIL_quick_load_mem` mounted the caller's buffer without copying it, so the
  handle read memory the app was free to reuse and `AIL_quick_copy` had nothing
  to duplicate: it returned a handle holding no audio at all, which then played
  silence and reported `QSTAT_LOADED` forever. The quick handle now owns a copy
  of the image, and `AIL_quick_copy` fails with `AIL_last_error` set rather than
  reporting success for a sample that holds no image.
- `make lint` failed on a clean checkout: 29 of the 109 `file:line anchor`
  references in `docs/THREAT_MODEL.md` pointed at a line the named anchor had
  moved off, so `check_threat_model_refs.py` (part of `make lint`, part of
  `make check`, and a CI step through both) reported them and exited 1. The
  anchors are re-pointed at the line each identifier now sits on; the model
  describes the same controls as before.
- Plugin discovery loaded providers in directory-read order, which the
  filesystem chooses and changes between machines and between runs, so
  `RIB_enumerate_providers` answered in an order no replay could reproduce and
  two installs of the same redist directory could hand a query to different
  providers. `openmiles.sortedPluginNames` now collects the plugin names first
  and sorts them, and both scans (`loadApplicationProviders` and
  `DigitalDriver.loadAllAsi`) load in that order.
- `make lint` was red on a clean tree: 32 `docs/THREAT_MODEL.md` `file:line`
  anchors in `src/root.zig`, `src/api/digital.zig`, `src/api/v8.zig` and
  `src/engine/soundbank.zig` named lines their anchors had moved off, and
  `zig fmt --check` rejected `src/root.zig`. Every mitigation the model claims
  was a claim nobody re-checked. All 103 references resolve again, and the
  anchors point at the line each symbol is defined on.
- `AIL_shutdown` tore the engine down on the first call, not the last. A game
  that calls `AIL_startup` twice and `AIL_shutdown` once per startup was left
  with no startup provider and no drivers, while the use count still reported
  one outstanding use, so the same call sequence ended in a different state
  depending on how many times startup had run. The count now gates the teardown
  and `openmiles.shutdown()` is reached only at zero; a repeated shutdown past
  zero stays harmless.
- `AIL_last_error` and `AIL_file_error` name a process-wide buffer that every
  entry point writes from whichever thread called, with no lock. Two writers
  could interleave and splice their messages, or leave one unterminated. The
  writes are serialized now; both accessors still hand back a pointer into the
  live buffer, so a caller that must keep the text copies it out.
- `AIL_set_redist_directory` returned a pointer into the library's live path
  buffer, which another thread's call rewrites under the reader. It returns a
  per-thread snapshot of the same string now, so the pointer is as stable as
  the SDK's own.
- `startAllTimers` / `stopAllTimers` held the global timer registry lock across
  a per-timer `start` / `stop`, and both join a timer thread whose callback is
  free to call `AIL_register_timer` and take that same lock: a timer that
  registered itself deadlocked the shutdown it was running on. Each snapshots
  the registry under the lock and works with it released.
- `releaseAllTimers` stopped and destroyed each timer outside the registry lock,
  so a snapshot taken by `startAllTimers` / `stopAllTimers` could be left
  holding a freed pointer. The unlink and the free happen under the lock, once
  the thread is joined.
- `Timer.deinit` released its state mutex between the stop and the join, so a
  concurrent `AIL_start_timer` could spawn a fresh run loop onto a struct that
  was about to be destroyed. It holds the mutex across the whole teardown, and a
  `deinit` called from inside the callback (the run loop's own thread, which
  cannot be joined and still reads the struct on the way out) hands the destroy
  to the run loop instead of freeing under it.
- A soundbank's reference drop and its unregister from the registry were two
  separate steps, so a concurrent open of the same file could find the bank,
  take a reference, and then have it torn down under it, and two concurrent
  closes could lose a decrement. The decrement, the last-reference test and the
  unregister are one step under the registry lock.
- Reloading a MIDI sequence freed the previous `tml` handle without holding the
  sequence state mutex, so the audio thread could still be walking the old
  message chain when it was freed. The swap of the handle and the fields
  rewritten from the new list now happen under that mutex; the parse stays
  outside it.
- `make lint` failed on a clean tree: two `src/root.zig` `else` clauses were
  wrapped across two lines, which `zig fmt` joins, so the first check a
  contributor runs reported a formatting violation with nothing changed on
  their side. Both are on one line now.
- `make lint` failed on a clean tree: 36 `docs/THREAT_MODEL.md` `file:line`
  anchors named lines their definitions had moved off, in `src/root.zig`,
  `src/api/digital.zig`, `src/engine/digital.zig` and
  `src/engine/soundbank.zig`, so the threat model read as claiming a mitigation
  at a place a reader would not find it. Every reference points at the line its
  anchor is on again, including the three that name a call site rather than a
  definition.
- `make lint` failed on a clean tree: eight `docs/THREAT_MODEL.md` `file:line`
  anchors in `src/engine/midi.zig` and `src/engine/digital.zig` named lines
  their definitions had moved off, so the threat model read as claiming a
  mitigation at a place a reader would not find it. The references point at the
  line each anchor is on again.
- `make check-header`, `check-versions`, `check-vendored`, `check-pins`, and
  `check-threat-model` ran their script as a program on a machine with neither
  `python3` nor `python`, so they failed with the shell's own `env: ... No such
  file or directory` and exit 127, naming neither the missing interpreter nor
  the target that needs it. They depend on a new `check-interpreter`
  preflight, which reports the same message the other preflights use.
- The tests in `tests/` are named in `CONTRIBUTING.md` as the place a change
  carries its tests, but nothing runs them, locally or in CI: the C harnesses
  `LoadLibrary` the built DLL and `native_rib_test` needs a `dlopen` the musl
  test binaries cannot do, so they are Windows-only and hand-run. The file
  says so, and says how to run them.
- A malformed line in `deps/SHA256SUMS` was printed and then ignored, so
  `make check-vendored` reported the finding and still exited 0 while claiming
  every vendored file matched. The line is a finding now, and the gate fails on
  it.
- `check_header.py` and `check_threat_model_refs.py` exited 2 when zig or
  `docs/THREAT_MODEL.md` was missing. 2 is the bad-invocation code; a check
  that could not run exits 1, as every other gate does.
- `check_threat_model_refs.py` sent its findings to stderr while the other
  gates report findings on stdout, so a script reading the report of a failing
  gate saw nothing.
- `scripts/check_all_versions.sh` called `python3` directly, where the
  Makefile and CONTRIBUTING both resolve `python3` or `python`; a host that
  names it `python` failed the parity sweep with no message.
- `make help` told the reader that every individual check target takes
  `--help`. `make check-header --help` is make's own help, prints it, and runs
  no check, so the help named a way to get usage that does not exist; it now
  names the script to run.
- `make lint` was red on a clean tree: every `docs/THREAT_MODEL.md`
  `file:line` reference into `src/root.zig`, `src/api/v8.zig` and
  `src/engine/event.zig` that had moved since it was written failed the anchor
  check. The anchors are the callback VFS, the whole-file read cap, the plugin
  scan, the two soundbank entry points and the event step decode, at the lines
  they are defined on.
- `make lint` failed on a clean tree: `ruff check` reported the fixed-argv
  `zig cc` call in `check_header.py` under the bandit rules, and every
  `docs/THREAT_MODEL.md` `file:line` reference whose line had moved since it
  was written failed the anchor check. The compiler call resolves `zig` through
  `shutil.which` and names the missing binary instead of raising, and the
  threat model references point at the line the anchor is on.
- Eight `docs/THREAT_MODEL.md` `file:line` references in `src/engine/midi.zig`
  and `src/engine/digital.zig` had drifted again, so `make lint` was red on a
  clean tree and the lint job of `.github/workflows/ci.yml` failed on every
  push. The anchors are the loop-stack fields and the three sample loaders at
  the lines they are defined on.
- `make cross` did not assert the pinned toolchain, so a stray `zig` on PATH
  produced the shipped `x86-windows` DLL with nothing comparing it against the
  references. It now runs `check-toolchain` first, like `build` and `test`.
- A `scripts/__pycache__/*.pyc` was committed, and nothing kept the interpreter
  from writing another next to the gates. Both are ignored now.
- `make test FILTER=<substring>` reported success when the substring matched no
  test name, so a typo read as a green run. A filter that matches nothing is
  now refused, naming the filter.
- `make help` did not list `check-yaml` or `check-parity-tools`.
- A soundfont load adopted the digital engine's sample rate unchecked, and the
  MIDI render loop computed its milliseconds-per-frame as `1000.0 / rate` with
  no guard. An engine with no playback device reports a rate of 0, so
  `time_ms` gained an infinity on the first buffer and every position read
  after it was INF, NaN, or saturated to the counter maximum. The rate is only
  adopted when it is non-zero, and the conversion is
  `MidiDriver.msPerFrame`, which reports 0 for a rate-less driver.
- The UTF-8 round-trip fuzz asked `utf8ByteSequenceLength` for the length of a
  code point, but that function reads a sequence's first byte, so a code point
  above U+FFFF reported 1 and the space check stopped protecting
  `utf8Encode`. The suite aborted on the first run that drew one.
- `docs/THREAT_MODEL.md` named file:line anchors that no longer resolved: 31
  references pointed at lines an edit had moved, so every mitigation it claims
  was a claim nobody re-checked. All 101 references resolve again, and
  `make check-threat-model` (in `make lint`) is what keeps them honest.
- A vendored header's origin was recorded as a version string alone, so
  `deps/SHA256SUMS` proved which bytes shipped without proving which upstream
  release they came from, and the update checklist in `deps/README.md` asked
  for a commit id no entry carried. Each vendored entry now names the commit
  it was fetched from (miniaudio `0.11.25`, TinySoundFont `tsf.h` and
  `tml.h`, each verified byte-for-byte against upstream), and
  `scripts/check_vendored.py` fails a vendored file whose entry names no
  commit and does not claim the file first-party.
- A vendored header's recorded version was never compared with the version the
  header states in its own bytes, and that recorded version is what
  `scripts/gen_sbom.py` writes into `SBOM.cdx.json`. A header upgraded without
  the `deps/README.md` entry would have put the superseded version in the
  inventory a vulnerability scanner matches against, so every advisory
  published for the release that actually shipped would miss. `check_vendored.py`
  reads the version out of each header now (miniaudio's
  `MA_VERSION_MAJOR/MINOR/REVISION`, the line 1 banner of the two
  TinySoundFont headers) and fails a mismatch, or a vendored header that states
  no version a check could read.
- `mss.h` declared the pre-8.0 `AILSOUNDINFO` (9 fields, 36 bytes) for every
  version, so a v8 or v9 build read `channel_mask` at +0x18 and `block_size` at
  +0x20 out of a 36-byte caller struct. `channel_mask` is now declared from
  8.0 on, and the x86 layout is pinned with `_Static_assert`.
- `DigitalDriver.init` dereferenced `pDevice.pContext` to name the audio backend
  after checking only `pDevice`. `ma_engine_init` succeeds with a null
  `pContext` on a machine with no output device, so the diagnostic line crashed
  the process on the one machine most likely to have no device.
- The ELF fixup walk read one dynamic entry past the mapped image whenever the
  entry count was odd, and applied a `DT_RELA` `r_offset` without checking it,
  so a crafted plugin image could have the loader write anywhere in the address
  space. The scan now stops on complete pairs, and a fixup slot outside the
  image or not 8-byte aligned fails the load.
- The ELF fixup bounded the program header table with a `u64` sum narrowed to
  `usize`, which in a ReleaseFast build is an unchecked truncation: a crafted
  `e_phoff` plus `e_phentsize * e_phnum` wrapping `u64` passed the bound and
  walked a table starting far outside the mapping. The sum is compared in `u64`
  now, so a wrapped table fails the load.
- `Timer.start` blocked on the state mutex, which the self-stop path joins: a
  callback that restarted its own timer deadlocked against the run loop it was
  running on. A restart over a live handle now retires the old loop first (and
  from inside that loop, resumes it rather than joining the current thread), and
  a concurrent start is dropped instead of queued behind the join.
- The timer run loop, the Redbook clock, and `AIL_delay` / `AIL_sleep` read
  `std.Io.Timestamp` and slept on the real clock directly, so their timing did
  not pass through the library's elapsed-time base. They read the central
  clock now.
- The test build failed to compile: `AIL_open_digital_driver` and
  `AIL_open_midi_driver` tests read and cleared the current-driver handle
  directly, which stopped compiling when the handle was made private. They go
  through `lastDigitalDriver` / `setLastDigitalDriver` and their MIDI
  counterparts.
- `zig fmt` clean again (`src/engine/midi.zig`), so `make lint` passes.
- A digital driver handle that could not enter the handle table is misread as a
  `Sample3D` by every 3D setter, which then writes a listener position through
  the wrong layout. The table was capped at eight drivers, so the ninth open
  produced exactly that: it now grows on demand, and an open that still cannot
  be tracked fails the call instead of publishing an untracked handle.
- UTF-8 destinations were sized in UTF-16 units, so a path carrying any
  character outside ASCII was reported as too long and dropped. Buffers are
  sized from `wide.utf8LenBound` (three bytes per unit) in the temp-path,
  ASI-unpack, and log paths.
- A `?` wildcard in a file glob matched one byte, so it could match half a
  multi-byte character and then fail on the rest. It matches one character.
- `Timer.setPeriodUs` accepted 0, which left the run loop with an empty sleep
  and fired the callback back to back on one core. The period is clamped to
  `Timer.min_period_us`, so a rate that truncates to 0 hz runs at the floor
  rather than spinning.
- The event-step decoder read past the end of the string when a version header
  ended at its type byte (`"9"`, `"9;"`). Found by the new fuzz target.
- Repeated opens no longer duplicate state: `AIL_open_digital_driver` records
  the driver it opened, so a second call returns that driver instead of
  building another miniaudio engine (and `AIL_shutdown` now reaches it), and a
  MIDI sequence asking for its implicit digital driver reuses the open one
  rather than leaking an engine per sequence. A plugin directory scanned twice
  (`RIB_load_application_providers` after startup, or `AIL_set_redist_directory`
  set to the same path twice) loads each module once, matched on its resolved
  path, and `RIB_unregister_interface` drops every registration made under the
  name instead of leaving a copy behind.
- `RIB_enumerate_interface` yields a provider's entries in registration order.
  It previously walked a hash map, so the order a game saw depended on the key
  bytes and the map's rehash history rather than on what the provider
  registered, and the `name` pointer it handed out was freed by the next
  registration that grew the map. Entry names now live in the interface and
  stay readable until the provider is freed.
- `Interface` and `Provider.init` leaked the interface name / provider name when
  the allocation that followed it failed.
- Sample and stream behaviour brought in line with the MSS SDK: state machines
  and callback ordering for `AIL_start_sample`, `AIL_stop_sample`,
  `AIL_end_sample`, `AIL_end_3D_sample`, `AIL_stream_status`,
  `AIL_stream_position`, `AIL_stream_loop_count`, and `AIL_service_stream`,
  including the documented null and error return values.
- 3D audio: velocity units for the listener update and `AIL_3D_sample_attribute`
  (negated Z), and round-tripping of position, velocity, orientation, cone,
  and distance attributes through the `S3D` struct instead of the backend
  handles.
- `AIL_init_sample` now resets level, reverb, filter, and occlusion state and
  clears `adpcm_block_size` on re-init, and `AIL_sample_granularity` reports
  the source format rather than the decoder's output.
- 3D sample velocity units and a soundbank offset overflow.
- Timer self-stop deadlock, unbounded event-instance growth, and an ASI
  temporary-file leak.
- The debug log is capped at 64 MiB per process instead of growing without
  limit.
- Bounds and overflow handling across the parsers and the audio surface: file
  header sniffing, ID3v2 and SMF meta lengths, XMIDI image extents, MP3
  sample rates, WAV parsing, and the stream ring size from the configured
  sample buffer count.
- Load failures that were previously swallowed are now reported, with the
  VFS handle leak and dangling filter pointer on the error path fixed. A
  mid-stream decoder error also reports zero frames, indistinguishable from a
  clean end of file, so `AIL_decompress_ADPCM` and the ADPCM source decode
  failed the load instead of handing back a silently short image, and an ASI
  stream reports a failed read or seek as a failure rather than as the end of
  the stream or a position it never reached.
- Repeated `AIL_stream_*Buffer` submits and a soundfont load that failed part
  way through left the stream in a state where a retry could not complete, so
  both are re-run safe now.
- Opening the same soundbank file twice registered two banks: a second copy of
  the metadata in the container, `LoadedBankCount` counting one file twice, and
  the second copy answering a name lookup the first already owned. One bank per
  file now: an open of a file already in the container returns the bank it holds
  and takes a reference, and each open needs its own close.
- Soundbank name resolution picked a hash-map winner rather than load order, and
  a bank that failed to load left its index entries allocated. Names resolve in
  load order and the indexes are freed on the failure path.
- MIDI and digital driver state shared with the audio thread (sequence status,
  3D handles, quick-sample slots, driver channels) was read and written without
  synchronization; those accesses are atomic and the last-driver handles are
  published with a release store.
- `openmiles.log` and mock plugin loading after Windows cross-builds.
- 26 `file:line` anchors in `docs/THREAT_MODEL.md` pointed at lines the named
  symbol had since moved off, so `make check-threat-model` (run by
  `make lint`, and by CI) failed on a clean tree and every mitigation claim
  the model makes was unresolvable. The anchors now name the line the
  referenced code is on.
- `scripts/check_all_versions.sh` built each `-Dmss-version` with whatever zig
  was on PATH, so a parity verdict could be produced by a compiler nobody
  audited. It refuses any version other than the one `build.zig.zon` declares,
  as `make check-toolchain` already does for the rest of the build.
- The release archive and its `SHA256SUMS` were built from two separate file
  lists, so the checksums could name an entry the archive did not contain (or
  miss one it did), and packaging the same inputs on two machines produced
  different bytes because the MS-DOS entry timestamps followed the host
  timezone. Both are written from the same entry list now, and the archive is
  byte-identical across hosts; the release workflow repackages under a different
  `TZ` and `LC_ALL` and compares.

### Changed

- `OPENMILES_DEBUG` accepts `yes`/`no` and `on`/`off` beside `1`/`0` and
  `true`/`false`, in any case, and a value outside that set is reported on
  stderr instead of silently meaning off. `OPENMILES_DEBUG=yes` previously
  disabled the very log it asked for, with no message. A `TMPDIR` that is
  empty, too long, or relative is reported the same way rather than quietly
  relocating the ASI image to the game directory. The README now has a
  *Configuration* section listing both variables, their values, and their
  defaults.
- The debug log's first line names the `-Dmss-version` the loaded DLL was built
  for. A game compiled against a different `OPENMILES_MSS_VERSION` than the DLL
  it loads had no way to see the mismatch: nothing in the image reports the
  version it was built as.
- The shipped `mss32.dll` is linked stripped. It no longer carries a CodeView
  directory, so the build directory cannot reach the artifact through the PDB
  GUID, and two builds of one commit at different paths produce the same bytes.
- `make parity` installs its per-version builds under `zig-out/parity` instead
  of overwriting the shipped `zig-out/bin/mss32.dll` with a Debug build of
  another release.
- Every release-archive entry is staged with mode 0644, so a build output's
  executable bit cannot reach the zip bytes.
- `scripts/requirements-dev.txt` is `scripts/requirements.txt`. Dependabot's
  pip ecosystem only discovers the plain name, so the one third-party package
  the project declares (`pefile`) had no update path at all; `.github/dependabot.yml`
  now watches `/scripts` for it alongside the GitHub Actions.
- Unknown-size sample loads go through bounded callbacks.
- MIDI sequence beat and millisecond conversions saturate instead of
  overflowing `i32`.
- The v9 bus limiter interpolates a 1024-entry `tanh` table, saturating above
  the input 8.0 where the shaped output has already reached 1.0 in `f32`, instead
  of calling `tanh` per sample above the knee. The per-label sound-cap eviction
  no longer scans the instance list on every insert.
- The test build no longer enables the debug log by default, so a `make test`
  run does not append engine trace to `openmiles.log` in the repository root
  or bury a failing test in it. `OPENMILES_DEBUG=1` turns it back on for a
  run; a Debug build of the library still logs by default.
- The `make` gates resolve the Python interpreter (`python3`, or `python` where
  that is the name on PATH) and run the `scripts/*.py` gates through it,
  instead of executing each one through its shebang, so they run on a host
  where the `python3` name does not exist.
- The temp ASI image falls back to the platform separator when no temp
  directory can be determined, instead of a literal `/`.

### Known gaps

- The v8/v9 event execution VM tracks sound instances (lifecycle, durations,
  label filtering, per-label caps) but does not yet route them through the
  mixer for audio output, so event-driven sounds are queryable but silent.
  See `docs/API_STATUS.md` for the per-function matrix.

[Unreleased]: https://github.com/maci0/openmiles/compare/v0.16.0...HEAD
[0.16.0]: https://github.com/maci0/openmiles/compare/v0.15.0...v0.16.0
[0.15.0]: https://github.com/maci0/openmiles/compare/v0.14.38...v0.15.0
[0.14.38]: https://github.com/maci0/openmiles/compare/v0.14.37...v0.14.38
[0.14.37]: https://github.com/maci0/openmiles/compare/v0.14.36...v0.14.37
[0.14.36]: https://github.com/maci0/openmiles/compare/v0.14.35...v0.14.36
[0.14.35]: https://github.com/maci0/openmiles/compare/v0.14.34...v0.14.35
[0.14.34]: https://github.com/maci0/openmiles/compare/v0.14.33...v0.14.34
[0.14.33]: https://github.com/maci0/openmiles/compare/v0.14.32...v0.14.33
[0.14.32]: https://github.com/maci0/openmiles/compare/v0.14.31...v0.14.32
[0.14.31]: https://github.com/maci0/openmiles/compare/v0.14.30...v0.14.31
[0.14.30]: https://github.com/maci0/openmiles/compare/v0.14.29...v0.14.30
[0.14.29]: https://github.com/maci0/openmiles/compare/v0.14.28...v0.14.29
[0.14.28]: https://github.com/maci0/openmiles/compare/v0.14.27...v0.14.28
[0.14.27]: https://github.com/maci0/openmiles/compare/v0.14.26...v0.14.27
[0.14.26]: https://github.com/maci0/openmiles/compare/v0.14.25...v0.14.26
[0.14.25]: https://github.com/maci0/openmiles/compare/v0.14.24...v0.14.25
[0.14.24]: https://github.com/maci0/openmiles/compare/v0.14.23...v0.14.24
[0.14.23]: https://github.com/maci0/openmiles/compare/v0.14.22...v0.14.23
[0.14.22]: https://github.com/maci0/openmiles/compare/v0.14.21...v0.14.22
[0.14.21]: https://github.com/maci0/openmiles/compare/v0.14.20...v0.14.21
[0.14.20]: https://github.com/maci0/openmiles/compare/v0.14.19...v0.14.20
[0.14.19]: https://github.com/maci0/openmiles/compare/v0.14.18...v0.14.19
[0.14.18]: https://github.com/maci0/openmiles/compare/v0.14.17...v0.14.18
[0.14.17]: https://github.com/maci0/openmiles/compare/v0.14.16...v0.14.17
[0.14.16]: https://github.com/maci0/openmiles/compare/v0.14.15...v0.14.16
[0.14.15]: https://github.com/maci0/openmiles/compare/v0.14.14...v0.14.15
[0.14.14]: https://github.com/maci0/openmiles/compare/v0.14.13...v0.14.14
[0.14.13]: https://github.com/maci0/openmiles/compare/v0.14.12...v0.14.13
[0.14.12]: https://github.com/maci0/openmiles/compare/v0.14.11...v0.14.12
[0.14.11]: https://github.com/maci0/openmiles/compare/v0.14.10...v0.14.11
[0.14.10]: https://github.com/maci0/openmiles/compare/v0.14.9...v0.14.10
[0.14.9]: https://github.com/maci0/openmiles/compare/v0.14.8...v0.14.9
[0.14.8]: https://github.com/maci0/openmiles/compare/v0.14.7...v0.14.8
[0.14.7]: https://github.com/maci0/openmiles/compare/v0.14.6...v0.14.7
[0.14.6]: https://github.com/maci0/openmiles/compare/v0.14.5...v0.14.6
[0.14.5]: https://github.com/maci0/openmiles/compare/v0.14.4...v0.14.5
[0.14.4]: https://github.com/maci0/openmiles/compare/v0.14.3...v0.14.4
[0.14.3]: https://github.com/maci0/openmiles/compare/v0.14.2...v0.14.3
[0.14.2]: https://github.com/maci0/openmiles/compare/v0.14.1...v0.14.2
[0.14.1]: https://github.com/maci0/openmiles/compare/v0.14.0...v0.14.1
[0.14.0]: https://github.com/maci0/openmiles/compare/v0.13.2...v0.14.0
[0.13.2]: https://github.com/maci0/openmiles/compare/v0.13.1...v0.13.2
[0.13.1]: https://github.com/maci0/openmiles/compare/v0.13.0...v0.13.1
[0.13.0]: https://github.com/maci0/openmiles/compare/v0.12.0...v0.13.0
[0.12.0]: https://github.com/maci0/openmiles/compare/v0.11.24...v0.12.0
[0.11.24]: https://github.com/maci0/openmiles/compare/v0.11.23...v0.11.24
[0.11.23]: https://github.com/maci0/openmiles/compare/v0.11.22...v0.11.23
[0.11.22]: https://github.com/maci0/openmiles/compare/v0.11.21...v0.11.22
[0.11.21]: https://github.com/maci0/openmiles/compare/v0.11.20...v0.11.21
[0.11.20]: https://github.com/maci0/openmiles/compare/v0.11.19...v0.11.20
[0.11.19]: https://github.com/maci0/openmiles/compare/v0.11.18...v0.11.19
[0.11.18]: https://github.com/maci0/openmiles/compare/v0.11.17...v0.11.18
[0.11.17]: https://github.com/maci0/openmiles/compare/v0.11.16...v0.11.17
[0.11.16]: https://github.com/maci0/openmiles/compare/v0.11.15...v0.11.16
[0.11.15]: https://github.com/maci0/openmiles/compare/v0.11.14...v0.11.15
[0.11.14]: https://github.com/maci0/openmiles/compare/v0.11.13...v0.11.14
[0.11.13]: https://github.com/maci0/openmiles/compare/v0.11.12...v0.11.13
[0.11.12]: https://github.com/maci0/openmiles/compare/v0.11.11...v0.11.12
[0.11.11]: https://github.com/maci0/openmiles/compare/v0.11.10...v0.11.11
[0.11.10]: https://github.com/maci0/openmiles/compare/v0.11.9...v0.11.10
[0.11.9]: https://github.com/maci0/openmiles/compare/v0.11.8...v0.11.9
[0.11.8]: https://github.com/maci0/openmiles/compare/v0.11.7...v0.11.8
[0.11.7]: https://github.com/maci0/openmiles/compare/v0.11.6...v0.11.7
[0.11.6]: https://github.com/maci0/openmiles/compare/v0.11.5...v0.11.6
[0.11.5]: https://github.com/maci0/openmiles/compare/v0.11.4...v0.11.5
[0.11.4]: https://github.com/maci0/openmiles/compare/v0.11.3...v0.11.4
[0.11.3]: https://github.com/maci0/openmiles/compare/v0.11.2...v0.11.3
[0.11.2]: https://github.com/maci0/openmiles/compare/v0.11.1...v0.11.2
[0.11.1]: https://github.com/maci0/openmiles/compare/v0.11.0...v0.11.1
[0.11.0]: https://github.com/maci0/openmiles/compare/v0.10.26...v0.11.0
[0.10.26]: https://github.com/maci0/openmiles/compare/v0.10.25...v0.10.26
[0.10.25]: https://github.com/maci0/openmiles/compare/v0.10.24...v0.10.25
[0.10.24]: https://github.com/maci0/openmiles/compare/v0.10.23...v0.10.24
[0.10.23]: https://github.com/maci0/openmiles/compare/v0.10.22...v0.10.23
[0.10.22]: https://github.com/maci0/openmiles/compare/v0.10.21...v0.10.22
[0.10.21]: https://github.com/maci0/openmiles/compare/v0.10.20...v0.10.21
[0.10.20]: https://github.com/maci0/openmiles/compare/v0.10.19...v0.10.20
[0.10.19]: https://github.com/maci0/openmiles/compare/v0.10.18...v0.10.19
[0.10.18]: https://github.com/maci0/openmiles/compare/v0.10.17...v0.10.18
[0.10.17]: https://github.com/maci0/openmiles/compare/v0.10.16...v0.10.17
[0.10.16]: https://github.com/maci0/openmiles/compare/v0.10.15...v0.10.16
[0.10.15]: https://github.com/maci0/openmiles/compare/v0.10.14...v0.10.15
[0.10.14]: https://github.com/maci0/openmiles/compare/v0.10.13...v0.10.14
[0.10.13]: https://github.com/maci0/openmiles/compare/v0.10.12...v0.10.13
[0.10.12]: https://github.com/maci0/openmiles/compare/v0.10.11...v0.10.12
[0.10.11]: https://github.com/maci0/openmiles/compare/v0.10.10...v0.10.11
[0.10.10]: https://github.com/maci0/openmiles/compare/v0.10.9...v0.10.10
[0.10.9]: https://github.com/maci0/openmiles/compare/v0.10.8...v0.10.9
[0.10.8]: https://github.com/maci0/openmiles/compare/v0.10.7...v0.10.8
[0.10.7]: https://github.com/maci0/openmiles/compare/v0.10.6...v0.10.7
[0.10.6]: https://github.com/maci0/openmiles/compare/v0.10.5...v0.10.6
[0.10.5]: https://github.com/maci0/openmiles/compare/v0.10.4...v0.10.5
[0.10.4]: https://github.com/maci0/openmiles/compare/v0.10.3...v0.10.4
[0.10.3]: https://github.com/maci0/openmiles/compare/v0.10.2...v0.10.3
[0.10.2]: https://github.com/maci0/openmiles/compare/v0.10.1...v0.10.2
[0.10.1]: https://github.com/maci0/openmiles/compare/v0.10.0...v0.10.1
[0.10.0]: https://github.com/maci0/openmiles/compare/v0.9.2...v0.10.0
[0.9.2]: https://github.com/maci0/openmiles/compare/v0.9.1...v0.9.2
[0.9.1]: https://github.com/maci0/openmiles/compare/v0.9.0...v0.9.1
[0.9.0]: https://github.com/maci0/openmiles/compare/v0.8.0...v0.9.0
[0.8.0]: https://github.com/maci0/openmiles/compare/v0.7.0...v0.8.0
[0.7.0]: https://github.com/maci0/openmiles/compare/v0.6.0...v0.7.0
[0.6.0]: https://github.com/maci0/openmiles/compare/v0.5.0...v0.6.0
[0.5.0]: https://github.com/maci0/openmiles/compare/v0.4.0...v0.5.0
[0.4.0]: https://github.com/maci0/openmiles/compare/v0.3.0...v0.4.0
[0.3.0]: https://github.com/maci0/openmiles/compare/v0.2.0...v0.3.0
[0.2.0]: https://github.com/maci0/openmiles/compare/v0.1.0...v0.2.0
[0.1.0]: https://github.com/maci0/openmiles/releases/tag/v0.1.0
