import { existsSync, readFileSync, readdirSync } from "node:fs";
import { basename, dirname, join, relative, resolve } from "node:path";
import { parseJson } from "./json.ts";
import { type Machine, type Report, validateAtlas, validateMachine } from "./schema.ts";
import { Sources } from "./sources.ts";

export const ROOT = resolve(import.meta.dir, "../..");
export const DATA = join(ROOT, "docs/statemachines/data");

export type FileReport = Report & { path: string; machine?: Machine };

export function dataFiles(dir: string): string[] {
  if (!existsSync(dir)) return [];
  return readdirSync(dir, { recursive: true, encoding: "utf8" })
    .filter((f) => f.endsWith(".json"))
    .sort()
    .map((f) => join(dir, f));
}

export function checkFile(path: string, sources: Sources): FileReport {
  const place = { id: basename(path, ".json"), subsystem: basename(dirname(path)) };
  let data: unknown;
  try {
    data = parseJson(readFileSync(path, "utf8"));
  } catch (err) {
    return { path, errors: [(err as Error).message], warnings: [] };
  }
  const report = validateMachine(data, place, sources);
  return { path, ...report, machine: report.errors.length ? undefined : (data as Machine) };
}

export type Atlas = { machines: Machine[]; sources: Sources };

// Every machine under a data directory, in subsystem and id order. A broken rule stops the build;
// `draft` drops what is broken or not written yet, for work on the site while data is arriving.
export function loadAtlas(dir: string, root = ROOT, draft = false): Atlas {
  const sources = new Sources(root);
  const reports = dataFiles(dir).map((f) => checkFile(f, sources));
  const machines = reports.flatMap((r) => (r.machine ? [r.machine] : []));
  const known = new Set(machines.map((m) => m.id));
  const problems = reports.flatMap((r) => r.errors.map((e) => `${relative(root, r.path)}: ${e}`));
  if (!problems.length || draft) problems.push(...validateAtlas(machines, known));
  if (!problems.length) return { machines, sources };
  const report = `${problems.length} problem(s) in the state machine data\n${problems.map((p) => `  ${p}`).join("\n")}`;
  if (!draft) throw new Error(report);
  console.warn(`draft: left out ${report}`);
  return { machines: machines.map((m) => ({ ...m, related: m.related?.filter((id) => known.has(id)) })), sources };
}
