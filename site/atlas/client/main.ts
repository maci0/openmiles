import { sortable } from "../../node_modules/win2kcss/src/js/table.ts";
import { tooltips } from "../../node_modules/win2kcss/src/js/tooltip.ts";
import { html } from "../html.ts";
import type { Machine } from "../schema.ts";
import { type Item, search } from "../search.ts";
import { runMachine } from "./machine.ts";
import { startMap } from "./map.ts";
import { startSearch } from "./search.ts";

const atlas = document.body.dataset.atlas ?? "./";
const version = new URL(import.meta.url).search;

function startTheme(button: HTMLButtonElement): void {
  const root = document.documentElement;
  const dark = () => root.classList.contains("win2k-dark");
  const say = () => button.setAttribute("aria-pressed", String(dark()));
  button.hidden = false;
  button.addEventListener("click", () => {
    root.classList.toggle("win2k-dark");
    try {
      localStorage.setItem("openmiles-theme", dark() ? "dark" : "light");
    } catch {
      // Without storage the choice lasts for this page only.
    }
    say();
  });
  say();
}

function startContents(contents: HTMLElement): void {
  const here = contents.querySelector<HTMLElement>("[aria-current]");
  const reveal = () => {
    if (here) contents.scrollTop = here.getBoundingClientRect().top - contents.getBoundingClientRect().top + contents.scrollTop - contents.clientHeight / 2;
  };
  reveal();
  contents.addEventListener("toggle", (e) => e.target === contents && reveal());
  // The pane beside the page must not stay open as a popover.
  matchMedia("(min-width: 1000px)").addEventListener("change", (e) => {
    if (e.matches && contents.matches(":popover-open")) contents.hidePopover();
  });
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

// On the page for missing addresses: the address, and what its last part may have meant.
async function startMissing(missing: HTMLElement, suggest: HTMLElement): Promise<void> {
  try {
    const path = decodeURIComponent(location.pathname);
    missing.innerHTML = html` (<code>${path.length > 80 ? `${path.slice(0, 80)}...` : path}</code>)`.text;
    const words = (path.split("/").filter(Boolean).at(-1) ?? "").replace(/\.html?$/, "").replaceAll(/[-+]+/g, " ").trim();
    const found = await fetch(`${atlas}assets/search.json${version}`);
    if (!words || !found.ok) return;
    const items = ((await found.json()) as Item[]).filter((i) => i.k === "m" || i.k === "c");
    const hits = search(items, words).slice(0, 3);
    if (!hits.length) return;
    suggest.innerHTML = html`<p>Pages with a similar name:</p><ul class="win2k-listbox">${hits.map((h) => html`<li><a class="win2k-listbox-item" href="${atlas + h.u}">${h.t}</a></li>`)}</ul>`.text;
    suggest.hidden = false;
  } catch {
    // Without suggestions the links below still lead on.
  }
}

// The pane scrolls, not the page, so the keys that scroll have to reach it.
function startPane(pane: HTMLElement): void {
  if (!location.hash && getComputedStyle(pane).overflowY === "auto") pane.focus({ preventScroll: true });
}

function startSortable(table: HTMLTableElement): void {
  for (const th of table.querySelectorAll<HTMLTableCellElement>("thead th[data-sort]")) {
    const button = document.createElement("button");
    button.type = "button";
    button.textContent = th.textContent;
    th.replaceChildren(button);
  }
  sortable(table);
}

const get = <T extends HTMLElement = HTMLElement>(selector: string) => document.querySelector<T>(selector);
tooltips();
const theme = get<HTMLButtonElement>("[data-theme-toggle]");
if (theme) startTheme(theme);
const contents = get("#contents");
if (contents) startContents(contents);
const pane = get(".pane");
if (pane) startPane(pane);
const find = get("[data-find]");
if (find) startSearch(find, atlas, version);
const map = get("[data-map]");
const relations = get("[data-relations]");
const hint = get("[data-hint]");
if (map && relations && hint) startMap(map, relations, hint);
const missing = get("[data-missing]");
const suggest = get("[data-suggest]");
if (missing && suggest) startMissing(missing, suggest);
const sift = get("[data-sift]");
if (sift) startSift(sift);
const table = get<HTMLTableElement>("table[data-sortable]");
if (table) startSortable(table);
const stage = get("[data-stage]");
const data = get("#machine")?.textContent;
if (stage && data) runMachine(stage, JSON.parse(data) as Machine);
