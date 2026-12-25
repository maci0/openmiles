// bun run build                 site/dist, ready to publish under /openmiles/
// bun run build --draft         leaves out machines that do not validate yet
// bun run build --out <dir>     builds somewhere else
import { spawnSync } from "node:child_process";
import { copyFileSync, cpSync, existsSync, mkdirSync, readdirSync, rmSync } from "node:fs";
import { join, resolve } from "node:path";
import { parseArgs } from "node:util";
import { type AtlasOptions, buildAtlas, write } from "./atlas/build.ts";
import { SITE } from "./atlas/pages.ts";

const HERE = import.meta.dir;
const FONTS = [
  { family: "archivo", file: "archivo-latin-standard-normal.woff2" },
  { family: "besley", file: "besley-latin-wght-normal.woff2" },
  { family: "martian-mono", file: "martian-mono-latin-standard-normal.woff2" },
];

export type SiteOptions = Omit<AtlasOptions, "commit"> & { commit?: string; landing?: boolean };

function commitHash(): string {
  const sha = process.env.GITHUB_SHA?.trim() || spawnSync("git", ["-C", HERE, "rev-parse", "HEAD"], { encoding: "utf8", timeout: 10_000 }).stdout?.trim();
  if (!sha || !/^[0-9a-f]{40}$/.test(sha)) throw new Error("no commit to link the source to: set GITHUB_SHA or build inside the repository");
  return sha;
}

function copyShared(out: string): void {
  const shared = join(out, "shared");
  mkdirSync(join(shared, "fonts"), { recursive: true });
  copyFileSync(join(HERE, "shared/tokens.css"), join(shared, "tokens.css"));
  for (const { family, file } of FONTS) {
    const from = join(HERE, "node_modules/@fontsource-variable", family);
    copyFileSync(join(from, "files", file), join(shared, "fonts", `${family}.woff2`));
    copyFileSync(join(from, "LICENSE"), join(shared, "fonts", `${family}-OFL.txt`));
  }
  const art = /\.(svg|png|ico)$/;
  const brand = join(HERE, "shared/brand");
  cpSync(brand, join(shared, "brand"), { recursive: true, filter: (from) => art.test(from) || !/\.\w+$/.test(from.slice(brand.length)) || from.endsWith("sleeves") });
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
