// Runs before the first paint, so that a page never opens in the other scheme.
let saved: string | null = null;
try {
  saved = localStorage.getItem("openmiles-theme");
} catch {
  // Storage can be blocked; the system preference still applies.
}
if (saved === "dark" || (saved !== "light" && matchMedia("(prefers-color-scheme: dark)").matches)) document.documentElement.classList.add("win2k-dark");
