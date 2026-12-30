<p align="center">
  <a href="https://maci0.github.io/openmiles/">
    <picture>
      <source media="(prefers-color-scheme: dark)" srcset="docs/logo-dark.svg">
      <img src="docs/logo-light.svg" alt="OpenMiles" width="460">
    </picture>
  </a>
</p>

**OpenMiles is a clean-room, open-source replacement for `mss32.dll` (Miles Sound System)** written in [Zig](https://ziglang.org/), playing older Windows games through a current audio stack natively on Windows or under [Wine](https://www.winehq.org/).

[![CI](https://img.shields.io/github/actions/workflow/status/maci0/openmiles/ci.yml?branch=main&style=flat-square&label=CI)](https://github.com/maci0/openmiles/actions)
[![Release](https://img.shields.io/github/v/release/maci0/openmiles?style=flat-square&label=release&color=3a6ea5)](https://github.com/maci0/openmiles/releases/latest)
[![License: GPL-2.0-or-later](https://img.shields.io/badge/license-GPL--2.0--or--later-3a6ea5?style=flat-square)](LICENSE)
[![Built with Zig](https://img.shields.io/badge/built%20with-Zig%200.17.1-3a6ea5?style=flat-square)](https://ziglang.org)

[Website](https://maci0.github.io/openmiles/) |
[State machine atlas](https://maci0.github.io/openmiles/atlas/) |
[Download](https://github.com/maci0/openmiles/releases/latest) |
[Changelog](CHANGELOG.md)

## Quick Start

1. Download and unpack `openmiles-<tag>-win32.zip` from [latest release](https://github.com/maci0/openmiles/releases/latest) (MSS 9 build).
2. Back up the game's original `mss32.dll` (`MSS32.DLL`) and copy the new `mss32.dll` in its place (both casings on case-sensitive filesystems).
3. Run natively on Windows or via Wine on Linux/macOS.

Different Miles versions changed exports and arities; check the original DLL version with [Check a game](https://maci0.github.io/openmiles/#check) and build the matching version if needed.

## Status

**Works:** Digital playback/streaming (built-in MP3, WAV, FLAC; `(v/127)^(10/6)` ~60 dB curve, linear pre-6.5), MIDI/XMIDI via SF2 (tempo fade, beats, loops/branches), 3D audio (attenuation, Doppler, cones, obstruction/occlusion), `.asi`/`.m3d`/`.flt` RIB plugins (fallback behind built-ins), low-pass filter, delay reverb, timers, Quick API, v8/v9 event-text codec + `BANK` soundbanks + event VM instance tracking, and 0-missing stdcall ABI parity across swept v3-v9 builds. Verified on *Europa 1400: The Guild (Gold Edition)*.

**Limits:** Event-driven sounds are tracked but silent (mixer routing blocked on embedded bank audio); Redbook CD audio is emulated silently; Ogg Vorbis needs external `Mssogg.asi` (samples only, not `AIL_open_stream`); v3/v4 load no plugins (RIB starts at v5); filtering is low-pass only; processor callbacks are stored but not invoked; `AIL_auto_service_stream` and some hardware/Windows APIs are no-ops; MSS 6.0 and 6.6 have no committed reference DLL; no native macOS library (use Wine).

Default v9 exports **393** functions (`waveOut` ends at 6.6, `midiOut` at 7.0, no `DIG_`/`MDI_` aliases). See [docs/API_STATUS.md](docs/API_STATUS.md) and [docs/MSS_API_MATRIX.md](docs/MSS_API_MATRIX.md).

## Targeting an MSS Version

```bash
zig build -Dtarget=x86-windows -Doptimize=ReleaseFast -Dmss-version=5
```

`-Dmss-version=<3|4|5|6|6.0|6.1|6.5|6.6|7|8|9>` (default `9`). `6` and `6.6` both encode 66. Swept builds diff to **0 missing / 0 decoration mismatch** against reference DLLs (`3.6a`, `4.0g`, `5.0b`, `6.1d`, `6.5h`, `7.0k`, `8.0e`, `9.1d`) via `scripts/check_all_versions.sh` (uncommitted refs in `references/`). Each build is a superset of its reference; `6`/`6.0`/`6.6` are unswept (`scripts/check_header.py` still checks them). `.asi` ABI is stable across v5-v9.

| Version | Adds | Missing vs ref |
|---------|------|---------------|
| 3 | Core, Digital, Sample, Streaming, MIDI, Redbook, Timer | 0 |
| 4 | DLS, ms positions, ADPCM, WAV/file-type probes, MIDI->XMI | 0 |
| 5 | RIB/ASI plugins + compression, 3D audio | 0 |
| 6.1 | Filter API maturity, Input API | 0 |
| 6.5 | Low-pass cutoff, per-stream level/exclusion calls | 0 |
| 7 | Unified 2D/3D sample API, master/speaker reverb, DSP stages | 0 |
| 8 | Event system, soundbanks, channel levels, in-memory I/O | 0 |
| 9 | `Miles*` event/variable API, environment presets, 64-bit counters | 0 |

## Architecture

`Game (.exe)` -> `mss32.dll` (`src/api/` C stdcall exports, `src/engine/` Zig engine, `src/rib/` RIB broker, `src/utils/` logger/fs, `src/bindings/` C varargs) -> vendored `miniaudio.h` (WASAPI/PulseAudio/CoreAudio, decoding, mixing, 3D), `tsf.h` (SF2), `tml.h` (MIDI).

## Configuration

No config file. Five environment variables (valid exported value wins; invalid is reported on stderr and leaves the default in place; unset uses default; surrounding whitespace trimmed for `OPENMILES_DEBUG`, `OPENMILES_LOG_PATH`, and `TMPDIR`):

| Variable | Values | Default | Effect |
|----------|--------|---------|--------|
| `OPENMILES_DEBUG` | `1`/`0`, `true`/`false`, `yes`/`no`, `on`/`off` (any case; empty is invalid, not off) | logging on in a Debug build, off otherwise | Verbose trace to log file and debugger, capped at 64 MiB |
| `OPENMILES_LOG_PATH` | Path of at most 1023 bytes; a device name (`NUL`, `CON`, `/dev/null`) is refused | `openmiles.log` in cwd | Owner-only log file where supported; an existing symlink or non-regular file at the path is refused (console-only fallback) |
| `TMPDIR` | Absolute dir of at most 778 bytes | unused on Windows, `/tmp` elsewhere | Unpack dir for in-memory ASI image; invalid/unusable reported once on stderr -> game dir fallback |
| `TMP`, `TEMP` (Windows) | Dir of at most 259 UTF-16 units | User profile dir (`GetTempPathW`) | Same unpack dir on Windows; overlong/unusable reported on stderr -> game dir fallback |

```bash
OPENMILES_DEBUG=1 OPENMILES_LOG_PATH=/tmp/openmiles.log wine YourGame.exe
```

On native Windows, use a Windows path (`C:\Games\openmiles.log`). Exporting `OPENMILES_DEBUG` or `OPENMILES_LOG_PATH` echoes the resolved config (build mode, `-Dmss-version`, active vs would-append path) once to stderr. Records use UTC (`Z`) timestamps; oversized records emit a format-string marker.

## C & Zig Usage

`zig build` installs `zig-out/include/mss.h` (also in release zips); pass `-Izig-out/include`. Define `OPENMILES_MSS_VERSION` to match the linked build (`30, 40, 50, 60, 61, 65, 66, 70, 80, 90`; default `90`; other values `#error`). Link `zig-out/lib/mss32.lib` on MSVC/`clang-cl` (`__AIL_*@N`; add `-lm` for `sin` in the example); MinGW resolves exports via `GetProcAddress` (`tests/test_utils.h`). `mss.h` covers playback, streaming, 3D, RIB, filters, timers, v6.5+/v7+ unified sample calls, double-buffered streaming, file I/O, and v8/v9 `Miles*` events/soundbanks (XMIDI declared 6.1-7.0, Quick/Redbook <7.1; omits v7 DSP-stage, `AIL_add_*_event_step`, v9 bus, legacy `midiOut`/`DLS`). Preference slots were renumbered in MSS 9.0 (version-gated in `mss.h`). `make check-header` and `make check-examples` verify all 10 encodings and C snippets.

<details>
<summary>Complete C example (440 Hz tone; call <code>AIL_serve</code> once per frame in real games, not in a tight loop)</summary>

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

</details>

Zig dependency (`zig fetch --save=openmiles <url>`, `openmiles.mss_version` reads the configured encoding):

```zig
// build.zig
const openmiles_dep = b.dependency("openmiles", .{ .mss_version = 9 });
exe.root_module.addImport("openmiles", openmiles_dep.module("openmiles"));
```

## Building & Testing

Requires [Zig 0.17.1](https://ziglang.org/download/) (pinned in `build.zig.zon`).

```bash
zig build -Doptimize=ReleaseFast                                    # native library + mss.h
zig build test --summary all                                        # full test suite
zig build -Dtarget=x86-windows -Doptimize=ReleaseFast               # shipped Windows DLL
zig build -Dtarget=x86-windows -Doptimize=ReleaseFast -Dmss-version=5
```

Subset testing (unmatched filter errors):
```bash
make list-tests
make test FILTER=redbook           # or make test1 redbook [MODE=shipped|baseline|v4|sanitize]
make test-shipped FILTER=redbook
```

Before pushing, run `make check` (requires clean git tree, no untracked files). `make lint` requires Python 3.12, [ruff](https://docs.astral.sh/ruff/) 0.17.8, [yamllint](https://github.com/adrienverge/yamllint) 1.38.0, and [shellcheck](https://www.shellcheck.net/) 0.9.0 (`make setup-tools` installs ruff/yamllint into `.venv-tools/` via `uv`). All `scripts/` gates: `-h`/`--help` -> stdout, pass -> stdout (exit 0), fail -> stderr (exit 1), bad args -> stderr (exit 2). See [CONTRIBUTING.md](CONTRIBUTING.md).

**Targets:** `zig build test` / harnesses support `x86` and `x86_64` only (Zig lacks `.winapi` on aarch64/riscv64/arm). Library builds on `aarch64-linux`, `aarch64-windows`, `riscv64-linux`, `arm-linux-musleabihf`, `thumb-linux-musleabihf`, `x86-linux`, `x86-windows`; fails on `riscv64-windows`, 32-bit ARM Windows, and `thumb-*-gnueabihf` (missing `pthread.h`/`assert.h`); native macOS is refused.

**Concurrency & simulation:** Timer callbacks run on per-timer threads (`stop()` joins; self-stop skips join, next external stop reaps); audio thread loads SoundFont atomically (500 ms swap budget) and `tryLock`s sequence state (rendering silence if contended); shared registries use mutexes/atomics. Plugin discovery sorts names deterministically.

<details>
<summary>Virtual clock &amp; disk fault injection in tests</summary>

```zig
openmiles.useVirtualClock(0);        // elapsed counters re-base on ns 0
openmiles.clock.advance(ns);          // move simulated time forward
openmiles.sleep(.fromMilliseconds(250)); // advances it instead of blocking
```

`openmiles.startSimulation(seed)` / `endSimulation()` seed clock + entropy; `timer.tick()` / `openmiles.tickAllTimers()` drive virtual timers.

```zig
const schedule: openmiles.fs_compat.Fault = .{
    .open = failOpen,          // an open or create that returns an error
    .truncate_read = shortRead, // a whole-file read that stops short
    .truncate_write = shortWrite, // a whole-file write that stores a prefix
    .remove = failRemove,      // a delete that returns an error
};
openmiles.fs_compat.fault = &schedule; // null in production
```

</details>

## Releases & Versioning

`scripts/package_release.sh <out.zip> [sha256sums]` (requires `zip` 3.0) builds reproducible archives (`SOURCE_DATE_EPOCH`, `LC_ALL=C`, `TZ=UTC`) with `BUILDINFO.txt`, `deps/SHA256SUMS`, `SBOM.cdx.json`, and `<out.zip>.sha256` (verify with `sha256sum -c <out.zip>.sha256` or `shasum -a 256 -c`). Tag `v<version>` matching `build.zig.zon` `.version`; workflow verifies reproducibility and attests provenance before publishing. Manual dispatch retries delete/recreate leftover drafts; published tags are rejected (ship fixes as new versions). Pre-1.0 carries no stability promise (pin `-Dmss-version`, check **Breaking**; lower swept export counts must be listed under **Breaking**); from 1.0, ABI/struct changes require a major bump.

## Documentation

[Contributing](CONTRIBUTING.md) | [Changelog](CHANGELOG.md) | [API Status](docs/API_STATUS.md) | [API Matrix](docs/MSS_API_MATRIX.md) | [Plugins](docs/MSS_PLUGINS.md) | [Version History](docs/MSS_VERSION_HISTORY.md) | [Threat Model](docs/THREAT_MODEL.md) | [Security](SECURITY.md)

## Dependencies

Vendored single-header C libraries in `deps/` (pinned in [`deps/SHA256SUMS`](deps/SHA256SUMS), documented in [`deps/README.md`](deps/README.md), inventoried in [`SBOM.cdx.json`](SBOM.cdx.json); verified by `make check-vendored` and `make check-sbom`):

| Library | Version | License | Purpose |
|---------|---------|---------|---------|
| [miniaudio](https://github.com/mackron/miniaudio) | v0.11.25 | MIT-0 / Public Domain | Audio output, decoding, mixing, 3D |
| [TinySoundFont](https://github.com/schellingb/TinySoundFont) | v0.9 | MIT | SF2 synthesis |
| [TinyMidiLoader](https://github.com/schellingb/TinySoundFont) | v0.7 | Zlib | MIDI parsing |

## License

Licensed under [GPL-2.0-or-later](LICENSE). Clean-room reimplementation; contains no code from RAD Game Tools and is not affiliated with RAD Game Tools or Epic Games.
