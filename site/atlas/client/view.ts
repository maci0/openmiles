// Pan and zoom for one drawing, by moving its viewBox so that lines and type stay sharp.
type Rect = { x: number; y: number; w: number; h: number };

const MOST = 2.5;
const READABLE = 0.72;
const LENS = { w: 230, h: 50 };
// How far past its edges a drawing may be pulled, so that nothing has to stay under the
// zoom buttons or the overview.
const SLACK = 130;

// Keeps a view on a drawing, or a drawing in its view, give or take the margin on either side.
const hold = (at: number, view: number, all: number, before: number, after: number) => Math.min(Math.max(all - view, 0) + after, Math.max(Math.min(all - view, 0) - before, at));

export class View {
  private scale = 1;
  private x = 0;
  private y = 0;
  private frame = 0;
  private readonly pointers = new Map<number, { x: number; y: number }>();
  private moved = 0;
  readonly size: { w: number; h: number };
  followed = "";
  onmove: () => void = () => undefined;

  constructor(
    readonly box: HTMLElement,
    readonly svg: SVGSVGElement,
    private readonly still: () => boolean,
  ) {
    this.size = { w: Number(svg.getAttribute("width")), h: Number(svg.getAttribute("height")) };
    svg.addEventListener("wheel", this.wheel, { passive: false });
    svg.addEventListener("pointerdown", this.down);
    svg.addEventListener("pointermove", this.move);
    svg.addEventListener("pointerup", this.up);
    svg.addEventListener("pointercancel", this.up);
    // A drag that ends on a label must not also press it.
    svg.addEventListener("click", (e) => this.moved > 6 && e.stopImmediatePropagation(), true);
  }

  get shown(): boolean {
    return this.svg.getClientRects().length > 0 && this.svg.clientWidth > 0;
  }

  // The part of the drawing inside the sheet.
  get seen(): Rect {
    return { x: this.x, y: this.y, w: this.box.clientWidth / this.scale, h: this.box.clientHeight / this.scale };
  }

  private get least(): number {
    return this.whole().s;
  }

  // The scale and position that show the whole drawing, moved down when the zoom buttons in
  // the corner would cover part of it.
  private whole(): { s: number; x: number; y: number } {
    const fit = (top: number) => {
      const w = this.box.clientWidth;
      const h = this.box.clientHeight - top;
      const s = Math.min(1.2, w / this.size.w, h / this.size.h);
      return { s, x: (this.size.w - w / s) / 2, y: (this.size.h - h / s) / 2 - top / s };
    };
    const best = fit(0);
    const corner = [...this.svg.querySelectorAll<SVGGraphicsElement>(".box, .bracket, .disc, .labels > .slab")].some((el) => {
      const b = el.getBBox();
      return (b.x - best.x) * best.s < LENS.w && (b.y - best.y) * best.s < LENS.h;
    });
    return corner ? fit(LENS.h) : best;
  }

  // Opens on the whole drawing when it can be read at that size, else on the current state.
  open(state: string): void {
    this.fit(true);
    if (this.scale >= READABLE) return;
    // Zoomed in first, so that the overview is there when the state is placed clear of it.
    this.go({ s: Math.max(READABLE + 0.08, this.least), x: this.x, y: this.y }, true);
    this.show(state, true);
  }

  fit(jump = false): void {
    this.go(this.whole(), jump);
  }

  // The state's box with the labels of the steps that leave it, nearest first, as many as the
  // view has room for.
  private around(state: string, box: Rect, w: number, h: number): Rect {
    const margin = 32 / this.scale;
    const rows = [...this.svg.querySelectorAll(`[data-from="${CSS.escape(state)}"]`)].flatMap((e) => (e.getAttribute("data-rows") ?? "").split(" "));
    const labels = rows.flatMap((t) => {
      const el = this.svg.querySelector<SVGGraphicsElement>(`.labels [data-t="${CSS.escape(t)}"]`);
      return el ? [el.getBBox()] : [];
    });
    const far = (r: DOMRect) => Math.hypot(r.x + r.width / 2 - box.x - box.w / 2, r.y + r.height / 2 - box.y - box.h / 2);
    let all = box;
    for (const r of labels.sort((a, b) => far(a) - far(b))) {
      const x = Math.min(all.x, r.x);
      const y = Math.min(all.y, r.y);
      const next = { x, y, w: Math.max(all.x + all.w, r.x + r.width) - x, h: Math.max(all.y + all.h, r.y + r.height) - y };
      if (next.w <= w - margin && next.h <= h - margin) all = next;
    }
    return all;
  }

  // Brings a state into the middle unless it is already comfortably in view.
  show(state: string, jump = false): void {
    const node = this.svg.querySelector<SVGGraphicsElement>(`[data-state="${CSS.escape(state)}"] .box`);
    if (!node) return;
    this.followed = state;
    const b = node.getBBox();
    const w = this.box.clientWidth / this.scale;
    const h = this.box.clientHeight / this.scale;
    const edge = 70;
    const inside = b.x > this.x + edge && b.x + b.width < this.x + w - edge && b.y > this.y + edge && b.y + b.height < this.y + h - edge;
    if (inside && !jump) return;
    // The middle of what the zoom buttons above and the overview below leave free.
    const top = LENS.h / this.scale;
    const foot = (this.box.querySelector<SVGElement>(".overview.is-cut")?.clientHeight ?? 0) / this.scale;
    const all = this.around(state, { x: b.x, y: b.y, w: b.width, h: b.height }, w, h - top - foot);
    const rim = 24 / this.scale;
    const x = hold(all.x + all.w / 2 - w / 2, w, this.size.w, rim, rim);
    const y = hold(all.y + all.h / 2 - (h + top - foot) / 2, h, this.size.h, top, foot);
    this.go({ s: this.scale, x, y: this.clear(x, y) }, jump);
  }

  // The same view moved down just enough that no state is half hidden by the zoom buttons.
  private clear(x: number, y: number): number {
    const w = LENS.w / this.scale;
    const h = LENS.h / this.scale;
    const under = [...this.svg.querySelectorAll<SVGGraphicsElement>(".box, .bracket, .disc")].flatMap((el) => {
      const b = el.getBBox();
      return b.x < x + w && b.x + b.width > x && b.y < y + h && b.y + b.height > y ? [b.y] : [];
    });
    return under.length ? Math.min(y, Math.max(Math.min(...under) - h, y - h)) : y;
  }

  zoom(by: number, at?: { x: number; y: number }, jump = false): void {
    const c = at ?? { x: this.box.clientWidth / 2, y: this.box.clientHeight / 2 };
    const s = Math.min(MOST, Math.max(this.least * 0.8, this.scale * by));
    this.go({ s, x: this.x + c.x / this.scale - c.x / s, y: this.y + c.y / this.scale - c.y / s }, jump);
  }

  pan(dx: number, dy: number, jump = false): void {
    this.go({ s: this.scale, x: this.x + dx / this.scale, y: this.y + dy / this.scale }, jump);
  }

  centre(x: number, y: number): void {
    this.go({ s: this.scale, x: x - this.box.clientWidth / this.scale / 2, y: y - this.box.clientHeight / this.scale / 2 }, true);
  }

  resized(): void {
    if (this.shown) this.open(this.followed);
  }

  private bounded(s: number, x: number, y: number): Rect {
    const w = this.box.clientWidth / s;
    const h = this.box.clientHeight / s;
    const slack = SLACK / s;
    return { x: hold(x, w, this.size.w, slack, slack), y: hold(y, h, this.size.h, slack, slack), w, h };
  }

  private go(to: { s: number; x: number; y: number }, jump: boolean): void {
    cancelAnimationFrame(this.frame);
    const end = this.bounded(to.s, to.x, to.y);
    const from = { s: this.scale, x: this.x, y: this.y };
    const set = (k: number) => {
      this.scale = from.s + (to.s - from.s) * k;
      const r = this.bounded(this.scale, from.x + (end.x - from.x) * k, from.y + (end.y - from.y) * k);
      this.x = k === 1 ? end.x : from.x + (end.x - from.x) * k;
      this.y = k === 1 ? end.y : from.y + (end.y - from.y) * k;
      this.svg.setAttribute("viewBox", `${this.x} ${this.y} ${r.w} ${r.h}`);
      this.onmove();
    };
    if (jump || this.still()) {
      set(1);
      return;
    }
    const began = performance.now();
    const tick = (now: number) => {
      const t = Math.min(1, Math.max(0, now - began) / 320);
      set(1 - (1 - t) ** 4);
      if (t < 1) this.frame = requestAnimationFrame(tick);
    };
    this.frame = requestAnimationFrame(tick);
  }

  private readonly wheel = (e: WheelEvent) => {
    // A plain wheel scrolls the page; zooming takes Ctrl, or a pinch, which reports it.
    if (!e.ctrlKey && !e.metaKey) return;
    e.preventDefault();
    const r = this.box.getBoundingClientRect();
    this.zoom(Math.exp(-e.deltaY * 0.004), { x: e.clientX - r.left, y: e.clientY - r.top }, true);
  };

  private readonly down = (e: PointerEvent) => {
    if (e.button !== 0) return;
    this.pointers.set(e.pointerId, { x: e.clientX, y: e.clientY });
    if (this.pointers.size === 1) this.moved = 0;
  };

  private readonly move = (e: PointerEvent) => {
    const last = this.pointers.get(e.pointerId);
    if (!last) return;
    const dx = e.clientX - last.x;
    const dy = e.clientY - last.y;
    this.moved += Math.abs(dx) + Math.abs(dy);
    if (this.moved > 6 && !this.svg.hasPointerCapture(e.pointerId)) this.svg.setPointerCapture(e.pointerId);
    if (this.pointers.size === 2) {
      const other = [...this.pointers].find(([id]) => id !== e.pointerId)?.[1];
      if (other) {
        const r = this.box.getBoundingClientRect();
        const before = Math.hypot(last.x - other.x, last.y - other.y);
        const after = Math.hypot(e.clientX - other.x, e.clientY - other.y);
        this.zoom(after / Math.max(1, before), { x: (e.clientX + other.x) / 2 - r.left, y: (e.clientY + other.y) / 2 - r.top }, true);
      }
    } else if (this.moved > 6) this.pan(-dx, -dy, true);
    this.pointers.set(e.pointerId, { x: e.clientX, y: e.clientY });
  };

  private readonly up = (e: PointerEvent) => {
    this.pointers.delete(e.pointerId);
  };
}
