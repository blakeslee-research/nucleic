import {Easing, useCurrentFrame} from 'remotion';
import {useProgress, useSceneLength} from '../anim';
import {Caption} from '../components/Caption';
import {Device, Link, MESH, MESH_LINKS, Padlock, Shard, lockPoint, midpoint, type DeviceKind} from '../components/Diagram';
import {SceneShell} from '../components/SceneShell';
import {Stage} from '../components/Stage';
import {FPS, color} from '../theme';
import type {CaptionCard} from '../timeline';
import {CopyBadge, lerpPoint} from './common';

// Heartbeats on the server↔laptop link: answered while the laptop is alive, then unanswered.
type Beat = {at: number; from: 'server' | 'laptop'; answered: boolean};
export const BEATS: Beat[] = [
  {at: 0.02, from: 'server', answered: true},
  {at: 0.08, from: 'laptop', answered: true},
  {at: 0.24, from: 'server', answered: false},
  {at: 0.3, from: 'server', answered: false},
];
export const TRIP = 0.06;
export const DETECTED = 0.37;

const ease = Easing.bezier(0.45, 0, 0.25, 1);

// Sealed copies held on the other machines, streaming into the server to rebuild the session.
export const STREAMS: {from: DeviceKind; start: number}[] = [
  {from: 'desktop', start: 0.44},
  {from: 'phone', start: 0.46},
  {from: 'desktop', start: 0.49},
  {from: 'phone', start: 0.51},
];
export const STREAM_TRIP = 0.1;

/**
 * The laptop's battery dies mid-task: the screen flickers, the battery dies, heartbeats go
 * unanswered, and its links turn dotted and blink. Sealed copies stream into the server from
 * the other machines, and the server picks the session up.
 */
/** Where, as a fraction of the animation, the server takes the session over. */
export const TAKEOVER = 0.52;

/**
 * `takeoverSeconds` pins the animation so the server's takeover lands at that moment in the
 * scene (where the "restore" line comes in); without it the animation fills the scene.
 */
export const Heal: React.FC<{cards: CaptionCard[]; takeoverSeconds?: number}> = ({cards, takeoverSeconds}) => {
  const frame = useCurrentFrame();
  const length = useSceneLength();
  const progress = useProgress();
  const k = takeoverSeconds ? (takeoverSeconds * FPS) / (TAKEOVER * length) : 1;
  const p: typeof progress = (from, to, easing) => progress(from * k, to * k, easing);
  const dead = p(0.16, 0.24);
  // The link stays live while the server probes; it greys once the laptop is marked offline.
  const gone = p(DETECTED, DETECTED + 0.08);
  const flagged = p(DETECTED - 0.01, DETECTED + 0.04, Easing.out(Easing.back(2)));
  const pulse = p(0.44, 0.66, (t) => t);
  const takeOver = p(0.5, 0.58);
  const tick = p(0.6, 0.68, Easing.out(Easing.back(2)));

  const touchesLaptop = (a: DeviceKind, b: DeviceKind) => a === 'laptop' || b === 'laptop';
  const server = MESH.server.at;
  const laptop = MESH.laptop.at;
  const linkMid = midpoint(server, laptop);

  // The screen stutters before the battery gives out.
  const flickering = p(0.1, 0.11) * (1 - p(0.16, 0.17));
  const flickerOn = Math.floor(frame / 3) % 3 !== 0;
  const activity = dead > 0 ? 1 - dead : flickering > 0 ? (flickerOn ? 1 : 0.1) : 1;
  // Once it's marked offline, its links turn dotted and blink a few times to draw the eye.
  const blinking = p(DETECTED, DETECTED + 0.01) * (1 - p(DETECTED + 0.16, DETECTED + 0.17));
  const blinkOn = Math.floor(frame / 5) % 2 === 0;
  const linkFlash = blinking > 0 ? (blinkOn ? 1 : 0.15) : 1;
  // Copies held on the other machines stream into the server to rebuild the session.
  const rebuild = (start: number) => p(start, start + STREAM_TRIP, ease);
  const burst = p(0.6, 0.74, (t) => t);

  return (
    <SceneShell>
      <Caption cards={cards} />
      <Stage>
        {MESH_LINKS.map(([a, b]) => (
          <Link
            key={`${a}-${b}`}
            a={MESH[a].at}
            b={MESH[b].at}
            broken={touchesLaptop(a, b) ? gone : 0}
            opacity={touchesLaptop(a, b) ? linkFlash : 1}
          />
        ))}
        {MESH_LINKS.map(([a, b], i) => (
          // The flag takes the padlock's place on the server↔laptop link.
          <Padlock
            key={`lock-${i}`}
            at={lockPoint(a, b)}
            opacity={touchesLaptop(a, b) ? (a === 'server' || b === 'server' ? 1 - flagged : 1 - gone) : 1}
          />
        ))}
        {BEATS.map((b, i) => {
          const t = p(b.at, b.at + TRIP, (x) => x);
          if (t <= 0 || t >= 1) return null;
          const [from, to] = b.from === 'server' ? [server, MESH.laptop.at] : [MESH.laptop.at, server];
          // An unanswered probe stalls and fades short of the laptop.
          const reach = b.answered ? t : t * 0.8;
          const fade = b.answered ? Math.sin(t * Math.PI) : 1 - t;
          const [x, y] = lerpPoint(from, to, reach);
          return <circle key={`beat-${i}`} cx={x} cy={y} r={4.2} fill={b.answered ? color.accent : color.amber} opacity={Math.min(1, fade * 2)} />;
        })}
        {/* The server's verdict, on the link it was probing: this peer is offline. */}
        {flagged > 0 ? (
          <g transform={`translate(${linkMid[0]} ${linkMid[1]}) scale(${flagged})`}>
            <circle r={10} fill={color.amber} />
            <rect x={-1.3} y={-5.5} width={2.6} height={7} rx={1.3} fill="#fff" />
            <circle cy={4.4} r={1.5} fill="#fff" />
          </g>
        ) : null}
        {STREAMS.map((st, i) => {
          const t = rebuild(st.start);
          if (t <= 0 || t >= 1) return null;
          return <Shard key={`rebuild-${i}`} at={lerpPoint(MESH[st.from].at, server, t)} opacity={Math.min(1, Math.sin(t * Math.PI) * 2)} />;
        })}
        {/* A green burst as the session comes back up on the server. */}
        {burst > 0 && burst < 1 ? (
          <circle cx={server[0]} cy={server[1]} r={50 + burst * 90} fill="none" stroke={color.green} strokeWidth={3 - burst * 2} opacity={(1 - burst) * 0.6} />
        ) : null}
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
                at={laptop}
                label={MESH.laptop.label}
                opacity={1 - gone * 0.5}
                highlight={1 - p(0.14, 0.24)}
                activity={activity}
                frame={frame}
                deadBattery={dead}
                // Blinks while the laptop fades out; holds steady once it's fully greyed.
                batterySettled={gone >= 1}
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
