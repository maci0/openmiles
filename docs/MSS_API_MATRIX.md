# Miles Sound System (MSS) API Support Matrix

Major API groups by historical MSS version and **OpenMiles** support.

> **Export ABI:** Swept `-Dmss-version` builds (v3, v4, v5, v6.1, v6.5, v7,
> v8, v9) match their reference `mss32.dll` decorated tables with **zero missing
> exports**. Unswept `6`, `6.0`, and `6.6` lack committed reference DLLs.
> `scripts/check_header.py` checks them against the export table. The
> OpenMiles column rates *behaviour*. Every swept symbol is present.

## Support Legend
- 🟢 **Full:** Functionally implemented and verified.
- 🟡 **Partial:** Implemented as a functional prototype or stub with basic logic.
- 🔴 **None:** Not implemented or relevant.
- ⚪ **Stub:** Symbol exists for binary compatibility but performs no logic.

---

## 1. Core System APIs
| Function Group | Intro | AIL v2 | MSS v3 | MSS 6.6 | OpenMiles | Notes |
|:---|:---:|:---:|:---:|:---:|:---:|:---|
| Basic Init (`startup`, `shutdown`) | v3 | 🔴 | 🟢 | 🟢 | 🟢 Full | rebranded in v3. |
| Legacy Driver Init (`AIL_install_driver`) | v2 | 🟢 | 🟢 | ⚪ | 🔴 None | AIL-era entry point; no build exports it |
| Error Handling (`last_error`) | v3 | 🔴 | 🟢 | 🟢 | 🟢 Full | |
| Preference Management | v3 | 🔴 | 🟢 | 🟢 | 🟢 Full | |
| Redist Handling (`redist_dir`) | v6 | 🔴 | 🔴 | 🟢 | 🟢 Full | Stores path and scans for .asi/.m3d/.flt plugins |
| Timer API | v3 | 🔴 | 🟢 | 🟢 | 🟢 Full | Background timer threads |
| Quick API | v3 | 🔴 | 🟢 | 🟢 | 🟢 Full | High-level sound engine helpers |
| Memory API | v3 | 🔴 | 🟢 | 🟢 | 🟡 Partial | Allocators and `AIL_mem*` work; `AIL_lock`/`AIL_unlock`/`AIL_lock_mutex`/`AIL_unlock_mutex` are no-ops (miniaudio owns synchronization) |

## 2. Digital Audio (Samples & Streams)
| Function Group | Intro | AIL v2 | MSS v3 | MSS 6.6 | OpenMiles | Notes |
|:---|:---:|:---:|:---:|:---:|:---:|:---|
| `DIG_` Prefix Functions | v2 | 🟢 | 🟢 | ⚪ | 🔴 None | No build exports `DIG_` aliases |
| `AIL_` Prefix Functions | v3 | 🔴 | 🟢 | 🟢 | 🟢 Full | |
| Sample Allocation/Release | v2 | 🟢 | 🟢 | 🟢 | 🟢 Full | |
| Volume / Panning Control | v2 | 🟢 | 🟢 | 🟢 | 🟢 Full | |
| Memory Image Loading | v3 | 🔴 | 🟢 | 🟢 | 🟢 Full | |
| Streaming (File-based) | v3 | 🔴 | 🟢 | 🟢 | 🟢 Full | |
| Input API | v5 (5.0g) | 🔴 | 🔴 | 🟢 | 🟢 Full | Recording via miniaudio capture device; the v6 spellings (`AIL_open_input` and peers) export from 6.0 builds, while the 5.0g spellings (`AIL_input_open`/`AIL_input_close`) are in `never_export`, so no v5 build exports this API |
| Compression API | v4 (ADPCM), v5 (ASI) | 🔴 | 🔴 | 🟢 | 🟢 Full | IMA-ADPCM WAV encode via the bundled encoder, decode by wrapping the raw blocks in a WAV for miniaudio |
| Filter API | v6 | 🔴 | 🔴 | 🟢 | 🟢 Full | Low-pass filter via miniaudio ma_lpf_node; real-time cutoff/order control |

## 3. 3D Positional Audio
| Function Group | Intro | AIL v2 | MSS v3 | MSS 6.6 | OpenMiles | Notes |
|:---|:---:|:---:|:---:|:---:|:---:|:---|
| 3D Sample Handle Mgmt | v5 | 🔴 | 🔴 | 🟢 | 🟢 Full | Allocates Sample3D; file loading via miniaudio |
| Object Position/Velocity | v5 | 🔴 | 🔴 | 🟢 | 🟢 Full | Sample3D and listener position/velocity/orientation via miniaudio |
| 3D Providers (EAX, A3D) | v5 | 🔴 | 🔴 | 🟢 | 🟢 Full | Returns built-in OpenMiles Software 3D provider |

## 4. MIDI & XMIDI
| Function Group | Intro | AIL v2 | MSS v3 | MSS 6.6 | OpenMiles | Notes |
|:---|:---:|:---:|:---:|:---:|:---:|:---|
| `MDI_` Prefix Functions | v2 | 🟢 | 🟢 | ⚪ | 🔴 None | No build exports `MDI_` aliases |
| XMIDI Branching | v2 | 🟢 | 🟢 | 🟢 | 🟢 Full | Tempo fade, position seek with channel state replay |
| DLS / SF2 Loading | v4 | 🔴 | 🔴 | 🟢 | 🟢 Full | Dropped after v7 |

## 5. RIB (RAD Interface Broker)
| Function Group | Intro | AIL v2 | MSS v3 | MSS 6.6 | OpenMiles | Notes |
|:---|:---:|:---:|:---:|:---:|:---:|:---|
| Provider Infrastructure | v5 | 🔴 | 🔴 | 🟢 | 🟢 Full | |
| Provider Enumeration | v5 | 🔴 | 🔴 | 🟢 | 🟢 Full | Real provider enumeration with interface matching |

---

## 6. CD Audio
| Function Group | Intro | AIL v2 | MSS v3 | MSS 6.6 | OpenMiles | Notes |
|:---|:---:|:---:|:---:|:---:|:---:|:---|
| Redbook Audio | v3 | 🔴 | 🟢 | 🟢 | 🟡 Partial | Emulated handle tracks play/pause state; no actual CD audio (games fall back gracefully) |

## 7. Event System & SoundBanks (v8/v9)
| Function Group | Intro | MSS v6.6 | MSS v8 | MSS v9 | OpenMiles | Notes |
|:---|:---:|:---:|:---:|:---:|:---:|:---|
| Event text constructor/decoder | v8 | 🔴 | 🟢 | 🟢 | 🟢 Full | Byte-faithful encode + decode for every step type; `EVENT_STEP_INFO` layout matches the SDK |
| Event variables (`MilesGet/SetVar`) | v9 | 🔴 | 🔴 | 🟢 | 🟢 Full | Per-system variable store |
| SoundBank load + asset query | v8 | 🔴 | 🟢 | 🟢 | 🟢 Full | `BANK` loader; asset enumeration + event-bytecode lookup |
| Event execution VM (enqueue → instance bookkeeping) | v8 | 🔴 | 🟢 | 🟢 | 🟡 Partial | Events parse into tracked sound instances (lifecycle, durations, label filtering/caps, event-length, cache/persist counts); **audio output** of those instances is not yet routed through the mixer |

## Technical Summary
Swept **v3–v9** builds match their reference export tables (0 missing
decorated exports, including per-version arity quirks; `6`, `6.0`, `6.6` are
unswept). Digital/MIDI/3D/RIB/filter/timer/quick, event-text/soundbank, and
event-VM *bookkeeping* (instances, durations, label filtering/caps, event
length, cache/persist counts) are functional. Remaining gap: event-driven
audio routing through miniaudio and live ramp/blend/LFO modulation. Legacy
`DIG_`/`MDI_` aliases are not exported.

**Legacy compatibility:** `AIL_waveOutOpen`, `AIL_midiOutOpen`, and
`AIL_open_XMIDI_driver`/`AIL_close_XMIDI_driver` aliases.