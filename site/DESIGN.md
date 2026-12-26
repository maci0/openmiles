# The OpenMiles design system

Covers the README header, the landing page (`/`) and the state machine atlas
(`/atlas/`), published at <https://maci0.github.io/openmiles/>.

## Idea

`mss32.dll` is a 32-bit Windows file from the years of Windows 95 to Windows
2000. The site looks like the software it shipped beside: warm grey windows,
one-pixel bevels, a blue desktop, a help viewer. It is quiet, small and useful,
as those programs were. The landing page is a few windows on a desktop with a
working taskbar; the atlas is the help file.

Era-correct, not a parody. No fake crashes, no assistant characters, no
scanlines, no pixel blur, no joke dialogs. Never use Microsoft's logos, icons,
sounds or product art, nor RAD's. Icons come from win2kcss, whose icons are
original drawings.

## Logo

The seven-bar waveform with the OpenMiles name: `docs/logo-light.svg` on light,
`docs/logo-dark.svg` on dark. The app icon is `docs/icon.svg`. Both are fixed.
Never redraw, recolour, animate or crop them, and never put the logo on the
desktop blue or on face grey: give it a white (or near-black) field. The blue
to green gradient belongs to the logo alone; title bars are the only other
gradient.

## Parts

Windows, title bars, buttons, fields, lists, trees, menus, the taskbar and the
icons are [win2kcss](https://github.com/maci0/win2kcss) (MIT), pinned to a
commit in `package.json`. Its [documentation](https://maci0.github.io/win2kcss/docs/)
lists every class.

- `shared/win2k.ts` names the sheets and icons the site uses and copies them
  into the build. Add an icon there before using it.
- `shared/site.css` holds the fonts, the text sizes and the resets.
- `landing/style.css` and `atlas/atlas.css` hold layout, the oscilloscope and
  the diagrams.

A missing or broken component is fixed in win2kcss, then the pin moves. Do not
restyle `win2k-` classes here beyond size and position.

Corners are square. Depth comes from the bevels, never from a blurred shadow.
A control that cannot be used does not look usable: draw no minimise, maximise
or close button that does nothing. The close button of the atlas leads back to
the landing page.

## Colour

The `--sys-*` properties of win2kcss: face grey, white fields, black text, navy
selection, blue desktop (`#3a6ea5`). Other colours keep to small areas such as
an icon or a diagram line. Colour is never the only signal.

The atlas also has a dark scheme, the class `win2k-dark`.

## Type

- **Tahoma** for the interface where the system has it, else **Arimo**, drawn
  to the widths of Arial. Arimo is served with the site.
- **Cousine**, drawn to the widths of Courier New, for code and identifiers.
- Diagrams always use Arimo and Cousine: their boxes are measured at build time.

Interface text is 13 px, reading text 15 px at up to about 75 characters.
Headings stay small, 15 to 22 px, bold: a dialog does not shout. No tracking
tricks, no all capitals.

## Voice

Plain and exact, like a good readme.txt. Every number comes from the
repository. State limits as plainly as features. No em dashes, exclamation
marks or marketing adjectives. Say that OpenMiles is not affiliated with RAD
Game Tools or Epic Games.

## Motion

State changes are instant, as they were. Motion is only for sound that is
playing or a machine that is running. `prefers-reduced-motion` stills it. Sound
never plays without a click.

## Floor

WCAG AA, visible focus, keyboard access everywhere, touch targets of 44 px on
coarse pointers, 320 px to 2560 px with no horizontal page scroll. Forced
colors keep every label and selection readable. Content reads without scripts.
No external requests and no analytics.
