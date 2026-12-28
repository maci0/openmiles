// The running machine: controls, diagram, log and keyboard, all driven by one Sim.
import { overflow } from "../../node_modules/win2kcss/src/js/overflow.ts";
import { edgeClass, marksOf, rowClass } from "../marks.ts";
import { keysPanel, logPanel, nowPanel, spoken, valuesPanel, why } from "../panel.ts";
import type { Machine } from "../schema.ts";
import { type Entry, Sim, type Step, decodeRun, encodeRun } from "../sim.ts";
import { Overview } from "./overview.ts";
import { play as sound } from "./sound.ts";
import { View } from "./view.ts";

const calm = matchMedia("(prefers-reduced-motion: reduce)");
const TEMPO = 850;
const SHORTCUTS = "openmiles-shortcuts";

export function runMachine(stage: HTMLElement, machine: Machine): void {
  const find = <T extends Element = HTMLElement>(selector: string, root: ParentNode = document): T => {
    const el = root.querySelector<T>(selector);
    if (!el) throw new Error(`missing ${selector}`);
    return el;
  };
  const sheet = find("[data-view]", stage);
  const now = find("[data-now]", stage);
  const keys = find("[data-keys]", stage);
  const values = find("[data-values]", stage);
  const log = find("[data-log]", stage);
  const said = find("[data-spoken]");
  const cell = find("[data-state-cell]");
  const sim = new Sim(machine);
  const views = [...sheet.querySelectorAll<SVGSVGElement>("svg.diagram")].map((svg) => new View(sheet, svg, () => calm.matches));
  const overviews = views.map((v) => new Overview(v));
  const view = () => views.find((v) => v.shown) ?? (views[0] as View);
  let timer = 0;
  let sounding = false;
  let sequence = 0;

  stage.classList.add("is-running");
  for (const el of stage.querySelectorAll<HTMLElement>("[data-tools]")) el.hidden = false;

  // -- Drawing the state of the run ------------------------------------------------------------

  function paint(): void {
    const focused = document.activeElement instanceof HTMLElement ? document.activeElement.dataset.key : undefined;
    const hadFocus = document.activeElement !== null && [now, keys, values, log].some((el) => el.contains(document.activeElement));
    now.innerHTML = nowPanel(sim).text;
    keys.innerHTML = keysPanel(sim).text;
    values.innerHTML = valuesPanel(sim).text;
    log.innerHTML = logPanel(sim).text;
    if (hadFocus) {
      const again = focused ? stage.querySelector<HTMLElement>(`[data-key="${CSS.escape(focused)}"]:not(:disabled)`) : null;
      (again ?? keys.querySelector<HTMLElement>("button") ?? find("[data-do=back]", stage)).focus({ preventScroll: true });
    }
    find<HTMLButtonElement>("[data-do=back]", stage).disabled = !sim.canGoBack();
    find<HTMLButtonElement>("[data-do=reset]", stage).disabled = !sim.canGoBack();
    log.scrollTop = log.scrollHeight;
    cell.textContent = machine.states.find((s) => s.id === sim.state)?.label ?? sim.state;
    said.textContent = spoken(sim);
    const last = new Set(sim.log.at(-1)?.steps.map((s) => s.index));
    for (const row of document.querySelectorAll<HTMLElement>("tr[data-row]")) row.classList.toggle("is-last", last.has(Number(row.dataset.row)));
    mark(sim.state);
  }

  // Emphasis in both drawings; `state` lags behind the simulator while a run is animated.
  function mark(state: string): void {
    const marks = { ...marksOf(sim), state };
    for (const o of overviews) o.mark(state);
    for (const { svg } of views) {
      for (const n of svg.querySelectorAll<SVGElement>("[data-state]")) n.classList.toggle("is-on", n.dataset.state === state);
      for (const r of svg.querySelectorAll<SVGElement>("[data-t]")) r.setAttribute("class", rowClass(Number(r.dataset.t), marks));
      for (const e of svg.querySelectorAll<SVGElement>("[data-edge]")) e.setAttribute("class", edgeClass((e.dataset.rows ?? "").split(" ").map(Number), marks));
    }
  }

  // Sends a dot along each line of a move, then lands on the final state.
  async function travel(steps: Step[]): Promise<void> {
    const own = ++sequence;
    if (calm.matches) return;
    const { svg } = view();
    stage.classList.add("is-moving");
    for (const step of steps) {
      const line = [...svg.querySelectorAll<SVGElement>("[data-edge]")].find((e) => (e.dataset.rows ?? "").split(" ").includes(String(step.index)))?.querySelector<SVGPathElement>(".line");
      if (!line) continue;
      mark(step.from);
      const dot = document.createElementNS("http://www.w3.org/2000/svg", "circle");
      dot.setAttribute("class", "dot");
      dot.setAttribute("r", "5");
      svg.append(dot);
      const total = line.getTotalLength();
      const time = Math.min(460, 180 + total * 0.5) / Math.min(3, Math.max(1, steps.length / 2));
      await new Promise<void>((done) => {
        const began = performance.now();
        const tick = (t: number) => {
          const k = Math.min(1, Math.max(0, t - began) / time);
          const p = line.getPointAtLength(total * (k < 0.5 ? 2 * k * k : 1 - (-2 * k + 2) ** 2 / 2));
          dot.setAttribute("cx", String(p.x));
          dot.setAttribute("cy", String(p.y));
          if (k < 1 && own === sequence) requestAnimationFrame(tick);
          else done();
        };
        requestAnimationFrame(tick);
      });
      dot.remove();
      if (own !== sequence) return;
      mark(step.to);
      view().show(step.to);
    }
    stage.classList.remove("is-moving");
    mark(sim.state);
  }

  function after(entry: Entry | undefined): boolean {
    if (!entry) return false;
    paint();
    if (sounding) sound(machine, entry.steps.length ? entry.steps.map((s) => s.to) : [sim.state]);
    travel(entry.steps);
    if (calm.matches) view().show(sim.state);
    return true;
  }

  // -- What the reader can do ------------------------------------------------------------------

  const fire = (event: string) => after(sim.fire(event));
  const set = (name: string, value: number) => {
    if (!after(sim.set(name, value))) paint();
  };
  function rewind(length: number): void {
    halt();
    sequence++;
    stage.classList.remove("is-moving");
    for (const dot of stage.querySelectorAll(".dot")) dot.remove();
    if (length <= 0) sim.reset();
    else if (!sim.rewind(length)) return;
    paint();
    view().show(sim.state);
  }

  const playButton = find("[data-do=play]", stage);
  let barOverflow: { update(): void } | undefined;
  function halt(): void {
    clearInterval(timer);
    timer = 0;
    playButton.setAttribute("aria-pressed", "false");
    find("span", playButton).textContent = "Play";
    barOverflow?.update();
  }
  // Plays by itself, preferring the steps this run has taken least.
  function perform(): void {
    const taken = new Map<number, number>();
    for (const e of sim.log) for (const s of e.steps) taken.set(s.index, (taken.get(s.index) ?? 0) + 1);
    const ready = sim.events().filter((e) => e.ready >= 0 && !(sim.log.length < 12 && machine.states.some((s) => s.kind === "final" && s.id === machine.transitions[e.ready]?.to)));
    const pick = ready.sort((a, b) => (taken.get(a.ready) ?? 0) - (taken.get(b.ready) ?? 0))[0] ?? sim.events().find((e) => e.ready >= 0);
    if (!pick || !fire(pick.id) || sim.isFinal()) halt();
  }
  function togglePlay(): void {
    if (timer) {
      halt();
      return;
    }
    if (sim.isFinal()) rewind(0);
    playButton.setAttribute("aria-pressed", "true");
    find("span", playButton).textContent = "Pause";
    barOverflow?.update();
    perform();
    if (!sim.isFinal()) timer = window.setInterval(perform, TEMPO);
  }

  const actions: Record<string, () => void> = {
    play: togglePlay,
    back: () => rewind(sim.log.length - 1),
    reset: () => rewind(0),
    sound: () => {
      sounding = !sounding;
      find("[data-do=sound]", stage).setAttribute("aria-pressed", String(sounding));
      if (sounding) sound(machine, [sim.state]);
    },
  };

  stage.addEventListener("click", (e) => {
    const target = e.target instanceof Element ? e.target : null;
    const button = target?.closest<HTMLElement>("button");
    if (button?.dataset.fire) {
      halt();
      fire(button.dataset.fire);
    } else if (button?.dataset.do) actions[button.dataset.do]?.();
    else if (button?.dataset.nudge) {
      halt();
      set(button.dataset.nudge, (sim.env[button.dataset.nudge] ?? 0) + Number(button.dataset.by));
    } else if (button?.dataset.rewind) rewind(Number(button.dataset.rewind));
    else if (button?.dataset.zoom) {
      if (button.dataset.zoom === "fit") view().fit();
      else view().zoom(button.dataset.zoom === "in" ? 1.3 : 1 / 1.3);
    } else if (button && "share" in button.dataset) share();
    else if (button && "full" in button.dataset) {
      if (document.fullscreenElement) document.exitFullscreen();
      else stage.requestFullscreen();
    } else pressDrawing(target);
  });

  const note = document.createElement("div");
  note.className = "win2k-tooltip note";
  note.hidden = true;
  sheet.append(note);

  function pressDrawing(target: Element | null): void {
    note.hidden = true;
    const row = target?.closest<SVGElement>("[data-t]");
    if (row) {
      const index = Number(row.dataset.t);
      const t = machine.transitions[index];
      if (t?.event !== undefined && sim.pick(t.event) === index) {
        halt();
        fire(t.event);
      } else if (t) explain(row, index);
      return;
    }
    const node = target?.closest<SVGElement>("[data-state]");
    if (node) location.hash = `state-${node.dataset.state}`;
  }

  // Says why a label in the drawing cannot be taken now.
  function explain(at: Element, index: number): void {
    const t = machine.transitions[index];
    if (!t) return;
    const label = (id: string) => (id === "*" ? "any state" : (machine.states.find((s) => s.id === id)?.label ?? id));
    note.replaceChildren();
    const p = document.createElement("p");
    if (sim.leaves(t) && t.guard !== undefined) {
      p.textContent = t.doc;
      note.innerHTML = why(machine, sim.why(index)).text;
      note.prepend(p);
    } else {
      p.textContent = `${t.doc} It leaves ${label(t.from)}; the machine is in ${label(sim.state)}.`;
      note.append(p);
    }
    note.hidden = false;
    const box = sheet.getBoundingClientRect();
    const r = at.getBoundingClientRect();
    const left = Math.min(box.width - note.offsetWidth - 12, Math.max(12, r.left + r.width / 2 - box.left - note.offsetWidth / 2));
    const below = r.bottom - box.top + 6;
    note.style.left = `${left}px`;
    note.style.top = `${below + note.offsetHeight > box.height ? Math.max(12, r.top - box.top - note.offsetHeight - 6) : below}px`;
  }

  values.addEventListener("change", (e) => {
    const input = e.target instanceof HTMLInputElement ? e.target : undefined;
    if (!input?.dataset.set) return;
    halt();
    set(input.dataset.set, input.type === "checkbox" ? Number(input.checked) : Math.trunc(Number(input.value)));
  });

  // -- Keyboard ----------------------------------------------------------------------------------

  const shortcuts = document.querySelector<HTMLInputElement>("[data-shortcuts]");
  try {
    if (shortcuts && localStorage.getItem(SHORTCUTS) === "off") shortcuts.checked = false;
  } catch {
    // Without storage the switch lasts for this page only.
  }
  shortcuts?.addEventListener("change", () => {
    try {
      localStorage.setItem(SHORTCUTS, shortcuts.checked ? "on" : "off");
    } catch {
      // As above.
    }
  });

  document.addEventListener("keydown", (e) => {
    if (e.defaultPrevented || e.ctrlKey || e.metaKey || e.altKey) return;
    if (e.key === "Escape") note.hidden = true;
    if (e.target instanceof HTMLElement && e.target.closest("input:not([type=checkbox]), select, textarea")) return;
    const arrow = { ArrowLeft: [-80, 0], ArrowRight: [80, 0], ArrowUp: [0, -80], ArrowDown: [0, 80] }[e.key];
    if (arrow && document.activeElement === sheet) {
      e.preventDefault();
      view().pan(arrow[0] as number, arrow[1] as number);
      return;
    }
    if (shortcuts && !shortcuts.checked) return;
    const key = e.key.toLowerCase();
    if (/^\d$/.test(key)) {
      const button = keys.querySelectorAll<HTMLElement>("[data-fire]")[(Number(key) + 9) % 10];
      if (button?.dataset.fire) {
        halt();
        fire(button.dataset.fire);
      }
    } else if (key === "b") rewind(sim.log.length - 1);
    else if (key === "r") rewind(0);
    else if (key === "p") togglePlay();
    else if (key === "f") view().fit();
    else if (key === "+" || key === "=") view().zoom(1.3);
    else if (key === "-") view().zoom(1 / 1.3);
    else return;
    e.preventDefault();
  });
  sheet.tabIndex = 0;
  sheet.setAttribute("role", "group");
  sheet.setAttribute("aria-label", "Diagram. Arrow keys pan.");

  // -- Links to a run ----------------------------------------------------------------------------

  async function share(): Promise<void> {
    const url = `${location.href.split("#")[0]}#run=${encodeRun(sim.log)}`;
    history.replaceState(null, "", url);
    const label = find("[data-share] span", stage);
    try {
      await navigator.clipboard.writeText(url);
      label.textContent = "Copied";
      barOverflow?.update();
      said.textContent = "A link that repeats this run is on the clipboard.";
    } catch {
      // The clipboard can be refused; the address bar has the link either way.
      said.textContent = "The address bar holds a link that repeats this run.";
    }
    setTimeout(() => {
      label.textContent = "Copy link";
      barOverflow?.update();
    }, 1800);
  }

  function openRun(): boolean {
    const run = /^#run=(.*)$/.exec(decodeURIComponent(location.hash))?.[1];
    if (run === undefined) return false;
    sim.reset();
    for (const move of decodeRun(run)) if (!sim.play(move)) break;
    return true;
  }
  addEventListener("hashchange", () => {
    if (!openRun()) return;
    paint();
    view().show(sim.state);
  });

  const full = stage.querySelector<HTMLElement>("[data-full]");
  if (full && document.fullscreenEnabled) full.hidden = false;
  document.addEventListener("fullscreenchange", () => full?.setAttribute("aria-pressed", String(document.fullscreenElement !== null)));
  const bar = stage.querySelector<HTMLElement>(".win2k-overflow");
  if (bar) {
    barOverflow = overflow(bar);
    barOverflow.update();
    document.fonts.ready.then(() => barOverflow?.update());
  }

  openRun();
  paint();
  for (const v of views) v.followed = sim.state;
  view().open(sim.state);
  let width = sheet.clientWidth;
  new ResizeObserver(() => {
    if (Math.abs(sheet.clientWidth - width) < 2 && sheet.clientHeight > 0 && !document.fullscreenElement) return;
    width = sheet.clientWidth;
    view().followed = sim.state;
    view().resized();
  }).observe(sheet);
}
