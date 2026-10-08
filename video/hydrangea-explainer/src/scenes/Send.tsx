import {Easing, useCurrentFrame} from 'remotion';
import {useProgress, useSceneLength} from '../anim';
import {Caption} from '../components/Caption';
import {Device, Link, MESH, MESH_LINKS, Padlock, lockPoint, type DeviceKind, type Point} from '../components/Diagram';
import {SceneShell} from '../components/SceneShell';
import {Stage} from '../components/Stage';
import {FPS, color} from '../theme';
import type {CaptionCard} from '../timeline';
import {AgentBadge, lerpPoint} from './common';

const travel = Easing.bezier(0.45, 0, 0.25, 1);

// New chats leave the laptop along its links: two to the server, one to the desktop.
export const JOBS: {to: DeviceKind; start: number}[] = [
  {to: 'server', start: 0.05},
  {to: 'desktop', start: 0.12},
  {to: 'server', start: 0.19},
];
export const TRIP = 0.17;

const arrivedAt = (kind: DeviceKind) => Math.min(...JOBS.filter((j) => j.to === kind).map((j) => j.start + TRIP));

/** A chat, as a small speech bubble. */
const ChatToken: React.FC<{at: Point; opacity: number}> = ({at, opacity}) => (
  <g transform={`translate(${at[0]} ${at[1]}) translate(-15 -12)`} opacity={opacity}>
    <path d="M6 0h18a6 6 0 0 1 6 6v8a6 6 0 0 1-6 6H12l-5 4.5V20H6a6 6 0 0 1-6-6V6a6 6 0 0 1 6-6z" fill={color.accent} />
    <path d="M8 7.5h14M8 12.5h9" stroke="#fff" strokeWidth={1.8} strokeLinecap="round" />
  </g>
);

// The laptop's own session is marked for transfer, its route previewed, then it moves to the
// desktop ("at home") and straight on to the server ("or in a data center").
// Timings below are fractions of a span of action, not of the scene's slot: 11 s when the slot
// is long enough, otherwise compressed so the second handoff (settled at LANDED of the span)
// still leaves HOLD seconds on screen before the scene ends.
const LANDED = 0.9;
const HOLD = 1;
export const actionFrames = (length: number) => Math.min(11 * FPS, (length - HOLD * FPS) / LANDED);
export const INTENT = 0.32;
export const HANDOFF = {start: 0.46, end: 0.68};
/** The second hop, desktop → server, starting the moment the first one lands. */
export const HOP2 = {start: 0.7, end: 0.84};

/**
 * New chats start on the always-on machines; then the laptop's running session is marked
 * for transfer, moves across to the desktop, and carries straight on to the server.
 */
export const Send: React.FC<{cards: CaptionCard[]}> = ({cards}) => {
  const frame = useCurrentFrame();
  const length = useSceneLength();
  const progress = useProgress();
  const k = actionFrames(length) / length;
  const p: typeof progress = (from, to, easing) => progress(from * k, to * k, easing);
  // The badge pops when the move is requested and clears once the session is on its way.
  const intent = p(INTENT, INTENT + 0.05, Easing.out(Easing.back(2))) * (1 - p(HANDOFF.start + 0.02, HANDOFF.start + 0.08));
  const route = p(INTENT + 0.04, HANDOFF.start - 0.01);
  const routeFade = 1 - p(HANDOFF.end - 0.04, HANDOFF.end + 0.04);
  const handoff = p(HANDOFF.start, HANDOFF.end, travel);
  const pop = Easing.out(Easing.back(2));
  // The desktop's tick shows the first landing and clears as the agent leaves for the server.
  const landed = p(HANDOFF.end - 0.02, HANDOFF.end + 0.06, pop) * (1 - p(HOP2.start, HOP2.start + 0.04));
  const hop2 = p(HOP2.start, HOP2.end, travel);
  const landed2 = p(HOP2.end - 0.02, HOP2.end + 0.06, pop);
  // One agent, two moves: it fades in leaving the laptop, stays visible through the desktop,
  // and fades out arriving at the server.
  const agentAt = hop2 > 0 ? lerpPoint(MESH.desktop.at, MESH.server.at, hop2) : lerpPoint(MESH.laptop.at, MESH.desktop.at, handoff);
  const agentOpacity = Math.min(1, handoff * 5, (1 - hop2) * 5);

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
              ok={kind === 'desktop' ? landed : kind === 'server' ? landed2 : 0}
            />
          );
        })}
        {handoff > 0 && hop2 < 1 ? <AgentBadge at={agentAt} opacity={agentOpacity} halo={1} /> : null}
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
