# OpenMiles Dependencies

OpenMiles uses single-file C headers as dependencies.

## miniaudio.h
- **Package:** miniaudio
- **Version:** v0.11.25
- **Source:** https://github.com/mackron/miniaudio
- **Commit:** `9634bedb5b5a2ca38c1ee7108a9358a4e233f14d` (tag `0.11.25`)
- **Purpose:** Cross-platform audio playback, mixing, and 3D spatialization.
- **License:** MIT-0 / Public Domain (Dual-licensed)
- **Local patches** (covered by `SHA256SUMS` and bit-exact tests in
  `src/main_test.zig`; reapply after any upstream swap):
  - `ma_pcm_f32_to_s16__sse2`/`__neon`: clip each lane to `[-1, 1]` before
    scaling by 32767 to match the scalar reference (unpatched pack saturation
    maps `< -1` to -32768 instead of -32767). Keep the `vendored PCM conversion`
    test covering out-of-range lanes in the 8-wide batch.
  - `ma_pcm_u8_to_s32__reference`: shift in unsigned arithmetic, not on a
    negative value.
  - `ma_gainer_process_pcm_frames_internal`: interpolate remaining window
    (`smooth - t`, not `t - smooth`), offset the flat path by whole frames, and
    step stereo/5.1 SSE2 unrolls twice per two-frame iteration with scalar gain
    carried past the loop.
  - `src/bindings/c_impl.c` defines `MA_NO_AVX2`: no AVX2 form ships.

## tsf.h (TinySoundFont)
- **Package:** TinySoundFont
- **Version:** v0.9
- **Source:** https://github.com/schellingb/TinySoundFont
- **Commit:** `790a219810cb0fca5defa8cdbd88e2487e5efc7a`
- **Purpose:** SoundFont (SF2) software synthesis.
- **License:** MIT

## tml.h (TinyMidiLoader)
- **Package:** TinyMidiLoader
- **Version:** v0.7
- **Source:** https://github.com/schellingb/TinySoundFont
- **Commit:** `472abcff8be97ff23f8196412041624fc3e34ce4`
- **Purpose:** MIDI file parsing.
- **License:** Zlib

## tsf_tml.h, windows_stub.h
Both are first-party, not vendored: `tsf_tml.h` is the `addTranslateC` unit in
`build.zig`; `windows_stub.h` lets C tests compile on Linux. Listed in
`SHA256SUMS` to catch stray edits.

## Updating
No package manager resolves these headers; follow the checklist below.
Include the upstream **Package** name (e.g. `TinyMidiLoader` for `tml.h`) for
CVE databases and license scanners.

## SBOM
`scripts/gen_sbom.py` builds `SBOM.cdx.json` from the entries above,
`SHA256SUMS`, and `scripts/requirements.txt` pins/digests. `make check-sbom`
(in `make lint`) regenerates it in memory and fails on drift (including
skipping step 8). Timestamps and serial numbers are omitted for byte-for-byte
release archive reproducibility across timezones.

## Vendored file checksums
In `make lint`, `scripts/check_vendored.py` verifies `SHA256SUMS`, a 40-hex
upstream commit, and an `https` **Source** on an approved host
(`SOURCE_HOSTS`, currently `github.com`). Changing upstream host requires
editing `SOURCE_HOSTS`.

Unlisted files and subdirectories in `deps/` are rejected (`--update` also
refuses subdirectories), because `build.zig` adds `deps/` to the translate-C
include path.

**Version** is checked against the header itself and copied into
`SBOM.cdx.json` for advisory matching. `tsf.h` (`v0.9`) and `tml.h` (`v0.7`)
have no version macro; their versions come from line 1, and their commits are
the last upstream commits touching them, verified byte-for-byte.

Update checklist:
1. Fetch by commit ID, never by branch/tag, and record it beside **Version**.
2. Download only from the upstream URLs above (`SOURCE_HOSTS`).
3. Confirm **Version** from `MA_VERSION_MAJOR/MINOR/REVISION` (`miniaudio.h`)
   or the line-1 banner (`tsf.h`, `tml.h`).
4. Diff against the current copy to spot unexpected changes.
5. Check **License** first: vendored headers ship under GPL-2.0-or-later, and
   `scripts/gen_sbom.py` rejects ids outside `GPL_COMPATIBLE`. Adding an id is
   a deliberate decision, not a way to silence the gate.
6. Run `scripts/check_vendored.py --update` in the swap commit and review the
   digest diff.
7. Update version, upstream, and license in the `README.md` dependency table
   (`scripts/check_vendored.py` rejects mismatches).
8. Run `scripts/gen_sbom.py` in the same commit and review the diff.
