import {Easing, useCurrentFrame} from 'remotion';
import {useProgress} from '../anim';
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
  {to: 'server', start: 0.05},
  {to: 'desktop', start: 0.12},
  {to: 'server', start: 0.19},
];
const TRIP = 0.17;

const arrivedAt = (kind: DeviceKind) => Math.min(...JOBS.filter((j) => j.to === kind).map((j) => j.start + TRIP));

/** A chat, as a small speech bubble; `halo` rings the one carrying a live session. */
const ChatToken: React.FC<{at: Point; opacity: number; scale?: number; halo?: number}> = ({at, opacity, scale = 1, halo = 0}) => (
  <g transform={`translate(${at[0]} ${at[1]}) scale(${scale}) translate(-15 -12)`} opacity={opacity}>
    {halo > 0 ? <circle cx={15} cy={11} r={22} fill={color.accent} opacity={0.16 * halo} /> : null}
    <path d="M6 0h18a6 6 0 0 1 6 6v8a6 6 0 0 1-6 6H12l-5 4.5V20H6a6 6 0 0 1-6-6V6a6 6 0 0 1 6-6z" fill={color.accent} />
    <path d="M8 7.5h14M8 12.5h9" stroke="#fff" strokeWidth={1.8} strokeLinecap="round" />
  </g>
);

// The laptop's own session hands off to the desktop as its lid comes down.
const HANDOFF = {start: 0.46, end: 0.68};

/**
 * New chats start on the always-on machines; then the laptop closes, and its running
 * session moves across to the desktop instead of stopping.
 */
export const Send: React.FC<{cards: CaptionCard[]}> = ({cards}) => {
  const frame = useCurrentFrame();
  const p = useProgress();
  const lid = p(0.48, 0.66, lidEase);
  const handoff = p(HANDOFF.start, HANDOFF.end, travel);
  const landed = p(HANDOFF.end - 0.02, HANDOFF.end + 0.06, Easing.out(Easing.back(2)));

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
                opacity={1 - p(0.68, 0.8) * 0.4}
                highlight={1 - p(0.46, 0.54)}
                // The session leaves rather than freezing: activity drains as the token departs.
                activity={1 - p(HANDOFF.start - 0.02, HANDOFF.start + 0.06)}
                frame={frame}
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
              ok={kind === 'desktop' ? landed : 0}
            />
          );
        })}
        {handoff > 0 && handoff < 1 ? (
          <ChatToken
            at={lerpPoint(MESH.laptop.at, MESH.desktop.at, handoff)}
            opacity={Math.min(1, Math.sin(handoff * Math.PI) * 2.5)}
            scale={1.25}
            halo={1}
          />
        ) : null}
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
