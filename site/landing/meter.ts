// The five bars of the M as levels. At rest they are the M; while the loop
// plays, each follows one band of the spectrum up to the top of the sleeve.
import { BARS, HEIGHT, inkPath, WIDTH } from "./art.ts";

/**
 * Band edges in Hz, and the analyser bytes that map to the bottom and the top
 * of a bar: the 10th and 98th percentiles measured over one pass of the loop.
 */
const BANDS = [
  { from: 35, to: 105, low: 70, high: 208 },
  { from: 110, to: 260, low: 104, high: 202 },
  { from: 260, to: 620, low: 82, high: 172 },
  { from: 620, to: 2400, low: 78, high: 140 },
  { from: 4200, to: 13000, low: 0, high: 84 },
] as const;

const REST = BARS.map((bar) => bar.rest);
const FLOOR = 150;
/** Shown to readers who asked for less motion, while sound plays. */
const STILL = [0.94, 0.66, 0.42, 0.78, 0.58];

export class Meter {
  private heights: number[] = [...REST];
  private frame = 0;
  private bins: Uint8Array<ArrayBuffer> | undefined;
  private top = HEIGHT;
  private readonly ink: SVGPathElement;
  private readonly spot: SVGRectElement;
  private readonly small: readonly SVGRectElement[];
  private readonly calm = matchMedia("(prefers-reduced-motion: reduce)");

  constructor(
    private readonly word: SVGSVGElement,
    private readonly sleeve: HTMLElement,
    mini: SVGSVGElement,
    private readonly source: () => { analyser: AnalyserNode | undefined; mode: "live" | "hold" | "rest" },
  ) {
    this.ink = must(word.querySelector<SVGPathElement>(".ink"));
    this.spot = must(word.querySelector<SVGRectElement>(".spot"));
    this.small = [...mini.querySelectorAll("rect")];
    new ResizeObserver(() => this.measure()).observe(sleeve);
    this.measure();
  }

  /** Call when the mode changes; the meter then runs until it settles. */
  wake(): void {
    if (this.calm.matches) {
      const { mode } = this.source();
      if (mode === "live") this.heights = STILL.map((level) => this.height(level));
      if (mode === "rest") this.heights = [...REST];
      this.draw();
      return;
    }
    if (this.frame === 0) this.frame = requestAnimationFrame(() => this.tick());
  }

  private measure(): void {
    const scale = this.word.clientWidth / WIDTH || 1;
    this.top = this.sleeve.clientHeight / scale;
  }

  private height(level: number): number {
    return FLOOR + (this.top * 1.01 - FLOOR) * level;
  }

  private tick(): void {
    this.frame = 0;
    const { analyser, mode } = this.source();
    if (mode === "hold") return;
    let moving = mode === "live";
    const levels = mode === "live" && analyser ? this.read(analyser) : undefined;
    this.heights = this.heights.map((height, i) => {
      const target = levels ? this.height(levels[i] ?? 0) : (REST[i] ?? 0);
      const step = target - height;
      if (!levels && Math.abs(step) < 0.6) return target;
      moving = true;
      // Up fast, down slower, like the needle on a deck.
      return height + step * (step > 0 && levels ? 0.62 : 0.19);
    });
    this.draw();
    if (moving) this.frame = requestAnimationFrame(() => this.tick());
  }

  private read(analyser: AnalyserNode): number[] {
    this.bins ??= new Uint8Array(analyser.frequencyBinCount);
    const bins = this.bins;
    analyser.getByteFrequencyData(bins);
    const width = analyser.context.sampleRate / analyser.fftSize;
    return BANDS.map(({ from, to, low, high }) => {
      const first = Math.max(1, Math.round(from / width));
      const last = Math.max(first, Math.round(to / width));
      let peak = 0;
      let sum = 0;
      for (let bin = first; bin <= last; bin++) {
        const value = bins[bin] ?? 0;
        peak = Math.max(peak, value);
        sum += value;
      }
      const loudness = 0.6 * peak + (0.4 * sum) / (last - first + 1);
      return Math.min(1, Math.max(0, (loudness - low) / (high - low))) ** 1.25;
    });
  }

  private draw(): void {
    const spot = this.heights[2] ?? 0;
    this.ink.setAttribute("d", inkPath(this.heights));
    this.spot.setAttribute("y", (HEIGHT - spot).toFixed(1));
    this.spot.setAttribute("height", spot.toFixed(1));
    this.small.forEach((bar, i) => {
      const rest = REST[i] ?? 1;
      const scale = ((this.heights[i] ?? rest) / this.top) * (688 / rest);
      bar.style.transform = `scaleY(${Math.min(688 / rest, scale * 1.15).toFixed(3)})`;
    });
  }
}

export function must<T>(value: T | null | undefined): T {
  if (value === null || value === undefined) throw new Error("the page is missing an element its script needs");
  return value;
}
