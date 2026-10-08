import {color, font} from '../theme';
import {Img} from 'remotion';
import {HYDRANGEA_MARK, asset} from '../assets';

// SVG primitives in the page's figure vocabulary: soft device cards, accent links,
// green padlocks, and the hex-shard lattice. All coordinates are 640×400 diagram space.

export type DeviceKind = 'laptop' | 'desktop' | 'phone' | 'server';
export type Point = [number, number];

export const CARD = {w: 92, h: 76} as const;

/** The mesh used across scenes: four devices on a diamond. */
export const MESH: Record<DeviceKind, {at: Point; label: string}> = {
  laptop: {at: [320, 80], label: 'Laptop'},
  desktop: {at: [116, 205], label: 'Desktop'},
  server: {at: [524, 205], label: 'Server'},
  phone: {at: [320, 326], label: 'Phone'},
};

/** A full mesh: every device links directly to every other (the four sides and both diagonals). */
export const MESH_LINKS: [DeviceKind, DeviceKind][] = [
  ['laptop', 'desktop'],
  ['laptop', 'server'],
  ['desktop', 'phone'],
  ['server', 'phone'],
  ['laptop', 'phone'],
  ['desktop', 'server'],
];

export const midpoint = (a: Point, b: Point): Point => [(a[0] + b[0]) / 2, (a[1] + b[1]) / 2];

const isDiagonal = (a: DeviceKind, b: DeviceKind) => {
  const pair = [a, b].sort().join('-');
  return pair === 'laptop-phone' || pair === 'desktop-server';
};


/**
 * Where a link's padlock sits. The two diagonals cross at the diamond's centre, so their
 * padlocks sit off-centre (a third of the way from the top/left device) to stay apart.
 */
export const lockPoint = (a: DeviceKind, b: DeviceKind): Point => {
  if (!isDiagonal(a, b)) return midpoint(MESH[a].at, MESH[b].at);
  const [from, to] = MESH[a].at[0] + MESH[a].at[1] <= MESH[b].at[0] + MESH[b].at[1] ? [a, b] : [b, a];
  const A = MESH[from].at;
  const B = MESH[to].at;
  return [A[0] + (B[0] - A[0]) * 0.33, A[1] + (B[1] - A[1]) * 0.33];
};

const ink = {fill: 'none', stroke: color.ink, strokeWidth: 1.8, strokeLinecap: 'round' as const};

// Laptop geometry: the base line spans x 15–77 at y 54; the open screen spans x 24–68, y 17–47.
const LAPTOP_CX = 46;
const BASE_W = 62;

/**
 * The lid as a quad seen from the front. As it folds toward the viewer its top edge drops
 * and, being nearer, widens; the hinge edge widens to the base's footprint; shut, it is a
 * thin slab exactly as wide as the base.
 */
const laptopLid = (lid: number) => {
  const t = Math.min(1, Math.max(0, lid));
  const lerp = (a: number, b: number) => a + (b - a) * t;
  const bottomY = lerp(47, 52);
  const topY = lerp(17, 49.5);
  const bottomW = lerp(44, BASE_W - 2);
  // Mid-fold the top edge is closest to the viewer, so it reads widest just before it lands.
  const topW = lerp(44, BASE_W) + Math.sin(t * Math.PI) * 4;
  const d = [
    `M${LAPTOP_CX - topW / 2} ${topY}`,
    `L${LAPTOP_CX + topW / 2} ${topY}`,
    `L${LAPTOP_CX + bottomW / 2} ${bottomY}`,
    `L${LAPTOP_CX - bottomW / 2} ${bottomY}`,
    'Z',
  ].join(' ');
  const w = Math.min(topW, bottomW);
  return {d, box: {x: LAPTOP_CX - w / 2, y: topY, w, h: Math.max(2, bottomY - topY)}};
};

const Glyph: React.FC<{kind: DeviceKind}> = ({kind}) => {
  switch (kind) {
    case 'laptop':
      // The screen (lid) is drawn by Device via laptopLid so it can fold shut with its contents.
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
  /** 0..1 dims the screen and shows a blinking empty battery: the machine has died. */
  deadBattery?: number;
  /** Once true, the dead battery stops blinking and holds steady (the machine is fully off). */
  batterySettled?: boolean;
  /** 0..1 shows a transfer badge on the card's corner: this session is about to move. */
  transfer?: number;
  labelOpacity?: number;
}> = ({
  kind,
  at,
  label,
  scale = 1,
  opacity = 1,
  highlight = 0,
  ok = 0,
  activity = 0,
  frame = 0,
  frozenFrame,
  lid = 0,
  deadBattery = 0,
  batterySettled = false,
  transfer = 0,
  labelOpacity = 1,
}) => {
  const fold = 1 - lid;
  const lidQuad = kind === 'laptop' ? laptopLid(lid) : null;
  const s = lidQuad ? lidQuad.box : SCREEN[kind];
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
      {/* Shut, the lid's back reads as a solid slab; until then it stays an outline. */}
      {lidQuad ? <path d={lidQuad.d} {...ink} strokeLinejoin="round" fill={lid > 0.96 ? color.inkSoft : 'none'} /> : null}
      {activityLayer}
      {deadBattery > 0 ? <DeadBattery box={s} level={deadBattery} frame={frame} settled={batterySettled} /> : null}
      {transfer > 0 ? (
        <g transform={`translate(${CARD.w - 6} ${CARD.h - 6}) scale(${transfer})`}>
          {/* A slow ring off the badge while the move is pending. */}
          <circle r={10 + ((frame / 20) % 1) * 9} fill="none" stroke={color.accent} strokeWidth={1.4} opacity={0.6 * (1 - ((frame / 20) % 1))} />
          <circle r={10} fill={color.accent} />
          <path d="M-5 -2.5h9l-2.6 -2.6M5 2.5h-9l2.6 2.6" fill="none" stroke="#fff" strokeWidth={1.8} strokeLinecap="round" strokeLinejoin="round" />
        </g>
      ) : null}
      {ok > 0 ? (
        <g transform={`translate(${CARD.w - 6} ${CARD.h - 6}) scale(${ok})`}>
          <circle r={10} fill={color.green} />
          <path d="M-4.5 0.2l3 3l6 -6" fill="none" stroke="#fff" strokeWidth={2.2} strokeLinecap="round" strokeLinejoin="round" />
        </g>
      ) : null}
      {label ? (
        // A paper halo lets mesh links (like the vertical diagonal) pass behind the label.
        <text
          x={CARD.w / 2}
          y={CARD.h + 17}
          textAnchor="middle"
          fontFamily={font.mono}
          fontSize={12}
          fill={color.inkSoft}
          opacity={labelOpacity}
          stroke={color.paper}
          strokeWidth={5}
          strokeLinejoin="round"
          paintOrder="stroke"
        >
          {label}
        </text>
      ) : null}
      </g>
    </g>
  );
};

/** A dimmed screen with an empty battery whose last sliver blinks red, then holds once the machine is off. */
const DeadBattery: React.FC<{box: {x: number; y: number; w: number; h: number}; level: number; frame: number; settled: boolean}> = ({
  box,
  level,
  frame,
  settled,
}) => {
  const cx = box.x + box.w / 2;
  const cy = box.y + box.h / 2;
  const blink = settled || Math.floor(frame / 12) % 2 === 0 ? 1 : 0.5;
  return (
    <g opacity={level}>
      <rect x={box.x + 1} y={box.y + 1} width={box.w - 2} height={box.h - 2} rx={3} fill={color.ink} opacity={0.08} />
      <g transform={`translate(${cx - 1} ${cy}) scale(${1.05 + 0.25 * level})`}>
        <rect x={-10} y={-5.5} width={18} height={11} rx={2.2} fill="none" stroke={color.inkSoft} strokeWidth={1.5} />
        <rect x={8.6} y={-2.2} width={2.4} height={4.4} rx={1} fill={color.inkSoft} />
        <rect x={-8} y={-3.5} width={3} height={7} rx={1} fill={color.pink} opacity={blink} />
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
export const Link: React.FC<{a: Point; b: Point; progress?: number; opacity?: number; broken?: number; width?: number}> = ({
  a,
  b,
  progress = 1,
  opacity = 1,
  broken = 0,
  width = 2,
}) => (
  <g opacity={opacity}>
    <line
      x1={a[0]}
      y1={a[1]}
      x2={a[0] + (b[0] - a[0]) * progress}
      y2={a[1] + (b[1] - a[1]) * progress}
      stroke={color.accent}
      strokeWidth={width}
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




/**
 * Hydrangea's mark: the flower head of the hydrangea.blakeslee.xyz favicon, without its stem and
 * with an extra ring (public/hydrangea-mark.svg, from scripts/make-hydrangea-mark.mjs).
 * `bloom` 0→1 opens it out from the centre; 1 = static.
 */
export const HydrangeaMark: React.FC<{size: number; bloom?: number}> = ({size, bloom = 1}) => {
  const t = Math.max(0, Math.min(1, bloom));
  // Ease-out-back: a slight overshoot as it settles.
  const s = 1 + 2.2 * (t - 1) ** 3 + 1.2 * (t - 1) ** 2;
  return (
    <Img
      src={asset(HYDRANGEA_MARK.file)}
      style={{
        display: 'block',
        width: size,
        height: size,
        opacity: Math.min(1, t * 2.5),
        transform: `scale(${s})`,
        transformOrigin: '50% 50%',
      }}
    />
  );
};

/** A cloud machine, drawn in the same line weight and ink as the device glyphs. */
export const Cloud: React.FC<{at: Point; scale?: number; opacity?: number}> = ({at, scale = 1, opacity = 1}) => (
  <g transform={`translate(${at[0]} ${at[1]}) scale(${scale}) translate(-32 -22)`} opacity={opacity}>
    <path
      d="M18 40h30a11 11 0 0 0 1.5-21.9A15 15 0 0 0 21 14.5 12.5 12.5 0 0 0 18 40z"
      fill={color.panel}
      stroke={color.ink}
      strokeWidth={1.8}
      strokeLinejoin="round"
    />
  </g>
);
