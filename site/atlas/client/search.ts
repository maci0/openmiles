// The search box: a combobox over machines, states, events, calls and findings.
import { escapeHtml } from "../html.ts";
import { type Item, search } from "../search.ts";

const KINDS: Record<Item["k"], string> = { m: "machine", s: "state", e: "event", c: "call", f: "finding" };

export function startSearch(root: HTMLElement, atlas: string, version: string): void {
  const input = root.querySelector("input");
  const list = root.querySelector<HTMLElement>("#found");
  if (!input || !list) return;
  let items: Item[] | undefined;
  let loading: Promise<void> | undefined;
  let chosen = 0;
  root.hidden = false;

  const load = () => {
    loading ??= fetch(`${atlas}assets/search.json${version}`)
      .then((r) => {
        if (!r.ok) throw new Error(`search index: ${r.status}`);
        return r.json() as Promise<Item[]>;
      })
      .then((found) => {
        items = found;
      })
      .catch(() => {
        loading = undefined;
        list.innerHTML = '<p class="none">The search index did not load. Check the connection and type again.</p>';
      });
    return loading;
  };
  const show = (open: boolean) => {
    list.hidden = !open;
    input.setAttribute("aria-expanded", String(open));
    if (!open) input.removeAttribute("aria-activedescendant");
  };
  const options = () => [...list.querySelectorAll<HTMLAnchorElement>("a")];
  const choose = (i: number) => {
    const all = options();
    if (!all.length) return;
    chosen = (i + all.length) % all.length;
    all.forEach((a, k) => {
      a.setAttribute("aria-selected", String(k === chosen));
    });
    const on = all[chosen] as HTMLAnchorElement;
    input.setAttribute("aria-activedescendant", on.id);
    on.scrollIntoView({ block: "nearest" });
  };
  const update = async () => {
    const query = input.value.trim();
    if (!query) {
      show(false);
      return;
    }
    show(true);
    await load();
    if (!items || input.value.trim() !== query) return;
    const hits = search(items, query);
    list.innerHTML = hits.length
      ? hits.map((h, i) => `<a role="option" tabindex="-1" id="hit-${i}" aria-selected="false" data-ink="${escapeHtml(h.i)}" href="${escapeHtml(atlas + h.u)}"><i aria-hidden="true"></i><span class="hit">${escapeHtml(h.t)}</span><span class="where">${h.k === "m" ? "" : `${KINDS[h.k]}, `}${escapeHtml(h.w)}</span></a>`).join("")
      : `<p class="none">Nothing for "${escapeHtml(query)}". Try a call such as AIL_start_sample, or part of a state name.</p>`;
    choose(0);
  };

  input.addEventListener("focus", () => {
    load();
    if (input.value.trim()) update();
  });
  input.addEventListener("input", update);
  input.addEventListener("keydown", (e) => {
    if (e.key === "ArrowDown" || e.key === "ArrowUp") {
      e.preventDefault();
      choose(chosen + (e.key === "ArrowDown" ? 1 : -1));
    } else if (e.key === "Enter") {
      e.preventDefault();
      options()[chosen]?.click();
    } else if (e.key === "Escape") {
      if (list.hidden) input.blur();
      else show(false);
    }
  });
  list.addEventListener("click", () => show(false));
  document.addEventListener("pointerdown", (e) => {
    if (e.target instanceof Node && !root.contains(e.target)) show(false);
  });
  root.addEventListener("focusout", (e) => {
    if (!(e.relatedTarget instanceof Node) || !root.contains(e.relatedTarget)) show(false);
  });
  document.addEventListener("keydown", (e) => {
    if (e.key !== "/" || e.ctrlKey || e.metaKey || e.altKey) return;
    if (e.target instanceof HTMLElement && e.target.closest("input:not([type=checkbox]), textarea, select")) return;
    e.preventDefault();
    input.focus();
    input.select();
  });
}
