// One sample handle, driven by the page's buttons, with a log of the calls.
import type { Deck } from "./deck.ts";
import { type Call, CALL_NAMES, type Phase, Sample, SMP_NAMES, type Status } from "./sample.ts";

export interface LogLine {
  readonly call: string;
  readonly result: string;
  /** The call left the handle as it was. */
  readonly idle: boolean;
}

export interface View {
  readonly phase: Phase;
  readonly status: Status;
  readonly name: string;
  readonly meaning: string;
  readonly busy: boolean;
  /** The phase the last call left, and the call, when it changed something. */
  readonly taken: { readonly from: Phase; readonly call: Call } | undefined;
}

const MEANING: Record<Phase, string> = {
  done: "Ended. Miles calls that done.",
  playing: "Playing, round and round until you stop it.",
  paused: "Paused, yet it still says playing. The pause is internal: no Miles release exports one.",
  stopped: "Stopped where it was. Resume carries on, start goes back to the top.",
};
const FRESH = "Never played. Miles calls that done.";
const RENDERING = "Working out the loop, one moment.";
const NO_AUDIO = "This browser could not start the sound. Check that a sound device is connected, then try again.";

export class Player {
  private readonly sample: Sample;
  private busy = false;
  private touched = false;
  private problem: string | undefined;
  private taken: View["taken"];

  constructor(
    readonly deck: Deck,
    private readonly show: (view: View) => void,
    private readonly log: (line: LogLine) => void,
  ) {
    this.sample = new Sample(deck);
  }

  view(): View {
    const status = this.sample.status();
    const phase = this.sample.phase();
    let meaning = this.touched ? MEANING[phase] : FRESH;
    if (this.busy) meaning = RENDERING;
    if (this.problem) meaning = this.problem;
    return { phase, status, name: SMP_NAMES[status], meaning, busy: this.busy, taken: this.taken };
  }

  /** The big button: play, pause or resume, whichever fits. */
  toggle(): Promise<void> {
    const next: Record<Phase, Call> = { done: "start", stopped: "start", playing: "pause", paused: "resume" };
    return this.call(next[this.sample.phase()]);
  }

  async call(call: Call): Promise<void> {
    if (this.busy) return;
    if (call === "start" || call === "resume") {
      this.busy = !this.deck.ready;
      this.problem = undefined;
      if (this.busy) this.show(this.view());
      try {
        await this.deck.unlock();
      } catch (error) {
        console.warn("audio unavailable", error);
        this.busy = false;
        this.problem = NO_AUDIO;
        this.show(this.view());
        return;
      }
      this.busy = false;
    }
    if (!this.touched && (call === "start" || call === "resume")) {
      this.touched = true;
      this.log({ call: "S = AIL_allocate_sample_handle(dig)", result: "", idle: false });
      this.log({ call: "AIL_set_sample_file(S, loop, 0)", result: "", idle: false });
      this.log({ call: "AIL_set_sample_loop_count(S, 0)", result: "", idle: false });
    }
    const from = this.sample.phase();
    this.sample[call]();
    const to = this.sample.phase();
    // Starting a paused sample rewinds it, and it lands on playing either way.
    this.taken = from === to ? undefined : { from, call };
    this.log({
      call: `${CALL_NAMES[call]}(S)`,
      result: from === to ? "no change" : `${this.sample.status()}`,
      idle: from === to,
    });
    this.show(this.view());
  }
}
