// Plays a machine exhaustively from its opening state, up to a limit, to find what no rule on
// the page of the file can show: steps that never run, values that leave their range.
import { constantsOf, parseAction, parseExpr } from "./expr.ts";
import { type Machine, type Variable, interestingValues } from "./schema.ts";
import { type Move, Sim } from "./sim.ts";

export type Survey = { complete: boolean; unseenStates: string[]; untaken: number[]; problems: string[] };

const WALKS = 150;
const STRIDE = 120;

function generator(seed: number): (below: number) => number {
  let state = seed + 1;
  return (below) => {
    state = Math.imul(state ^ (state >>> 15), 0x2c1b3c6d) + 0x297a2d39;
    return ((state ^ (state >>> 13)) >>> 0) % below;
  };
}

export function explore(m: Machine, limit = 6000): Survey {
  const constants = new Set<number>();
  for (const t of m.transitions) {
    if (t.guard !== undefined) for (const c of constantsOf(parseExpr(t.guard))) constants.add(c);
    for (const a of t.actions ?? []) for (const c of constantsOf(parseAction(a).value)) constants.add(c);
  }
  const moves: Move[] = [
    ...m.events.map((e) => ({ event: e.id })),
    ...m.variables.filter((v) => v.role === "input").flatMap((v) => choices(v, constants).map((value) => ({ set: v.name, value }))),
  ];
  const states = new Set<string>();
  const taken = new Set<number>();
  const problems = new Set<string>();
  const sim = new Sim(m);
  const look = (steps: { index: number; to: string }[], error?: string) => {
    states.add(sim.state);
    for (const s of steps) {
      taken.add(s.index);
      states.add(s.to);
    }
    if (error) problems.add(`${error} in ${sim.state}`);
    if (m.states.find((s) => s.id === sim.state)?.kind === "choice") problems.add(`choice state ${sim.state} has no way out with ${values(sim)}`);
    for (const v of m.variables) {
      const n = sim.env[v.name] as number;
      if (v.type === "bool" ? n !== 0 && n !== 1 : n < (v.min ?? n) || n > (v.max ?? n)) problems.add(`${v.name} becomes ${n}, outside its range, in ${sim.state}`);
    }
  };
  states.add(m.initial);
  look(sim.opening.steps, sim.opening.error);
  const seen = new Set([key(sim)]);
  const queue = [{ state: sim.state, env: { ...sim.env } }];
  let complete = true;
  for (let at = queue.shift(); at; at = queue.shift()) {
    for (const move of moves) {
      sim.reset();
      sim.state = at.state;
      sim.env = { ...at.env };
      const entry = sim.play(move);
      if (!entry) continue;
      look(entry.steps, entry.error);
      const k = key(sim);
      if (seen.has(k)) continue;
      if (seen.size >= limit) {
        complete = false;
        continue;
      }
      seen.add(k);
      queue.push({ state: sim.state, env: { ...sim.env } });
    }
  }
  // Too many situations to visit them all: long walks that prefer steps not yet taken reach
  // the ones that need patience. The seed is fixed, so the survey always finds the same.
  if (!complete) {
    const random = generator(m.transitions.length);
    for (let walk = 0; walk < WALKS && taken.size < m.transitions.length; walk++) {
      sim.reset();
      for (let n = 0; n < STRIDE; n++) {
        const fresh = sim.events().find((e) => e.ready >= 0 && !taken.has(e.ready));
        const entry = sim.play(fresh ? { event: fresh.id } : (moves[random(moves.length)] as Move));
        if (entry) look(entry.steps, entry.error);
      }
    }
  }
  return {
    complete,
    unseenStates: m.states.filter((s) => !states.has(s.id)).map((s) => s.id),
    untaken: m.transitions.flatMap((_, i) => (taken.has(i) ? [] : [i])),
    problems: [...problems].slice(0, 5),
  };
}

// The findings of a survey as messages for the author. What an incomplete survey missed may
// only be far away, so nothing is said about it.
export function surveyWarnings(m: Machine, limit?: number): string[] {
  const s = explore(m, limit);
  if (!s.complete) return s.problems;
  const steps = s.untaken.map((i) => {
    const t = m.transitions[i];
    return `running the machine, transitions[${i}] (${t?.from} -> ${t?.to}${t?.event ? ` on ${t.event}` : ""}) never runs`;
  });
  return [...s.problems, ...s.unseenStates.map((id) => `running the machine, state ${id} is never reached`), ...steps];
}

const values = (sim: Sim) => Object.entries(sim.env).map(([k, v]) => `${k} = ${v}`).join(", ");
const key = (sim: Sim) => `${sim.state} ${Object.values(sim.env).join(" ")}`;

// A handful of values per input: where it starts, its ends, and what the guards compare with.
function choices(v: Variable, constants: Set<number>): number[] {
  const all = interestingValues(v, constants);
  if (all.length <= 10) return all;
  const near = all.filter((n) => constants.has(n) || constants.has(n - 1));
  return [...new Set([v.init, all[0] as number, all.at(-1) as number, ...near])].slice(0, 14);
}
