// bun run validate                         every machine
// bun run validate data/digital/a.json ... only those files, or directories of them
import { existsSync, statSync } from "node:fs";
import { basename, join, relative, resolve } from "node:path";
import { surveyWarnings } from "./explore.ts";
import { DATA, ROOT, checkFile, dataFiles } from "./load.ts";
import { validateAtlas } from "./schema.ts";
import { Sources } from "./sources.ts";

function locate(arg: string): string | undefined {
  const bases = [process.env.INIT_CWD, process.cwd(), ROOT, join(ROOT, "docs/statemachines"), DATA];
  return bases.flatMap((b) => (b ? [resolve(b, arg)] : [])).find((p) => existsSync(p));
}

function validate(args: string[]): number {
  const every = dataFiles(DATA);
  const files: string[] = [];
  for (const arg of args) {
    const path = locate(arg);
    if (!path) {
      console.error(`${arg}: no such file or directory`);
      return 2;
    }
    files.push(...(statSync(path).isDirectory() ? dataFiles(path) : [path]));
  }
  const partial = args.length > 0;
  const chosen = partial ? [...new Set(files)] : every;
  if (!chosen.length) {
    console.log(`no machines under ${relative(ROOT, DATA)}`);
    return 0;
  }

  const sources = new Sources(ROOT);
  const reports = chosen.map((f) => checkFile(f, sources));
  // Runs each machine through its first few thousand situations as well.
  for (const r of reports) if (r.machine) r.warnings.push(...surveyWarnings(r.machine, 1500));
  let errors = 0;
  let warnings = 0;
  for (const r of reports) {
    const name = relative(ROOT, r.path);
    for (const e of r.errors) console.error(`error   ${name}: ${e}`);
    for (const w of r.warnings) console.error(`warning ${name}: ${w}`);
    errors += r.errors.length;
    warnings += r.warnings.length;
  }
  const machines = reports.flatMap((r) => (r.machine ? [r.machine] : []));
  const known = new Set([...every, ...chosen].map((f) => basename(f, ".json")));
  for (const problem of validateAtlas(machines, known)) {
    // A subset may name a machine that its author has not written yet.
    console.error(`${partial ? "warning" : "error  "} ${problem}`);
    if (partial) warnings++;
    else errors++;
  }
  const good = reports.filter((r) => !r.errors.length).length;
  console.log(`${good} of ${reports.length} machine(s) valid, ${errors} error(s), ${warnings} warning(s)`);
  return errors ? 1 : 0;
}

const [command, ...args] = process.argv.slice(2);
if (command !== "validate") {
  console.error("usage: bun run validate [file or directory ...]");
  process.exit(2);
}
process.exit(validate(args));
