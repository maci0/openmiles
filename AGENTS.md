# Agent rules for OpenMiles

`CLAUDE.md` symlinks here. [CONTRIBUTING.md](CONTRIBUTING.md): setup and dev
loop. [CHANGELOG.md](CHANGELOG.md): releases.

## Docs and comments

Evaluate every Markdown file and comment you add or modify before finishing.
Limit review to affected content and relevant dependencies; skip repo-wide
sweeps.

- Maximize information density without changing meaning, intent, scope,
  precedence, or technical precision. Remove redundancy, filler, and verbose
  phrasing; merge overlaps.
- Preserve every constraint, invariant, requirement, prohibition, exception,
  normative term (MUST/SHOULD/MAY), qualifier, condition, ordering, dependency,
  verification step, path, command, reference, status, and decision. Do not
  weaken requirements, add assumptions, or omit actionable information. Prefer
  compact structure. State only what the code or a run shows; omit em dashes
  and marketing language.
- Leave functional code, shell/code examples, and machine-read text (parsed
  tables, directives, annotations, tooling-sensitive comments, markers)
  unchanged.
- `path:line anchor` in `docs/THREAT_MODEL.md` names the line holding `anchor`.
  When edits shift lines in a referenced file, run `make update-threat-model`
  and review each printed move; it leaves unexplained refs untouched and exits
  nonzero until re-aimed by hand. `make lint` re-checks them.
- Comment-only edits: run `make lint` only (`make test` ignores comments;
  `zig fmt --check` checks comment indentation).
- Published `CHANGELOG.md` sections are immutable. Cut releases only per
  [CONTRIBUTING.md](CONTRIBUTING.md) "Before you push" and
  [CHANGELOG.md](CHANGELOG.md) "Release process": same-commit `.version` bump
  past the last tag in `build.zig.zon`, dated section with footer compare
  links, `TEST_VERSION` bump in `tests/test_utils.h`, `make update-sbom`. Put
  post-cut changes under `## [Unreleased]` of the next version, never in a cut
  section. `make check-release-version` (in `make lint`) enforces these checks.
