# Agent rules for OpenMiles

`CLAUDE.md` is a symlink to this file. Setup, the dev loop and the gates are in
[CONTRIBUTING.md](CONTRIBUTING.md); the release process is in
[CHANGELOG.md](CHANGELOG.md).

## Writing docs and comments

Applies to every Markdown file and code comment, on every edit that touches one.

- Minimum words, same meaning. Cut redundancy, qualifiers and verbose phrasing;
  merge overlapping statements without changing their scope or precedence.
- Never drop or weaken a constraint, invariant, requirement, prohibition,
  exception, verification step, path, command, reference, status or decision.
- Add no assumptions. Write only what the code or a run shows.
- Leave machine-read text and code unchanged: `file:line` anchors in
  `docs/THREAT_MODEL.md` (`make update-threat-model`, then verify ambiguous
  ones), table layouts and markers other gates parse, shell and code examples.
- Released `CHANGELOG.md` sections are the published release notes: never edit
  them. New entries go in the unreleased section.
- No em dashes, filler or marketing words.
- After a comment-only change, run `make lint` and `make test`; comments shift
  line numbers that the threat-model anchors track.
