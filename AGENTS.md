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
  information.
- State only what the code or a run shows. No em dashes, filler or
  marketing language.
- Do not touch functional code, shell or code examples, or machine-read
  text (parsed tables and markers).
- A `path:line anchor` in `docs/THREAT_MODEL.md` names the line holding
  `anchor`. After an edit shifts lines in a referenced file, run
  `make update-threat-model` and review each printed move. It rewrites only
  references the majority shift explains and reports the rest untouched.
  `make lint` re-checks them.
- Comment-only edits: run `make lint` (comment text can shift anchors;
  `zig fmt` also checks comments).
- Published `CHANGELOG.md` sections are immutable. Record the change under
  `## [Unreleased]`, then in the same commit bump `.version` in
  `build.zig.zon` past the last tagged release, move the notes under
  `## [<version>] - <date>` with footer compare links, bump the
  `TEST_VERSION` fallback in `tests/test_utils.h`, and run
  `make update-sbom`. The gate also fails a consumer-facing change that
  lands after its section is cut with no later changelog entry
  (`make check-release-version`, in `make lint`), so a post-cut change
  belongs under `## [Unreleased]` of the next version, cut with that bump,
  never in the cut section.
