// What the Properties window says about a checked file.
import type { Report } from "./check.ts";
import type { Binary } from "./pe.ts";

export interface Verdict {
  readonly good: boolean;
  readonly title: string;
  readonly reason: string;
  /** What to offer: the zip, the build command, or neither. */
  readonly offer: "zip" | "build" | undefined;
}

const count = (report: Report, state: string): number => report.rows.filter((row) => row.state === state).length;
const functions = (n: number): string => (n === 1 ? "1 function" : `${n} functions`);

export function verdict(file: Binary, report: Report, zip: string): Verdict {
  const { kind, build, complete, zipLacks } = report;
  if (kind === "other" || !build) {
    const reason = file.dll ? "It is not a Miles DLL and asks nothing of one." : "It does not load mss32.dll itself. Another file of the game may, so try the game’s mss32.dll.";
    return { good: false, title: "No Miles functions here.", reason, offer: undefined };
  }
  if (file.bits === 64) return { good: false, title: "This one is 64-bit.", reason: "OpenMiles replaces the DLL of 32-bit games.", offer: undefined };

  const missing = count(report, "missing");
  if (kind === "game") {
    if (build === zip && !missing) return { good: true, title: "The release zip fits.", reason: "It has every function this program asks for.", offer: "zip" };
    if (!missing) {
      const others = complete.filter((version) => version !== build);
      const also = others.length ? ` Version ${others.join(" and ")} has them too.` : "";
      return { good: true, title: `Build version ${build} for this game.`, reason: `It has every function the program asks for.${also} The release zip lacks ${zipLacks}, so Windows would not start the game with it.`, offer: "build" };
    }
    return { good: false, title: "No version has everything.", reason: `Version ${build} comes closest. It lacks ${functions(missing)}, so Windows would not start the game with it.`, offer: undefined };
  }
  const lacks = missing
    ? `, without ${functions(missing)} of this DLL. A game that never uses ${missing === 1 ? "it" : "them"} is fine: check its program to find out.`
    : ", with every function of this DLL.";
  return build === zip
    ? { good: true, title: "The release zip fits.", reason: `It holds version ${zip}${lacks}`, offer: "zip" }
    : { good: true, title: `Build version ${build} for this game.`, reason: `The release zip holds version ${zip}, not this one. Version ${build} comes${lacks.replace(/^,/, "")}`, offer: "build" };
}

/** The line above the list of functions. */
export function summary(report: Report): string {
  if (!report.build) return "Nothing to list.";
  const works = count(report, "works");
  const parts = [`${works} work`];
  for (const [state, words] of [["partial", "work in part"], ["stub", "do nothing"], ["missing", "are missing"]] as const) {
    const n = count(report, state);
    if (n) parts.push(`${n} ${words}`);
  }
  return `In version ${report.build}: ${parts.join(", ")}.`;
}
