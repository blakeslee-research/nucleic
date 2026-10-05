import {color, font} from '../theme';
import {Hex, type Point} from '../components/Diagram';

/** Three tiny hexes on a device's shoulder: "this machine holds a sealed copy". */
export const CopyBadge: React.FC<{at: Point; fill: number; opacity?: number}> = ({at, fill, opacity = 1}) => {
  const [x, y] = [at[0] + 38, at[1] - 32];
  const r = 6.5;
  const cells: Point[] = [
    [x, y],
    [x + r * 1.5, y - r * 0.87],
    [x + r * 1.5, y + r * 0.87],
  ];
  return (
    <g opacity={opacity}>
      {cells.map((c, i) => (
        <Hex key={i} at={c} r={r} fill={Math.max(0, Math.min(1, fill * 3 - i)) * 0.75} strokeOpacity={0.9} />
      ))}
    </g>
  );
};

/** A mono pill label in diagram space. */
export const Chip: React.FC<{at: Point; text: string; tone?: 'ink' | 'accent' | 'green' | 'pink'; opacity?: number; size?: number}> = ({
  at,
  text,
  tone = 'ink',
  opacity = 1,
  size = 11,
}) => {
  const fg = {ink: color.inkSoft, accent: color.accentDeep, green: '#3f8a58', pink: color.pink}[tone];
  const w = text.length * size * 0.62 + 20;
  const h = size + 12;
  return (
    <g opacity={opacity} transform={`translate(${at[0] - w / 2} ${at[1] - h / 2})`}>
      <rect width={w} height={h} rx={h / 2} fill={color.panel} stroke={tone === 'ink' ? color.line : fg} strokeOpacity={tone === 'ink' ? 1 : 0.45} />
      <text x={w / 2} y={h / 2 + size * 0.36} textAnchor="middle" fontFamily={font.mono} fontSize={size} fill={fg}>
        {text}
      </text>
    </g>
  );
};

export const lerpPoint = (a: Point, b: Point, t: number): Point => [a[0] + (b[0] - a[0]) * t, a[1] + (b[1] - a[1]) * t];

/** Deterministic pseudo-random in [0,1), so every render and every player frame matches. */
export const rand = (seed: number) => {
  const x = Math.sin(seed * 127.1 + 311.7) * 43758.5453;
  return x - Math.floor(x);
};
