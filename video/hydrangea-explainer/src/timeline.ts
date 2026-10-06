import {FPS} from './theme';

// The single source of truth for both cuts: scene order, durations, on-screen lines,
// and the VO. Retiming to recorded narration means editing `seconds` here; the
// compositions, the .srt files and script/VO.md all derive from it.
//
// Copy rules: one short line per scene, neutral voice (no "you/your"), nothing that
// assumes a single laptop or a company — Hydrangea is for individuals and organisations.

export type SceneId = 'hook' | 'mesh' | 'whole' | 'mirror' | 'heal' | 'send' | 'sandbox' | 'boundary' | 'end';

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
  hook: {at: 0, title: 'When a laptop closes,', em: 'its agent stops.'},
  mesh: {at: 0, title: 'Hydrangea', em: 'connects every machine.'},
  whole: {at: 0, title: 'Every session is', em: 'recorded in full.'},
  mirror: {at: 0, title: 'Copies are', em: 'encrypted end to end.'},
  heal: {at: 0, title: 'If a machine fails,', em: 'work continues.'},
  // U+2011 non-breaking hyphens keep these words whole when the line wraps.
  send: {at: 0, title: 'Agents run on', em: 'self‑hosted infrastructure.'},
  sandbox: {at: 0, title: 'Every agent gets', em: 'its own sandbox.'},
  boundary: {at: 0, title: '', em: 'No third‑party cloud.'},
} satisfies Record<string, CaptionCard>;

export const cuts: Record<CutId, Beat[]> = {
  full: [
    {id: 'hook', seconds: 5, cards: [LINES.hook], vo: 'When a laptop closes, the coding agent running on it stops.'},
    {id: 'mesh', seconds: 6, cards: [LINES.mesh], vo: 'Hydrangea connects laptops, desktops, phones and self-hosted servers into one system.'},
    {
      id: 'whole',
      seconds: 9,
      cards: [LINES.whole],
      vo: 'It records each agent session as it runs: the conversation, the git history, and edits that haven’t been committed.',
    },
    {
      id: 'mirror',
      seconds: 10,
      cards: [LINES.mirror],
      vo: 'That record is copied across the connected machines, encrypted with keys that never leave the owner’s devices. A server holding a copy can’t read it.',
    },
    {
      id: 'heal',
      seconds: 10,
      cards: [LINES.heal],
      vo: 'If a machine shuts down or drops off the network, another one picks up the session from the latest copy.',
    },
    {
      id: 'send',
      seconds: 11,
      cards: [LINES.send],
      vo: 'Agents run on self-hosted machines, at home or in a data center. Close a laptop and its session moves to another one.',
    },
    {
      id: 'sandbox',
      seconds: 10,
      cards: [LINES.sandbox],
      vo: 'Each agent works in its own sandbox, a container, a Linux VM or a macOS VM, placed on whichever machine has room.',
    },
    {id: 'boundary', seconds: 6, cards: [LINES.boundary], vo: 'Everything runs on hardware the owner controls. No third-party cloud is involved.'},
    {id: 'end', seconds: 5, cards: [], vo: 'Hydrangea. Try it in Nucleic.'},
  ],
  short: [
    {id: 'hook', seconds: 4.5, cards: [LINES.hook], vo: 'When a laptop closes, its agent stops.'},
    {id: 'mesh', seconds: 4.5, cards: [LINES.mesh], vo: 'Hydrangea connects every machine.'},
    {id: 'mirror', seconds: 5.5, cards: [LINES.mirror], vo: 'Sessions are copied across them, encrypted.'},
    {id: 'sandbox', seconds: 6.5, cards: [LINES.sandbox], vo: 'Each agent runs in its own sandbox, placed where there is room.'},
    {id: 'heal', seconds: 5.5, cards: [LINES.heal], vo: 'If a machine goes down, another picks up the work.'},
    {id: 'end', seconds: 3.5, cards: [], vo: 'Try it in Nucleic.'},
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
