// The part of opentype.js 2 that kit.ts calls; the package ships no types.
declare module "opentype.js" {
  export type PathCommand =
    | { type: "M" | "L"; x: number; y: number }
    | { type: "Q"; x1: number; y1: number; x: number; y: number }
    | { type: "C"; x1: number; y1: number; x2: number; y2: number; x: number; y: number }
    | { type: "Z" };
  export type BoundingBox = { x1: number; y1: number; x2: number; y2: number };
  export type Path = { commands: PathCommand[]; getBoundingBox(): BoundingBox };
  export type Glyph = {
    getBoundingBox(): BoundingBox;
    getPath(x: number, y: number, fontSize: number): Path;
  };
  export type Font = {
    unitsPerEm: number;
    charToGlyph(char: string): Glyph;
    getPath(
      text: string,
      x: number,
      y: number,
      fontSize: number,
      options?: { kerning?: boolean; letterSpacing?: number },
    ): Path;
  };
  export function parse(buffer: ArrayBufferLike): Font;
}
