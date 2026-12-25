// Drawings the build writes into index.html: the hero letters, the grooved
// disc, the install pictograms and the sample diagram.
import { BAR_SECONDS, type Loop, RATE } from "./loop.ts";

// OPEN and ILES, Archivo 900 at 62% width, one em = 1000 units. OPEN is scaled
// to the width of MILES, so both lines run edge to edge.
const OPEN =
  "M247 712Q163 712 109 676Q54 640 27 562Q0 483 0 356Q0 229 27 151Q54 72 109 36Q163 0 247 0Q331 0 386 36Q441 72 468 151Q494 229 494 356Q494 483 468 562Q441 640 386 676Q331 712 247 712M247 555Q268 555 280 546Q292 537 298 521Q304 504 306 481Q308 457 308 428L308 284Q308 255 306 232Q304 209 298 192Q292 175 280 166Q268 157 247 157Q226 157 214 166Q202 175 196 192Q190 209 188 232Q186 255 186 284L186 428Q186 457 188 481Q190 504 196 521Q202 537 214 546Q226 555 247 555M717 700L534 700L534 12L795 12Q860 12 900 41Q939 69 957 121Q974 173 974 243Q974 315 955 370Q936 424 896 455Q856 486 792 486L717 486L717 700M717 163L717 337L754 337Q776 337 783 312Q790 286 790 249Q790 224 788 205Q785 185 777 174Q769 163 754 163M1408 700L1008 700L1008 12L1403 12L1403 170L1191 170L1191 272L1367 272L1367 430L1191 430L1191 542L1408 542M1623 700L1448 700L1448 12L1624 12L1685 219Q1688 230 1692 241Q1695 252 1699 265Q1702 277 1705 291L1710 291Q1710 273 1710 255Q1710 237 1710 219L1710 12L1886 12L1886 700L1709 700L1649 492Q1643 472 1638 451Q1633 430 1628 410L1623 410Q1623 430 1623 451Q1623 472 1623 492";
const ILES =
  "M2855 700L2672 700L2672 12L2855 12M3286 700L2904 700L2904 12L3087 12L3087 542L3286 542M3716 700L3316 700L3316 12L3711 12L3711 170L3499 170L3499 272L3675 272L3675 430L3499 430L3499 542L3716 542M3961 712Q3916 712 3877 703Q3838 694 3808 671Q3778 647 3761 605Q3744 563 3744 496Q3744 494 3744 487Q3744 479 3745 475L3919 475Q3919 480 3919 486Q3919 491 3919 496Q3919 522 3924 535Q3929 548 3937 553Q3945 557 3955 557Q3962 557 3967 555Q3972 553 3976 549Q3980 545 3983 539Q3985 533 3986 525Q3987 517 3987 508Q3987 489 3977 476Q3967 463 3951 453Q3934 443 3913 434Q3892 424 3870 413Q3847 402 3826 387Q3805 371 3789 348Q3772 325 3762 293Q3752 261 3752 217Q3752 157 3769 116Q3786 74 3816 49Q3846 23 3884 11Q3921-1 3962-1Q4003-1 4039 9Q4075 19 4102 41Q4129 63 4145 100Q4160 137 4160 191L4160 220L3988 220L3988 208Q3988 191 3987 180Q3985 168 3980 162Q3975 156 3963 156Q3953 156 3947 161Q3941 166 3939 175Q3937 183 3937 195Q3937 216 3947 231Q3957 246 3974 257Q3991 267 4012 277Q4033 286 4055 297Q4077 308 4098 323Q4119 338 4136 360Q4153 382 4163 413Q4173 444 4173 487Q4173 562 4148 612Q4122 662 4075 687Q4028 712 3961 712";

const CAP_TOP = 12;
const BASELINE = 700;
const CAP = BASELINE - CAP_TOP;
const OPEN_WIDTH = 1886;
const MILES_LEFT = 1935;
export const WIDTH = 4173 - MILES_LEFT;
const OPEN_SCALE = WIDTH / OPEN_WIDTH;
const GAP = 49;
/** Baseline of MILES, and so of the bars. */
export const HEIGHT = Math.round(CAP * OPEN_SCALE + GAP + CAP);

const round = (n: number): number => Math.round(n * 10) / 10;

/** Move and scale a path that uses only absolute M, L and Q. */
function place(path: string, scale: number, dx: number, dy: number): string {
  let isX = false;
  return path.replace(/-?\d+/g, (digits) => {
    isX = !isX;
    return `${round(Number(digits) * scale + (isX ? dx : dy))} `;
  }).replace(/ (?=[MLQ]|$)/g, "");
}

export const OPEN_PATH = place(OPEN, OPEN_SCALE, 0, -CAP_TOP * OPEN_SCALE);
export const ILES_PATH = place(ILES, 1, -MILES_LEFT, HEIGHT - BASELINE);

/** Bars of the M: left edge and resting height, in letter units. */
export const BAR_WIDTH = 98.3;
export const BARS = [
  { x: 0, rest: 688 },
  { x: 147.4, rest: 511 },
  { x: 294.9, rest: 334 },
  { x: 442.3, rest: 511 },
  { x: 589.7, rest: 688 },
] as const;

/** Four ink bars, joined to OPEN by the even-odd rule: they reverse the letters they cross. */
export function inkPath(heights: readonly number[]): string {
  let d = OPEN_PATH;
  BARS.forEach((bar, i) => {
    const h = Math.max(0, heights[i] ?? bar.rest);
    if (i !== 2) d += `M${bar.x} ${HEIGHT}v${(-h).toFixed(1)}h${BAR_WIDTH}v${h.toFixed(1)}z`;
  });
  return d;
}

export function wordmark(): string {
  const spot = BARS[2];
  return `<svg class="word" viewBox="0 0 ${WIDTH} ${HEIGHT}" role="img" aria-label="OpenMiles">
<path class="ink" fill-rule="evenodd" d="${inkPath(BARS.map((bar) => bar.rest))}"/>
<path d="${ILES_PATH}"/>
<rect class="spot" x="${spot.x}" y="${HEIGHT - spot.rest}" width="${BAR_WIDTH}" height="${spot.rest}"/>
</svg>`;
}

/** The small live mark, bars hanging from one baseline. */
export function mark(className: string): string {
  const bars = [100, 74, 48, 74, 100];
  const rects = bars.map((h, i) => `<rect${i === 2 ? ' class="spot"' : ""} x="${i * 30}" y="${140 - h * 1.4}" width="20" height="${h * 1.4}"/>`);
  return `<svg class="${className}" viewBox="0 0 140 140" aria-hidden="true">${rects.join("")}</svg>`;
}

/**
 * The disc: one ring for each of the loop's sixteen bars. The left half of a
 * ring swings with the loop's own level, the right half is blank.
 */
export function disc(loop: Loop): { readonly cut: string; readonly blank: string } {
    let cut = "";
  let blank = "";
  for (let bar = 0; bar < 16; bar++) {
    const radius = 484 - bar * 19.5;
    const levels: number[] = [];
    // One swing for every eight units of groove, whatever the radius.
    const points = Math.round((radius * Math.PI) / 8.4);
    for (let i = 0; i < points; i++) {
      const from = Math.round((bar + i / points) * BAR_SECONDS * RATE);
      const to = Math.round((bar + (i + 1) / points) * BAR_SECONDS * RATE);
      let sum = 0;
      for (let f = from; f < to; f++) sum += (loop.left[f] ?? 0) ** 2;
      levels.push(Math.sqrt(sum / (to - from)));
    }
    let px = 0;
    let py = 0;
    levels.forEach((level, i) => {
      const angle = Math.PI / 2 + (i / (points - 1)) * Math.PI;
      const edge = i === 0 || i === points - 1;
      const r = radius + (edge ? 0 : (i % 2 ? 1 : -1) * Math.min(8, level * 24));
      const x = Math.round((500 + r * Math.cos(angle)) * 10) / 10;
      const y = Math.round((500 + r * Math.sin(angle)) * 10) / 10;
      cut += i === 0 ? `M${x} ${y}` : `l${round(x - px)} ${round(y - py)}`;
      px = x;
      py = y;
    });
    const r = round(radius);
    blank += `M500 ${500 - r}a${r} ${r} 0 0 1 0 ${2 * r}`;
  }
  return { cut: cut.replace(/ -/g, "-"), blank };
}

/** Five files in a folder; the middle one is mss32.dll. */
export function pictogram(step: 1 | 2 | 3 | 4): string {
  const side = (heights: readonly number[]): string =>
    heights.map((h, i) => (i === 2 || h === 0 ? "" : `<path d="M${i * 30} 140v${-h}h20v${h}z"/>`)).join("");
  const rest = [140, 104, 0, 104, 140];
  const inner = {
    1: '<path class="spot" d="M60 38h20v68H60z"/><path class="line" d="M31 23h78v98H31z"/>',
    2: `${side(rest)}<path class="line" d="M61 1h18v66H61z"/>`,
    3: `${side(rest)}<path class="spot" d="M60 72h20v68H60z"/><path d="M70 60 56 40h9V8h10v32h9z"/>`,
    4: `${side([74, 128, 0, 140, 52])}<path class="spot" d="M60 40h20v100H60z"/>`,
  }[step];
  return `<svg class="pictogram" viewBox="0 0 140 140" aria-hidden="true">${inner}</svg>`;
}

type Point = readonly [x: number, y: number];

interface Node {
  readonly phase: string;
  readonly name: string;
  readonly code: string;
  readonly box: readonly [x: number, y: number, w: number, h: number];
}

interface Edge {
  /** Phase the edge leaves, then the calls that take it. */
  readonly id: string;
  readonly points: readonly Point[];
  readonly labels: readonly string[];
  readonly at: Point;
  readonly anchor?: "start" | "middle" | "end";
  readonly turn?: number;
}

function drawEdge(edge: Edge, size: number): string {
  const points = [...edge.points];
  const [bx, by] = points[points.length - 1] as Point;
  const [ax, ay] = points[points.length - 2] as Point;
  const length = Math.hypot(bx - ax, by - ay);
  const ux = (bx - ax) / length;
  const uy = (by - ay) / length;
  const h = size * 1.15;
  const w = size * 0.6;
  points[points.length - 1] = [bx - ux * (h - 1), by - uy * (h - 1)];
  const head = [[bx, by], [bx - ux * h - uy * w, by - uy * h + ux * w], [bx - ux * h + uy * w, by - uy * h - ux * w]];
  const [x, y] = edge.at;
  const turn = edge.turn ? ` transform="rotate(${edge.turn} ${x} ${y})"` : "";
  const text = edge.labels.map((label, i) => `<tspan x="${x}" dy="${i === 0 ? 0 : size * 1.45}">${label}</tspan>`).join("");
  return `<g class="edge" data-edge="${edge.id}"><polyline points="${points.map((p) => p.map(round).join(" ")).join(" ")}"/><polygon points="${head.map((p) => p.map((n) => round(n ?? 0)).join(" ")).join(" ")}"/><text x="${x}" y="${y}" text-anchor="${edge.anchor ?? "middle"}"${turn}>${text}</text></g>`;
}

function drawNode(node: Node, big: number): string {
  const [x, y, w, h] = node.box;
  return `<g class="node" data-node="${node.phase}"><rect x="${x}" y="${y}" width="${w}" height="${h}"/><text class="name" x="${x + big * 0.28}" y="${y + big * 0.98}" font-size="${big}">${node.name}</text><text class="code" x="${x + big * 0.3}" y="${y + h - big * 0.32}">${node.code}</text></g>`;
}

const NAMES = [
  { phase: "done", name: "Done", code: "SMP_DONE = 2" },
  { phase: "playing", name: "Playing", code: "SMP_PLAYING = 4" },
  { phase: "paused", name: "Paused", code: "SMP_PLAYING = 4" },
  { phase: "stopped", name: "Stopped", code: "SMP_STOPPED = 8" },
] as const;

function draw(kind: "wide" | "tall", view: string, size: number, big: number, boxes: readonly Node["box"][], edges: readonly Edge[]): string {
  const nodes = NAMES.map((name, i) => drawNode({ ...name, box: boxes[i] ?? [0, 0, 0, 0] }, big));
  return `<svg class="machine ${kind}" viewBox="${view}" font-size="${size}" aria-hidden="true">${edges.map((edge) => drawEdge(edge, size)).join("")}${nodes.join("")}</svg>`;
}

export function machine(): string {
  const wide = draw("wide", "0 0 1360 700", 17, 84,
    [[2, 205, 330, 190], [515, 175, 330, 250], [1028, 205, 330, 190], [515, 540, 330, 158]],
    [
      { id: "done:start,resume", points: [[332, 262], [515, 262]], labels: ["start", "resume"], at: [423, 214] },
      { id: "playing:end", points: [[515, 338], [332, 338]], labels: ["end, or the", "last loop ends"], at: [423, 370] },
      { id: "playing:pause", points: [[845, 262], [1028, 262]], labels: ["pause"], at: [936, 239] },
      { id: "paused:start,resume", points: [[1028, 338], [845, 338]], labels: ["resume", "start"], at: [936, 370] },
      { id: "paused:end", points: [[1193, 205], [1193, 70], [167, 70], [167, 205]], labels: ["end"], at: [680, 48] },
      { id: "playing:stop", points: [[610, 425], [610, 540]], labels: ["stop"], at: [590, 489], anchor: "end" },
      { id: "stopped:start,resume", points: [[750, 540], [750, 425]], labels: ["start", "resume"], at: [770, 477], anchor: "start" },
      { id: "paused:stop", points: [[1193, 395], [1193, 619], [845, 619]], labels: ["stop"], at: [1019, 598] },
    ]);
  const tall = draw("tall", "0 0 360 690", 13, 45,
    [[62, 2, 236, 102], [62, 192, 236, 118], [62, 398, 236, 102], [62, 586, 236, 102]],
    [
      { id: "done:start,resume", points: [[130, 104], [130, 192]], labels: ["start", "resume"], at: [118, 142], anchor: "end" },
      { id: "playing:end", points: [[230, 192], [230, 104]], labels: ["end"], at: [242, 153], anchor: "start" },
      { id: "playing:pause", points: [[130, 310], [130, 398]], labels: ["pause"], at: [118, 359], anchor: "end" },
      { id: "paused:start,resume", points: [[230, 398], [230, 310]], labels: ["resume", "start"], at: [242, 349], anchor: "start" },
      { id: "paused:stop", points: [[180, 500], [180, 586]], labels: ["stop"], at: [192, 548], anchor: "start" },
      { id: "paused:end", points: [[62, 449], [18, 449], [18, 53], [62, 53]], labels: ["end"], at: [12, 250], turn: -90 },
      { id: "playing:stop", points: [[298, 236], [324, 236], [324, 661], [298, 661]], labels: ["stop"], at: [319, 540], turn: -90 },
      { id: "stopped:start,resume", points: [[298, 619], [348, 619], [348, 262], [298, 262]], labels: ["start, resume"], at: [343, 540], turn: -90 },
    ]);
  return wide + tall;
}

/** The whole wordmark on one line, for the foot of the page. */
export function footmark(): string {
  const bars = BARS.map((bar, i) => `<rect${i === 2 ? ' class="spot"' : ""} x="${MILES_LEFT + bar.x}" y="${BASELINE - bar.rest}" width="${BAR_WIDTH}" height="${bar.rest}"/>`);
  return `<svg class="footmark" viewBox="0 0 4173 700" aria-hidden="true"><path d="${OPEN}"/><path d="${ILES}"/>${bars.join("")}</svg>`;
}
