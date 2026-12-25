// The shelf order of the atlas, with the ink each subsystem is printed in.
export type Subsystem = { id: string; name: string; ink: string; about: string };

export const SUBSYSTEMS: Subsystem[] = [
  { id: "system", name: "System", ink: "ink", about: "Startup, shutdown, clocks and the bookkeeping every other handle leans on." },
  { id: "digital", name: "Digital", ink: "vermilion", about: "The output driver and the voices that play samples through it." },
  { id: "stream", name: "Streams", ink: "marigold", about: "Music and speech read from disk in pieces while they play." },
  { id: "spatial", name: "3D", ink: "cobalt", about: "Voices placed around a listener: distance, cones, Doppler and movement." },
  { id: "events", name: "Events", ink: "sky-on-rose", about: "The event system of Miles 8 and 9: text steps in, queued actions and sound instances out." },
  { id: "soundbank", name: "Sound banks", ink: "sky-on-lime", about: "Soundbank files: loading them, and finding the events, sounds and presets inside." },
  { id: "midi", name: "MIDI", ink: "plum", about: "Sequences, the synthesizer behind them and the SoundFonts it plays." },
  { id: "timer", name: "Timers", ink: "sky", about: "Background threads that call a game back at a fixed rate." },
  { id: "quick", name: "Quick", ink: "rose", about: "One call to load a sound, one call to play it." },
  { id: "capture", name: "Capture", ink: "viridian", about: "Recording from an input device into the game's own buffers." },
  { id: "files", name: "Files", ink: "rose-on-lime", about: "Reading and writing whole files, a game's own file functions, and the debug log." },
  { id: "plugins", name: "Plugins", ink: "sky-on-vermilion", about: "Codecs and filters from outside: which files may load, and who still uses them." },
  { id: "redbook", name: "Redbook", ink: "lime", about: "The CD audio calls, answered by a drive that is present and silent." },
];

const SPARE = ["marigold", "cobalt", "viridian", "plum", "vermilion", "rose", "lime", "sky"];

export function subsystem(id: string): Subsystem {
  const known = SUBSYSTEMS.find((s) => s.id === id);
  if (known) return known;
  const sum = [...id].reduce((n, c) => n + c.charCodeAt(0), 0);
  return { id, name: id.charAt(0).toUpperCase() + id.slice(1), ink: SPARE[sum % SPARE.length] as string, about: "" };
}

export const shelfOrder = (id: string) => {
  const i = SUBSYSTEMS.findIndex((s) => s.id === id);
  return i < 0 ? SUBSYSTEMS.length : i;
};
