import {Easing, useCurrentFrame} from 'remotion';
import {useProgress, useSceneLength} from '../anim';
import {Caption} from '../components/Caption';
import {Device, Link, MESH, MESH_LINKS, Padlock, midpoint, type DeviceKind} from '../components/Diagram';
import {SceneShell} from '../components/SceneShell';
import {Stage} from '../components/Stage';
import {color} from '../theme';
import type {CaptionCard} from '../timeline';
import {CopyBadge} from './common';

const lidEase = Easing.bezier(0.55, 0, 0.35, 1);

/**
 * The laptop drops out mid-task (same lid-close as the hook). The server already holds a
 * sealed copy, so it pulses, picks the session up, and carries on.
 */
export const Heal: React.FC<{cards: CaptionCard[]}> = ({cards}) => {
  const frame = useCurrentFrame();
  const length = useSceneLength();
  const p = useProgress();
  const freezeAt = Math.round(length * 0.16);
  const lid = p(0.18, 0.32, lidEase);
  const gone = p(0.3, 0.42);
  const pulse = p(0.44, 0.66, (t) => t);
  const takeOver = p(0.5, 0.58);
  const tick = p(0.6, 0.68, Easing.out(Easing.back(2)));

  const touchesLaptop = (a: DeviceKind, b: DeviceKind) => a === 'laptop' || b === 'laptop';
  const server = MESH.server.at;

  return (
    <SceneShell>
      <Caption cards={cards} />
      <Stage>
        {MESH_LINKS.map(([a, b]) => (
          <Link key={`${a}-${b}`} a={MESH[a].at} b={MESH[b].at} broken={touchesLaptop(a, b) ? gone : 0} />
        ))}
        {MESH_LINKS.map(([a, b], i) => (
          <Padlock key={`lock-${i}`} at={midpoint(MESH[a].at, MESH[b].at)} opacity={touchesLaptop(a, b) ? 1 - gone : 1} />
        ))}
        {/* One soft ring off the server as it takes the session over. */}
        {pulse > 0 && pulse < 1 ? (
          <rect
            x={server[0] - 46 - pulse * 26}
            y={server[1] - 38 - pulse * 26}
            width={92 + pulse * 52}
            height={76 + pulse * 52}
            rx={16 + pulse * 10}
            fill="none"
            stroke={color.accent}
            strokeWidth={2}
            opacity={(1 - pulse) * 0.7}
          />
        ) : null}
        {(Object.keys(MESH) as DeviceKind[]).map((kind) => {
          if (kind === 'laptop') {
            return (
              <Device
                key={kind}
                kind={kind}
                at={MESH.laptop.at}
                label={MESH.laptop.label}
                opacity={1 - gone * 0.5}
                highlight={1 - p(0.14, 0.24)}
                activity={1}
                frame={frame}
                frozenFrame={freezeAt}
                lid={lid}
              />
            );
          }
          const isServer = kind === 'server';
          return (
            <Device
              key={kind}
              kind={kind}
              at={MESH[kind].at}
              label={MESH[kind].label}
              highlight={isServer ? takeOver : 0}
              activity={isServer ? takeOver : 0}
              frame={frame}
              ok={isServer ? tick : 0}
            />
          );
        })}
        {(Object.keys(MESH) as DeviceKind[]).map((kind) => (
          <CopyBadge key={`badge-${kind}`} at={MESH[kind].at} fill={1} opacity={kind === 'laptop' ? 1 - gone : 1} />
        ))}
      </Stage>
    </SceneShell>
  );
};
