// Check a game: reads a dropped file and shows its Properties window.
import { messageBox, openDialog } from "../node_modules/win2kcss/src/js/dialog.ts";
import { tabs } from "../node_modules/win2kcss/src/js/tabs.ts";
import { check, type Row, type Table } from "./check.ts";
import { EXAMPLE } from "./example.ts";
import { type Binary, NotReadable, readBinary } from "./pe.ts";
import { must } from "./scope.ts";
import { summary, verdict } from "./verdict.ts";

const LARGEST = 256 * 1024 * 1024;
const STATES: Record<Row["state"], string> = { works: "Works", partial: "Works in part", stub: "Does nothing", missing: "Missing" };

export function startCheck(chooseVersion: (version: string) => void): void {
  const root = must(document.querySelector<HTMLElement>(".check"));
  const input = must(root.querySelector<HTMLInputElement>("input"));
  const area = must(root.querySelector<HTMLElement>(".win2k-drop"));
  const dialog = must(document.querySelector<HTMLDialogElement>(".properties"));
  const part = <T extends Element>(selector: string): T => must(dialog.querySelector<T>(selector));
  const pages = tabs(part<HTMLElement>(".win2k-tabs"));
  let build: string | undefined;
  let busy = false;

  let table: Promise<Table> | undefined;
  const load = (): Promise<Table> => {
    table ??= fetch(must(root.dataset.exports))
      .then((response) => {
        if (!response.ok) throw new Error(`export table: ${response.status}`);
        return response.json() as Promise<Table>;
      })
      .catch((error: unknown) => {
        table = undefined;
        throw error;
      });
    return table;
  };

  const set = (name: string, value: string): void => { part(`[data-file=${name}]`).textContent = value; };

  function show(name: string, size: number, file: Binary, exports: Table): void {
    const zip = must(exports.builds.at(-1));
    const report = check(file, exports);
    const result = verdict(file, report, zip);
    const kind = file.dll ? "DLL" : "program";
    build = report.build;
    set("name", name);
    dialog.querySelector(".win2k-titlebar-text")?.replaceChildren(`${name} Properties`);
    set("type", `${file.bits}-bit Windows ${kind}`);
    set("version", report.kind === "miles" ? (file.version ?? `Not stated. Closest to ${report.build}`) : report.kind === "game" ? "See its mss32.dll" : "None");
    set("size", size < 1024 ? `${size} bytes` : `${(size / 1024).toLocaleString("en", { maximumFractionDigits: 0 })} KB (${size.toLocaleString("en")} bytes)`);
    set("counted", report.kind === "miles" ? "Functions:" : "Asks Miles for:");
    set("count", report.kind === "miles" ? `${report.rows.length}` : `${report.rows.length} functions`);
    set("verdict", result.title);
    set("reason", result.reason);
    set("summary", summary(report));
    part<HTMLImageElement>(".file img").src = `shared/icons/${file.dll ? "file-system" : "program"}.svg`;
    part<HTMLImageElement>(".verdict img").src = `shared/icons/${result.good ? "check" : "warning"}.svg`;
    part<HTMLElement>(".get").hidden = result.offer !== "zip";
    part<HTMLElement>(".show-build").hidden = result.offer !== "build";
    part("tbody").replaceChildren(...report.rows.map((row) => {
      const line = document.createElement("tr");
      const [first, second] = [line.insertCell(), line.insertCell()];
      first.textContent = row.name;
      second.textContent = STATES[row.state];
      if (row.note) second.append(Object.assign(document.createElement("small"), { textContent: row.note }));
      return line;
    }));
    part<HTMLElement>("#tab-functions").hidden = !report.rows.length;
    pages.select(part<HTMLElement>("#tab-general"));
    void openDialog(dialog);
    part(".functions").scrollTop = 0;
  }

  const complain = (text: string): Promise<string> => messageBox({ title: "Check a game", text, icon: "shared/icons/warning.svg" });

  async function run(read: () => Promise<{ name: string; size: number; file: Binary }>): Promise<void> {
    if (busy || document.querySelector("dialog[open]")) return;
    busy = true;
    try {
      const { name, size, file } = await read();
      show(name, size, file, await load());
    } catch (error) {
      if (error instanceof NotReadable) await complain(error.message);
      else if (error instanceof DOMException) await complain("The browser could not read this file. A folder cannot be checked, only a file.");
      else await complain("The list of functions did not load. Check the connection and try again.");
    } finally {
      busy = false;
      input.value = ""; // The same file can be chosen again.
    }
  }

  const open = (chosen: File | undefined): void => {
    if (!chosen) return;
    void run(async () => {
      if (chosen.size > LARGEST) throw new NotReadable("This file is larger than 256 MB. The game’s mss32.dll is far smaller, so try that.");
      return { name: chosen.name, size: chosen.size, file: readBinary(await chosen.arrayBuffer()) };
    });
  };

  input.addEventListener("change", () => open(input.files?.[0]));
  must(root.querySelector(".example")).addEventListener("click", () => void run(async () => EXAMPLE));
  part(".shut").addEventListener("click", () => dialog.close());
  part(".show-build").addEventListener("click", () => {
    if (build) chooseVersion(build);
    dialog.close();
    const command = must(document.querySelector<HTMLElement>(".versions fieldset"));
    command.scrollIntoView({ block: "center" });
    command.querySelector<HTMLElement>(".copy")?.focus({ preventScroll: true });
  });

  // The whole page takes the file, wherever it lands.
  const carriesFile = (event: DragEvent): boolean => event.dataTransfer?.types.includes("Files") ?? false;
  const over = (on: boolean): void => {
    document.documentElement.classList.toggle("is-over", on);
    area.classList.toggle("win2k-over", on);
  };
  document.addEventListener("dragover", (event) => {
    if (!carriesFile(event)) return;
    event.preventDefault();
    over(true);
  });
  document.addEventListener("dragleave", (event) => { if (!event.relatedTarget) over(false); });
  document.addEventListener("drop", (event) => {
    if (!carriesFile(event)) return;
    event.preventDefault();
    over(false);
    open(event.dataTransfer?.files[0]);
  });
}
