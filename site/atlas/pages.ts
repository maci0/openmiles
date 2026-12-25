// Every page of the atlas as finished HTML. The browser adds the running machine, the search
// box, the lines on the map and the theme switch; nothing here needs it to be read.
import { type CallEntry, callEntries } from "./calls.ts";
import { diagram } from "./diagram.ts";
import { type Markup, breakable, code, html, plural, prose, raw } from "./html.ts";
import { type Layout, plainStep } from "./layout.ts";
import { marksOf } from "./marks.ts";
import { eventText, keysPanel, logPanel, nowPanel, showValue, spoken, valuesPanel } from "./panel.ts";
import type { Machine, Transition } from "./schema.ts";
import { Sim } from "./sim.ts";
import type { Sources } from "./sources.ts";
import { type Subsystem, subsystem } from "./subsystems.ts";

export const SITE = "https://maci0.github.io/openmiles/";
export const REPO = "https://github.com/maci0/openmiles";

export type Drawn = { machine: Machine; wide: Layout; tall: Layout };
export type Context = { drawn: Drawn[]; sources: Sources; commit: string; stamp: string };
export type Page = { path: string; html: string };

// `status` holds the cells of the status bar. `lost` marks 404.html, whose <base> makes a bare
// "#main" lead to the front of the site.
type Shell = { path: string; title: string; description: string; body: Markup; status: Markup; machine?: Machine; lost?: boolean };

const NAV = [
  { path: "atlas/", label: "Contents" },
  { path: "atlas/map/", label: "Map" },
  { path: "atlas/calls/", label: "Calls" },
  { path: "atlas/findings/", label: "Findings" },
];
export const RESERVED = ["map", "calls", "findings", "assets"];

const href = (from: string, to: string) => `${"../".repeat(from.split("/").length - 1)}${to}` || "./";
const book = (sub: Subsystem) => html`<i class="book" style="--cover:${sub.colour}"></i>`;

export function shell(c: Context, s: Shell): Page {
  const go = (to: string) => href(s.path, to);
  const asset = (name: string) => `${go(name)}?v=${c.stamp}`;
  const here = (path: string) => s.path === path && !s.lost && raw(' aria-current="page"');
  const page = html`<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">${s.lost && html`
<base href="${new URL(SITE).pathname}">
<meta name="robots" content="noindex">`}
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>${s.title}</title>
<meta name="description" content="${s.description}">
<meta name="color-scheme" content="light dark">
<meta property="og:title" content="${s.title}">
<meta property="og:description" content="${s.description}">
<meta property="og:type" content="website">
<meta property="og:url" content="${SITE}${s.path}">
<meta property="og:image" content="${SITE}shared/brand/og.png">
<meta name="twitter:card" content="summary_large_image">
${!s.lost && html`<link rel="canonical" href="${SITE}${s.path}">`}
<link rel="icon" href="${go("shared/brand/icon.svg")}" type="image/svg+xml">
<link rel="preload" href="${go("shared/fonts/arimo.woff2")}" as="font" type="font/woff2" crossorigin>
<script src="${asset("atlas/assets/theme.js")}"></script>
<link rel="stylesheet" href="${asset("shared/tokens.css")}">
<link rel="stylesheet" href="${asset("atlas/assets/atlas.css")}">
</head>
<body${s.lost && raw(' class="lost"')} data-atlas="${go("atlas/")}">
${!s.lost && html`<a class="skip button" href="#main">Skip to the content</a>`}
<header class="head">
<p class="title-bar"><a href="${go("")}"><img src="${go("shared/brand/icon.svg")}" alt="" width="16" height="16">OpenMiles</a><span>State machine atlas</span></p>
<div class="tools">
<nav aria-label="Atlas"><button type="button" class="tool narrow" popovertarget="contents">Contents</button>${NAV.map((n, i) => html`<a class="tool${i === 0 && " wide"}" href="${go(n.path)}"${here(n.path)}>${n.label}</a>`)}</nav>
<div class="find" data-find hidden><label for="find">Search</label><input id="find" class="field" type="search" autocomplete="off" spellcheck="false" role="combobox" aria-expanded="false" aria-controls="found" aria-autocomplete="list" aria-keyshortcuts="/"><div id="found" class="window found" role="listbox" aria-label="Results" hidden></div></div>
<button class="tool" type="button" data-theme-toggle aria-pressed="false" hidden>Dark</button>
</div>
</header>
<nav class="field contents" id="contents" popover aria-label="Contents">
<p class="title-bar narrow">Contents<button type="button" class="button" popovertarget="contents" popovertargetaction="hide">Close</button></p>
<ul class="tree"><li><a href="${go("atlas/")}"${here("atlas/")}>All machines</a></li>${groups(c.drawn).map((g) => html`<li><details${g.sub.id === s.machine?.subsystem && raw(" open")}><summary>${book(g.sub)}${g.sub.name} <small>${g.machines.length}</small></summary><ul>${g.machines.map((m) => html`<li><a href="${go(`atlas/${m.id}/`)}"${here(`atlas/${m.id}/`)}>${m.title}</a></li>`)}</ul></details></li>`)}</ul>
</nav>
<div class="pane">
<main id="main">${s.body}</main>
<footer class="page">
<p>Built from commit <a href="${REPO}/commit/${c.commit}"><code>${c.commit.slice(0, 9)}</code></a>. Every machine is modelled from the source and every step cites its line. To report or fix a mistake, <a href="${REPO}/tree/main/docs/statemachines">edit the data</a>.</p>
<p>Not affiliated with RAD Game Tools or Epic Games. Miles Sound System is their product; OpenMiles is an independent, clean-room replacement under GPL-2.0-or-later.</p>
</footer>
</div>
<div class="status-bar">${s.status}</div>
${s.machine && html`<script type="application/json" id="machine">${raw(JSON.stringify(s.machine).replaceAll("<", "\\u003c"))}</script>`}
<script type="module" src="${asset("atlas/assets/atlas.js")}"></script>
</body>
</html>
`;
  return { path: `${s.path}index.html`, html: page.text };
}

function sourceLink(c: Context, file: string, line: number): Markup {
  return html`<a href="${REPO}/blob/${c.commit}/${file}#L${line}"><code>${file.replace(/^src\//, "").split("/").map((part, i) => html`${i > 0 && raw("/<wbr>")}${part}`)}:${line}</code></a>`;
}

function lineOf(c: Context, t: Transition): number {
  const found = c.sources.cite(t.src.file, t.src.at);
  if ("error" in found) throw new Error(found.error);
  return found.line;
}

// -- Machine -------------------------------------------------------------------------------------

const tool = (action: Markup, label: string, d: string, on = "") => html`<button type="button" class="tool" ${action}><svg viewBox="0 0 12 12" aria-hidden="true"><path${on && raw(' class="off"')} d="${d}"/>${on && html`<path class="on" d="${on}"/>`}</svg><span>${label}</span></button>`;

function toolbar(): Markup {
  return html`<div class="tools" data-tools hidden>
<div role="group" aria-label="Run">${tool(raw('data-do="play" aria-pressed="false"'), "Play", "M2 0l9 6-9 6z", "M2 1h3v10H2zM7 1h3v10H7z")}${tool(raw('data-do="back"'), "Back", "M10 0v12L4 6zM1 0h2v12H1z")}${tool(raw('data-do="reset"'), "Reset", "M1 1h10v10H1z")}${tool(raw('data-do="sound" aria-pressed="false"'), "Sound", "M0 4h3l4-4v12L3 8H0zM9 3h1v6H9zM11 1h1v10h-1z")}</div>
<div role="group" aria-label="View" class="view">${tool(raw('data-zoom="in" title="Zoom in (+)"'), "Zoom in", "M5 1h2v4h4v2H7v4H5V7H1V5h4z")}${tool(raw('data-zoom="out" title="Zoom out (-)"'), "Zoom out", "M1 5h10v2H1z")}${tool(raw('data-zoom="fit" title="Show the whole diagram (F)"'), "Fit", "M0 0h4v1H1v3H0zM8 0h4v4h-1V1H8zM0 8h1v3h3v1H0zM11 8h1v4H8v-1h3zM4 4h4v4H4z")}${tool(raw("data-full hidden"), "Full screen", "M0 0h12v12H0zM1 3v8h10V3z")}</div>
<div role="group" aria-label="Share">${tool(raw('data-share title="Copy a link that repeats this run"'), "Copy link", "M0 0h8v2h4v10H4V9H0zM1 1v7h3V2h3V1zM5 3v8h6V3z")}</div>
</div>`;
}

function machinePage(c: Context, d: Drawn, i: number): Page {
  const m = d.machine;
  const sub = subsystem(m.subsystem);
  const sim = new Sim(m);
  const marks = marksOf(sim);
  const next = c.drawn[(i + 1) % c.drawn.length] as Drawn;
  const previous = c.drawn[(i - 1 + c.drawn.length) % c.drawn.length] as Drawn;
  const related = (m.related ?? []).flatMap((id) => c.drawn.filter((x) => x.machine.id === id).map((x) => x.machine));
  const parts = [m.findings?.length && { id: "findings", name: "Findings" }, { id: "steps", name: "Steps" }, { id: "states", name: "States" }, { id: "events", name: "Events" }, m.variables.length && { id: "variables", name: "Variables" }, { id: "sources", name: "Sources" }, related.length && { id: "related", name: "Related machines" }];
  const body = html`
<div class="app">
<div class="topic"><h1>${m.title}</h1><p>${prose(m.summary)}</p>
<p class="facts"><span><a href="../#${sub.id}">${book(sub)}${sub.name}</a>, ${m.kind}${m.since && `, since MSS ${m.since}`}</span> <span>On this page: ${parts.flatMap((p) => (p ? [p] : [])).map((p, k) => html`${k > 0 && ", "}<a href="#${p.id}">${p.name}</a>`)}.</span></p></div>
<section class="stage" data-stage aria-label="Run ${m.title}">
${toolbar()}
<div class="field sheet" data-view>${diagram(m, d.wide, marks, "for-wide")}${diagram(m, d.tall, marks, "for-tall")}</div>
<div class="panel"><noscript><p>Running the machine needs JavaScript. The tables below hold everything it knows.</p></noscript><fieldset class="group"><legend>Current state</legend><div data-now>${nowPanel(sim)}</div></fieldset><fieldset class="group"><legend>Events</legend><div data-keys>${keysPanel(sim)}</div></fieldset><div data-values>${valuesPanel(sim)}</div></div>
<div class="field log" data-log role="group" aria-label="Log">${logPanel(sim)}</div>
</section>
</div>
<div class="page">
<p class="shortcuts">Press a raised label in the diagram to take that step. Keys: <kbd>1</kbd> to <kbd>0</kbd> fire an event, <kbd>B</kbd> goes back, <kbd>R</kbd> resets, <kbd>P</kbd> plays, <kbd>F</kbd> fits, <kbd>+</kbd> and <kbd>-</kbd> zoom, arrows pan the focused diagram, <kbd>Ctrl</kbd> with the wheel zooms to the pointer, <kbd>/</kbd> searches.</p>
<label class="check"><input type="checkbox" data-shortcuts checked>Single-key shortcuts</label>
${m.findings && m.findings.length > 0 && html`<section id="findings"><h2>Findings</h2><ul class="prose">${m.findings.map((f, k) => html`<li id="finding-${k + 1}">${prose(f)}</li>`)}</ul></section>`}
<section id="steps"><h2>Steps</h2>${stepTable(c, m)}</section>
<section id="states"><h2>States</h2><dl class="terms">${m.states.map((s) => html`<div id="state-${s.id}"><dt>${s.label}${s.value && html` ${code(s.value)}`}</dt><dd>${prose(s.doc)}${role(m, s.id, s.kind)}</dd></div>`)}</dl></section>
<section id="events"><h2>Events</h2><dl class="terms">${m.events.map((e) => html`<div id="event-${e.id}"><dt>${eventText(e.label)}</dt><dd>${prose(e.doc)}</dd></div>`)}</dl></section>
${m.variables.length > 0 && html`<section id="variables"><h2>Variables</h2><dl class="terms">${m.variables.map((v) => html`<div><dt><code>${raw(breakable(v.name))}</code></dt><dd>${prose(v.doc)} <span class="muted">${rangeText(v)}</span></dd></div>`)}</dl></section>`}
${m.notes && m.notes.length > 0 && html`<section><h2>What the model leaves out</h2>${m.notes.map((n) => html`<p class="prose">${prose(n)}</p>`)}</section>`}
<section id="sources"><h2>Sources</h2><ul class="prose">${m.sources.map((s) => {
    const found = c.sources.symbol(s.file, s.symbol);
    return html`<li><code>${raw(breakable(s.symbol))}</code> ${"line" in found && sourceLink(c, s.file, found.line)}</li>`;
  })}</ul></section>
${related.length > 0 && html`<section id="related"><h2>Related machines</h2><ul class="prose">${related.map((r) => html`<li><a href="../${r.id}/">${r.title}</a> <span class="muted">${subsystem(r.subsystem).name}</span></li>`)}</ul></section>`}
<nav class="turn" aria-label="Neighbouring machines"><a class="button" href="../${previous.machine.id}/" rel="prev"><span>Previous: ${previous.machine.title}</span></a><a class="button" href="../${next.machine.id}/" rel="next"><span>Next: ${next.machine.title}</span></a></nav>
</div>`;
  return shell(c, {
    path: `atlas/${m.id}/`,
    title: `${m.title}: OpenMiles state machine atlas`,
    description: m.summary,
    body,
    machine: m,
    status: html`<p>State: <b data-state-cell>${m.states.find((s) => s.id === sim.state)?.label}</b></p><p class="grow" data-spoken aria-live="polite">${spoken(sim)}</p><p class="wide">${plural(m.states.length, "state")}, ${plural(m.transitions.length, "step")}</p>`,
  });
}

function role(m: Machine, id: string, kind: string | undefined): Markup | undefined {
  const words = [id === m.initial && "The run starts here.", kind === "choice" && "It is left at once.", kind === "final" && "The run ends here."].filter((w) => w !== false);
  return words.length ? html` <span class="muted">${words.join(" ")}</span>` : undefined;
}

function rangeText(v: Machine["variables"][number]): string {
  const who = { input: "Input", internal: "Internal", output: "Output" }[v.role];
  const range = v.type === "bool" ? "" : v.min !== undefined && v.max !== undefined ? `, ${v.min} to ${v.max}` : v.min !== undefined ? `, from ${v.min}` : v.max !== undefined ? `, up to ${v.max}` : "";
  return `${who}, starts at ${showValue(v, v.init)}${range}.`;
}

const stateLabel = (m: Machine, id: string) => (id === "*" ? "Any state" : (m.states.find((s) => s.id === id)?.label ?? id));

function stepTable(c: Context, m: Machine): Markup {
  const froms = [...m.states.map((s) => s.id), "*"].filter((id) => m.transitions.some((t) => t.from === id));
  const row = (t: Transition, i: number) => {
    const event = m.events.find((e) => e.id === t.event);
    const does = [...(t.actions ?? []).map((a) => html`<li>${code(a)}</li>`), ...(t.calls ?? []).map((x) => html`<li>calls ${code(x)}</li>`)];
    return html`<tr id="step-${i + 1}" data-row="${i}">
<td data-label="On">${event ? eventText(event.label) : t.guard === undefined && plainStep(m, i) !== "then" ? "At once, otherwise" : "At once"}${t.guard && html`<span class="if">if ${code(t.guard)}</span>`}</td>
<td data-label="To">${t.to === "*" || t.to === t.from ? "Stays" : html`<a href="#state-${t.to}">${stateLabel(m, t.to)}</a>`}</td>
<td data-label="Does">${does.length > 0 && html`<ul>${does}</ul>`}</td>
<td data-label="Why">${prose(t.doc)}</td>
<td data-label="Source">${sourceLink(c, t.src.file, lineOf(c, t))}</td></tr>`;
  };
  return html`<table class="list steps"><thead><tr><th scope="col">On</th><th scope="col">To</th><th scope="col">Does</th><th scope="col">Why</th><th scope="col">Source</th></tr></thead>${froms.map((id) => html`<tbody><tr class="over"><th colspan="5" scope="rowgroup">From ${stateLabel(m, id)}</th></tr>${m.transitions.map((t, i) => t.from === id && row(t, i))}</tbody>`)}</table>`;
}

// -- Contents ------------------------------------------------------------------------------------

type Group = { sub: Subsystem; machines: Machine[] };

export function groups(drawn: Drawn[]): Group[] {
  const out: Group[] = [];
  for (const { machine } of drawn) {
    const last = out.at(-1);
    if (last?.sub.id === machine.subsystem) last.machines.push(machine);
    else out.push({ sub: subsystem(machine.subsystem), machines: [machine] });
  }
  return out;
}

function indexPage(c: Context): Page {
  const machines = c.drawn.map((d) => d.machine);
  const sum = (count: (m: Machine) => number) => machines.reduce((n, m) => n + count(m), 0);
  const states = plural(sum((m) => m.states.length), "state");
  const steps = plural(sum((m) => m.transitions.length), "step");
  const row = (m: Machine) => html`<tr><td><a href="${m.id}/">${m.title}</a></td><td data-unit="states">${m.states.length}</td><td data-unit="steps">${m.transitions.length}</td><td data-unit="findings">${m.findings?.length ?? 0}</td><td>${prose(/^.*?\.(?= [A-Z]|$)/.exec(m.summary)?.[0] ?? m.summary)}</td></tr>`;
  const body = html`
<div class="page">
<h1>State machine atlas</h1>
<p class="prose">How every handle, voice, queue and thread in OpenMiles behaves: ${plural(machines.length, "machine")} with ${states} and ${steps}, each step cited to its line of source. Open a machine to see its diagram and run it.</p>
<table class="list machines"><thead><tr><th scope="col">Name</th><th scope="col">States</th><th scope="col">Steps</th><th scope="col">Findings</th><th scope="col">Summary</th></tr></thead>${groups(c.drawn).map((g) => html`<tbody id="${g.sub.id}"><tr class="over"><td colspan="5"><div>${book(g.sub)}<h2>${g.sub.name}</h2> <span>${g.sub.about}</span></div></td></tr>${g.machines.map(row)}</tbody>`)}</table>
</div>`;
  return shell(c, {
    path: "atlas/",
    title: "State machine atlas: OpenMiles",
    description: `${machines.length} interactive state machines of the Miles Sound System replacement OpenMiles, every step cited to its line of source.`,
    body,
    status: html`<p class="grow">${plural(machines.length, "machine")}</p><p>${states}</p><p>${steps}</p>`,
  });
}

// -- Map, calls, findings ------------------------------------------------------------------------

function mapPage(c: Context): Page {
  const machines = c.drawn.map((d) => d.machine);
  const links = new Set(machines.flatMap((m) => (m.related ?? []).map((id) => [m.id, id].sort().join(" "))));
  const near = (m: Machine) => machines.filter((o) => links.has([m.id, o.id].sort().join(" "))).map((o) => o.id);
  const body = html`
<div class="page">
<h1>Map</h1>
<p class="prose">Every machine by subsystem. ${plural(links.size, "pair")} of machines are related. <span data-hint hidden>The lines show the relations of the selected machine; point at another one, or move to it with Tab.</span></p>
<div class="map" data-map>${groups(c.drawn).map((g) => html`<section class="window" id="${g.sub.id}"><h2>${book(g.sub)}${g.sub.name}</h2><ul class="field">${g.machines.map((m) => html`<li><a href="../${m.id}/" data-id="${m.id}" data-near="${near(m).join(" ")}">${m.title}</a></li>`)}</ul></section>`)}</div>
</div>`;
  return shell(c, {
    path: "atlas/map/",
    title: "Map: OpenMiles state machine atlas",
    description: "Every state machine in OpenMiles by subsystem, with the machines each one is related to.",
    body,
    status: html`<p class="grow" data-relations>${plural(machines.length, "machine")}</p><p>${plural(links.size, "related pair")}</p>`,
  });
}

function callsPage(c: Context): Page {
  const entries = callEntries(c.drawn.map((d) => d.machine));
  const families = [...new Set(entries.map((e) => e.family))];
  const row = (e: CallEntry) => html`<li id="${e.name}" data-call="${e.name.toLowerCase()}"><h3><code>${raw(breakable(e.name))}</code></h3><ul>${e.uses.map((u) => html`<li><a href="../${u.machine.id}/#event-${u.event.id}">${u.machine.title}</a><span>${u.event.label !== e.name && html`As ${eventText(u.event.label)}: `}${u.moves.map((v, i) => html`${i > 0 && ", "}${stateLabel(u.machine, v.from)}${v.from === v.to || v.to === "*" ? " stays" : ` to ${stateLabel(u.machine, v.to)}`}`)}</span></li>`)}</ul></li>`;
  const body = html`
<div class="page">
<h1>Calls</h1>
<p class="prose">${plural(entries.length, "exported function")} that move a machine, each with the machines it drives and the steps it causes there.</p>
<p class="sift" data-sift hidden><label for="sift">Filter</label><input id="sift" class="field" type="search" autocomplete="off" spellcheck="false"><output for="sift"></output></p>
${families.map((f) => html`<section class="calls" data-family><h2>${f}</h2><ul>${entries.filter((e) => e.family === f).map(row)}</ul></section>`)}
</div>`;
  return shell(c, {
    path: "atlas/calls/",
    title: "Calls: OpenMiles state machine atlas",
    description: "Which AIL_ and Miles functions drive which state machines in OpenMiles, and the steps each one causes.",
    body,
    status: html`<p class="grow">${plural(entries.length, "function")}</p>`,
  });
}

function findingsPage(c: Context): Page {
  const found = c.drawn.filter((d) => d.machine.findings?.length);
  const total = found.reduce((n, d) => n + (d.machine.findings?.length ?? 0), 0);
  const body = html`
<div class="page">
<h1>Findings</h1>
<p class="prose">${plural(total, "behaviour")} met while reading the source that a caller may not expect: unusual answers, limits that are not written down, and differences from the original documentation.</p>
${groups(found).map((g) => html`<section class="surprises" id="${g.sub.id}"><h2>${book(g.sub)}${g.sub.name}</h2>${g.machines.map((m) => html`<article><h3><a href="../${m.id}/">${m.title}</a></h3><ul>${(m.findings ?? []).map((f, i) => html`<li id="${m.id}-${i + 1}">${prose(f)}</li>`)}</ul></article>`)}</section>`)}
</div>`;
  return shell(c, {
    path: "atlas/findings/",
    title: "Findings: OpenMiles state machine atlas",
    description: `${total} surprising behaviours found while modelling OpenMiles as state machines.`,
    body,
    status: html`<p class="grow">${plural(total, "finding")}</p><p>${plural(found.length, "machine")}</p>`,
  });
}

export function atlasPages(c: Context): Page[] {
  return [indexPage(c), mapPage(c), callsPage(c), findingsPage(c), ...c.drawn.map((d, i) => machinePage(c, d, i))];
}
