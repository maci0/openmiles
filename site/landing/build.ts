// Writes the landing page into an output root. Shared styles, fonts, icons and
// brand files are the caller's job: the page expects them under ./shared/.
import { readdirSync } from "node:fs";
import { mkdir } from "node:fs/promises";
import { join } from "node:path";
import { SUBSYSTEMS } from "../atlas/subsystems.ts";
import { RELEASES, type Release } from "./data.ts";

const HERE = import.meta.dir;
const BUILD = "zig build -Dtarget=x86-windows -Doptimize=ReleaseFast -Dmss-version=9";
const MACHINES = join(HERE, "../../docs/statemachines/data");

function row(release: Release): string {
  const { version } = release;
  const checked = version === "9" ? " checked" : "";
  return `<tr>
<th scope="row"><label class="win2k-label"><input type="radio" class="win2k-radio" name="version" value="${version}"${checked}>${version}</label></th>
<td class="years">${release.era}</td>
<td class="adds">${release.adds}</td>
<td class="num"><span>${release.exports}</span></td>
<td class="ref">${release.reference}</td>
</tr>`;
}

function topics(): { list: string; total: number } {
  let total = 0;
  const items = SUBSYSTEMS.map(({ id, name, icon }) => {
    const count = readdirSync(join(MACHINES, id)).filter((file) => file.endsWith(".json")).length;
    total += count;
    return `<li><a class="win2k-icon" href="./atlas/#${id}"><img src="shared/icons/${icon}.svg" alt="" width="32" height="32"><span class="win2k-icon-label">${name}</span></a></li>`;
  });
  return { list: items.join("\n"), total };
}

async function bundle(entry: string, outDir: string): Promise<string> {
  const result = await Bun.build({
    entrypoints: [join(HERE, entry)],
    outdir: outDir,
    naming: "landing-[hash].[ext]",
    target: "browser",
    minify: true,
  });
  const [output] = result.outputs;
  if (!result.success || !output) throw new AggregateError(result.logs, `could not bundle ${entry}`);
  return output.path.slice(output.path.lastIndexOf("/") + 1);
}

/** Build index.html and its two assets into `outDir`. */
export async function buildLanding(outDir: string): Promise<void> {
  await mkdir(outDir, { recursive: true });
  const { list, total } = topics();
  const slots: Record<string, string> = {
    style: await bundle("style.css", outDir),
    app: await bundle("app.ts", outDir),
    versions: [...RELEASES].reverse().map(row).join("\n"),
    // One span an argument, so a line never breaks at a hyphen inside a flag.
    command: BUILD.split(" ").map((word) => `<span>${word}</span>`).join(" "),
    topics: list,
    machines: `${total}`,
    groups: `${SUBSYSTEMS.length}`,
  };
  const template = await Bun.file(join(HERE, "index.html")).text();
  const html = template.replace(/\{\{(\w+)\}\}/g, (_, name: string) => {
    const value = slots[name];
    if (value === undefined) throw new Error(`index.html names an unknown slot: ${name}`);
    return value;
  });
  await Bun.write(join(outDir, "index.html"), html);
}

if (import.meta.main) {
  const outDir = process.argv[2];
  if (!outDir) {
    console.error("usage: bun landing/build.ts <out-dir>");
    process.exit(2);
  }
  await buildLanding(outDir);
}
