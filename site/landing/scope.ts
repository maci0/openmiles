// The green waveform on black: a flat line until the loop plays.
const BAR = 2;
const GAP = 1;

type Mode = "live" | "hold" | "rest";

export class Scope {
  private frame = 0;
  private samples = new Float32Array(2048);
  private levels: number[] = [];
  private readonly pen: CanvasRenderingContext2D;
  private readonly calm = matchMedia("(prefers-reduced-motion: reduce)");

  constructor(
    private readonly canvas: HTMLCanvasElement,
    private readonly source: () => { analyser: AnalyserNode | undefined; mode: Mode },
    private readonly gauge?: { meter: HTMLMeterElement; label: HTMLElement },
  ) {
    this.pen = must(canvas.getContext("2d"));
    new ResizeObserver(() => this.fit()).observe(canvas);
    this.fit();
  }

  /** Call when the mode changes; the scope then runs while sound plays. */
  wake(): void {
    if (this.frame === 0) this.frame = requestAnimationFrame(() => this.tick());
  }

  private fit(): void {
    const { canvas } = this;
    const scale = Math.max(1, Math.round(devicePixelRatio));
    canvas.width = canvas.clientWidth * scale;
    canvas.height = canvas.clientHeight * scale;
    this.pen.setTransform(scale, 0, 0, scale, 0, 0);
    this.draw();
  }

  private tick(): void {
    this.frame = 0;
    const { analyser, mode } = this.source();
    if (mode === "rest") this.levels = [];
    if (mode === "live" && analyser) this.read(analyser);
    this.draw();
    if (mode === "live" && !this.calm.matches) this.frame = requestAnimationFrame(() => this.tick());
  }

  private read(analyser: AnalyserNode): void {
    analyser.getFloatTimeDomainData(this.samples);
    const count = Math.floor(this.canvas.clientWidth / (BAR + GAP));
    const step = this.samples.length / count;
    this.levels = Array.from({ length: count }, (_, i) => {
      const part = this.samples.subarray(Math.floor(i * step), Math.floor((i + 1) * step));
      return part.reduce((peak, x) => Math.max(peak, Math.abs(x)), 0);
    });
  }

  private draw(): void {
    const { pen, canvas, gauge } = this;
    const { clientWidth: width, clientHeight: height } = canvas;
    const middle = Math.round(height / 2);
    pen.clearRect(0, 0, width, height);
    pen.fillStyle = "#00ff00";
    pen.fillRect(0, middle, width, 1);
    let peak = 0;
    this.levels.forEach((level, i) => {
      if (level > peak) peak = level;
      const reach = Math.round(level * (middle - 4));
      pen.fillRect(i * (BAR + GAP), middle - reach, BAR, reach * 2 + 1);
    });
    if (gauge) {
      const pct = Math.min(100, Math.round(peak * 100));
      if (gauge.meter.value !== pct) {
        gauge.meter.value = pct;
        gauge.meter.setAttribute("value", String(pct));
        gauge.label.textContent = `${pct}%`;
      }
    }
  }
}

export function must<T>(value: T | null | undefined): T {
  if (value === null || value === undefined) throw new Error("the page is missing an element its script needs");
  return value;
}
