// The record crate: a tab list whose panels are liner notes. Dragging flips
// one sleeve for every few centimetres of travel.
import { must } from "./meter.ts";

const TRAVEL = 58;

export function openCrate(root: HTMLElement): void {
  const stage = must(root.querySelector<HTMLElement>(".stage"));
  const cards = [...root.querySelectorAll<HTMLElement>(".sleeve-card")];
  const tabs = cards.map((card) => must(card.querySelector<HTMLButtonElement>("[role=tab]")));
  const panels = tabs.map((tab) => must(document.getElementById(tab.getAttribute("aria-controls") ?? "")));
  const flips = [...root.querySelectorAll<HTMLButtonElement>("[data-flip]")];
  let at = 0;

  const select = (index: number, focus = false): void => {
    at = Math.min(cards.length - 1, Math.max(0, index));
    root.style.setProperty("--at", `${at}`);
    cards.forEach((card, i) => {
      card.classList.toggle("flipped", i < at);
      tabs[i]?.setAttribute("aria-selected", `${i === at}`);
      if (tabs[i]) tabs[i].tabIndex = i === at ? 0 : -1;
      panels[i]?.classList.toggle("on", i === at);
    });
    for (const flip of flips) {
      const target = at + Number(flip.dataset.flip);
      flip.setAttribute("aria-disabled", `${target < 0 || target >= cards.length}`);
    }
    if (focus) tabs[at]?.focus({ preventScroll: true });
  };

  tabs.forEach((tab, i) => {
    must(panels[i]).setAttribute("role", "tabpanel");
    must(panels[i]).setAttribute("aria-labelledby", tab.id);
    tab.addEventListener("click", () => select(i));
    tab.addEventListener("keydown", (event) => {
      const to: Record<string, number> = {
        ArrowRight: at + 1, ArrowDown: at + 1, ArrowLeft: at - 1, ArrowUp: at - 1, Home: 0, End: cards.length - 1,
      };
      const target = to[event.key];
      if (target === undefined) return;
      event.preventDefault();
      select(target, true);
    });
  });
  for (const flip of flips) flip.addEventListener("click", () => select(at + Number(flip.dataset.flip)));

  let drag: { readonly x: number; readonly from: number; moved: boolean } | undefined;
  stage.addEventListener("pointerdown", (event) => {
    if (event.button !== 0 || (event.target as Element).closest("button")) return;
    drag = { x: event.clientX, from: at, moved: false };
  });
  stage.addEventListener("pointermove", (event) => {
    if (!drag) return;
    const steps = Math.round((drag.x - event.clientX) / TRAVEL);
    if (!drag.moved && Math.abs(event.clientX - drag.x) > 6) {
      drag.moved = true;
      stage.setPointerCapture(event.pointerId);
      stage.classList.add("dragging");
    }
    if (drag.moved && drag.from + steps !== at) select(drag.from + steps);
  });
  const drop = (event: PointerEvent): void => {
    if (!drag) return;
    const tapped = !drag.moved && event.type === "pointerup";
    drag = undefined;
    stage.classList.remove("dragging");
    const card = (event.target as Element).closest<HTMLElement>(".sleeve-card");
    if (!tapped || !card) return;
    // Tapping the sleeve in front flips it over; tapping another pulls it up.
    const index = cards.indexOf(card);
    select(index === at ? at + 1 : index);
  };
  stage.addEventListener("pointerup", drop);
  stage.addEventListener("pointercancel", drop);

  const named = panels.findIndex((panel) => `#${panel.id}` === location.hash);
  select(Math.max(0, named));

  for (const button of root.querySelectorAll<HTMLButtonElement>(".copy")) {
    button.addEventListener("click", async () => {
      const code = must(button.previousElementSibling);
      try {
        await navigator.clipboard.writeText(code.textContent ?? "");
        button.textContent = "Copied";
      } catch {
        getSelection()?.selectAllChildren(code);
        button.textContent = "Selected";
      }
      setTimeout(() => { button.textContent = "Copy"; }, 1600);
    });
  }
}
