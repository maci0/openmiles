import { openCrate } from "./crate.ts";
import { Deck } from "./deck.ts";
import { Meter, must } from "./meter.ts";
import { type LogLine, Player, type View } from "./player.ts";
import { CALLS, type Call } from "./sample.ts";
import { requestLoop } from "./worker.ts";

const find = <T extends Element>(selector: string): T => must(document.querySelector<T>(selector));
const text = (selector: string, value: string): void => {
  const element = find(selector);
  if (element.textContent !== value) element.textContent = value;
};

const LABELS = { done: "Play", stopped: "Play", playing: "Pause", paused: "Resume" } as const;

/** Wire the page up. Reading works without any of this. */
export function startPage(): void {
  const hero = find<HTMLElement>(".hero");
  const play = find<HTMLButtonElement>(".play");
  const log = find<HTMLOListElement>(".log");
  const mini = find<HTMLElement>(".mini");
  const word = find<SVGSVGElement>(".word");
  let heroVisible = true;

  function show(view: View): void {
    document.documentElement.classList.toggle("playing", view.phase === "playing");
    play.setAttribute("aria-disabled", `${view.busy}`);
    text(".play-label", view.busy ? "One moment" : LABELS[view.phase]);
    text(".mini-toggle", LABELS[view.phase]);
    text(".status", view.name);
    text(".mini-status", view.name);
    text(".asked .number", `${view.status}`);
    text(".meaning", view.meaning);
    for (const node of document.querySelectorAll<SVGGElement>(".node")) {
      node.classList.toggle("here", node.dataset.node === view.phase);
    }
    const { taken } = view;
    for (const edge of document.querySelectorAll<SVGGElement>(".edge")) {
      const [from, calls = ""] = (edge.dataset.edge ?? "").split(":");
      edge.classList.toggle("taken", taken !== undefined && taken.from === from && calls.split(",").includes(taken.call));
    }
    showMini(view);
    meter.wake();
  }

  function showMini(view: View): void {
    const active = view.phase === "playing" || view.phase === "paused";
    mini.hidden = heroVisible || !active;
  }

  function write(line: LogLine): void {
    const item = document.createElement("li");
    item.classList.toggle("idle", line.idle);
    for (const part of [line.call, line.result]) {
      const span = document.createElement("span");
      span.textContent = part;
      item.append(span);
    }
    log.append(item);
    // Keep what fits the ledger: the oldest calls leave first.
    while (log.childElementCount > 1 && log.scrollHeight > log.clientHeight) log.firstElementChild?.remove();
  }

  const deck = new Deck(() => requestLoop(import.meta.url));
  const player = new Player(deck, show, write);
  const meter = new Meter(word, find<HTMLElement>(".sleeve"), find<SVGSVGElement>(".mini-mark"), () => {
    const { phase } = player.view();
    const mode = phase === "playing" ? "live" : phase === "paused" ? "hold" : "rest";
    return { analyser: deck.analyser, mode };
  });

  const isCall = (value: string | undefined): value is Call => CALLS.some((call) => call === value);

  play.addEventListener("click", () => player.toggle());
  word.addEventListener("click", () => player.toggle());
  find(".mini-toggle").addEventListener("click", () => player.toggle());
  for (const button of document.querySelectorAll<HTMLButtonElement>("[data-call]")) {
    const { call } = button.dataset;
    if (isCall(call)) button.addEventListener("click", () => player.call(call));
  }

  // Render the loop once the page is quiet, so the click is instant. A failure
  // here is kept for the click, which reports it.
  const prepare = (): void => { deck.prepare().catch(() => {}); };
  if ("requestIdleCallback" in window) requestIdleCallback(prepare, { timeout: 4000 });
  else setTimeout(prepare, 1200);

  new IntersectionObserver(([entry]) => {
    heroVisible = entry?.isIntersecting ?? true;
    showMini(player.view());
  }, { rootMargin: "-20% 0px 0px 0px" }).observe(hero);

  openCrate(find<HTMLElement>(".catalogue"));
  show(player.view());
}
