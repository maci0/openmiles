// JSON.parse names no position, and it silently keeps the last of two equal keys. This finds
// both problems and reports the line.
export function parseJson(text: string): unknown {
  const problem = locate(text);
  if (problem) throw new Error(problem);
  return JSON.parse(text);
}

function locate(text: string): string | undefined {
  let i = 0;
  const fail = (what: string): never => {
    const before = text.slice(0, i);
    const line = before.split("\n").length;
    throw new Error(`line ${line}, column ${i - before.lastIndexOf("\n")}: ${what}`);
  };
  const space = () => {
    while (" \t\r\n".includes(text[i] ?? "x")) i++;
  };
  const token = (pattern: RegExp, wanted: string): string => {
    pattern.lastIndex = i;
    const m = pattern.exec(text);
    if (!m) return fail(`expected ${wanted}, found ${text[i] === undefined ? "the end of the file" : JSON.stringify(text[i])}`);
    i += m[0].length;
    return m[0];
  };
  const string = (wanted: string) => token(/"(?:[^"\\\p{Cc}]|\\(?:["\\/bfnrt]|u[0-9a-fA-F]{4}))*"/uy, wanted);
  const items = (close: string, item: () => void) => {
    i++;
    space();
    if (text[i] === close) {
      i++;
      return;
    }
    for (;;) {
      item();
      space();
      const next = token(close === "}" ? /[,}]/y : /[,\]]/y, `"," or "${close}"`);
      if (next === close) return;
      space();
      if (text[i] === close) fail("trailing comma");
    }
  };
  const value = (): void => {
    space();
    if (text[i] === "{") {
      const keys = new Set<string>();
      items("}", () => {
        space();
        const key = string("a quoted key");
        if (keys.has(key)) fail(`the key ${key} is repeated`);
        keys.add(key);
        space();
        token(/:/y, '":"');
        value();
      });
    } else if (text[i] === "[") items("]", value);
    else if (text[i] === '"') string("a closed string without raw line breaks");
    else token(/true|false|null|-?(?:0|[1-9]\d*)(?:\.\d+)?(?:[eE][+-]?\d+)?/y, "a value");
  };
  try {
    value();
    space();
    if (i < text.length) fail("text after the end of the object");
    return undefined;
  } catch (err) {
    return (err as Error).message;
  }
}
