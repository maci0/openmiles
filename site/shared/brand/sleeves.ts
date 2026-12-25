// The eight sleeves. Each composition is computed from what its release exports.
import {
  bars,
  disc,
  INK,
  LEVELS,
  n,
  paint,
  poly,
  rect,
  smooth,
  spans,
  STOCK,
  svg,
  type,
  VERMILION,
} from "./kit.ts";

const S = 1200;
const COBALT = "#1a38d6";
const ROSE = "#f6a3b7";
const SKY = "#7fc6f1";

/** What a sleeve is, before it is drawn. */
export type Sleeve = {
  version: string;
  field: string;
  /** Read out in place of the picture. */
  title: string;
  art: string;
  credits: Credits;
};
type Credits = {
  x: number;
  y: number;
  count: number;
  lines: string[];
  ink: string;
  /** The short bar of the mark. */
  spot: string;
  /** Where the contact sheet's label goes, if not at x, y. */
  label?: [number, number];
};
/**
 * The credits every sleeve carries: mark, release, what it added, build flag.
 * Drawn at five times the size and scaled back, so the outlines are whole numbers.
 */
function credits(version: string, c: Credits): string {
  const b = bars(0, 0, 280);
  const lines = [`${c.count} exports. ${c.lines[0] ?? ""}`, ...c.lines.slice(1)];
  const d =
    b.outer +
    type(`MSS ${version}`, { font: "wide", size: 230, x: 0, y: 590, tracking: -0.02, whole: true })
      .d +
    lines
      .map(
        (text, i) =>
          type(text, { font: "serif", size: 135, x: 0, y: 820 + i * 175, whole: true }).d,
      )
      .join("") +
    type(`-Dmss-version=${version}`, {
      font: "mono",
      size: 105,
      x: 0,
      y: 880 + lines.length * 175,
      whole: true,
    }).d;
  return `<g transform="translate(${n(c.x)} ${n(c.y)})scale(.2)">${paint(d, c.ink)}${paint(b.spot, c.spot)}</g>`;
}

/** The short form for the contact sheet, where a sleeve is some 200 pixels wide. */
function label(version: string, c: Credits): string {
  const [x, y] = c.label ?? [c.x, c.y];
  const d =
    type(`MSS ${version}`, { font: "wide", size: 450, x: 0, y: 360, tracking: -0.03, whole: true })
      .d + type(`${c.count} exports`, { font: "serif", size: 280, x: 0, y: 740, whole: true }).d;
  return `<g transform="translate(${n(x)} ${n(y)})scale(.2)">${paint(d, c.ink)}</g>`;
}

// 3: a five-line staff, cut to the proportions of the mark, that bends into the numeral.
function v3(): string {
  const u = 20,
    R = 370,
    cx = 790,
    band = 14 * u;
  const ribbon = (top: number, k: number, x0: number, x1: number, flip: boolean) => {
    const o = 3 * u * k,
      r = R - o,
      ri = r - 2 * u;
    const y0 = top + o,
      y1 = top + 2 * R - o;
    const [xa, xb] = flip ? [x1, x0] : [x0, x1];
    return `M${n(xa)} ${n(y0)}H${cx}A${r} ${r} 0 0 1 ${cx} ${n(y1)}H${n(xb)}v${-2 * u}H${cx}A${ri} ${ri} 0 0 0 ${cx} ${n(y0 + 2 * u)}H${n(xa)}z`;
  };
  let ink = "",
    spot = "";
  for (let k = 0; k < 5; k++) {
    const len = 330 * (LEVELS[k] ?? 1);
    const d = ribbon(0, k, -10, cx - len, false) + ribbon(2 * R - band, 4 - k, -10, cx - len, true);
    if (k === 2) spot += d;
    else ink += d;
  }
  return paint(ink, INK) + paint(spot, STOCK);
}

// 4: a staircase whose steps are the IMA ADPCM step table, 7 up to 209.
const IMA = [
  7, 8, 9, 10, 11, 12, 13, 14, 16, 17, 19, 21, 23, 25, 28, 31, 34, 37, 41, 45, 50, 55, 60, 66, 73,
  80, 88, 97, 107, 118, 130, 143, 157, 173, 190, 209,
];
function v4(): string {
  const total = IMA.reduce((sum, step) => sum + step, 0);
  /** Stair corners from (right, top) down to (left, bottom). */
  const stair = (right: number, top: number, left: number, bottom: number) => {
    const kx = (right - left) / total,
      ky = (bottom - top) / total;
    let x = right,
      y = top;
    const points: [number, number][] = [[x, y]];
    for (const step of IMA) {
      x -= step * kx;
      points.push([x, y]);
      y += step * ky;
      points.push([x, y]);
    }
    return points;
  };
  const four: [number, number][] = [
    ...stair(1010, -60, -40, 860),
    [-40, 1070],
    [690, 1070],
    [690, S + 9],
    [1010, S + 9],
    [1010, 1070],
    [S + 9, 1070],
    [S + 9, 860],
    [1010, 860],
  ];
  const counter: [number, number][] = [...stair(690, 440, 210, 860), [690, 860]];
  return paint(poly(four), STOCK) + paint(poly(counter), COBALT);
}

// 5: 15 rings of 19 sectors, 285 cells, receding to the listener.
const RINGS = 15;
const SECTORS = 19;
function v5(): string {
  const inner = 40,
    outer = 650;
  const ear = { x: 640, y: 660 },
    centre = { x: 830, y: 830 };
  const at = (ring: number, sector: number) => {
    const t = ring / RINGS,
      r = inner + (outer - inner) * t ** 1.5,
      drift = t ** 1.15;
    const a = ((sector + 0.5) / SECTORS) * 2 * Math.PI + 2.2;
    return {
      r,
      x: ear.x + (centre.x - ear.x) * drift + r * Math.cos(a),
      y: ear.y + (centre.y - ear.y) * drift + r * Math.sin(a),
    };
  };
  let d = "";
  for (let i = 0; i < RINGS; i++)
    for (let j = 0; j < SECTORS; j++) {
      if ((i + j) % 2) continue;
      const a = at(i, j),
        b = at(i, j + 1),
        c = at(i + 1, j + 1),
        e = at(i + 1, j);
      d += `M${n(a.x)} ${n(a.y)}A${n(a.r)} ${n(a.r)} 0 0 1 ${n(b.x)} ${n(b.y)}L${n(c.x)} ${n(c.y)}A${n(c.r)} ${n(c.r)} 0 0 0 ${n(e.x)} ${n(e.y)}z`;
    }
  return paint(d, STOCK) + paint(disc(ear.x, ear.y, inner), INK);
}

// 6.1: the second-order low-pass response, one band per Q.
function v61(): string {
  const curves = 15;
  const fx = (o: number) => 700 + o * 190,
    fy = (db: number) => 640 - db * 21;
  const curve = (q: number) => {
    const p: [number, number][] = [];
    // Octaves from cutoff; only the peak needs fine steps.
    for (let o = -4; o <= 3; o += Math.min(0.25, 0.04 + 0.12 * Math.abs(o))) {
      const w = 2 ** o;
      p.push([fx(o), fy(-10 * Math.log10((1 - w * w) ** 2 + (w / q) ** 2))]);
    }
    return p;
  };
  let out = "";
  for (let i = curves - 1; i >= 0; i--) {
    const q = 0.35 * (22 / 0.35) ** (i / (curves - 1));
    const p = curve(q);
    out += paint(`${smooth(p)}V${S + 10}H-60z`, i % 2 ? ROSE : INK);
  }
  return out;
}

// 6.5: 19 by 19 discs, 361 of them, sized by the 6.5 volume law (v/127)^(10/6).
const CELLS = 19;
function v65(): string {
  const p = S / CELLS;
  // Half a cell is one unit, so every centre is a whole number.
  const dot = (column: number, row: number, gain: number) =>
    `<circle cx="${2 * column + 1}" cy="${2 * row + 1}" r="${(gain * 1.4).toFixed(2).replace(/^0/, "")}"/>`;
  let dots = "";
  for (let column = 0; column < CELLS; column++) {
    const loudest =
      15.4 - 10.6 / (1 + Math.exp(-(column - 9.6) / 1.5)) + 1.2 * Math.sin(column / 1.6);
    for (let row = 0; row < CELLS; row++) {
      const v = 127 * Math.exp(-(((row - loudest) / 6.4) ** 2));
      dots += dot(column, row, (v / 127) ** (10 / 6));
    }
  }
  return `<g transform="scale(${(p / 2).toFixed(4)})"><g fill="${INK}">${dots}</g><g fill="${STOCK}">${dot(9, 9, 1)}</g></g>`;
}

// 7: a delay line. Constant spacing, each return quieter than the last.
function v7(): string {
  const size = 1250,
    dx = -46,
    dy = 46;
  const seven = (x: number, y: number) => type("7", { size, x: 640 + x, y: 905 + y }).d;
  let out = "";
  for (let k = 12; k >= 1; k--) {
    const g = 0.8 ** k;
    out += paint(seven(dx * k, dy * k), INK) + paint(seven(dx * (k - g), dy * (k - g)), SKY);
  }
  return out + paint(seven(0, 0), INK);
}

// 8: an event per lane. Thin while pending, thick while playing, gone when complete.
function v8(): string {
  const lanes = 34,
    pitch = S / lanes;
  const eight = { size: 1735, x: 66, y: 1205 };
  let d = "";
  for (let lane = 0; lane < lanes; lane++) {
    const y = (lane + 0.5) * pitch;
    const playing = spans("8", eight, y);
    const end = playing.at(-1)?.[1] ?? 0;
    d += rect(-1, y - 2.5, end, 5);
    for (const [from, to] of playing) d += rect(from, y - pitch * 0.36, to - from, pitch * 0.72);
  }
  return paint(d, STOCK);
}

// 9: a platter with 391 strobe marks, and a stem that makes it the numeral.
function v9(count: number, fresh: number): string {
  const cx = 690,
    cy = 425,
    R = 590,
    stem = 350,
    r = R - 102;
  const pitch = (2 * Math.PI * r) / count,
    tick = pitch * 0.6,
    turn = -0.2;
  /** `marks` strobe marks from mark `from`: one dashed arc, each dash a mark. */
  const strobe = (from: number, marks: number, stroke: string) => {
    const at = (i: number) => {
      const a = turn + (i / count) * 2 * Math.PI;
      return `${(cx + r * Math.cos(a)).toFixed(3)} ${(cy + r * Math.sin(a)).toFixed(3)}`;
    };
    const large = marks > count / 2 ? 1 : 0;
    return `<path fill="none" stroke="${stroke}" stroke-width="136" stroke-dasharray="${tick.toFixed(4)} ${(pitch - tick).toFixed(4)}" d="M${at(from)}A${r} ${r} 0 ${large} 1 ${at(from + marks)}"/>`;
  };
  return (
    paint(rect(cx + R - stem, cy, stem, S), INK) +
    paint(disc(cx, cy, R), INK) +
    strobe(fresh, count - fresh, VERMILION) +
    strobe(0, fresh, STOCK) +
    paint(disc(cx, cy, 200), VERMILION) +
    paint(disc(cx, cy, 16), INK)
  );
}

/** Every sleeve in release order. */
export function sleeves(exports: Record<string, string[]>): Sleeve[] {
  const count = (encoding: string) => exports[encoding]?.length ?? 0;
  // Three compositions are the export count: a changed table needs a new drawing.
  const drawn: [string, number][] = [
    ["40", IMA.at(-1) ?? 0],
    ["50", RINGS * SECTORS],
    ["65", CELLS ** 2],
  ];
  for (const [encoding, marks] of drawn)
    if (count(encoding) !== marks)
      throw new Error(
        `the ${encoding} sleeve draws ${marks} marks, the build exports ${count(encoding)}`,
      );
  const eighth = new Set(exports["80"]);
  const fresh = (exports["90"] ?? []).filter((name) => !eighth.has(name)).length;
  const topLeft = { x: 48, y: 48, ink: INK, spot: VERMILION };
  return [
    {
      version: "3",
      field: "#ffb700",
      art: v3(),
      title: "MSS 3: a five-line staff bends into the numeral 3",
      credits: {
        ...topLeft,
        y: 372,
        count: count("30"),
        lines: ["Core, digital,", "sample, streaming, MIDI,", "Redbook, timer."],
      },
    },
    {
      version: "4",
      field: COBALT,
      art: v4(),
      title: "MSS 4: a numeral 4 whose diagonal climbs in ADPCM quantiser steps",
      credits: {
        ...topLeft,
        ink: STOCK,
        spot: "#7fc6f1",
        count: count("40"),
        lines: ["Adds DLS, ADPCM,", "millisecond positions,", "file probes, MIDI to XMI."],
      },
    },
    {
      version: "5",
      field: "#00734f",
      art: v5(),
      title: "MSS 5: 285 chequered cells recede to a listener",
      credits: {
        ...topLeft,
        ink: STOCK,
        spot: "#c9dc2f",
        count: count("50"),
        lines: ["Adds 3D audio,", "RIB providers and", "ASI codec plugins."],
      },
    },
    {
      version: "6.1",
      field: ROSE,
      art: v61(),
      title: "MSS 6.1: low-pass filter responses rise to a resonant peak",
      credits: {
        ...topLeft,
        count: count("61"),
        lines: ["Adds the input", "API and a matured", "filter API."],
      },
    },
    {
      version: "6.5",
      field: "#c9dc2f",
      art: v65(),
      title: "MSS 6.5: 361 discs sized by the volume curve, one excluded",
      credits: {
        ...topLeft,
        count: count("65"),
        lines: ["Adds low-pass", "cutoff, per-stream levels", "and exclusion."],
      },
    },
    {
      version: "7",
      field: SKY,
      art: v7(),
      title: "MSS 7: a numeral 7 with twelve decaying echoes",
      credits: {
        ...topLeft,
        count: count("70"),
        lines: ["", "One API for 2D and 3D,", "speaker reverb,", "DSP stages."],
      },
    },
    {
      version: "8",
      field: "#571a49",
      art: v8(),
      title: "MSS 8: event lanes thicken into the numeral 8 while they play",
      credits: {
        x: 846,
        y: 801,
        label: [818, 1000],
        ink: STOCK,
        spot: ROSE,
        count: count("80"),
        lines: ["Adds", "the event system,", "soundbanks,", "channel levels,", "in-memory I/O."],
      },
    },
    {
      version: "9",
      field: VERMILION,
      art: v9(count("90"), fresh),
      title: `MSS 9: a platter with ${count("90")} strobe marks, ${fresh} of them new, forms the numeral 9`,
      credits: {
        ...topLeft,
        y: 871,
        label: [48, 1000],
        spot: STOCK,
        count: count("90"),
        lines: ["Adds Miles*", "events, presets, 64-bit", "counters."],
      },
    },
  ];
}

export function sleeveSvg(s: Sleeve): string {
  return svg(
    S,
    S,
    s.title,
    paint(rect(0, 0, S, S), s.field) + s.art + credits(s.version, s.credits),
  );
}

/** All eight, edge to edge, four across. */
export function sheetSvg(all: Sleeve[]): string {
  const tile = 420;
  const tiles = all.map(
    (s, i) =>
      `<svg x="${(i % 4) * tile}" y="${Math.floor(i / 4) * tile}" width="${tile}" height="${tile}" viewBox="0 0 ${S} ${S}">${paint(rect(0, 0, S, S), s.field)}${s.art}${label(s.version, s.credits)}</svg>`,
  );
  return svg(
    4 * tile,
    2 * tile,
    "Eight sleeves, one for each swept MSS release from 3 to 9",
    tiles.join(""),
  );
}
