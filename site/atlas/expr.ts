// The guard and action language of docs/statemachines/AUTHORING.md: 32-bit integers,
// variables, true/false, + - * / %, comparisons, && || ! and parentheses. A hand-written
// parser shared by the validator, the page renderer and the browser simulator.

export type Env = Record<string, number>;

export type Expr =
  | { k: "num"; v: number; bool?: boolean }
  | { k: "var"; name: string }
  | { k: "not" | "neg" | "group"; a: Expr }
  | { k: "bin"; op: string; a: Expr; b: Expr };

export type Action = { target: string; value: Expr };

type Token = { t: "num" | "id" | "op" | "end"; v: string; pos: number };

const OPS = ["&&", "||", "==", "!=", "<=", ">=", "+", "-", "*", "/", "%", "<", ">", "!", "(", ")", "="];
const PRECEDENCE: Record<string, number> = {
  "||": 1, "&&": 2, "==": 3, "!=": 3, "<": 4, "<=": 4, ">": 4, ">=": 4, "+": 5, "-": 5, "*": 6, "/": 6, "%": 6,
};
const INT_MAX = 0x7fffffff;

function lex(src: string): Token[] {
  const out: Token[] = [];
  let i = 0;
  while (i < src.length) {
    const rest = src.slice(i);
    const space = /^\s+/.exec(rest);
    if (space) {
      i += space[0].length;
      continue;
    }
    const num = /^(0[xX][0-9a-fA-F]+|\d+)(?![A-Za-z0-9_.])/.exec(rest);
    if (num) {
      if (Number(num[0]) > INT_MAX) throw new Error(`${num[0]} does not fit a 32-bit integer in "${src}"`);
      out.push({ t: "num", v: num[0], pos: i });
      i += num[0].length;
      continue;
    }
    const id = /^[A-Za-z_][A-Za-z0-9_]*/.exec(rest);
    if (id) {
      out.push({ t: "id", v: id[0], pos: i });
      i += id[0].length;
      continue;
    }
    const op = OPS.find((o) => rest.startsWith(o));
    if (!op) throw new Error(`unexpected '${rest[0]}' at column ${i + 1} in "${src}"`);
    out.push({ t: "op", v: op, pos: i });
    i += op.length;
  }
  out.push({ t: "end", v: "", pos: src.length });
  return out;
}

class Parser {
  private i = 0;
  private readonly toks: Token[];
  constructor(private readonly src: string) {
    this.toks = lex(src);
  }
  private peek(): Token {
    return this.toks[Math.min(this.i, this.toks.length - 1)] as Token;
  }
  next(): Token {
    const t = this.peek();
    this.i++;
    return t;
  }
  fail(t: Token, wanted: string): Error {
    const got = t.t === "end" ? "the end" : `'${t.v}'`;
    return new Error(`expected ${wanted} but found ${got} at column ${t.pos + 1} in "${this.src}"`);
  }
  end(): void {
    const t = this.peek();
    if (t.t !== "end") throw this.fail(t, "an operator or the end");
  }
  binary(min: number): Expr {
    let left = this.unary();
    for (;;) {
      const t = this.peek();
      const prec = t.t === "op" ? PRECEDENCE[t.v] : undefined;
      if (prec === undefined || prec < min) return left;
      this.i++;
      left = { k: "bin", op: t.v, a: left, b: this.binary(prec + 1) };
    }
  }
  private unary(): Expr {
    const t = this.next();
    if (t.t === "op" && t.v === "!") return { k: "not", a: this.unary() };
    if (t.t === "op" && t.v === "-") return { k: "neg", a: this.unary() };
    if (t.t === "num") return { k: "num", v: Number(t.v) };
    if (t.t === "id") {
      if (t.v === "true" || t.v === "false") return { k: "num", v: t.v === "true" ? 1 : 0, bool: true };
      return { k: "var", name: t.v };
    }
    if (t.t === "op" && t.v === "(") {
      const a = this.binary(1);
      const close = this.next();
      if (close.v !== ")") throw this.fail(close, "')'");
      return { k: "group", a };
    }
    throw this.fail(t, "a value");
  }
}

// A machine evaluates the same few guards and actions over and over.
function remembered<T>(parse: (src: string) => T): (src: string) => T {
  const known = new Map<string, T>();
  return (src) => {
    const found = known.get(src) ?? parse(src);
    known.set(src, found);
    return found;
  };
}

export const parseExpr = remembered((src): Expr => {
  const p = new Parser(src);
  const e = p.binary(1);
  p.end();
  return e;
});

export const parseAction = remembered((src): Action => {
  const p = new Parser(src);
  const target = p.next();
  if (target.t !== "id" || target.v === "true" || target.v === "false") throw p.fail(target, "a variable name");
  const assign = p.next();
  if (assign.v !== "=") throw p.fail(assign, "'='");
  const value = p.binary(1);
  p.end();
  return { target: target.v, value };
});

export function evaluate(e: Expr, env: Env): number {
  switch (e.k) {
    case "num":
      return e.v;
    case "var": {
      const v = env[e.name];
      if (v === undefined) throw new Error(`undefined variable '${e.name}'`);
      return v;
    }
    case "group":
      return evaluate(e.a, env);
    case "not":
      return evaluate(e.a, env) === 0 ? 1 : 0;
    case "neg":
      return -evaluate(e.a, env) | 0;
    case "bin": {
      const a = evaluate(e.a, env);
      if (e.op === "&&") return a !== 0 && evaluate(e.b, env) !== 0 ? 1 : 0;
      if (e.op === "||") return a !== 0 || evaluate(e.b, env) !== 0 ? 1 : 0;
      return binary(e.op, a, evaluate(e.b, env));
    }
  }
}

function binary(op: string, a: number, b: number): number {
  switch (op) {
    case "+": return (a + b) | 0;
    case "-": return (a - b) | 0;
    case "*": return Math.imul(a, b);
    case "/":
    case "%":
      if (b === 0) throw new Error("division by zero");
      return (op === "/" ? a / b : a % b) | 0;
    case "==": return a === b ? 1 : 0;
    case "!=": return a !== b ? 1 : 0;
    case "<": return a < b ? 1 : 0;
    case "<=": return a <= b ? 1 : 0;
    case ">": return a > b ? 1 : 0;
    case ">=": return a >= b ? 1 : 0;
  }
  throw new Error(`unknown operator ${op}`);
}

function walk(e: Expr, visit: (e: Expr) => void): void {
  visit(e);
  if (e.k === "bin") {
    walk(e.a, visit);
    walk(e.b, visit);
  } else if (e.k === "not" || e.k === "neg" || e.k === "group") walk(e.a, visit);
}

export function variablesOf(e: Expr): Set<string> {
  const out = new Set<string>();
  walk(e, (n) => {
    if (n.k === "var") out.add(n.name);
  });
  return out;
}

export function constantsOf(e: Expr): Set<number> {
  const out = new Set<number>();
  walk(e, (n) => {
    if (n.k === "num") out.add(n.v);
    if (n.k === "neg" && n.a.k === "num") out.add(-n.a.v);
  });
  return out;
}

export function show(e: Expr): string {
  switch (e.k) {
    case "num":
      return e.bool ? (e.v ? "true" : "false") : String(e.v);
    case "var":
      return e.name;
    case "group":
      return `(${show(e.a)})`;
    case "not":
      return `!${show(e.a)}`;
    case "neg":
      return `-${show(e.a)}`;
    case "bin":
      return `${show(e.a)} ${e.op} ${show(e.b)}`;
  }
}

export type Clause = { text: string; holds: boolean; values: string[] };

// The top-level && parts of a guard with the values that decide each one.
export function explain(e: Expr, env: Env): Clause[] {
  if (e.k === "group") return explain(e.a, env);
  if (e.k === "bin" && e.op === "&&") return [...explain(e.a, env), ...explain(e.b, env)];
  let holds = false;
  try {
    holds = evaluate(e, env) !== 0;
  } catch {
    // A clause after a failed one may divide by zero; the guard never evaluates it.
  }
  return [{ text: show(e), holds, values: [...variablesOf(e)].map((v) => `${v} is ${env[v]}`) }];
}
