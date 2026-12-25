import { html } from "../html.ts";
import type { Machine } from "../schema.ts";
import { type Item, search } from "../search.ts";
import { runMachine } from "./machine.ts";
import { startSearch } from "./search.ts";

const KEY = "openmiles-theme";
const atlas = document.body.dataset.atlas ?? "./";
const version = new URL(import.meta.url).search;

function startTheme(button: HTMLButtonElement): void {
  const root = document.documentElement;
  const system = matchMedia("(prefers-color-scheme: dark)");
  const dark = () => (root.dataset.theme ? root.dataset.theme === "dark" : system.matches);
  const say = () => {
    const label = button.querySelector("span");
    if (label) label.textContent = dark() ? "Switch to the light stock" : "Switch to the dark pressing";
  };
  button.hidden = false;
  button.addEventListener("click", () => {
    const next = dark() ? "light" : "dark";
    root.dataset.theme = next;
    try {
      localStorage.setItem(KEY, next);
    } catch {
      // Without storage the choice lasts for this page only.
    }
    say();
  });
  system.addEventListener("change", say);
  say();
}

// Pointing at a phrase keeps its ties and mutes the rest of the sheet.
function startMap(poster: HTMLElement): void {
  const light = (id: string | undefined) => {
    const near = new Set(id ? [id] : []);
    for (const map of poster.querySelectorAll("svg")) {
      const raised = map.querySelector("[data-raised]");
      const own = id === undefined ? [] : [...map.querySelectorAll<SVGElement>(".ties [data-tie]")].filter((t) => (t.dataset.tie ?? "").split(" ").includes(id));
      for (const t of own) for (const end of (t.dataset.tie ?? "").split(" ")) near.add(end);
      const copies = own.map((t) => t.cloneNode() as SVGElement);
      for (const c of copies) c.removeAttribute("data-tie");
      const casings = copies.map((t) => t.cloneNode() as SVGElement);
      for (const c of casings) c.setAttribute("class", "casing");
      raised?.replaceChildren(...casings, ...copies);
    }
    poster.classList.toggle("is-listening", id !== undefined);
    for (const p of poster.querySelectorAll<SVGElement>("[data-id]")) p.classList.toggle("is-on", near.has(p.dataset.id ?? ""));
  };
  const at = (e: Event) => (e.target instanceof Element ? e.target.closest<SVGElement>("[data-id]")?.dataset.id : undefined);
  poster.addEventListener("pointerover", (e) => light(at(e)));
  poster.addEventListener("pointerleave", () => light(undefined));
  poster.addEventListener("focusin", (e) => light(at(e)));
  poster.addEventListener("focusout", () => light(undefined));
}

function startSift(root: HTMLElement): void {
  const input = root.querySelector("input");
  const count = root.querySelector("output");
  if (!input || !count) return;
  root.hidden = false;
  const sift = () => {
    const words = input.value.toLowerCase().split(/\s+/).filter(Boolean);
    let shown = 0;
    for (const family of document.querySelectorAll<HTMLElement>("[data-family]")) {
      let any = false;
      for (const call of family.querySelectorAll<HTMLElement>("[data-call]")) {
        const text = `${call.dataset.call} ${call.textContent?.toLowerCase()}`;
        call.hidden = !words.every((w) => text.includes(w));
        if (!call.hidden) shown++;
        any ||= !call.hidden;
      }
      family.hidden = !any;
    }
    count.textContent = words.length ? (shown ? `${shown} shown` : "No call matches. Clear the filter to see them all.") : "";
  };
  input.addEventListener("input", sift);
  if (input.value) sift();
}

// On the page for missing addresses: what the last part of the address may have meant.
async function startNear(root: HTMLElement): Promise<void> {
  try {
    const last = decodeURIComponent(location.pathname).split("/").filter(Boolean).at(-1) ?? "";
    const words = last.replace(/\.html?$/, "").replaceAll(/[-+]+/g, " ").trim();
    const found = await fetch(`${atlas}assets/search.json${version}`);
    if (!words || !found.ok) return;
    const items = ((await found.json()) as Item[]).filter((i) => i.k === "m" || i.k === "c");
    const hits = search(items, words).slice(0, 3);
    if (!hits.length) return;
    root.innerHTML = html`<p>Did you mean</p><ul>${hits.map((h) => html`<li><a data-ink="${h.i}" href="${atlas + h.u}">${h.t}</a></li>`)}</ul>`.text;
    root.hidden = false;
  } catch {
    // Without suggestions the links below still lead on.
  }
}

const theme = document.querySelector<HTMLButtonElement>("[data-theme-toggle]");
if (theme) startTheme(theme);
const find = document.querySelector<HTMLElement>("[data-find]");
if (find) startSearch(find, atlas, version);
const poster = document.querySelector<HTMLElement>("[data-map]");
if (poster) startMap(poster);
const near = document.querySelector<HTMLElement>("[data-near]");
if (near) startNear(near);
const sift = document.querySelector<HTMLElement>("[data-sift]");
if (sift) startSift(sift);
const stage = document.querySelector<HTMLElement>("[data-stage]");
const data = document.querySelector("#machine")?.textContent;
if (stage && data) runMachine(stage, JSON.parse(data) as Machine);
