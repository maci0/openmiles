// The whole drawing in the corner of the field, while part of it lies off the edge.
import type { View } from "./view.ts";

const NS = "http://www.w3.org/2000/svg";
const MOST = { w: 150, h: 90 };

export class Overview {
  private readonly svg = document.createElementNS(NS, "svg");
  private readonly here = document.createElementNS(NS, "path");
  private readonly lens = document.createElementNS(NS, "rect");
  private readonly size: { w: number; h: number };

  constructor(private readonly view: View) {
    this.size = view.size;
    const { w, h } = this.size;
    const all = (selector: string) => [...view.svg.querySelectorAll(selector)].map((p) => p.getAttribute("d") ?? "").join("");
    const path = (cls: string, d: string) => {
      const p = document.createElementNS(NS, "path");
      p.setAttribute("class", cls);
      p.setAttribute("d", d);
      return p;
    };
    this.svg.setAttribute("class", `overview ${view.svg.classList.contains("for-tall") ? "for-tall" : "for-wide"}`);
    this.svg.setAttribute("viewBox", `0 0 ${w} ${h}`);
    this.svg.setAttribute("aria-hidden", "true");
    const k = Math.min(MOST.w / w, MOST.h / h);
    this.svg.setAttribute("width", String(Math.round(w * k)));
    this.svg.setAttribute("height", String(Math.round(h * k)));
    this.here.setAttribute("class", "mini-here");
    this.lens.setAttribute("class", "mini-lens");
    this.svg.append(path("mini-lines", all(".edge .line")), path("mini-nodes", all(".box")), this.here, this.lens);
    this.svg.addEventListener("pointerdown", (e) => {
      this.svg.setPointerCapture(e.pointerId);
      this.aim(e);
    });
    this.svg.addEventListener("pointermove", (e) => this.svg.hasPointerCapture(e.pointerId) && this.aim(e));
    view.box.append(this.svg);
    view.onmove = () => this.follow();
  }

  mark(state: string): void {
    this.here.setAttribute("d", this.view.svg.querySelector(`[data-state="${CSS.escape(state)}"] .box`)?.getAttribute("d") ?? "");
  }

  private aim(e: PointerEvent): void {
    const r = this.svg.getBoundingClientRect();
    const k = Math.min(r.width / this.size.w, r.height / this.size.h);
    this.view.centre((e.clientX - r.left - r.width / 2) / k + this.size.w / 2, (e.clientY - r.top - r.height / 2) / k + this.size.h / 2);
  }

  private follow(): void {
    const { x, y, w, h } = this.view.seen;
    const cut = x > 2 || y > 2 || x + w < this.size.w - 2 || y + h < this.size.h - 2;
    this.svg.classList.toggle("is-cut", cut);
    const left = Math.max(0, x);
    const top = Math.max(0, y);
    for (const [name, value] of Object.entries({ x: left, y: top, width: Math.max(0, Math.min(this.size.w, x + w) - left), height: Math.max(0, Math.min(this.size.h, y + h) - top) })) this.lens.setAttribute(name, String(value));
  }
}
