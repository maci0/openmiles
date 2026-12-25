// Tagged templates that escape every value unless it is already markup.
export class Markup {
  constructor(readonly text: string) {}
  toString(): string {
    return this.text;
  }
}

type Value = Markup | string | number | false | undefined | Value[];

export const escapeHtml = (s: string) => s.replace(/[&<>"']/g, (c) => `&#${c.charCodeAt(0)};`);
export const raw = (text: string) => new Markup(text);

function part(v: Value): string {
  if (v === undefined || v === false) return "";
  if (Array.isArray(v)) return v.map(part).join("");
  return v instanceof Markup ? v.text : escapeHtml(String(v));
}

export function html(strings: TemplateStringsArray, ...values: Value[]): Markup {
  return new Markup(strings.reduce((out, s, i) => out + part(values[i - 1]) + s));
}

// Prose from the data, with the identifiers in it set as code.
export function prose(text: string): Markup {
  const code = /`[^`]+`|\b(?:AIL|DLS|RIB|SMP|SEQ|MSS|HSAMPLE|PROVIDER|EXP|ENVIRONMENT|MilesEvent)_\w+(?:\(\))?|\bMiles[A-Z]\w+(?:\(\))?|\b[a-z]\w*(?:_\w+)+(?:\(\))?|\b[A-Za-z_]\w*(?:\.\w+)*\(\)|\bg_\w+|\b[A-Z][A-Z0-9]*(?:_[A-Z0-9]+)+\b|\b[A-Z]\w*\.[a-z]\w+(?=[\s.,;:)]|$)/g;
  let out = "";
  let last = 0;
  for (const m of text.matchAll(code)) {
    out += `${escapeHtml(text.slice(last, m.index))}<code>${breakable(m[0].replaceAll("`", ""))}</code>`;
    last = m.index + m[0].length;
  }
  return raw(out + escapeHtml(text.slice(last)));
}

// Identifiers over 24 characters may break after an underscore or a dot, and at a capital inside a word.
export const breakable = (s: string) => escapeHtml(s).replace(/\S{25,}/g, (word) => word.replace(/([_./])(?=\w)|([a-z])(?=[A-Z])/g, "$&<wbr>"));
export const code = (s: string) => raw(`<code>${breakable(s)}</code>`);

export const plural = (n: number, one: string, many = `${one}s`) => `${n} ${n === 1 ? one : many}`;
