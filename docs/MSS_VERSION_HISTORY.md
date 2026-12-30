# Miles Sound System (MSS) Version History

| Version | Era | Key Changes | Platforms |
|---------|-----|-------------|-----------|
| **1.x** | Early 90s | Audio Interface Library (AIL), external `.DIG`/`.MDI` drivers (Doom, Warcraft, Dune II). | DOS (Real Mode) |
| **2.x** | ~1992 | Protected-mode AIL; `DIG_`/`MDI_` prefixes (OpenMiles does not export `DIG_`/`MDI_`). | DOS (Protected) |
| **3.x** | Mid 90s | First "Miles Sound System"; split `AIL.H`/`DIG.H`; `AIL_open_digital_driver`, `AIL_open_XMIDI_driver`, `AIL_mem_alloc_lock`, 2D samples, XMIDI, Redbook. | DOS, Win 3.1/95 |
| **4.x** | Late 90s | Unified `MSS.H`, DLS, ms positions, ADPCM. | Win 95/98 |
| **5.x** | ~1999 | RIB (`.asi`/`.m3d`/`.flt`), ASI codecs (MP3), 3D provider API (`AIL_set_3D_position`, EAX). | Win 98/2000 |
| **6.x** | ~2002 | Mainstream mod target (GTA III, CoD); Filter API (`AIL_open_filter`, `AIL_filter_attribute`), 6.5 LPF/stream controls; Ogg partial via external ASI. | Win XP, PS2, Xbox |
| **7.x** | ~2006 | `mss.h` drops `windows.h` (`U32`); unified 2D/3D samples; native Ogg Vorbis begins; exported allocator hooks `AIL_mem_use_malloc`/`free` (from 6.1; `AIL_set_mem_callbacks` unexported). | Xbox 360, PS3, Wii |
| **8.x** | ~2010 | Event System (`AIL_enqueue_event_*`), `BANK` soundbanks (`AIL_open_soundbank`), 5.1/7.1 (`AIL_set_speaker_configuration`), full Ogg Vorbis, first stable Win64. | Win 7, iOS, Android |
| **9.x** | ~2013 | Miles Studio integration, `Miles*` API (`MilesAddSoundBank`), Bink Audio ASI. | PS4, Xbox One |

**OpenMiles guidance:** Read original `mss32.dll` version string and build with matching `-Dmss-version`. Swept v3-v9 match with 0 missing exports (`6`/`6.0`/`6.6` `UNSWEPT`, checked against `src/mss.h`). v6.x filters/samples are full; v8/v9 events/soundbanks track instances silently (mixer output pending).
