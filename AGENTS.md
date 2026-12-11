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
- Do not touch functional code, shell or code examples, or machine-read
  text (including parsed tables and markers).
- A `path:line anchor` reference in `docs/THREAT_MODEL.md` names the line
  holding `anchor`. After an edit shifts lines in a referenced file, run
  `make update-threat-model` and review each printed move; it handles no
  reference the majority shift cannot explain. `make lint` re-checks them.
- Comment-only edits: run `make lint` only (`make test` cannot see them);
  comment text can shift anchors, and `zig fmt` also checks comments.
- Published `CHANGELOG.md` sections are immutable. An entry belongs under
  `## [Unreleased]` only until its release is cut: cut it in the same commit
  by bumping `.version` in `build.zig.zon` past the last tagged release,
  moving the notes under `## [<version>] - <date>` with footer compare links,
  bumping the `TEST_VERSION` fallback in `tests/test_utils.h`, and running
  `make update-sbom`. The gate also fails a consumer-facing change that
  lands after its section is cut with no later changelog entry
  (`make check-release-version`, in `make lint`), so a post-cut change
  belongs under `## [Unreleased]` of the next version, cut with that bump,
  never in the cut section.
