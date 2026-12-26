import { afterAll, beforeAll, describe, expect, test } from "bun:test";
import { createHash } from "node:crypto";
import { existsSync, mkdtempSync, readFileSync, readdirSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join, normalize } from "node:path";
import { type Item, match, search } from "../atlas/search.ts";
import { buildSite } from "../build.ts";
import { FIXTURES } from "./fixture.ts";

const COMMIT = "0123456789abcdef0123456789abcdef01234567";
const HOME = "https://maci0.github.io/openmiles/";
const outs = { fixture: "", again: "", real: "" };
const fixture = { data: join(FIXTURES, "data"), root: FIXTURES, landing: false, commit: COMMIT };

beforeAll(async () => {
  for (const k of Object.keys(outs) as (keyof typeof outs)[]) outs[k] = mkdtempSync(join(tmpdir(), `openmiles-${k}-`));
  await buildSite({ ...fixture, out: outs.fixture });
  await buildSite({ ...fixture, out: outs.again });
  await buildSite({ out: outs.real, commit: COMMIT });
}, 600_000);
afterAll(() => {
  for (const out of Object.values(outs)) rmSync(out, { recursive: true, force: true });
});

const files = (dir: string) =>
  readdirSync(dir, { recursive: true, withFileTypes: true })
    .filter((f) => f.isFile())
    .map((f) => join(f.parentPath, f.name).slice(dir.length + 1))
    .sort();
const digest = (dir: string) => files(dir).map((f) => `${f} ${createHash("sha256").update(readFileSync(join(dir, f))).digest("hex")}`);
const read = (dir: string, f: string) => readFileSync(join(dir, f), "utf8");
const decode = (s: string) => s.replace(/&#(\d+);/g, (_, n) => String.fromCharCode(Number(n))).replaceAll("&amp;", "&").replaceAll("&quot;", '"');

type Attribute = { tag: string; name: string; value: string; rel: string };
function* attributes(html: string): Generator<Attribute> {
  // Script and style bodies are not markup.
  const markup = html.replace(/(<(script|style)\b[^>]*>)[\s\S]*?<\/\2>/g, "$1");
  for (const [text, tag] of markup.matchAll(/<([a-z][\w-]*)\b[^>]*>/gi)) {
    const rel = /\brel="([^"]*)"/.exec(text)?.[1] ?? "";
    for (const [, name, value] of text.matchAll(/\s(href|src|srcset|poster|data|action|xlink:href|content)="([^"]*)"/g)) yield { tag: (tag as string).toLowerCase(), name: name as string, value: decode(value as string), rel };
  }
}

describe("the built site", () => {
  test("the same input gives the same bytes", () => {
    expect(digest(outs.again)).toEqual(digest(outs.fixture));
  });

  test("everything a host needs is there", () => {
    const all = files(outs.fixture);
    for (const f of ["atlas/index.html", "atlas/map/index.html", "atlas/calls/index.html", "atlas/findings/index.html", "atlas/voice/index.html", "shared/win2k.css", "shared/win2k-LICENSE.txt", "shared/site.css", "shared/icons/play.svg", "shared/fonts/arimo.woff2", "shared/fonts/cousine-400.woff2", "shared/fonts/cousine-700.woff2", "shared/fonts/arimo-OFL.txt", "shared/fonts/cousine-OFL.txt", "shared/brand/icon.svg", "404.html", ".nojekyll", "robots.txt", "sitemap.xml"]) expect(all).toContain(f);
    expect(all.filter((f) => f.endsWith(".ts"))).toEqual([]);
    expect(read(outs.fixture, "sitemap.xml")).toContain(`<loc>${HOME}atlas/voice/</loc>`);
  });

  for (const which of ["fixture", "real"] as const) {
    test(`${which}: no link, asset or anchor is broken`, () => {
      const out = outs[which];
      const ids = new Map<string, Set<string>>();
      const idsOf = (f: string) => {
        const known = ids.get(f) ?? new Set([...read(out, f).matchAll(/\sid="([^"]*)"/g)].map((m) => decode(m[1] as string)));
        ids.set(f, known);
        return known;
      };
      const broken: string[] = [];
      for (const f of files(out).filter((x) => x.endsWith(".html"))) {
        // Without a landing page the front of the site is missing on purpose.
        for (const a of attributes(read(out, f))) {
          // The base of 404.html is the front of the site, where the file itself lies.
          if (a.tag === "base" || a.name === "content" || /^(https?:|data:|mailto:)/.test(a.value)) continue;
          for (const link of a.name === "srcset" ? a.value.split(",").map((s) => s.trim().split(" ")[0] as string) : [a.value]) {
            const [path = "", hash] = link.split("#") as [string, string | undefined];
            const bare = path.split("?")[0] as string;
            if (link.startsWith("/")) broken.push(`${f}: ${link} is not relative`);
            let target = bare === "" ? f : normalize(join(dirname(f), bare));
            if (target === "." || target === "./") target = "index.html";
            else if (target.endsWith("/")) target += "index.html";
            if (target === "index.html" && which === "fixture") continue;
            if (!existsSync(join(out, target))) broken.push(`${f}: ${link} leads nowhere`);
            else if (hash && target.endsWith(".html") && !idsOf(target).has(decodeURIComponent(hash))) broken.push(`${f}: ${link} names no element`);
          }
        }
      }
      expect(broken).toEqual([]);
    }, 60_000);

    test(`${which}: nothing is fetched from another host`, () => {
      const out = outs[which];
      const outside: string[] = [];
      for (const f of files(out)) {
        if (f.endsWith(".html")) for (const a of attributes(read(out, f))) if (/^(https?:)?\/\//.test(a.value) && !(a.name === "href" && (a.tag === "a" || a.rel === "canonical")) && a.name !== "content") outside.push(`${f}: ${a.value}`);
        if (/\.(css|html|svg)$/.test(f)) for (const [, url] of read(out, f).matchAll(/(?:url\(|@import)\s*["']?((?:https?:)?\/\/[^"')]+)/g)) outside.push(`${f}: ${url}`);
        if (f.endsWith(".js")) for (const [url] of read(out, f).matchAll(/https?:\/\/[^\s"'`)]+/g)) if (!url.startsWith("http://www.w3.org/")) outside.push(`${f}: ${url}`);
      }
      expect(outside).toEqual([]);
    });

    test(`${which}: ids are unique and pages are described`, () => {
      const seen = new Map<string, string>();
      for (const f of files(outs[which]).filter((x) => x.startsWith("atlas/") && x.endsWith(".html"))) {
        const page = read(outs[which], f);
        const all = [...page.matchAll(/\sid="([^"]*)"/g)].map((m) => m[1] as string);
        expect(all.filter((id, i) => all.indexOf(id) !== i)).toEqual([]);
        const title = /<title>([^<]+)<\/title>/.exec(page)?.[1] ?? "";
        expect(title.length).toBeGreaterThan(5);
        expect(seen.get(title)).toBeUndefined();
        seen.set(title, f);
        expect(/<meta name="description" content="([^"]{30,})"/.test(page)).toBe(true);
        expect(page.match(/<h1\b/g)?.length).toBe(1);
        expect(page).not.toContain("\u2014");
      }
    });
  }

  test("source links pin the commit and the line", () => {
    const page = read(outs.fixture, "atlas/voice/index.html");
    expect(page).toContain(`https://github.com/maci0/openmiles/blob/${COMMIT}/src/voice.zig#L13`);
  });

  test("a machine page reads without scripts", () => {
    const page = read(outs.fixture, "atlas/voice/index.html");
    for (const text of ["Voice playback", "The image is accepted and the voice is armed.", "The mixer reads frames from the voice.", "Every pass has been heard.", "Any state", "reports <code>SMP_DONE</code>"]) expect(page).toContain(text);
    expect(page.match(/<svg class="diagram/g)?.length).toBe(2);
    expect(page.match(/data-row="/g)?.length).toBe(12);
  });

  test("the index and the contents tree list every machine once, in one order", () => {
    const machines = files(outs.real).filter((f) => /^atlas\/[^/]+\/index\.html$/.test(f) && read(outs.real, f).includes('id="machine"'));
    const index = read(outs.real, "atlas/index.html");
    const listed = [...index.matchAll(/<tr><td><a href="([^"]+)\/"/g)].map((m) => m[1] as string);
    const tree = [...index.matchAll(/<li><a class="win2k-tree-label" href="\.\.\/atlas\/([^"]+)\/"/g)].map((m) => m[1]);
    expect(listed.length).toBeGreaterThan(0);
    expect(listed.toSorted()).toEqual(machines.map((f) => f.split("/")[1] as string).sort());
    expect(tree).toEqual(listed);
  });

  test("a machine page opens the tree at its own machine", () => {
    const page = read(outs.fixture, "atlas/voice/index.html");
    expect(page.match(/<details open>/g)?.length).toBe(1);
    expect(page.match(/ aria-current="page"/g)?.length).toBe(1);
    expect(page).toContain('<a class="win2k-tree-label" href="../../atlas/voice/" aria-current="page">Voice playback</a>');
  });

  test("data cannot close the script element it is stored in", () => {
    for (const f of files(outs.real).filter((x) => /^atlas\/[^/]+\/index\.html$/.test(x))) {
      const data = /<script type="application\/json" id="machine">([\s\S]*?)<\/script>/.exec(read(outs.real, f))?.[1];
      if (data !== undefined) expect(() => JSON.parse(data)).not.toThrow();
    }
  });
});

describe("search", () => {
  const items = () => JSON.parse(read(outs.fixture, "atlas/assets/search.json")) as Item[];
  test("finds machines, states, calls and findings", () => {
    expect(search(items(), "voice")[0]).toMatchObject({ k: "m", u: "voice/" });
    expect(search(items(), "AIL_stop")[0]?.k).toBe("c");
    expect(search(items(), "never held a sound")[0]?.k).toBe("f");
    expect(search(items(), "voice stopped")[0]).toMatchObject({ k: "s", u: "voice/#state-stopped" });
  });
  test("forgives missing letters and refuses nonsense", () => {
    expect(search(items(), "stpsmpl")[0]?.t).toBe("AIL_stop_sample");
    expect(search(items(), "zzqx")).toEqual([]);
    expect(match("Sample playback", "playbak")).toBeGreaterThan(0);
    expect(match("Timer tick", "tick")).toBeGreaterThan(match("Statistick", "tick"));
  });
  test("names each machine of a call once", () => {
    for (const item of (JSON.parse(read(outs.real, "atlas/assets/search.json")) as Item[]).filter((i) => i.k === "c")) {
      const machines = item.w.split(", ");
      expect(new Set(machines).size).toBe(machines.length);
    }
  });
});
