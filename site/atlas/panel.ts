// The desk beside a diagram. The build prints it for the opening state and the browser prints it
// again after every move, from the same functions.
import { type Markup, breakable, html, plural, prose, raw } from "./html.ts";
import { isCode } from "./labels.ts";
import type { Machine, Variable } from "./schema.ts";
import type { Blocked, Entry, EventStatus, Sim } from "./sim.ts";

const labelOf = (m: Machine, id: string) => m.states.find((s) => s.id === id)?.label ?? id;
const eventOf = (m: Machine, id: string) => m.events.find((e) => e.id === id);
export const eventText = (label: string): Markup => (isCode(label) ? raw(`<code>${breakable(label)}</code>`) : prose(label));
export const showValue = (v: Variable, n: number) => (v.type === "bool" ? (n ? "true" : "false") : String(n));

export function nowPanel(sim: Sim): Markup {
  const s = sim.machine.states.find((x) => x.id === sim.state);
  if (!s) return raw("");
  return html`<p class="now-state" style="--n:${Math.max(7, longest(s.label))}">${s.label}</p>${s.value && html`<p class="now-value"><code>${breakableValue(s.value)}</code></p>`}<p class="now-doc">${prose(s.doc)}</p>`;
}

const longest = (label: string) => Math.max(...label.split(" ").map((w) => w.length));
const breakableValue = (v: string) => raw(breakable(v));

export function keysPanel(sim: Sim): Markup {
  const m = sim.machine;
  const all = sim.events();
  const ready = all.filter((e) => e.ready >= 0);
  const stuck = all.filter((e) => e.ready < 0);
  const idle = m.events.filter((e) => !all.some((a) => a.id === e.id));
  const over = sim.isFinal();
  return html`${ready.length > 0 && html`<ol class="keys">${ready.map((e, i) => key(sim, e, i + 1))}</ol>`}${over && html`<p class="rest">The piece ends here. Reset to play it again.</p>`}${!over && !ready.length && html`<p class="rest">Nothing can happen with these values. Change one below or step back.</p>`}${stuck.length > 0 && html`<ul class="stuck">${stuck.map((e) => blockedKey(sim, e))}</ul>`}${idle.length > 0 && html`<p class="idle"><b>No effect here:</b> ${idle.map((e, i) => html`${i > 0 && ", "}${eventText(e.label)}`)}</p>`}`;
}

function key(sim: Sim, e: EventStatus, n: number): Markup {
  const event = eventOf(sim.machine, e.id);
  const t = sim.machine.transitions[e.ready];
  const to = !t || t.to === "*" || t.to === sim.state ? "stays here" : `to ${labelOf(sim.machine, t.to)}`;
  return html`<li><button type="button" class="key" data-fire="${e.id}" data-key="fire ${e.id}" title="${event?.doc}"><kbd>${n < 10 ? n : n === 10 ? 0 : ""}</kbd><span class="key-name">${eventText(event?.label ?? e.id)}</span><span class="key-to">${to}</span></button></li>`;
}

function blockedKey(sim: Sim, e: EventStatus): Markup {
  const event = eventOf(sim.machine, e.id);
  return html`<li><p class="stuck-name">${eventText(event?.label ?? e.id)} <span>is blocked</span></p>${e.blocked.map((b) => why(sim.machine, b))}</li>`;
}

// The parts of a guard, each with its verdict and the values behind it.
export function why(m: Machine, b: Blocked): Markup {
  const t = m.transitions[b.index];
  const target = !t || t.to === "*" || t.to === t.from ? "" : ` to reach ${labelOf(m, t.to)}`;
  return html`<div class="why"><p>Needs${target}:</p><ul>${b.clauses.map((c) => html`<li class="${c.holds ? "yes" : "no"}"><code>${c.text}</code>${c.holds ? ", which holds" : c.values.length ? `, but ${c.values.join(" and ")}` : ", which never holds"}</li>`)}</ul>${b.error && html`<p>${b.error}</p>`}</div>`;
}

export function valuesPanel(sim: Sim): Markup {
  const m = sim.machine;
  const inputs = m.variables.filter((v) => v.role === "input");
  const rest = m.variables.filter((v) => v.role !== "input");
  const last = sim.log.at(-1);
  const changed = (v: Variable) => last?.changes.find((c) => c.name === v.name);
  return html`${inputs.length > 0 && html`<h2>You set</h2><ul class="values">${inputs.map((v) => html`<li title="${v.doc}">${control(v, sim.env[v.name] ?? v.init)}</li>`)}</ul>`}${rest.length > 0 && html`<h2>It keeps</h2><dl class="readouts">${rest.map((v) => {
    const c = changed(v);
    return html`<div title="${v.doc}"${c && raw(' class="changed"')}><dt><code>${raw(breakable(v.name))}</code></dt><dd>${c && html`<s>${showValue(v, c.from)}</s> `}${showValue(v, sim.env[v.name] ?? v.init)}</dd></div>`;
  })}</dl>`}`;
}

function control(v: Variable, value: number): Markup {
  const name = html`<code>${raw(breakable(v.name))}</code>`;
  if (v.type === "bool")
    return html`<label class="switch"><span>${name}</span><input type="checkbox" role="switch" data-set="${v.name}" data-key="set ${v.name}"${value ? raw(" checked") : ""}><i aria-hidden="true"></i></label>`;
  const range = html`${v.min !== undefined && html` min="${v.min}"`}${v.max !== undefined && html` max="${v.max}"`}`;
  return html`<div class="stepper"><label for="set-${v.name}">${name}</label><span><button type="button" data-nudge="${v.name}" data-by="-1" data-key="down ${v.name}" aria-label="Lower ${v.name}"${value === v.min ? raw(" disabled") : ""}><svg viewBox="0 0 12 12" aria-hidden="true"><path d="M1 5h10v2H1z"/></svg></button><input type="number" inputmode="numeric" step="1" id="set-${v.name}" data-set="${v.name}" data-key="set ${v.name}" value="${value}"${range}><button type="button" data-nudge="${v.name}" data-by="1" data-key="up ${v.name}" aria-label="Raise ${v.name}"${value === v.max ? raw(" disabled") : ""}><svg viewBox="0 0 12 12" aria-hidden="true"><path d="M1 5h4V1h2v4h4v2H7v4H5V7H1z"/></svg></button></span></div>`;
}

// The run so far, written like a sung line: a note at the height of its state, words below.
export function scorePanel(sim: Sim): Markup {
  const m = sim.machine;
  const lanes = m.states.length;
  const lane = (id: string) => m.states.findIndex((s) => s.id === id) / Math.max(1, lanes - 1);
  const note = (id: string, over: Markup | string, under: string, back: number, cls = "", say = "") =>
    html`<li class="${cls}"><button type="button" data-rewind="${back}" data-key="rewind ${back} ${cls}" style="--lane:${lane(id).toFixed(3)}"><i></i><span class="over">${over}</span> <span class="under">${under}</span><span class="unseen">. ${say}</span></button></li>`;
  const opening = [...sim.opening.steps.map((s) => s.from), sim.opening.state].map((id, i) => note(id, i ? "then" : "start", labelOf(m, id), 0, i ? "auto" : "", "Back to the start"));
  const cells = sim.log.flatMap((e, k) => notes(sim, e).map((n) => note(n.state, n.over, labelOf(m, n.state), k + 1, n.cls, `Back to move ${k + 1}`)));
  return html`<ol class="score" style="--lanes:${lanes}">${opening}${cells}</ol>`;
}

function notes(sim: Sim, e: Entry): { state: string; over: Markup | string; cls: string }[] {
  const m = sim.machine;
  const move = "event" in e.move ? eventText(eventOf(m, e.move.event)?.label ?? e.move.event) : html`<code>${e.move.set} = ${e.move.value}</code>`;
  const isSet = "set" in e.move;
  const first = isSet ? [{ state: e.steps[0]?.from ?? e.state, over: move, cls: "set" }] : [];
  const steps = e.steps.map((s, i) => ({ state: s.to, over: i || isSet ? "then" : move, cls: i || isSet ? "auto" : "" }));
  const failed = e.error ? [{ state: e.state, over: e.error, cls: "failed" }] : [];
  return [...first, ...steps, ...failed];
}

// One sentence for screen readers and for the line under the score.
export function spoken(sim: Sim): string {
  const m = sim.machine;
  const e = sim.log.at(-1);
  if (!e) return `At the start: ${labelOf(m, sim.state)}.`;
  const what = "event" in e.move ? (eventOf(m, e.move.event)?.label ?? e.move.event) : `${e.move.set} set to ${e.move.value}`;
  const path = e.steps.map((s) => labelOf(m, s.to)).join(", then ");
  const values = e.changes.map((c) => `${c.name} ${c.from} to ${c.to}`).join(", ");
  return `Move ${sim.log.length}: ${what}. ${path ? `Now ${path}.` : `Still ${labelOf(m, sim.state)}.`}${values ? ` ${values}.` : ""}${e.error ? ` ${e.error}.` : ""}`;
}

export const moves = (n: number) => plural(n, "move");
