import {useCurrentFrame} from 'remotion';
import {useProgress} from '../anim';
import {Caption} from '../components/Caption';
import {Device, Link, MESH, MESH_LINKS, Padlock, Shard, midpoint, type DeviceKind} from '../components/Diagram';
import {SceneShell} from '../components/SceneShell';
import {Stage} from '../components/Stage';
import {color, font} from '../theme';
import type {CaptionCard} from '../timeline';
import {CopyBadge, lerpPoint, rand} from './common';

// Two waves of sealed shards: laptop → its neighbours, then on to the phone.
const FLIGHTS: {from: DeviceKind; to: DeviceKind; start: number}[] = [
  {from: 'laptop', to: 'desktop', start: 0.1},
  {from: 'laptop', to: 'server', start: 0.13},
  {from: 'desktop', to: 'phone', start: 0.3},
  {from: 'server', to: 'phone', start: 0.33},
];
const SPAN = 0.16;

const arrival = (kind: DeviceKind) => {
  if (kind === 'laptop') return 0;
  const first = Math.min(...FLIGHTS.filter((f) => f.to === kind).map((f) => f.start));
  return first + SPAN * 0.7;
};

const GLYPHS = 'a9F3x7Qe0Lk2Zp8Rw5Yb1Nc6Vh4Mt';

/** Copies spread across the mesh; what a holding machine actually sees is noise. */
export const Mirror: React.FC<{cards: CaptionCard[]}> = ({cards}) => {
  const frame = useCurrentFrame();
  const p = useProgress();
  const sealed = p(0.5, 0.62);
  // Re-roll the ciphertext a few times a second; seeded so every render matches.
  const tick = Math.floor(frame / 5);
  const noise = (row: number) =>
    Array.from({length: 14}, (_, i) => GLYPHS[Math.floor(rand(tick * 131.7 + row * 977.3 + i * 13.1) * GLYPHS.length)]).join('');

  return (
    <SceneShell>
      <Caption cards={cards} />
      <Stage>
        {MESH_LINKS.map(([a, b]) => (
          <Link key={`${a}-${b}`} a={MESH[a].at} b={MESH[b].at} />
        ))}
        {MESH_LINKS.map(([a, b], i) => (
          <Padlock key={`lock-${i}`} at={midpoint(MESH[a].at, MESH[b].at)} scale={1 + sealed * 0.25 * Math.sin(Math.min(1, sealed) * Math.PI)} />
        ))}
        {(Object.keys(MESH) as DeviceKind[]).map((kind) => (
          <Device
            key={kind}
            kind={kind}
            at={MESH[kind].at}
            label={MESH[kind].label}
            highlight={p(arrival(kind), arrival(kind) + 0.06)}
            activity={kind === 'laptop' ? 1 : 0}
            frame={frame}
          />
        ))}
        {(Object.keys(MESH) as DeviceKind[]).map((kind) => (
          <CopyBadge key={`badge-${kind}`} at={MESH[kind].at} fill={kind === 'laptop' ? p(0, 0.08) : p(arrival(kind), arrival(kind) + 0.1)} />
        ))}
        {FLIGHTS.flatMap((f, i) =>
          [0, 1, 2].map((k) => {
            const t = p(f.start + k * 0.035, f.start + k * 0.035 + SPAN * 0.7);
            if (t <= 0 || t >= 1) return null;
            return <Shard key={`s-${i}-${k}`} at={lerpPoint(MESH[f.from].at, MESH[f.to].at, t)} opacity={Math.sin(t * Math.PI) * 1.4} />;
          }),
        )}
        {/* What a machine holding a copy can see. */}
        <g opacity={sealed} transform={`translate(${320 - 92} ${205 - 40 + (1 - sealed) * 10})`}>
          <rect width={184} height={80} rx={12} fill={color.panel} stroke={color.line} />
          <text x={14} y={22} fontFamily={font.mono} fontSize={10} fill={color.inkFaint} letterSpacing="0.08em">
            WHAT YOUR SERVER SEES
          </text>
          {[0, 1].map((row) => (
            <text key={row} x={14} y={44 + row * 18} fontFamily={font.mono} fontSize={13} fill={color.accentDeep} opacity={0.75}>
              {noise(row)}
            </text>
          ))}
          <g transform="translate(158 46)">
            <rect x={0} y={6} width={14} height={10} rx={2.4} fill={color.paper} stroke={color.green} strokeWidth={1.4} />
            <path d="M3 6V4a4 4 0 0 1 8 0v2" fill="none" stroke={color.green} strokeWidth={1.4} />
          </g>
        </g>
      </Stage>
    </SceneShell>
  );
};
