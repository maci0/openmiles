# Miles Sound System (MSS) API Evolution & Version History

## Version Overview Table

| Version | Era | Key Architectural Changes | Target Platforms |
|---------|-----|---------------------------|------------------|
| **1.x** | Early 90s | First "Audio Interface Library" (AIL). | DOS (Real Mode) |
| **2.x** | ~1992 | Protected Mode AIL. Introduced `DIG_` and `MDI_` prefixes. | DOS (Protected Mode) |
| **3.x** | Mid 90s | Transition from DOS to Windows. Split headers (`AIL.H`, `DIG.H`). First "Miles Sound System". | DOS, Win 3.1, Win 95 |
| **4.x** | Late 90s | Unified into `MSS.H`. | Win 95/98 |
| **5.x** | ~1999 | Introduced RIB (RAD Interface Broker), ASI (Audio Stream Interface) and the 3D provider API. DirectSound refinement. EAX support expanded. | Win 98/2000 |
| **6.x** | ~2002 | **Mainstream Standard.** Digital Filter system. | Win XP, PS2, Xbox |
| **7.x** | ~2006 | Console optimization. Header cleanup (removed system includes). | Xbox 360, PS3, Wii |
| **8.x** | ~2010 | **Modern Miles.** Event System, Soundbanks, Ogg Vorbis, Win64. | Win 7, iOS, Android |
| **9.x** | ~2013 | Miles Studio integration. High-level authoring focus. | PS4, Xbox One |

---

## 0. The AIL Era (v1.x - v2.x)
MSS began as the **Audio Interface Library (AIL)**, the DOS game industry
standard used by *Doom*, *Warcraft* and *Dune II*, among others.

- **Naming Convention:** `DIG_` for digital audio, `MDI_` for MIDI.
- **Drivers:** External `.DIG` and `.MDI` driver files for specific sound cards (Sound Blaster, Gravis Ultrasound, etc.).
- **Compatibility:** OpenMiles does not export `DIG_` or `MDI_` aliases; they could be added as PE export aliases if older titles need them.

## 1. Legacy Era (v3.x - v5.x)
Focused on low-level hardware abstraction (Sound Blaster, AdLib) and early Windows drivers (MME, DirectSound).

- **Core API:** `AIL_open_digital_driver`, `AIL_open_XMIDI_driver`.
- **Memory:** Strict use of `AIL_mem_alloc_lock` due to 16-bit segmented memory legacy.
- **Features:**
  - Basic 2D sample playback.
  - XMIDI sequence management.
  - Red Book (CD-Audio) control.

## 2. Mainstream Era (v6.x)
The most common target for legacy game mods and wrappers (for example GTA III, Vice City, early CoD).

- **Filter System:** Introduced `AIL_open_filter` and `AIL_filter_attribute` for real-time DSP effects.
- **ASI (Audio Stream Interface):** Compressed-format plugins since 5.0.
  `AIL_open_stream` gained MP3 and early Bink Audio through ASI providers.
- **RIB (RAD Interface Broker):** Loads `.flt`, `.asi` and `.m3d` providers
  since 5.0.
- **3D audio:** `AIL_set_3D_position` since 5.0, plus early EAX support.

## 3. Console Transition Era (v7.x)

- **Header Cleanup:** `mss.h` stopped including `windows.h`; all Miles types became independent (for example `U32` instead of `DWORD`).
- **Memory Management:** The exported allocator hooks in this build are `AIL_mem_use_malloc` / `AIL_mem_use_free` (from v6.1); `AIL_set_mem_callbacks` is not exported by any build.
- **Ogg Vorbis:** Native support for Ogg streams began appearing in this era.

## 4. Modern Era (v8.x - v9.x)

- **Event System:** The `AIL_enqueue_event_*` family (for example `AIL_enqueue_event_start`) plays sounds by name rather than handle, moving logic (randomization, pitch shifting) into data files.
- **Soundbanks:** `AIL_open_soundbank` and `MilesAddSoundBank`: unified asset management.
- **Speaker Config:** Explicit support for 5.1 and 7.1 surround sound via `AIL_set_speaker_configuration`.
- **Bink Audio:** Bink Video audio tracks through an ASI provider.

---

## API Comparison: 6.6 vs 8.0

| Feature | MSS 6.6 | MSS 8.0 | Notes |
|---------|---------|---------|-------|
| **Event System** | 🔴 No | 🟢 Yes | 8.0 introduced the High-Level API. |
| **Soundbanks** | 🔴 No | 🟢 Yes | 8.0 added `BANK`-tagged soundbank support. |
| **Ogg Vorbis** | 🟡 Partial | 🟢 Full | 6.6 required external ASI provider. |
| **Win64** | 🔴 No | 🟢 Yes | 8.0 was the first stable 64-bit release. |
| **DSP Filters** | 🟢 Yes | 🟢 Yes | 6.6 introduced the current filter API. |
| **XMIDI** | 🟢 Yes | 🟢 Yes | Maintained for backward compatibility. |

---

## Implementation Guidance for OpenMiles
Read the original `mss32.dll` metadata's **Version String** and build with
the matching `-Dmss-version`. Swept v3–v9 values match their release's export
table with zero missing exports. `6`, `6.0`, and `6.6` lack reference DLLs,
so `scripts/check_all_versions.sh` lists them under `UNSWEPT` and only
`src/mss.h` is checked against them.
- **v6.x**: the filter and sample-management path is fully implemented.
- **v8.x/v9.x**: the event-text constructor/decoder and soundbank query API are implemented, and the event *execution* VM parses enqueued events into tracked sound instances (lifecycle, durations, label filtering/caps, state counts). Routing those instances through the mixer for audio output remains: they are tracked and queryable but silent.
