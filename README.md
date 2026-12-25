<a href="https://maci0.github.io/openmiles/">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/banner-dark.svg">
    <img src="docs/banner-light.svg" alt="OpenMiles. Your old game lost its sound. Drop in one DLL." width="100%">
  </picture>
</a>

**OpenMiles is an open-source replacement for `mss32.dll`, the Miles Sound
System (MSS) library that older Windows games load to play sound.** Swap the
file and the game plays through a current audio stack, on Windows or under
[Wine](https://www.winehq.org/).

[![CI](https://img.shields.io/github/actions/workflow/status/maci0/openmiles/ci.yml?branch=main&style=flat-square&label=CI&labelColor=121314)](https://github.com/maci0/openmiles/actions)
[![Release](https://img.shields.io/github/v/release/maci0/openmiles?style=flat-square&label=release&labelColor=121314&color=f4411f)](https://github.com/maci0/openmiles/releases/latest)
[![License: GPL-2.0-or-later](https://img.shields.io/badge/license-GPL--2.0--or--later-f4411f?style=flat-square&labelColor=121314)](LICENSE)
[![Built with Zig](https://img.shields.io/badge/built%20with-Zig%200.17.1-f4411f?style=flat-square&labelColor=121314)](https://ziglang.org)

[Website](https://maci0.github.io/openmiles/) |
[State machine atlas](https://maci0.github.io/openmiles/atlas/) |
[Download](https://github.com/maci0/openmiles/releases/latest) |
[Changelog](CHANGELOG.md)

## Drop it in

1. Download `openmiles-<tag>-win32.zip` from the
   [latest release](https://github.com/maci0/openmiles/releases/latest) and
   unpack it.
2. Back up the original `mss32.dll` (or `MSS32.DLL`) in the game directory.
3. Copy the new `mss32.dll` there. On a case-sensitive filesystem, copy it as
   both `mss32.dll` and `MSS32.DLL`.
4. Run the game, natively on Windows or through Wine on Linux and macOS.

The zip holds the MSS 9 build. Miles removed exports and changed argument
counts between releases, so a game made for another version can fail to load it
and needs [the build for that version](#targeting-an-mss-version). The version
string of the original DLL says which one that is.

Still silent? [Turn on the debug log](#debug-logging) and read
[what does not work](#what-does-not-work).

## What works

- **Digital audio**: sample playback, streaming, volume/pan/pitch/loop control.
  MP3, WAV and FLAC decoders are built in; the original MSS lacks FLAC.
- **MIDI and XMIDI**: real-time synthesis via SF2 soundfonts, tempo control,
  beat callbacks, XMIDI loop/branch support.
- **3D positional audio**: distance attenuation, Doppler, cones,
  obstruction/occlusion.
- **Codec plugins**: external `.asi` plugins load as fallback behind the
  built-in decoders. RIB provider enumeration and interface registration are
  complete.
- **Filters and reverb**: real-time low-pass filtering via miniaudio DSP nodes,
  per-sample delay-based reverb.
- **Timers**: background timer threads with configurable frequency.
- **Quick API**: high-level one-call playback.
- **Events (v8/v9)**: byte-faithful event-text codec (`AIL_create_event` /
  `AIL_next_event_step`, all step types) plus the v9 `Miles*` API: variables,
  event enqueue, and a sound-instance lifecycle (durations, label filtering,
  per-label caps, state reporting).
- **Soundbanks (v8/v9)**: loads the `BANK`-format soundbank into a global
  container, enumerates event/sound/preset/environment assets, resolves event
  bytecode and sound info/duration by name.
- **Volume curve**: `(v/127)^(10/6)` attenuation matching the original MSS
  ~60dB dynamic range (linear `v/127` before MSS 6.5).
- **The same stdcall ABI**: v3–v9 export tables diff to zero missing against
  the reference DLLs; the Zig unit and fuzz suites reach every exported
  function.

### Tested games

| Game | Status |
|------|--------|
| Europa 1400: The Guild (Gold Edition) | Working: MP3 streaming, WAV SFX, multiple drivers |

## What does not work

- **Event-driven sounds are silent.** v8/v9 events are parsed, tracked and
  queryable, but their instances are not routed to the mixer yet. The blocker
  is the soundbank's embedded-audio data format.
- **CD audio is silent.** The Redbook API emulates a drive, so games proceed,
  but nothing plays.
- **Ogg Vorbis needs a plugin.** No Vorbis decoder is compiled in; a game's
  own `Mssogg.asi` supplements it for samples, but never takes over
  `AIL_open_stream`, so streamed Ogg files stay silent.
- **v3 and v4 builds load no plugins.** RIB first ships in 5.0.
- **Filtering is low-pass only.**
- **Some calls are stand-ins.** Per-object processor callbacks are stored but
  not invoked, `AIL_auto_service_stream` is a no-op, and some Windows and
  hardware-specific core APIs are no-ops.
- **MSS 6.0 and 6.6 are unverified** against an original DLL. No reference
  binary for either is committed.
- **No native macOS library.** On macOS the game runs under Wine.

[API coverage](#api-coverage) has the status per area,
[docs/API_STATUS.md](docs/API_STATUS.md) per function.

## Targeting an MSS version

<a href="https://maci0.github.io/openmiles/"><img src="docs/banner-sleeves.svg" alt="Eight record sleeves, one for each swept release with its export count: MSS 3 (164), 4 (209), 5 (285), 6.1 (350), 6.5 (361), 7 (329), 8 (306) and 9 (391)." width="100%"></a>

One DLL cannot stand in for every Miles release, so the version is a build
option:

```bash
zig build -Dtarget=x86-windows -Doptimize=ReleaseFast -Dmss-version=5
```

`-Dmss-version=<3|4|5|6|6.0|6.1|6.5|6.6|7|8|9>` (default `9`) selects which Miles
release the export table mimics. `6` and `6.6` are the same build (both encode
66); the other values are distinct. Each swept value reproduces that
version's reference `mss32.dll` export table with **zero missing decorated
exports** (`6`, `6.0`, and `6.6` are unswept, see below),
including per-version ABI quirks (functions whose stdcall arity changed
across releases, for example `init_sample` `@4→@12→@8`, the v5 5-arg 3D-distance
variants, the v7-only DSP-stage API, and the v8 vs v9 `Miles*` event-API
arities).

| Version | Adds | Missing vs ref |
|---------|------|---------------|
| 3 | Core, Digital, Sample, Streaming, MIDI, Redbook, Timer | 0 |
| 4 | DLS API, millisecond positions, ADPCM, WAV and file-type probes, MIDI→XMI | 0 |
| 5 | RIB/ASI plugin system + ASI compression, 3D audio | 0 |
| 6.1 | Filter API maturity, Input API | 0 |
| 6.5 | Low-pass cutoff controls, per-stream level and exclusion calls | 0 |
| 7 | Unified 2D/3D sample API, master/speaker reverb, DSP stages | 0 |
| 8 | Event system, soundbanks, channel levels, in-memory I/O | 0 |
| 9 | `Miles*` event/variable API, environment presets, 64-bit counters | 0 |

"Missing vs ref" counts decorated stdcall names in the reference `mss32.dll`
that the build does not export. `scripts/check_all_versions.sh` measures it per
major version by diffing decorated names parsed from the PE tables against the
reference DLLs it lists (3.6a, 4.0g, 5.0b, 6.1d, 6.5h, 7.0k, 8.0e, 9.1d). Those
are proprietary Miles binaries, not committed; drop them under `references/` to
run the sweep. Its verdict, not this table, is the parity claim: 0 missing and
0 decoration mismatch for every version it covers.

`6`/`6.6` (66) and `6.0` (60) have no reference DLL in the sweep: 66 carries the
6.5/6.6 sub-line surface, which neither the 6.1d nor the 6.5h reference covers,
and no 6.0 or 6.6 binary is committed. `scripts/check_header.py` still checks
`src/mss.h` against the export table for both, and `scripts/check_versions.py`
lists `6`, `6.0`, and `6.6` as unswept.

Each build is a *superset* of its reference: every name the real DLL exports
(0 missing) plus a small set of harmless cross-era extras, so the export count
exceeds the reference count; the faithfulness metric is the zero-missing diff.

The v7 unified audio API runs on the engine (3D on the normal `HSAMPLE`,
master/sample reverb, low-pass). The v8/v9 **event system** is byte-faithful
(text constructor + decoder for every step type), the **soundbank** loader reads
real `BANK` files into a global container, and the **event execution VM** parses
enqueued events into tracked sound instances with a full PENDING→PLAYING→COMPLETE
lifecycle (durations resolved from the bank, label-query filtering, per-label
concurrent caps, event-length, cache/persist accounting). The remaining gap is
routing those instances through the miniaudio mixer for audio output (blocked
on the bank's embedded-audio data format); until then event-driven sounds are
tracked and queryable but silent.

The `.asi` plugin ABI (`RIB_INTERFACE_ENTRY` layout + ASI/RIB callback
signatures) is stable across MSS v5–v9 (RIB first ships in 5.0), so a plugin
built for any of those releases loads into any v5+ build. v3 and v4 builds
load no plugins.

## API coverage

The default v9 DLL exports **393** functions from the v3–v9 API.
As in the reference DLLs, `waveOut` ends at 6.6 and `midiOut` at 7.0, so
neither appears here. No build exports `DIG_`/`MDI_` aliases. Zig unit and
fuzz suites reach every export. Of the harnesses in `tests/`, CI runs only
`native_rib_test` via `make harnesses` and skips the four Windows C harnesses.
[CONTRIBUTING.md](CONTRIBUTING.md) covers running those.

See the per-function matrix and the *Behavioural fidelity audit* (getter
round-trips, null/error sentinels, init defaults and sample/stream
lifecycle against MSS SDK `wavefile.cpp`/`m3d.cpp`/`mssstrm.cpp`) in
[docs/API_STATUS.md](docs/API_STATUS.md).

| Category | Status |
|----------|--------|
| Core System | Mostly implemented (some Windows/hardware-specific APIs are no-ops) |
| Digital Audio (Samples & Streams) | Playback fully implemented; the per-object processor callbacks are stored but not invoked, `AIL_auto_service_stream` is a no-op, and `AIL_minimum_sample_buffer_size` approximates the SDK hardware-derived size |
| MIDI / XMIDI | Core playback fully implemented; DLS/SF2 loaded via TinySoundFont |
| 3D Positional Audio | Fully implemented |
| RIB / ASI Plugin System | Fully implemented |
| Filter API | Low-pass filter implemented |
| Timer API | Fully implemented |
| Quick API | Fully implemented |
| Event System (v8/v9) | Byte-faithful text codec; execution VM tracks sound instances (lifecycle, durations, label filtering/caps, state counts); audio output not yet wired |
| SoundBank (v8/v9) | `BANK` loader + global container: asset enumeration, event-bytecode + sound-info/duration lookup |
| Redbook (CD) API | Emulated (no audio; games proceed gracefully) |

## Architecture

OpenMiles is a clean-room reimplementation in [Zig](https://ziglang.org/). It
replaces the proprietary MSS audio stack with
[miniaudio](https://miniaud.io/) for output,
[TinySoundFont](https://github.com/schellingb/TinySoundFont) for MIDI
synthesis, and native MP3 and WAV decoders in place of MSS's proprietary ASI
plugins, plus FLAC.

```mermaid
graph TD
    Game["Game (.exe)"] --> DLL["mss32.dll (OpenMiles)"]

    subgraph OpenMiles
        DLL --> API["src/api/<br/>C ABI exports (stdcall)"]
        DLL --> Engine["src/engine/<br/>Zig engine layer<br/>Sample, Sequence, DigitalDriver, Filter"]
        DLL --> RIB["src/rib/<br/>RIB provider system"]
        DLL --> Utils["src/utils/<br/>Logging, filesystem compat"]
        DLL --> Bindings["src/bindings/<br/>C implementations<br/>(AIL_debug_printf, AIL_sprintf,<br/>AIL_mem_printf)"]
    end

    Engine --> MA["miniaudio.h<br/>Audio output, decoding, mixing, 3D"]
    Engine --> TSF["tsf.h<br/>SoundFont (SF2) synthesis"]
    Engine --> TML["tml.h<br/>MIDI file parsing"]

    MA --> Backend["WASAPI / PulseAudio / CoreAudio"]
```

## Configuration

Runtime configuration uses no config file and five process environment
variables in total: `OPENMILES_DEBUG`, `OPENMILES_LOG_PATH`, and `TMPDIR` on
all platforms, plus `TMP` and `TEMP` on Windows through platform
temp-directory resolution. Other environment variables have no effect.

| Variable | Values | Default | Effect |
|----------|--------|---------|--------|
| `OPENMILES_DEBUG` | `1`/`0`, `true`/`false`, `yes`/`no`, `on`/`off`, any case, surrounding whitespace ignored | logging on in a Debug build, off otherwise | Verbose trace to the debug log and to the debugger, capped at 64 MiB |
| `OPENMILES_LOG_PATH` | a file path, absolute or relative to the current directory, at most 1023 bytes, surrounding whitespace ignored; a device name (`NUL`, `CON`, `/dev/null`) is refused | `openmiles.log` in the current directory | Where the debug log is written, owner-only where the platform supports it; an existing symlink or non-regular file at the path is refused and logging stays console-only |
| `TMPDIR` | an absolute directory path of at most 778 bytes | unused on Windows, `/tmp` on other systems | Where the in-memory ASI plugin image is unpacked before it is loaded |
| `TMP`, then `TEMP` (Windows only) | a directory path, at most 259 UTF-16 units | the user profile directory | The same directory on Windows, through `GetTempPathW`; a `%TEMP%` too long to hold the image name is reported and the image goes to the game directory |

Windows ignores `TMPDIR`; other platforms ignore `TMP`/`TEMP`. On Windows
`GetTempPathW` chooses the first usable of `TMP`, `TEMP`, and the user profile
directory. Precedence: a valid exported value wins; an invalid exported value
is reported on stderr and leaves the default in place; unset uses the default.

An `OPENMILES_DEBUG` value outside that set (including an empty one) is
reported on stderr and leaves the default in place, rather than silently
meaning off; the resolved-configuration line below is still printed, so the
default that stayed in place is visible beside the refusal. A rejected
`TMPDIR` is reported only on the first open that consults it; later opens in
the same process fall back silently. A `TMPDIR` that is empty, too long, or not absolute is reported the
same way and the image goes to the game directory instead; surrounding
whitespace in `TMPDIR` and `OPENMILES_LOG_PATH` is trimmed first, as for
`OPENMILES_DEBUG`, so padding does not make an absolute path read as
relative or name a different file. An accepted
temporary directory that proves unusable (the platform resolves none, it leaves
no room for the image name under the path limit, or the image cannot be
written there) is also reported on stderr: each case ends with the image
unpacked into the game directory, and an operator whose `TMPDIR` is wrong
would otherwise never learn why. An unset `TMPDIR` on other platforms uses
`/tmp` silently. On Windows the report names the cause it
found, distinguishing a `%TEMP%` that does not fit `MAX_PATH`, one that will
not convert to a path this build can use, and no temporary directory at all.

`-Dmss-version` and `-Doptimize` are build-time options (`zig build --help`),
not runtime configuration: the shipped DLL is the same build everywhere, and
selecting a version requires a rebuild.

### Debug logging

```bash
OPENMILES_DEBUG=1 wine YourGame.exe
OPENMILES_DEBUG=1 OPENMILES_LOG_PATH=/tmp/openmiles.log wine YourGame.exe
```

Under Wine the path is a Unix path. Native Windows has no `/tmp`; name an
existing directory, for example `set OPENMILES_LOG_PATH=C:\Games\openmiles.log` in
`cmd`, or `$env:OPENMILES_LOG_PATH = 'C:\Games\openmiles.log'` in PowerShell.

The first log line reports whether `OPENMILES_DEBUG` or the build default
set logging, the resolved log path, and the loaded DLL's `-Dmss-version`.
The path is named as appended to only when the run opened it (logging on);
otherwise it is named as the file that would be appended to. Compare
that version with the `OPENMILES_MSS_VERSION` define the game was
compiled with to spot a mismatch.
Exporting `OPENMILES_DEBUG` or `OPENMILES_LOG_PATH` also prints that line to
stderr once, even when logging is off and there is no log file.

Every record opens with a fixed-width UTC timestamp, so a log can be sorted by
time and a window cut out of a capped one:

```text
2026-09-28T08:27:37.123Z openmiles: debug log on, enabled by OPENMILES_DEBUG ...
2026-09-28T08:27:37.140Z AIL_startup
```

The stamp is UTC, marked by the `Z`, because the library reads no time zone. A
record whose message exceeds the per-record budget is replaced by a marker
naming the format string that produced it, and keeps its stamp.

## Calling it from your own code

### Linking the C API

An unmodified game ships its own `mss.h` and needs none of this. For new code
calling the API, `mss.h` declares the core surface: `zig build` installs it at
`zig-out/include/mss.h`, and a release archive carries it next to `mss32.dll`,
so `-Izig-out/include` (or the unpack directory) is the only include path
needed. Set `OPENMILES_MSS_VERSION` to the build you linked (default `90`, what
`zig build` produces); the header declares only what that build exports, so a
mismatched version fails at compile time instead of link time. Valid values
are 30, 40, 50, 60, 61, 65, 66, 70, 80, and 90 (`major*10+minor`); any other is
rejected by `#error` rather than read as "at least this version", which would
silently select a declaration set no release has.

A complete program that plays one second of a tone. It builds the sound image
in memory, so it needs no asset on disk, and every call that can fail reports
through `AIL_last_error()`. Compile with the header on the include path and
link against the import library `zig build` emits next to the DLL,
`zig-out/lib/mss32.lib` (`-lm` for `sin`, or replace the sine with your own
table). That library carries the MSVC stdcall decoration (`__AIL_startup@0`),
so a `clang-cl` or MSVC caller resolves the DLL's names; a MinGW
(`zig cc -target x86-windows-gnu`) caller asks for `_AIL_startup@0`, does not
match, and instead resolves each entry point at runtime with `GetProcAddress`, as
the harnesses in `tests/` do (`tests/test_utils.h` loads both spellings).

<details>
<summary>A complete program that plays one second of a 440 Hz tone</summary>

```c
#define OPENMILES_MSS_VERSION 90
#include "mss.h"
#include <stdio.h>
#include <math.h>
#include <string.h>

/* One second of a 440 Hz sine, held as a mono 16-bit 44100 Hz WAV in memory.
 * AIL_set_sample_file reads its header out of the image, so a real game passes
 * the bytes it unpacked from its own archive and the call is the same. */
static unsigned char tone[44 + 44100 * 2];

static void put_u32(unsigned char *p, unsigned int v)
{
    p[0] = (unsigned char)(v & 0xFFu);
    p[1] = (unsigned char)((v >> 8) & 0xFFu);
    p[2] = (unsigned char)((v >> 16) & 0xFFu);
    p[3] = (unsigned char)((v >> 24) & 0xFFu);
}

static void put_u16(unsigned char *p, unsigned int v)
{
    p[0] = (unsigned char)(v & 0xFFu);
    p[1] = (unsigned char)((v >> 8) & 0xFFu);
}

static void build_tone(void)
{
    const unsigned int rate = 44100;
    const unsigned int frames = rate;
    unsigned int i;
    unsigned char *pcm = tone + 44;

    memcpy(tone, "RIFF", 4);
    put_u32(tone + 4, 36 + frames * 2);
    memcpy(tone + 8, "WAVEfmt ", 8);
    put_u32(tone + 16, 16);            /* fmt chunk size */
    put_u16(tone + 20, 1);             /* PCM */
    put_u16(tone + 22, 1);             /* mono */
    put_u32(tone + 24, rate);
    put_u32(tone + 28, rate * 2);      /* bytes per second */
    put_u16(tone + 32, 2);             /* block align */
    put_u16(tone + 34, 16);            /* bits per sample */
    memcpy(tone + 36, "data", 4);
    put_u32(tone + 40, frames * 2);

    for (i = 0; i < frames; ++i) {
        double phase = 2.0 * 3.14159265358979 * 440.0 * (double)i / (double)rate;
        int sample = (int)(12000.0 * sin(phase));
        put_u16(pcm + i * 2, (unsigned int)(short)sample);
    }
}

int main(void)
{
    HDIGDRIVER dig;
    HSAMPLE S;

    build_tone();
    if (!AIL_startup()) {
        fprintf(stderr, "AIL_startup failed: %s\n", AIL_last_error());
        return 1;
    }

    dig = AIL_open_digital_driver(44100, 16, 2, 0);
    if (dig == NULL) {
        fprintf(stderr, "AIL_open_digital_driver failed: %s\n", AIL_last_error());
        AIL_shutdown();
        return 1;
    }

    S = AIL_allocate_sample_handle(dig);
    if (S == NULL) {
        fprintf(stderr, "AIL_allocate_sample_handle failed: %s\n", AIL_last_error());
        AIL_close_digital_driver(dig);
        AIL_shutdown();
        return 1;
    }

    /* AIL_set_sample_file returns 0 on failure, and AIL_last_error() names the
     * reason; the handle stays allocated either way. */
    if (AIL_set_sample_file(S, tone, 0) == 0) {
        fprintf(stderr, "AIL_set_sample_file failed: %s\n", AIL_last_error());
        AIL_release_sample_handle(S);
        AIL_close_digital_driver(dig);
        AIL_shutdown();
        return 1;
    }

    AIL_start_sample(S);
    while ((AIL_sample_status(S) & SMP_PLAYING) != 0) {
        AIL_serve();
    }
    AIL_release_sample_handle(S);
    AIL_close_digital_driver(dig);
    AIL_shutdown();
    return 0;
}
```

`AIL_serve` is the only thing that advances the mixer; the loop above is the
shortest form that terminates. A real game calls it once per frame from its own
loop instead, because a tight `while` keeps a core busy for as long as the
sound plays.

</details>

The header covers playback, streaming, 3D, RIB, filters, the timers, the
v6.5+ unified level/pan/reverb/low-pass and v7+ 3D calls on `HSAMPLE`,
double-buffered streaming for an asset the game holds in its own archive
(`AIL_load_sample_buffer`, `AIL_sample_buffer_available` on 8.0 and later, and
`AIL_set_sample_buffer_count` for a ring deeper than two), file I/O
(`AIL_file_read`, `AIL_file_size`, `AIL_file_type`, which returns one of the
`AILFILETYPE_*` constants, and `AIL_set_file_callbacks` to route file access
through the game's own VFS), and the `Miles*` event-system and SoundBank API a
v8 or v9 build exports (`MilesStartupEventSystem`, `MilesAddSoundBank`,
`MilesEnqueueEvent`, `MilesEnumerateSoundInstances`, and the rest, with the
`MSS_FIRST` walk convention and the `MILESEVENTSOUNDSTATUS_*` and
`MILESEVENT_ENQUEUE_*` constants). Two groups are declared only for the builds
that export them, so a version-gated `#include` alone does not tell you they
are there: the XMIDI/sequence pair only for 6.1 to 7.0 (from 8.0 on, use the
`Miles*` event API), and the Quick API and the redbook pair only below 7.1.
Not declared: the v7 DSP-stage, the `AIL_add_*_event_step` event-text
builders, the v9 bus calls (`AIL_allocate_bus`, `AIL_set_sample_bus`, and
the other `AIL_bus_*` names), and the legacy `midiOut`/`DLS` spellings. See
[docs/API_STATUS.md](docs/API_STATUS.md) for the full list, and
add your own declaration from the export table in `src/main.zig` if you need
one, including `AIL_create_event` and the step builders `MilesEnqueueEvent`
takes its event text from, which the event section of `docs/API_STATUS.md`
lists beside the `Miles*` calls they feed.

<details>
<summary>Preference slots, and how the header is checked</summary>

`AIL_get_preference` and `AIL_set_preference` take a slot number; the header
names the slots as `DIG_*`, `MDI_*` and `AIL_*` constants. The names are
version-specific: MSS 9.0 renumbered the table, so the header defines one number
per name for the build's `OPENMILES_MSS_VERSION`, and `scripts/check_header.py`
holds that against the engine's table. The engine stores any slot index below
the table length, so a slot this build does not name round-trips through
`AIL_set_preference` and `AIL_get_preference` like any other; only an index
past the last slot is dropped and logged.

`make check-header` re-checks every declaration in `mss.h` against that export
table, and the `AILSOUNDINFO` layout against `src/root.zig`, for all ten
distinct version encodings, and compiles the header once per encoding with
`build.zig`'s C warning set (`-Wall -Wextra -Werror` plus the pedantic, shadow,
prototype, VLA, format, write-strings, enum-conversion, init-self,
redundant-declaration, nested-extern, pointer-arithmetic and signed-overflow
groups), so a declaration that only parses is caught here, not in your build.
It runs in `make lint` with `make check-examples`, which compiles every `c`
snippet in this file and in `docs/` against the header at the
`OPENMILES_MSS_VERSION` each names, so the example above cannot drift from the
surface it documents. Header constants are outside what that script sees, so
`src/header_test.zig` reads the `AILFILETYPE_*` block out of `mss.h` and drives
each name through the real classifier: a constant the engine renumbers, or one
added to the header without a fixture, fails the test build.

</details>

### Using the Zig module

The package is fetchable as a Zig dependency exposing the library's Zig API:
the same `openmiles` module the tests import, so a Zig program can call the
engine directly instead of through the C ABI. `zig build -Dmss-version` shapes
only the DLL's export table; the module is the same whatever version the
dependency is configured for, and `openmiles.mss_version` reads back the
configured encoding, so code can branch on it.

```zig
// build.zig
const openmiles_dep = b.dependency("openmiles", .{ .mss_version = 9 });
exe.root_module.addImport("openmiles", openmiles_dep.module("openmiles"));
```

`b.dependency` maps struct fields to `-D` options. Its `mss_version` field
aliases `mss-version` because the field name cannot contain a hyphen. Add the
dependency to `build.zig.zon` with `zig fetch --save=openmiles <url>` or a
`.path` entry for a local checkout.

## Building

Requires [Zig 0.17.1](https://ziglang.org/download/), declared once as
`.minimum_zig_version` in `build.zig.zon`. The Makefile, CI, the release
workflow, and `build.zig` read it from there and refuse any other Zig,
including on the raw `zig build` commands below.

```bash
# Native build (Linux/Windows -- for tests); installs the library and mss.h
# (plus lib/mss32.lib on Windows). `zig build harnesses -Doptimize=ReleaseFast`
# compiles the four C harnesses and native_rib_test in the shipped mode (into
# the cache, installing nothing; plain `zig build harnesses` there means
# Debug, which `make compile-all` already covers);
# only `zig build install-harness -Doptimize=ReleaseFast` installs anything,
# and it installs native_rib_test plus plugins/mock.asi (and
# test_media/ when present).
zig build -Doptimize=ReleaseFast
zig build test --summary all

# Cross-compile for Windows (game deployment)
zig build -Dtarget=x86-windows -Doptimize=ReleaseFast

# Target a specific MSS version's API surface (ABI-shape the export table)
zig build -Dtarget=x86-windows -Doptimize=ReleaseFast -Dmss-version=5
```

The output DLL is at `zig-out/bin/mss32.dll`; continue from step 2 of
[Drop it in](#drop-it-in).

Contributor setup, the edit-test loop, and what a change carries are in
[CONTRIBUTING.md](CONTRIBUTING.md).

### Checks before a push

`make help` lists targets, including `make test` and `make lint`.
Only `make test-shipped` exercises the shipped `ReleaseFast` mode.
`make test-v4` runs the suite at the pre-5.0 surface (`-Dmss-version=4`),
as CI's own step does.
`make test-baseline` runs the vendored PCM conversion tests at the shipped
ISA level (Zig baseline for x86-windows: SSE2, no AVX/FMA).
Only `make sanitize` (`zig build test -Dsanitize`) checks C undefined
behaviour in the bindings and vendored headers pulled in by translate-C.
`make parity` sweeps versioned export tables through
`scripts/check_all_versions.sh` and requires uncommitted reference DLLs under
`references/`.

Before pushing, run `make check` (it refuses a dirty tree first, untracked
files included, since `make check-repro` compares against
`git archive HEAD`; gitignored paths such as `test_media/` do not count).

<details>
<summary>What <code>make check</code> runs, in order</summary>

It runs every Ubuntu CI check, `compile-all` and `make test-baseline` early
to fail fast, otherwise in CI's order: `make lint`,
`make build`, `make compile-all`, `make test`, `make test-shipped`, `make test-v4`,
`make test-baseline`, `make check-tests-collected`, `make check-install-set`,
`make sanitize`, `make harnesses`, the Windows cross-compile
(`make cross`), the other claimed targets (`make cross-targets`),
`make check-repro`, `zig build harnesses -Doptimize=ReleaseFast` to compile-check
the four C harnesses
under `tests/`, a shipped-mode native rebuild, and the shipped-artifact
check. Those last steps install nothing. Plain `zig build` installs
only the library (`mss32.dll` on Windows, `libmss32.so` elsewhere; a native macOS build is refused in `build.zig`, so no `.dylib` is produced)
and `include/mss.h`, plus `lib/mss32.lib` on Windows, skipping unused
harness links. `make harnesses` runs `zig build install-harness -Doptimize=ReleaseFast`, which
installs `native_rib_test` and `plugins/mock.asi` (and `test_media/` when
present). `make check-tests-collected`
verifies each declared `test "name"` appears in one of the two test binaries
so missing imports cannot silently omit tests.

</details>

`make lint` checks tool versions before running and names missing tools.
Besides Zig it needs Python 3.12 (`PYTHON_VERSION` in the Makefile,
`python3` or `python` on PATH),
[ruff](https://docs.astral.sh/ruff/) 0.17.8,
[yamllint](https://github.com/adrienverge/yamllint) 1.38.0 and
[shellcheck](https://www.shellcheck.net/) 0.9.0 to lint `scripts/` and the
workflows. `make setup-tools` uses `uv` to install the two Python linters in
`.venv-tools/`. Make adds that venv to its recipes' PATH automatically.

CI pins and SHA-256-verifies Zig (`ZIG_LINUX_SHA256`/`ZIG_WINDOWS_SHA256`),
ShellCheck (`SHELLCHECK_SHA256`), and `uv` (`UV_SHA256`) before unpacking,
then installs Ruff and yamllint with `--require-hashes` from
`scripts/requirements-tools.txt` (`TOOLS_REQUIREMENTS_SHA256`). `make lint`
runs `zig fmt`, shellcheck (`scripts/*.sh` and `.github` `run:` blocks),
yamllint, and `src/mss.h` vs export-table parity across every `-Dmss-version`
(undeclared symbols are reported as a coverage count; status in
[docs/API_STATUS.md](docs/API_STATUS.md)).

Every gate under `scripts/` follows one contract: `-h`/`--help` prints its
usage on stdout; a passing run prints its summary on stdout, while findings
and any summary on failure go to stderr, as does a missing tool or unreadable
file (the error that stopped it); exit 0 is a pass, 1 a check failure, 2 a bad
invocation (usage on stderr). `make help` lists each gate and what it asserts.

### Hosts and targets

> **Note:** `zig build test` is not supported on an **aarch64** host, on any
> operating system. Zig selects `aarch64_aapcs_win` for
> `callconv(.winapi)` by architecture. Stage2 lacks it, so test compilation
> fails at the first `.winapi` in `src/engine/digital.zig`. Plain
> `zig build` succeeds on `aarch64-linux` because only x86-Windows emits
> stdcall exports. Linux and Windows can still build the library and
> cross-compile the shipped DLL. Zig also lacks a `.winapi` mapping for
> riscv64 and 32-bit ARM, and thumb function-pointer casts fail.
> `zig build test`, `harnesses` and `install-harness` reject non-x86/x86_64
> targets by name before `std.lang.callconv` can hit
> `reached unreachable code`. The library builds on aarch64 and riscv64
> Linux targets, aarch64 Windows targets, 32-bit ARM Linux targets, and
> on `thumb-*-musleabihf`; a `riscv64-windows` or 32-bit ARM Windows
> cross build fails in the vendored headers (no `pthread.h` /
> `assert.h` for those targets), as does a `thumb-*-gnueabihf` build
> (no `pthread.h` for thumb), and a native macOS build is untested and needs
> the macOS SDK for CoreAudio (see CONTRIBUTING.md), so macOS runs the
> game under Wine rather than a native library. 32-bit x86
> (`-Dtarget=x86-linux`) runs the full suite.

## Testing

### Running a subset of the tests

The full suite takes a couple of minutes. To run one test, filter by a
substring of its name:

```bash
make list-tests                    # every declared test name, one per line
make test FILTER=redbook           # or: zig build test -Dtest-filter=redbook --summary all
make test-shipped FILTER=redbook   # same test, in the shipped mode
```

Both routes report an unmatched filter as an error. `zig build` rejects an
unmatched `-Dtest-filter` before compilation because Zig otherwise exits 0
with no tests run.

Debug library builds enable logging by default. Test builds default to no
terminal trace or writes to `openmiles.log`. Set `OPENMILES_DEBUG=1` to
enable both.

<details>
<summary>Which thread touches what</summary>

Three kinds of thread reach the library at once: the game's thread(s), the
miniaudio audio thread running the device callback, and one thread per running
`Timer`. The rules:

- A started `Timer` runs its callback on its own thread. `stop()` joins it;
  `deinit()` joins and unregisters it. `AIL_stop_timer` or `AIL_set_timer`
  called from a callback on its own timer returns without a join (joining the
  current thread is fatal); the next external stop reaps the handle.
- The audio thread loads the driver's SoundFont pointer atomically via
  `currentSoundfont()`. Loading, unloading or replacing a bank publishes a
  new pointer and closes the displaced bank only after in-flight renders
  release it. A swap waits up to `MidiDriver.swap_wait_budget_ms` (500 ms),
  then leaves the bank pending for the next swap. A render's callback may be
  waiting on the swapping thread.
- Each sequence has a state mutex. The audio callback uses `tryLock`,
  rendering silence while a control call holds it so playback never blocks on
  the game thread. User data, beat and measure, and channel mapping are
  atomic so callbacks can read them from within the callback.
- Each shared module-level state item (current driver handles, timer registry,
  driver table, locked-channel table and debug log) is read through its own
  mutex or atomic.

</details>

<details>
<summary>Driving time in tests</summary>

Every deadline, period, and elapsed counter reads one clock,
`openmiles.clock`: the platform clock in production, or a virtual one a test
installs:

```zig
openmiles.useVirtualClock(0);        // elapsed counters re-base on ns 0
openmiles.clock.advance(ns);          // move simulated time forward
openmiles.sleep(.fromMilliseconds(250)); // advances it instead of blocking
```

`AIL_sleep`, `AIL_delay`, `AIL_ms_count` and `AIL_us_count` use the
installed clock. A virtual sleep of 250 ms advances exactly 250 ms without
waiting. A virtual `Timer` spawns no thread. Call `timer.tick()` once per
elapsed period to give the callback its exact simulated timestamp. For
`AIL_start_all_timers`, use `openmiles.tickAllTimers()` to fire every
registered timer once and advance by the sum of their periods. Replay the
same steps to reproduce a failure.

Runs that generate names (currently only ASI provider image temp files) also
need a seed. `openmiles.startSimulation(seed)` installs the simulated clock and
seeded entropy and logs the seed for replay. `endSimulation()` restores the
platform clock and secure OS entropy for unpredictable names.

</details>

<details>
<summary>Injecting disk faults</summary>

All library file opens, writes and deletes go through
`openmiles.fs_compat`. Its optional schedule pairs paths with faults for
deterministic replay.

```zig
const schedule: openmiles.fs_compat.Fault = .{
    .open = failOpen,          // an open or create that returns an error
    .truncate_read = shortRead, // a whole-file read that stops short
    .truncate_write = shortWrite, // a whole-file write that stores a prefix
    .remove = failRemove,      // a delete that returns an error
};
openmiles.fs_compat.fault = &schedule; // null in production
```

`open` covers `AIL_file_read`, `Sample.loadFromFile`, soundfont and soundbank
loads, plugin directory scans and both ASI temp-image creation routes.
`truncate_read` covers every whole-file read. `readWholeFile` refuses short
reads, and `AIL_file_read` zero-fills the unread tail. `truncate_write`
covers every whole-file write (`AIL_file_write`, `AIL_WAV_file_write`, and
the ASI temp image); each writer discards a short write, so an incomplete
image cannot load. `remove` simulates
deletion failure, including a locked image that stays on disk for the
process lifetime. Without a schedule, reads, writes and deletes run normally.

</details>

<details>
<summary>Replaying plugin discovery</summary>

`openmiles.loadApplicationProviders` and `DigitalDriver.loadAllAsi` sort
plugin names before loading. `RIB_enumerate_providers` order therefore depends
on directory contents. Filesystem order varies across machines and runs, so
it prevented replay and could route the same query to different providers
across installs.

</details>

## Releases

### Release archive

`scripts/package_release.sh <out.zip> [sha256sums]` packages
`zig-out/bin/mss32.dll`, the consumer header (`mss.h`), license, README,
changelog, security policy, contributor guide, vendored headers with
attribution and digests (`deps/`), linked `docs/`, and the third-party
inventory (`SBOM.cdx.json`). Relative links resolve after unpacking. The
only generated entry, `BUILDINFO.txt`, records the DLL's Zig version,
target and optimize mode from `build.zig.zon` for rebuilds. The script
reports a missing or mismatched `zip` 3.0 on PATH (`ZIP_VERSION` in the
`Makefile`). It hashes with `sha256sum` or BSD's `shasum -a 256`.
`--help` prints the usage.

The optional second argument writes a `SHA256SUMS` covering exactly the
archive entries for `sha256sum -c` after unpacking. The script creates the
manifest directory. The archive directory must already exist. Every run
writes `<output.zip>.sha256` beside the zip, and the release publishes both.
Run `sha256sum -c <output.zip>.sha256` (BSD/macOS: `shasum -a 256 -c
<output.zip>.sha256`) in the download directory to verify the zip before
unpacking.

<details>
<summary>Reproducibility, vendored digests, and cutting a tag</summary>

The packager fixes entry order and timestamps (`SOURCE_DATE_EPOCH` in UTC,
defaulting to the HEAD commit time) and strips host metadata. The release
workflow uses `cmp` to verify byte-identical archives under different
`TZ` and `LC_ALL`. The packager requires the x86-windows ReleaseFast 32-bit
PE at `zig-out/bin/mss32.dll`, where a Debug, other-target or leftover
DLL could sit. Raw `zig build`, the Makefile and CI pin subprocesses to
`LC_ALL=C`, `TZ=UTC` and `PYTHONHASHSEED=0`, independent of host locale
and timezone. The release workflow also requires a byte-identical DLL
when rebuilt from a second path with different locale and timezone.

Vendored headers ship with `deps/SHA256SUMS` and `SBOM.cdx.json`, so
`cd deps && sha256sum -c SHA256SUMS` (BSD/macOS: `shasum -a 256 -c
SHA256SUMS`) passes after unpacking.
`package_release.sh` stages only its listed entries. In CI, `make lint`
runs `make check-release-archive` to verify that list includes every file
recorded in `deps/SHA256SUMS` or linked by the shipped docs.

Set the `.version` field in `build.zig.zon` and push the matching `v<version>` tag.
The workflow rejects mismatches, builds and smoke-tests the DLL, checks
archive reproducibility, and attests the archive before publishing the
draft GitHub release so the attestation precedes downloads. Retry via
the Actions tab by manually dispatching the same tag. Retries delete and
recreate any leftover draft, whose assets are unavailable to consumers.
Both triggers reject published tags to preserve pinned archives and
checksums. Ship fixes as new versions.

</details>

### Versioning and compatibility

The first tag, `0.1.0`, carries no stability promise. Under `0.x`, even a
patch can change behaviour (0.10.16 broke the Zig API). Pin your
`-Dmss-version` and read the target release's changelog **Breaking** section.
The export table defines compatibility. Unchanged swept export counts retain
the previous release's game support (`make check-header` /
`make check-versions`). A lower count breaks that MSS version and must be
listed under **Breaking**.

From `1.0`, changing any `-Dmss-version` surface or `mss.h` struct layout
requires a major bump naming the affected MSS version. The Zig API in `src/`
has no stability promise before `1.0`. Its breaks go under **Breaking**.

## Documentation

- [Website](https://maci0.github.io/openmiles/) and
  [state machine atlas](https://maci0.github.io/openmiles/atlas/): how the
  library's handles behave, state by state
- [Contributing](CONTRIBUTING.md): setup, the edit-test loop, what a change carries
- [Changelog](CHANGELOG.md): consumer-facing changes per release
- [API Implementation Status](docs/API_STATUS.md): per-function status matrix
- [API Support Matrix](docs/MSS_API_MATRIX.md): version compatibility overview
- [Plugin & Codec Coverage](docs/MSS_PLUGINS.md): ASI/M3D/FLT replacement status
- [MSS Version History](docs/MSS_VERSION_HISTORY.md): historical MSS releases
- [Threat Model](docs/THREAT_MODEL.md): attack surface, trust boundaries, risk ranking
- [Security Policy](SECURITY.md): reporting a vulnerability

## Dependencies

All dependencies are vendored single-header C libraries in `deps/`:

| Library | Version | License | Purpose |
|---------|---------|---------|---------|
| [miniaudio](https://github.com/mackron/miniaudio) | v0.11.25 | MIT-0 / Public Domain | Audio output, decoding, mixing, 3D |
| [TinySoundFont](https://github.com/schellingb/TinySoundFont) | v0.9 | MIT | SF2 synthesis |
| [TinyMidiLoader](https://github.com/schellingb/TinySoundFont) | v0.7 | Zlib | MIDI parsing |

Nothing to install, nothing a package manager resolves.
[`deps/SHA256SUMS`](deps/SHA256SUMS) pins the exact bytes of each vendored
file, and [`deps/README.md`](deps/README.md) records the upstream commit each
was fetched from and the update procedure; `make check-vendored`, run by
`make lint` and CI, verifies both.

[`SBOM.cdx.json`](SBOM.cdx.json) inventories the vendored headers, licenses,
digests and pip pins for parity and lint in CycloneDX format.
`scripts/gen_sbom.py` generates it from those records. The release archive
includes it so consumers can identify third-party code without cloning the
repository. `make check-sbom` fails on drift from the tree.

## License

This project is licensed under the [GNU General Public License v2.0](LICENSE)
or, at your option, any later version (`GPL-2.0-or-later`).

OpenMiles is a clean-room reimplementation. It contains no code from the original Miles Sound System by RAD Game Tools.
It is not affiliated with RAD Game Tools or Epic Games.
