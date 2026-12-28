// The parts of win2kcss the site uses, from the commit pinned in package.json.
import { copyFileSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { SUBSYSTEMS } from "../atlas/subsystems.ts";

const LIBRARY = join(import.meta.dir, "../node_modules/win2kcss");
const SHEETS = ["tokens", "core", "shell", "controls", "pickers", "explorer", "dialogs", "displays", "dark"];
const CRISP = "<style>@media (max-width:20px){.l{display:none}.s{display:inline;shape-rendering:crispEdges}}</style>";
const crisp = (svg: string): string => svg.replace(/^<svg[^>]*>/, (tag) => tag + CRISP);
const ICONS = [
  "back", "book", "check", "copy", "display", "file-web", "forward", "help", "home", "files", "folder-open", "info", "lan", "lightbulb", "mail", "package",
  "pause", "play", "refresh", "run", "script", "search", "sound", "speaker", "start", "stop", "text", "undo", "update", "warning", "zoom-fit", "zoom-in", "zoom-out",
  "file-system", "folder", "folder-search", "program", ...SUBSYSTEMS.map((s) => s.icon),
];

/** Every sheet in one string, in the order the library loads them. */
export const win2kCss = (): string => SHEETS.map((name) => readFileSync(join(LIBRARY, `src/css/${name}.css`), "utf8")).join("\n");

export function copyWin2k(shared: string): void {
  writeFileSync(join(shared, "win2k.css"), win2kCss());
  copyFileSync(join(LIBRARY, "LICENSE"), join(shared, "win2k-LICENSE.txt"));
  mkdirSync(join(shared, "icons"), { recursive: true });
  for (const name of new Set(ICONS)) writeFileSync(join(shared, "icons", `${name}.svg`), crisp(readFileSync(join(LIBRARY, `src/icons/${name}.svg`), "utf8")));
}
