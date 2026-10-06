import {Easing, useCurrentFrame} from 'remotion';
import {useProgress, useSceneLength} from '../anim';
import {Caption} from '../components/Caption';
import {Device, Link, MESH, MESH_LINKS, Padlock, midpoint, type DeviceKind, type Point} from '../components/Diagram';
import {SceneShell} from '../components/SceneShell';
import {Stage} from '../components/Stage';
import {color} from '../theme';
import type {CaptionCard} from '../timeline';
import {lerpPoint} from './common';

const lidEase = Easing.bezier(0.55, 0, 0.35, 1);
const travel = Easing.bezier(0.45, 0, 0.25, 1);

// New chats leave the laptop along its links: two to the server, one to the desktop.
const JOBS: {to: DeviceKind; start: number}[] = [
  {to: 'server', start: 0.06},
  {to: 'desktop', start: 0.14},
  {to: 'server', start: 0.22},
];
const TRIP = 0.17;

const arrivedAt = (kind: DeviceKind) => Math.min(...JOBS.filter((j) => j.to === kind).map((j) => j.start + TRIP));

/** A chat, as a small speech bubble. */
const ChatToken: React.FC<{at: Point; opacity: number}> = ({at, opacity}) => (
  <g transform={`translate(${at[0] - 15} ${at[1] - 12})`} opacity={opacity}>
    <path d="M6 0h18a6 6 0 0 1 6 6v8a6 6 0 0 1-6 6H12l-5 4.5V20H6a6 6 0 0 1-6-6V6a6 6 0 0 1 6-6z" fill={color.accent} />
    <path d="M8 7.5h14M8 12.5h9" stroke="#fff" strokeWidth={1.8} strokeLinecap="round" />
  </g>
);

/** Chats go out to the always-on machines; the laptop closes and the server keeps going. */
export const Send: React.FC<{cards: CaptionCard[]}> = ({cards}) => {
  const frame = useCurrentFrame();
  const length = useSceneLength();
  const p = useProgress();
  const freezeAt = Math.round(length * 0.56);
  const lid = p(0.58, 0.74, lidEase);

  return (
    <SceneShell>
      <Caption cards={cards} />
      <Stage>
        {MESH_LINKS.map(([a, b]) => (
          <Link key={`${a}-${b}`} a={MESH[a].at} b={MESH[b].at} opacity={0.6} />
        ))}
        {MESH_LINKS.map(([a, b], i) => (
          <Padlock key={`lock-${i}`} at={midpoint(MESH[a].at, MESH[b].at)} opacity={0.75} />
        ))}
        {(Object.keys(MESH) as DeviceKind[]).map((kind) => {
          if (kind === 'laptop') {
            return (
              <Device
                key={kind}
                kind={kind}
                at={MESH.laptop.at}
                label={MESH.laptop.label}
                opacity={1 - p(0.74, 0.86) * 0.4}
                highlight={1 - p(0.56, 0.64)}
                activity={1}
                frame={frame}
                frozenFrame={freezeAt}
                lid={lid}
              />
            );
          }
          const busy = kind === 'phone' ? 0 : p(arrivedAt(kind) - 0.02, arrivedAt(kind) + 0.04);
          return (
            <Device
              key={kind}
              kind={kind}
              at={MESH[kind].at}
              label={MESH[kind].label}
              opacity={kind === 'phone' ? 0.6 : 1}
              highlight={busy}
              activity={busy}
              frame={frame}
            />
          );
        })}
        {JOBS.map((job, i) => {
          const t = p(job.start, job.start + TRIP, travel);
          if (t <= 0 || t >= 1) return null;
          return (
            <ChatToken key={i} at={lerpPoint(MESH.laptop.at, MESH[job.to].at, t)} opacity={Math.min(1, Math.sin(t * Math.PI) * 2.5)} />
          );
        })}
      </Stage>
    </SceneShell>
  );
};
