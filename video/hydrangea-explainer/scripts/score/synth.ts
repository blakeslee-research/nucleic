// A small offline synthesiser for the score: every voice writes straight into a stereo dry bus
// and a reverb send, which a Freeverb-style hall then folds back in. No dependencies, and
// deterministic (seeded noise), so the same timeline always renders the same file.

import {createHash} from 'node:crypto';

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

/**
 * Register-dependent loudness: anything above E5 comes in progressively quieter (about 0.8 dB a
 * semitone), so high notes read as sparkle rather than as calls for attention, and stay out of
 * the narration's presence range.
 */
const tame = (midi: number) => (midi <= 76 ? 1 : 10 ** ((-0.8 * (midi - 76)) / 20));

export type NoteOpts = {at: number; midi: number; vel: number; pan: number; decay?: number; bright?: number; send?: number};

/** A soft FM bell: a mostly harmonic modulator, a slow-ish attack, and little shimmer. */
export const bell = (bus: Bus, {at, midi, vel, pan, decay = 2.4, bright = 0.55, send = 0.6}: NoteOpts) => {
  const f = hz(midi);
  const g = vel * 0.3 * tame(midi);
  // Higher notes are drawn with fewer upper partials.
  const b = bright * Math.min(1, tame(midi) * 1.4);
  const len = Math.ceil((decay * 2.2 + 0.05) * SR);
  bus.write(
    at,
    len,
    (i) => {
      const t = i / SR;
      const env = Math.min(1, t / 0.015) * Math.exp(-t / (decay * 0.45));
      const index = b * (1.4 * Math.exp(-t * 5) + 0.2);
      const mod = Math.sin(2 * Math.PI * f * 2 * t) * index + 0.08 * b * Math.sin(2 * Math.PI * f * 3.51 * t) * Math.exp(-t * 6);
      return g * env * Math.sin(2 * Math.PI * f * t + mod);
    },
    pan,
    send,
  );
};

/** A short, round mallet pluck. */
export const pluck = (bus: Bus, {at, midi, vel, pan, decay = 0.55, bright = 0.6, send = 0.45}: NoteOpts) => {
  const f = hz(midi);
  const g = vel * 0.3 * tame(midi);
  const len = Math.ceil((decay * 3 + 0.02) * SR);
  bus.write(
    at,
    len,
    (i) => {
      const t = i / SR;
      const env = Math.min(1, t / 0.008) * Math.exp(-t / (decay * 0.4));
      const mod = Math.sin(2 * Math.PI * f * 4 * t) * 0.9 * bright * Math.exp(-t * 28);
      return g * env * Math.sin(2 * Math.PI * f * t + mod);
    },
    pan,
    send,
  );
};

/** A tiny, soft "tink": a pure tone with a short ring, mostly heard through the hall. */
export const tick = (bus: Bus, {at, midi, vel, pan, decay = 0.08, send = 0.7}: NoteOpts) => {
  const f = hz(midi);
  const g = vel * 0.22 * tame(midi);
  const len = Math.ceil((decay * 6 + 0.01) * SR);
  bus.write(
    at,
    len,
    (i) => {
      const t = i / SR;
      return g * Math.min(1, t / 0.004) * Math.exp(-t / decay) * Math.sin(2 * Math.PI * f * t);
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
      const m = midi(u);
      const f = hz(m) * (1 + 0.0025 * Math.sin(2 * Math.PI * 5.1 * t));
      phase += f / SR;
      phase -= Math.floor(phase);
      // Smoothed so stepwise amp curves (blinks, gates) don't click.
      const target = i < durN ? amp(u) : endAmp * Math.exp(-(i - durN) / SR / Math.max(0.01, tail * 0.35));
      a += (target - a) * 0.004;
      const x = 2 * Math.PI * phase;
      return vel * 0.22 * tame(m) * a * (Math.sin(x) + 0.15 * Math.sin(2 * x) + 0.03 * Math.sin(3 * x));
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

/** Simper's bell EQ on the TPT SVF: `db` of cut or boost around `center`. */
const peaking = (center: number, q: number, db: number) => {
  const f = new SVF();
  const A = 10 ** (db / 40);
  f.set(center, q * A);
  const k = 1 / (q * A);
  return (x: number) => x + k * (A * A - 1) * f.tick(x)[1];
};

/** A one-pole high shelf: everything above `corner` scaled by `db`. */
const highShelf = (corner: number, db: number) => {
  const a = Math.exp((-2 * Math.PI * corner) / SR);
  const g = 10 ** (db / 20);
  let lp = 0;
  return (x: number) => {
    lp = x + a * (lp - x);
    return lp + g * (x - lp);
  };
};

/**
 * Hall, gentle high-pass, the narration's space carved out (a broad dip where speech is most
 * intelligible, a softened top), a soft ceiling, then normalise to `peakDb` and fade the last
 * `fadeOut` seconds.
 */
export const master = (bus: Bus, {wet = 1.0, peakDb = -1.5, fadeOut = 0.6} = {}) => {
  const [rl, rr] = hall(bus.sendL, bus.sendR);
  const L = new Float32Array(bus.length);
  const R = new Float32Array(bus.length);
  // One-pole high-pass at ~28 Hz keeps the sub out of the VO's way and off small speakers.
  const a = Math.exp((-2 * Math.PI * 28) / SR);
  const carve = [0, 1].map(() => {
    const presence = peaking(2800, 0.7, -6);
    const air = highShelf(6000, -4);
    return (x: number) => air(presence(x));
  });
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
    L[i] = Math.tanh(carve[0](hl) * 1.2) / 1.2;
    R[i] = Math.tanh(carve[1](hr) * 1.2) / 1.2;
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

/** Quantises to 16 bits with TPDF dither. */
export const pcm16 = (L: Float32Array, R: Float32Array): [Int16Array, Int16Array] => {
  const r = rng(12345);
  const q = (x: number) => Math.max(-32768, Math.min(32767, Math.round(x * 32767 + (r() + r()) * 0.5)));
  const l = new Int16Array(L.length);
  const rr = new Int16Array(R.length);
  for (let i = 0; i < L.length; i++) {
    l[i] = q(L[i]);
    rr[i] = q(R[i]);
  }
  return [l, rr];
};

// --- FLAC -----------------------------------------------------------------------------------
// A minimal lossless encoder (RFC 9639): fixed 4096-sample blocks, independent channels, each
// subframe coded with whichever fixed predictor (order 0–4) leaves the smallest residual, as
// one Rice partition. Remotion's bundled ffmpeg can read FLAC but not write it.

const crcTable = (poly: number, bits: number) =>
  Array.from({length: 256}, (_, i) => {
    const top = 1 << (bits - 1);
    let c = i << (bits - 8);
    for (let k = 0; k < 8; k++) c = c & top ? (c << 1) ^ poly : c << 1;
    return c & ((1 << bits) - 1);
  });
const CRC8 = crcTable(0x07, 8);
const CRC16 = crcTable(0x8005, 16);

class BitWriter {
  private buf = new Uint8Array(1 << 20);
  length = 0;
  private acc = 0;
  private n = 0;
  private push(b: number) {
    if (this.length === this.buf.length) {
      const grown = new Uint8Array(this.buf.length * 2);
      grown.set(this.buf);
      this.buf = grown;
    }
    this.buf[this.length++] = b;
  }
  /** Writes the low `bits` of `v` (two's complement for negatives), most significant first. */
  write(v: number, bits: number) {
    if (bits > 16) {
      this.write(Math.floor(v / 65536), bits - 16);
      this.write(v & 0xffff, 16);
      return;
    }
    this.acc = (this.acc << bits) | (v & ((1 << bits) - 1));
    this.n += bits;
    while (this.n >= 8) {
      this.n -= 8;
      this.push((this.acc >>> this.n) & 0xff);
    }
    this.acc &= (1 << this.n) - 1;
  }
  unary(q: number) {
    for (; q >= 16; q -= 16) this.write(0, 16);
    this.write(1, q + 1);
  }
  align() {
    if (this.n) this.write(0, 8 - this.n);
  }
  crc(from: number, table: number[], bits: number) {
    let c = 0;
    for (let i = from; i < this.length; i++) c = ((c << 8) ^ table[((c >>> (bits - 8)) ^ this.buf[i]) & 0xff]) & ((1 << bits) - 1);
    return c;
  }
  bytes() {
    return this.buf.subarray(0, this.length);
  }
}

const residual = (x: Int16Array, order: number) => {
  const r = new Int32Array(x.length - order);
  for (let i = order; i < x.length; i++) {
    const a = x[i];
    const b = x[i - 1];
    const c = x[i - 2];
    const d = x[i - 3];
    r[i - order] = order === 0 ? a : order === 1 ? a - b : order === 2 ? a - 2 * b + c : order === 3 ? a - 3 * b + 3 * c - d : a - 4 * b + 6 * c - 4 * d + x[i - 4];
  }
  return r;
};

const subframe = (w: BitWriter, x: Int16Array) => {
  let best = {order: 0, u: new Uint32Array(0), sum: Infinity};
  for (let order = 0; order <= Math.min(4, x.length - 1); order++) {
    const r = residual(x, order);
    const u = new Uint32Array(r.length);
    let sum = 0;
    for (let i = 0; i < r.length; i++) sum += u[i] = r[i] >= 0 ? 2 * r[i] : -2 * r[i] - 1;
    if (sum < best.sum) best = {order, u, sum};
  }
  let k = 0;
  let cost = Infinity;
  for (let p = 0; p <= 14; p++) {
    let c = 0;
    for (let i = 0; i < best.u.length; i++) c += (best.u[i] >>> p) + 1 + p;
    if (c < cost) [k, cost] = [p, c];
  }
  w.write(0, 1);
  w.write(0b001000 | best.order, 6);
  w.write(0, 1);
  for (let i = 0; i < best.order; i++) w.write(x[i], 16);
  w.write(0, 2); // 4-bit Rice parameters
  w.write(0, 4); // one partition
  w.write(k, 4);
  for (let i = 0; i < best.u.length; i++) {
    w.unary(best.u[i] >>> k);
    if (k) w.write(best.u[i] & ((1 << k) - 1), k);
  }
};

const BLOCK = 4096;

/** 48 kHz, 16-bit stereo FLAC. */
export const flac = ([L, R]: [Int16Array, Int16Array]) => {
  const w = new BitWriter();
  const total = L.length;
  for (const ch of 'fLaC') w.write(ch.charCodeAt(0), 8);
  w.write(1, 1); // last metadata block
  w.write(0, 7); // STREAMINFO
  w.write(34, 24);
  w.write(BLOCK, 16);
  w.write(BLOCK, 16);
  w.write(0, 24); // frame sizes unknown
  w.write(0, 24);
  w.write(SR, 20);
  w.write(1, 3); // two channels
  w.write(15, 5); // 16 bits
  w.write(0, 4);
  w.write(total, 32);
  const interleaved = new Int16Array(total * 2);
  for (let i = 0; i < total; i++) [interleaved[2 * i], interleaved[2 * i + 1]] = [L[i], R[i]];
  for (const b of createHash('md5').update(new Uint8Array(interleaved.buffer)).digest()) w.write(b, 8);

  for (let frame = 0, at = 0; at < total; frame++, at += BLOCK) {
    const n = Math.min(BLOCK, total - at);
    const start = w.length;
    w.write(0b11111111111110, 14);
    w.write(0, 2); // reserved, fixed block size
    w.write(n === BLOCK ? 0b1100 : 0b0111, 4);
    w.write(0b1010, 4); // 48 kHz
    w.write(0b0001, 4); // left, right
    w.write(0b100, 3); // 16 bits
    w.write(0, 1);
    const num = frame < 0x80 ? [frame] : frame < 0x800 ? [0xc0 | (frame >> 6), 0x80 | (frame & 0x3f)] : [0xe0 | (frame >> 12), 0x80 | ((frame >> 6) & 0x3f), 0x80 | (frame & 0x3f)];
    for (const b of num) w.write(b, 8);
    if (n !== BLOCK) w.write(n - 1, 16);
    w.write(w.crc(start, CRC8, 8), 8);
    subframe(w, L.subarray(at, at + n));
    subframe(w, R.subarray(at, at + n));
    w.align();
    w.write(w.crc(start, CRC16, 16), 16);
  }
  return w.bytes();
};
