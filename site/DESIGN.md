# The OpenMiles design system

Covers the README header, the landing page (`/`) and the state machine atlas
(`/atlas/`), published at <https://maci0.github.io/openmiles/>.

## Idea

`mss32.dll` is a 32-bit Windows file from the Windows 95 and 98 years. The site
looks like the software it shipped beside: grey dialogs, one-pixel bevels, a
teal desktop, a help viewer. It is quiet, small and useful, as those programs
were. The landing page is a few windows on a desktop; the atlas is the help
file.

Era-correct, not a parody. No fake crashes, no assistant characters, no
scanlines, no pixel blur, no joke dialogs. Never use Microsoft's logos, icons,
sounds or product art, nor RAD's; every icon here is our own drawing.

## Logo

The seven-bar waveform with the OpenMiles name: `docs/logo-light.svg` on light,
`docs/logo-dark.svg` on dark. The app icon is `docs/icon.svg`. Both are fixed.
Never redraw, recolour, animate or crop them, and never put the logo on teal or
on face grey: give it a white (or near-black) field. The blue to green gradient
belongs to the logo alone; the title bar is the only other gradient.

## Parts

`shared/tokens.css` holds the colours, the type and the window chrome. Use its
classes before writing new ones.

- **Window** `.window`: raised frame, `.title-bar`, then a `.window-body`.
- **Field** `.field`: sunken white area for anything read or chosen from.
- **Button** `.button`: raised; pressed is sunken and shifts its label by 1 px.
- **Group** `.group`: etched line with a caption, for related controls.
- **Status bar** `.status-bar`: sunken cells at the foot of a window.
- **Tabs** `.tabs`: property sheet tabs.

Corners are square. Depth comes from the bevels, never from a blurred shadow.
A control that cannot be used does not look usable: draw no minimise, maximise
or close button that does nothing.

## Colour

Face grey, white fields, black text, navy selection, teal desktop. Meaning may
use the sixteen VGA colours, in small areas such as a 12 px swatch or a
diagram line, never as a page background. Colour is never the only signal.

The atlas also has a dark scheme: the same bevels on charcoal.

## Type

- **Arimo**, drawn to the widths of Arial, for everything. Regular and bold.
- **Cousine**, drawn to the widths of Courier New, for code and identifiers.

Interface text is 14 px, reading text 16 px at 65 to 75 characters. Headings
stay small, 20 to 28 px, bold: a dialog does not shout. No tracking tricks, no
all capitals.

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

WCAG AA, visible focus (dotted rectangle inside the control, plus an outline
where that is hard to see), keyboard access everywhere, touch targets of 44 px
on coarse pointers, 320 px to 2560 px with no horizontal page scroll. Content
reads without scripts. No external requests and no analytics.
