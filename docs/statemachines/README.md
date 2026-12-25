# State machine atlas

How the handles, voices, queues and threads in OpenMiles behave, as state
machines modelled from the source. The published atlas lets you run each
one: <https://maci0.github.io/openmiles/atlas/>.

- `data/<subsystem>/<id>.json`: one machine per file. The rules are in
  [AUTHORING.md](AUTHORING.md).
- [`site/atlas`](../../site/atlas): the validator, the simulator and the pages.
- [`site/DESIGN.md`](../../site/DESIGN.md): the look.

## Commands

Run in `site/`, with [Bun](https://bun.sh) at the version in
`site/.bun-version`.

```bash
bun install --frozen-lockfile
bun run validate                       # every machine
bun run validate digital/voice.json    # only these files or directories
bun run build                          # site/dist
bun run build --draft                  # leaves out machines that do not validate yet
bun run build --out <dir>              # builds somewhere else
bun test
```

`bun test` also opens the built pages in an installed Chromium or Chrome and
fails when a text leaves its box. It skips that check when it finds neither;
`CHROMIUM` names another binary.

`validate` checks each rule in AUTHORING.md, resolves every citation against
the tree, then runs the machine through its first few thousand situations. It
fails on errors. Warnings do not fail it: a step hidden by an earlier one, a
step or state that no run reaches, a value that leaves its declared range, or,
when only some files are named, a related machine that does not exist yet.

## How a machine runs

- Of the transitions that leave the current state on an event, the first in
  file order whose guard holds is taken. `*` transitions keep their place in
  that order.
- Then transitions without an event follow, by the same rule, until none
  applies. They also run once at the start and after an input changes.
- Integers are 32-bit and wrap. Division truncates toward zero. `&&` and `||`
  stop early, so a guard may test a divisor before using it.
- `bool` inputs offer 0 and 1; `int` inputs stay within `min` and `max`.

## When the source changes

A citation is a piece of source text, so moving code does not break it.
Changing or repeating the cited text does, and `validate` prints the closest
line that is left. Read the code again before you point the citation at it: the
step may no longer be true.

The commit in the source links comes from `GITHUB_SHA`, else from
`git rev-parse HEAD`.

## New subsystems

A new directory under `data/` needs an entry in
[`site/atlas/subsystems.ts`](../../site/atlas/subsystems.ts): its name, a VGA
colour no other subsystem has and a line about it. The order there is the order
of the contents tree.
