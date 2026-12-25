// Geometry, outlined type and the five-bar mark shared by every brand asset.
import * as opentype from "opentype.js";

export const INK = "#121314";
export const STOCK = "#eff1ee";
export const VERMILION = "#f4411f";

export type FontName = "display" | "wide" | "serif" | "mono";
export type Prep = { fonts: Record<FontName, string>; exports: Record<string, string[]> };

const loaded = new Map<FontName, opentype.Font>();

export function loadFonts(fonts: Prep["fonts"]): void {
  for (const [name, base64] of Object.entries(fonts) as [FontName, string][]) {
    const bytes = Uint8Array.from(Buffer.from(base64, "base64"));
    loaded.set(name, opentype.parse(bytes.buffer));
  }
}

function fontOf(name: FontName): opentype.Font {
  const font = loaded.get(name);
  if (!font) throw new Error(`font ${name} is not loaded`);
  return font;
}

/** Shortest decimal at one digit: a tenth of a unit is below a device pixel. */
export function n(value: number): string {
  const rounded = Math.round(value * 10) / 10;
  return String(Object.is(rounded, -0) ? 0 : rounded);
}

export type Box = { x1: number; y1: number; x2: number; y2: number };
export type TypeOptions = {
  font?: FontName;
  size: number;
  x: number;
  y: number;
  /** Em fraction; DESIGN.md floors it at -0.04. */
  tracking?: number;
  anchor?: "start" | "middle" | "end";
  /** Round to whole units, for type drawn oversize and scaled back. */
  whole?: boolean;
};

/** Relative, one-decimal path data. Tracks the rounded pen so error never accumulates. */
class Pen {
  d = "";
  private x = 0;
  private y = 0;
  private startX = 0;
  private startY = 0;
  constructor(private readonly unit: number) {}

  private round(value: number): number {
    return Math.round(value * this.unit) / this.unit;
  }

  private put(op: string, points: number[]): void {
    let text = op;
    for (const [i, value] of points.entries()) {
      const base = i % 2 ? this.y : this.x;
      const s = n(this.round(value) - base).replace(/^(-?)0\./, "$1.");
      const joins = i === 0 || s.startsWith("-") || (s.startsWith(".") && /\.\d+$/.test(text));
      text += joins ? s : ` ${s}`;
    }
    this.d += text;
    this.x = this.round(points.at(-2) ?? 0);
    this.y = this.round(points.at(-1) ?? 0);
  }

  add(c: opentype.PathCommand): void {
    if (c.type === "Z") {
      this.d += "z";
      this.x = this.startX;
      this.y = this.startY;
    } else if (c.type === "M") {
      this.d += `M${n(this.round(c.x))} ${n(this.round(c.y))}`;
      this.x = this.startX = this.round(c.x);
      this.y = this.startY = this.round(c.y);
    } else if (c.type === "Q") this.put("q", [c.x1, c.y1, c.x, c.y]);
    else if (c.type === "C") this.put("c", [c.x1, c.y1, c.x2, c.y2, c.x, c.y]);
    else this.put("l", [c.x, c.y]);
  }
}

function serialize(commands: opentype.PathCommand[], whole = false): string {
  const pen = new Pen(whole ? 1 : 10);
  for (const c of commands) pen.add(c);
  return pen.d;
}

function outline(text: string, o: TypeOptions): opentype.Path {
  const font = fontOf(o.font ?? "display");
  const options = { kerning: true, letterSpacing: o.tracking ?? 0 };
  const probe = font.getPath(text, 0, 0, o.size, options).getBoundingBox();
  const shift =
    o.anchor === "end"
      ? o.x - probe.x2
      : o.anchor === "middle"
        ? o.x - (probe.x1 + probe.x2) / 2
        : o.x - probe.x1;
  return font.getPath(text, shift, o.y, o.size, options);
}

/** Outline a string. `x` is where the ink starts (or ends), not the side bearing. */
export function type(text: string, o: TypeOptions): { d: string; box: Box } {
  const path = outline(text, o);
  return { d: serialize(path.commands, o.whole), box: path.getBoundingBox() };
}

/** Where a horizontal line at `at` is inside the text: [left, right] pairs, left to right. */
export function spans(text: string, o: TypeOptions, at: number): [number, number][] {
  const crossings: { x: number; turn: number }[] = [];
  const edge = (x0: number, y0: number, x1: number, y1: number) => {
    if (y0 <= at === y1 <= at) return;
    crossings.push({ x: x0 + ((at - y0) / (y1 - y0)) * (x1 - x0), turn: y1 > y0 ? 1 : -1 });
  };
  let x = 0;
  let y = 0;
  let startX = 0;
  let startY = 0;
  for (const c of outline(text, o).commands) {
    if (c.type === "Z") {
      edge(x, y, startX, startY);
      [x, y] = [startX, startY];
      continue;
    }
    if (c.type === "Q") {
      const [px, py] = [x, y];
      for (let i = 1; i <= 24; i++) {
        const t = i / 24;
        const u = 1 - t;
        const qx = u * u * px + 2 * u * t * c.x1 + t * t * c.x;
        const qy = u * u * py + 2 * u * t * c.y1 + t * t * c.y;
        edge(x, y, qx, qy);
        [x, y] = [qx, qy];
      }
      continue;
    }
    if (c.type === "M") [startX, startY] = [c.x, c.y];
    else edge(x, y, c.x, c.y);
    [x, y] = [c.x, c.y];
  }
  const out: [number, number][] = [];
  let winding = 0;
  let from = 0;
  for (const c of crossings.sort((a, b) => a.x - b.x)) {
    if (winding === 0) from = c.x;
    winding += c.turn;
    if (winding === 0) out.push([from, c.x]);
  }
  return out;
}

export function glyphBox(font: FontName, char: string): Box {
  return fontOf(font).charToGlyph(char).getBoundingBox();
}

export function paint(d: string, fill: string, extra = ""): string {
  return `<path fill="${fill}"${extra} d="${d}"/>`;
}

export function rect(x: number, y: number, w: number, h: number): string {
  return `M${n(x)} ${n(y)}h${n(w)}v${n(h)}h${n(-w)}z`;
}

export function disc(cx: number, cy: number, r: number): string {
  return `M${n(cx - r)} ${n(cy)}a${n(r)} ${n(r)} 0 1 0 ${n(2 * r)} 0a${n(r)} ${n(r)} 0 1 0 ${n(-2 * r)} 0z`;
}

export function poly(points: [number, number][]): string {
  return `M${points.map(([x, y]) => `${n(x)} ${n(y)}`).join("L")}z`;
}

/** A smooth line through sampled points: each sample steers a curve between midpoints. */
export function smooth(points: [number, number][]): string {
  const mid = (a: [number, number], b: [number, number]) => ({
    x: (a[0] + b[0]) / 2,
    y: (a[1] + b[1]) / 2,
  });
  const first = points[0] ?? [0, 0];
  const last = points.at(-1) ?? first;
  const commands: opentype.PathCommand[] = [{ type: "M", x: first[0], y: first[1] }];
  for (const [i, here] of points.entries()) {
    const next = points[i + 1];
    if (!next) break;
    const to = mid(here, next);
    commands.push(i === 0 ? { type: "L", ...to } : { type: "Q", x1: here[0], y1: here[1], ...to });
  }
  commands.push({ type: "L", x: last[0], y: last[1] });
  return serialize(commands);
}

/** Bar heights as a fraction of the mark: 100, 74, 48, 74, 100 percent. */
export const LEVELS = [1, 0.74, 0.48, 0.74, 1] as const;

/**
 * The five-bar M, its top left at (x, y). Fourteen units wide: five bars of two
 * and four gaps of one. `outer` holds the four ink bars, `spot` the short one.
 */
export function bars(x: number, y: number, width: number, height = width) {
  const unit = width / 14;
  const each = LEVELS.map((level, i) =>
    rect(x + i * 3 * unit, y + height * (1 - level), 2 * unit, height * level),
  );
  return { outer: each.filter((_, i) => i !== 2).join(""), spot: each[2] ?? "" };
}

export function svg(
  width: number,
  height: number,
  title: string,
  body: string,
  attributes = "",
): string {
  return `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 ${n(width)} ${n(height)}"${attributes} role="img"><title>${title}</title>${body}</svg>\n`;
}
