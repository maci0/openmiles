# OpenMiles Dependencies

Vendored single-header C libraries in `deps/` (no package manager). `SHA256SUMS` covers the patched bytes; reapply local patches after any upstream swap.

## miniaudio.h
- **Package:** miniaudio
- **Version:** v0.11.25
- **Source:** https://github.com/mackron/miniaudio
- **Commit:** `9634bedb5b5a2ca38c1ee7108a9358a4e233f14d` (tag `0.11.25`)
- **Purpose:** Cross-platform audio playback, mixing, and 3D spatialization.
- **License:** MIT-0 / Public Domain (Dual-licensed)
- **Nested code (same grant):** `dr_wav` v0.14.5, `dr_flac` v0.13.3, `dr_mp3` v0.7.3 (`ma_dr_*`), `c89atomic` (unversioned, `c89atomic.h` markers).
- **Local patches (tested in `src/main_test.zig` `vendored PCM conversion`; keep out-of-range lanes in the 8-wide batch):** `ma_pcm_f32_to_s16__sse2`/`__neon` clamp to `[-1, 1]` before scaling by 32767; `ma_pcm_u8_to_s32__reference` shifts unsigned; `ma_gainer_process_pcm_frames_internal` interpolates `smooth - t`, offsets flat path by whole frames, steps stereo/5.1 SSE2 unrolls twice per 2 frames, and carries scalar gain past the loop; `c_impl.c` defines `MA_NO_AVX2`.

## tsf.h (TinySoundFont)
- **Package:** TinySoundFont
- **Version:** v0.9
- **Source:** https://github.com/schellingb/TinySoundFont
- **Commit:** `790a219810cb0fca5defa8cdbd88e2487e5efc7a` (last upstream commit touching `tsf.h`)
- **Purpose:** SoundFont (SF2) software synthesis.
- **License:** MIT
- **Attribution:** Credits SFZero (2012 Steve Folta) under the same MIT banner.
- **Local patches:** `size_t` overflow checks on file-controlled allocations (hydra, presets, regions, `smpl`); missing `phdr` refused; terminal `GenInstrument` and out-of-bounds `GenSampleID` skipped in count and build.

## tml.h (TinyMidiLoader)
- **Package:** TinyMidiLoader
- **Version:** v0.7
- **Source:** https://github.com/schellingb/TinySoundFont
- **Commit:** `472abcff8be97ff23f8196412041624fc3e34ce4` (last upstream commit touching `tml.h`)
- **Purpose:** MIDI file parsing.
- **License:** Zlib
- **Local patches:** `size_t` overflow check on message-array growth; header check refuses zero division (ticks/beat) as well as zero tracks.

## tsf_tml.h, windows_stub.h
Both are first-party (not vendored): `tsf_tml.h` is the `addTranslateC` unit; `windows_stub.h` lets C tests compile on Linux. Recorded in `SHA256SUMS` to catch stray edits.

## Verification, SBOM & Update Checklist

`scripts/check_vendored.py` (in `make lint`) checks `SHA256SUMS`, 40-hex commits, `https` approved `SOURCE_HOSTS` (`github.com`; changing upstream host requires editing `SOURCE_HOSTS`), header-stated versions (`MA_VERSION_*` or line-1 banner), and `README.md` table parity; unlisted files and subdirectories in `deps/` are rejected. `scripts/gen_sbom.py` builds `SBOM.cdx.json` (timestamps/serials omitted for reproducibility; `make check-sbom` rejects drift).

1. Fetch by commit ID (never branch/tag) from approved `SOURCE_HOSTS`; record **Package**, **Version**, and **Commit**.
2. Confirm version from header macros/banner and diff against current copy.
3. Verify license is in `GPL_COMPATIBLE` (`scripts/gen_sbom.py`; adding an id is a deliberate decision, not a way to silence the gate; ships under GPL-2.0-or-later).
4. Run `scripts/check_vendored.py --update`, update `README.md` dependency table, run `scripts/gen_sbom.py` in the same commit, and review the digest and SBOM diffs.
