import {useCurrentFrame} from 'remotion';
import {bezierPoint, useProgress} from '../anim';
import {Caption} from '../components/Caption';
import {Device, Link, MESH, MESH_LINKS, Padlock, midpoint, type DeviceKind, type Point} from '../components/Diagram';
import {SceneShell} from '../components/SceneShell';
import {Stage} from '../components/Stage';
import {color, font} from '../theme';
import type {CaptionCard} from '../timeline';
import {Chip} from './common';

const JOB_PATH: [Point, Point, Point, Point] = [MESH.laptop.at, [430, 60], [530, 120], MESH.server.at];

/** "Here or Hydrangea?" — the chat flies to the server and keeps going while the laptop sleeps. */
export const Send: React.FC<{cards: CaptionCard[]}> = ({cards}) => {
  const frame = useCurrentFrame();
  const p = useProgress();
  const pick = p(0.14, 0.2);
  const fly = p(0.24, 0.42);
  const working = p(0.4, 0.46);
  const sleep = p(0.5, 0.58);
  const night = p(0.55, 0.98, (t) => t);

  // 11:58 pm → 2:40 am while the server works.
  const minutes = Math.round(23 * 60 + 58 + night * 162) % (24 * 60);
  const hh = Math.floor(minutes / 60) % 12 || 12;
  const clock = `${hh}:${String(minutes % 60).padStart(2, '0')} ${minutes >= 12 * 60 ? 'pm' : 'am'}`;

  // The chooser sits in the middle of the mesh, like the composer's Here / Hydrangea toggle.
  const seg = {x: 320 - 100, y: 186, w: 200, h: 36};
  const knobX = seg.x + 3 + pick * (seg.w / 2);

  return (
    <SceneShell>
      <Caption cards={cards} />
      <Stage>
        {MESH_LINKS.map(([a, b]) => (
          <Link key={`${a}-${b}`} a={MESH[a].at} b={MESH[b].at} opacity={0.55} />
        ))}
        {MESH_LINKS.map(([a, b], i) => (
          <Padlock key={`lock-${i}`} at={midpoint(MESH[a].at, MESH[b].at)} opacity={0.7} />
        ))}
        {(Object.keys(MESH) as DeviceKind[]).map((kind) => {
          const isLaptop = kind === 'laptop';
          const isServer = kind === 'server';
          return (
            <Device
              key={kind}
              kind={kind}
              at={MESH[kind].at}
              label={MESH[kind].label}
              opacity={isLaptop ? 1 - sleep * 0.45 : isServer ? 1 : 0.55}
              highlight={isServer ? working : isLaptop ? 1 - sleep : 0}
              activity={isServer ? working : isLaptop ? 1 - p(0.3, 0.4) : 0}
              frame={frame}
              status={isLaptop && sleep > 0 ? 'sleep' : 'none'}
              statusProgress={sleep}
            />
          );
        })}
        {/* The job in flight. */}
        {fly > 0 && fly < 1
          ? (() => {
              const [x, y] = bezierPoint(...JOB_PATH, fly);
              return (
                <g transform={`translate(${x - 28} ${y - 13})`} opacity={Math.min(1, Math.sin(fly * Math.PI) * 2)}>
                  <rect width={56} height={26} rx={8} fill={color.accent} />
                  <text x={28} y={17} textAnchor="middle" fontFamily={font.mono} fontSize={11} fill="#fff">
                    chat
                  </text>
                </g>
              );
            })()
          : null}
        {/* Here | Hydrangea chooser. */}
        <g opacity={p(0.02, 0.1) * (1 - p(0.46, 0.54))}>
          <text x={320} y={seg.y - 12} textAnchor="middle" fontFamily={font.mono} fontSize={11} fill={color.inkFaint}>
            new chat runs on
          </text>
          <rect x={seg.x} y={seg.y} width={seg.w} height={seg.h} rx={10} fill={color.panel2} stroke={color.line} />
          <rect x={knobX} y={seg.y + 3} width={seg.w / 2 - 6} height={seg.h - 6} rx={8} fill={color.panel} stroke={pick > 0.5 ? color.accent : color.line} style={{filter: 'drop-shadow(0 3px 6px rgba(40,30,50,.10))'}} />
          <text x={seg.x + seg.w / 4} y={seg.y + 23} textAnchor="middle" fontFamily={font.sans} fontWeight={600} fontSize={13} fill={pick < 0.5 ? color.ink : color.inkFaint}>
            Here
          </text>
          <text x={seg.x + (seg.w * 3) / 4} y={seg.y + 23} textAnchor="middle" fontFamily={font.sans} fontWeight={600} fontSize={13} fill={pick >= 0.5 ? color.accentDeep : color.inkFaint}>
            Hydrangea
          </text>
        </g>
        <Chip at={[MESH.server.at[0], MESH.server.at[1] + 82]} text={`working · ${clock}`} tone="accent" opacity={working * p(0.55, 0.62)} />
      </Stage>
    </SceneShell>
  );
};
