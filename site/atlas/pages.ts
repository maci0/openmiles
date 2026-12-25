// Every page of the atlas as finished HTML. The browser adds the running machine, the search
// box and the theme switch; nothing here needs it to be read.
import { type CallEntry, callEntries } from "./calls.ts";
import { diagram } from "./diagram.ts";
import { type Markup, breakable, code, html, plural, prose, raw } from "./html.ts";
import { type Layout, plainStep } from "./layout.ts";
import { type MapDrawing, drawMap } from "./map.ts";
import { marksOf } from "./marks.ts";
import { eventText, keysPanel, nowPanel, scorePanel, showValue, valuesPanel } from "./panel.ts";
import type { Machine, Transition } from "./schema.ts";
import { signatureSvg } from "./signature.ts";
import { Sim } from "./sim.ts";
import type { Sources } from "./sources.ts";
import { type Subsystem, subsystem } from "./subsystems.ts";
import { fitted, heading } from "./title.ts";

export const SITE = "https://maci0.github.io/openmiles/";
export const REPO = "https://github.com/maci0/openmiles";

export type Drawn = { machine: Machine; wide: Layout; tall: Layout };
export type Context = { drawn: Drawn[]; sources: Sources; commit: string; stamp: string; wordmark: string };
export type Page = { path: string; html: string };

type Shell = { path: string; title: string; description: string; ink: string; scripts?: Markup; body: Markup; cls: string; lost?: boolean };

const NAV = [
  { path: "atlas/", label: "Index" },
  { path: "atlas/map/", label: "Map" },
  { path: "atlas/calls/", label: "Calls" },
  { path: "atlas/findings/", label: "Findings" },
];
export const RESERVED = ["map", "calls", "findings", "assets"];

const href = (from: string, to: string) => `${"../".repeat(from.split("/").length - 1)}${to}` || "./";

export function shell(c: Context, s: Shell): Page {
  const go = (to: string) => href(s.path, to);
  const asset = (name: string) => `${go(name)}?v=${c.stamp}`;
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
<link rel="icon" href="${go("shared/brand/favicon.svg")}" type="image/svg+xml">
<link rel="preload" href="${go("shared/fonts/archivo.woff2")}" as="font" type="font/woff2" crossorigin>
<script src="${asset("atlas/assets/theme.js")}"></script>
<link rel="stylesheet" href="${asset("shared/tokens.css")}">
<link rel="stylesheet" href="${asset("atlas/assets/atlas.css")}">
</head>
<body class="${s.cls}" data-ink="${s.ink}" data-atlas="${go("atlas/")}">
${!s.lost && html`<a class="skip" href="#main">Skip to the content</a>`}
<header class="bar">
<a class="brand" href="${go("")}" aria-label="OpenMiles home">${raw(c.wordmark)}</a>
<nav aria-label="Atlas"><ul>${NAV.map((n) => html`<li><a href="${go(n.path)}"${s.path === n.path && raw(' aria-current="page"')}>${n.label}</a></li>`)}</ul></nav>
<div class="find" data-find hidden><label class="unseen" for="find">Search the atlas</label><svg viewBox="0 0 16 16" aria-hidden="true"><path d="M7 1a6 6 0 1 0 3.5 10.9L14.6 16l1.4-1.4-4.1-4.1A6 6 0 0 0 7 1m0 2a4 4 0 1 1 0 8 4 4 0 0 1 0-8"/></svg><input id="find" type="search" placeholder="Search" autocomplete="off" spellcheck="false" role="combobox" aria-expanded="false" aria-controls="found" aria-autocomplete="list"><kbd aria-hidden="true">/</kbd><div id="found" class="found" role="listbox" aria-label="Results" hidden></div></div>
<button class="theme" type="button" data-theme-toggle hidden><svg viewBox="0 0 20 20" aria-hidden="true"><path fill-rule="evenodd" d="M10 0a10 10 0 1 0 0 20 10 10 0 0 0 0-20m0 2v16a8 8 0 0 1 0-16m0 5.500a2.500 2.500 0 0 1 0 5z"/></svg><span class="unseen">Switch to the dark pressing</span></button>
</header>
<main id="main">${s.body}</main>
<footer class="colophon">
<p>The state machine atlas of <a href="${go("")}">OpenMiles</a>, printed from commit <a href="${REPO}/commit/${c.commit}"><code>${c.commit.slice(0, 9)}</code></a>. Every machine is modelled from the source and every step cites its line. Something wrong? <a href="${REPO}/tree/main/docs/statemachines">Correct the data</a>.</p>
<p>Not affiliated with RAD Game Tools or Epic Games. Miles Sound System is their product; OpenMiles is an independent, clean-room replacement under GPL-2.0-or-later.</p>
</footer>
${s.scripts}
</body>
</html>
`;
  return { path: `${s.path}index.html`, html: page.text };
}

export const bundle = (c: Context, path: string) => html`<script type="module" src="${href(path, "atlas/assets/atlas.js")}?v=${c.stamp}"></script>`;

function sourceLink(c: Context, file: string, line: number): Markup {
  return html`<a class="cite" href="${REPO}/blob/${c.commit}/${file}#L${line}"><code>${raw(breakable(file.replace(/^src\//, "")))}:${line}</code></a>`;
}

function lineOf(c: Context, t: Transition): number {
  const found = c.sources.cite(t.src.file, t.src.at);
  if ("error" in found) throw new Error(found.error);
  return found.line;
}

// -- Machine -------------------------------------------------------------------------------------

const KIND: Record<Machine["kind"], string> = {
  lifecycle: "Lifecycle",
  dispatcher: "Dispatcher",
  sequence: "Sequence",
  protocol: "Protocol",
};

function machinePage(c: Context, d: Drawn, i: number): Page {
  const m = d.machine;
  const sub = subsystem(m.subsystem);
  const path = `atlas/${m.id}/`;
  const sim = new Sim(m);
  const marks = marksOf(sim);
  const lines = m.transitions.map((t) => lineOf(c, t));
  const data = JSON.stringify(m).replaceAll("<", "\\u003c");
  const next = c.drawn[(i + 1) % c.drawn.length] as Drawn;
  const previous = c.drawn[(i - 1 + c.drawn.length) % c.drawn.length] as Drawn;
  const related = (m.related ?? []).flatMap((id) => c.drawn.filter((x) => x.machine.id === id));
  const label = (id: string) => (id === "*" ? "Any state" : (m.states.find((s) => s.id === id)?.label ?? id));
  const body = html`
<div class="fold">
<div class="sleeve">${signatureSvg(m, 40, 210, 90, "over")}${heading(m.title)}</div>
<div class="lede"><p class="summary">${prose(m.summary)}</p>
<dl class="facts"><div><dt>Shelf</dt><dd><a href="../#${sub.id}">${sub.name}</a></dd></div><div><dt>Kind</dt><dd>${KIND[m.kind]}</dd></div>${m.since && html`<div><dt>Since</dt><dd>MSS ${m.since}</dd></div>`}<div><dt>States</dt><dd>${m.states.length}</dd></div><div><dt>Steps</dt><dd>${m.transitions.length}</dd></div></dl></div>
<section class="stage" data-stage aria-label="Run ${m.title}">
<div class="sheet" data-view tabindex="-1">${diagram(m, d.wide, marks, "wide")}${diagram(m, d.tall, marks, "tall")}</div>
<div class="lens" data-lens hidden><button type="button" data-zoom="in" aria-label="Zoom in" title="Zoom in (+)"><svg viewBox="0 0 12 12" aria-hidden="true"><path d="M1 5h4V1h2v4h4v2H7v4H5V7H1z"/></svg></button><button type="button" data-zoom="out" aria-label="Zoom out" title="Zoom out (-)"><svg viewBox="0 0 12 12" aria-hidden="true"><path d="M1 5h10v2H1z"/></svg></button><button type="button" data-zoom="fit" title="Fit the whole diagram (F)">Fit</button><button type="button" data-full hidden title="Fill the screen">Full screen</button></div>
<div class="desk"><div class="now" data-now>${nowPanel(sim)}</div><div class="work"><noscript><p class="rest">Running the machine needs JavaScript. Everything it knows is printed below.</p></noscript><h2 class="unseen">Events</h2><div data-keys>${keysPanel(sim)}</div><div data-values>${valuesPanel(sim)}</div></div></div>
<div class="tape"><div class="transport" data-transport hidden><button type="button" data-do="play" aria-pressed="false"><svg viewBox="0 0 12 12" aria-hidden="true"><path class="on" d="M2 1l9 5-9 5z"/><path class="off" d="M2 1h3v10H2zM7 1h3v10H7z"/></svg><span>Play</span></button><button type="button" data-do="back"><svg viewBox="0 0 12 12" aria-hidden="true"><path d="M10 1v10L3 6zM1 1h2v10H1z"/></svg><span>Back</span></button><button type="button" data-do="reset"><svg viewBox="0 0 12 12" aria-hidden="true"><path d="M1 1h10v10H1z"/></svg><span>Reset</span></button><button type="button" data-do="sound" aria-pressed="false"><svg viewBox="0 0 12 12" aria-hidden="true"><path d="M1 7h2v4H1zM5 1h2v10H5zM9 4h2v7H9z"/></svg><span>Sound</span></button></div>
<div class="reel" data-score>${scorePanel(sim)}</div></div>
<p class="unseen" data-spoken aria-live="polite"></p>
</section>
</div>
<div class="legend"><p><kbd>1</kbd> to <kbd>0</kbd> fire an event, <kbd>B</kbd> steps back, <kbd>R</kbd> resets, <kbd>P</kbd> plays, <kbd>F</kbd> fits, <kbd>+</kbd> <kbd>-</kbd> zoom, arrows pan, <kbd>Ctrl</kbd> and the wheel zoom to the pointer. Click any lit label in the drawing to take that step.</p><p><label class="switch"><span>Single-key shortcuts</span><input type="checkbox" role="switch" data-shortcuts checked><i aria-hidden="true"></i></label> <button type="button" class="plain" data-share>Copy a link to this run</button></p></div>
${m.findings && m.findings.length > 0 && html`<section class="found-here"><h2>Findings</h2><ul>${m.findings.map((f, k) => html`<li id="finding-${k + 1}"><p>${prose(f)}</p></li>`)}</ul></section>`}
<section class="part"><h2>Transitions</h2>${transitionTable(c, m, lines, label)}</section>
<section class="part"><h2>States</h2><dl class="glossary">${m.states.map((s) => html`<div id="state-${s.id}"><dt>${s.label}</dt><dd>${s.value && html`<p class="value">${code(s.value)}</p>`}<p>${prose(s.doc)}</p>${tags(m, s.id, s.kind)}</dd></div>`)}</dl></section>
<section class="part twin"><div><h2>Events</h2><dl class="terms">${m.events.map((e) => html`<div id="event-${e.id}"><dt>${eventText(e.label)}</dt><dd>${prose(e.doc)}</dd></div>`)}</dl></div>
${m.variables.length > 0 && html`<div><h2>Variables</h2><dl class="terms">${m.variables.map((v) => html`<div><dt><code>${raw(breakable(v.name))}</code></dt><dd>${prose(v.doc)} <span class="range">${rangeText(v)}</span></dd></div>`)}</dl></div>`}</section>
<section class="part twin">${m.notes && m.notes.length > 0 && html`<div><h2>What the model leaves out</h2>${m.notes.map((n) => html`<p class="note">${prose(n)}</p>`)}</div>`}<div><h2>Sources</h2><ul class="sources">${m.sources.map((s) => {
    const found = c.sources.symbol(s.file, s.symbol);
    return html`<li><code>${raw(breakable(s.symbol))}</code> ${"line" in found && sourceLink(c, s.file, found.line)}</li>`;
  })}</ul></div></section>
${related.length > 0 && html`<section class="part kin"><h2>Related machines</h2>${pile(related.map((r) => r.machine), "../")}</section>`}
<nav class="turn" aria-label="Neighbouring machines"><a data-ink="${subsystem(previous.machine.subsystem).ink}" href="../${previous.machine.id}/" rel="prev"><span>Previous</span> ${previous.machine.title}</a><a data-ink="${subsystem(next.machine.subsystem).ink}" href="../${next.machine.id}/" rel="next"><span>Next</span> ${next.machine.title}</a></nav>`;
  return shell(c, {
    path,
    title: `${m.title}: OpenMiles state machine atlas`,
    description: m.summary,
    ink: sub.ink,
    cls: "machine",
    body,
    scripts: html`<script type="application/json" id="machine">${raw(data)}</script>${bundle(c, path)}`,
  });
}

function tags(m: Machine, id: string, kind: string | undefined): Markup | undefined {
  const words = [id === m.initial && "Opening state", kind === "choice" && "Decided at once", kind === "final" && "End of the line"].filter(Boolean);
  return words.length ? html`<p class="tag">${words.join(". ")}.</p>` : undefined;
}

function rangeText(v: Machine["variables"][number]): string {
  const role = { input: "You set it", internal: "Internal", output: "Output" }[v.role];
  const range = v.type === "bool" ? "" : v.min !== undefined && v.max !== undefined ? `, ${v.min} to ${v.max}` : v.min !== undefined ? `, from ${v.min}` : v.max !== undefined ? `, up to ${v.max}` : "";
  return `${role}, starts at ${showValue(v, v.init)}${range}.`;
}

function transitionTable(c: Context, m: Machine, lines: number[], label: (id: string) => string): Markup {
  const froms = [...m.states.map((s) => s.id), "*"].filter((id) => m.transitions.some((t) => t.from === id));
  const row = (t: Transition, i: number) => {
    const event = m.events.find((e) => e.id === t.event);
    return html`<tr id="step-${i + 1}" data-row="${i}">
<td class="on" data-label="On">${event ? eventText(event.label) : html`<span class="auto">${t.guard === undefined ? (plainStep(m, i) === "then" ? "at once" : "at once, otherwise") : "at once"}</span>`}${t.guard && html`<span class="if"><span>if</span> ${code(t.guard)}</span>`}</td>
<td class="to" data-label="To">${t.to === "*" ? "Stays" : t.to === t.from ? "Stays" : html`<a href="#state-${t.to}">${label(t.to)}</a>`}</td>
<td class="does" data-label="Does">${t.actions?.length ? html`<ul>${t.actions.map((a) => html`<li>${code(a)}</li>`)}</ul>` : ""}${t.calls?.length ? html`<ul class="calls">${t.calls.map((x) => html`<li>${code(x)}</li>`)}</ul>` : ""}</td>
<td class="doc" data-label="Why">${prose(t.doc)}</td>
<td class="src" data-label="Source">${sourceLink(c, t.src.file, lines[i] as number)}</td></tr>`;
  };
  return html`<table class="steps"><thead><tr><th scope="col">On</th><th scope="col">To</th><th scope="col">Does, then calls</th><th scope="col">Why</th><th scope="col">Source</th></tr></thead>${froms.map((id) => html`<tbody><tr class="from"><th colspan="5" scope="rowgroup"><span>From</span> ${label(id)}</th></tr>${m.transitions.map((t, i) => t.from === id && row(t, i))}</tbody>`)}</table>`;
}

// Records lying flat: one bar of ink per machine.
function pile(machines: Machine[], up: string): Markup {
  return html`<ul class="pile">${machines.map((m) => html`<li><a data-ink="${subsystem(m.subsystem).ink}" href="${up}${m.id}/"><span class="name">${m.title}</span><span class="shelf-name">${subsystem(m.subsystem).name}</span>${signatureSvg(m, 14, 26, 14)}</a></li>`)}</ul>`;
}

// -- Index ---------------------------------------------------------------------------------------

export function shelves(drawn: Drawn[]): { sub: Subsystem; machines: Machine[] }[] {
  const out: { sub: Subsystem; machines: Machine[] }[] = [];
  for (const { machine } of drawn) {
    const last = out.at(-1);
    if (last?.sub.id === machine.subsystem) last.machines.push(machine);
    else out.push({ sub: subsystem(machine.subsystem), machines: [machine] });
  }
  return out;
}

// The spines stand on as many boards as keep their titles legible. A board ends with a subsystem.
function boards(groups: { machines: Machine[] }[]): Machine[][] {
  const width = (all: Machine[]) => all.reduce((n, m) => n + m.states.length + 2, 0);
  const all = groups.flatMap((g) => g.machines);
  const full = width(all) / Math.max(1, Math.round(all.length / 40));
  const out: Machine[][] = [[]];
  for (const { machines } of groups) {
    const board = out.at(-1) as Machine[];
    const here = width(board);
    if (here > 0 && here + width(machines) / 2 > full) out.push([...machines]);
    else board.push(...machines);
  }
  return out;
}

function indexPage(c: Context): Page {
  const path = "atlas/";
  const machines = c.drawn.map((d) => d.machine);
  const states = machines.reduce((n, m) => n + m.states.length, 0);
  const steps = machines.reduce((n, m) => n + m.transitions.length, 0);
  const groups = shelves(c.drawn);
  const spine = (m: Machine) => html`<a tabindex="-1" data-ink="${subsystem(m.subsystem).ink}" href="${m.id}/" style="--states:${m.states.length};--steps:${m.transitions.length};${fitted(m.title)}"><b>${m.title}</b><i>${m.states.length}</i></a>`;
  const body = html`
<div class="masthead">${heading("State machine atlas")}<p>How every handle, voice, queue and thread in OpenMiles behaves: ${plural(machines.length, "machine")}, ${plural(states, "state")} and ${plural(steps, "step")}, each step cited to its line of source. Take one off the shelf and run it.</p></div>
<div class="rack" aria-hidden="true" style="--most:${Math.max(...machines.map((m) => m.transitions.length))}">${boards(groups).map((b) => html`<div class="shelf">${b.map(spine)}</div>`)}</div>
<p class="shelf-key">A wider spine has more states, a taller one more steps.</p>
<nav class="jump" aria-label="Subsystems"><ul>${groups.map((g) => html`<li><a data-ink="${g.sub.ink}" href="#${g.sub.id}">${g.sub.name} <span>${g.machines.length}</span></a></li>`)}</ul></nav>
${groups.map((g) => html`<section class="crate" id="${g.sub.id}" data-ink="${g.sub.ink}"><header><div><h2>${g.sub.name}</h2><p>${g.sub.about}</p></div></header><ul>${g.machines.map((m) => html`<li><a href="${m.id}/"><h3>${m.title}</h3>${signatureSvg(m, 18, 34, 20)}<p>${prose(m.summary)}</p><span class="count">${plural(m.states.length, "state")}, ${plural(m.transitions.length, "step")}${m.findings?.length ? `, ${plural(m.findings.length, "finding")}` : ""}</span></a></li>`)}</ul></section>`)}`;
  return shell(c, {
    path,
    title: "State machine atlas: OpenMiles",
    description: `${machines.length} interactive state machines of the Miles Sound System replacement OpenMiles, every step cited to its line of source.`,
    ink: "vermilion",
    cls: "index",
    body,
    scripts: bundle(c, path),
  });
}

// -- Map, calls, findings ------------------------------------------------------------------------

function mapPage(c: Context): Page {
  const path = "atlas/map/";
  const groups = shelves(c.drawn);
  const drawing = (d: MapDrawing, cls: string) => html`<svg class="map ${cls}" viewBox="0 0 ${d.w} ${d.h}" role="group" aria-label="Map of every machine and the machines it is related to">${d.body}</svg>`;
  const links = new Set(c.drawn.flatMap(({ machine: m }) => (m.related ?? []).map((id) => [m.id, id].sort().join(" ")))).size;
  const body = html`
<div class="masthead map-head">${heading("The whole score")}<p>One stretch of ink per subsystem, one phrase per machine. Bars are states, as tall as they are busy; the slurs below are the steps between them. The thin ties behind join ${plural(links, "related pair")}. Point at a machine to pick out its relations, or open it.</p></div>
<div class="poster" data-map>${drawing(drawMap(groups, 1500), "wide")}${drawing(drawMap(groups, 420), "tall")}</div>`;
  return shell(c, {
    path,
    title: "The whole score: OpenMiles state machine atlas",
    description: "Every state machine in OpenMiles drawn as one graphic score, with the ties between related machines.",
    ink: "ink",
    cls: "map-page",
    body,
    scripts: bundle(c, path),
  });
}

function callsPage(c: Context): Page {
  const path = "atlas/calls/";
  const entries = callEntries(c.drawn.map((d) => d.machine));
  const families = [...new Set(entries.map((e) => e.family))];
  const label = (m: Machine, id: string) => (id === "*" ? "Any state" : (m.states.find((s) => s.id === id)?.label ?? id));
  const row = (e: CallEntry) => html`<li class="call" id="${e.name}" data-call="${e.name.toLowerCase()}"><h3><code>${raw(breakable(e.name))}</code></h3><ul>${e.uses.map((u) => html`<li><a data-ink="${subsystem(u.machine.subsystem).ink}" href="../${u.machine.id}/#event-${u.event.id}"><i aria-hidden="true"></i>${u.machine.title}</a>${u.event.label !== e.name && html` <span class="as">as ${eventText(u.event.label)}</span>`}<span class="moves">${u.moves.map((v, i) => html`${i > 0 && ", "}${label(u.machine, v.from)}${v.from === v.to || v.to === "*" ? html` <em>stays</em>` : html` <em>to</em> ${label(u.machine, v.to)}`}`)}</span></li>`)}</ul></li>`;
  const body = html`
<div class="masthead">${heading("Calls")}<p>${plural(entries.length, "exported function")} that move a machine, with the machines each one drives and the steps it causes. A game only ever sees this side.</p></div>
<div class="sift" data-sift hidden><label for="sift">Filter calls</label><input id="sift" type="search" placeholder="stop, sample, Miles" autocomplete="off" spellcheck="false"><output for="sift" data-sifted></output></div>
${families.map((f) => html`<section class="tracks" data-family><h2>${f}</h2><ul>${entries.filter((e) => e.family === f).map(row)}</ul></section>`)}`;
  return shell(c, {
    path,
    title: "Calls: OpenMiles state machine atlas",
    description: "Which AIL_ and Miles functions drive which state machines in OpenMiles, and the steps each one causes.",
    ink: "marigold",
    cls: "calls-page",
    body,
    scripts: bundle(c, path),
  });
}

function findingsPage(c: Context): Page {
  const path = "atlas/findings/";
  const groups = shelves(c.drawn.filter((d) => d.machine.findings?.length));
  const total = groups.reduce((n, g) => n + g.machines.reduce((k, m) => k + (m.findings?.length ?? 0), 0), 0);
  const body = html`
<div class="masthead">${heading("Findings")}<p>${plural(total, "surprise")} met while reading the source: answers a game may not expect, limits nobody wrote down, and places where OpenMiles differs from the original documentation.</p></div>
${groups.map((g) => html`<section class="surprises" data-ink="${g.sub.ink}" id="${g.sub.id}"><h2>${g.sub.name}</h2><div class="columns">${g.machines.map((m) => html`<article><h3><a href="../${m.id}/">${m.title}</a></h3><ul>${(m.findings ?? []).map((f, i) => html`<li id="${m.id}-${i + 1}"><p>${prose(f)}</p></li>`)}</ul></article>`)}</div></section>`)}`;
  return shell(c, {
    path,
    title: "Findings: OpenMiles state machine atlas",
    description: `${total} surprising behaviours found while modelling OpenMiles as state machines.`,
    ink: "vermilion",
    cls: "findings-page",
    body,
    scripts: bundle(c, path),
  });
}

export function atlasPages(c: Context): Page[] {
  return [indexPage(c), mapPage(c), callsPage(c), findingsPage(c), ...c.drawn.map((d, i) => machinePage(c, d, i))];
}
