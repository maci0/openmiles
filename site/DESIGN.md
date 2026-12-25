# Reissue: the OpenMiles design system

Covers the logo, the README header, the landing page (`/`) and the state
machine atlas (`/atlas/`), published at <https://maci0.github.io/openmiles/>.

## Idea

OpenMiles is a reissue label for one lost catalogue: the Miles Sound System.
Every surface is a piece of mid-century record packaging: one or two flat spot
inks, cropped oversized type, a lot of paper, one odd decision per sleeve.
Each `-Dmss-version` is a sleeve in the series. The atlas is the liner notes.

The printing language is general (two-ink offset, 1955 to 1968). Never copy a
real label's logo, a real cover, a musician's likeness or a real title.

## Audience

1. Someone whose old Windows game has no sound. They need the zip and four
   steps, within one screen of arriving.
2. A modder or preservationist checking whether their Miles version is covered.
3. A contributor who wants to know how a handle behaves. They go to the atlas.

## Voice

Plain, dry, exact. Sleeve-note confidence, never hype. Every number comes from
the repository. State limits as plainly as features: soundbank events are
tracked but silent, Redbook is a present but silent drive, Ogg Vorbis needs an
external plugin. No em dashes, no exclamation marks, no marketing adjectives,
no kicker or eyebrow label above a heading. Not affiliated with RAD Game Tools
or Epic Games; say so in the colophon.

## Mark

**The five-bar M.** Five vertical bars on one baseline, square ends, equal
widths, gap = 1/2 bar width. Heights: 100, 74, 48, 74, 100 percent of the mark.
Bars hang from the *baseline*, so the dip in the middle draws an M and reads as
a level meter at the same time. The third (shortest) bar is the spot ink; the
other four are ink or stock. No gradient, gloss, radius, glow or tile shading.
The mark may move: bars are levels, so audio may drive heights, and rest is the
M. The wordmark is OPENMILES in Archivo 900 at condensed width, tight, with the
five-bar M replacing the letter M at cap height.

## Ink

Tokens live in `shared/tokens.css`. Flat fills only: no gradients, glows, glass
or soft-shadowed cards. Overprint (`mix-blend-mode: multiply`) is the one way
two inks may mix. A surface uses stock, ink and at most two spots. Sections are
full-bleed fields of ink, not cards on a background.

| Sleeve | Token | On it |
|--------|-------|-------|
| 3 | `--marigold` | ink |
| 4 | `--cobalt` | stock |
| 5 | `--viridian` | stock |
| 6.1 | `--rose` | ink |
| 6.5 | `--lime` | ink |
| 7 | `--sky` | ink |
| 8 | `--plum` | stock |
| 9 (default) | `--vermilion` | ink |

`--vermilion` is the brand spot. Small text on vermilion is ink, never stock.

## Type

- **Archivo** (variable, `wdth` 62 to 125, `wght` 100 to 900) does nearly
  everything. Display is extreme on purpose: 900 weight at 62 width huge and
  cropped, or 125 width small and airy. Never the middle for display.
- **Besley** (a Clarendon) is the second voice: sleeve credits, pull lines,
  numerals. Sparingly.
- **Martian Mono** only for code, identifiers, offsets and measurements.
- Lower case is welcome in display. Tracking floor -0.04em. Body 65 to 75ch.

## Composition

A hard 12-column grid that a few elements break on purpose. Type runs to or off
the edge. Asymmetry over centring. Vary the density between sections. Sleeve art
is drawn from real data (export counts, wave shapes, state graphs), as SVG.

## Motion

One authored moment per page, tied to sound or state. The rest is quick and
mechanical (120 to 220 ms, `--ease`). Content is visible without scripts.
`prefers-reduced-motion` gets a still composition. Sound never plays without a
click.

## Floor

WCAG AA, visible focus rings, keyboard access everywhere, 320 px to 2560 px
with no horizontal page scroll, themed selection, scrollbars and form controls,
tabular numerals in data. No external requests: fonts, scripts and images are
self-hosted. No analytics.
