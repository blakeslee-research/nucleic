import {useCurrentFrame} from 'remotion';
import {bezierPoint, useProgress, useSceneLength} from '../anim';
import {Caption} from '../components/Caption';
import {Hex, type Point} from '../components/Diagram';
import {SceneShell} from '../components/SceneShell';
import {Stage} from '../components/Stage';
import {FPS, color, font} from '../theme';
import type {CaptionCard} from '../timeline';

export const ROWS = [
  {name: 'conversation', y: 150},
  {name: 'actions', y: 200},
  {name: 'workspace', y: 250},
];

// The lattice the records crystallise into: a handful of hex cells in the rough shape of a brain
// seen side-on, facing left, so the records flow in at the front. A domed top, a bulge beneath
// the front half, a stem dropping from the back half and a small lobe tucked behind it. Cells
// fill in more densely toward the back.
const R = 36;
const H = (R * Math.sqrt(3)) / 2;
/**
 * A cell of the flat-topped grid by column `c` (from the front) and its centre's height in
 * half-steps `h` from y = 200: even columns sit on odd half-steps and odd columns on even ones.
 */
const hex = (c: number, h: number): Point => [324 + c * 1.5 * R, 200 + h * H];
// Roughly a circle with its lower-front quarter cut away: the front and crown above the cut, a
// smooth rounded back, the lower back filled in, and the stem tapering to a point at the cut's
// inner corner.
const CELLS: Point[] = [
  hex(0, -1), // the front
  hex(1, -2), hex(1, 0),
  hex(2, -3), hex(2, -1),
  hex(3, -4), hex(3, -2), hex(3, 0), hex(3, 2), hex(3, 4), // the crown down to the stem's point
  hex(4, -3), hex(4, -1), hex(4, 1), hex(4, 3),
  hex(5, -2), hex(5, 0), hex(5, 2), // the rounded back
];
const FILL = [0, 0.03, 0.05, 0.07, 0.09, 0.12, 0.16, 0.2, 0.24, 0.28, 0.3, 0.34, 0.38, 0.42, 0.48, 0.54, 0.6];

/** `wave` (0 for the first cell, 1 for the last) times each cell's fill as a sweep from the front. */
export const LATTICE: {at: Point; fill: number; wave: number}[] = CELLS.map((at, i) => ({
  at,
  fill: FILL[i],
  wave: i / (CELLS.length - 1),
}));

// The rows land along the front's underside, where the quarter is cut away: the front cell's
// left and lower-left vertices, and the lower-left vertex of the cell behind it.
const ENDS: Point[] = [
  [CELLS[0][0] - R, CELLS[0][1]],
  [CELLS[0][0] - R / 2, CELLS[0][1] + H],
  [CELLS[2][0] - R / 2, CELLS[2][1] + H],
];

/** When a cell starts filling: a 0.4-long sweep from the front to the back. */
export const latticeStart = (wave: number, fillSpeed = 1) => 0.24 + (wave * 0.4) / fillSpeed;

const ROW_END = 222;
const curve = (y: number, i: number): [Point, Point, Point, Point] => {
  const end = ENDS[i];
  const reach = (end[0] - ROW_END) * 0.45;
  return [[ROW_END, y], [ROW_END + reach, y], [end[0] - reach, end[1]], end];
};

/** Session records crystallising into the permanent, sealed lattice. */
/**
 * `actionSeconds` pins the animation to a fixed span instead of the scene's slot, so a shorter
 * slot trims the hold at the end without speeding up the rows.
 */
export const Whole: React.FC<{cards: CaptionCard[]; fillSpeed?: number; actionSeconds?: number}> = ({cards, fillSpeed = 1, actionSeconds}) => {
  const frame = useCurrentFrame();
  const length = useSceneLength();
  const progress = useProgress();
  const k = actionSeconds ? (actionSeconds * FPS) / length : 1;
  const p: typeof progress = (from, to, easing) => progress(from * k, to * k, easing);
  // Records only stream once the lattice they land in has started to form.
  const flowing = p(0.3, 0.4) * (1 - p(0.9, 1));

  return (
    <SceneShell>
      <Caption cards={cards} />
      <Stage>
        {ROWS.map((row, i) => {
          const t = p(0.03 + i * 0.07, 0.18 + i * 0.07);
          return (
            <g key={row.name} opacity={t} transform={`translate(${(1 - t) * -24} 0)`}>
              <rect x={14} y={row.y - 19} width={ROW_END - 14} height={38} rx={10} fill={color.panel} stroke={color.line} />
              <text x={32} y={row.y + 5} fontFamily={font.mono} fontSize={14} fill={color.inkSoft}>
                {row.name}
              </text>
            </g>
          );
        })}
        {ROWS.map((row, i) => {
          const c = curve(row.y, i);
          const d = `M${c[0][0]},${c[0][1]} C${c[1][0]},${c[1][1]} ${c[2][0]},${c[2][1]} ${c[3][0]},${c[3][1]}`;
          return (
            <path
              key={`c-${i}`}
              d={d}
              fill="none"
              stroke={color.accent}
              strokeWidth={1.6}
              opacity={0.45}
              pathLength={1}
              strokeDasharray={1}
              strokeDashoffset={1 - p(0.14 + i * 0.05, 0.3 + i * 0.05)}
            />
          );
        })}
        {/* Records streaming into the lattice. */}
        {ROWS.flatMap((row, i) =>
          [0, 1, 2].map((k) => {
            const t = ((frame / 34 + k / 3 + i * 0.17) % 1 + 1) % 1;
            const [x, y] = bezierPoint(...curve(row.y, i), t);
            return <circle key={`dot-${i}-${k}`} cx={x} cy={y} r={3} fill={color.accent} opacity={flowing * Math.sin(t * Math.PI)} />;
          }),
        )}
        {LATTICE.map((cell, i) => {
          // `fillSpeed` compresses both each cell's fill and the sweep from front to back.
          const start = latticeStart(cell.wave, fillSpeed);
          const t = p(start, start + 0.16 / fillSpeed);
          return <Hex key={i} at={cell.at} r={R} fill={cell.fill * t + 0.04 * t} opacity={Math.min(1, t * 1.6)} strokeOpacity={0.5} />;
        })}
      </Stage>
    </SceneShell>
  );
};
