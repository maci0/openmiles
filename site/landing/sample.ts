// The 2D sample state machine, transcribed from Sample.start, stop, end,
// pause, resumePlayback and status in src/engine/digital.zig. Field names
// follow the Zig struct. The voice stands in for ma_sound.

export const SMP_NAMES = {
  1: "SMP_FREE",
  2: "SMP_DONE",
  4: "SMP_PLAYING",
  8: "SMP_STOPPED",
  16: "SMP_PLAYINGBUTRELEASED",
} as const;

/** The three codes this model can report. */
export type Status = 2 | 4 | 8;

export const DONE: Status = 2;
export const PLAYING: Status = 4;
export const STOPPED: Status = 8;

/** ma_sound: stopping keeps the position, rewind returns it to frame 0. */
export interface Voice {
  readonly playing: boolean;
  start(): void;
  stop(): void;
  rewind(): void;
}

/** Where the handle is. `status` cannot tell paused from playing. */
export type Phase = "done" | "playing" | "paused" | "stopped";

export const CALLS = ["start", "pause", "resume", "stop", "end"] as const;
export type Call = (typeof CALLS)[number];

/** Pause goes by its engine name: AIL_pause_sample is in never_export
 * (src/main.zig), and the DLL reaches Sample.pause through AIL_pause_stream. */
export const CALL_NAMES: Readonly<Record<Call, string>> = {
  start: "AIL_start_sample",
  pause: "Sample.pause",
  resume: "AIL_resume_sample",
  stop: "AIL_stop_sample",
  end: "AIL_end_sample",
};

export class Sample {
  private isStarted = false;
  private isPaused = false;
  private isDone = false;
  private wasStopped = false;

  constructor(private readonly voice: Voice) {}

  /** AIL_start_sample: rewinds. Repeating it on a started sample is a no-op. */
  start(): void {
    if (this.isStarted) return;
    this.isStarted = true;
    this.isDone = false;
    this.isPaused = false;
    this.wasStopped = false;
    this.voice.rewind();
    this.voice.start();
  }

  /** AIL_stop_sample: only a sample that reports SMP_PLAYING stops. */
  stop(): void {
    if (this.status() !== PLAYING) return;
    this.voice.stop();
    this.isDone = false;
    this.isPaused = false;
    this.wasStopped = true;
    this.isStarted = false;
  }

  /** AIL_end_sample: marks the sample done. The position stays. */
  end(): void {
    if (this.status() !== PLAYING) return;
    this.voice.stop();
    this.isDone = true;
    this.isStarted = false;
  }

  /** Sample.pause: needs an audible voice. */
  pause(): void {
    if (this.isPaused || !this.voice.playing) return;
    this.voice.stop();
    this.isPaused = true;
    this.isStarted = false;
  }

  /** AIL_resume_sample: continues in place, from any state but started. */
  resume(): void {
    if (this.isStarted) return;
    this.isStarted = true;
    this.voice.start();
    this.isPaused = false;
    this.isDone = false;
  }

  /** AIL_sample_status. */
  status(): Status {
    if (this.isDone) return DONE;
    if (this.isPaused) return PLAYING;
    if (this.isStarted && this.voice.playing) return PLAYING;
    return this.wasStopped ? STOPPED : DONE;
  }

  phase(): Phase {
    const status = this.status();
    if (status === DONE) return "done";
    if (status === STOPPED) return "stopped";
    return this.isPaused ? "paused" : "playing";
  }
}
