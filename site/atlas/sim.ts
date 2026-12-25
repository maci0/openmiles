// Runs one machine. Deterministic: of the transitions that match, the first in file order
// whose guard holds is taken, then automatic transitions follow until none applies.
import { type Clause, type Env, evaluate, explain, parseAction, parseExpr } from "./expr.ts";
import type { Machine, Transition } from "./schema.ts";

export type Step = { index: number; from: string; to: string };
export type Change = { name: string; from: number; to: number };
// What the reader did: fired an event or set an input.
export type Move = { event: string } | { set: string; value: number };
export type Entry = { move: Move; steps: Step[]; changes: Change[]; state: string; error?: string };
export type Blocked = { index: number; clauses: Clause[]; error?: string };
export type EventStatus = { id: string; ready: number; blocked: Blocked[] };

const MAX_AUTOMATIC = 64;
const MAX_MOVES = 500;

type Snapshot = { state: string; env: Env };

export class Sim {
  state: string;
  env: Env = {};
  log: Entry[] = [];
  opening: Entry;
  private past: Snapshot[] = [];

  constructor(readonly machine: Machine) {
    this.state = machine.initial;
    this.opening = this.reset();
  }

  reset(): Entry {
    this.state = this.machine.initial;
    this.env = Object.fromEntries(this.machine.variables.map((v) => [v.name, v.init]));
    this.log = [];
    this.past = [];
    this.opening = this.run({ event: "" }, []);
    return this.opening;
  }

  isFinal(state = this.state): boolean {
    return this.machine.states.find((s) => s.id === state)?.kind === "final";
  }

  leaves(t: Transition): boolean {
    return t.from === this.state || (t.from === "*" && !this.isFinal());
  }

  // Index of the transition that would be taken now, or -1.
  pick(event: string | undefined): number {
    return this.machine.transitions.findIndex((t) => t.event === event && this.leaves(t) && this.holds(t));
  }

  private holds(t: Transition): boolean {
    if (t.guard === undefined) return true;
    try {
      return evaluate(parseExpr(t.guard), this.env) !== 0;
    } catch {
      return false;
    }
  }

  // Every event the current state answers, with the reason where it does not run.
  events(): EventStatus[] {
    return this.machine.events.flatMap((e) => {
      const own = this.machine.transitions.flatMap((t, index) => (t.event === e.id && this.leaves(t) ? [{ t, index }] : []));
      if (!own.length) return [];
      const ready = this.pick(e.id);
      const blocked = own.flatMap(({ t, index }) => (t.guard !== undefined && !this.holds(t) ? [this.why(index)] : []));
      return [{ id: e.id, ready, blocked }];
    });
  }

  why(index: number): Blocked {
    const guard = this.machine.transitions[index]?.guard;
    if (guard === undefined) return { index, clauses: [] };
    try {
      evaluate(parseExpr(guard), this.env);
      return { index, clauses: explain(parseExpr(guard), this.env) };
    } catch (err) {
      return { index, clauses: explain(parseExpr(guard), this.env), error: (err as Error).message };
    }
  }

  fire(event: string): Entry | undefined {
    const index = this.pick(event);
    return index < 0 ? undefined : this.record({ event }, [index]);
  }

  set(name: string, value: number): Entry | undefined {
    const v = this.machine.variables.find((x) => x.name === name && x.role === "input");
    if (!v || !Number.isInteger(value)) return undefined;
    const low = v.type === "bool" ? 0 : (v.min ?? -0x7fffffff);
    const high = v.type === "bool" ? 1 : (v.max ?? 0x7fffffff);
    const next = Math.min(high, Math.max(low, value));
    if (next === this.env[name]) return undefined;
    return this.record({ set: name, value: next }, []);
  }

  play(move: Move): Entry | undefined {
    return "event" in move ? this.fire(move.event) : this.set(move.set, move.value);
  }

  private record(move: Move, first: number[]): Entry {
    this.past.push({ state: this.state, env: { ...this.env } });
    const entry = this.run(move, first);
    this.log.push(entry);
    // The oldest moves fall off a very long run; only stepping back that far is lost.
    if (this.log.length > MAX_MOVES) {
      this.log.shift();
      this.past.shift();
    }
    return entry;
  }

  private run(move: Move, first: number[]): Entry {
    const before = { ...this.env };
    const steps: Step[] = [];
    let error: string | undefined;
    try {
      if ("set" in move) this.env[move.set] = move.value;
      for (const index of first) steps.push(this.take(index));
      for (let n = 0; ; n++) {
        const index = this.pick(undefined);
        if (index < 0) break;
        if (n === MAX_AUTOMATIC) throw new Error(`stopped after ${MAX_AUTOMATIC} automatic steps`);
        steps.push(this.take(index));
      }
    } catch (err) {
      error = (err as Error).message;
    }
    const changes = Object.entries(this.env).flatMap(([name, to]) => (before[name] === to ? [] : [{ name, from: before[name] as number, to }]));
    return { move, steps, changes, state: this.state, ...(error ? { error } : {}) };
  }

  private take(index: number): Step {
    const t = this.machine.transitions[index] as Transition;
    for (const src of t.actions ?? []) {
      const a = parseAction(src);
      this.env[a.target] = evaluate(a.value, this.env);
    }
    const from = this.state;
    if (t.to !== "*") this.state = t.to;
    return { index, from, to: this.state };
  }

  canGoBack(): boolean {
    return this.past.length > 0;
  }

  // Undo moves until `length` of them remain.
  rewind(length = this.log.length - 1): boolean {
    const target = this.past[length];
    if (length < 0 || !target) return false;
    this.state = target.state;
    this.env = { ...target.env };
    this.past.length = length;
    this.log.length = length;
    return true;
  }
}

// A run as text for a link: events by id, inputs as name=value, joined by commas.
export function encodeRun(log: Entry[]): string {
  return log.map(({ move }) => ("event" in move ? move.event : `${move.set}=${move.value}`)).join(",");
}

export function decodeRun(text: string): Move[] {
  return text
    .split(",")
    .filter(Boolean)
    .slice(0, MAX_MOVES)
    .flatMap((part): Move[] => {
      const [name, value] = part.split("=") as [string, string | undefined];
      if (value === undefined) return [{ event: name }];
      return /^-?\d+$/.test(value) ? [{ set: name, value: Number(value) }] : [];
    });
}
