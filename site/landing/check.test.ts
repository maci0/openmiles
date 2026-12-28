import { describe, expect, test } from "bun:test";
import { existsSync, readdirSync, readFileSync } from "node:fs";
import { join } from "node:path";
import { check, plain, type Row } from "./check.ts";
import { RELEASES } from "./data.ts";
import { EXAMPLE } from "./example.ts";
import { DIRECTIVES, exportTable } from "./exports.ts";
import { type Binary, NotReadable, readBinary } from "./pe.ts";
import { summary, verdict } from "./verdict.ts";

const REPO = join(import.meta.dir, "../..");
const table = exportTable();
const emitted = (build: string): string[] => Object.keys(table.names).filter((name) => ((table.names[name] as number) >> table.builds.indexOf(build)) & 1);

/** A small PE file: one section at RVA 0x1000 that lies at 0x200 in the file. */
function pe(options: { bits?: 32 | 64; exports?: string[]; imports?: Record<string, (string | number)[]>; version?: string }): ArrayBuffer {
  const { bits = 32, exports = [], imports = {}, version } = options;
  const buffer = new ArrayBuffer(0x20000);
  const view = new DataView(buffer);
  const bytes = new Uint8Array(buffer);
  let end = 0x200;
  const rva = (at: number): number => at - 0x200 + 0x1000;
  const room = (size: number): number => {
    const at = end;
    end = (end + size + 7) & ~7;
    return at;
  };
  const text = (value: string, before = 0): number => {
    const at = room(before + value.length + 1);
    bytes.set(new TextEncoder().encode(value), at + before);
    return at;
  };
  const u16 = (at: number, value: number): void => view.setUint16(at, value, true);
  const u32 = (at: number, value: number): void => view.setUint32(at, value, true);

  u16(0, 0x5a4d);
  u32(60, 0x80);
  u32(0x80, 0x4550);
  u16(0x86, 1);
  const optional = 0x98;
  const wide = bits === 64;
  const directories = optional + (wide ? 112 : 96);
  u16(0x94, directories + 128 - optional);
  u16(0x96, exports.length ? 0x2000 : 0);
  u16(optional, wide ? 0x20b : 0x10b);
  u32(directories - 4, 16);
  const section = directories + 128;
  u32(section + 8, 0x1f000);
  u32(section + 12, 0x1000);
  u32(section + 16, 0x1f000);
  u32(section + 20, 0x200);

  if (exports.length) {
    const at = room(40);
    const list = room(exports.length * 4);
    for (const [i, name] of exports.entries()) u32(list + i * 4, rva(text(name)));
    u32(at + 24, exports.length);
    u32(at + 32, rva(list));
    u32(directories, rva(at));
  }
  const modules = Object.entries(imports);
  if (modules.length) {
    const at = room((modules.length + 1) * 20);
    const step = wide ? 8 : 4;
    modules.forEach(([dll, names], i) => {
      const slots = room((names.length + 1) * step);
      names.forEach((name, k) => {
        if (typeof name === "string") u32(slots + k * step, rva(text(name, 2)));
        else {
          u32(slots + k * step, name);
          view.setUint8(slots + (k + 1) * step - 1, 0x80);
        }
      });
      u32(at + i * 20, rva(slots));
      u32(at + i * 20 + 12, rva(text(dll)));
    });
    u32(directories + 8, rva(at));
  }
  if (version) {
    const block = (key: string, value: string, children: number[][]): number[] => {
      const wideText = (s: string): number[] => [...`${s}\0`].flatMap((c) => [c.charCodeAt(0), 0]);
      const pad = (list: number[]): number[] => { while (list.length % 4) list.push(0); return list; };
      const out = pad([0, 0, value.length, 0, 1, 0, ...wideText(key)]);
      if (value) out.push(...wideText(value));
      for (const child of children) pad(out).push(...child);
      out[0] = out.length & 255;
      out[1] = out.length >> 8;
      return out;
    };
    const data = block("VS_VERSION_INFO", "", [block("StringFileInfo", "", [block("040904b0", "", [block("FileVersion", version, [])])])]);
    const root = room(24 * 3 + 16);
    for (let level = 0; level < 3; level++) {
      u16(root + level * 24 + 14, 1);
      u32(root + level * 24 + 16, level ? 1 : 16);
      u32(root + level * 24 + 20, level < 2 ? (0x80000000 | ((level + 1) * 24)) >>> 0 : 72);
    }
    const at = room(data.length);
    bytes.set(data, at);
    u32(root + 72, rva(at));
    u32(root + 76, data.length);
    u32(directories + 16, rva(root));
  }
  return buffer.slice(0, end + 16);
}

const states = (rows: readonly Row[], state: Row["state"]): string[] => rows.filter((row) => row.state === state).map((row) => row.name);
const judge = (file: Binary) => {
  const report = check(file, table);
  return { report, result: verdict(file, report, "9") };
};

describe("the reader", () => {
  test("finds exports, Miles imports and the version text, in both widths", () => {
    for (const bits of [32, 64] as const) {
      const file = readBinary(pe({ bits, exports: ["_AIL_startup@0", "Other"], imports: { "KERNEL32.dll": ["Sleep"], "MSS32.DLL": ["_AIL_shutdown@0", 7, "_AIL_serve@0"] }, version: "6.1c" }));
      expect(file).toMatchObject({ bits, dll: true, exports: ["_AIL_startup@0", "Other"], miles: { dll: "MSS32.DLL", names: ["_AIL_shutdown@0", "_AIL_serve@0"] }, version: "6.1c" });
    }
  });

  test("says why it cannot read a file", () => {
    expect(() => readBinary(new ArrayBuffer(0))).toThrow("not a Windows program");
    expect(() => readBinary(new TextEncoder().encode("# A readme\n".repeat(20)).buffer as ArrayBuffer)).toThrow("not a Windows program");
    const dos = pe({});
    new DataView(dos).setUint32(0x80, 0x454e, true);
    expect(() => readBinary(dos)).toThrow("16-bit");
  });

  test("a cut or damaged file ends in a reading or a plain refusal, soon", () => {
    const whole = pe({ exports: emitted("6.1"), imports: { "mss32.dll": ["_AIL_startup@0"] }, version: "6.1c" });
    const attempt = (buffer: ArrayBuffer): void => {
      try {
        const file = readBinary(buffer);
        check(file, table);
      } catch (error) {
        if (!(error instanceof NotReadable)) throw error;
      }
    };
    const started = performance.now();
    for (let size = 0; size < 0x400; size++) attempt(whole.slice(0, size));
    for (let size = 0x400; size < whole.byteLength; size += 97) attempt(whole.slice(0, size));
    let seed = 1;
    const random = (n: number): number => {
      seed = (Math.imul(seed, 1103515245) + 12345) >>> 0;
      return (seed >>> 8) % n;
    };
    for (let round = 0; round < 1500; round++) {
      const copy = whole.slice(0);
      const bytes = new Uint8Array(copy);
      // Headers and tables, where the offsets are.
      for (let k = 0; k <= random(4); k++) bytes[0x3c + random(0x700)] = [0, 0xff, 0x80, random(256)][random(4)] as number;
      attempt(copy);
    }
    expect(performance.now() - started).toBeLessThan(20_000);
  });
});

describe("the table", () => {
  test("covers every /EXPORT: directive in src/main.zig", () => {
    const source = readFileSync(join(REPO, "src/main.zig"), "utf8");
    const named = new Set([...source.matchAll(/\/EXPORT:([^=\s\\]+)=/g)].map((m) => m[1] as string).filter((name) => name !== "name"));
    expect([...named].sort()).toEqual([...new Set(DIRECTIVES.map(([name]) => name))].sort());
  });

  test("counts what the page counts", () => {
    for (const { version, encoded, exports } of RELEASES) {
      const extra = DIRECTIVES.filter(([, from, to]) => encoded >= from && encoded <= to).length;
      expect(emitted(version).length - extra).toBe(exports);
    }
  });

  test("knows what the status list says of a function", () => {
    expect(table.limits.AIL_lock?.[0]).toBe("stub");
    expect(table.limits.AIL_digital_CPU_percent?.[0]).toBe("partial");
    expect(table.limits.AIL_startup).toBeUndefined();
  });
});

describe("the verdict", () => {
  test("names compare without decoration only where it is decoration", () => {
    expect(["_AIL_init_sample@8", "@stream_background@0", "AIL_sprintf", "_plain"].map(plain)).toEqual(["AIL_init_sample", "stream_background", "AIL_sprintf", "_plain"]);
  });

  test("a DLL with the exports of a build gets that build", () => {
    for (const { version } of RELEASES) {
      const { report, result } = judge(readBinary(pe({ exports: emitted(version), version: `${version.includes(".") ? version : `${version}.0`}a` })));
      expect(report).toMatchObject({ kind: "miles", build: version });
      expect(states(report.rows, "missing")).toEqual([]);
      expect(result.offer).toBe(version === "9" ? "zip" : "build");
    }
  });

  test("the version a DLL states outranks the number of names", () => {
    const file = readBinary(pe({ exports: emitted("6.1"), version: "5.0r" }));
    expect(check(file, table).build).toBe("5");
    expect(check({ ...file, version: "6.0a" }, table).build).toBe("6.0");
    expect(check({ ...file, version: undefined }, table).build).toBe("6.1");
  });

  test("the example is a game for version 6.1 that the zip cannot start", () => {
    const { report, result } = judge(EXAMPLE.file);
    expect(report).toMatchObject({ kind: "game", build: "6.1" });
    expect(report.zipLacks).toBeGreaterThan(0);
    expect(result).toMatchObject({ good: true, offer: "build" });
    expect(summary(report)).toMatch(/^In version 6\.1: \d+ work, \d+ do nothing\.$/);
  });

  test("a game gets the zip when that has every name", () => {
    const { result } = judge(readBinary(pe({ imports: { "mss32.dll": ["_AIL_startup@0", "_AIL_shutdown@0"] } })));
    expect(result.offer).toBe("zip");
  });

  test("no offer for a missing name, a 64-bit file, or a file without Miles", () => {
    expect(judge(readBinary(pe({ imports: { "mss32.dll": ["_AIL_startup@0", "constructor"] } }))).result).toMatchObject({ good: false, offer: undefined });
    expect(judge(readBinary(pe({ bits: 64, imports: { "mss64.dll": ["AIL_startup"] } }))).result).toMatchObject({ title: "This one is 64-bit.", offer: undefined });
    expect(judge(readBinary(pe({ imports: { "KERNEL32.dll": ["Sleep"] } }))).report.kind).toBe("other");
  });
});

const REFERENCES = join(REPO, "references");
describe.skipIf(!existsSync(REFERENCES))("the reference DLLs", () => {
  test("each one the parity sweep names has every function in its build", () => {
    const files = readdirSync(REFERENCES, { recursive: true, encoding: "utf8" });
    for (const { version, reference } of RELEASES) {
      const path = files.find((name) => name.toLowerCase().endsWith(`/${reference}-mss32.dll`));
      if (!path) throw new Error(`no reference DLL ${reference}`);
      const report = check(readBinary(new Uint8Array(readFileSync(join(REFERENCES, path))).buffer), table);
      expect({ build: report.build, missing: states(report.rows, "missing") }).toEqual({ build: version, missing: [] });
    }
  });
});
