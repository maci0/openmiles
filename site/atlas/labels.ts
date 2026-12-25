// AIL_stop_sample, AIL_pause_stream(1), MilesStopSound(): names from the code are set in mono.
export const isCode = (label: string) => /^[A-Za-z_][\w.]*(\([^()]*\))?$/.test(label) && /_|[a-z][A-Z]|\(\)/.test(label);
