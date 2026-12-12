# Agent rules for OpenMiles

`CLAUDE.md` symlinks here. [CONTRIBUTING.md](CONTRIBUTING.md) covers setup
and the dev loop; [CHANGELOG.md](CHANGELOG.md) covers releases.

## Docs and comments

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
  `make update-threat-model` and review each printed move; it handles no
  reference the majority shift cannot explain, reports those untouched,
  and exits nonzero until they are re-aimed by hand. `make lint`
  re-checks them.
- Comment-only edits: run `make lint` only, never `make test` (it cannot
  see comments). Fresh clone: `make check-setup` first; `make lint`
  fails until the pinned tools are installed (CONTRIBUTING.md "Setup").
  Comment text can shift anchors, and `zig fmt --check` (in `make lint`)
  checks comment indentation in `.zig` and `.zon` files; `make format`
  runs `zig fmt .` and `ruff format .`.
- Published `CHANGELOG.md` sections are immutable. Cut a release only
  as [CONTRIBUTING.md](CONTRIBUTING.md) "Before you push" and
  [CHANGELOG.md](CHANGELOG.md) "Release process" prescribe. Enforced by
  `make check-release-version` (in `make lint`): record a
  consumer-facing change under `## [Unreleased]` in a commit at or
  after it, before its cut commit, never only in the cut commit
  itself; never extend a cut section: a post-cut change goes under
  `## [Unreleased]` of the next version, cut the same way.
