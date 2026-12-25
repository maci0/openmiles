import { afterAll, beforeAll, describe, expect, test } from "bun:test";
import { existsSync, mkdtempSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { buildLanding } from "./build.ts";
import { RELEASES } from "./data.ts";
import { type Loop, LOOP_SECONDS, RATE, renderLoop } from "./loop.ts";
import { type Call, CALL_NAMES, type Phase, Sample, type Status, type Voice } from "./sample.ts";

const REPO = join(import.meta.dir, "../..");

/** ma_sound without the sound. */
class FakeVoice implements Voice {
  playing = false;
  position = 0;
  start(): void { this.playing = true; this.position += 1; }
  stop(): void { this.playing = false; }
  rewind(): void { this.position = 0; }
}

describe("sample state machine, as src/engine/digital.zig", () => {
  const cases: readonly (readonly [Call[], Status, Phase, string])[] = [
    [[], 2, "done", "a fresh sample is SMP_DONE"],
    [["start"], 4, "playing", "start plays"],
    [["start", "pause"], 4, "paused", "a paused sample still reports SMP_PLAYING"],
    [["start", "pause", "resume"], 4, "playing", "resume continues"],
    [["start", "pause", "start"], 4, "playing", "start restarts a paused sample"],
    [["start", "stop"], 8, "stopped", "stop"],
    [["start", "pause", "stop"], 8, "stopped", "a paused sample can be stopped"],
    [["start", "stop", "pause"], 8, "stopped", "pause needs an audible voice"],
    [["start", "stop", "end"], 8, "stopped", "end after stop is a no-op"],
    [["start", "stop", "resume"], 4, "playing", "resume after stop"],
    [["start", "end"], 2, "done", "end"],
    [["start", "pause", "end"], 2, "done", "a paused sample can be ended"],
    [["start", "end", "stop"], 2, "done", "stop after end is a no-op"],
    [["start", "end", "resume"], 4, "playing", "resume clears done"],
    [["resume"], 4, "playing", "resume starts a fresh sample, as legacy Miles did"],
    [["stop"], 2, "done", "stop on a fresh sample is a no-op"],
    [["pause"], 2, "done", "pause on a fresh sample is a no-op"],
  ];
  for (const [calls, status, phase, name] of cases) {
    test(name, () => {
      const sample = new Sample(new FakeVoice());
      for (const call of calls) sample[call]();
      expect(sample.status()).toBe(status);
      expect(sample.phase()).toBe(phase);
    });
  }

  test("start rewinds, resume and a repeated start do not", () => {
    const voice = new FakeVoice();
    const sample = new Sample(voice);
    sample.start();
    sample.start();
    expect(voice.position).toBe(1);
    sample.pause();
    sample.resume();
    expect(voice.position).toBe(2);
    sample.stop();
    sample.start();
    expect(voice.position).toBe(1);
  });
});

describe("the loop", () => {
  let loop: Loop;
  beforeAll(() => { loop = renderLoop(); });

  test("stays inside full scale with room to spare", () => {
    for (const side of [loop.left, loop.right]) {
      let peak = 0;
      let sum = 0;
      for (const x of side) { peak = Math.max(peak, Math.abs(x)); sum += x; }
      expect(peak).toBeGreaterThan(0.5);
      expect(peak).toBeLessThanOrEqual(0.801);
      expect(Math.abs(sum / side.length)).toBeLessThan(0.001);
    }
  });

  test("joins its own start without a click", () => {
    const from = Math.round(loop.loopStart * RATE);
    const to = Math.round(loop.loopEnd * RATE);
    expect(to - from).toBe(Math.round(LOOP_SECONDS * RATE));
    for (const side of [loop.left, loop.right]) {
      // The step across the seam is no larger than a loud passage makes anyway.
      expect(Math.abs((side[from] ?? 0) - (side[to - 1] ?? 0))).toBeLessThan(0.05);
    }
  });

  test("opens from silence and has no silent bar", () => {
    expect(Math.abs(loop.left[0] ?? 1)).toBeLessThan(0.01);
    const bar = Math.floor((LOOP_SECONDS / 16) * RATE);
    for (let i = 0; i < 16; i++) {
      const energy = loop.left.subarray(i * bar, (i + 1) * bar).reduce((sum, x) => sum + x * x, 0);
      expect(Math.sqrt(energy / bar)).toBeGreaterThan(0.05);
    }
  });
});

/** The names src/main.zig emits for each version, one list a version. */
function exportedNames(versions: readonly number[]): string[][] {
  const list = `
import sys
sys.dont_write_bytecode = True
sys.path.insert(0, "scripts")
import check_header as c
text = (c.ROOT / "src" / "main.zig").read_text(encoding="utf-8")
table, never = c.parse_exports(text), c.parse_never_export(text)
for v in sys.argv[1:]: print(*(n for n in table if c.emitted(table, never, n, int(v))))`;
  const run = Bun.spawnSync(["python3", "-c", list, ...versions.map(String)], { cwd: REPO, timeout: 20_000 });
  expect(run.stderr.toString()).toBe("");
  return run.stdout.toString().trim().split("\n").map((line) => line.split(" "));
}

test("export counts match the table in src/main.zig", () => {
  const counts = exportedNames(RELEASES.map((p) => p.encoded)).map((names) => names.length);
  expect(counts).toEqual(RELEASES.map((p) => p.exports));
});

test("every AIL_ call the page names is one the default build exports", () => {
  const [exported = []] = exportedNames([90]);
  const shown = ["index.html", "player.ts"].map((file) => readFileSync(join(import.meta.dir, file), "utf8")).join("\n");
  const named = new Set([...`${shown} ${Object.values(CALL_NAMES).join(" ")}`.matchAll(/\bAIL_\w+/g)].map(([name]) => name));
  expect(named.size).toBeGreaterThan(6);
  expect([...named].filter((name) => !exported.includes(name))).toEqual([]);
});

test("each reference DLL is the one the parity sweep names", () => {
  const sweep = readFileSync(join(REPO, "docs/EXPORT_PARITY.md"), "utf8").replace(/\s+/g, " ");
  expect(sweep).toContain(RELEASES.map((p) => p.reference).join(", "));
});

describe("the built page", () => {
  const out = mkdtempSync(join(tmpdir(), "openmiles-landing-"));
  let html = "";
  beforeAll(async () => {
    await buildLanding(out);
    html = readFileSync(join(out, "index.html"), "utf8");
  });
  afterAll(() => rmSync(out, { recursive: true, force: true }));

  test("fills every slot and lists every build", () => {
    expect(html).not.toContain("{{");
    const listed = [...html.matchAll(/name="version" value="([^"]+)"/g)].map((m) => m[1]);
    expect(listed).toEqual(RELEASES.map((p) => p.version).reverse());
    // What Copy puts on the clipboard.
    const command = /<div class="command"><code[^>]*>(.*?)<\/code>/.exec(html)?.[1] ?? "";
    expect(command.replace(/<[^>]*>/g, "")).toBe("zig build -Dtarget=x86-windows -Doptimize=ReleaseFast -Dmss-version=9");
  });

  test("loads nothing from another host, and nothing by absolute path", () => {
    const loaded = [...html.matchAll(/<(?:script|img|link)\b[^>]*?\b(?:src|href)="([^"]+)"/g)].map((m) => m[1] ?? "");
    expect(loaded.length).toBeGreaterThan(6);
    for (const url of loaded) {
      if (url === "https://maci0.github.io/openmiles/") continue; // canonical, not fetched
      expect(url).toMatch(/^(?:shared\/|landing-)/);
      if (url.startsWith("landing-")) expect(existsSync(join(out, url))).toBe(true);
    }
  });

  test("keeps to the voice: no dashes for drama, no exclamation marks", () => {
    const copy = html.replace(/<(script|style|svg)\b[\s\S]*?<\/\1>/g, "").replace(/<[^>]*>/g, "");
    expect(copy).not.toMatch(/[\u2013\u2014!]/);
  });

  test("credits the vendored versions the README lists", () => {
    const readme = readFileSync(join(REPO, "README.md"), "utf8");
    for (const [name, version] of [["miniaudio", "0.11.25"], ["TinySoundFont", "0.9"], ["TinyMidiLoader", "0.7"]] as const) {
      expect(readme).toMatch(new RegExp(`\\[${name}\\]\\([^)]*\\) \\| v${version.replaceAll(".", "\\.")} `));
      expect(html).toMatch(new RegExp(`${name}(?:</a>)? ${version.replaceAll(".", "\\.")}`));
    }
  });
});
