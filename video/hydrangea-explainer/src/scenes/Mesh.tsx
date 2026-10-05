import {useCurrentFrame} from 'remotion';
import {usePop, useProgress} from '../anim';
import {Caption} from '../components/Caption';
import {Device, Link, MESH, MESH_LINKS, Padlock, midpoint, type DeviceKind} from '../components/Diagram';
import {SceneShell} from '../components/SceneShell';
import {Stage} from '../components/Stage';
import {color, font} from '../theme';
import type {CaptionCard} from '../timeline';
import {lerpPoint} from './common';

const ORDER: DeviceKind[] = ['laptop', 'desktop', 'server', 'phone'];

/** Devices arrive, links draw on, padlocks seal them: one machine made of several. */
export const Mesh: React.FC<{cards: CaptionCard[]}> = ({cards}) => {
  const frame = useCurrentFrame();
  const p = useProgress();
  const pop = usePop();
  const live = p(0.62, 0.72);

  return (
    <SceneShell>
      <Caption cards={cards} />
      <Stage>
        {MESH_LINKS.map(([a, b], i) => (
          <Link key={`${a}-${b}`} a={MESH[a].at} b={MESH[b].at} progress={p(0.28 + i * 0.06, 0.46 + i * 0.06)} />
        ))}
        {/* Traffic pulses once the mesh is live. */}
        {MESH_LINKS.map(([a, b], i) => {
          const t = ((frame / 40 + i * 0.29) % 1 + 1) % 1;
          const [x, y] = lerpPoint(MESH[a].at, MESH[b].at, i % 2 ? 1 - t : t);
          return <circle key={`pulse-${i}`} cx={x} cy={y} r={3.2} fill={color.accent} opacity={live * 0.8 * Math.sin(t * Math.PI)} />;
        })}
        {MESH_LINKS.map(([a, b], i) => {
          const s = pop(0.5 + i * 0.04);
          return <Padlock key={`lock-${i}`} at={midpoint(MESH[a].at, MESH[b].at)} scale={s} opacity={Math.min(1, s)} />;
        })}
        {ORDER.map((kind, i) => {
          const s = pop(0.02 + i * 0.07);
          return (
            <Device
              key={kind}
              kind={kind}
              at={MESH[kind].at}
              label={MESH[kind].label}
              scale={0.6 + 0.4 * s}
              opacity={Math.min(1, s * 1.4)}
              highlight={live}
              activity={kind === 'laptop' ? 1 : 0}
              frame={frame}
            />
          );
        })}
        <text x={320} y={210} textAnchor="middle" fontFamily={font.mono} fontSize={12} fill={color.inkFaint} opacity={p(0.6, 0.72)}>
          end-to-end encrypted
        </text>
      </Stage>
    </SceneShell>
  );
};
