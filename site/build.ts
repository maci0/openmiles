// bun run build                 site/dist, ready to publish under /openmiles/
// bun run build --draft         leaves out machines that do not validate yet
// bun run build --out <dir>     builds somewhere else
import { spawnSync } from "node:child_process";
import { copyFileSync, existsSync, mkdirSync, readdirSync, rmSync } from "node:fs";
import { join, resolve } from "node:path";
import { parseArgs } from "node:util";
import { type AtlasOptions, buildAtlas, write } from "./atlas/build.ts";
import { SITE } from "./atlas/pages.ts";
import { copyWin2k } from "./shared/win2k.ts";

const HERE = import.meta.dir;
const FONTS = [
  { from: "@fontsource-variable/arimo", file: "arimo-latin-wght-normal.woff2", to: "arimo" },
  { from: "@fontsource/cousine", file: "cousine-latin-400-normal.woff2", to: "cousine-400" },
  { from: "@fontsource/cousine", file: "cousine-latin-700-normal.woff2", to: "cousine-700" },
];
// The logo has one home, docs/: the README and the site show the same files.
const LOGOS = ["icon.svg", "logo-light.svg", "logo-dark.svg"];

export type SiteOptions = Omit<AtlasOptions, "commit"> & { commit?: string; landing?: boolean };

function commitHash(): string {
  const sha = process.env.GITHUB_SHA?.trim() || spawnSync("git", ["-C", HERE, "rev-parse", "HEAD"], { encoding: "utf8", timeout: 10_000 }).stdout?.trim();
  if (!sha || !/^[0-9a-f]{40}$/.test(sha)) throw new Error("no commit to link the source to: set GITHUB_SHA or build inside the repository");
  return sha;
}

function copyShared(out: string): void {
  const shared = join(out, "shared");
  mkdirSync(join(shared, "fonts"), { recursive: true });
  copyFileSync(join(HERE, "shared/site.css"), join(shared, "site.css"));
  copyWin2k(shared);
  for (const { from, file, to } of FONTS) {
    const font = join(HERE, "node_modules", from);
    copyFileSync(join(font, "files", file), join(shared, "fonts", `${to}.woff2`));
    copyFileSync(join(font, "LICENSE"), join(shared, "fonts", `${to.replace(/-\d+$/, "")}-OFL.txt`));
  }
  mkdirSync(join(shared, "brand"));
  for (const logo of LOGOS) copyFileSync(join(HERE, "../docs", logo), join(shared, "brand", logo));
  copyFileSync(join(HERE, "shared/brand/og.png"), join(shared, "brand/og.png"));
}

export async function buildSite(options: SiteOptions): Promise<string[]> {
  const { out } = options;
  const commit = options.commit ?? commitHash();
  rmSync(out, { recursive: true, force: true });
  copyShared(out);
  const pages = await buildAtlas({ ...options, commit });
  const landing = join(HERE, "landing/build.ts");
  if (options.landing !== false && existsSync(landing)) {
    const { buildLanding } = (await import(landing)) as { buildLanding(outDir: string): Promise<void> };
    await buildLanding(out);
  }
  if (existsSync(join(out, "index.html"))) pages.unshift("index.html");
  write(join(out, ".nojekyll"), "");
  write(join(out, "robots.txt"), `User-agent: *\nAllow: /\n\nSitemap: ${SITE}sitemap.xml\n`);
  const urls = pages.map((p) => `  <url><loc>${SITE}${p.replace(/index\.html$/, "")}</loc></url>`);
  write(join(out, "sitemap.xml"), `<?xml version="1.0" encoding="UTF-8"?>\n<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">\n${urls.join("\n")}\n</urlset>\n`);
  return pages;
}

if (import.meta.main) {
  const { values } = parseArgs({ options: { draft: { type: "boolean" }, out: { type: "string" } } });
  const out = resolve(values.out ?? join(HERE, "dist"));
  const pages = await buildSite({ out, draft: values.draft });
  const files = readdirSync(out, { recursive: true, withFileTypes: true }).filter((f) => f.isFile());
  console.log(`${pages.length} pages, ${files.length} files in ${out}`);
}
