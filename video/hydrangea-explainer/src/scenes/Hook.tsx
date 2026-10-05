import {useCurrentFrame} from 'remotion';
import {useProgress} from '../anim';
import {Caption} from '../components/Caption';
import {Device} from '../components/Diagram';
import {SceneShell} from '../components/SceneShell';
import {Stage} from '../components/Stage';
import type {CaptionCard} from '../timeline';
import {Chip} from './common';

// Placed clear of the 2.3× laptop card (x 214–426, y 109–283).
const SESSION: {label: string; at: [number, number]}[] = [
  {label: 'conversation', at: [136, 128]},
  {label: 'changes', at: [478, 96]},
  {label: 'uncommitted edits', at: [512, 268]},
];

/** One laptop carrying everything — then it's gone. */
export const Hook: React.FC<{cards: CaptionCard[]}> = ({cards}) => {
  const frame = useCurrentFrame();
  const p = useProgress();
  const appear = p(0, 0.18);
  const hit = p(0.5, 0.56);
  const fall = p(0.56, 0.8);
  const shake = hit > 0 && hit < 1 ? Math.sin(frame * 2.2) * 5 * (1 - hit) : 0;

  return (
    <SceneShell fadeIn={0}>
      <Caption cards={cards} />
      <Stage>
        <g transform={`translate(${shake} 0)`}>
          <Device
            kind="laptop"
            at={[320, 196 + (1 - appear) * 20]}
            scale={2.3}
            opacity={appear * (1 - fall * 0.55)}
            activity={1 - hit}
            frame={frame}
            status={hit > 0 ? 'lost' : 'none'}
            statusProgress={p(0.54, 0.62)}
            highlight={1 - hit}
          />
        </g>
        {SESSION.map(({label, at}, i) => {
          const enter = p(0.12 + i * 0.07, 0.3 + i * 0.07);
          const drop = p(0.52 + i * 0.03, 0.76 + i * 0.03);
          const x = at[0] + Math.sin(frame / 22 + i) * 3;
          const y = at[1] + Math.cos(frame / 26 + i) * 3 + drop * 80;
          return <Chip key={label} at={[x, y]} text={label} tone="accent" size={12} opacity={enter * (1 - drop)} />;
        })}
      </Stage>
    </SceneShell>
  );
};
