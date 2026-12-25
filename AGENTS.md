# Agent rules for OpenMiles

`CLAUDE.md` symlinks here. [CONTRIBUTING.md](CONTRIBUTING.md) covers setup,
the dev loop, the `tests/` harnesses, and what a change carries;
[CHANGELOG.md](CHANGELOG.md) covers releases.

## Docs, comments, and gates

Evaluate every Markdown file and comment you add or modify before finishing.
Limit review to affected content and relevant dependencies; skip repo-wide
sweeps.

- Terse, no redundancy. Merge overlaps; change no meaning, technical
  precision, intent, scope or precedence. Compact, unambiguous wording.
- Keep every constraint, invariant, requirement, prohibition, exception,
  verification step, path, command, reference, status and decision.
  Never weaken a requirement, add an assumption or drop actionable
  information. Prefer compact structure.
- Preserve behavior. State only what the code or a run shows. Omit em
  dashes, filler and marketing language.
- On a docs/comment edit, do not change functional code, shell or code
  examples, or machine-read text (including parsed tables and markers).
- A `path:line anchor` reference in `docs/THREAT_MODEL.md` names the line
  holding `anchor`. After an edit shifts lines in a referenced file, run
  `make update-threat-model` and review each printed move. It re-anchors
  by the one line shift that accounts for most of a file's stale
  references; a reference that shift does not explain is left untouched
  and reported with the lines its anchor now sits on, if any. Re-aim
  those by hand until the command exits zero. `make lint` runs the same
  check (`scripts/check_threat_model_refs.py`).
- Comment-only edits: run `make lint` only, never `make test` (it cannot
  see comments).
- Fresh clone: `make setup` is the entry point once `uv` is on PATH
  (see [CONTRIBUTING.md](CONTRIBUTING.md) "Setup"). `make lint` fails
  its release-version gate on a shallow clone (unread cut history) and
  on a tree with no git history; run `git fetch --unshallow` first if
  needed.
- `zig fmt --check` (in `make lint`) checks comment indentation in
  `.zig` and `.zon` files; `make format` runs `zig fmt .` and
  `ruff format .`.
- Published `CHANGELOG.md` sections are immutable. Cut a release only
  as [CONTRIBUTING.md](CONTRIBUTING.md) "Before you push" and
  [CHANGELOG.md](CHANGELOG.md) "Release process" prescribe, bump
  `.version` in `build.zig.zon` with the cut in the same commit (never
  on the tag itself), and run `make update-sbom`. Enforced by
  `scripts/check_release_version.py` (the `check-release-version`
  target, in `make lint`): a consumer-facing change (`CONSUMER_PATHS`
  in that script) needs a `CHANGELOG.md` entry at or after it and
  before its cut commit, never only in the cut commit itself. A change
  landing after its version's section is cut goes under
  `## [Unreleased]` of the next version: bump `.version`, move the
  notes under `## [<next>] - <date>` with footer compare links, and
  run `make update-sbom` in that commit, never by extending the cut
  section.
