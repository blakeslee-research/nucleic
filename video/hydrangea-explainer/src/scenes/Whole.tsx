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

// A diamond of hex cells, symmetric about y = 200 like the three rows feeding it, filling
// in more densely toward the right.
const R = 36;
export const LATTICE: {at: Point; fill: number}[] = [
  {at: [366, 200], fill: 0},
  {at: [420, 169], fill: 0.04},
  {at: [420, 231], fill: 0.04},
  {at: [474, 138], fill: 0.1},
  {at: [474, 200], fill: 0.18},
  {at: [474, 262], fill: 0.1},
  {at: [528, 169], fill: 0.3},
  {at: [528, 231], fill: 0.3},
  {at: [582, 200], fill: 0.6},
];

// Each row lands on the first cell's matching edge: upper-left vertex, left vertex, lower-left vertex.
const H = (R * Math.sqrt(3)) / 2;
const ENDS: Point[] = [
  [366 - R / 2, 200 - H],
  [366 - R, 200],
  [366 - R / 2, 200 + H],
];

const ROW_END = 240;
const curve = (y: number, i: number): [Point, Point, Point, Point] => {
  const end = ENDS[i];
  return [[ROW_END, y], [ROW_END + 40, y], [end[0] - 36, end[1]], end];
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
          // `fillSpeed` compresses both each cell's fill and the stagger between cells.
          const start = 0.24 + (i * 0.05) / fillSpeed;
          const t = p(start, start + 0.16 / fillSpeed);
          return <Hex key={i} at={cell.at} r={R} fill={cell.fill * t + 0.04 * t} opacity={Math.min(1, t * 1.6)} strokeOpacity={0.5} />;
        })}
      </Stage>
    </SceneShell>
  );
};
