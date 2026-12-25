// The order of the contents tree, with one of the sixteen VGA colours (by its CSS name) for the
// swatch beside each name.
export type Subsystem = { id: string; name: string; colour: string; about: string };

export const SUBSYSTEMS: Subsystem[] = [
  { id: "system", name: "System", colour: "gray", about: "Startup, shutdown, clocks and the bookkeeping every other handle leans on." },
  { id: "digital", name: "Digital", colour: "blue", about: "The output driver and the voices that play samples through it." },
  { id: "stream", name: "Streams", colour: "teal", about: "Music and speech read from disk in pieces while they play." },
  { id: "spatial", name: "3D", colour: "purple", about: "Voices placed around a listener: distance, cones, Doppler and movement." },
  { id: "events", name: "Events", colour: "red", about: "The event system of Miles 8 and 9: text steps in, queued actions and sound instances out." },
  { id: "soundbank", name: "Sound banks", colour: "maroon", about: "Soundbank files: loading them, and finding the events, sounds and presets inside." },
  { id: "midi", name: "MIDI", colour: "green", about: "Sequences, the synthesizer behind them and the SoundFonts it plays." },
  { id: "timer", name: "Timers", colour: "olive", about: "Background threads that call a game back at a fixed rate." },
  { id: "quick", name: "Quick", colour: "yellow", about: "One call to load a sound, one call to play it." },
  { id: "capture", name: "Capture", colour: "fuchsia", about: "Recording from an input device into the game's own buffers." },
  { id: "files", name: "Files", colour: "navy", about: "Reading and writing whole files, a game's own file functions, and the debug log." },
  { id: "plugins", name: "Plugins", colour: "lime", about: "Codecs and filters from outside: which files may load, and who still uses them." },
  { id: "redbook", name: "Redbook", colour: "aqua", about: "The CD audio calls, answered by a drive that is present and silent." },
];

export function subsystem(id: string): Subsystem {
  return SUBSYSTEMS.find((s) => s.id === id) ?? { id, name: id.charAt(0).toUpperCase() + id.slice(1), colour: "silver", about: "" };
}

export const subsystemOrder = (id: string) => {
  const i = SUBSYSTEMS.findIndex((s) => s.id === id);
  return i < 0 ? SUBSYSTEMS.length : i;
};
