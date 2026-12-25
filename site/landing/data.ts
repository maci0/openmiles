// The catalogue. Export counts are the rows of the table in src/main.zig that
// each -Dmss-version emits; landing.test.ts recounts them. Eras and additions
// follow docs/MSS_VERSION_HISTORY.md and the README version table.

export interface Pressing {
  readonly version: string;
  /** Encoding used by src/main.zig (major * 10 + minor). */
  readonly encoded: number;
  readonly ink: string;
  /** Text colour on `ink`, from the sleeve table in DESIGN.md. */
  readonly text: "ink" | "stock";
  readonly era: string;
  readonly adds: string;
  readonly targets: string;
  readonly exports: number;
  readonly reference: string;
  readonly note?: string;
}

export const PRESSINGS: readonly Pressing[] = [
  {
    version: "3", encoded: 30, ink: "marigold", text: "ink",
    era: "The mid 90s",
    adds: "The first Miles Sound System by that name: samples, streams, MIDI, CD audio and timers.",
    targets: "DOS, Windows 3.1 and Windows 95",
    exports: 164, reference: "3.6a",
  },
  {
    version: "4", encoded: 40, ink: "cobalt", text: "stock",
    era: "The late 90s",
    adds: "DLS instrument banks, positions in milliseconds, ADPCM, probes for WAV and file types, and MIDI to XMIDI conversion.",
    targets: "Windows 95 and 98",
    exports: 209, reference: "4.0g",
  },
  {
    version: "5", encoded: 50, ink: "viridian", text: "stock",
    era: "Around 1999",
    adds: "Plugins, through the RIB provider system and ASI codecs. 3D audio.",
    targets: "Windows 98 and 2000",
    exports: 285, reference: "5.0b",
  },
  {
    version: "6.1", encoded: 61, ink: "rose", text: "ink",
    era: "The 6 line, around 2002",
    adds: "A fuller filter API, and an input API that records.",
    targets: "Windows XP, PlayStation 2 and Xbox",
    exports: 350, reference: "6.1d",
  },
  {
    version: "6.5", encoded: 65, ink: "lime", text: "ink",
    era: "Later in the 6 line",
    adds: "Low-pass cutoff controls, and level and exclusion calls for each stream.",
    targets: "Windows XP, PlayStation 2 and Xbox",
    exports: 361, reference: "6.5h",
  },
  {
    version: "7", encoded: 70, ink: "sky", text: "ink",
    era: "Around 2006",
    adds: "One sample API for 2D and 3D, reverb for the master and the speakers, and DSP stages.",
    targets: "Xbox 360, PlayStation 3 and Wii",
    exports: 329, reference: "7.0k",
  },
  {
    version: "8", encoded: 80, ink: "plum", text: "stock",
    era: "Around 2010",
    adds: "The event system and soundbanks, channel levels, and file access from memory.",
    targets: "Windows 7, iOS and Android",
    exports: 306, reference: "8.0e",
    note: "OpenMiles tracks events but does not play them yet.",
  },
  {
    version: "9", encoded: 90, ink: "vermilion", text: "ink",
    era: "Around 2013",
    adds: "The Miles event and variable calls, environment presets, and 64-bit counters.",
    targets: "PlayStation 4 and Xbox One",
    exports: 391, reference: "9.1d",
    note: "This is the default build, and the one in the zip.",
  },
];

export const buildCommand = (version: string): string =>
  `zig build -Dtarget=x86-windows -Doptimize=ReleaseFast -Dmss-version=${version}`;
