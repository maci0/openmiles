# OpenMiles Dependencies

OpenMiles uses single-file C headers as dependencies.

## miniaudio.h
- **Package:** miniaudio
- **Version:** v0.11.25
- **Source:** https://github.com/mackron/miniaudio
- **Commit:** `9634bedb5b5a2ca38c1ee7108a9358a4e233f14d` (tag `0.11.25`)
- **Purpose:** Cross-platform audio playback, mixing, and 3D spatialization.
- **License:** MIT-0 / Public Domain (Dual-licensed)
- **Bundled nested code:** [dr_wav](https://github.com/mackron/dr_libs)
  v0.14.5, [dr_flac](https://github.com/mackron/dr_libs) v0.13.3, and
  [dr_mp3](https://github.com/mackron/dr_libs) v0.7.3 as `ma_dr_*` sections,
  plus [c89atomic](https://github.com/mackron/c89atomic) (unversioned; its
  `c89atomic.h` begin/end markers bound the `ma_atomic_*` section). No
  separate license banner, so the grant above covers them; the version
  macros and markers are the SBOM record (`scripts/gen_sbom.py`).
- **Local patches:** The digest in `SHA256SUMS` covers the patched
  bytes; reapply these after any upstream swap. Each is covered by a
  bit-exact test in `src/main_test.zig` (the `vendored PCM conversion`
  tests; keep out-of-range lanes in the 8-wide batch):
  `ma_pcm_f32_to_s16__sse2`/`__neon` clip each lane to [-1, 1] before
  scaling by 32767, matching the scalar reference where a bare
  saturating pack maps below -1 to -32768 instead of -32767;
  `ma_pcm_u8_to_s32__reference` shifts in unsigned arithmetic, not on
  a negative value; `ma_gainer_process_pcm_frames_internal`
  interpolates the remaining window (`smooth - t`, not `t - smooth`),
  offsets the flat path by whole frames, and steps the stereo/5.1
  SSE2 unrolls twice per two-frame iteration with the scalar gain
  carried past the loop. `src/bindings/c_impl.c` defines `MA_NO_AVX2`:
  no AVX2 form ships.

## tsf.h (TinySoundFont)
- **Package:** TinySoundFont
- **Version:** v0.9
- **Source:** https://github.com/schellingb/TinySoundFont
- **Commit:** `790a219810cb0fca5defa8cdbd88e2487e5efc7a`
- **Purpose:** SoundFont (SF2) software synthesis.
- **License:** MIT
- **Bundled attribution:** The header banner credits SFZero
  (Copyright (C) 2012 Steve Folta) as its basis, under the file's MIT
  banner above; no separate SFZero grant or version is stated in the
  shipped bytes, so none is inventoried apart from TinySoundFont.
- **Local patches:** The digest in `SHA256SUMS` covers the patched
  bytes; reapply after any upstream swap. Each allocation sized by a
  file-controlled count (hydra chunk tables, preset and region arrays,
  the `smpl` float conversion) refuses a count whose byte size overflows
  `size_t` instead of mallocating undersized on 32-bit, and a missing
  `phdr` table refuses the load instead of a negative preset count.
  A `GenInstrument` naming the terminal inst record and a `GenSampleID`
  past the shdr table are skipped in both the region count and the
  build: upstream dereferenced both as table entries and read heap
  past the allocation as sample bounds.

## tml.h (TinyMidiLoader)
- **Package:** TinyMidiLoader
- **Version:** v0.7
- **Source:** https://github.com/schellingb/TinySoundFont
- **Commit:** `472abcff8be97ff23f8196412041624fc3e34ce4`
- **Purpose:** MIDI file parsing.
- **License:** Zlib
- **Local patches:** The digest in `SHA256SUMS` covers the patched
  bytes; reapply after any upstream swap. The message-array growth
  refuses a count whose byte size overflows `size_t` instead of
  reallocating undersized on 32-bit and writing the next event past it.
  The header check refuses zero division (ticks per beat), not only
  zero tracks: upstream's `&&` admitted it, and the milliseconds-per-tick
  division by zero makes the event-time cast undefined.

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
