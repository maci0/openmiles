// Writes the landing page into an output root. Shared fonts, tokens and brand
// files are the caller's job: the page expects them under ./shared/.
import { mkdir } from "node:fs/promises";
import { join } from "node:path";
import { disc, footmark, machine, mark, pictogram, wordmark } from "./art.ts";
import { PRESSINGS, buildCommand, type Pressing } from "./data.ts";
import { renderLoop } from "./loop.ts";

const HERE = import.meta.dir;
const id = (pressing: Pressing): string => `v${pressing.version.replace(".", "-")}`;

function sleeve(pressing: Pressing, index: number): string {
  const selected = index === 0;
  return `<div class="sleeve-card" style="--i:${index};--spot:var(--${pressing.ink});--on:var(--${pressing.text})">
<button type="button" role="tab" id="tab-${id(pressing)}" aria-controls="${id(pressing)}" aria-selected="${selected}" tabindex="${selected ? 0 : -1}"><span class="visually-hidden">Miles </span>${pressing.version}</button>
<img src="shared/brand/sleeves/${pressing.version}.svg" alt="" width="600" height="600" loading="lazy" decoding="async" draggable="false">
</div>`;
}

function notes(pressing: Pressing): string {
  // One span an argument, so a line never breaks at a hyphen inside a flag.
  const command = buildCommand(pressing.version).split(" ").map((word) => `<span>${word}</span>`).join(" ");
  return `<div class="note" id="${id(pressing)}" style="--spot:var(--${pressing.ink});--on:var(--${pressing.text})">
<h3><span class="visually-hidden">Miles </span>${pressing.version}</h3>
<div class="liner">
<p class="era">${pressing.era}</p>
<p class="adds">${pressing.adds}${pressing.note ? ` ${pressing.note}` : ""}</p>
<dl>
<div class="count"><dt>Exported names</dt><dd>${pressing.exports}</dd></div>
<div class="count"><dt>Missing against ${pressing.reference}</dt><dd>0</dd></div>
</dl>
<p class="targets">Miles ran on ${pressing.targets}.</p>
<div class="command"><pre><code>${command}</code></pre><button type="button" class="copy">Copy</button></div>
</div>
</div>`;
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
  const rings = disc(renderLoop());
  // The newest pressing stands at the front of the crate.
  const newestFirst = [...PRESSINGS].reverse();
  const slots: Record<string, string> = {
    style: await bundle("style.css", outDir),
    app: await bundle("app.ts", outDir),
    wordmark: wordmark(),
    sleeves: newestFirst.map(sleeve).join("\n"),
    notes: newestFirst.map(notes).join("\n"),
    pictogram1: pictogram(1),
    pictogram2: pictogram(2),
    pictogram3: pictogram(3),
    pictogram4: pictogram(4),
    cut: rings.cut,
    blank: rings.blank,
    machine: machine(),
    footmark: footmark(),
    mark: mark("mini-mark"),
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
