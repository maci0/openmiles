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
  { path: "atlas/", label: "Contents", icon: "book" },
  { path: "atlas/map/", label: "Map", icon: "lan" },
  { path: "atlas/calls/", label: "Calls", icon: "script" },
  { path: "atlas/findings/", label: "Findings", icon: "lightbulb" },
];
export const RESERVED = ["map", "calls", "findings", "assets"];

const href = (from: string, to: string) => `${"../".repeat(from.split("/").length - 1)}${to}` || "./";
const image = (root: string, name: string) => html`<img src="${root}shared/icons/${name}.svg" alt="" width="16" height="16">`;

export function shell(c: Context, s: Shell): Page {
  const go = (to: string) => href(s.path, to);
  const asset = (name: string) => `${go(name)}?v=${c.stamp}`;
  const icon = (name: string) => image(go(""), name);
  const here = (path: string) => s.path === path && !s.lost && raw(' aria-current="page"');
  const page = html`<!doctype html>
<html lang="en" class="win2k win2k-accessible">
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
${s.machine && html`<link rel="preload" href="${go("shared/fonts/arimo.woff2")}" as="font" type="font/woff2" crossorigin>`}
<script src="${asset("atlas/assets/theme.js")}"></script>
<link rel="stylesheet" href="${asset("shared/win2k.css")}">
<link rel="stylesheet" href="${asset("shared/site.css")}">
<link rel="stylesheet" href="${asset("atlas/assets/atlas.css")}">
</head>
<body${s.lost && raw(' class="lost"')} data-atlas="${go("atlas/")}">
${!s.lost && html`<a class="skip win2k-button" href="#main">Skip to the content</a>`}
<header class="head">
<div class="win2k-titlebar"><img src="${go("shared/brand/icon.svg")}" alt="" width="16" height="16"><span class="win2k-titlebar-text">State machine atlas - OpenMiles</span><a class="win2k-titlebar-btn win2k-close" href="${go("")}" aria-label="Close and go to the OpenMiles page" data-tooltip="Close"></a></div>
<div class="win2k-toolbar">
<nav aria-label="Atlas"><button type="button" class="win2k-tool narrow" popovertarget="contents">${icon("book")}Contents</button>${NAV.map((n, i) => html`<a class="win2k-tool${i === 0 && " wide"}" href="${go(n.path)}"${here(n.path)}>${icon(n.icon)}${n.label}</a>`)}</nav>
<div class="find" data-find hidden><label for="find">Search</label><input id="find" class="win2k-edit" type="search" autocomplete="off" spellcheck="false" role="combobox" aria-expanded="false" aria-controls="found" aria-autocomplete="list" aria-keyshortcuts="/"><div id="found" class="win2k-listbox found" role="listbox" aria-label="Results" hidden></div></div>
<button class="win2k-tool" type="button" data-theme-toggle aria-pressed="false" hidden>${icon("display")}Dark</button>
</div>
</header>
<nav class="win2k-sunken" id="contents" popover aria-label="Contents">
<div class="win2k-titlebar narrow"><span class="win2k-titlebar-text">Contents</span><button type="button" class="win2k-titlebar-btn win2k-close" popovertarget="contents" popovertargetaction="hide" aria-label="Close"></button></div>
<ul class="win2k-tree"><li><a class="win2k-tree-label" href="${go("atlas/")}"${here("atlas/")}>${icon("book")}All machines</a></li>${groups(c.drawn).map((g) => html`<li><details${g.sub.id === s.machine?.subsystem && raw(" open")}><summary class="win2k-tree-label">${icon(g.sub.icon)}${g.sub.name} (${g.machines.length})</summary><ul>${g.machines.map((m) => html`<li><a class="win2k-tree-label" href="${go(`atlas/${m.id}/`)}"${here(`atlas/${m.id}/`)}>${m.title}</a></li>`)}</ul></details></li>`)}</ul>
</nav>
<div class="pane win2k-sunken" tabindex="-1">
<main id="main">${s.body}</main>
<footer class="page">
<p>Built from commit <a href="${REPO}/commit/${c.commit}"><code>${c.commit.slice(0, 9)}</code></a>. Every machine is modelled from the source and every step cites its line. To report or fix a mistake, <a href="${REPO}/tree/main/docs/statemachines">edit the data</a>.</p>
<p>Not affiliated with RAD Game Tools or Epic Games. Miles Sound System is their product; OpenMiles is an independent, clean-room replacement under GPL-2.0-or-later.</p>
</footer>
</div>
<div class="win2k-statusbar">${s.status}</div>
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

const tool = (action: Markup, label: string, icon: string, on = "") => html`<button type="button" class="win2k-tool" ${action}>${image("../../", icon)}${on && image("../../", on)}<span>${label}</span></button>`;

function toolbar(): Markup {
  return html`<div class="win2k-toolbar win2k-overflow" data-tools hidden>
<div role="group" aria-label="Run">${tool(raw('data-do="play" aria-pressed="false"'), "Play", "play", "pause")}${tool(raw('data-do="back"'), "Back", "undo")}${tool(raw('data-do="reset"'), "Reset", "refresh")}${tool(raw('data-do="sound" aria-pressed="false"'), "Sound", "speaker")}</div>
<span class="win2k-separator"></span>
<div role="group" aria-label="View" class="view">${tool(raw('data-zoom="in" data-tooltip="Zoom in (+)"'), "Zoom in", "zoom-in")}${tool(raw('data-zoom="out" data-tooltip="Zoom out (-)"'), "Zoom out", "zoom-out")}${tool(raw('data-zoom="fit" data-tooltip="Show the whole diagram (F)"'), "Fit", "zoom-fit")}${tool(raw("data-full hidden"), "Full screen", "display")}</div>
<span class="win2k-separator"></span>
<div role="group" aria-label="Share">${tool(raw('data-share data-tooltip="Copy a link that repeats this run"'), "Copy link", "copy")}</div>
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
<p class="facts"><span>${image("../../", sub.icon)}<a href="../#${sub.id}">${sub.name}</a>, ${m.kind}${m.since && `, since MSS ${m.since}`}</span> <span>On this page: ${parts.flatMap((p) => (p ? [p] : [])).map((p, k) => html`${k > 0 && ", "}<a href="#${p.id}">${p.name}</a>`)}.</span></p></div>
<section class="stage" data-stage aria-label="Run ${m.title}">
${toolbar()}
<div class="win2k-sunken sheet" data-view>${diagram(m, d.wide, marks, "for-wide")}${diagram(m, d.tall, marks, "for-tall")}</div>
<div class="panel"><noscript><p class="win2k-callout">Running the machine needs JavaScript. The tables below hold everything it knows.</p></noscript><fieldset class="win2k-groupbox"><legend>Current state</legend><div data-now>${nowPanel(sim)}</div></fieldset><fieldset class="win2k-groupbox"><legend>Events</legend><div data-keys>${keysPanel(sim)}</div></fieldset><div data-values>${valuesPanel(sim)}</div></div>
<div class="win2k-listbox log" data-log role="group" aria-label="Log">${logPanel(sim)}</div>
</section>
</div>
<div class="page">
<p class="shortcuts">Press a raised label in the diagram to take that step. Keys: <kbd class="win2k-kbd">1</kbd> to <kbd class="win2k-kbd">0</kbd> fire an event, <kbd class="win2k-kbd">B</kbd> goes back, <kbd class="win2k-kbd">R</kbd> resets, <kbd class="win2k-kbd">P</kbd> plays, <kbd class="win2k-kbd">F</kbd> fits, <kbd class="win2k-kbd">+</kbd> and <kbd class="win2k-kbd">-</kbd> zoom, arrows pan the focused diagram, <kbd class="win2k-kbd">Ctrl</kbd> with the wheel zooms to the pointer, <kbd class="win2k-kbd">/</kbd> searches.</p>
<label class="win2k-label"><input type="checkbox" class="win2k-checkbox" data-shortcuts checked>Single-key shortcuts</label>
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
<nav class="turn" aria-label="Neighbouring machines"><a class="win2k-button" href="../${previous.machine.id}/" rel="prev"><span>Previous: ${previous.machine.title}</span></a><a class="win2k-button" href="../${next.machine.id}/" rel="next"><span>Next: ${next.machine.title}</span></a></nav>
</div>`;
  return shell(c, {
    path: `atlas/${m.id}/`,
    title: `${m.title}: OpenMiles state machine atlas`,
    description: m.summary,
    body,
    machine: m,
    status: html`<p class="win2k-statusbar-pane" data-spoken aria-live="polite">${spoken(sim)}</p><p class="win2k-statusbar-pane">State: <b data-state-cell>${m.states.find((s) => s.id === sim.state)?.label}</b></p><p class="win2k-statusbar-pane wide">${plural(m.states.length, "state")}, ${plural(m.transitions.length, "step")}</p>`,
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
  return html`<table class="win2k-table list steps"><thead><tr><th scope="col">On</th><th scope="col">To</th><th scope="col">Does</th><th scope="col">Why</th><th scope="col">Source</th></tr></thead>${froms.map((id) => html`<tbody><tr class="over"><th colspan="5" scope="rowgroup">From ${stateLabel(m, id)}</th></tr>${m.transitions.map((t, i) => t.from === id && row(t, i))}</tbody>`)}</table>`;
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
<table class="win2k-table list machines" data-sortable><thead><tr><th scope="col" data-sort>Name</th><th scope="col" data-sort>States</th><th scope="col" data-sort>Steps</th><th scope="col" data-sort>Findings</th><th scope="col">Summary</th></tr></thead>${groups(c.drawn).map((g) => html`<tbody id="${g.sub.id}"><tr class="over"><th colspan="5" scope="rowgroup"><div>${image("../", g.sub.icon)}<h2>${g.sub.name}</h2> <span>${g.sub.about}</span></div></th></tr>${g.machines.map(row)}</tbody>`)}</table>
</div>`;
  return shell(c, {
    path: "atlas/",
    title: "State machine atlas: OpenMiles",
    description: `${machines.length} interactive state machines of the Miles Sound System replacement OpenMiles, every step cited to its line of source.`,
    body,
    status: html`<p class="win2k-statusbar-pane">${plural(machines.length, "machine")}</p><p class="win2k-statusbar-pane">${states}</p><p class="win2k-statusbar-pane">${steps}</p>`,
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
<div class="map" data-map>${groups(c.drawn).map((g) => html`<section class="win2k-window win2k-inactive" id="${g.sub.id}"><div class="win2k-titlebar">${image("../../", g.sub.icon)}<h2 class="win2k-titlebar-text">${g.sub.name}</h2></div><ul class="win2k-listbox">${g.machines.map((m) => html`<li><a class="win2k-listbox-item" href="../${m.id}/" data-id="${m.id}" data-near="${near(m).join(" ")}">${m.title}</a></li>`)}</ul></section>`)}</div>
</div>`;
  return shell(c, {
    path: "atlas/map/",
    title: "Map: OpenMiles state machine atlas",
    description: "Every state machine in OpenMiles by subsystem, with the machines each one is related to.",
    body,
    status: html`<p class="win2k-statusbar-pane" data-relations>${plural(machines.length, "machine")}</p><p class="win2k-statusbar-pane">${plural(links.size, "related pair")}</p>`,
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
<p class="sift" data-sift hidden><label for="sift">Filter</label><input id="sift" class="win2k-edit" type="search" autocomplete="off" spellcheck="false"><output for="sift"></output></p>
${families.map((f) => html`<section class="calls" data-family><h2>${f}</h2><ul>${entries.filter((e) => e.family === f).map(row)}</ul></section>`)}
</div>`;
  return shell(c, {
    path: "atlas/calls/",
    title: "Calls: OpenMiles state machine atlas",
    description: "Which AIL_ and Miles functions drive which state machines in OpenMiles, and the steps each one causes.",
    body,
    status: html`<p class="win2k-statusbar-pane">${plural(entries.length, "function")}</p>`,
  });
}

function findingsPage(c: Context): Page {
  const found = c.drawn.filter((d) => d.machine.findings?.length);
  const total = found.reduce((n, d) => n + (d.machine.findings?.length ?? 0), 0);
  const body = html`
<div class="page">
<h1>Findings</h1>
<p class="prose">${plural(total, "behaviour")} met while reading the source that a caller may not expect: unusual answers, limits that are not written down, and differences from the original documentation.</p>
${groups(found).map((g) => html`<section class="surprises" id="${g.sub.id}"><h2>${image("../../", g.sub.icon)}${g.sub.name}</h2>${g.machines.map((m) => html`<article><h3><a href="../${m.id}/">${m.title}</a></h3><ul>${(m.findings ?? []).map((f, i) => html`<li id="${m.id}-${i + 1}">${prose(f)}</li>`)}</ul></article>`)}</section>`)}
</div>`;
  return shell(c, {
    path: "atlas/findings/",
    title: "Findings: OpenMiles state machine atlas",
    description: `${total} surprising behaviours found while modelling OpenMiles as state machines.`,
    body,
    status: html`<p class="win2k-statusbar-pane">${plural(total, "finding")}</p><p class="win2k-statusbar-pane">${plural(found.length, "machine")}</p>`,
  });
}

export function atlasPages(c: Context): Page[] {
  return [indexPage(c), mapPage(c), callsPage(c), findingsPage(c), ...c.drawn.map((d, i) => machinePage(c, d, i))];
}
