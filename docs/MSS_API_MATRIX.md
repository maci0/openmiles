# Miles Sound System (MSS) API Support Matrix

Swept `-Dmss-version` builds (`3`, `4`, `5`, `6.1`, `6.5`, `7`, `8`, `9`) match reference `mss32.dll` decorated tables with **0 missing exports** (`6`, `6.0`, `6.6` unswept, header-checked via `scripts/check_header.py`). OpenMiles column rates *behaviour*.

Legend: 🟢 Full | 🟡 Partial | 🔴 None | ⚪ Stub

## Core, Digital, 3D, MIDI, RIB & Redbook (v2-v6.6)
| Group | Intro | AIL v2 | MSS v3 | MSS 6.6 | OpenMiles | Notes |
|:---|:---:|:---:|:---:|:---:|:---:|:---|
| Core Init, Error, Prefs, Timer | v3 | 🔴 | 🟢 | 🟢 | 🟢 Full | |
| Quick API | v3 | 🔴 | 🟢 | 🟢 | 🟢 Full | High-level helpers (ends after 7.0) |
| Legacy `AIL_install_driver`, `DIG_`, `MDI_` | v2 | 🟢 | 🟢 | ⚪ | 🔴 None | Not exported |
| Redist Handling (`redist_dir`) | v6 | 🔴 | 🔴 | 🟢 | 🟢 Full | Scans `.asi`/`.m3d`/`.flt` |
| Memory API | v3 | 🔴 | 🟢 | 🟢 | 🟡 Partial | Allocators/`AIL_mem*` work; `AIL_lock*`/`unlock*` no-ops |
| Digital (`AIL_*`, Samples, Volume/Pan, Mem, Stream) | v2/v3 | 🟢/🔴 | 🟢 | 🟢 | 🟢 Full | |
| Input API | v5 (5.0g) | 🔴 | 🔴 | 🟢 | 🟢 Full | `AIL_open_input` exports v6.0+ (`AIL_input_open`/`close` `never_export`) |
| Compression (ADPCM v4, ASI v5) | v4/v5 | 🔴 | 🔴 | 🟢 | 🟢 Full | IMA-ADPCM encode; miniaudio WAV decode (ends after 7.0) |
| Filter API | v6 | 🔴 | 🔴 | 🟢 | 🟢 Full | Low-pass via `ma_lpf_node` |
| 3D Audio (Handles, Pos/Vel, Providers) | v5 | 🔴 | 🔴 | 🟢 | 🟢 Full | Built-in software 3D (legacy 3D ends at 6.6; v7+ unified on `HSAMPLE`) |
| XMIDI Branching & Tempo/Seek | v2 | 🟢 | 🟢 | 🟢 | 🟢 Full | Channel-state replay on seek (ends after 7.0) |
| DLS / SF2 Loading | v4 | 🔴 | 🔴 | 🟢 | 🟢 Full | Dropped after v7 |
| RIB Infrastructure & Enumeration | v5 | 🔴 | 🔴 | 🟢 | 🟢 Full | Interface-matching enumeration |
| Redbook (CD Audio) | v3 | 🔴 | 🟢 | 🟢 | 🟡 Partial | Emulated state; silent (ends after 7.0) |

## Event System & SoundBanks (v8/v9)
| Group | Intro | MSS 6.6 | MSS 8 | MSS 9 | OpenMiles | Notes |
|:---|:---:|:---:|:---:|:---:|:---:|:---|
| Event text codec & SoundBanks (`BANK`) | v8 | 🔴 | 🟢 | 🟢 | 🟢 Full | Byte-faithful `EVENT_STEP_INFO`; asset/bytecode lookup |
| Event variables (`MilesGet/SetVar`) | v9 | 🔴 | 🔴 | 🟢 | 🟢 Full | Per-system store |
| Event execution VM | v8 | 🔴 | 🟢 | 🟢 | 🟡 Partial | Instance lifecycle, durations, label caps; mixer audio routing & live ramp/blend/LFO pending |

Legacy compat exports: `AIL_waveOutOpen`, `AIL_midiOutOpen`, `AIL_open_XMIDI_driver`/`AIL_close_XMIDI_driver`.
