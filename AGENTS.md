# Agent rules for OpenMiles

`CLAUDE.md` is a symlink to this file. See [CONTRIBUTING.md](CONTRIBUTING.md) for setup,
the dev loop and gates, and [CHANGELOG.md](CHANGELOG.md) for releases.

## Writing docs and comments

Review every Markdown file and comment you touch against these rules.

- Cut redundancy, needless qualifiers and wordiness. Merge overlaps without
  changing meaning, technical precision, intent, scope or precedence.
- Preserve every constraint, invariant, requirement, prohibition, exception,
  verification step, path, command, reference, status and decision.
- Never add assumptions, weaken a requirement or drop actionable information.
  Prefer compact structure and unambiguous wording.
- Preserve behavior. State only what the code or a run shows. Omit em dashes,
  filler and marketing language.
- Preserve functional code, shell and code examples, and machine-read text
  (including parsed tables and markers).
- A `path:line anchor` reference in `docs/THREAT_MODEL.md` names the line
  holding `anchor`. After an edit shifts lines in a referenced file, run
  `make update-threat-model` and review each printed move; it handles no
  reference the majority shift cannot explain. `make lint` re-checks them.
- Published `CHANGELOG.md` sections are immutable. Record the change under
  `## [Unreleased]`, then in the same commit bump `.version` in
  `build.zig.zon` past the last tagged release, move the notes under
  `## [<version>] - <date>` with footer compare links, bump the
  `TEST_VERSION` fallback in `tests/test_utils.h`, and run
  `make update-sbom`. Never extend a cut section: a change landing after
  its section was cut belongs under `## [Unreleased]` of the next version,
  cut with that bump. `make check-release-version` (in `make lint`) fails
  otherwise.
- Run `make lint` and `make test` after comment-only edits, which can shift
  threat-model references.
