# Authoring State Machines

One file per machine: `docs/statemachines/data/<subsystem>/<id>.json`. Every claim cites the code that makes it true.

```jsonc
{
  "id": "sample-playback",            // kebab-case, unique, equals the file name
  "title": "Sample playback",
  "subsystem": "digital",             // equals the directory name
  "kind": "lifecycle",                // lifecycle | dispatcher | sequence | protocol
  "summary": "One or two sentences: what it governs and why a game cares.",
  "since": "3",                       // optional: first -Dmss-version that exports it
  "sources": [{ "file": "src/engine/digital.zig", "symbol": "Sample.status" }],
  "variables": [
    { "name": "loops", "role": "input", "type": "int", "init": 1, "min": 0, "max": 8,
      "doc": "Loop count given to AIL_set_sample_loop_count; 0 loops forever." }
  ],
  "events": [{ "id": "start", "label": "AIL_start_sample", "doc": "The game starts the voice." }],
  "initial": "idle",
  "states": [
    { "id": "idle", "label": "Idle", "value": "SMP_DONE = 2", "doc": "What it means.",
      "kind": "normal" }               // normal | choice | final
  ],
  "transitions": [
    { "from": "idle", "to": "playing", "event": "start", "guard": "loops >= 0",
      "actions": ["loops = loops - 1"], "calls": ["ma_sound_start"],
      "doc": "Why this step happens.",
      "src": { "file": "src/engine/digital.zig", "at": "exact source text on the cited line" } }
  ],
  "related": ["stream-status"],       // optional machine ids
  "notes": ["Simplifications the simulator makes."],
  "findings": ["Surprising behaviour worth calling out."]
}
```

Rules:
- `src.at` must occur exactly once in `src.file` (resolved at build time; missing/ambiguous fails); required on every transition.
- `sources[].symbol`: `fn`, type, or constant name (optionally `Type.name`).
- `variables[]`: `role` is `input`/`internal`/`output`; `type` is `int` or `bool` (`init` 0/1).
- Expressions: ints, variables, `true`/`false`, `+ - * / %`, comparisons, `&& || !`, `()`; actions are `name = expr`.
- `from: "*"` matches all non-final states; `from: "*", to: "*"` with an event runs actions in place.
- Eventless transitions fire automatically; `choice` states have only eventless exits with exhaustive guards.
- Every state reachable, every event used, every `doc` is a sentence. Model actual code; note SDK divergences in `findings`.
