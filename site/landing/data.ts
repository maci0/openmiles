// The swept releases. Export counts are the rows of the table in src/main.zig
// that each -Dmss-version emits; landing.test.ts recounts them. Years and
// additions follow docs/MSS_VERSION_HISTORY.md and the README version table.

export interface Release {
  readonly version: string;
  /** Encoding used by src/main.zig (major * 10 + minor). */
  readonly encoded: number;
  readonly era: string;
  readonly adds: string;
  readonly exports: number;
  readonly reference: string;
}

export const RELEASES: readonly Release[] = [
  { version: "3", encoded: 30, era: "Mid 90s", exports: 164, reference: "3.6a",
    adds: "Samples, streams, MIDI, CD audio and timers" },
  { version: "4", encoded: 40, era: "Late 90s", exports: 209, reference: "4.0g",
    adds: "DLS instrument banks, positions in milliseconds, ADPCM" },
  { version: "5", encoded: 50, era: "Around 1999", exports: 285, reference: "5.0b",
    adds: "Codec plugins and 3D audio" },
  { version: "6.1", encoded: 61, era: "Around 2002", exports: 350, reference: "6.1d",
    adds: "A fuller filter API, and recording" },
  { version: "6.5", encoded: 65, era: "Later 6 line", exports: 361, reference: "6.5h",
    adds: "Low-pass cutoff, and level calls for each stream" },
  { version: "7", encoded: 70, era: "Around 2006", exports: 329, reference: "7.0k",
    adds: "One sample API for 2D and 3D, and master reverb" },
  { version: "8", encoded: 80, era: "Around 2010", exports: 306, reference: "8.0e",
    adds: "Events and soundbanks" },
  { version: "9", encoded: 90, era: "Around 2013", exports: 391, reference: "9.1d",
    adds: "Miles event calls, environment presets, 64-bit counters" },
];
