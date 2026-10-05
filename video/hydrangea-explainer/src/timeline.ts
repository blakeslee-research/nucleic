import {FPS} from './theme';

// The single source of truth for both cuts: scene order, durations, on-screen captions,
// and the VO lines. Retiming to recorded narration means editing `seconds` / `at` here;
// the compositions, the .srt files and script/VO.md all derive from it.

export type SceneId = 'hook' | 'mesh' | 'whole' | 'mirror' | 'heal' | 'send' | 'payoff' | 'end';

export type CaptionCard = {
  /** Seconds from the start of the scene. */
  at: number;
  eyebrow?: string;
  title: string;
  /** Rendered on its own line in the site's gradient. */
  em?: string;
  sub?: string;
};

export type Beat = {
  id: SceneId;
  seconds: number;
  cards: CaptionCard[];
  /** Narration for this beat; pacing assumes ~150 wpm. */
  vo: string;
};

export type CutId = 'full' | 'short';

export const cuts: Record<CutId, Beat[]> = {
  full: [
    {
      id: 'hook',
      seconds: 6,
      cards: [
        {at: 0, title: 'Your work lives', em: 'on one machine.'},
        {at: 3.1, title: 'Until it doesn’t.'},
      ],
      vo: 'Today, your work lives on one machine. Until it doesn’t.',
    },
    {
      id: 'mesh',
      seconds: 8,
      cards: [
        {
          at: 0,
          eyebrow: 'Introducing Hydrangea',
          title: 'Every machine you own,',
          em: 'acting as one.',
          sub: 'Desktops, laptops, your iPhone and servers you run, joined by encrypted links.',
        },
      ],
      vo: 'Hydrangea makes every machine you own act as one — your desktops, your phone, even a server you run.',
    },
    {
      id: 'whole',
      seconds: 13,
      cards: [
        {
          at: 0,
          eyebrow: 'One body of data',
          title: 'Not a summary.',
          em: 'The whole thing.',
          sub: 'Every word of the conversation. Every change. Even edits you haven’t committed yet.',
        },
      ],
      vo: 'It keeps the whole story of your work as it happens. Not a summary — the whole thing. Every word, every change, even edits you haven’t committed yet.',
    },
    {
      id: 'mirror',
      seconds: 13,
      cards: [
        {at: 0, eyebrow: 'Copied, continuously', title: 'A backup you', em: 'never think about.', sub: 'Mirrored across your devices as you work.'},
        {
          at: 6.2,
          eyebrow: 'Sealed on every path',
          title: 'Readable only',
          em: 'by you.',
          sub: 'Even a machine holding a copy can’t read a word of it.',
        },
      ],
      vo: 'As you work, it’s quietly mirrored across your devices, with nothing to set up. And it’s encrypted the whole way — even a machine holding a copy can’t read it.',
    },
    {
      id: 'heal',
      seconds: 14,
      cards: [
        {at: 0, eyebrow: 'No home machine', title: 'Lose a laptop', em: 'mid-task?'},
        {
          at: 6,
          eyebrow: 'No home machine',
          title: 'Another one',
          em: 'picks it up.',
          sub: 'Same files. Same uncommitted changes. Same conversation.',
        },
      ],
      vo: 'So if you close a laptop mid-task — or lose it entirely — nothing is stranded. Another machine rebuilds the work and picks up right where it left off. Same files. Same conversation.',
    },
    {
      id: 'send',
      seconds: 13,
      cards: [
        {at: 0, eyebrow: 'One continuing process', title: 'Send the job,', em: 'not the machine.'},
        {at: 6.4, eyebrow: 'Runs when you’re away', title: 'Your fleet keeps', em: 'working while you sleep.'},
      ],
      vo: 'And you can send the job, not the machine. Choose Hydrangea, and a new chat runs on the best machine you own — so it keeps going while your laptop sleeps.',
    },
    {
      id: 'payoff',
      seconds: 10,
      cards: [{at: 0, eyebrow: 'Why it matters', title: 'One machine,', em: 'made of all of them.'}],
      vo: 'Runs while you’re away. Resumes instead of restarting. Keeps even the messy parts. And stays yours, on your own disks.',
    },
    {
      id: 'end',
      seconds: 7,
      cards: [],
      vo: 'Hydrangea. The technology underneath Nucleic.',
    },
  ],
  short: [
    {
      id: 'hook',
      seconds: 4.5,
      cards: [
        {at: 0, title: 'Your work lives', em: 'on one machine.'},
        {at: 2.3, title: 'Until it doesn’t.'},
      ],
      vo: 'Your work lives on one machine. Until it doesn’t.',
    },
    {
      id: 'mesh',
      seconds: 6,
      cards: [{at: 0, eyebrow: 'Introducing Hydrangea', title: 'Every machine you own,', em: 'acting as one.'}],
      vo: 'Hydrangea makes every machine you own act as one.',
    },
    {
      id: 'mirror',
      seconds: 6.5,
      cards: [
        {
          at: 0,
          eyebrow: 'Copied, continuously',
          title: 'Kept whole.',
          em: 'Sealed everywhere.',
          sub: 'Mirrored across your devices, readable only by you.',
        },
      ],
      vo: 'Everything is kept whole, mirrored across your devices, and readable only by you.',
    },
    {
      id: 'heal',
      seconds: 7.5,
      cards: [
        {at: 0, eyebrow: 'No home machine', title: 'Lose a laptop', em: 'mid-task?'},
        {at: 3.3, eyebrow: 'No home machine', title: 'Another one', em: 'picks it up.', sub: 'Same files. Same conversation.'},
      ],
      vo: 'Lose a laptop mid-task? Another machine picks it up. Same files, same conversation.',
    },
    {
      id: 'end',
      seconds: 5.5,
      cards: [],
      vo: 'Hydrangea, inside Nucleic.',
    },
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

export const cardText = (c: CaptionCard) => [c.title, c.em, c.sub].filter(Boolean).join(' ');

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
