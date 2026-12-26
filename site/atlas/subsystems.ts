// The order of the contents tree, with the win2kcss icon beside each name.
export type Subsystem = { id: string; name: string; icon: string; about: string };

export const SUBSYSTEMS: Subsystem[] = [
  { id: "system", name: "System", icon: "computer", about: "Startup, shutdown, clocks and the bookkeeping every other handle leans on." },
  { id: "digital", name: "Digital", icon: "speaker", about: "The output driver and the voices that play samples through it." },
  { id: "stream", name: "Streams", icon: "file-audio", about: "Music and speech read from disk in pieces while they play." },
  { id: "spatial", name: "3D", icon: "sound", about: "Voices placed around a listener: distance, cones, Doppler and movement." },
  { id: "events", name: "Events", icon: "script", about: "The event system of Miles 8 and 9: text steps in, queued actions and sound instances out." },
  { id: "soundbank", name: "Sound banks", icon: "folder-music", about: "Soundbank files: loading them, and finding the events, sounds and presets inside." },
  { id: "midi", name: "MIDI", icon: "piano", about: "Sequences, the synthesizer behind them and the SoundFonts it plays." },
  { id: "timer", name: "Timers", icon: "clock", about: "Background threads that call a game back at a fixed rate." },
  { id: "quick", name: "Quick", icon: "run", about: "One call to load a sound, one call to play it." },
  { id: "capture", name: "Capture", icon: "microphone", about: "Recording from an input device into the game's own buffers." },
  { id: "files", name: "Files", icon: "files", about: "Reading and writing whole files, a game's own file functions, and the debug log." },
  { id: "plugins", name: "Plugins", icon: "plug", about: "Codecs and filters from outside: which files may load, and who still uses them." },
  { id: "redbook", name: "Redbook", icon: "cd-audio", about: "The CD audio calls, answered by a drive that is present and silent." },
];

export function subsystem(id: string): Subsystem {
  return SUBSYSTEMS.find((s) => s.id === id) ?? { id, name: id.charAt(0).toUpperCase() + id.slice(1), icon: "folder", about: "" };
}

export const subsystemOrder = (id: string) => {
  const i = SUBSYSTEMS.findIndex((s) => s.id === id);
  return i < 0 ? SUBSYSTEMS.length : i;
};
