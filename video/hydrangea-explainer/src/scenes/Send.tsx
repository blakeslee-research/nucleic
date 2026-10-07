import {useId} from 'react';
import {Easing, useCurrentFrame} from 'remotion';
import {useProgress, useSceneLength} from '../anim';
import {Caption} from '../components/Caption';
import {Device, Link, MESH, MESH_LINKS, Padlock, lockPoint, type DeviceKind, type Point} from '../components/Diagram';
import {SceneShell} from '../components/SceneShell';
import {Stage} from '../components/Stage';
import {FPS, color} from '../theme';
import type {CaptionCard} from '../timeline';
import {lerpPoint} from './common';

const travel = Easing.bezier(0.45, 0, 0.25, 1);

// New chats leave the laptop along its links: two to the server, one to the desktop.
const JOBS: {to: DeviceKind; start: number}[] = [
  {to: 'server', start: 0.05},
  {to: 'desktop', start: 0.12},
  {to: 'server', start: 0.19},
];
const TRIP = 0.17;

const arrivedAt = (kind: DeviceKind) => Math.min(...JOBS.filter((j) => j.to === kind).map((j) => j.start + TRIP));

/** A chat, as a small speech bubble. */
const ChatToken: React.FC<{at: Point; opacity: number}> = ({at, opacity}) => (
  <g transform={`translate(${at[0]} ${at[1]}) translate(-15 -12)`} opacity={opacity}>
    <path d="M6 0h18a6 6 0 0 1 6 6v8a6 6 0 0 1-6 6H12l-5 4.5V20H6a6 6 0 0 1-6-6V6a6 6 0 0 1 6-6z" fill={color.accent} />
    <path d="M8 7.5h14M8 12.5h9" stroke="#fff" strokeWidth={1.8} strokeLinecap="round" />
  </g>
);

/**
 * The running agent itself, as a person: head and shoulders in a disc, cropped by its edge the
 * way Apple's person.crop.circle is. A soft halo marks it as live while it moves.
 */
const AgentToken: React.FC<{at: Point; opacity: number}> = ({at, opacity}) => {
  const clipId = `agent-${useId().replace(/[^a-zA-Z0-9]/g, '')}`;
  const r = 17;
  return (
    <g transform={`translate(${at[0]} ${at[1]})`} opacity={opacity}>
      <circle r={28} fill={color.accent} opacity={0.16} />
      <clipPath id={clipId}>
        <circle r={r} />
      </clipPath>
      <circle r={r} fill={color.accent} />
      <g clipPath={`url(#${clipId})`} fill="#fff">
        <circle cy={-4.5} r={6} />
        <ellipse cy={15} rx={12} ry={10} />
      </g>
    </g>
  );
};

// The laptop's own session is marked for transfer, its route previewed, then it moves.
// Timings below are fractions of an 11 s span of action, independent of the scene's slot, so
// the slot sets only how long the picture holds after the handoff lands (about 0.74 of the span).
const ACTION_FRAMES = 11 * FPS;
const INTENT = 0.32;
const HANDOFF = {start: 0.46, end: 0.68};

/**
 * New chats start on the always-on machines; then the laptop's running session is marked
 * for transfer and moves across to the desktop, which picks it up.
 */
export const Send: React.FC<{cards: CaptionCard[]}> = ({cards}) => {
  const frame = useCurrentFrame();
  const length = useSceneLength();
  const progress = useProgress();
  const k = ACTION_FRAMES / length;
  const p: typeof progress = (from, to, easing) => progress(from * k, to * k, easing);
  // The badge pops when the move is requested and clears once the session is on its way.
  const intent = p(INTENT, INTENT + 0.05, Easing.out(Easing.back(2))) * (1 - p(HANDOFF.start + 0.02, HANDOFF.start + 0.08));
  const route = p(INTENT + 0.04, HANDOFF.start - 0.01);
  const routeFade = 1 - p(HANDOFF.end - 0.04, HANDOFF.end + 0.04);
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
          <Padlock key={`lock-${i}`} at={lockPoint(a, b)} opacity={0.75} />
        ))}
        {/* The planned route, previewed before the session moves along it. */}
        {route > 0 ? (
          <line
            x1={MESH.laptop.at[0]}
            y1={MESH.laptop.at[1]}
            x2={lerpPoint(MESH.laptop.at, MESH.desktop.at, route)[0]}
            y2={lerpPoint(MESH.laptop.at, MESH.desktop.at, route)[1]}
            stroke={color.accent}
            strokeWidth={3}
            strokeDasharray="2 7"
            strokeLinecap="round"
            opacity={routeFade}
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
                highlight={1 - p(HANDOFF.start, HANDOFF.start + 0.08)}
                // The session leaves rather than freezing: activity drains as the token departs.
                activity={1 - p(HANDOFF.start - 0.02, HANDOFF.start + 0.06)}
                frame={frame}
                transfer={intent}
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
          <AgentToken at={lerpPoint(MESH.laptop.at, MESH.desktop.at, handoff)} opacity={Math.min(1, Math.sin(handoff * Math.PI) * 2.5)} />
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
