// The names each build exports, exactly as Windows looks them up, read from the
// table in src/main.zig, and what docs/API_STATUS.md says of each function.
import { readFileSync } from "node:fs";
import { join } from "node:path";
import type { Status, Table } from "./check.ts";
import { RELEASES } from "./data.ts";

/** The builds to compare with: the releases, and two that -Dmss-version takes though no sweep covers them. */
const UNSWEPT = [{ version: "6.0", encoded: 60 }, { version: "6.6", encoded: 66 }];
const BUILDS = [...RELEASES, ...UNSWEPT].sort((a, b) => a.encoded - b.encoded);

const REPO = join(import.meta.dir, "../..");

/** The /EXPORT: directives beside the table, with the versions of their conditions. */
export const DIRECTIVES: readonly (readonly [name: string, from: number, to: number])[] = [
  ["AIL_sprintf", 50, 999],
  ["AIL_debug_printf", 50, 80],
  ["AIL_mem_printf", 80, 999],
  ["AIL_startup", 40, 49],
  ["AIL_shutdown", 40, 49],
  ["AIL_get_preference", 40, 49],
  ["AIL_set_preference", 40, 49],
  ["@stream_background@0", 61, 61],
  ["stream_background", 65, 66],
];

function names(source: string, list: string): string[] {
  const body = new RegExp(`const ${list} = \\[_\\]\\[\\]const u8\\{(.*?)\\};`, "s").exec(source)?.[1];
  if (!body) throw new Error(`src/main.zig has no list ${list}`);
  return [...body.replace(/\/\/.*/g, "").matchAll(/"([^"]+)"/g)].map((m) => m[1] as string);
}

/** Bit i of a name's mask is set when BUILDS[i] exports it. */
export function exportMasks(source = readFileSync(join(REPO, "src/main.zig"), "utf8")): Record<string, number> {
  const never = new Set(names(source, "never_export"));
  const removed = names(source, "removed_at_80");
  const masks: Record<string, number> = {};
  const add = (name: string, from: number, to: number, plain = name): void => {
    BUILDS.forEach(({ encoded }, i) => {
      if (encoded < from || encoded > to || never.has(plain) || (encoded >= 80 && removed.some((part) => plain.includes(part)))) return;
      masks[name] = (masks[name] ?? 0) | (1 << i);
    });
  };
  for (const [, row = ""] of source.matchAll(/^\s*\.\{ (\.name = .*?) \},/gm)) {
    const number = (field: string, otherwise?: number): number => {
      const value = new RegExp(`\\.${field} = (\\d+)`).exec(row)?.[1] ?? otherwise;
      if (value === undefined) throw new Error(`src/main.zig: no ${field} in ${row}`);
      return Number(value);
    };
    const name = /\.name = "([^"]+)"/.exec(row)?.[1];
    if (!name) throw new Error(`src/main.zig: no name in ${row}`);
    const decorated = row.includes(".cdecl = true") ? name : `_${name}@${number("stack_size")}`;
    add(decorated, number("ver", 30), number("ver_max", 999), name);
  }
  for (const [name, from, to] of DIRECTIVES) add(name, from, to);
  return masks;
}

const MARKS: Record<string, Status> = { "🟡": "partial", "⚪": "stub" };

/** The functions that do less than the original, with the reason. */
export function limits(doc = readFileSync(join(REPO, "docs/API_STATUS.md"), "utf8")): Table["limits"] {
  const out: Table["limits"] = {};
  for (const [, cell = "", mark = "", note = ""] of doc.matchAll(/^\| (`.*?) \| (🟡|⚪)[^|]*\| ?(.*?) ?\|$/gmu))
    for (const [, name = ""] of cell.matchAll(/`(\w+)`/g)) out[name] = [MARKS[mark] as Status, note.replaceAll("`", "")];
  return out;
}

export const exportTable = (): Table => ({ builds: BUILDS.map((b) => b.version), unswept: UNSWEPT.map((b) => b.version), names: exportMasks(), limits: limits() });
