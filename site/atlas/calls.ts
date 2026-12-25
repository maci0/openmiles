// Which exported functions drive which machines, read from the event labels.
import type { Machine, MachineEvent } from "./schema.ts";

export type Use = { machine: Machine; event: MachineEvent; moves: { from: string; to: string }[] };
export type CallEntry = { name: string; family: string; uses: Use[] };

const EXPORT = /\b(?:AIL_\w+|Miles[A-Z]\w*|RIB_\w+|DLS[A-Z_]\w*|MSS[A-Z_]\w*|DllMain)\b/g;

const FAMILIES: [string, RegExp][] = [
  ["Miles events", /^Miles|event|soundbank|sound_bank/i],
  ["3D", /3D|listener|room|obstruction|occlusion/i],
  ["Streams", /stream/i],
  ["Music", /sequence|midi|xmidi|DLS|XMI|channel|beat|wave_synth/i],
  ["Samples", /sample/i],
  ["Drivers", /driver|digital|waveOut|startup|shutdown/i],
  ["Timers", /timer/i],
  ["Quick API", /quick/i],
  ["Redbook", /redbook/i],
  ["Input", /input/i],
  ["Providers and filters", /RIB|provider|filter/i],
];

const family = (name: string) => FAMILIES.find(([, pattern]) => pattern.test(name))?.[0] ?? "Everything else";

export function callEntries(machines: Machine[]): CallEntry[] {
  const byName = new Map<string, Use[]>();
  for (const machine of machines)
    for (const event of machine.events)
      for (const name of new Set(event.label.match(EXPORT) ?? [])) {
        const moves = new Map(machine.transitions.filter((t) => t.event === event.id).map((t) => [`${t.from} ${t.to}`, { from: t.from, to: t.to }]));
        byName.set(name, [...(byName.get(name) ?? []), { machine, event, moves: [...moves.values()] }]);
      }
  const order = [...FAMILIES.map(([f]) => f), "Everything else"];
  return [...byName]
    .map(([name, uses]) => ({ name, family: family(name), uses }))
    .sort((a, b) => order.indexOf(a.family) - order.indexOf(b.family) || (a.name.toLowerCase() < b.name.toLowerCase() ? -1 : 1));
}
