# State Machine Atlas

Source-modelled state machines for OpenMiles handles, voices, queues, and threads (<https://maci0.github.io/openmiles/atlas/>).

- `data/<subsystem>/<id>.json`: machine definitions ([AUTHORING.md](AUTHORING.md)).
- [`site/atlas`](../../site/atlas): validator, simulator, pages. Look: [`site/DESIGN.md`](../../site/DESIGN.md).

## Commands (run in `site/`, Bun from `site/.bun-version`)

```bash
bun install --frozen-lockfile
bun run validate                       # every machine
bun run validate digital/voice.json    # only these files or directories
bun run build                          # site/dist
bun run build --draft                  # leaves out machines that do not validate yet
bun run build --out <dir>              # builds somewhere else
bun test
```

`bun test` checks text overflow in Chromium/Chrome (skipped if absent; override via `CHROMIUM`). `validate` checks AUTHORING.md rules, resolves source citations, and runs each machine through its first few thousand situations; errors fail, warnings (shadowed/unreachable steps, out-of-range values, missing related machines in partial runs) do not.

## Execution, Citations & Subsystems

- First matching transition in file order whose guard holds fires (`*` keeps its order); eventless transitions then drain until none apply (also at start and on input change).
- 32-bit wrapping ints, truncating division, short-circuit `&&`/`||`, `bool` in `{0,1}`, `int` in `[min,max]`.
- Citations match exact source text (line moves are fine; edits/duplications fail `validate` and must be re-verified against code). Source links use `GITHUB_SHA` or `git rev-parse HEAD`.
- New `data/<subsystem>/` dirs require an entry (name, unique VGA colour, summary, tree order) in [`site/atlas/subsystems.ts`](../../site/atlas/subsystems.ts).
