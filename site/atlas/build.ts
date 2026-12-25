// Writes the atlas: pages, stylesheet, scripts and search index.
import { createHash } from "node:crypto";
import { existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { layout } from "./layout.ts";
import { DATA, ROOT, loadAtlas } from "./load.ts";
import { notFound } from "./notfound.ts";
import { type Context, type Drawn, RESERVED, atlasPages } from "./pages.ts";
import type { Machine } from "./schema.ts";
import { searchItems } from "./search.ts";
import { shelfOrder } from "./subsystems.ts";

export type AtlasOptions = { out: string; commit: string; data?: string; root?: string; draft?: boolean };

export const WIDE = { w: 1040, h: 500, column: false };
export const TALL = { w: 370, h: 520, column: true };
const HERE = import.meta.dir;

async function script(entry: string): Promise<string> {
  const built = await Bun.build({ entrypoints: [join(HERE, "client", entry)], target: "browser", format: entry === "theme.ts" ? "iife" : "esm", minify: true });
  const file = built.outputs[0];
  if (!built.success || !file) throw new Error(`${entry}: ${built.logs.map(String).join("\n")}`);
  return file.text();
}

function sorted(machines: Machine[]): Machine[] {
  // Machines stay together with the ones they are related to where the shelf allows it.
  return machines.toSorted((a, b) => shelfOrder(a.subsystem) - shelfOrder(b.subsystem) || compare(a.subsystem, b.subsystem) || compare(a.title, b.title));
}
const compare = (a: string, b: string) => (a < b ? -1 : a > b ? 1 : 0);

export function write(path: string, content: string): void {
  mkdirSync(dirname(path), { recursive: true });
  writeFileSync(path, content);
}

// Returns the site-relative path of every page written, apart from 404.html.
export async function buildAtlas(options: AtlasOptions): Promise<string[]> {
  const { machines, sources } = loadAtlas(options.data ?? DATA, options.root ?? ROOT, options.draft);
  const taken = machines.find((m) => RESERVED.includes(m.id));
  if (taken) throw new Error(`machine id ${taken.id} is the address of an atlas page`);
  if (!machines.length) throw new Error("no machines to print");
  const drawn: Drawn[] = [];
  for (const machine of sorted(machines)) drawn.push({ machine, wide: await layout(machine, WIDE), tall: await layout(machine, TALL) });

  const css = readFileSync(join(HERE, "atlas.css"), "utf8");
  const files: Record<string, string> = {
    "atlas/assets/atlas.css": css,
    "atlas/assets/atlas.js": await script("main.ts"),
    "atlas/assets/theme.js": await script("theme.ts"),
    "atlas/assets/search.json": JSON.stringify(searchItems(drawn.map((d) => d.machine))),
  };
  const stamp = createHash("sha256").update(Object.values(files).join("\0")).digest("hex").slice(0, 10);
  const context: Context = { drawn, sources, commit: options.commit, stamp, wordmark: brand("wordmark.svg") };
  const pages = atlasPages(context);
  for (const p of pages) write(join(options.out, p.path), p.html);
  write(join(options.out, "404.html"), notFound(context));
  for (const [name, text] of Object.entries(files)) write(join(options.out, name), text);
  return pages.map((p) => p.path);
}

// Brand art is inlined so that it follows the ink of the page; ids would clash and are dropped.
function brand(name: string): string {
  const path = join(HERE, "../shared/brand", name);
  if (!existsSync(path)) return "OpenMiles";
  return readFileSync(path, "utf8")
    .replace(/<title[\s\S]*?<\/title>/, "")
    .replace(/ role="img"| aria-labelledby="[^"]*"/g, "")
    .replace("<svg", '<svg aria-hidden="true" focusable="false"')
    .trim();
}
