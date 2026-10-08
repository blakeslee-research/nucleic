// A small offline synthesiser for the score: every voice writes straight into a stereo dry bus
// and a reverb send, which a Freeverb-style hall then folds back in. No dependencies, and
// deterministic (seeded noise), so the same timeline always renders the same WAV.

export const SR = 48000;

export const hz = (midi: number) => 440 * 2 ** ((midi - 69) / 12);

/** Equal-power pan, -1 (left) … 1 (right). */
const panGains = (pan: number): [number, number] => {
  const a = ((Math.max(-1, Math.min(1, pan)) + 1) * Math.PI) / 4;
  return [Math.cos(a), Math.sin(a)];
};

const rng = (seed: number) => {
  let s = seed >>> 0 || 1;
  return () => {
    s ^= s << 13;
    s ^= s >>> 17;
    s ^= s << 5;
    return ((s >>> 0) / 4294967296) * 2 - 1;
  };
};

/** Simper's TPT state-variable filter; set() is cheap enough to call every few samples. */
class SVF {
  private ic1 = 0;
  private ic2 = 0;
  private a1 = 0;
  private a2 = 0;
  private a3 = 0;
  private k = 1;
  set(cutoff: number, q = 0.7) {
    const g = Math.tan((Math.PI * Math.min(cutoff, SR * 0.45)) / SR);
    this.k = 1 / q;
    this.a1 = 1 / (1 + g * (g + this.k));
    this.a2 = g * this.a1;
    this.a3 = g * this.a2;
  }
  /** Returns [low, band]. */
  tick(v0: number): [number, number] {
    const v3 = v0 - this.ic2;
    const v1 = this.a1 * this.ic1 + this.a2 * v3;
    const v2 = this.ic2 + this.a2 * this.ic1 + this.a3 * v3;
    this.ic1 = 2 * v1 - this.ic1;
    this.ic2 = 2 * v2 - this.ic2;
    return [v2, v1];
  }
}

const polyBlep = (t: number, dt: number) => {
  if (t < dt) {
    const x = t / dt;
    return x + x - x * x - 1;
  }
  if (t > 1 - dt) {
    const x = (t - 1) / dt;
    return x * x + x + x + 1;
  }
  return 0;
};

export class Bus {
  readonly length: number;
  readonly L: Float32Array;
  readonly R: Float32Array;
  readonly sendL: Float32Array;
  readonly sendR: Float32Array;
  constructor(seconds: number) {
    this.length = Math.ceil(seconds * SR);
    this.L = new Float32Array(this.length);
    this.R = new Float32Array(this.length);
    this.sendL = new Float32Array(this.length);
    this.sendR = new Float32Array(this.length);
  }

  /**
   * Writes a voice: `fn(i)` returns the mono sample at offset i (samples from `at`), `pan(i)` its
   * position. `send` is the share that also goes to the hall.
   */
  write(at: number, samples: number, fn: (i: number) => number, pan: number | ((i: number) => number), send: number) {
    const start = Math.round(at * SR);
    const fixed = typeof pan === 'number' ? panGains(pan) : null;
    for (let i = 0; i < samples; i++) {
      const n = start + i;
      if (n < 0) continue;
      if (n >= this.length) break;
      const v = fn(i);
      const [gl, gr] = fixed ?? panGains((pan as (i: number) => number)(i));
      this.L[n] += v * gl;
      this.R[n] += v * gr;
      this.sendL[n] += v * gl * send;
      this.sendR[n] += v * gr * send;
    }
  }
}

// --- Voices -------------------------------------------------------------------------------

export type NoteOpts = {at: number; midi: number; vel: number; pan: number; decay?: number; bright?: number; send?: number};

/** A soft FM bell: a mostly harmonic modulator with a touch of inharmonic shimmer. */
export const bell = (bus: Bus, {at, midi, vel, pan, decay = 2.4, bright = 1, send = 0.55}: NoteOpts) => {
  const f = hz(midi);
  const len = Math.ceil((decay * 2.2 + 0.05) * SR);
  bus.write(
    at,
    len,
    (i) => {
      const t = i / SR;
      const env = Math.min(1, t / 0.004) * Math.exp(-t / (decay * 0.45));
      const index = bright * (1.6 * Math.exp(-t * 4) + 0.25);
      const mod = Math.sin(2 * Math.PI * f * 2 * t) * index + 0.18 * bright * Math.sin(2 * Math.PI * f * 3.51 * t) * Math.exp(-t * 6);
      return vel * 0.3 * env * Math.sin(2 * Math.PI * f * t + mod);
    },
    pan,
    send,
  );
};

/** A short mallet pluck, rounder and drier than the bell. */
export const pluck = (bus: Bus, {at, midi, vel, pan, decay = 0.55, bright = 1, send = 0.35}: NoteOpts) => {
  const f = hz(midi);
  const len = Math.ceil((decay * 3 + 0.02) * SR);
  bus.write(
    at,
    len,
    (i) => {
      const t = i / SR;
      const env = Math.min(1, t / 0.002) * Math.exp(-t / (decay * 0.4));
      const mod = Math.sin(2 * Math.PI * f * 4 * t) * 1.1 * bright * Math.exp(-t * 28);
      return vel * 0.3 * env * Math.sin(2 * Math.PI * f * t + mod);
    },
    pan,
    send,
  );
};

/** A tiny glass tick, for padlocks sealing and records being written. */
export const tick = (bus: Bus, {at, midi, vel, pan, decay = 0.05, send = 0.5}: NoteOpts) => {
  const f = hz(midi);
  const noise = rng(Math.round(at * 1e4) + midi);
  const len = Math.ceil((decay * 6 + 0.01) * SR);
  bus.write(
    at,
    len,
    (i) => {
      const t = i / SR;
      const env = Math.min(1, t / 0.0008) * Math.exp(-t / decay);
      return vel * 0.22 * env * (Math.sin(2 * Math.PI * f * t) + 0.25 * noise() * Math.exp(-t * 400));
    },
    pan,
    send,
  );
};

export type GlideOpts = {
  at: number;
  dur: number;
  /** Pitch, loudness (0–1) and position as functions of u, 0→1 across `dur`. */
  midi: (u: number) => number;
  amp: (u: number) => number;
  pan: (u: number) => number;
  vel: number;
  send?: number;
  /** Seconds the tone rings on after `dur`, at its last pitch and position. */
  tail?: number;
};

/** A sustained tone that follows a path: tokens travelling, sessions moving, links drawing. */
export const glide = (bus: Bus, {at, dur, midi, amp, pan, vel, send = 0.6, tail = 0}: GlideOpts) => {
  const n = Math.ceil((dur + tail) * SR);
  const durN = dur * SR;
  let phase = 0;
  let a = 0;
  const endAmp = amp(1);
  bus.write(
    at,
    n,
    (i) => {
      const u = Math.min(1, i / durN);
      const t = i / SR;
      const f = hz(midi(u)) * (1 + 0.0025 * Math.sin(2 * Math.PI * 5.1 * t));
      phase += f / SR;
      phase -= Math.floor(phase);
      // Smoothed so stepwise amp curves (blinks, gates) don't click.
      const target = i < durN ? amp(u) : endAmp * Math.exp(-(i - durN) / SR / Math.max(0.01, tail * 0.35));
      a += (target - a) * 0.004;
      const x = 2 * Math.PI * phase;
      return vel * 0.22 * a * (Math.sin(x) + 0.22 * Math.sin(2 * x) + 0.06 * Math.sin(3 * x));
    },
    (i) => pan(Math.min(1, i / durN)),
    send,
  );
};

export type SwellOpts = {at: number; dur: number; hz: (u: number) => number; amp: (u: number) => number; pan: (u: number) => number; vel: number; q?: number; send?: number};

/** Band-passed air: boxes drawing on, the view diving, a session coming back up. */
export const swell = (bus: Bus, {at, dur, hz: center, amp, pan, vel, q = 2.2, send = 0.8}: SwellOpts) => {
  const n = Math.ceil(dur * SR);
  const noise = rng(Math.round(at * 977) + 7);
  const f = new SVF();
  bus.write(
    at,
    n,
    (i) => {
      const u = i / n;
      if (i % 16 === 0) f.set(center(u), q);
      return vel * 0.5 * amp(u) * f.tick(noise())[1];
    },
    (i) => pan(i / n),
    send,
  );
};

/** A soft, low thump: a lid closing, a data center going dark. */
export const thud = (bus: Bus, {at, vel, pan, midi = 31}: {at: number; vel: number; pan: number; midi?: number}) => {
  const f0 = hz(midi);
  const noise = rng(Math.round(at * 331) + 3);
  const lp = new SVF();
  lp.set(220, 0.7);
  let phase = 0;
  bus.write(
    at,
    Math.ceil(1.4 * SR),
    (i) => {
      const t = i / SR;
      phase += (f0 * (1 + 0.6 * Math.exp(-t * 18))) / SR;
      const body = Math.sin(2 * Math.PI * phase) * Math.exp(-t * 4.5);
      const knock = lp.tick(noise())[0] * Math.exp(-t * 40);
      return vel * 0.55 * Math.min(1, t / 0.003) * (body + 0.8 * knock);
    },
    pan,
    0.25,
  );
};

export type PadOpts = {
  at: number;
  dur: number;
  chord: number[];
  vel: number;
  /** Low-pass cutoff in Hz, as a function of seconds since `at`. */
  cutoff: (t: number) => number;
  /** Extra loudness shaping (0–1), as a function of seconds since `at`. */
  level?: (t: number) => number;
  fadeIn?: number;
  fadeOut?: number;
  /** Stereo spread of the chord's voices, 0–1. */
  width?: number;
  seed?: number;
};

/** The bed: detuned saws under a slow low-pass, voices spread across the field. */
export const pad = (bus: Bus, {at, dur, chord, vel, cutoff, level = () => 1, fadeIn = 1.2, fadeOut = 1.2, width = 0.7, seed = 1}: PadOpts) => {
  const n = Math.ceil((dur + fadeOut) * SR);
  const r = rng(seed);
  // Two detuned saws per note, each with its own drift.
  const oscs = chord.flatMap((m, v) =>
    [-1, 1].map((side) => ({
      f: hz(m) * 2 ** ((side * (5 + 3 * Math.abs(r()))) / 1200),
      phase: Math.abs(r()),
      pan: (chord.length > 1 ? (v / (chord.length - 1)) * 2 - 1 : 0) * width * 0.8 + side * width * 0.15,
      // Lower voices sit a little louder, like an orchestral voicing.
      gain: 1 / (1 + v * 0.18),
      lfo: 0.07 + 0.05 * Math.abs(r()),
      lfoPhase: Math.abs(r()) * 6.28,
    })),
  );
  const gains = oscs.map((o) => panGains(o.pan));
  const fl = new SVF();
  const fr = new SVF();
  const norm = 1 / Math.sqrt(oscs.length);
  const start = Math.round(at * SR);
  for (let i = 0; i < n; i++) {
    const idx = start + i;
    if (idx >= bus.length) break;
    const t = i / SR;
    if (i % 32 === 0) {
      const c = cutoff(Math.min(t, dur));
      fl.set(c, 0.8);
      fr.set(c * 1.04, 0.8);
    }
    let l = 0;
    let rr = 0;
    for (let k = 0; k < oscs.length; k++) {
      const o = oscs[k];
      const dt = o.f / SR;
      o.phase += dt;
      if (o.phase >= 1) o.phase -= 1;
      const s = (2 * o.phase - 1 - polyBlep(o.phase, dt)) * o.gain * (0.8 + 0.2 * Math.sin(2 * Math.PI * o.lfo * t + o.lfoPhase));
      l += s * gains[k][0];
      rr += s * gains[k][1];
    }
    const envIn = fadeIn > 0 ? Math.min(1, t / fadeIn) : 1;
    const envOut = t > dur ? Math.max(0, 1 - (t - dur) / fadeOut) : 1;
    const env = (envIn * envIn * (3 - 2 * envIn)) * (envOut * envOut * (3 - 2 * envOut)) * level(Math.min(t, dur));
    if (idx < 0) {
      fl.tick(l);
      fr.tick(rr);
      continue;
    }
    const g = vel * 0.16 * norm * env;
    const L = fl.tick(l)[0] * g;
    const R = fr.tick(rr)[0] * g;
    bus.L[idx] += L;
    bus.R[idx] += R;
    bus.sendL[idx] += L * 0.6;
    bus.sendR[idx] += R * 0.6;
  }
};

// --- Hall and master ------------------------------------------------------------------------

class Comb {
  private buf: Float32Array;
  private i = 0;
  private store = 0;
  constructor(size: number, private feedback: number, private damp: number) {
    this.buf = new Float32Array(size);
  }
  tick(x: number) {
    const y = this.buf[this.i];
    this.store = y * (1 - this.damp) + this.store * this.damp;
    this.buf[this.i] = x + this.store * this.feedback;
    if (++this.i >= this.buf.length) this.i = 0;
    return y;
  }
}

class Allpass {
  private buf: Float32Array;
  private i = 0;
  constructor(size: number) {
    this.buf = new Float32Array(size);
  }
  tick(x: number) {
    const b = this.buf[this.i];
    this.buf[this.i] = x + b * 0.5;
    if (++this.i >= this.buf.length) this.i = 0;
    return b - x;
  }
}

/** Freeverb's tunings, rescaled to 48 kHz, with a pre-delay so attacks stay clear. */
const hall = (inL: Float32Array, inR: Float32Array, {room = 0.9, damp = 0.35, predelay = 0.03} = {}) => {
  const s = SR / 44100;
  const combs = [1116, 1188, 1277, 1356, 1422, 1491, 1557, 1617];
  const aps = [556, 441, 341, 225];
  const fb = room * 0.28 + 0.7;
  const mk = (spread: number) => ({
    c: combs.map((n) => new Comb(Math.round((n + spread) * s), fb, damp)),
    a: aps.map((n) => new Allpass(Math.round((n + spread) * s))),
  });
  const chans = [mk(0), mk(23)];
  const pre = Math.round(predelay * SR);
  const outL = new Float32Array(inL.length);
  const outR = new Float32Array(inR.length);
  [inL, inR].forEach((input, ch) => {
    const {c, a} = chans[ch];
    const out = ch ? outR : outL;
    for (let i = 0; i < input.length; i++) {
      const x = (i >= pre ? input[i - pre] : 0) * 0.015;
      let y = 0;
      for (const comb of c) y += comb.tick(x);
      for (const ap of a) y = ap.tick(y);
      out[i] = y;
    }
  });
  return [outL, outR];
};

/**
 * Hall, gentle high-pass, a soft ceiling, then normalise to `peakDb` and fade the last
 * `fadeOut` seconds. Returns interleaved-ready channels.
 */
export const master = (bus: Bus, {wet = 1.0, peakDb = -1.5, fadeOut = 0.6} = {}) => {
  const [rl, rr] = hall(bus.sendL, bus.sendR);
  const L = new Float32Array(bus.length);
  const R = new Float32Array(bus.length);
  // One-pole high-pass at ~28 Hz keeps the sub out of the VO's way and off small speakers.
  const a = Math.exp((-2 * Math.PI * 28) / SR);
  let pl = 0;
  let pr = 0;
  let hl = 0;
  let hr = 0;
  let peak = 0;
  for (let i = 0; i < bus.length; i++) {
    const xl = bus.L[i] + rl[i] * wet;
    const xr = bus.R[i] + rr[i] * wet;
    hl = a * (hl + xl - pl);
    hr = a * (hr + xr - pr);
    pl = xl;
    pr = xr;
    L[i] = Math.tanh(hl * 1.2) / 1.2;
    R[i] = Math.tanh(hr * 1.2) / 1.2;
    peak = Math.max(peak, Math.abs(L[i]), Math.abs(R[i]));
  }
  const g = 10 ** (peakDb / 20) / (peak || 1);
  const fadeN = Math.round(fadeOut * SR);
  let sum = 0;
  for (let i = 0; i < bus.length; i++) {
    const f = i > bus.length - fadeN ? (bus.length - i) / fadeN : 1;
    L[i] *= g * f;
    R[i] *= g * f;
    sum += L[i] * L[i] + R[i] * R[i];
  }
  return {L, R, rmsDb: 10 * Math.log10(sum / (2 * bus.length) || 1e-12)};
};

/** 16-bit PCM WAV with TPDF dither. */
export const wav = (L: Float32Array, R: Float32Array) => {
  const n = L.length;
  const buf = Buffer.alloc(44 + n * 4);
  buf.write('RIFF', 0);
  buf.writeUInt32LE(36 + n * 4, 4);
  buf.write('WAVEfmt ', 8);
  buf.writeUInt32LE(16, 16);
  buf.writeUInt16LE(1, 20);
  buf.writeUInt16LE(2, 22);
  buf.writeUInt32LE(SR, 24);
  buf.writeUInt32LE(SR * 4, 28);
  buf.writeUInt16LE(4, 32);
  buf.writeUInt16LE(16, 34);
  buf.write('data', 36);
  buf.writeUInt32LE(n * 4, 40);
  const r = rng(12345);
  const q = (x: number) => Math.max(-32768, Math.min(32767, Math.round(x * 32767 + (r() + r()) * 0.5)));
  for (let i = 0; i < n; i++) {
    buf.writeInt16LE(q(L[i]), 44 + i * 4);
    buf.writeInt16LE(q(R[i]), 46 + i * 4);
  }
  return buf;
};
