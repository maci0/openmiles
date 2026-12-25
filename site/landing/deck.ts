// WebAudio playback of the loop: source, start and stop ramps, limiter,
// analyser, speakers. It is the `Voice` under the sample state machine.
import { type Loop, RATE } from "./loop.ts";
import type { Voice } from "./sample.ts";

const FADE_IN = 0.012;
const FADE_OUT = 0.045;
/** How long the audio device gets to start before the page says so. */
const DEVICE_MS = 4000;

interface Playing {
  readonly source: AudioBufferSourceNode;
  readonly gain: GainNode;
  readonly since: number;
  readonly from: number;
}

export class Deck implements Voice {
  private context: AudioContext | undefined;
  private input: AudioNode | undefined;
  private buffer: AudioBuffer | undefined;
  private rendering: Promise<Loop> | undefined;
  private loopStart = 0;
  private loopEnd = Number.POSITIVE_INFINITY;
  private current: Playing | undefined;
  private position = 0;
  analyser: AnalyserNode | undefined;

  constructor(private readonly render: () => Promise<Loop>) {}

  get playing(): boolean {
    return this.current !== undefined;
  }

  get ready(): boolean {
    return this.buffer !== undefined;
  }

  /** Render the loop ahead of the click. Safe to call more than once. */
  prepare(): Promise<Loop> {
    this.rendering ??= this.render().catch((error: unknown) => {
      this.rendering = undefined; // The next click may try again.
      throw error;
    });
    return this.rendering;
  }

  /** Call from a click: browsers keep audio locked until then. */
  async unlock(): Promise<void> {
    if (!this.context) {
      const context = new AudioContext({ latencyHint: "interactive" });
      const limiter = new DynamicsCompressorNode(context, {
        threshold: -4, knee: 3, ratio: 20, attack: 0.002, release: 0.12,
      });
      const level = new GainNode(context, { gain: 0.8 });
      const analyser = new AnalyserNode(context, {
        fftSize: 2048, smoothingTimeConstant: 0.55, minDecibels: -78, maxDecibels: -18,
      });
      level.connect(limiter).connect(analyser).connect(context.destination);
      this.context = context;
      this.input = level;
      this.analyser = analyser;
    }
    const context = this.context;
    const resumed = context.state === "running" ? undefined : withDeadline(context.resume());
    if (this.buffer) return resumed;
    const [loop] = await Promise.all([this.prepare(), resumed]);
    if (!this.buffer) {
      const buffer = context.createBuffer(2, loop.left.length, RATE);
      buffer.copyToChannel(loop.left, 0);
      buffer.copyToChannel(loop.right, 1);
      this.buffer = buffer;
      this.loopStart = loop.loopStart;
      this.loopEnd = loop.loopEnd;
      // The buffer holds the sound now; let the arrays go.
      this.rendering = undefined;
    }
  }

  start(): void {
    const { context, input, buffer, loopStart, loopEnd } = this;
    if (!context || !input || !buffer || this.current) return;
    const now = context.currentTime;
    const gain = new GainNode(context, { gain: 0 });
    gain.gain.setValueAtTime(0, now);
    gain.gain.linearRampToValueAtTime(1, now + FADE_IN);
    gain.connect(input);
    const source = new AudioBufferSourceNode(context, {
      buffer, loop: true, loopStart, loopEnd,
    });
    source.connect(gain);
    source.start(now, this.position);
    this.current = { source, gain, since: now, from: this.position };
  }

  stop(): void {
    const { context, current } = this;
    if (!context || !current) return;
    const now = context.currentTime;
    this.position = this.wrap(current.from + now - current.since);
    current.gain.gain.cancelScheduledValues(now);
    current.gain.gain.setTargetAtTime(0, now, FADE_OUT / 4);
    current.source.stop(now + FADE_OUT);
    current.source.onended = () => current.gain.disconnect();
    this.current = undefined;
  }

  rewind(): void {
    this.position = 0;
  }

  private wrap(seconds: number): number {
    const { loopStart, loopEnd } = this;
    if (seconds < loopEnd) return seconds;
    return loopStart + ((seconds - loopStart) % (loopEnd - loopStart));
  }
}

/** resume() stays pending for ever when no device answers. */
function withDeadline(started: Promise<void>): Promise<void> {
  return new Promise((resolve, reject) => {
    const timer = setTimeout(() => reject(new Error("the audio device did not start")), DEVICE_MS);
    started.then(resolve, reject).finally(() => clearTimeout(timer));
  });
}
