# Agent Rules for OpenMiles

`CLAUDE.md` symlinks here. See [CONTRIBUTING.md](CONTRIBUTING.md) (setup, dev loop, `tests/` harnesses, change checklist) and [CHANGELOG.md](CHANGELOG.md) (releases).

## Docs, Comments, and Gates

Review every Markdown file and comment you add/modify (affected content and dependencies only; skip repo-wide sweeps):

- Terse, unambiguous, zero redundancy. Preserve all meaning, precision, intent, scope, precedence, constraints, invariants, requirements, prohibitions, exceptions, verification steps, paths, commands, references, statuses, and decisions. Never weaken a requirement or add an assumption.
- State only what code or runs show. No em dashes, filler, or marketing language.
- On docs/comment edits, do not modify functional code, shell/code examples, or machine-read text (parsed tables/markers).
- `docs/THREAT_MODEL.md` `path:line anchor` refs must match `anchor` on `line`. After shifting lines in a referenced file, run `make update-threat-model`, review moves, and fix remaining refs until it exits 0 (`make lint` checks via `scripts/check_threat_model_refs.py`).
- Comment-only edits: run `make lint` only, not `make test`.
- Fresh clone: run `make setup` once `uv` is on PATH ([CONTRIBUTING.md](CONTRIBUTING.md)). `make lint` fails its release-version gate on shallow clones or history-less trees (`git fetch --unshallow`).
- `make lint` runs `zig fmt --check` (checks comment indentation in `.zig`/`.zon`); `make format` runs `zig fmt .` and `ruff format .`.
- Published `CHANGELOG.md` sections are immutable (never extend a cut section). Cut releases per [CONTRIBUTING.md](CONTRIBUTING.md) and [CHANGELOG.md](CHANGELOG.md): bump `build.zig.zon` `.version` with the cut and run `make update-sbom` in the same commit (never on the tag). `scripts/check_release_version.py` requires a `CHANGELOG.md` entry at/after each consumer-facing change (`CONSUMER_PATHS`) and before its cut commit (never only in the cut commit). Post-cut changes go under `## [Unreleased]` of the next version.
