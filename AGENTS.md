# Agent rules for OpenMiles

`CLAUDE.md` symlinks here. [CONTRIBUTING.md](CONTRIBUTING.md) covers setup,
the dev loop, the `tests/` harnesses, and what a change carries;
[CHANGELOG.md](CHANGELOG.md) covers releases.

## Docs, comments, and gates

Every Markdown file and comment you touch:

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
  `make update-threat-model`: it drives `scripts/check_threat_model_refs.py
  --update`, which re-anchors by the one line shift that accounts for most
  of a file's stale references and prints each move for review. A reference
  that shift does not explain is left untouched and reported with the lines
  its anchor now sits on, if any; the command exits nonzero until you
  re-aim those by hand. `make lint` re-checks them via `check-threat-model`.
- Comment-only edits: run `make lint` only, never `make test` (it cannot
  see comments).
- Fresh clone: `make setup` is the entry point once `uv` is on PATH (runs
  `check-setup`, `setup-tools`, `check-setup` again; see
  [CONTRIBUTING.md](CONTRIBUTING.md) "Setup"). `make lint` may fail its
  release-version gate on a shallow clone (unread cut history), so run
  `git fetch --unshallow` first if needed.
- `zig fmt --check` (in `make lint`) checks comment indentation in `.zig`
  and `.zon` files; `make format` runs `zig fmt .` and `ruff format .`.
- Published `CHANGELOG.md` sections are immutable. Cut a release only
  as [CONTRIBUTING.md](CONTRIBUTING.md) "Before you push" and
  [CHANGELOG.md](CHANGELOG.md) "Release process" prescribe. Enforced by
  `make check-release-version` (in `make lint`) for consumer-facing
  changes (`CONSUMER_PATHS` in `scripts/check_release_version.py`):
  record one under `## [Unreleased]` in a commit at or after it, before
  its cut commit, never only in the cut commit itself; never extend a
  cut section: a post-cut change goes under `## [Unreleased]` of the
  next version, cut the same way.
