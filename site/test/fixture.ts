import { readFileSync } from "node:fs";
import { join } from "node:path";
import { type Machine, type Place, type Report, validateMachine } from "../atlas/schema.ts";
import { Sources } from "../atlas/sources.ts";

export const FIXTURES = join(import.meta.dir, "fixtures");
export const sources = new Sources(FIXTURES);
const text = readFileSync(join(FIXTURES, "data/digital/voice.json"), "utf8");

export const voice = (): Machine => JSON.parse(text) as Machine;

// The report for the voice fixture after `change` has broken something in it.
export function reportWith(change: (m: Machine) => unknown, place: Place = { id: "voice", subsystem: "digital" }): Report {
  const m = voice();
  change(m);
  return validateMachine(m, place, sources);
}
