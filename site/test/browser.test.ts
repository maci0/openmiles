// What only a browser can say: the text sizes the build assumed are the ones that are drawn.
import { afterAll, beforeAll, describe, expect, test } from "bun:test";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, normalize } from "node:path";
import { buildSite } from "../build.ts";

const BROWSER = process.env.CHROMIUM ?? ["chromium", "google-chrome-stable", "google-chrome", "chromium-browser"].map((name) => Bun.which(name)).find((path) => path !== null);
const BASE = "/openmiles/";
const WIDTHS = [320, 390, 600, 768, 1024, 1280, 1440, 1920, 2560];
const LIMIT = 240_000;

describe.skipIf(!BROWSER)("in a browser", () => {
  let out = "";
  let pages: string[] = [];
  beforeAll(async () => {
    out = mkdtempSync(join(tmpdir(), "openmiles-browser-"));
    pages = (await buildSite({ out, commit: "0".repeat(40), landing: false })).filter((p) => p.startsWith("atlas/"));
  }, LIMIT);
  afterAll(() => rmSync(out, { recursive: true, force: true }));

  test("every text stays inside its box at every width", async () => {
    const address = (page: string) => BASE + page.replace(/index\.html$/, "");
    const general = pages.filter((p) => /^atlas\/(index|(map|calls|findings)\/index)\.html$/.test(p));
    const machines = pages.filter((p) => !general.includes(p));
    const jobs = [...general.map((p) => ({ path: address(p), widths: WIDTHS })), { path: `${BASE}no-such-page/`, widths: WIDTHS }, ...machines.map((p) => ({ path: address(p), widths: [320, 1440] }))];
    const script = await Bun.build({ entrypoints: [join(import.meta.dir, "browser/page.ts")], target: "browser" });
    const code = await script.outputs[0]?.text();
    const report = Promise.withResolvers<{ visits: number; found: string[] }>();
    const server = Bun.serve({
      port: 0,
      hostname: "127.0.0.1",
      async fetch(request) {
        const { pathname } = new URL(request.url);
        if (pathname === "/") return new Response(`<!doctype html><title>check</title><body><script type="module">${code}</script>`, { headers: { "content-type": "text/html" } });
        if (pathname === "/jobs") return Response.json(jobs);
        if (pathname === "/report") {
          report.resolve((await request.json()) as { visits: number; found: string[] });
          return new Response();
        }
        const inner = normalize(pathname.slice(BASE.length)).replace(/^\.?\/?$/, "index.html").replace(/\/$/, "/index.html");
        const file = Bun.file(join(out, inner));
        if (pathname.startsWith(BASE) && !inner.startsWith("..") && (await file.exists())) return new Response(file);
        return new Response(Bun.file(join(out, "404.html")), { status: 404 });
      },
    });
    const profile = mkdtempSync(join(tmpdir(), "openmiles-profile-"));
    const log = join(profile, "stderr.log");
    const browser = Bun.spawn([BROWSER as string, "--headless=new", "--disable-gpu", "--no-first-run", "--force-prefers-reduced-motion", `--user-data-dir=${profile}`, "--remote-debugging-port=0", server.url.href], { stdout: "ignore", stderr: Bun.file(log) });
    const timer = setTimeout(() => report.reject(new Error("the browser sent no report")), LIMIT - 10_000);
    // A browser that cannot start (no usable sandbox, say) exits at once: say why instead of waiting.
    void browser.exited.then(async (status) => report.reject(new Error(`the browser exited with ${status}: ${(await Bun.file(log).text()).slice(-2000)}`))).catch(report.reject);
    try {
      const { visits, found } = await report.promise;
      expect(found).toEqual([]);
      expect(visits).toBe(jobs.reduce((n, j) => n + j.widths.length, 0));
    } finally {
      clearTimeout(timer);
      browser.kill();
      await browser.exited;
      server.stop(true);
      rmSync(profile, { recursive: true, force: true, maxRetries: 5, retryDelay: 100 });
    }
  }, LIMIT);
});
