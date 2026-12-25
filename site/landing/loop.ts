// "Drop-in", the page's loop: sixteen bars written for this page and rendered
// here from arithmetic. Two-operator FM voices, the kind a mid-90s sound card
// had, plus synthesised drums. No recordings.

export const RATE = 44100;
const BPM = 112;
const BARS = 16;
const STEP = 60 / BPM / 4;
/** Seconds of the second pass kept after the first, so tails cross the seam. */
const TAIL = 2.4;
const SWING = 0.14;

export const LOOP_SECONDS = BARS * 16 * STEP;
export const BAR_SECONDS = 16 * STEP;

export interface Loop {
  readonly left: Float32Array<ArrayBuffer>;
  readonly right: Float32Array<ArrayBuffer>;
  /** Loop region, seconds. Playback enters at 0 and repeats this region. */
  readonly loopStart: number;
  readonly loopEnd: number;
}

type Note = readonly [step: number, midi: number, length: number];

interface Chord {
  readonly root: number;
  readonly fifth: number;
  /** Rootless voicing, played by the electric piano and the strings. */
  readonly voicing: readonly number[];
}

const chord = (root: number, fifth: number, ...voicing: number[]): Chord => ({
  root,
  fifth,
  voicing,
});

const Dm9 = chord(38, 45, 53, 57, 60, 64);
const BbM7 = chord(34, 41, 53, 57, 62, 65);
const Gm9 = chord(31, 38, 53, 58, 62, 69);
const A7 = chord(33, 40, 55, 58, 61, 65);
const FM7 = chord(29, 36, 52, 57, 60, 67);
const EbM7 = chord(39, 46, 55, 58, 62, 65);
const C6 = chord(36, 43, 52, 57, 62, 67);
const Am7 = chord(33, 40, 52, 55, 60, 64);
const C7 = chord(36, 43, 52, 58, 62, 69);

const CHANGES = [
  Dm9, BbM7, Gm9, A7, Dm9, FM7, EbM7, A7,
  BbM7, C6, Am7, Dm9, Gm9, C7, EbM7, A7,
] as const;

const TUNE: readonly (readonly Note[])[] = [
  [[2, 69, 2], [4, 74, 2], [6, 77, 3], [9, 76, 1], [10, 74, 2], [12, 76, 4]],
  [[2, 74, 2], [4, 77, 2], [6, 81, 3], [9, 79, 1], [10, 77, 2], [12, 74, 4]],
  [[2, 70, 2], [4, 74, 2], [6, 79, 3], [9, 77, 1], [10, 74, 2], [12, 81, 4]],
  [[0, 79, 2], [2, 77, 2], [4, 76, 4], [8, 73, 3], [11, 76, 1], [12, 82, 2], [14, 81, 2]],
  [[0, 77, 6], [8, 69, 2], [10, 74, 2], [12, 77, 2], [14, 79, 2]],
  [[0, 81, 6], [6, 79, 1], [7, 77, 1], [8, 72, 4], [12, 76, 2], [14, 77, 2]],
  [[0, 79, 4], [4, 82, 4], [8, 77, 4], [12, 74, 2], [14, 75, 2]],
  [[0, 76, 6], [6, 73, 2], [8, 69, 5]],
  [[0, 74, 10], [12, 77, 2], [14, 74, 2]],
  [[0, 76, 10], [12, 79, 2], [14, 76, 2]],
  [[0, 84, 4], [4, 81, 4], [8, 79, 4], [12, 76, 4]],
  [[0, 77, 3], [3, 76, 3], [6, 74, 9]],
  [[2, 70, 2], [4, 74, 2], [6, 77, 2], [8, 81, 4], [12, 79, 4]],
  [[2, 70, 2], [4, 76, 2], [6, 79, 2], [8, 82, 4], [12, 81, 2], [14, 79, 2]],
  [[0, 79, 3], [3, 77, 3], [6, 75, 2], [8, 74, 4], [12, 70, 4]],
  [[0, 73, 4], [4, 76, 4], [8, 79, 2], [10, 77, 2], [12, 76, 2], [14, 73, 1]],
];

const hz = (midi: number): number => 440 * 2 ** ((midi - 69) / 12);

const TABLE = 16384;
const SINE = Float32Array.from({ length: TABLE }, (_, i) => Math.sin((i / TABLE) * Math.PI * 2));
/** Sine of a phase in turns, read from a table: this runs millions of times. */
const sine = (turns: number): number => SINE[(turns * TABLE) & (TABLE - 1)] ?? 0;
/** Per-frame factor of an exponential decay of `rate` per second. */
const decay = (rate: number): number => Math.exp(-rate / RATE);

/** Deterministic noise: the loop is the same on every machine. */
function noiseSource(seed: number): () => number {
  let state = seed >>> 0;
  return () => {
    state = (Math.imul(state, 1664525) + 1013904223) >>> 0;
    return state / 0x80000000 - 1;
  };
}

class Bus {
  readonly left: Float32Array<ArrayBuffer>;
  readonly right: Float32Array<ArrayBuffer>;
  constructor(frames: number) {
    this.left = new Float32Array(frames);
    this.right = new Float32Array(frames);
  }
}

/** Where a voice goes: a bus, a level, a pan from -1 to 1, a delay in seconds. */
type Send = readonly [bus: Bus, level: number, pan: number, delay?: number];

const scratch = new Float32Array(RATE * 5);

/** Compute a voice once, then add it to each send. */
function play(at: number, seconds: number, sends: readonly Send[], fill: (out: Float32Array, n: number) => void): void {
  const n = Math.min(Math.round(seconds * RATE), scratch.length);
  fill(scratch, n);
  for (const [bus, level, pan, delay = 0] of sends) {
    const from = Math.round((at + delay) * RATE);
    const angle = ((pan + 1) * Math.PI) / 4;
    const gl = level * Math.cos(angle) * Math.SQRT2;
    const gr = level * Math.sin(angle) * Math.SQRT2;
    const count = Math.min(n, bus.left.length - from);
    const { left, right } = bus;
    for (let i = 0, p = from; i < count; i++, p++) {
      const x = scratch[i] ?? 0;
      left[p] = (left[p] ?? 0) + x * gl;
      right[p] = (right[p] ?? 0) + x * gr;
    }
  }
}

/** Short attack and release ramps, so no voice clicks on or off. */
function ramp(out: Float32Array, n: number, attack: number, release: number): void {
  const a = Math.max(1, Math.round(attack * RATE));
  const r = Math.max(1, Math.round(release * RATE));
  for (let i = 0; i < a && i < n; i++) out[i] = (out[i] ?? 0) * (i / a);
  for (let i = 0; i < r && i < n; i++) out[n - 1 - i] = (out[n - 1 - i] ?? 0) * (i / r);
}

function bassNote(at: number, midi: number, seconds: number, sends: readonly Send[]): void {
  play(at, seconds + 0.03, sends, (out, n) => {
    const step = hz(midi) / RATE;
    const kEnv = decay(2.6);
    const kMod = decay(18);
    let env = 1;
    let mod = 0.36;
    for (let i = 0; i < n; i++) {
      const p = step * i;
      out[i] = env * (sine(p + (0.09 + mod) * sine(p)) + 0.18 * sine(2 * p));
      env *= kEnv;
      mod *= kMod;
    }
    ramp(out, n, 0.003, 0.03);
  });
}

function pianoNote(at: number, midi: number, seconds: number, sends: readonly Send[]): void {
  play(at, seconds + 0.08, sends, (out, n) => {
    const step = hz(midi) / RATE;
    const kEnv = decay(3.4);
    const kBody = decay(5);
    const kTine = decay(26);
    let env = 1;
    let body = 0.16;
    let tine = 0.11;
    for (let i = 0; i < n; i++) {
      const p = step * i;
      out[i] = env * (0.66 * sine(p + body * sine(p * 1.003)) + 0.34 * sine(p + tine * sine(p * 14)));
      env *= kEnv;
      body *= kBody;
      tine *= kTine;
    }
    ramp(out, n, 0.002, 0.08);
  });
}

function stringNote(at: number, midi: number, seconds: number, sends: readonly Send[]): void {
  play(at, seconds, sends, (out, n) => {
    const step = hz(midi) / RATE;
    for (let i = 0; i < n; i++) {
      const p = step * i;
      out[i] = sine(p) + 0.4 * sine(2 * p) + 0.2 * sine(3 * p) + 0.1 * sine(4 * p);
    }
    ramp(out, n, 0.24, 0.35);
  });
}

function leadNote(at: number, midi: number, seconds: number, sends: readonly Send[]): void {
  play(at, seconds + 0.05, sends, (out, n) => {
    const step = hz(midi) / RATE;
    const kBright = decay(12);
    const kSwell = decay(6);
    let bright = 0.2;
    let swell = 0.38;
    for (let i = 0; i < n; i++) {
      const t = i / RATE;
      const depth = t < 0.16 ? 0 : Math.min(1, (t - 0.16) / 0.2);
      const p = step * i + depth * step * 16 * sine(5.4 * t);
      out[i] = (0.62 + swell) * sine(p + (0.11 + bright) * sine(2 * p));
      bright *= kBright;
      swell *= kSwell;
    }
    ramp(out, n, 0.006, 0.05);
  });
}

function kick(at: number, sends: readonly Send[]): void {
  play(at, 0.3, sends, (out, n) => {
    const kPitch = decay(36);
    const kEnv = decay(11);
    const kClick = decay(700);
    let pitch = 128;
    let env = 1;
    let click = 0.4;
    let p = 0;
    for (let i = 0; i < n; i++) {
      out[i] = env * sine(p) + click;
      p += (48 + pitch) / RATE;
      pitch *= kPitch;
      env *= kEnv;
      click *= kClick;
    }
    ramp(out, n, 0.0005, 0.03);
  });
}

function snare(at: number, sends: readonly Send[], noise: () => number): void {
  play(at, 0.26, sends, (out, n) => {
    const kNoise = decay(17);
    const kShell = decay(25);
    let crack = 0.75;
    let shell = 0.6;
    let low = 0;
    let p = 0;
    for (let i = 0; i < n; i++) {
      const x = noise();
      low += 0.2 * (x - low);
      out[i] = crack * (x - low) + shell * sine(p);
      p += (182 + 70 * shell) / RATE;
      crack *= kNoise;
      shell *= kShell;
    }
    ramp(out, n, 0.0008, 0.03);
  });
}

function hat(at: number, rate: number, sends: readonly Send[], noise: () => number): void {
  play(at, Math.min(1.2, 6 / rate), sends, (out, n) => {
    const k = decay(rate);
    let env = 1;
    let a = 0;
    let b = 0;
    for (let i = 0; i < n; i++) {
      // Two one-pole high passes leave the top of the noise.
      const x = noise();
      a += 0.6 * (x - a);
      const h = x - a;
      b += 0.6 * (h - b);
      out[i] = env * (h - b);
      env *= k;
    }
    ramp(out, n, 0.0004, 0.01);
  });
}

function tom(at: number, f: number, sends: readonly Send[]): void {
  play(at, 0.34, sends, (out, n) => {
    const kEnv = decay(9);
    const kPitch = decay(26);
    let env = 1;
    let bend = f * 0.5;
    let p = 0;
    for (let i = 0; i < n; i++) {
      out[i] = env * sine(p + 0.05 * env * sine(p * 1.5));
      p += (f + bend) / RATE;
      env *= kEnv;
      bend *= kPitch;
    }
    ramp(out, n, 0.001, 0.05);
  });
}

/** A small room: four damped combs into two all-passes. The lows stay dry. */
function reverb(input: Float32Array, delays: readonly number[]): Float32Array<ArrayBuffer> {
  const out = new Float32Array(input.length);
  const send = new Float32Array(input.length);
  let low = 0;
  for (let i = 0; i < input.length; i++) {
    const x = input[i] ?? 0;
    low += 0.045 * (x - low);
    send[i] = x - low;
  }
  for (const delay of delays) {
    const line = new Float32Array(delay);
    let damp = 0;
    for (let i = 0, p = 0; i < send.length; i++) {
      const y = line[p] ?? 0;
      damp += 0.6 * (y - damp);
      line[p] = (send[i] ?? 0) + damp * 0.74;
      out[i] = (out[i] ?? 0) + y * 0.25;
      if (++p === delay) p = 0;
    }
  }
  for (const delay of [347, 113]) {
    const line = new Float32Array(delay);
    for (let i = 0, p = 0; i < out.length; i++) {
      const y = line[p] ?? 0;
      const x = (out[i] ?? 0) + y * 0.5;
      line[p] = x;
      out[i] = y - x * 0.5;
      if (++p === delay) p = 0;
    }
  }
  return out;
}

/** Off-beat sixteenths arrive late by a fraction of a step. */
const when = (bar: number, step: number): number =>
  (bar * 16 + step + (step % 2 === 1 ? SWING : 0)) * STEP;

function arrange(dry: Bus, wet: Bus): void {
  const noise = noiseSource(0x4d53_5333);
  for (let bar = 0; bar < BARS; bar++) {
    const now = CHANGES[bar] ?? Dm9;
    const next = CHANGES[(bar + 1) % BARS] ?? Dm9;
    const second = bar >= 8;
    // Bars 9 and 10 thin out, bars 8 and 16 end on a fill.
    const thin = bar === 8 || bar === 9;
    const fill = bar % 8 === 7;

    // Bass: root, push, fifth, octave, then a semitone into the next root.
    const octave = now.root + 12;
    const approach = next.root > now.root ? next.root - 1 : next.root + 1;
    let line: readonly Note[] = [[0, now.root, 3], [3, now.root, 1], [6, octave, 2], [8, now.root, 2], [11, now.fifth, 2], [13, octave, 1], [14, approach, 2]];
    if (second) line = [[0, now.root, 3], [3, octave, 1], [4, now.fifth, 2], [6, now.root, 2], [8, now.root, 2], [10, octave, 1], [11, now.fifth, 2], [14, approach, 2]];
    if (thin) line = [[0, now.root, 9], [10, now.fifth, 3], [14, approach, 2]];
    for (const [step, midi, length] of line) {
      const reachable = midi < 33 ? midi + 12 : midi;
      bassNote(when(bar, step), reachable, length * STEP * 0.86, [[dry, step === 0 ? 0.3 : 0.25, 0]]);
    }

    // Electric piano: a push before two, then a held chord across three.
    const stabs: readonly (readonly [number, number])[] = second ? [[2, 2], [7, 4], [13, 2]] : [[3, 2], [6, 6], [14, 1]];
    for (const [step, length] of thin ? [[0, 14] as const] : stabs) {
      now.voicing.forEach((midi, i) => {
        const pan = -0.6 + i * 0.4;
        pianoNote(when(bar, step) + i * 0.006, midi, length * STEP, [[dry, 0.046, pan], [wet, 0.015, -pan]]);
      });
    }
    for (const midi of now.voicing.slice(1)) {
      const at = when(bar, 0);
      const level = second ? 0.011 : 0.007;
      stringNote(at, midi + 12.05, 16 * STEP + 0.2, [[wet, level, 0.8]]);
      stringNote(at, midi + 11.95, 16 * STEP + 0.2, [[wet, level, -0.8]]);
    }

    const level = second ? 0.098 : 0.108;
    for (const [step, midi, length] of TUNE[bar] ?? []) {
      leadNote(when(bar, step), midi, length * STEP * 0.9, [
        [dry, level, 0.05],
        [wet, level * 0.3, 0.05],
        // Dotted-eighth echo, answering from alternate sides.
        [wet, level * 0.3, -0.8, 3 * STEP],
        [wet, level * 0.15, 0.8, 6 * STEP],
      ]);
    }

    const kicks = thin ? [0] : second ? [0, 6, 10] : [0, 7, 10];
    for (const step of kicks) kick(when(bar, step), [[dry, 0.52, 0]]);
    if (!thin) {
      for (const step of fill ? [4] : [4, 12]) snare(when(bar, step), [[dry, 0.27, -0.06], [wet, 0.07, 0.1]], noise);
      if (!fill) snare(when(bar, 9), [[dry, 0.055, -0.06]], noise);
    }
    for (let step = 0; step < (fill ? 10 : 16); step++) {
      if (thin && step % 4 !== 2) continue;
      const open = second && step === 14;
      const accent = step % 4 === 2 ? 0.34 : step % 2 === 0 ? 0.2 : 0.12;
      hat(when(bar, step), open ? 13 : 58, [[dry, accent, 0.36], [wet, accent * 0.12, -0.4]], noise);
    }
    if (fill) {
      for (const [step, f, pan] of [[10, 196, -0.5], [11, 196, -0.5], [12, 147, 0], [13, 147, 0.1], [14, 104, 0.5], [15, 98, 0.5]] as const) {
        tom(when(bar, step), f, [[dry, 0.27, pan], [wet, 0.08, -pan]]);
      }
    }
    if (bar % 8 === 0) hat(when(bar, 0), 4, [[dry, 0.26, -0.3], [wet, 0.1, 0.3]], noise);
  }
}

/** Render the whole loop: about half a second of arithmetic, so off the main thread. */
export function renderLoop(): Loop {
  const frames = Math.round(LOOP_SECONDS * RATE);
  const tail = Math.round(TAIL * RATE);
  const total = frames + tail;
  const dry = new Bus(total);
  const wet = new Bus(total);
  arrange(dry, wet);

  const roomLeft = reverb(wet.left, [1557, 1617, 1491, 1422]);
  const roomRight = reverb(wet.right, [1580, 1640, 1514, 1445]);

  const mix = (direct: Float32Array, send: Float32Array, room: Float32Array): Float32Array<ArrayBuffer> => {
    const out = new Float32Array(total);
    let dc = 0;
    let previous = 0;
    for (let i = 0; i < total; i++) {
      const x = (direct[i] ?? 0) + (send[i] ?? 0) + (room[i] ?? 0) * 0.34;
      dc = x - previous + 0.9985 * dc;
      previous = x;
      out[i] = dc;
    }
    // The second pass begins while the first one's tails still ring.
    for (let i = 0; i < tail; i++) out[frames + i] = (out[frames + i] ?? 0) + (out[i] ?? 0);
    // A soft knee: only drum peaks reach the curve.
    for (let i = 0; i < total; i++) out[i] = Math.tanh(out[i] ?? 0);
    return out;
  };
  const left = mix(dry.left, wet.left, roomLeft);
  const right = mix(dry.right, wet.right, roomRight);

  let peak = 0;
  for (let i = 0; i < total; i++) peak = Math.max(peak, Math.abs(left[i] ?? 0), Math.abs(right[i] ?? 0));
  const gain = 0.8 / peak;
  for (let i = 0; i < total; i++) {
    left[i] = (left[i] ?? 0) * gain;
    right[i] = (right[i] ?? 0) * gain;
  }
  return { left, right, loopStart: TAIL, loopEnd: LOOP_SECONDS + TAIL };
}
