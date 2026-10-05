import {usePop} from '../anim';
import {Caption} from '../components/Caption';
import {SceneShell} from '../components/SceneShell';
import {DIAGRAM, useLayout} from '../layout';
import {color, font} from '../theme';
import type {CaptionCard} from '../timeline';

// The page's "Why it matters" tiles, icons included.
const TILES: {title: string; body: string; icon: React.ReactNode}[] = [
  {
    title: 'Runs when you’re away',
    body: 'Keeps working while your laptop sleeps.',
    icon: <path d="M20 14.3A8.4 8.4 0 0 1 9.7 4 8.4 8.4 0 1 0 20 14.3z" />,
  },
  {
    title: 'Resume, not restart',
    body: 'Picks up mid-thought on any machine.',
    icon: (
      <>
        <path d="M4 12a8 8 0 1 1 2.6 5.9" />
        <path d="M4 19v-5h5" />
      </>
    ),
  },
  {
    title: 'Even the messy parts',
    body: 'Uncommitted edits are kept too.',
    icon: (
      <>
        <rect x={8} y={8} width={12} height={13} rx={2} />
        <path d="M16 8V5a2 2 0 0 0-2-2H6a2 2 0 0 0-2 2v11a2 2 0 0 0 2 2h2" />
      </>
    ),
  },
  {
    title: 'Yours, on your disk',
    body: 'Sealed under your keys, on your machines.',
    icon: (
      <>
        <rect x={5} y={11} width={14} height={9} rx={2} />
        <path d="M8 11V7a4 4 0 0 1 8 0v4" />
      </>
    ),
  },
];

export const Payoff: React.FC<{cards: CaptionCard[]}> = ({cards}) => {
  const {panel, stage} = useLayout();
  const pop = usePop();
  // Type scales with the diagram stage so tiles match the figures' label sizes.
  const u = stage.w / DIAGRAM.w;
  const gap = 14 * u;
  const tileW = (panel.w - gap) / 2;
  const tileH = (panel.h - gap) / 2;

  return (
    <SceneShell>
      <Caption cards={cards} />
      <div style={{position: 'absolute', left: panel.x, top: panel.y, width: panel.w, height: panel.h}}>
        {TILES.map((tile, i) => {
          const s = pop(0.08 + i * 0.09, 15);
          return (
            <div
              key={tile.title}
              style={{
                position: 'absolute',
                left: (i % 2) * (tileW + gap),
                top: Math.floor(i / 2) * (tileH + gap),
                width: tileW,
                height: tileH,
                boxSizing: 'border-box',
                padding: `${22 * u}px ${22 * u}px`,
                borderRadius: 16 * u,
                border: `1px solid ${color.line}`,
                background: color.panel,
                boxShadow: '0 30px 70px -46px rgba(40,30,50,.42)',
                opacity: Math.min(1, s),
                transform: `translateY(${(1 - s) * 30}px) scale(${0.94 + 0.06 * s})`,
                display: 'flex',
                flexDirection: 'column',
                justifyContent: 'center',
              }}
            >
              <svg
                viewBox="0 0 24 24"
                width={30 * u}
                height={30 * u}
                fill="none"
                stroke={color.accent}
                strokeWidth={1.7}
                strokeLinecap="round"
                strokeLinejoin="round"
                style={{marginBottom: 14 * u}}
              >
                {tile.icon}
              </svg>
              <div style={{fontFamily: font.sans, fontWeight: 600, fontSize: 19 * u, letterSpacing: '-0.01em', color: color.ink}}>{tile.title}</div>
              <div style={{fontFamily: font.sans, fontSize: 15 * u, lineHeight: 1.45, color: color.inkSoft, marginTop: 6 * u}}>{tile.body}</div>
            </div>
          );
        })}
      </div>
    </SceneShell>
  );
};
