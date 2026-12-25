// The mark, the wordmark, and everything assembled from them.
import { bars, glyphBox, LEVELS, paint, poly, rect, svg, type } from "./kit.ts";

/** Space after each letter, in thousandths of the type size, set by eye. */
const GAPS = [38, 32, 40, 58, 58, 47, 28, 26, 0];
const WORD = "OPENMILES";
const CAP = 688;

/** Archivo's N joins its diagonal with a nick that reads as damage at this size. */
function letterN(x: number, y: number, k: number): string {
  const at = (px: number, py: number): [number, number] => [x + px * k, y - py * k];
  return poly([
    at(0, 0),
    at(0, CAP),
    at(178, CAP),
    at(262, 392),
    at(262, CAP),
    at(438, CAP),
    at(438, 0),
    at(260, 0),
    at(176, 296),
    at(176, 0),
  ]);
}

export type Word = {
  letters: string;
  /** Left edge of the five-bar M and the width of one of its fourteen units. */
  mark: { x: number; unit: number };
  width: number;
  cap: number;
};

/** OPENMILES with its left edge at `x` and its baseline at `y`, `width` across. */
export function word(x: number, y: number, width: number): Word {
  const sizes = [...WORD].map((char) => {
    const box = glyphBox("display", char);
    return char === "M" ? CAP : box.x2 - box.x1;
  });
  const natural = sizes.reduce((a, b) => a + b, 0) + GAPS.reduce((a, b) => a + b, 0);
  const k = width / natural;
  let pen = x;
  let letters = "";
  let markX = 0;
  for (const [i, char] of [...WORD].entries()) {
    if (char === "M") markX = pen;
    else if (char === "N") letters += letterN(pen, y, k);
    else letters += type(char, { size: 1000 * k, x: pen, y }).d;
    pen += ((sizes[i] ?? 0) + (GAPS[i] ?? 0)) * k;
  }
  return { letters, mark: { x: markX, unit: (CAP * k) / 14 }, width, cap: CAP * k };
}

/** The word as a finished lockup: four bars in the letters' ink, one in the spot. */
export function lockup(x: number, y: number, width: number, ink: string, spot: string): string {
  const w = word(x, y, width);
  const m = bars(w.mark.x, y - w.cap, w.cap);
  return paint(w.letters + m.outer, ink) + paint(m.spot, spot);
}

/** The word with the M's five bars running down to `floor`. */
export function drop(
  x: number,
  y: number,
  width: number,
  floor: number,
  ink: string,
  spot: string,
): string {
  const w = word(x, y, width);
  const legs = LEVELS.map((level, i) => {
    const top = y - w.cap * level;
    return rect(w.mark.x + i * 3 * w.mark.unit, top, 2 * w.mark.unit, floor - top);
  });
  return (
    paint(w.letters + legs.filter((_, i) => i !== 2).join(""), ink) + paint(legs[2] ?? "", spot)
  );
}

export function markSvg(): string {
  const m = bars(0, 0, 140);
  return svg(
    140,
    140,
    "OpenMiles",
    paint(m.outer, "currentColor") + paint(m.spot, "var(--spot, #f4411f)"),
  );
}

/** The lockup on a transparent or filled ground, `width` across including `pad`. */
export function wordmarkSvg(
  ink: string,
  spot: string,
  o: { width: number; pad?: number; field?: string; fixed?: boolean },
): string {
  const pad = o.pad ?? 0;
  const inner = o.width - 2 * pad;
  const cap = word(0, 0, inner).cap;
  // Round letters overshoot the cap height and the baseline by 1.8 percent.
  const over = cap * 0.018;
  const height = Math.ceil(cap + 2 * over + 2 * pad);
  const ground = o.field ? paint(rect(0, 0, o.width, height), o.field) : "";
  const size = o.fixed ? ` width="${o.width}" height="${height}"` : "";
  return svg(
    o.width,
    height,
    "OpenMiles",
    ground + lockup(pad, pad + over + cap, inner, ink, spot),
    size,
  );
}

/**
 * The word across the top, the M's bars running off the bottom, the promise in
 * the two columns they make. `width` by `height`, in units the README scales.
 */
export function posterSvg(o: { height: number; field: string; ink: string; spot: string }): string {
  const width = 1680,
    margin = 44,
    size = 148;
  const w = word(margin, 0, width - 2 * margin);
  const base = margin + w.cap * 1.018;
  const right = w.mark.x + 14 * w.mark.unit + (GAPS[4] ?? 0) * (w.cap / CAP);
  const foot = o.height - margin - 4;
  // Condensed 900 closes its word spaces to a letter space, so words are set apart by hand.
  const say = (text: string, x: number, line: number) => {
    let pen = x;
    let d = "";
    for (const part of text.split(" ")) {
      const set = type(part, { size, x: pen, y: foot - line * 148, tracking: -0.012 });
      d += set.d;
      pen = set.box.x2 + size * 0.19;
    }
    return d;
  };
  const promise =
    say("your old game", margin, 1) +
    say("lost its sound.", margin, 0) +
    say("drop in", right, 1) +
    say("one DLL.", right, 0);
  return svg(
    width,
    o.height,
    "OpenMiles. Your old game lost its sound. Drop in one DLL.",
    paint(rect(0, 0, width, o.height), o.field) +
      drop(margin, base, width - 2 * margin, o.height + 2, o.ink, o.spot) +
      paint(promise, o.ink),
    ` width="${width}" height="${o.height}"`,
  );
}
