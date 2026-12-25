// Runs before the first paint so a chosen pressing never flashes the other one.
const KEY = "openmiles-theme";

try {
  const saved = localStorage.getItem(KEY);
  if (saved === "dark" || saved === "light") document.documentElement.dataset.theme = saved;
} catch {
  // Storage can be blocked; the system preference still applies.
}
document.documentElement.classList.add("js");

// The browser may skip the transition between two pages, for example in a background tab.
type Turn = Event & { viewTransition?: { ready: Promise<void> } | null };
for (const name of ["pageswap", "pagereveal"]) addEventListener(name, (e) => (e as Turn).viewTransition?.ready.catch(() => undefined));
