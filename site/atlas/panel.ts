// The controls beside a diagram. The build writes them for the opening state and the browser
// writes them again after every move, from the same functions.
import { type Markup, breakable, html, prose, raw } from "./html.ts";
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
  return html`<p class="now-state"><b>${s.label}</b>${s.value && html` <code>${raw(breakable(s.value))}</code>`}</p><p>${prose(s.doc)}</p>`;
}

export function keysPanel(sim: Sim): Markup {
  const m = sim.machine;
  const all = sim.events();
  const ready = all.filter((e) => e.ready >= 0);
  const stuck = all.filter((e) => e.ready < 0);
  const idle = m.events.filter((e) => !all.some((a) => a.id === e.id));
  const over = sim.isFinal();
  return html`${ready.length > 0 && html`<ol class="keys">${ready.map((e, i) => key(sim, e, i + 1))}</ol>`}${over && html`<p>The run ends here. Reset starts it again.</p>`}${!over && !ready.length && html`<p>No event can happen with these values. Change an input or step back.</p>`}${stuck.length > 0 && html`<ul class="stuck">${stuck.map((e) => blockedKey(sim, e))}</ul>`}${idle.length > 0 && html`<p class="idle">No effect in this state: ${idle.map((e, i) => html`${i > 0 && ", "}${eventText(e.label)}`)}.</p>`}`;
}

function key(sim: Sim, e: EventStatus, n: number): Markup {
  const event = eventOf(sim.machine, e.id);
  const t = sim.machine.transitions[e.ready];
  const to = !t || t.to === "*" || t.to === sim.state ? "stays here" : `to ${labelOf(sim.machine, t.to)}`;
  return html`<li><button type="button" class="win2k-button" data-fire="${e.id}" data-key="fire ${e.id}"${event?.doc && html` data-tooltip="${event.doc}"`}><kbd class="win2k-kbd">${n < 10 ? n : n === 10 ? 0 : ""}</kbd><span>${eventText(event?.label ?? e.id)} <small>${to}</small></span></button></li>`;
}

function blockedKey(sim: Sim, e: EventStatus): Markup {
  const event = eventOf(sim.machine, e.id);
  return html`<li><p>${eventText(event?.label ?? e.id)} is blocked.</p>${e.blocked.map((b) => why(sim.machine, b))}</li>`;
}

// The parts of a guard, each with its verdict and the values behind it.
export function why(m: Machine, b: Blocked): Markup {
  const t = m.transitions[b.index];
  const target = !t || t.to === "*" || t.to === t.from ? "" : ` to reach ${labelOf(m, t.to)}`;
  return html`<div class="why"><p>Needs${target}:</p><ul>${b.clauses.map((c) => html`<li class="${c.holds ? "yes" : "no"}"><code>${raw(breakable(c.text))}</code>${c.holds ? ", which holds" : c.values.length ? `, but ${c.values.join(" and ")}` : ", which never holds"}</li>`)}</ul>${b.error && html`<p>${b.error}</p>`}</div>`;
}

export function valuesPanel(sim: Sim): Markup {
  const m = sim.machine;
  const inputs = m.variables.filter((v) => v.role === "input");
  const rest = m.variables.filter((v) => v.role !== "input");
  const changes = sim.log.at(-1)?.changes ?? [];
  return html`${inputs.length > 0 && html`<fieldset class="win2k-groupbox"><legend>Inputs</legend><ul class="inputs">${inputs.map((v) => html`<li>${control(v, sim.env[v.name] ?? v.init)}</li>`)}</ul></fieldset>`}${rest.length > 0 && html`<fieldset class="win2k-groupbox"><legend>Variables</legend><dl class="win2k-sunken readouts">${rest.map((v) => {
    const c = changes.find((x) => x.name === v.name);
    return html`<div data-tooltip="${v.doc}"${c && raw(' class="changed"')}><dt><code>${raw(breakable(v.name))}</code></dt><dd>${c && html`<s>${showValue(v, c.from)}</s> `}${showValue(v, sim.env[v.name] ?? v.init)}</dd></div>`;
  })}</dl></fieldset>`}`;
}

function control(v: Variable, value: number): Markup {
  const name = html`<code>${raw(breakable(v.name))}</code>`;
  if (v.type === "bool") return html`<label class="win2k-label" data-tooltip="${v.doc}"><input type="checkbox" class="win2k-checkbox" data-set="${v.name}" data-key="set ${v.name}"${value ? raw(" checked") : ""}>${name}</label>`;
  const range = html`${v.min !== undefined && html` min="${v.min}"`}${v.max !== undefined && html` max="${v.max}"`}`;
  const nudge = (by: number, word: string, kind: string, stop: number | undefined) =>
    html`<button type="button" class="win2k-spin-${kind}" data-nudge="${v.name}" data-by="${by}" data-key="${word} ${v.name}" aria-label="${word} ${v.name}"${value === stop ? raw(" disabled") : ""}></button>`;
  return html`<div class="spin" data-tooltip="${v.doc}"><label for="set-${v.name}">${name}</label><span class="win2k-spinner"><input class="win2k-edit" type="number" inputmode="numeric" step="1" id="set-${v.name}" data-set="${v.name}" data-key="set ${v.name}" value="${value}"${range}>${nudge(1, "Raise", "up", v.max)}${nudge(-1, "Lower", "down", v.min)}</span></div>`;
}

// The run so far, one line for each move. A line takes the run back to that move.
export function logPanel(sim: Sim): Markup {
  const m = sim.machine;
  const row = (n: number, move: Markup | string, path: string[], rest: string) =>
    html`<li><button type="button" class="win2k-listbox-item" data-rewind="${n}" data-key="rewind ${n}"${n === sim.log.length && raw(' aria-current="step"')}><span class="unseen">Back to move </span><span class="n">${n}</span> <span>${move}</span> <span>${path.join(", then ")}</span> <span>${rest}</span></button></li>`;
  const { steps, state } = sim.opening;
  return html`<ol>${row(0, "Start", [...steps.map((s) => s.from), state].map((id) => labelOf(m, id)), "")}${sim.log.map((e, k) => row(k + 1, moveText(m, e), pathOf(m, e), [...changesOf(e), ...(e.error ? [e.error] : [])].join(", ")))}</ol>`;
}

const moveText = (m: Machine, e: Entry): Markup => ("event" in e.move ? eventText(eventOf(m, e.move.event)?.label ?? e.move.event) : html`<code>${e.move.set} = ${e.move.value}</code>`);
const pathOf = (m: Machine, e: Entry) => (e.steps.length ? e.steps.map((s) => labelOf(m, s.to)) : [labelOf(m, e.state)]);
const changesOf = (e: Entry) => e.changes.map((c) => `${c.name} ${c.from} to ${c.to}`);

// The status bar, which screen readers announce.
export function spoken(sim: Sim): string {
  const m = sim.machine;
  const e = sim.log.at(-1);
  if (!e) return `At the start: ${labelOf(m, sim.state)}.`;
  const what = "event" in e.move ? (eventOf(m, e.move.event)?.label ?? e.move.event) : `${e.move.set} set to ${e.move.value}`;
  const values = changesOf(e).join(", ");
  return `Move ${sim.log.length}: ${what}. ${e.steps.length ? `Now ${pathOf(m, e).join(", then ")}.` : `Still ${labelOf(m, sim.state)}.`}${values ? ` ${values}.` : ""}${e.error ? ` ${e.error}.` : ""}`;
}
