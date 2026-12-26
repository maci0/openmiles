// Draws the relations of one machine at a time as lines behind the boxes, from where the
// browser has placed them. The machine last pointed at stays selected.
const NS = "http://www.w3.org/2000/svg";
const STUB = 8;

type Place = { left: number; right: number; y: number };

export function startMap(map: HTMLElement, status: HTMLElement, hint: HTMLElement): void {
  const links = [...map.querySelectorAll<HTMLElement>("[data-near]")];
  const nearOf = (link: HTMLElement) => links.filter((l) => (link.dataset.near ?? "").split(" ").includes(l.dataset.id ?? ""));
  const svg = document.createElementNS(NS, "svg");
  svg.setAttribute("class", "ties");
  svg.setAttribute("aria-hidden", "true");
  map.append(svg);

  const place = (link: HTMLElement): Place => {
    const origin = map.getBoundingClientRect();
    const box = (link.closest("section") ?? link).getBoundingClientRect();
    const row = link.getBoundingClientRect();
    return { left: Math.round(box.left - origin.left), right: Math.round(box.right - origin.left), y: Math.round(row.top + row.height / 2 - origin.top) };
  };
  // Leaves each box level with its row, then runs straight to the other box.
  const line = (a: Place, b: Place): string => {
    if (a.left === b.left) return `M${a.right},${a.y}h${STUB}V${b.y}h${-STUB}`;
    const [from, to] = a.left < b.left ? [a, b] : [b, a];
    return `M${from.right},${from.y}h${STUB}L${to.left - STUB},${to.y}h${STUB}`;
  };

  const resting = status.textContent ?? "";
  // Boxes in one column leave no room for lines.
  const room = matchMedia("(min-width: 640px)");
  let selected = links.toSorted((a, b) => nearOf(b).length - nearOf(a).length)[0];
  function draw(): void {
    const near = selected && room.matches ? nearOf(selected) : [];
    for (const l of links) {
      if (l === selected && room.matches) l.setAttribute("aria-current", "true");
      else l.removeAttribute("aria-current");
      l.classList.toggle("is-near", near.includes(l));
    }
    for (const box of map.querySelectorAll("section")) box.classList.toggle("win2k-inactive", box.querySelector("[aria-current]") === null);
    hint.hidden = !room.matches;
    status.textContent = resting;
    svg.replaceChildren();
    if (!selected || !room.matches) return;
    const from = place(selected);
    svg.replaceChildren(
      ...near.map((n) => {
        const path = document.createElementNS(NS, "path");
        path.setAttribute("d", line(from, place(n)));
        return path;
      }),
    );
    status.textContent = `${selected.textContent}: related to ${near.map((n) => n.textContent).join(", ")}`;
  }
  for (const type of ["pointerover", "focusin"])
    map.addEventListener(type, (e) => {
      const link = e.target instanceof Element ? e.target.closest<HTMLElement>("[data-near]") : null;
      if (!link || link === selected) return;
      selected = link;
      draw();
    });
  new ResizeObserver(draw).observe(map);
  document.fonts.ready.then(draw);
}
