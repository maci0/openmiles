// Compares a file with the builds: which of them has every name it needs.
import type { Binary } from "./pe.ts";

export type Status = "partial" | "stub";

export interface Table {
  /** The versions, oldest first. The release zip holds the last. */
  readonly builds: readonly string[];
  /** Builds no parity sweep covers. Between equals the others win. */
  readonly unswept: readonly string[];
  /** Exported name to a mask: bit i stands for builds[i]. */
  readonly names: Record<string, number>;
  /** Functions that do less than the original, and why. */
  readonly limits: Record<string, readonly [Status, string]>;
}

export interface Row {
  readonly name: string;
  readonly state: "missing" | Status | "works";
  readonly note: string;
}

export type Kind = "miles" | "game" | "other";

export interface Report {
  readonly kind: Kind;
  /** The build to use, unless the file has nothing to do with Miles. */
  readonly build: string | undefined;
  /** Every build with all the names, oldest first. */
  readonly complete: readonly string[];
  /** How many of the names the release zip lacks. */
  readonly zipLacks: number;
  /** The rows of the build above: what is missing first. */
  readonly rows: readonly Row[];
}

/** `_AIL_startup@0` to `AIL_startup`. */
export const plain = (name: string): string => name.replace(/^[_@](?=.*@\d+$)/, "").replace(/@\d+$/, "");

const ORDER: Record<Row["state"], number> = { missing: 0, stub: 1, partial: 2, works: 3 };
const has = (record: object, key: string): boolean => Object.hasOwn(record, key);

export function check(file: Binary, table: Table): Report {
  const miles = file.exports.filter((name) => /^(?:AIL|Miles)_?/.test(plain(name))).length > 20;
  const wanted = miles ? file.exports : (file.miles?.names ?? []);
  if (!wanted.length) return { kind: "other", build: undefined, complete: [], zipLacks: 0, rows: [] };

  // 64-bit names carry no decoration, so those compare without it.
  const key = file.bits === 64 ? plain : (name: string) => name;
  const masks = new Map<string, number>();
  for (const [name, mask] of Object.entries(table.names)) masks.set(key(name), (masks.get(key(name)) ?? 0) | mask);
  const names = [...new Set(wanted)];
  const missing = table.builds.map((_, i) => names.filter((name) => !((masks.get(name) ?? 0) & (1 << i))).length);
  const size = table.builds.map((_, i) => [...masks.values()].filter((mask) => mask & (1 << i)).length);

  // What the file states goes first: the same release, else the same major version. A game
  // states nothing of the kind, so it gets the zip where that has every name. Then the
  // fewest missing names, then a swept build, then the smallest.
  const zip = table.builds.length - 1;
  const distance = (i: number): number => {
    if (!miles) return i === zip && missing[i] === 0 ? 0 : 1;
    const version = table.builds[i] as string;
    const stated = /^(\d+)\.(\d+)/.exec(file.version ?? "");
    if (!stated) return 2;
    if (version === stated[0]) return 0;
    return version.split(".")[0] === stated[1] ? 1 : 2;
  };
  const unswept = (i: number): number => Number(table.unswept.includes(table.builds[i] as string));
  const order = table.builds.map((_, i) => i).sort((a, b) => distance(a) - distance(b) || (missing[a] as number) - (missing[b] as number) || unswept(a) - unswept(b) || (size[a] as number) - (size[b] as number));
  const best = order[0] as number;
  const rows = names.map((name): Row => {
    const short = plain(name);
    if (!((masks.get(name) ?? 0) & (1 << best))) return { name: short, state: "missing", note: "" };
    const limit = has(table.limits, short) ? table.limits[short] : undefined;
    return limit ? { name: short, state: limit[0], note: limit[1] } : { name: short, state: "works", note: "" };
  });
  rows.sort((a, b) => ORDER[a.state] - ORDER[b.state] || (a.name < b.name ? -1 : 1));
  return { kind: miles ? "miles" : "game", build: table.builds[best], complete: table.builds.filter((_, i) => missing[i] === 0), zipLacks: missing[zip] as number, rows };
}
