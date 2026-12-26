// Writes the atlas: pages, stylesheet, scripts and search index.
import { createHash } from "node:crypto";
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { layout } from "./layout.ts";
import { DATA, ROOT, loadAtlas } from "./load.ts";
import { notFound } from "./notfound.ts";
import { type Context, type Drawn, RESERVED, atlasPages } from "./pages.ts";
import type { Machine } from "./schema.ts";
import { searchItems } from "./search.ts";
import { subsystemOrder } from "./subsystems.ts";
import { win2kCss } from "../shared/win2k.ts";

export type AtlasOptions = { out: string; commit: string; data?: string; root?: string; draft?: boolean };

// The room a drawing has on a 1440 by 900 screen, and on a phone.
export const WIDE = { w: 820, h: 560, column: false };
export const TALL = { w: 360, h: 480, column: true };
const HERE = import.meta.dir;

async function script(entry: string): Promise<string> {
  const built = await Bun.build({ entrypoints: [join(HERE, "client", entry)], target: "browser", format: entry === "theme.ts" ? "iife" : "esm", minify: true });
  const file = built.outputs[0];
  if (!built.success || !file) throw new Error(`${entry}: ${built.logs.map(String).join("\n")}`);
  return file.text();
}

function sorted(machines: Machine[]): Machine[] {
  return machines.toSorted((a, b) => subsystemOrder(a.subsystem) - subsystemOrder(b.subsystem) || compare(a.subsystem, b.subsystem) || compare(a.title, b.title));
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
  if (!machines.length) throw new Error("no machines to show");
  const drawn: Drawn[] = [];
  for (const machine of sorted(machines)) drawn.push({ machine, wide: await layout(machine, WIDE), tall: await layout(machine, TALL) });

  const css = readFileSync(join(HERE, "atlas.css"), "utf8");
  const files: Record<string, string> = {
    "atlas/assets/atlas.css": css,
    "atlas/assets/atlas.js": await script("main.ts"),
    "atlas/assets/theme.js": await script("theme.ts"),
    "atlas/assets/search.json": JSON.stringify(searchItems(drawn.map((d) => d.machine))),
  };
  const shared = [win2kCss(), readFileSync(join(HERE, "../shared/site.css"), "utf8")];
  const stamp = createHash("sha256").update([...shared, ...Object.values(files)].join("\0")).digest("hex").slice(0, 10);
  const context: Context = { drawn, sources, commit: options.commit, stamp };
  const pages = atlasPages(context);
  for (const p of pages) write(join(options.out, p.path), p.html);
  write(join(options.out, "404.html"), notFound(context));
  for (const [name, text] of Object.entries(files)) write(join(options.out, name), text);
  return pages.map((p) => p.path);
}
