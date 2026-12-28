import { menuButton } from "../node_modules/win2kcss/src/js/menu.ts";
import { startCheck } from "./properties.ts";
import { Deck } from "./deck.ts";
import { type LogLine, Player, type View } from "./player.ts";
import { CALLS, type Call } from "./sample.ts";
import { must, Scope } from "./scope.ts";
import { requestLoop } from "./worker.ts";

const find = <T extends Element>(selector: string): T => must(document.querySelector<T>(selector));
const text = (selector: string, value: string): void => {
  const element = find(selector);
  if (element.textContent !== value) element.textContent = value;
};

const LABELS = { done: "Play", stopped: "Play", playing: "Pause", paused: "Resume" } as const;

/** Wire the page up. Reading works without any of this. */
export function startPage(): void {
  startSound();
  startCheck(startVersions());
  startTaskbar();
}

/** The Start menu, and the taskbar button of the window in the middle of the screen. */
function startTaskbar(): void {
  menuButton(find(".win2k-start"));
  const tasks = new Map([...document.querySelectorAll<HTMLAnchorElement>(".win2k-task")].map((task) => [must(document.querySelector(task.hash)), task]));
  const middle = new Set<Element>();
  const seen = new IntersectionObserver((entries) => {
    for (const { target, isIntersecting } of entries) isIntersecting ? middle.add(target) : middle.delete(target);
    const current = [...tasks.keys()].find((window) => middle.has(window));
    if (!current) return; // Between two windows the last one stays pressed.
    for (const [window, task] of tasks) {
      if (window === current) task.setAttribute("aria-current", "true");
      else task.removeAttribute("aria-current");
    }
  }, { rootMargin: "-35% 0px -64% 0px" });
  for (const window of tasks.keys()) seen.observe(window);
}

function startSound(): void {
  const play = find<HTMLButtonElement>(".play");
  const log = find<HTMLOListElement>(".log");
  const tray = find<HTMLElement>(".win2k-tray");
  let testVisible = true;

  function show(view: View): void {
    play.setAttribute("aria-disabled", `${view.busy}`);
    play.classList.toggle("is-playing", view.phase === "playing");
    text(".play-label", view.busy ? "Wait" : LABELS[view.phase]);
    text(".status", view.name);
    text(".tray-status", view.name);
    text(".asked .number", `${view.status}`);
    text(".meaning", view.meaning);
    showTray(view);
    scope.wake();
  }

  function showTray(view: View): void {
    tray.hidden = testVisible || (view.phase !== "playing" && view.phase !== "paused");
  }

  function write(line: LogLine): void {
    const item = document.createElement("li");
    for (const part of [line.call, line.result]) {
      const span = document.createElement("span");
      span.textContent = part;
      item.append(span);
    }
    log.append(item);
    log.scrollTop = log.scrollHeight;
  }

  const deck = new Deck(() => requestLoop(import.meta.url));
  const player = new Player(deck, show, write);
  const scope = new Scope(
    find<HTMLCanvasElement>(".scope"),
    () => {
      const { phase } = player.view();
      return { analyser: deck.analyser, mode: phase === "playing" ? "live" : phase === "paused" ? "hold" : "rest" };
    },
    { meter: find<HTMLMeterElement>(".level"), label: find<HTMLElement>(".level-text") },
  );

  const isCall = (value: string | undefined): value is Call => CALLS.some((call) => call === value);
  play.addEventListener("click", () => player.toggle());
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
    testVisible = entry?.isIntersecting ?? true;
    showTray(player.view());
  }).observe(find(".test"));
  show(player.view());
}

/** Returns what puts a version into the command, listed or not. */
function startVersions(): (version: string) => void {
  const command = find<HTMLElement>(".command code");
  const flag = must(command.lastElementChild);
  const copy = find<HTMLButtonElement>(".copy");
  const inputs = [...document.querySelectorAll<HTMLInputElement>("[name=version]")];
  const choose = (version: string): void => {
    for (const input of inputs) input.checked = input.value === version;
    text(".chosen", version);
    flag.textContent = `-Dmss-version=${version}`;
    copy.textContent = "Copy";
  };
  for (const input of inputs) {
    input.addEventListener("change", () => choose(input.value));
    if (input.checked) choose(input.value); // A reload keeps the choice in some browsers.
  }
  copy.addEventListener("click", async () => {
    try {
      await navigator.clipboard.writeText(command.textContent ?? "");
      copy.textContent = "Copied";
    } catch {
      getSelection()?.selectAllChildren(command);
      copy.textContent = "Selected";
    }
  });
  return choose;
}
