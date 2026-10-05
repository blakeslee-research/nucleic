import {useCurrentFrame} from 'remotion';
import {bezierPoint, useProgress} from '../anim';
import {Caption} from '../components/Caption';
import {Device, Link, MESH, MESH_LINKS, Padlock, Shard, midpoint, type DeviceKind, type Point} from '../components/Diagram';
import {SceneShell} from '../components/SceneShell';
import {Stage} from '../components/Stage';
import type {CaptionCard} from '../timeline';
import {Chip, CopyBadge} from './common';

// Rebuild flows converge on the desktop: along the phone link, and an arc from the server.
const desk = MESH.desktop.at;
const ROUTES: [Point, Point, Point, Point][] = [
  [MESH.phone.at, [260, 300], [170, 250], desk],
  [MESH.server.at, [420, 250], [220, 250], desk],
];

/** The laptop drops out mid-task; the desktop rebuilds the session from copies and resumes. */
export const Heal: React.FC<{cards: CaptionCard[]}> = ({cards}) => {
  const frame = useCurrentFrame();
  const p = useProgress();
  const lose = p(0.16, 0.24);
  const gone = p(0.24, 0.36);
  const rebuild = p(0.44, 0.7);
  const resumed = p(0.68, 0.76);

  const laptopLinked = (a: DeviceKind, b: DeviceKind) => a === 'laptop' || b === 'laptop';

  return (
    <SceneShell>
      <Caption cards={cards} />
      <Stage>
        {MESH_LINKS.map(([a, b]) => (
          <Link key={`${a}-${b}`} a={MESH[a].at} b={MESH[b].at} broken={laptopLinked(a, b) ? gone : 0} />
        ))}
        {MESH_LINKS.map(([a, b], i) => (
          <Padlock key={`lock-${i}`} at={midpoint(MESH[a].at, MESH[b].at)} opacity={laptopLinked(a, b) ? 1 - gone : 1} />
        ))}
        {ROUTES.flatMap((route, i) =>
          [0, 1, 2, 3].map((k) => {
            const t = p(0.44 + k * 0.05 + i * 0.02, 0.58 + k * 0.05 + i * 0.02);
            if (t <= 0 || t >= 1) return null;
            return <Shard key={`r-${i}-${k}`} at={bezierPoint(...route, t)} opacity={Math.sin(t * Math.PI) * 1.4} />;
          }),
        )}
        {(Object.keys(MESH) as DeviceKind[]).map((kind) => {
          if (kind === 'laptop') {
            return (
              <Device
                key={kind}
                kind={kind}
                at={MESH.laptop.at}
                label={MESH.laptop.label}
                labelOpacity={1 - gone}
                opacity={1 - gone * 0.6}
                activity={1 - lose}
                frame={frame}
                status={lose > 0 ? 'lost' : 'none'}
                statusProgress={lose}
              />
            );
          }
          const isDesk = kind === 'desktop';
          return (
            <Device
              key={kind}
              kind={kind}
              at={MESH[kind].at}
              label={MESH[kind].label}
              highlight={isDesk ? Math.max(rebuild, resumed) : 0}
              activity={isDesk ? p(0.8, 0.86) : 0}
              frame={frame}
              status={isDesk && resumed > 0 && resumed < 1 ? 'ok' : 'none'}
              statusProgress={resumed}
              labelOpacity={isDesk ? 1 - resumed : 1}
            />
          );
        })}
        {(Object.keys(MESH) as DeviceKind[]).map((kind) => (
          <CopyBadge key={`badge-${kind}`} at={MESH[kind].at} fill={1} opacity={kind === 'laptop' ? 1 - gone : 1} />
        ))}
        <Chip at={[desk[0], desk[1] + 55]} text="session resumed" tone="green" opacity={resumed} />
        <Chip at={[MESH.laptop.at[0], MESH.laptop.at[1] + 53]} text="lid closed" tone="pink" opacity={gone} />
      </Stage>
    </SceneShell>
  );
};
