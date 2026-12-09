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
  (including parsed tables and markers). Refresh moved `file:line` references in
  `docs/THREAT_MODEL.md` with `make update-threat-model` and verify ambiguous
  matches.
- Published `CHANGELOG.md` sections are immutable. Add entries under
  `Unreleased`.
- Run `make lint` and `make test` after comment-only edits, which can shift
  threat-model references.
