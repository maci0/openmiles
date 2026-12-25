// Text widths for the build, which has no browser. metrics.json holds the advance widths of
// the pinned Arimo, regular and bold, measured in Chromium per 1000 units, for U+0020 to U+007E.
import metrics from "./metrics.json";

export type Face = "plain" | "bold" | "mono";
export type Style = { face: Face; size: number; lead: number };

// Cousine, regular and bold.
const MONO_ADVANCE = 600;

export function width(text: string, { face, size }: Style): number {
  let units = 0;
  for (const c of text) {
    const code = c.codePointAt(0) ?? 0;
    units += face === "mono" ? MONO_ADVANCE : (metrics[face][code - 32] ?? 900);
  }
  return (units * size) / 1000;
}

export function widest(lines: string[], style: Style): number {
  return Math.max(0, ...lines.map((l) => width(l, style)));
}

// Breaks at spaces, and inside an identifier after _ . ( / only when a word is too long.
export function wrap(text: string, style: Style, max: number): string[] {
  const words = text.split(" ").flatMap((w, i) => pieces(w, style, max).map((piece, k) => ({ piece, glue: k > 0 || i === 0 ? "" : " " })));
  const lines: string[] = [];
  let line = "";
  for (const { piece, glue } of words) {
    if (line && width(line + glue + piece, style) > max) {
      lines.push(line);
      line = piece;
    } else line += glue + piece;
  }
  if (line) lines.push(line);
  return balance(lines, words, style, max);
}

function pieces(word: string, style: Style, max: number): string[] {
  if (width(word, style) <= max) return [word];
  return word.match(/[^_./(,]*[_./(,]+|[^_./(,]+$/g) ?? [word];
}

// Two lines read best when they are close in length.
function balance(lines: string[], words: { piece: string; glue: string }[], style: Style, max: number): string[] {
  if (lines.length !== 2) return lines;
  let best = lines;
  let score = widest(lines, style);
  for (let i = 1; i < words.length; i++) {
    const join = (part: typeof words) => part.map((w, k) => (k ? w.glue : "") + w.piece).join("");
    if (!words[i]?.glue) continue;
    const pair = [join(words.slice(0, i)), join(words.slice(i))];
    const w = widest(pair, style);
    if (w < score && w <= max) {
      best = pair;
      score = w;
    }
  }
  return best;
}
