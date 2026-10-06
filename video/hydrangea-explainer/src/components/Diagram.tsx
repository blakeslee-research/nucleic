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
  server: {at: [524, 205], label: 'Server'},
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

/** The laptop lid hinges here: the screen's bottom edge, just above the base. */
const HINGE_Y = 49;

const Glyph: React.FC<{kind: DeviceKind}> = ({kind}) => {
  switch (kind) {
    case 'laptop':
      // The screen is drawn by Device so it can fold shut with its contents.
      return (
        <g {...ink}>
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

export const Device: React.FC<{
  kind: DeviceKind;
  at: Point;
  label?: string;
  scale?: number;
  opacity?: number;
  highlight?: number;
  /** 0..1 draws a green tick badge on the card's corner: "this one took over". */
  ok?: number;
  /** 0..1 activity drawn on the screen: a working session. */
  activity?: number;
  /** Frame, for the activity animation. */
  frame?: number;
  /** From this frame on, activity stops moving and greys out. */
  frozenFrame?: number;
  /** Laptop only: 0 open → 1 lid folded shut onto the base. */
  lid?: number;
  labelOpacity?: number;
}> = ({kind, at, label, scale = 1, opacity = 1, highlight = 0, ok = 0, activity = 0, frame = 0, frozenFrame, lid = 0, labelOpacity = 1}) => {
  // The laptop lid folds toward the viewer about the hinge, so its screen shortens to a bar.
  const fold = 1 - lid;
  const s =
    kind === 'laptop'
      ? {...SCREEN.laptop, y: HINGE_Y - (HINGE_Y - SCREEN.laptop.y) * fold, h: Math.max(2, SCREEN.laptop.h * fold)}
      : SCREEN[kind];
  const stroke = highlight > 0 ? `color-mix(in srgb, ${color.accent} ${Math.round(highlight * 100)}%, ${color.line})` : color.line;
  const frozen = frozenFrame !== undefined && frame >= frozenFrame;
  const activityFrame = frozen ? frozenFrame : frame;
  const activityLayer =
    activity > 0 && fold > 0.45 ? (
      kind === 'server' ? (
        <RackActivity level={activity} frame={activityFrame} frozen={frozen} />
      ) : (
        <Activity box={s} level={activity * Math.min(1, (fold - 0.45) * 4)} frame={activityFrame} frozen={frozen} />
      )
    ) : null;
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
      {kind === 'laptop' ? (
        <rect x={s.x} y={s.y} width={s.w} height={s.h} rx={Math.min(4, s.h / 2)} {...ink} fill={lid > 0.9 ? color.ink : 'none'} />
      ) : null}
      {activityLayer}
      {ok > 0 ? (
        <g transform={`translate(${CARD.w - 6} ${CARD.h - 6}) scale(${ok})`}>
          <circle r={10} fill={color.green} />
          <path d="M-4.5 0.2l3 3l6 -6" fill="none" stroke="#fff" strokeWidth={2.2} strokeLinecap="round" strokeLinejoin="round" />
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

/** Three typing lines inside a screen: an agent session in progress (grey once frozen). */
const Activity: React.FC<{box: {x: number; y: number; w: number; h: number}; level: number; frame: number; frozen: boolean}> = ({
  box,
  level,
  frame,
  frozen,
}) => {
  const rows = 3;
  return (
    <g opacity={level} style={frozen ? {filter: 'grayscale(1)', opacity: level * 0.6} : undefined}>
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
const RackActivity: React.FC<{level: number; frame: number; frozen: boolean}> = ({level, frame, frozen}) => (
  <g opacity={level} style={frozen ? {filter: 'grayscale(1)', opacity: level * 0.6} : undefined}>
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

/** A mesh link that draws on from `a` to `b`. Fades to a grey dash once its device drops off. */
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
      <line x1={a[0]} y1={a[1]} x2={b[0]} y2={b[1]} stroke={color.inkFaint} strokeWidth={1.6} strokeDasharray="4 7" strokeLinecap="round" opacity={broken * 0.55} />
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

/** A third-party cloud, drawn in the same line weight as the device glyphs. */
export const Cloud: React.FC<{at: Point; scale?: number; opacity?: number}> = ({at, scale = 1, opacity = 1}) => (
  <g transform={`translate(${at[0]} ${at[1]}) scale(${scale}) translate(-32 -22)`} opacity={opacity}>
    <path
      d="M18 40h30a11 11 0 0 0 1.5-21.9A15 15 0 0 0 21 14.5 12.5 12.5 0 0 0 18 40z"
      fill={color.panel}
      stroke={color.inkFaint}
      strokeWidth={1.8}
      strokeLinejoin="round"
    />
  </g>
);

// Hydrangea's mark: a tight head of seven four-petal florets packed in a hexagon, shading
// from blue to pink across the head the way the flower does. Authored in a 100×100 box;
// neighbours sit 24 apart and reach ~16, so the petals overlap into one cluster.
const FLORETS: {at: Point; r: number; fill: string; turn: number}[] = [
  {at: [38, 28], r: 16, fill: color.blue, turn: 10},
  {at: [62, 28], r: 16, fill: color.accent, turn: 40},
  {at: [26, 50], r: 16, fill: '#6f96dc', turn: 30},
  {at: [74, 50], r: 16, fill: color.magenta, turn: 15},
  {at: [38, 72], r: 16, fill: '#a07ccc', turn: 45},
  {at: [62, 72], r: 16, fill: color.pink, turn: 25},
  {at: [50, 50], r: 17, fill: '#9a88d8', turn: 0},
];

const Floret: React.FC<{at: Point; r: number; fill: string; turn: number; scale: number}> = ({at, r, fill, turn, scale}) => (
  <g transform={`translate(${at[0]} ${at[1]}) rotate(${turn}) scale(${scale})`}>
    {[0, 90, 180, 270].map((a) => (
      // The paper-coloured edge keeps overlapping florets distinct.
      <ellipse key={a} cx={0} cy={-r * 0.48} rx={r * 0.36} ry={r * 0.5} transform={`rotate(${a})`} fill={fill} stroke={color.paper} strokeWidth={1.4} />
    ))}
    <circle r={r * 0.17} fill={color.paper} />
  </g>
);

/** `bloom` 0→1 opens the florets one after another (for the end card); 1 = static mark. */
export const HydrangeaMark: React.FC<{size: number; bloom?: number}> = ({size, bloom = 1}) => (
  <svg viewBox="0 0 100 100" width={size} height={size} style={{overflow: 'visible', display: 'block'}}>
    {FLORETS.map((f, i) => {
      const t = Math.max(0, Math.min(1, bloom * (FLORETS.length + 1) - i));
      // Ease-out-back: each floret opens with a slight overshoot and settles at 1.
      const s = 1 + 2.2 * (t - 1) ** 3 + 1.2 * (t - 1) ** 2;
      return <Floret key={i} {...f} scale={s} />;
    })}
  </svg>
);
