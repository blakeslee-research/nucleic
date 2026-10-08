import {Easing, interpolate} from 'remotion';
import {MESH, MESH_LINKS, lockPoint, type DeviceKind, type Point} from '../../src/components/Diagram';
import {CENTER, CLOUDS, CLOUD_LINKS, SCALE} from '../../src/scenes/Boundary';
import * as closing from '../../src/scenes/Closing';
import * as gate from '../../src/scenes/Gate';
import * as heal from '../../src/scenes/Heal';
import {ORDER} from '../../src/scenes/Mesh';
import * as sandbox from '../../src/scenes/Sandbox';
import * as scale from '../../src/scenes/Scale';
import * as send from '../../src/scenes/Send';
import {LATTICE, ROWS} from '../../src/scenes/Whole';
import {FPS} from '../../src/theme';
import type {Beat, CutId, SceneId} from '../../src/timeline';
import {bell, glide, pad, pluck, swell, thud, tick, type Bus} from './synth';

// The cue sheet: what each scene sounds like, timed off the same constants the scene animates
// on (imported where the scene exports them, mirrored with a pointer where they're inline), so
// every sound lands on the frame its picture does and a retimed beat retimes the score.
//
// It sits under narration, so the link to the picture is meant to be felt rather than noticed:
// the chords carry the story, and the individual sounds are quiet hints at what moves. Nothing
// loops, nothing alarms, and high notes are tamed (see synth.ts).
//
// The musical rules that make it read as one piece:
// - Each machine has its own pitch, kept in every scene, on the D major pentatonic:
//   laptop A, desktop F♯, server D (home: whatever lands on the server resolves), phone B.
// - Anything that travels (a link drawing, a chat, a session, a copy, a request) is a soft tone
//   that glides from its source's pitch to its destination's, panned along its path, as loud
//   as the token is visible.
// - Arrivals are mallet plucks, settled states are bells, and every green tick is the same
//   "ok" bell: the receiving machine's pitch with its fifth just audible above it.
// - Each scene holds one chord (a few hold two or three) that changes on the cut; the picture's
//   dramatic arc is the harmonic arc: home (D) → a laptop closing (Bm) → the mesh (G) → a
//   failure (Em, then a darker C) resolving home when the server takes over (D) → … → the end
//   card (A → D).

const NOTE: Record<DeviceKind, number> = {laptop: 81, desktop: 78, server: 74, phone: 71};
/** The seven florets of the mark, opening. */
const BLOOM = [62, 66, 69, 73, 76, 78, 81];
/** The laptop at work: a few chord tones, played once through rather than looped. */
const WORK = [71, 74, 78, 76, 74];
/** usePop springs read as landed a few frames in. */
const LAND = 0.05;
/** Matches Cut.tsx: each scene runs this many frames past its slot. */
const OVERLAP = 8;

const ease = Easing.bezier(0.2, 0.7, 0.2, 1); // anim.ts useProgress default
const inOut = Easing.bezier(0.45, 0, 0.25, 1); // the scenes' travel / pan / dive ease
const lerp = (a: number, b: number, t: number) => a + (b - a) * t;
/** Diagram x (0–640) to a stereo position, kept inside ±0.7 so nothing hard-pans. */
const panX = (x: number) => Math.max(-0.75, Math.min(0.75, ((x / 640) * 2 - 1) * 0.7));
/** The visible opacity of a travelling token, which the scenes all draw as min(1, sin(πt)·k). */
const visible = (u: number, k = 2.5) => Math.min(1, Math.max(0, Math.sin(Math.PI * u) * k));

export type Scene = {beat: Beat; cut: CutId; start: number; len: number; frames: number; prev?: Beat; next?: Beat};

/** Timing helpers for one scene; `span` is how many seconds a whole (1.0) of its fractions lasts. */
const timing = (s: Scene, span = s.len) => {
  const at = (frac: number) => s.start + frac * span;
  const p =
    (from: number, to: number, easing: (t: number) => number = ease) =>
    (abs: number) =>
      interpolate(abs, [at(from), at(to)], [0, 1], {extrapolateLeft: 'clamp', extrapolateRight: 'clamp', easing});
  /** First moment a rising progress curve reaches `level`. */
  const when = (curve: (abs: number) => number, level: number, from: number, to: number) => {
    for (let t = at(from); t <= at(to); t += 0.002) if (curve(t) >= level) return t;
    return at(to);
  };
  /** Frames, from the scene's start, at which a looping 0→1 traffic phase crosses `cross`. */
  const loop = (period: number, offset: number, cross = 0.5, frameOffset = 0) => {
    const out: number[] = [];
    for (let n = -2; ; n++) {
      const f = period * (n + cross - offset) - frameOffset;
      if (f >= s.frames + OVERLAP) break;
      if (f >= 0) out.push(s.start + f / FPS);
    }
    return out;
  };
  return {at, p, when, loop, end: s.start + s.len};
};

/** The scene's bed: begins just before the cut and hands over across the 8-frame dissolve. */
const bed = (bus: Bus, chord: number[], from: number, to: number, cutoff: (abs: number) => number, extra: Partial<Parameters<typeof pad>[1]> = {}) =>
  pad(bus, {
    at: from - 0.15,
    dur: to - from + 0.15,
    chord,
    vel: 1,
    cutoff: (t) => cutoff(from - 0.15 + t),
    fadeIn: 0.7,
    fadeOut: 1.1,
    seed: Math.round(from * 100) + chord[0],
    ...extra,
    level: extra.level ? (t) => extra.level!(from - 0.15 + t) : undefined,
  });

const ok = (bus: Bus, at: number, midi: number, pan: number, vel = 0.26) => {
  bell(bus, {at, midi, vel, pan, decay: 2.6});
  bell(bus, {at: at + 0.08, midi: midi + 7, vel: vel * 0.4, pan, decay: 2.6});
};

const linkGlide = (bus: Bus, a: Point, b: Point, ma: number, mb: number, start: number, dur: number, vel: number, curve: (u: number) => number = ease) =>
  glide(bus, {
    at: start,
    dur,
    midi: (u) => lerp(ma, mb, curve(u)),
    amp: (u) => Math.sin(Math.PI * u) ** 1.2,
    pan: (u) => panX(lerp(a[0], b[0], curve(u))),
    vel,
    tail: 0.25,
  });

// --- Scenes -------------------------------------------------------------------------------

/** Intro.tsx: the mark blooms (0.02–0.38), "Meet Hydrangea" rises (0.22), the maker's mark rises
 *  (0.42) as two lines that slide onto one (0.6–0.84). */
const intro = (bus: Bus, s: Scene) => {
  const {at, p, when, end} = timing(s);
  const bloom = p(0.02, 0.38);
  pad(bus, {at: s.start, dur: s.len, chord: [38, 45, 52, 54, 61], vel: 1, cutoff: (t) => 280 + 1200 * bloom(s.start + t), fadeIn: 1.4, fadeOut: 1.1, seed: 3});
  // One floret per note, from the centre out, on the bloom's own ease (quick, then settling).
  BLOOM.forEach((m, k) => {
    const t = when(bloom, (k + 0.15) / BLOOM.length, 0.02, 0.38);
    bell(bus, {at: t, midi: m, vel: 0.3 - k * 0.015, pan: (k % 2 ? -1 : 1) * (k / 6) * 0.45, decay: 3});
  });
  bell(bus, {at: at(0.22) + 0.04, midi: 50, vel: 0.3, pan: 0, decay: 3.2, bright: 0.4});
  // The maker's two lines are two voices, a fourth and a third away from D, that meet on it.
  const rise = p(0.42, 0.64);
  const merge = p(0.6, 0.84, inOut);
  [69, 78].forEach((m, k) =>
    glide(bus, {
      at: at(0.42),
      dur: end - at(0.42),
      midi: (u) => lerp(m, 74, merge(lerp(at(0.42), end, u))),
      amp: (u) => rise(lerp(at(0.42), end, u)) * 0.75,
      pan: () => (k ? 0.12 : -0.12),
      vel: 0.18,
      tail: 1.2,
    }),
  );
};

/** Hook.tsx: the laptop works until it freezes (0.42), its lid folds shut (0.46–0.66). */
const hook = (bus: Bus, s: Scene) => {
  const {p, at, end} = timing(s);
  const appear = p(0, 0.16);
  const lid = p(0.46, 0.66, Easing.bezier(0.55, 0, 0.35, 1));
  bed(bus, [35, 42, 50, 57, 64], s.start, end, (t) => lerp(1100, 240, lid(t)), {level: (t) => 1 - 0.45 * lid(t)});
  // A few unhurried notes (one every 10 frames) while it works, ending on the frozen frame…
  const freezeAt = Math.round(s.frames * 0.42);
  let k = 0;
  for (let f = 4; f < freezeAt; f += 10, k++) {
    const t = s.start + f / FPS;
    pluck(bus, {at: t, midi: WORK[k % WORK.length], vel: 0.16 * appear(t), pan: 0, decay: 0.5, bright: 0.4});
  }
  // …where the next note hangs, sagging as the lid comes down.
  const held = WORK[k % WORK.length];
  const from = s.start + freezeAt / FPS;
  glide(bus, {
    at: from,
    dur: at(0.66) - from,
    midi: (u) => held - 12 - 2 * lid(lerp(from, at(0.66), u)),
    amp: (u) => 1 - lid(lerp(from, at(0.66), u)) * 0.9,
    pan: () => 0,
    vel: 0.16,
    tail: 0.3,
  });
  thud(bus, {at: at(0.66) - 0.02, vel: 0.3, pan: 0, midi: 33});
};

/** Mesh.tsx: devices pop (0.02 + i·0.07), links draw (0.28 + i·0.06 → +0.18), the mesh goes live (0.62–0.72) and traffic loops every 40 frames. */
const mesh = (bus: Bus, s: Scene) => {
  const {p, at, loop, end} = timing(s);
  const live = p(0.62, 0.72);
  const drawn = p(0.28, 0.76);
  bed(bus, [43, 50, 54, 57, 59], s.start, end, (t) => 420 + 300 * drawn(t) + 1000 * live(t), {level: (t) => 0.85 + 0.15 * live(t)});
  ORDER.forEach((kind, i) => bell(bus, {at: at(0.02 + i * 0.07) + LAND, midi: NOTE[kind], vel: 0.26, pan: panX(MESH[kind].at[0]), decay: 2.2}));
  MESH_LINKS.forEach(([a, b], i) =>
    linkGlide(bus, MESH[a].at, MESH[b].at, NOTE[a] - 12, NOTE[b] - 12, at(0.28 + i * 0.06), 0.18 * s.len, 0.13),
  );
  // Traffic: each link is voiced on one pass in three, staggered so no two coincide, low and
  // dark — about one soft pluck a second.
  MESH_LINKS.forEach(([a, b], i) => {
    const to = i % 2 ? a : b;
    loop(40, i * 0.29).forEach((t, n) => {
      const v = live(t);
      if ((n + i) % 3 === 0 && v > 0.01) pluck(bus, {at: t, midi: NOTE[to] - 12, vel: 0.08 * v, pan: panX(lockPoint(a, b)[0]), decay: 0.45, bright: 0.25, send: 0.7});
    });
  });
};

/** Heal.tsx: heartbeats on the server↔laptop link, the battery dies, the laptop is flagged,
 *  copies stream in, and the server takes over (TAKEOVER) and ticks ok. */
const healScene = (bus: Bus, s: Scene) => {
  const takeoverSeconds = s.beat.cards[1]?.at;
  const span = takeoverSeconds ? takeoverSeconds / heal.TAKEOVER : s.len;
  const {p, at, end} = timing(s, span);
  const D = heal.DETECTED;
  const dead = p(0.16, 0.24);
  const takeOver = p(0.5, 0.58);
  const server = MESH.server.at;
  const laptop = MESH.laptop.at;
  // The failure is told by the harmony rather than by alerts: Em while the laptop fades, a
  // quieter, darker C once it's flagged offline (the only sign of the dropped link), and home to
  // D as the server picks the session up.
  bed(bus, [40, 47, 50, 54, 55], s.start, at(D), (t) => 1000 - 400 * dead(t));
  bed(bus, [36, 43, 52, 55, 59], at(D), at(0.5), () => 520, {level: () => 0.8});
  bed(bus, [38, 45, 54, 57, 64, 66], at(0.5), end, (t) => 700 + 900 * takeOver(t));

  // The laptop's battery gives out: one low note slipping down an octave as its screen dies.
  glide(bus, {at: at(0.16), dur: 0.12 * span, midi: (u) => NOTE.laptop - 12 - 12 * inOut(u), amp: (u) => (1 - u) ** 1.5, pan: () => panX(laptop[0]), vel: 0.1, tail: 0.1});

  // Heartbeats: a soft, low pluck as each probe leaves; the unanswered ones fall quieter.
  heal.BEATS.forEach((b, i) => {
    const from = b.from === 'server' ? server : laptop;
    const m = b.from === 'server' ? NOTE.server : NOTE.laptop;
    pluck(bus, {at: at(b.at), midi: m - 12, vel: b.answered ? 0.1 : 0.07 - i * 0.008, pan: panX(from[0]), decay: 0.5, bright: 0.25});
  });

  // Copies stream into the server, each one a low tone gliding home to D.
  heal.STREAMS.forEach((st) => {
    const from = MESH[st.from].at;
    glide(bus, {
      at: at(st.start),
      dur: heal.STREAM_TRIP * span,
      midi: (u) => lerp(NOTE[st.from], NOTE.server, inOut(u)) - 12,
      amp: (u) => Math.sin(Math.PI * u),
      pan: (u) => panX(lerp(from[0], server[0], inOut(u))),
      vel: 0.1,
    });
  });
  ok(bus, at(0.6) + 0.03, NOTE.server, panX(server[0]), 0.22);
};

/** Send.tsx (an 11 s span of action): chats leave the laptop (JOBS), the session is marked
 *  (INTENT), its route previewed, it moves to the desktop (HANDOFF), lands, and carries straight
 *  on to the server (HOP2). */
const sendScene = (bus: Bus, s: Scene) => {
  const span = send.actionFrames(s.len * FPS) / FPS;
  const {p, at, end} = timing(s, span);
  const handoff = p(send.HANDOFF.start, send.HANDOFF.end, inOut);
  bed(bus, [42, 50, 57, 61, 64], s.start, end, (t) => 800 + 700 * handoff(t));
  const laptop = MESH.laptop.at;
  const desktop = MESH.desktop.at;
  send.JOBS.forEach((job) => {
    const to = MESH[job.to].at;
    glide(bus, {
      at: at(job.start),
      dur: send.TRIP * span,
      midi: (u) => lerp(NOTE.laptop, NOTE[job.to], inOut(u)) - 12,
      amp: (u) => visible(u),
      pan: (u) => panX(lerp(laptop[0], to[0], inOut(u))),
      vel: 0.1,
    });
    pluck(bus, {at: at(job.start + send.TRIP) - 0.04, midi: NOTE[job.to], vel: 0.13, pan: panX(to[0]), decay: 0.5});
  });
  bell(bus, {at: at(send.INTENT) + LAND, midi: NOTE.laptop - 12, vel: 0.18, pan: 0, decay: 1.8});
  // The session itself: a warm voice that carries the laptop's pitch across to the desktop's.
  glide(bus, {
    at: at(send.HANDOFF.start),
    dur: (send.HANDOFF.end - send.HANDOFF.start) * span,
    midi: (u) => lerp(NOTE.laptop, NOTE.desktop, inOut(u)) - 12,
    amp: (u) => visible(u),
    pan: (u) => panX(lerp(laptop[0], desktop[0], inOut(u))),
    vel: 0.24,
    tail: 0.3,
  });
  ok(bus, at(send.HANDOFF.end - 0.02) + 0.03, NOTE.desktop, panX(desktop[0]));
  // Then straight on to the server (HOP2): the same voice, desktop pitch to server pitch.
  const server = MESH.server.at;
  glide(bus, {
    at: at(send.HOP2.start),
    dur: (send.HOP2.end - send.HOP2.start) * span,
    midi: (u) => lerp(NOTE.desktop, NOTE.server, inOut(u)) - 12,
    amp: (u) => visible(u),
    pan: (u) => panX(lerp(desktop[0], server[0], inOut(u))),
    vel: 0.24,
    tail: 0.3,
  });
  ok(bus, at(send.HOP2.end - 0.02) + 0.03, NOTE.server, panX(server[0]));
};

/** Boundary.tsx: the view settles (0–0.22), the mesh box draws (0.16–0.42), the cloud box draws
 *  (0.28–0.52), three cloud VMs pop (0.34 + i·0.05), link up (0.5–0.62, 0.56–0.7) and fill
 *  their copy badges (0.66 + i·0.03). */
const CLOUD_NOTE = [76, 83, 85];
const boundary = (bus: Bus, s: Scene) => {
  const {p, at, end} = timing(s);
  const open = p(0.16, 0.7);
  bed(bus, [43, 50, 57, 59, 61], s.start, end, (t) => 600 + 1100 * open(t));
  // Cloud positions on screen once the picture has settled.
  const screenX = (pt: Point) => CENTER[0] + (pt[0] - 320) * SCALE;
  const meshMid = screenX([320, 0]);
  const cloudMid = screenX([828, 0]);
  swell(bus, {at: at(0.16), dur: 0.26 * s.len, hz: (u) => 400 + 1000 * ease(u), amp: (u) => Math.sin(Math.PI * u), pan: () => panX(meshMid), vel: 0.055});
  swell(bus, {at: at(0.28), dur: 0.24 * s.len, hz: (u) => 600 + 1400 * ease(u), amp: (u) => Math.sin(Math.PI * u), pan: () => panX(cloudMid), vel: 0.055});
  CLOUDS.forEach((c, i) => bell(bus, {at: at(0.34 + i * 0.05) + LAND, midi: CLOUD_NOTE[i], vel: 0.22, pan: panX(screenX(c)), decay: 2.4}));
  CLOUD_LINKS.forEach(([i, j]) => linkGlide(bus, [screenX(CLOUDS[i]), 0], [screenX(CLOUDS[j]), 0], CLOUD_NOTE[i] - 12, CLOUD_NOTE[j] - 12, at(0.5), 0.12 * s.len, 0.07));
  CLOUDS.forEach((c, i) =>
    linkGlide(bus, [screenX(MESH.server.at), 0], [screenX(c), 0], NOTE.server - 12, CLOUD_NOTE[i] - 12, at(0.56), 0.14 * s.len, 0.07),
  );
  // Each cloud's copy badge settles with one faint tink.
  CLOUDS.forEach((c, i) => tick(bus, {at: at(0.72 + i * 0.03), midi: [83, 86, 88][i], vel: 0.12, pan: panX(screenX(c))}));
};

const EM_PENT = [64, 67, 69, 71, 74, 76, 79, 81, 83];

/** Scale.tsx 'grow': the camera pans out (0.04–0.46) as the cloud box grows into a fleet
 *  (0.18–0.5), new VMs arrive outward (arriveAt), and traffic goes live (0.66–0.76). */
const scaleTraffic = (bus: Bus, s: Scene, live: (t: number) => number, cam: (t: number) => {x: number; s: number}, dark: (t: number) => number, frameOffset: number) => {
  const {loop} = timing(s);
  const fleetLinks = scale.FLEET.flatMap((a, i) =>
    scale.FLEET.flatMap((b, j): [number, number][] => {
      if (j <= i) return [];
      const dx = Math.abs(a[0] - b[0]);
      const dy = Math.abs(a[1] - b[1]);
      return (dx === 200 && dy === 124) || (dx === 0 && dy === 248) ? [[i, j]] : [];
    }),
  );
  // Same link order (and so the same pulse phases) as Scale.tsx's traffic.
  const links: [Point, Point, boolean][] = [
    ...fleetLinks.map(([i, j]): [Point, Point, boolean] => [scale.FLEET[i], scale.FLEET[j], scale.siteOf(scale.FLEET[i]) === scale.LOST || scale.siteOf(scale.FLEET[j]) === scale.LOST]),
    ...CLOUDS.map((c): [Point, Point, boolean] => [MESH.server.at, c, false]),
  ];
  // A sparse sample of the fleet's traffic, each voiced link on alternate passes: a low murmur
  // of activity rather than a pattern.
  links.forEach(([a, b, lost], k) => {
    if (k % 5) return;
    const mid = (a[0] + b[0]) / 2;
    const note = EM_PENT[Math.max(0, Math.min(EM_PENT.length - 1, Math.round(((mid - 116) / 1900) * (EM_PENT.length - 1))))] - 12;
    loop(36, k * 0.37, 0.5, frameOffset).forEach((t, n) => {
      const v = live(t) * (lost ? 1 - dark(t) : 1);
      const c = cam(t);
      if ((n + k) % 2 === 0 && v > 0.01) pluck(bus, {at: t, midi: note, vel: 0.07 * v, pan: panX(320 + c.s * (mid - c.x)), decay: 0.45, bright: 0.25, send: 0.7});
    });
  });
};

const scaleScene = (bus: Bus, s: Scene) => {
  const {p, at, end} = timing(s);
  const pan = p(0.04, 0.46, scale.panEase);
  const grow = p(0.18, 0.5, scale.panEase);
  const live = p(0.66, 0.76);
  const cam = (t: number) => ({x: lerp(scale.START.x, scale.END.x, pan(t)), s: lerp(scale.START.s, scale.END.s, pan(t))});
  bed(bus, [40, 47, 54, 55, 62], s.start, end, (t) => 600 + 1200 * grow(t), {width: 1});
  swell(bus, {at: at(0.18), dur: 0.32 * s.len, hz: (u) => 350 + 900 * scale.panEase(u), amp: (u) => Math.sin(Math.PI * u), pan: (u) => 0.35 * (1 - u), vel: 0.05});
  // The fleet arrives outward from the first three VMs, rising in pitch as it spreads.
  for (const pt of scale.FLEET) {
    if (scale.isOriginal(pt)) continue;
    const t = at(scale.arriveAt(pt)) + LAND;
    const d = scale.distance(pt) / scale.FARTHEST;
    const c = cam(t);
    bell(bus, {at: t, midi: EM_PENT[Math.round(d * (EM_PENT.length - 1))], vel: 0.1, pan: panX(320 + c.s * (pt[0] - c.x)), decay: 1.2, bright: 0.35});
  }
  scaleTraffic(bus, s, live, cam, () => 0, 0);
};

/** Scale.tsx 'outage' (OUTAGE): the fleet splits into three regions, agents appear, one VM fails
 *  and its agent hops to a neighbour, then a whole region goes dark and its agents move to the
 *  middle region and land. */
const outage = (bus: Bus, s: Scene) => {
  const {p, at, end} = timing(s);
  const O = scale.OUTAGE;
  // Every agent that moves lands at the end of its own move; the bed resolves on the last.
  const movers = scale.AGENTS.flatMap((a, i) => (a.move && a.to !== undefined ? [{a, i, move: a.move, to: a.to}] : []));
  const landed = Math.max(...movers.map((m) => m.move[1]));
  const split = p(O.split[0], O.split[1]);
  const dark = p(O.dark[0], O.dark[1]);
  const cam = () => ({x: scale.END.x, s: scale.END.s});
  const sx = (x: number) => 320 + scale.END.s * (x - scale.END.x);
  bed(bus, [40, 47, 54, 55, 62], s.start, at(landed), (t) => 1800 - 1000 * dark(t), {width: 1, level: (t) => 1 - 0.3 * dark(t)});
  bed(bus, [43, 50, 54, 59, 62], at(landed), end, (t) => lerp(1100, 1800, p(landed, 1)(t)), {width: 1});
  // One held tone per region, placed where it sits; the lost one goes out with its lights.
  const SITE = [64, 71, 78];
  [0, 1, 2].forEach((site) => {
    const xs = scale.FLEET.filter((pt) => scale.siteOf(pt) === site).map((pt) => pt[0]);
    const x = sx((Math.min(...xs) + Math.max(...xs)) / 2);
    const from = at(O.split[0]) + site * 0.08;
    bell(bus, {at: from, midi: SITE[site], vel: 0.16, pan: panX(x), decay: 1.8});
    glide(bus, {
      at: from,
      dur: end - from,
      midi: () => SITE[site] - 12,
      amp: (u) => split(lerp(from, end, u)) * (site === scale.LOST ? 1 - dark(lerp(from, end, u)) : 1) * 0.5,
      pan: () => panX(x),
      vel: 0.12,
      tail: 0.6,
    });
  });
  const AGENT_NOTE = [69, 71, 74, 76, 78];
  const spot = (vm: number) => sx(scale.FLEET[vm][0] + 34);
  scale.AGENTS.forEach((a, i) => pluck(bus, {at: at(O.agents + i * 0.02) + LAND, midi: AGENT_NOTE[i], vel: 0.13, pan: panX(spot(a.vm)), decay: 0.5}));
  // The mild failure: a soft knock where the one VM drops out.
  thud(bus, {at: at(O.vmFail[0]), vel: 0.14, pan: panX(sx(scale.FLEET[scale.FAILED_VM][0])), midi: 36});
  const lostX = sx(scale.FLEET.filter((pt) => scale.siteOf(pt) === scale.LOST)[0][0] + 100);
  thud(bus, {at: at(O.dark[0]), vel: 0.26, pan: panX(lostX), midi: 31});
  // Each moving agent glides to its new VM and lands: the hop off the failed VM first, then
  // the two stranded agents crossing to the middle region on the G chord.
  const TARGET: Record<number, number> = {2: 71, 3: 74, 4: 71};
  movers.forEach(({a, i, move, to}) => {
    glide(bus, {
      at: at(move[0]),
      dur: (move[1] - move[0]) * s.len,
      midi: (u) => lerp(AGENT_NOTE[i], TARGET[i] ?? 74, scale.panEase(u)) - 12,
      amp: (u) => visible(u, 2),
      pan: (u) => panX(lerp(spot(a.vm), spot(to), scale.panEase(u))),
      vel: 0.18,
      tail: 0.25,
    });
  });
  // A small tick for the single hop, the full one when the region's agents are safe.
  movers.filter((m) => m.move[1] < landed).forEach((m) => ok(bus, at(m.move[1]) + 0.04, 76, 0));
  ok(bus, at(landed) + 0.04, 79, 0);
  scaleTraffic(bus, s, () => 1, cam, dark, s.prev?.id === 'scale' ? Math.round(s.prev.seconds * FPS) : 0);
};

/** Whole.tsx: three record rows slide in (0.03 + i·0.07), their curves draw (0.14 + i·0.05) and
 *  the lattice fills cell by cell (0.24 + i·0.05/fillSpeed). */
const whole = (bus: Bus, s: Scene) => {
  // Cut.tsx plays the full cut's lattice on a 9 s span at double fill speed.
  const full = s.cut === 'full';
  const fillSpeed = full ? 2 : 1;
  const {p, at, end} = timing(s, full ? 9 : s.len);
  const filling = p(0.24, 0.24 + (0.4 + 0.16) / fillSpeed);
  bed(bus, [38, 45, 52, 54, 61], s.start, end, (t) => 700 + 1000 * filling(t));
  const ROW_NOTE = [69, 66, 62];
  ROWS.forEach((row, i) => {
    bell(bus, {at: at(0.03 + i * 0.07) + 0.08, midi: ROW_NOTE[i], vel: 0.16, pan: panX(127), decay: 1.6, bright: 0.4});
    linkGlide(bus, [240, row.y], [330, 200], ROW_NOTE[i] - 12, 62, at(0.14 + i * 0.05), 0.16 * (full ? 9 : s.len), 0.1);
  });
  // The lattice crystallises upward; the denser cells (toward the right) ring a little more.
  const CRYSTAL = [69, 71, 74, 76, 78, 81, 83, 86, 88];
  LATTICE.forEach((cell, i) =>
    bell(bus, {at: at(0.24 + (i * 0.05) / fillSpeed) + 0.04, midi: CRYSTAL[i], vel: 0.12 + 0.18 * cell.fill, pan: panX(cell.at[0]), decay: 2.6}),
  );
};

/** Sandbox.tsx 'place': hosts pop in, agents land round-robin (agentLanded), and each workspace
 *  request travels to its host (requestAt → placed) and starts. */
const place = (bus: Bus, s: Scene) => {
  const {p, at, end} = timing(s);
  const placing = p(sandbox.requestAt(0), sandbox.placed(sandbox.WORKSPACES.length - 1));
  bed(bus, [35, 42, 50, 57, 61], s.start, end, (t) => 600 + 1000 * placing(t));
  const hostX = (h: sandbox.HostId) => sandbox.HOSTS[h].x + sandbox.HOST.w / 2;
  sandbox.HOST_ORDER.forEach((h, i) => pluck(bus, {at: at(i * 0.03) + LAND, midi: NOTE[h] - 12, vel: 0.16, pan: panX(hostX(h)), decay: 0.7}));
  for (let i = 0; i < sandbox.AGENT_COUNT; i++) {
    const host = sandbox.HOST_ORDER[i % sandbox.HOST_ORDER.length];
    pluck(bus, {at: at(sandbox.agentLanded(i)), midi: NOTE[host], vel: i < sandbox.HOST_ORDER.length ? 0.12 : 0.08, pan: panX(sandbox.agentAt(i)[0]), decay: 0.5});
  }
  sandbox.WORKSPACES.forEach((w, i) => {
    const agentHost = sandbox.HOST_ORDER[w.agent % sandbox.HOST_ORDER.length];
    const from = sandbox.agentAt(w.agent)[0];
    const to = sandbox.slotAt(w.host, w.slot)[0] + 36;
    glide(bus, {
      at: at(sandbox.requestAt(i)),
      dur: (sandbox.placed(i) - sandbox.requestAt(i)) * s.len,
      midi: (u) => lerp(NOTE[agentHost], NOTE[w.host], inOut(u)) - 12,
      amp: (u) => visible(u, 2),
      pan: (u) => panX(lerp(from, to, inOut(u))),
      vel: 0.12,
    });
    // A workspace starting: a container is light, a VM rings on.
    const t = at(sandbox.placed(i));
    const m = NOTE[w.host] - 12;
    if (w.kind === 'container') pluck(bus, {at: t, midi: m, vel: 0.18, pan: panX(to), decay: 0.4});
    else bell(bus, {at: t, midi: m, vel: 0.18, pan: panX(to), decay: w.kind === 'mac' ? 2.6 : 2, bright: w.kind === 'mac' ? 0.3 : 0.5});
  });
};

/** Sandbox.tsx 'layers': the dive (DIVE) into the Linux VM, the stack appears layer by layer,
 *  and one action is traced down it (TRACE), from the agent to the kernel. */
const layers = (bus: Bus, s: Scene) => {
  const {p, at, end} = timing(s);
  const fromHosts = s.prev?.id === 'sandbox';
  const shift = fromHosts ? 0 : sandbox.NO_DIVE_SHIFT;
  const f = (x: number) => x - shift;
  const dive = fromHosts ? p(sandbox.DIVE.start, sandbox.DIVE.end, inOut) : () => 1;
  const traced = p(f(sandbox.TRACE[0].at), f(sandbox.TRACE[sandbox.TRACE.length - 1].at));
  bed(bus, [31, 38, 45, 47, 54], s.start, end, (t) => 1300 - 900 * dive(t) + 700 * traced(t));
  if (fromHosts) {
    const d = (sandbox.DIVE.end - sandbox.DIVE.start) * s.len;
    swell(bus, {at: at(sandbox.DIVE.start), dur: d, hz: (u) => 2000 * 0.15 ** inOut(u), amp: (u) => Math.sin(Math.PI * u), pan: (u) => 0.4 * (1 - inOut(u)), vel: 0.07});
    glide(bus, {at: at(sandbox.DIVE.start), dur: d, midi: (u) => 62 - 12 * inOut(u), amp: (u) => Math.sin(Math.PI * u), pan: (u) => 0.4 * (1 - inOut(u)), vel: 0.12});
  }
  const LAYER_NOTE = [81, 78, 74, 69];
  sandbox.LAYERS.forEach((_, i) => {
    const t = f(sandbox.DIVE.end) + i * 0.03;
    if (t >= 0) bell(bus, {at: at(t) + 0.02, midi: LAYER_NOTE[i], vel: 0.12, pan: panX(182), decay: 1.8, bright: 0.35});
  });
  // The trace steps down the stack, each entry a note lower, down to the kernel.
  const TRACE_NOTE = [74, 69, 66, 62, 57];
  sandbox.TRACE.forEach((e, i) => bell(bus, {at: at(f(e.at)), midi: TRACE_NOTE[i], vel: 0.22, pan: panX(468), decay: 2.2, bright: 0.45}));
};

/** Gate.tsx: the kernel's row opens into a gate (OPEN), the program's writes cross it to their
 *  files (WRITES), and the one to the locked file is stopped at the gate (BLOCK). Unlike the
 *  layers beat's stepped bells, this one is a texture of moving writes: each a short glide from
 *  the program's pitch to its file's, landing with a pluck. The refusal is a soft knock and a
 *  darker chord, not an alert, and the writes after it carry on in the new harmony. */
const PROC_NOTE = 57;
const FILE_NOTE = [69, 71, 74];
const guard = (bus: Bus, s: Scene) => {
  const {p, at, end} = timing(s);
  const open = p(gate.OPEN.start, gate.OPEN.end, inOut);
  // An open Em, away from the layers beat's G, dimming to a quieter C once the write is stopped.
  bed(bus, [28, 35, 42, 47, 54], s.start, at(gate.BLOCK), (t) => 500 + 900 * open(t));
  bed(bus, [24, 31, 40, 43, 47], at(gate.BLOCK), end, () => 600, {level: () => 0.8});
  // The row opening out: a swell widening across the stereo field.
  const d = (gate.OPEN.end - gate.OPEN.start) * s.len;
  swell(bus, {at: at(gate.OPEN.start), dur: d, hz: (u) => 250 * (1800 / 250) ** inOut(u), amp: (u) => Math.sin(Math.PI * u), pan: (u) => -0.3 + 0.6 * inOut(u), vel: 0.06});
  const fileX = 500;
  gate.WRITES.forEach((w) => {
    const blocked = gate.isBlocked(w);
    // A blocked write only gets as far as the gate, so its glide stops short of its file's pitch.
    const reach = blocked ? 0.7 : 1;
    const toX = blocked ? gate.GATE_X : fileX;
    glide(bus, {
      at: at(w.at),
      dur: gate.FLIGHT * s.len,
      midi: (u) => lerp(PROC_NOTE, FILE_NOTE[w.file], inOut(u) * reach) - 12,
      amp: (u) => (blocked ? Math.min(1, u * 3) : visible(u)),
      pan: (u) => panX(lerp(gate.PROC_OUT[0], toX, inOut(u))),
      vel: 0.12,
      tail: blocked ? 0.04 : 0.2,
    });
    if (!blocked) pluck(bus, {at: at(w.at + gate.FLIGHT) - 0.03, midi: FILE_NOTE[w.file], vel: 0.13, pan: panX(fileX), decay: 0.6, bright: 0.35});
  });
  thud(bus, {at: at(gate.BLOCK), vel: 0.26, pan: panX(gate.GATE_X), midi: 31});
  bell(bus, {at: at(gate.BLOCK) + 0.05, midi: 52, vel: 0.13, pan: panX(gate.GATE_X), decay: 2.6, bright: 0.25});
};

/** Closing.tsx: the camera pulls back (PULL) out of the workspace to the mesh, shields pop on
 *  each machine (SHIELD_ORDER, SHIELDS), and the phone's agent moves to the desktop (MOVE). */
const closingScene = (bus: Bus, s: Scene) => {
  const {p, at, loop, end} = timing(s);
  const pull = p(closing.PULL.start, closing.PULL.end, inOut);
  // Out of the guard's dark chord into an open G, brightening as the view widens; the end card
  // then moves on to A and home to D.
  bed(bus, [43, 50, 55, 59, 62, 66], s.start, end, (t) => 600 + 1300 * pull(t));
  // The dive in reverse: a swell opening up and a tone rising as the camera pulls back.
  const d = (closing.PULL.end - closing.PULL.start) * s.len;
  swell(bus, {at: at(closing.PULL.start), dur: d, hz: (u) => 300 * (2000 / 300) ** inOut(u), amp: (u) => Math.sin(Math.PI * u), pan: (u) => 0.4 * inOut(u), vel: 0.06});
  glide(bus, {at: at(closing.PULL.start), dur: d, midi: (u) => 50 + 12 * inOut(u), amp: (u) => Math.sin(Math.PI * u), pan: (u) => 0.4 * inOut(u), vel: 0.1});
  // Each machine's shield: its own pitch, server first.
  closing.SHIELD_ORDER.forEach((kind, i) => {
    const t = i === 0 ? at(closing.PULL.end) : at(closing.SHIELDS.start + (i - 1) * closing.SHIELDS.step) + LAND;
    bell(bus, {at: t, midi: NOTE[kind], vel: 0.18, pan: panX(MESH[kind].at[0]), decay: 2.2});
  });
  // The phone's agent crosses to the desktop and lands.
  const from = MESH[closing.MOVE.from].at;
  const to = MESH[closing.MOVE.to].at;
  linkGlide(bus, from, to, NOTE[closing.MOVE.from] - 12, NOTE[closing.MOVE.to] - 12, at(closing.MOVE.start), (closing.MOVE.end - closing.MOVE.start) * s.len, 0.18, inOut);
  ok(bus, at(closing.MOVE.end) + 0.04, NOTE[closing.MOVE.to], panX(to[0]), 0.2);
  // Traffic, sparser than the mesh beat's, once the mesh is in view.
  MESH_LINKS.forEach(([a, b], i) => {
    const target = i % 2 ? a : b;
    loop(40, i * 0.29).forEach((t, n) => {
      if ((n + i) % 3 === 0 && t > at(closing.PULL.end)) pluck(bus, {at: t, midi: NOTE[target] - 12, vel: 0.07, pan: panX(lockPoint(a, b)[0]), decay: 0.45, bright: 0.25, send: 0.7});
    });
  });
};

/** End.tsx: the mark blooms (0.02–0.4), "Hydrangea" rises (0.14), the line (0.26), the maker's
 *  mark (0.46). */
const endCard = (bus: Bus, s: Scene) => {
  const {p, at, when, end} = timing(s);
  const bloom = p(0.02, 0.4);
  // A, then home to D as the name appears.
  bed(bus, [33, 40, 50, 52, 57], s.start, at(0.14), () => 1100);
  pad(bus, {at: at(0.14) - 0.1, dur: end - at(0.14) + 0.1, chord: [38, 45, 52, 54, 57, 62], vel: 1, cutoff: (t) => 1100 + 600 * Math.min(1, t / 2), fadeIn: 0.5, fadeOut: 0.01, seed: 11});
  // The intro's bloom again, this time without its unresolved seventh.
  const motif = [62, 66, 69, 74, 76, 78, 81];
  motif.forEach((m, k) => {
    const t = when(bloom, (k + 0.15) / motif.length, 0.02, 0.4);
    bell(bus, {at: t, midi: m, vel: 0.28 - k * 0.015, pan: (k % 2 ? -1 : 1) * (k / 6) * 0.45, decay: 3});
  });
  bell(bus, {at: at(0.14) + 0.04, midi: 50, vel: 0.3, pan: 0, decay: 3.5, bright: 0.4});
  // "So thought never stops": an A comes in under the line and simply keeps going.
  const line = p(0.26, 0.42);
  glide(bus, {at: at(0.26), dur: end - at(0.26), midi: () => 69, amp: (u) => line(lerp(at(0.26), end, u)) * 0.6, pan: () => 0, vel: 0.14});
  pluck(bus, {at: at(0.46) + 0.05, midi: 74, vel: 0.12, pan: 0, decay: 1.2, bright: 0.4});
};

export const SCENES: Record<SceneId, (bus: Bus, s: Scene) => void> = {
  intro,
  hook,
  mesh,
  heal: healScene,
  send: sendScene,
  boundary,
  scale: scaleScene,
  outage,
  whole,
  sandbox: place,
  layers,
  guard,
  closing: closingScene,
  end: endCard,
};
