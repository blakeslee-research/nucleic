import {color, font, orbit} from '../theme';

// SVG primitives in the page's figure vocabulary: soft device cards, accent links,
// green padlocks, and the hex-shard lattice. All coordinates are 640×400 diagram space.

export type DeviceKind = 'laptop' | 'desktop' | 'phone' | 'server';
export type Point = [number, number];

export const CARD = {w: 92, h: 76} as const;

/** The mesh used across scenes: a diamond, so every device has two direct links. */
export const MESH: Record<DeviceKind, {at: Point; label: string}> = {
  laptop: {at: [320, 80], label: 'Laptop'},
  desktop: {at: [116, 205], label: 'Desktop'},
  server: {at: [524, 205], label: 'Your server'},
  phone: {at: [320, 326], label: 'iPhone'},
};

export const MESH_LINKS: [DeviceKind, DeviceKind][] = [
  ['laptop', 'desktop'],
  ['laptop', 'server'],
  ['desktop', 'phone'],
  ['server', 'phone'],
];

export const midpoint = (a: Point, b: Point): Point => [(a[0] + b[0]) / 2, (a[1] + b[1]) / 2];

const ink = {fill: 'none', stroke: color.ink, strokeWidth: 1.8, strokeLinecap: 'round' as const};

const Glyph: React.FC<{kind: DeviceKind}> = ({kind}) => {
  switch (kind) {
    case 'laptop':
      return (
        <g {...ink}>
          <rect x={24} y={17} width={44} height={30} rx={4} />
          <path d="M15 54h62" />
        </g>
      );
    case 'desktop':
      return (
        <g {...ink}>
          <rect x={24} y={14} width={44} height={30} rx={4} />
          <path d="M38 54h16M46 44v10" />
        </g>
      );
    case 'phone':
      return (
        <g {...ink}>
          <rect x={34} y={12} width={24} height={44} rx={5} />
          <path d="M43 50h6" />
        </g>
      );
    case 'server':
      return (
        <>
          <g {...ink}>
            <rect x={26} y={16} width={40} height={14} rx={3} />
            <rect x={26} y={36} width={40} height={14} rx={3} />
          </g>
          <g fill={color.ink}>
            <circle cx={33} cy={23} r={1.6} />
            <circle cx={33} cy={43} r={1.6} />
          </g>
        </>
      );
  }
};

/** Inner screen box for each glyph, where activity and status marks are drawn. */
const SCREEN: Record<DeviceKind, {x: number; y: number; w: number; h: number}> = {
  laptop: {x: 24, y: 17, w: 44, h: 30},
  desktop: {x: 24, y: 14, w: 44, h: 30},
  phone: {x: 34, y: 12, w: 24, h: 38},
  server: {x: 26, y: 16, w: 40, h: 34},
};

export type DeviceStatus = 'none' | 'lost' | 'ok' | 'sleep';

export const Device: React.FC<{
  kind: DeviceKind;
  at: Point;
  label?: string;
  scale?: number;
  opacity?: number;
  highlight?: number;
  status?: DeviceStatus;
  statusProgress?: number;
  /** 0..1 activity pulse drawn on the screen: a working session. */
  activity?: number;
  /** Frame, for the activity animation. */
  frame?: number;
  labelOpacity?: number;
}> = ({kind, at, label, scale = 1, opacity = 1, highlight = 0, status = 'none', statusProgress = 1, activity = 0, frame = 0, labelOpacity = 1}) => {
  const s = SCREEN[kind];
  const cx = s.x + s.w / 2;
  const cy = s.y + s.h / 2;
  const stroke = highlight > 0 ? `color-mix(in srgb, ${color.accent} ${Math.round(highlight * 100)}%, ${color.line})` : color.line;
  return (
    <g transform={`translate(${at[0]} ${at[1]}) scale(${scale}) translate(${-CARD.w / 2} ${-CARD.h / 2})`}>
      {/* Opaque underlay: a dimmed card must still hide the links that end at its centre. */}
      <rect width={CARD.w} height={CARD.h} rx={16} fill={color.paper} opacity={Math.min(1, opacity * 3)} />
      <g opacity={opacity}>
      <rect
        width={CARD.w}
        height={CARD.h}
        rx={16}
        fill={color.panel}
        stroke={stroke}
        strokeWidth={1 + highlight * 0.6}
        style={{filter: 'drop-shadow(0 10px 18px rgba(40,30,50,.10))'}}
      />
      <Glyph kind={kind} />
      {activity > 0 ? (
        kind === 'server' ? <RackActivity level={activity} frame={frame} /> : <Activity box={s} level={activity} frame={frame} />
      ) : null}
      {status === 'lost' ? (
        <g stroke={color.pink} strokeWidth={2.2} strokeLinecap="round" opacity={statusProgress}>
          <path d={`M${cx - 8} ${cy - 8}l${16 * statusProgress} ${16 * statusProgress}`} />
          <path d={`M${cx + 8} ${cy - 8}l${-16 * statusProgress} ${16 * statusProgress}`} />
        </g>
      ) : null}
      {status === 'ok' ? (
        <path
          d={`M${cx - 9} ${cy}l6 6l12 -12`}
          fill="none"
          stroke={color.green}
          strokeWidth={2.4}
          strokeLinecap="round"
          strokeLinejoin="round"
          pathLength={1}
          strokeDasharray={1}
          strokeDashoffset={1 - statusProgress}
        />
      ) : null}
      {status === 'sleep' ? (
        <g opacity={statusProgress} transform={`translate(${cx - 8} ${cy - 9})`}>
          <path d="M14 11.5A7 7 0 0 1 6.4 3.6 7 7 0 1 0 14 11.5z" fill={color.accent} fillOpacity={0.18} stroke={color.accentDeep} strokeWidth={1.4} strokeLinejoin="round" />
          <text x={15} y={2} fontFamily={font.mono} fontSize={7} fill={color.accentDeep}>
            z
          </text>
        </g>
      ) : null}
      {label ? (
        <text x={CARD.w / 2} y={CARD.h + 17} textAnchor="middle" fontFamily={font.mono} fontSize={12} fill={color.inkSoft} opacity={labelOpacity}>
          {label}
        </text>
      ) : null}
      </g>
    </g>
  );
};

/** Three typing lines inside a screen: an agent session in progress. */
const Activity: React.FC<{box: {x: number; y: number; w: number; h: number}; level: number; frame: number}> = ({box, level, frame}) => {
  const rows = 3;
  return (
    <g opacity={level}>
      {Array.from({length: rows}, (_, i) => {
        const phase = ((frame / 18 + i * 0.37) % 1 + 1) % 1;
        const w = (box.w - 12) * (0.35 + 0.65 * (i === rows - 1 ? phase : 0.55 + 0.45 * ((i * 0.61) % 1)));
        return (
          <rect
            key={i}
            x={box.x + 6}
            y={box.y + 6 + i * ((box.h - 10) / rows)}
            width={Math.max(4, w)}
            height={3.2}
            rx={1.6}
            fill={i === 0 ? color.accent : color.inkFaint}
            opacity={i === 0 ? 0.9 : 0.55}
          />
        );
      })}
    </g>
  );
};

/** A server at work: a load bar pulsing inside each rack unit, beside its status dot. */
const RackActivity: React.FC<{level: number; frame: number}> = ({level, frame}) => (
  <g opacity={level}>
    {[23, 43].map((y, i) => {
      const load = 0.45 + 0.55 * Math.abs(Math.sin(frame / (11 + i * 4) + i));
      return (
        <g key={y}>
          <circle cx={33} cy={y} r={2.2} fill={color.green} />
          <rect x={39} y={y - 1.6} width={22 * load} height={3.2} rx={1.6} fill={color.accent} />
        </g>
      );
    })}
  </g>
);

/** A mesh link that draws on from `a` to `b`. Dashed and pink once broken. */
export const Link: React.FC<{a: Point; b: Point; progress?: number; opacity?: number; broken?: number}> = ({
  a,
  b,
  progress = 1,
  opacity = 1,
  broken = 0,
}) => (
  <g opacity={opacity}>
    <line
      x1={a[0]}
      y1={a[1]}
      x2={a[0] + (b[0] - a[0]) * progress}
      y2={a[1] + (b[1] - a[1]) * progress}
      stroke={color.accent}
      strokeWidth={2}
      strokeLinecap="round"
      opacity={1 - broken}
    />
    {broken > 0 ? (
      <line x1={a[0]} y1={a[1]} x2={b[0]} y2={b[1]} stroke={color.pink} strokeWidth={1.6} strokeDasharray="5 6" opacity={broken * 0.6} />
    ) : null}
  </g>
);

export const Padlock: React.FC<{at: Point; scale?: number; opacity?: number}> = ({at, scale = 1, opacity = 1}) => (
  <g transform={`translate(${at[0]} ${at[1]}) scale(${scale}) translate(-9 -13)`} opacity={opacity}>
    <rect x={0} y={6} width={18} height={13} rx={3} fill={color.paper} stroke={color.green} strokeWidth={1.6} />
    <path d="M4 6V4a5 5 0 0 1 10 0v2" fill="none" stroke={color.green} strokeWidth={1.6} />
  </g>
);

/** Flat-topped hexagon centred on `at`, the page's shard cell. */
export const Hex: React.FC<{at: Point; r?: number; fill?: number; opacity?: number; strokeOpacity?: number}> = ({
  at,
  r = 36,
  fill = 0,
  opacity = 1,
  strokeOpacity = 0.5,
}) => {
  const h = (r * Math.sqrt(3)) / 2;
  const d = `M${-r / 2},${-h} L${r / 2},${-h} L${r},0 L${r / 2},${h} L${-r / 2},${h} L${-r},0 Z`;
  return (
    <path
      d={d}
      transform={`translate(${at[0]} ${at[1]})`}
      fill={color.accent}
      fillOpacity={fill}
      stroke={color.accent}
      strokeOpacity={strokeOpacity}
      strokeWidth={1.4}
      opacity={opacity}
    />
  );
};

/** A small sealed shard in flight: a filled hex with a tiny lock tick. */
export const Shard: React.FC<{at: Point; r?: number; opacity?: number}> = ({at, r = 9, opacity = 1}) => (
  <g opacity={opacity}>
    <Hex at={at} r={r} fill={0.85} strokeOpacity={1} />
    <path d={`M${at[0] - 2.5} ${at[1] + 0.5}h5v3.5h-5z`} fill={color.panel} />
    <path d={`M${at[0] - 1.5} ${at[1] + 0.5}v-1.5a1.5 1.5 0 0 1 3 0v1.5`} fill="none" stroke={color.panel} strokeWidth={0.9} />
  </g>
);

/** The Nucleic orbit mark; `draw` 0→1 strokes each orbit on in turn. */
export const NucleicMark: React.FC<{size: number; draw?: number; spin?: number}> = ({size, draw = 1, spin = 0}) => {
  const orbits: [number, string][] = [
    [80, orbit.blue],
    [20, orbit.pink],
    [140, orbit.rust],
  ];
  return (
    <svg viewBox="0 0 100 100" width={size} height={size} style={{overflow: 'visible'}}>
      <g fill="none" strokeWidth={7} strokeLinecap="round" transform={`rotate(${spin} 50 50)`}>
        {orbits.map(([angle, stroke], i) => {
          const t = Math.min(1, Math.max(0, draw * 3 - i));
          return (
            <ellipse
              key={angle}
              cx={50}
              cy={50}
              rx={17}
              ry={40}
              transform={`rotate(${angle} 50 50)`}
              stroke={stroke}
              pathLength={1}
              strokeDasharray={1}
              strokeDashoffset={1 - t}
            />
          );
        })}
      </g>
    </svg>
  );
};
