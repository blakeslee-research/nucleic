import {FPS} from './theme';

// The single source of truth for both cuts: scene order, durations, on-screen lines,
// and the VO. The full cut's slots are sized to the recorded ElevenLabs chunks (see `fit`); the
// compositions, the .srt files and script/VO.md all derive from it.
//
// Copy rules: one short line per scene, neutral voice (no "you/your"), nothing that
// assumes a single laptop or a company — Hydrangea is for individuals and organisations.

export type SceneId = 'hook' | 'intro' | 'mesh' | 'whole' | 'heal' | 'send' | 'boundary' | 'scale' | 'outage' | 'sandbox' | 'layers' | 'guard' | 'closing' | 'end';

export type CaptionCard = {
  /** Seconds from the start of the scene. */
  at: number;
  title: string;
  /** Trailing part of the line, rendered in the site's gradient. */
  em?: string;
};

export type Beat = {
  id: SceneId;
  seconds: number;
  cards: CaptionCard[];
  /** Narration for this beat; pacing assumes ~150 wpm. */
  vo: string;
};

export type CutId = 'full' | 'short';

const LINES = {
  hook: {at: 0, title: 'When a laptop closes,', em: 'its agents stop.'},
  mesh: {at: 0, title: 'Hydrangea', em: 'connects every machine.'},
  whole: {at: 0, title: 'Every agent is', em: 'recorded in full.'},
  heal: {at: 0, title: 'If a machine fails,', em: 'thought carries on.'},
  // Lands as the server takes the agent over (half way through the heal beat).
  healFast: {at: 0, title: 'Restored', em: 'in milliseconds.'},
  send: {at: 0, title: 'Agents move', em: 'without stopping.'},
  boundary: {at: 0, title: 'Runs anywhere,', em: 'even in the cloud.'},
  scale: {at: 0, title: 'From a few machines', em: 'to a global fleet.'},
  outage: {at: 0, title: 'Even if a region goes dark,', em: 'agents keep running.'},
  sandbox: {at: 0, title: 'Agents spread evenly,', em: 'each on the right host.'},
  layers: {at: 0, title: 'Every action, traced', em: 'down to the kernel.'},
  guard: {at: 0, title: 'Damage stops', em: 'before it lands.'},
  closing: {at: 0, title: 'Always running,', em: 'always in check.'},
} satisfies Record<string, CaptionCard>;


/** A recorded VO chunk's length as the editor shows it: seconds:frames at the video's FPS. */
const tc = (code: string) => {
  const [s, f] = code.split(':').map(Number);
  return s + f / FPS;
};
/** The breath after each recorded chunk, so lines don't run together or leave dead air. */
const BREATH = 0.3;
/** A slot sized to a recorded chunk plus its breath. */
const fit = (code: string) => Math.round((tc(code) + BREATH) * FPS) / FPS;

export const cuts: Record<CutId, Beat[]> = {
  full: [
    {id: 'intro', seconds: fit('2:24'), cards: [], vo: 'Meet Hydrangea, from Blakeslee Research.'},
    {id: 'hook', seconds: fit('3:15'), cards: [LINES.hook], vo: 'When a laptop closes, the agents running on it stop.'},
    {id: 'mesh', seconds: fit('1:17') + fit('4:24'), cards: [LINES.mesh], vo: 'Hydrangea changes that. It connects laptops, desktops, phones and servers into one system.'},
    {
      id: 'heal',
      seconds: fit('6:02'),
      // One take now: the second card lands on "another picks up", about 3.8 s in. Nudge `at`
      // if the read puts it elsewhere; the server's takeover follows it.
      cards: [LINES.heal, {...LINES.healFast, at: 3.8}],
      vo: 'So if a machine shuts down or drops off the network, another picks up its agents in milliseconds.',
    },
    {
      id: 'send',
      seconds: fit('7:00'),
      cards: [LINES.send],
      vo: 'Agents can move on purpose, too: from a laptop to a desktop, at home or in a data center, without stopping.',
    },
    {id: 'boundary', seconds: fit('2:25'), cards: [LINES.boundary], vo: 'Hydrangea runs anywhere, even in the cloud.'},
    {id: 'scale', seconds: fit('5:01'), cards: [LINES.scale], vo: 'And it scales without limit, from a few machines to data centers around the world.'},
    {id: 'outage', seconds: fit('5:09'), cards: [LINES.outage], vo: 'Whether a single VM fails or an entire region goes dark, agents keep running.'},
    {
      id: 'whole',
      seconds: fit('6:25'),
      cards: [LINES.whole],
      vo: "That's because Hydrangea records each agent as it runs: what it said, what it did, and everything it was working on.",
    },
    {
      id: 'sandbox',
      seconds: fit('7:19'),
      cards: [LINES.sandbox],
      vo: 'As they work, agents are spread evenly across every machine, and each workspace they ask for runs on the right host for the job.',
    },
    {
      id: 'layers',
      seconds: fit('8:02'),
      cards: [LINES.layers],
      vo: 'Inside each workspace, every action is observed, from the shell down to the kernel, so any change can be traced back to the agent that made it.',
    },
    // 'guard' and 'closing' are not recorded yet: their slots are sized to the recorded lines'
    // pace (~220 wpm). Replace each with fit('<recorded length>') once its chunk is in.
    {
      id: 'guard',
      seconds: fit('6:00'),
      cards: [LINES.guard],
      vo: "And when a harmless-looking command tries something it shouldn't, Hydrangea stops the change in the kernel, before it lands.",
    },
    {
      id: 'closing',
      seconds: fit('4:20'),
      cards: [LINES.closing],
      vo: 'Every agent, on every machine: always running, and always in check.',
    },
    // A second's rest after the last line, so the video ends on the lockup rather than the voice.
    {id: 'end', seconds: fit('3:03') + 1, cards: [], vo: 'Hydrangea, so thought never stops.'},
  ],
  short: [
    {id: 'intro', seconds: 3, cards: [], vo: 'Meet Hydrangea.'},
    {id: 'hook', seconds: 4.5, cards: [LINES.hook], vo: 'When a laptop closes, its agents stop.'},
    {id: 'mesh', seconds: 4, cards: [LINES.mesh], vo: 'Hydrangea connects every machine.'},
    {id: 'whole', seconds: 5.5, cards: [LINES.whole], vo: 'Every agent is recorded in full.'},
    {id: 'layers', seconds: 4.5, cards: [LINES.layers], vo: 'Every action is traced, down to the kernel.'},
    {id: 'heal', seconds: 5.5, cards: [LINES.heal, {...LINES.healFast, at: 2.9}], vo: 'If a host goes down, another picks up in milliseconds.'},
    {id: 'end', seconds: 3, cards: [], vo: 'So thought never stops.'},
  ],
};

export const sceneFrames = (beat: Beat) => Math.round(beat.seconds * FPS);

export const cutFrames = (cut: CutId) => cuts[cut].reduce((n, b) => n + sceneFrames(b), 0);

/** Scene start frames, in order. */
export const sceneStarts = (cut: CutId) => {
  let at = 0;
  return cuts[cut].map((b) => {
    const start = at;
    at += sceneFrames(b);
    return start;
  });
};

export const cardText = (c: CaptionCard) =>
  [c.title, c.em]
    .filter(Boolean)
    .join(' ')
    .replace(/‑/g, '-');

/** Caption cues as absolute [start, end) seconds — the same cues the video burns in. */
export const captionCues = (cut: CutId) => {
  const starts = sceneStarts(cut);
  return cuts[cut].flatMap((beat, i) => {
    const sceneStart = starts[i] / FPS;
    return beat.cards.map((card, j) => ({
      start: sceneStart + card.at,
      end: sceneStart + (beat.cards[j + 1]?.at ?? beat.seconds),
      text: cardText(card),
    }));
  });
};
