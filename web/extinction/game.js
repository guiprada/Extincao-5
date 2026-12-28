// game.js — full game trace-based playback for Extincao-5.
//
// Loads fixtures/full_trace/trace.json and replays each tick in order,
// looping indefinitely. The player resets at player_caught events, ghosts
// follow their recorded positions.

export class GameState {
  constructor(trace) {
    this._trace   = trace;
    this._tick    = -1;  // -1 = initial state (before first step)
    this._nTicks  = trace.frames.length;
    this._meta    = trace.meta;
    this._events  = {};  // tick -> array of event strings
    for (const ev of trace.events) {
      (this._events[ev.tick] || (this._events[ev.tick] = [])).push(ev.type);
    }
    this._catchCount = 0;
  }

  get tick()       { return this._tick; }
  get meta()       { return this._meta; }
  get grid()       { return this._trace.grid; }
  get catchCount() { return this._catchCount; }

  // Current frame state (or init state before first step).
  get frame() {
    return this._tick < 0
      ? this._meta.init
      : this._trace.frames[this._tick];
  }

  // Advance one tick. Returns the new frame.
  step() {
    this._tick++;
    if (this._tick >= this._nTicks) this._tick = 0;

    const evs = this._events[this._tick + 1];  // events use 1-based ticks
    if (evs) {
      for (const e of evs) {
        if (e === "player_caught") this._catchCount++;
      }
    }
    return this.frame;
  }

  reset() {
    this._tick       = -1;
    this._catchCount = 0;
  }
}

export async function loadTrace(url) {
  const r = await fetch(url);
  if (!r.ok) throw new Error(`trace HTTP ${r.status}: ${url}`);
  return r.json();
}
