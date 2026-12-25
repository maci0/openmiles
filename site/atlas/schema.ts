// The rules of docs/statemachines/AUTHORING.md, checked one machine at a time.
import { type Expr, constantsOf, evaluate, parseAction, parseExpr, variablesOf } from "./expr.ts";
import type { Sources } from "./sources.ts";

export type Variable = {
  name: string;
  role: "input" | "internal" | "output";
  type: "int" | "bool";
  init: number;
  min?: number;
  max?: number;
  doc: string;
};
export type MachineEvent = { id: string; label: string; doc: string };
export type State = { id: string; label: string; value?: string; doc: string; kind?: "normal" | "choice" | "final" };
export type Transition = {
  from: string;
  to: string;
  event?: string;
  guard?: string;
  actions?: string[];
  calls?: string[];
  doc: string;
  src: { file: string; at: string };
};
export type Machine = {
  id: string;
  title: string;
  subsystem: string;
  kind: "lifecycle" | "dispatcher" | "sequence" | "protocol";
  summary: string;
  since?: string;
  sources: { file: string; symbol: string }[];
  variables: Variable[];
  events: MachineEvent[];
  initial: string;
  states: State[];
  transitions: Transition[];
  related?: string[];
  notes?: string[];
  findings?: string[];
};

export const KINDS = ["lifecycle", "dispatcher", "sequence", "protocol"];
const ROLES = ["input", "internal", "output"];
const STATE_KINDS = ["normal", "choice", "final"];
// Every value build.zig accepts for -Dmss-version, oldest first.
export const VERSIONS = ["3", "4", "5", "6", "6.0", "6.1", "6.5", "6.6", "7", "8", "9"];

const ID = /^[a-z0-9]+(-[a-z0-9]+)*$/;
const LOCAL_ID = /^[A-Za-z0-9]+([-_][A-Za-z0-9]+)*$/;
const NAME = /^[A-Za-z_][A-Za-z0-9_]*$/;
const MAX_CASES = 200_000;

export type Report = { errors: string[]; warnings: string[] };
export type Place = { id: string; subsystem: string };

type Obj = Record<string, unknown>;
const isObj = (v: unknown): v is Obj => typeof v === "object" && v !== null && !Array.isArray(v);
const quote = (v: unknown) => (v === undefined ? "nothing" : JSON.stringify(v));

// Reads one kind of field after another and collects what is wrong with each.
class Fields {
  constructor(
    readonly obj: Obj,
    readonly at: string,
    readonly errors: string[],
  ) {}
  private say(message: string): void {
    this.errors.push(this.at ? `${this.at}: ${message}` : message);
  }
  only(...allowed: string[]): void {
    for (const key of Object.keys(this.obj)) if (!allowed.includes(key)) this.say(`unknown field "${key}" (allowed: ${allowed.join(", ")})`);
  }
  text(key: string): void {
    const v = this.obj[key];
    if (typeof v !== "string" || !v.trim()) this.say(`"${key}" must be a non-empty string, found ${quote(v)}`);
    else if (v.includes("\u2014")) this.say(`"${key}" contains an em dash`);
  }
  optionalText(key: string): void {
    if (this.obj[key] !== undefined) this.text(key);
  }
  match(key: string, pattern: RegExp, wanted: string): void {
    const v = this.obj[key];
    if (typeof v !== "string" || !pattern.test(v)) this.say(`"${key}" must be ${wanted}, found ${quote(v)}`);
  }
  oneOf(key: string, values: readonly string[], optional = false): void {
    const v = this.obj[key];
    if (optional && v === undefined) return;
    if (typeof v !== "string" || !values.includes(v)) this.say(`"${key}" must be one of ${values.join(", ")}, found ${quote(v)}`);
  }
  sentence(key: string, value: unknown = this.obj[key]): void {
    const problem = sentenceProblem(value);
    if (problem) this.say(`"${key}" must be a sentence: ${problem}, found ${quote(value)}`);
  }
  strings(key: string, sentences = false): void {
    const v = this.obj[key];
    if (v === undefined) return;
    if (!Array.isArray(v)) {
      this.say(`"${key}" must be a list of strings`);
      return;
    }
    v.forEach((item, i) => {
      if (typeof item !== "string" || !item.trim()) this.say(`"${key}[${i}]" must be a non-empty string`);
      else if (sentences) this.sentence(`${key}[${i}]`, item);
    });
  }
  list(key: string, min: number): Obj[] {
    const v = this.obj[key];
    if (!Array.isArray(v)) {
      this.say(`"${key}" must be a list, found ${quote(v)}`);
      return [];
    }
    if (v.length < min) this.say(`"${key}" needs at least ${min} ${min === 1 ? "entry" : "entries"}, found ${v.length}`);
    const out: Obj[] = [];
    v.forEach((item, i) => {
      if (isObj(item)) out.push(item);
      else this.say(`"${key}[${i}]" must be an object`);
    });
    return out;
  }
}

function sentenceProblem(v: unknown): string | undefined {
  if (typeof v !== "string" || !v.trim()) return "it is missing";
  if (v.includes("\u2014")) return "it contains an em dash";
  if (v !== v.trim()) return "it has leading or trailing space";
  if (v.split(/\s+/).length < 3) return "it needs at least three words";
  if (!/[.?][)"'`]?$/.test(v)) return "it must end with a full stop";
  const first = v.split(/\s+/)[0] as string;
  // A sentence may open with an identifier from the code, which keeps its case.
  if (/^[a-z]+$/.test(first) && !/^(is|loops)$/.test(first) && !identifierLike(v)) return "it must start with a capital letter";
  return undefined;
}

const identifierLike = (v: string) => /^[a-z]+ (is|are|was|has|holds|counts|says|marks|means|becomes|stays|returns|only|never)\b/.test(v);

export function validateMachine(data: unknown, place: Place, sources: Sources): Report {
  const errors: string[] = [];
  const warnings: string[] = [];
  if (!isObj(data)) return { errors: ["the file must hold one JSON object"], warnings };

  const top = new Fields(data, "", errors);
  top.only("id", "title", "subsystem", "kind", "summary", "since", "sources", "variables", "events", "initial", "states", "transitions", "related", "notes", "findings");
  top.match("id", ID, "kebab-case");
  if (typeof data.id === "string" && data.id !== place.id) errors.push(`"id" is ${quote(data.id)} but the file is named ${place.id}.json`);
  top.text("title");
  top.match("subsystem", ID, "kebab-case");
  if (typeof data.subsystem === "string" && data.subsystem !== place.subsystem) errors.push(`"subsystem" is ${quote(data.subsystem)} but the directory is ${place.subsystem}/`);
  top.oneOf("kind", KINDS);
  top.sentence("summary");
  top.oneOf("since", VERSIONS, true);
  top.strings("related");
  top.strings("notes", true);
  top.strings("findings", true);

  for (const [i, s] of top.list("sources", 1).entries()) {
    const at = `sources[${i}]`;
    const f = new Fields(s, at, errors);
    f.only("file", "symbol");
    f.text("file");
    f.text("symbol");
    if (typeof s.file === "string" && typeof s.symbol === "string") {
      const found = sources.symbol(s.file, s.symbol);
      if ("error" in found) errors.push(`${at}: ${found.error}`);
    }
  }

  const variables = new Set<string>();
  for (const [i, v] of top.list("variables", 0).entries()) {
    const at = `variables[${i}]${typeof v.name === "string" ? ` ${v.name}` : ""}`;
    const f = new Fields(v, at, errors);
    f.only("name", "role", "type", "init", "min", "max", "doc");
    f.match("name", NAME, "a name of letters, digits and _");
    f.oneOf("role", ROLES);
    f.oneOf("type", ["int", "bool"]);
    f.sentence("doc");
    for (const key of ["init", "min", "max"]) {
      if (key !== "init" && v[key] === undefined) continue;
      if (!Number.isInteger(v[key]) || Math.abs(v[key] as number) > 0x7fffffff) errors.push(`${at}: "${key}" must be a 32-bit integer, found ${quote(v[key])}`);
    }
    if (v.type === "bool" && v.init !== 0 && v.init !== 1) errors.push(`${at}: a bool starts at 0 or 1, found ${quote(v.init)}`);
    const { init, min, max } = v as { init: number; min?: number; max?: number };
    if (min !== undefined && max !== undefined && min > max) errors.push(`${at}: "min" ${min} is above "max" ${max}`);
    else if ((min !== undefined && init < min) || (max !== undefined && init > max)) errors.push(`${at}: "init" ${init} is outside ${min ?? "-inf"}..${max ?? "inf"}`);
    if (typeof v.name !== "string") continue;
    if (v.name === "true" || v.name === "false") errors.push(`${at}: ${v.name} is a reserved word`);
    if (variables.has(v.name)) errors.push(`${at}: declared twice`);
    variables.add(v.name);
  }

  const events = new Set<string>();
  for (const [i, ev] of top.list("events", 0).entries()) {
    const at = `events[${i}]${typeof ev.id === "string" ? ` ${ev.id}` : ""}`;
    const f = new Fields(ev, at, errors);
    f.only("id", "label", "doc");
    f.match("id", LOCAL_ID, "letters and digits joined by - or _");
    f.text("label");
    f.sentence("doc");
    if (typeof ev.id !== "string") continue;
    if (events.has(ev.id)) errors.push(`${at}: declared twice`);
    events.add(ev.id);
  }

  const states = new Map<string, Obj>();
  for (const [i, s] of top.list("states", 2).entries()) {
    const at = `states[${i}]${typeof s.id === "string" ? ` ${s.id}` : ""}`;
    const f = new Fields(s, at, errors);
    f.only("id", "label", "value", "doc", "kind");
    f.match("id", LOCAL_ID, "letters and digits joined by - or _");
    f.text("label");
    f.optionalText("value");
    f.sentence("doc");
    f.oneOf("kind", STATE_KINDS, true);
    if (typeof s.id !== "string") continue;
    if (states.has(s.id)) errors.push(`${at}: declared twice`);
    states.set(s.id, s);
  }
  if (typeof data.initial !== "string" || !states.has(data.initial)) errors.push(`"initial" must name a state, found ${quote(data.initial)}`);

  const used = new Set<string>();
  const transitions = top.list("transitions", 1);
  const guards: (Expr | undefined)[] = [];
  for (const [i, t] of transitions.entries()) {
    const at = describe(t, i);
    const f = new Fields(t, at, errors);
    f.only("from", "to", "event", "guard", "actions", "calls", "doc", "src");
    f.sentence("doc");
    f.strings("actions");
    f.strings("calls");
    if (t.from !== "*" && !states.has(t.from as string)) errors.push(`${at}: "from" names no state: ${quote(t.from)}`);
    if (t.to === "*" && t.from !== "*") errors.push(`${at}: "to": "*" is only allowed with "from": "*"`);
    else if (t.to !== "*" && !states.has(t.to as string)) errors.push(`${at}: "to" names no state: ${quote(t.to)}`);
    if (states.get(t.from as string)?.kind === "final") errors.push(`${at}: leaves the final state ${t.from}`);
    if (t.event === undefined) {
      if (t.from === "*") errors.push(`${at}: a "*" transition needs an event`);
    } else if (typeof t.event !== "string" || !events.has(t.event)) errors.push(`${at}: "event" is not declared: ${quote(t.event)}`);
    else used.add(t.event);
    if (t.guard !== undefined) {
      f.text("guard");
      if (typeof t.guard === "string") guards[i] = checkedGuard(t.guard, at, variables, errors);
    }
    if (Array.isArray(t.actions)) for (const a of t.actions) if (typeof a === "string") checkAction(a, at, variables, errors);
    if (!isObj(t.src)) errors.push(`${at}: "src" must be { "file", "at" }, found ${quote(t.src)}`);
    else {
      const src = new Fields(t.src, `${at} src`, errors);
      src.only("file", "at");
      src.text("file");
      if (typeof t.src.at !== "string" || !t.src.at.trim()) errors.push(`${at} src: "at" must be source text, found ${quote(t.src.at)}`);
      else if (typeof t.src.file === "string") {
        const found = sources.cite(t.src.file, t.src.at);
        if ("error" in found) errors.push(`${at} src: ${found.error}`);
      }
    }
  }
  for (const id of events) if (!used.has(id)) errors.push(`event ${id} is never used by a transition`);
  if (errors.length) return { errors, warnings };

  const m = data as unknown as Machine;
  errors.push(...choiceProblems(m, guards), ...reachabilityProblems(m));
  warnings.push(...shadowed(m));
  if (new Set(m.related).size !== (m.related ?? []).length) errors.push(`"related" lists a machine twice`);
  if (m.related?.includes(m.id)) errors.push(`"related" lists the machine itself`);
  return { errors, warnings };
}

function describe(t: Obj, i: number): string {
  const on = typeof t.event === "string" ? ` on ${t.event}` : "";
  return `transitions[${i}] (${t.from} -> ${t.to}${on})`;
}

function checkedGuard(src: string, at: string, variables: Set<string>, errors: string[]): Expr | undefined {
  try {
    const e = parseExpr(src);
    const unknown = [...variablesOf(e)].filter((v) => !variables.has(v));
    for (const v of unknown) errors.push(`${at}: guard uses the undeclared variable ${v}`);
    return unknown.length ? undefined : e;
  } catch (err) {
    errors.push(`${at}: guard: ${(err as Error).message}`);
    return undefined;
  }
}

function checkAction(src: string, at: string, variables: Set<string>, errors: string[]): void {
  try {
    const a = parseAction(src);
    if (!variables.has(a.target)) errors.push(`${at}: action assigns the undeclared variable ${a.target}`);
    for (const v of variablesOf(a.value)) if (!variables.has(v)) errors.push(`${at}: action uses the undeclared variable ${v}`);
  } catch (err) {
    errors.push(`${at}: action: ${(err as Error).message}`);
  }
}

// The values that can change the outcome of comparisons: the range ends, the start value
// and every constant with its neighbours.
export function interestingValues(v: Variable, constants: Iterable<number>): number[] {
  if (v.type === "bool") return [0, 1];
  const lo = v.min ?? -0x7fffffff;
  const hi = v.max ?? 0x7fffffff;
  if (hi - lo <= 64) return Array.from({ length: hi - lo + 1 }, (_, i) => lo + i);
  const out = new Set([v.init]);
  if (v.min !== undefined) out.add(v.min);
  if (v.max !== undefined) out.add(v.max);
  for (const c of constants) for (const n of [c - 1, c, c + 1]) if (n >= lo && n <= hi) out.add(n);
  return [...out].sort((a, b) => a - b);
}

function choiceProblems(m: Machine, guards: (Expr | undefined)[]): string[] {
  const out: string[] = [];
  for (const s of m.states) {
    if (s.kind !== "choice") continue;
    const exits = m.transitions.map((t, i) => ({ t, i })).filter(({ t }) => t.from === s.id);
    const withEvent = exits.find(({ t }) => t.event !== undefined);
    if (!exits.length) out.push(`choice state ${s.id} has no exits`);
    else if (withEvent) out.push(`choice state ${s.id} has an exit with an event: ${describe(withEvent.t, withEvent.i)}`);
    else if (exits.every(({ t }) => t.guard !== undefined)) {
      const gap = uncovered(m, exits.map(({ i }) => guards[i] as Expr));
      if (gap) out.push(`choice state ${s.id}: no exit guard holds when ${gap}. Widen a guard, drop the last one, or declare "min" and "max" for a value that cannot occur`);
    }
  }
  return out;
}

function uncovered(m: Machine, guards: Expr[]): string | undefined {
  const constants = new Set(guards.flatMap((g) => [...constantsOf(g)]));
  const names = new Set(guards.flatMap((g) => [...variablesOf(g)]));
  const vars = m.variables.filter((v) => names.has(v.name));
  const domains = vars.map((v) => interestingValues(v, constants));
  const total = domains.reduce((n, d) => n * d.length, 1);
  const step = Math.max(1, Math.ceil(total / MAX_CASES));
  for (let n = 0; n < total; n += step) {
    const env: Record<string, number> = {};
    let rest = n;
    vars.forEach((v, i) => {
      const domain = domains[i] as number[];
      env[v.name] = domain[rest % domain.length] as number;
      rest = Math.floor(rest / domain.length);
    });
    if (!guards.some((g) => holds(g, env))) return vars.map((v) => `${v.name} = ${env[v.name]}`).join(", ") || "every guard is false";
  }
  return undefined;
}

function holds(g: Expr, env: Record<string, number>): boolean {
  try {
    return evaluate(g, env) !== 0;
  } catch {
    return false;
  }
}

function reachabilityProblems(m: Machine): string[] {
  const final = new Set(m.states.filter((s) => s.kind === "final").map((s) => s.id));
  const seen = new Set([m.initial]);
  const queue = [m.initial];
  for (let cur = queue.pop(); cur !== undefined; cur = queue.pop()) {
    for (const t of m.transitions) {
      if (t.to === "*" || seen.has(t.to)) continue;
      if (t.from !== cur && (t.from !== "*" || final.has(cur))) continue;
      seen.add(t.to);
      queue.push(t.to);
    }
  }
  return m.states.filter((s) => !seen.has(s.id)).map((s) => `state ${s.id} is unreachable from ${m.initial}`);
}

// The simulator takes the first transition in file order whose guard holds.
function shadowed(m: Machine): string[] {
  const out: string[] = [];
  m.transitions.forEach((t, i) => {
    const earlier = m.transitions.slice(0, i).findIndex((o) => o.event === t.event && o.guard === undefined && (o.from === t.from || o.from === "*"));
    if (earlier >= 0) out.push(`${describe(t as unknown as Obj, i)} can never run: ${describe(m.transitions[earlier] as unknown as Obj, earlier)} comes first and has no guard`);
  });
  return out;
}

// Rules that need every machine at once.
export function validateAtlas(machines: { id: string; related?: string[] }[], known: Set<string>): string[] {
  const out: string[] = [];
  const seen = new Set<string>();
  for (const m of machines) {
    if (seen.has(m.id)) out.push(`${m.id}: the id is used by two files`);
    seen.add(m.id);
    for (const r of m.related ?? []) if (!known.has(r)) out.push(`${m.id}: "related" names no machine: ${r}`);
  }
  return out;
}
