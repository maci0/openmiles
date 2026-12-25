// Draws every OpenMiles brand asset. Rerun after changing anything beside this
// file, site/DESIGN.md's palette, or the export table in src/main.zig:
//
//   cd site && bun install && bun run shared/brand/generate.ts
//
// Needs uv (it fetches the pinned fontTools and Python 3.12) and librsvg's
// rsvg-convert (og.png only). The same inputs give the same bytes; og.png also
// depends on the librsvg version. Every glyph is an outline, because GitHub
// renders an SVG in <img> without web fonts.
//
// Writes:
//   site/shared/brand/   mark, wordmark, favicon, og.png, sleeves/<version>.svg
//   docs/                logo, logo-light, logo-dark, icon.{svg,png,ico,icns},
//                        banner-light, banner-dark, banner-sleeves
import { mkdir } from "node:fs/promises";
import { join, resolve } from "node:path";
import { markSvg, posterSvg, wordmarkSvg } from "./identity.ts";
import { icns, ico, iconSvg, png } from "./icon.ts";
import { INK, loadFonts, type Prep, STOCK, VERMILION } from "./kit.ts";
import { sheetSvg, sleeves, sleeveSvg } from "./sleeves.ts";

const here = import.meta.dir;
const docs = resolve(here, "../../../docs");

async function run(command: string[], stdin?: string): Promise<Uint8Array> {
  const child = Bun.spawn(command, {
    stdin: stdin === undefined ? "ignore" : new Blob([stdin]),
    stdout: "pipe",
    stderr: "inherit",
    timeout: 120_000,
  });
  const out = await new Response(child.stdout).bytes();
  if ((await child.exited) !== 0) throw new Error(`${command[0]} failed`);
  return out;
}

const prep = JSON.parse(
  new TextDecoder().decode(
    await run([
      "uv",
      "run",
      "--no-project",
      "--no-config",
      "--python",
      "3.12",
      "--with",
      "fonttools==4.66.1",
      "--with",
      "brotli==1.2.0",
      "python",
      "-B",
      join(here, "prep.py"),
    ]),
  ),
) as Prep;
loadFonts(prep.fonts);

const series = sleeves(prep.exports);
const plain = { height: 760, field: VERMILION, ink: INK, spot: STOCK };
const card = posterSvg({ ...plain, height: 882 });

const files: [string, string | Uint8Array][] = [
  [join(here, "mark.svg"), markSvg()],
  [
    join(here, "wordmark.svg"),
    wordmarkSvg("currentColor", "var(--spot, #f4411f)", { width: 1200 }),
  ],
  [join(here, "favicon.svg"), iconSvg(false)],
  [join(here, "og.png"), await run(["rsvg-convert", "-w", "1200", "-h", "630"], card)],
  ...series.map((s): [string, string] => [join(here, "sleeves", `${s.version}.svg`), sleeveSvg(s)]),
  [
    join(docs, "logo.svg"),
    wordmarkSvg(INK, STOCK, { width: 480, pad: 20, field: VERMILION, fixed: true }),
  ],
  [join(docs, "logo-light.svg"), wordmarkSvg(INK, VERMILION, { width: 480, fixed: true })],
  [join(docs, "logo-dark.svg"), wordmarkSvg(STOCK, VERMILION, { width: 480, fixed: true })],
  [join(docs, "banner-light.svg"), posterSvg(plain)],
  [join(docs, "banner-dark.svg"), posterSvg({ ...plain, field: INK, ink: STOCK, spot: VERMILION })],
  [join(docs, "banner-sleeves.svg"), sheetSvg(series)],
  [join(docs, "icon.svg"), iconSvg(true)],
  [join(docs, "icon.png"), png(1024)],
  [join(docs, "icon.ico"), ico([16, 24, 32, 48, 64, 128, 256])],
  [join(docs, "icon.icns"), icns()],
];

await mkdir(join(here, "sleeves"), { recursive: true });
for (const [path, data] of files) await Bun.write(path, data);
console.log(`wrote ${files.length} files`);
