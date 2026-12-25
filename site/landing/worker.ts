// The loop is rendered in a worker, so the page never stutters for it. The
// worker is the page's own script, started a second time.
import { type Loop, renderLoop } from "./loop.ts";

/** Runs in the worker: render once, hand the samples over, stop. */
export function serveLoop(): void {
  const loop = renderLoop();
  self.postMessage(loop, { transfer: [loop.left.buffer, loop.right.buffer] });
  self.close();
}

/** Runs in the page. */
export function requestLoop(script: string): Promise<Loop> {
  return new Promise((resolve, reject) => {
    const worker = new Worker(script, { type: "module" });
    worker.onmessage = (event: MessageEvent<Loop>) => resolve(event.data);
    worker.onerror = (event) => reject(new Error(event.message || "the loop could not be rendered"));
  });
}
