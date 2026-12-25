// The icon as whole pixels, and the three containers it ships in.
import { deflateSync } from "node:zlib";
import { INK, paint, rect, STOCK, svg, VERMILION } from "./kit.ts";

type Bar = { x: number; w: number; h: number };

/** Sixteen units square: a unit of margin, the five bars, no margin at the foot. */
const UNITS: Bar[] = [
  { x: 1, w: 2, h: 15 },
  { x: 4, w: 2, h: 11 },
  { x: 7, w: 2, h: 7 },
  { x: 10, w: 2, h: 11 },
  { x: 13, w: 2, h: 15 },
];
/** Twenty-four is the one shipped size sixteen units do not divide, so it is drawn by hand. */
const AT_24: Bar[] = [
  { x: 1, w: 3, h: 22 },
  { x: 6, w: 3, h: 16 },
  { x: 11, w: 2, h: 10 },
  { x: 15, w: 3, h: 16 },
  { x: 20, w: 3, h: 22 },
];

function at(size: number): Bar[] {
  if (size === 24) return AT_24;
  const k = size / 16;
  if (!Number.isInteger(k)) throw new Error(`${size} px needs its own drawing`);
  return UNITS.map((b) => ({ x: b.x * k, w: b.w * k, h: b.h * k }));
}

export function iconSvg(fixed: boolean): string {
  const d = UNITS.map((b) => rect(b.x, 16 - b.h, b.w, b.h));
  return svg(
    16,
    16,
    "OpenMiles",
    paint("M0 0h16v16H0z", VERMILION) +
      paint(d.filter((_, i) => i !== 2).join(""), INK) +
      paint(d[2] ?? "", STOCK),
    fixed ? ' width="256" height="256"' : "",
  );
}

function channels(hex: string): [number, number, number] {
  const value = Number.parseInt(hex.slice(1), 16);
  return [value >> 16, (value >> 8) & 255, value & 255];
}

/** Opaque RGB rows, top to bottom. */
function pixels(size: number): Uint8Array {
  const out = new Uint8Array(size * size * 3);
  const drawing = at(size);
  for (let y = 0; y < size; y++)
    for (let x = 0; x < size; x++) {
      const i = drawing.findIndex((b) => x >= b.x && x < b.x + b.w && y >= size - b.h);
      out.set(channels(i < 0 ? VERMILION : i === 2 ? STOCK : INK), (y * size + x) * 3);
    }
  return out;
}

function chunk(tag: string, body: Uint8Array): Buffer {
  const out = Buffer.alloc(body.length + 12);
  out.writeUInt32BE(body.length, 0);
  out.write(tag, 4, "latin1");
  out.set(body, 8);
  out.writeUInt32BE(Bun.hash.crc32(out.subarray(4, body.length + 8)), body.length + 8);
  return out;
}

export function png(size: number): Buffer {
  const rgb = pixels(size);
  const raw = Buffer.alloc(size * (size * 4 + 1));
  for (let y = 0; y < size; y++)
    for (let x = 0; x < size; x++) {
      const to = y * (size * 4 + 1) + 1 + x * 4;
      raw.set(rgb.subarray((y * size + x) * 3, (y * size + x) * 3 + 3), to);
      raw[to + 3] = 255;
    }
  const header = Buffer.alloc(13);
  header.writeUInt32BE(size, 0);
  header.writeUInt32BE(size, 4);
  header.set([8, 6, 0, 0, 0], 8);
  return Buffer.concat([
    Buffer.from([137, 80, 78, 71, 13, 10, 26, 10]),
    chunk("IHDR", header),
    chunk("IDAT", deflateSync(raw, { level: 9 })),
    chunk("IEND", new Uint8Array()),
  ]);
}

/** A 32-bit BMP icon image, which every Windows release reads; PNG needs Vista. */
function dib(size: number): Buffer {
  const rgb = pixels(size);
  const mask = Math.ceil(size / 32) * 4 * size;
  const out = Buffer.alloc(40 + size * size * 4 + mask);
  out.writeUInt32LE(40, 0);
  out.writeInt32LE(size, 4);
  out.writeInt32LE(size * 2, 8);
  out.writeUInt16LE(1, 12);
  out.writeUInt16LE(32, 14);
  out.writeUInt32LE(size * size * 4 + mask, 20);
  for (let y = 0; y < size; y++)
    for (let x = 0; x < size; x++) {
      const from = ((size - 1 - y) * size + x) * 3;
      out.set(
        [rgb[from + 2] ?? 0, rgb[from + 1] ?? 0, rgb[from] ?? 0, 255],
        40 + (y * size + x) * 4,
      );
    }
  return out;
}

export function ico(sizes: number[]): Buffer {
  const images = sizes.map((size) => (size < 256 ? dib(size) : png(size)));
  const head = Buffer.alloc(6 + 16 * sizes.length);
  head.writeUInt16LE(1, 2);
  head.writeUInt16LE(sizes.length, 4);
  let offset = head.length;
  for (const [i, size] of sizes.entries()) {
    const entry = 6 + 16 * i;
    const bytes = images[i]?.length ?? 0;
    head.set([size % 256, size % 256, 0, 0], entry);
    head.writeUInt16LE(1, entry + 4);
    head.writeUInt16LE(32, entry + 6);
    head.writeUInt32LE(bytes, entry + 8);
    head.writeUInt32LE(offset, entry + 12);
    offset += bytes;
  }
  return Buffer.concat([head, ...images]);
}

export function icns(): Buffer {
  const types: [string, number][] = [
    ["icp4", 16],
    ["icp5", 32],
    ["icp6", 64],
    ["ic07", 128],
    ["ic08", 256],
    ["ic09", 512],
    ["ic10", 1024],
  ];
  const parts = types.map(([tag, size]) => {
    const image = png(size);
    const head = Buffer.alloc(8);
    head.write(tag, 0, "latin1");
    head.writeUInt32BE(image.length + 8, 4);
    return Buffer.concat([head, image]);
  });
  const body = Buffer.concat(parts);
  const head = Buffer.alloc(8);
  head.write("icns", 0, "latin1");
  head.writeUInt32BE(body.length + 8, 4);
  return Buffer.concat([head, body]);
}
