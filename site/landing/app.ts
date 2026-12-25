// One script, two jobs: the page, and the worker the page starts from it.
import { startPage } from "./page.ts";
import { serveLoop } from "./worker.ts";

if (typeof document === "undefined") serveLoop();
else startPage();
