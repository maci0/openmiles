# Authoring state machines

One machine per file: `docs/statemachines/data/<subsystem>/<id>.json`. The
atlas site and its tests read these files; nothing here is generated from the
library, so every claim cites the code that makes it true.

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

- `src.at` is a substring that occurs exactly once in `src.file`, so line
  numbers are resolved at build time and never go stale. The build fails when
  the text is gone or ambiguous. Every transition has a `src`.
- `sources[].symbol` is a `fn`, type or constant name in that file, optionally
  `Type.name`.
- `variables[].role` is `input` (the reader sets it), `internal` or `output`;
  `type` is `int` or `bool` (`init` 0 or 1).
- Guards and actions use integers, declared variables, `true`/`false`,
  `+ - * / %`, comparisons, `&& || !` and parentheses. An action is `name = expr`.
- `from: "*"` leaves every non-final state. `from: "*", to: "*"` with an event
  is an internal step: actions run, the state stays.
- A transition without an `event` is taken automatically. `choice` states have
  only eventless exits, and their guards must cover every case.
- Every state is reachable, every event is used, every `doc` is a sentence.
- Model what the code does, not what the original SDK documented. Where they
  differ, say so in `findings`.
