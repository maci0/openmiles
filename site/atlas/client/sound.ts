// Each state has a pitch, so a run can be heard. Silent until the reader turns it on.
import type { Machine } from "../schema.ts";

const SCALE = [0, 3, 5, 7, 10];
let context: AudioContext | undefined;

function pitch(machine: Machine, state: string): number {
  const i = Math.max(0, machine.states.findIndex((s) => s.id === state));
  const step = (machine.states.length - 1 - i) % 15;
  return 146.83 * 2 ** (((SCALE[step % 5] as number) + 12 * Math.floor(step / 5)) / 12);
}

export function play(machine: Machine, states: string[]): void {
  context ??= new AudioContext();
  const c = context;
  if (c.state === "suspended") c.resume();
  states.slice(0, 16).forEach((state, i) => {
    const at = c.currentTime + 0.02 + i * 0.13;
    const tone = c.createOscillator();
    const level = c.createGain();
    tone.type = "triangle";
    tone.frequency.value = pitch(machine, state);
    level.gain.setValueAtTime(0, at);
    level.gain.linearRampToValueAtTime(0.16, at + 0.008);
    level.gain.exponentialRampToValueAtTime(0.0005, at + 0.5);
    tone.connect(level).connect(c.destination);
    tone.start(at);
    tone.stop(at + 0.52);
  });
}
