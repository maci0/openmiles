// Resolves citations against the library source: cited text to its line, symbols to their
// declaration. Nothing outside the repository is ever read.
import { existsSync, readFileSync, statSync } from "node:fs";
import { isAbsolute, join, normalize } from "node:path";

export type Found = { line: number } | { error: string };

const DECLARATION = "(?:(?:pub|export|extern|inline|noinline|threadlocal|comptime)\\s+|\"[^\"]*\"\\s+)*(?:fn|const|var)";
const escaped = (s: string) => s.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
const clip = (s: string) => JSON.stringify(s.length > 90 ? `${s.slice(0, 87)}...` : s);

export class Sources {
  private readonly texts = new Map<string, string | undefined>();
  private readonly blanked = new Map<string, string>();
  constructor(readonly root: string) {}

  read(file: string): string | undefined {
    if (!this.texts.has(file)) {
      const path = join(this.root, file);
      const inside = !isAbsolute(file) && normalize(file) === file && !file.startsWith("..");
      this.texts.set(file, inside && existsSync(path) && statSync(path).isFile() ? readFileSync(path, "utf8") : undefined);
    }
    return this.texts.get(file);
  }

  cite(file: string, at: string): Found {
    const text = this.read(file);
    if (text === undefined) return { error: `${file} is not a file in the repository` };
    if (at.includes("\n")) return { error: `"at" must stay on one line: ${clip(at)}` };
    const hits: number[] = [];
    for (let i = text.indexOf(at); i >= 0 && hits.length < 50; i = text.indexOf(at, i + 1)) hits.push(lineAt(text, i));
    if (hits.length === 1) return { line: hits[0] as number };
    if (hits.length > 1) return { error: `"at" occurs ${hits.length} times in ${file} (lines ${hits.slice(0, 6).join(", ")}${hits.length > 6 ? ", ..." : ""}): ${clip(at)}. Quote more of the line` };
    const near = nearest(text, at);
    return { error: `"at" is not in ${file}: ${clip(at)}${near ? `. Closest is line ${near.line}: ${clip(near.text)}` : ""}` };
  }

  symbol(file: string, symbol: string): Found {
    const text = this.read(file);
    if (text === undefined) return { error: `${file} is not a file in the repository` };
    const code = this.code(file, text);
    const parts = symbol.split(".");
    let from = 0;
    let to = code.length;
    for (const [i, part] of parts.entries()) {
      const at = file.endsWith(".zig") ? zigDeclaration(code, part, from, to) : cDeclaration(code, part, from, to);
      if (at < 0) {
        const where = i ? `${parts.slice(0, i).join(".")} in ${file}` : file;
        return { error: `no fn, type or constant named ${part} in ${where}` };
      }
      if (i === parts.length - 1) return { line: lineAt(text, at) };
      const open = code.indexOf("{", at);
      const semicolon = code.indexOf(";", at);
      if (open < 0 || open >= to || (semicolon >= 0 && semicolon < open)) return { error: `${parts.slice(0, i + 1).join(".")} in ${file} has no body to look inside` };
      from = open + 1;
      to = matching(code, open);
    }
    return { error: `empty symbol in ${file}` };
  }

  // The source with comments, strings and character literals blanked, offsets unchanged.
  private code(file: string, text: string): string {
    let code = this.blanked.get(file);
    if (code === undefined) {
      const pattern = file.endsWith(".zig") ? /\/\/[^\n]*|\\\\[^\n]*|@"[^"\n]*"|"(?:\\.|[^"\\\n])*"|'(?:\\.|[^'\\\n])*'/g : /\/\*[\s\S]*?\*\/|\/\/[^\n]*|"(?:\\.|[^"\\\n])*"|'(?:\\.|[^'\\\n])*'/g;
      code = text.replace(pattern, (s) => (s.startsWith("@") ? s : s.replace(/[^\n]/g, " ")));
      this.blanked.set(file, code);
    }
    return code;
  }
}

function lineAt(text: string, offset: number): number {
  let line = 1;
  for (let i = text.indexOf("\n"); i >= 0 && i < offset; i = text.indexOf("\n", i + 1)) line++;
  return line;
}

function matching(code: string, open: number): number {
  let depth = 0;
  for (let i = open; i < code.length; i++) {
    if (code[i] === "{") depth++;
    else if (code[i] === "}" && --depth === 0) return i;
  }
  return code.length;
}

// The outermost declaration wins, so a local constant never hides a type of the same name.
function zigDeclaration(code: string, name: string, from: number, to: number): number {
  const id = `(?:${escaped(name)}|@"${escaped(name)}")`;
  return outermost(code, new RegExp(`(?<![\\w@])${DECLARATION}\\s+${id}(?!\\w)`, "g"), from, to);
}

function cDeclaration(code: string, name: string, from: number, to: number): number {
  const id = escaped(name);
  return outermost(code, new RegExp(`#\\s*define\\s+${id}\\b|\\b(?:struct|enum|union)\\s+${id}\\b|\\b\\w[\\w\\s*]*[\\s*]${id}\\s*(?=[([=;,}])|\\}\\s*${id}\\s*;`, "g"), from, to);
}

function outermost(code: string, pattern: RegExp, from: number, to: number): number {
  let best = -1;
  let bestDepth = Number.POSITIVE_INFINITY;
  let depth = 0;
  let scanned = from;
  pattern.lastIndex = from;
  for (let m = pattern.exec(code); m && m.index < to; m = pattern.exec(code)) {
    for (; scanned < m.index; scanned++) depth += code[scanned] === "{" ? 1 : code[scanned] === "}" ? -1 : 0;
    if (depth < bestDepth) {
      best = m.index;
      bestDepth = depth;
    }
  }
  return best;
}

function nearest(text: string, at: string): { line: number; text: string } | undefined {
  const words = new Set(at.match(/\w+/g) ?? []);
  if (!words.size) return undefined;
  let best = 0;
  let found: { line: number; text: string } | undefined;
  text.split("\n").forEach((line, i) => {
    const have = new Set(line.match(/\w+/g) ?? []);
    let shared = 0;
    for (const w of words) if (have.has(w)) shared++;
    const score = shared / (words.size + have.size - shared);
    if (score > best) {
      best = score;
      found = { line: i + 1, text: line.trim() };
    }
  });
  return best >= 0.4 ? found : undefined;
}
