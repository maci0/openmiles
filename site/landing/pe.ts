// Reads what a Windows program or DLL says about itself: its exports, what it
// imports from Miles, and its version text. The file comes from a stranger's
// disk, so every offset is checked and every list has an end.

export interface Binary {
  readonly bits: 32 | 64;
  readonly dll: boolean;
  /** Names as stored, decoration included. */
  readonly exports: readonly string[];
  /** The Miles DLL it links to, as spelled in the file, and the names it wants from it. */
  readonly miles: { readonly dll: string; readonly names: readonly string[] } | undefined;
  /** FileVersion as text. The number beside it says 3.0 in many Miles releases. */
  readonly version: string | undefined;
  readonly product: string | undefined;
}

const MOST_NAMES = 20_000;
const MOST_MODULES = 1_000;
const MILES = /^mss(?:32|64)\.dll$/i;

/** Why a file cannot be read, in words for the page. */
export class NotReadable extends Error {}

export function readBinary(buffer: ArrayBuffer): Binary {
  try {
    return read(new DataView(buffer));
  } catch (error) {
    if (error instanceof RangeError) throw new NotReadable("The file ends too early. It may be damaged.");
    throw error;
  }
}

function read(view: DataView): Binary {
  const u16 = (at: number): number => view.getUint16(at, true);
  const u32 = (at: number): number => view.getUint32(at, true);
  const text = (at: number): string => {
    let out = "";
    for (let i = at; out.length < 512; i++) {
      const c = view.getUint8(i);
      if (c === 0) return out;
      out += String.fromCharCode(c);
    }
    return out;
  };

  if (view.byteLength < 64 || u16(0) !== 0x5a4d) throw new NotReadable("This is not a Windows program or DLL.");
  const pe = u32(60);
  if (pe + 24 > view.byteLength || u32(pe) !== 0x4550) throw new NotReadable("This is a DOS or 16-bit Windows file. OpenMiles replaces the 32-bit DLL only.");
  const sectionCount = u16(pe + 6);
  const optional = pe + 24;
  const wide = u16(optional) === 0x20b;
  const directories = optional + (wide ? 112 : 96);
  const directoryCount = u32(directories - 4);
  const directory = (i: number): number => (i < directoryCount ? u32(directories + i * 8) : 0);

  const firstSection = optional + u16(pe + 20);
  const sections = Array.from({ length: sectionCount }, (_, i) => {
    const at = firstSection + i * 40;
    return { rva: u32(at + 12), size: Math.max(u32(at + 8), u32(at + 16)), raw: u32(at + 20) };
  });
  const offset = (rva: number): number => {
    const section = sections.find((s) => rva >= s.rva && rva < s.rva + s.size);
    if (!section) throw new RangeError("address outside every section");
    return rva - section.rva + section.raw;
  };

  const exports: string[] = [];
  if (directory(0)) {
    const table = offset(directory(0));
    const count = u32(table + 24);
    if (count > MOST_NAMES) throw new NotReadable("The list of exports makes no sense. The file may be packed or damaged.");
    if (count) {
      const list = offset(u32(table + 32));
      for (let i = 0; i < count; i++) exports.push(text(offset(u32(list + i * 4))));
    }
  }

  let miles: Binary["miles"];
  if (directory(1)) {
    const table = offset(directory(1));
    for (let i = 0; i < MOST_MODULES; i++) {
      const at = table + i * 20;
      const nameAt = u32(at + 12);
      if (!nameAt) break;
      const dll = text(offset(nameAt));
      if (!MILES.test(dll)) continue;
      const step = wide ? 8 : 4;
      const names: string[] = [];
      for (let slot = offset(u32(at) || u32(at + 16)); names.length < MOST_NAMES; slot += step) {
        const low = u32(slot);
        const high = wide ? u32(slot + 4) : low;
        if (!low && !high) break;
        if (high >>> 31) continue; // By number, not by name.
        names.push(text(offset(low) + 2));
      }
      miles = { dll, names };
      break;
    }
  }

  const strings = versionStrings(view, directory(2) ? offset(directory(2)) : 0, offset);
  return {
    bits: wide ? 64 : 32,
    dll: (u16(pe + 22) & 0x2000) !== 0,
    exports,
    miles,
    version: strings.get("FileVersion"),
    product: strings.get("FileDescription") ?? strings.get("ProductName"),
  };
}

/** The strings of the first version resource. A file without one, or with a broken one, has none. */
function versionStrings(view: DataView, root: number, offset: (rva: number) => number): Map<string, string> {
  const out = new Map<string, string>();
  if (!root) return out;
  const u16 = (at: number): number => view.getUint16(at, true);
  const u32 = (at: number): number => view.getUint32(at, true);
  try {
    // Three levels: type 16 (version), then the first name and the first language.
    let at = root;
    for (let level = 0; level < 3; level++) {
      const count = u16(at + 12) + u16(at + 14);
      let next = 0;
      for (let i = 0; i < Math.min(count, 4096); i++) {
        const entry = at + 16 + i * 8;
        if (level > 0 || u32(entry) === 16) {
          next = u32(entry + 4);
          break;
        }
      }
      if (!next) return out;
      at = root + (next & 0x7fffffff);
    }
    const start = offset(u32(at));
    const end = Math.min(start + u32(at + 4), view.byteLength);
    const aligned = (n: number): number => start + ((n - start + 3) & ~3);
    const key = (from: number): { name: string; next: number } => {
      let name = "";
      let i = from;
      for (; i + 1 < end && u16(i); i += 2) name += String.fromCharCode(u16(i));
      return { name, next: aligned(i + 2) };
    };
    // A block is: length, value length, type, key, value, children.
    const walk = (from: number, to: number, depth: number): void => {
      for (let i = from; i + 6 < to; ) {
        const length = u16(i);
        if (length < 6) return;
        const stop = Math.min(i + length, to);
        const { name, next } = key(i + 6);
        if (depth === 3) out.set(name, key(next).name.trim());
        else if (depth > 0 || name === "VS_VERSION_INFO") walk(depth === 0 ? aligned(next + u16(i + 2)) : next, stop, depth + 1);
        i = aligned(i + length);
      }
    };
    walk(start, end, 0);
  } catch (error) {
    if (!(error instanceof RangeError)) throw error;
  }
  return out;
}
