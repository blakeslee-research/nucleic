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

// The lattice the records crystallise into: hex cells in the abstract shape of a brain seen in
// sagittal cross-section, facing left, so the records flow in at the frontal lobe. The cerebrum
// domes over the temporal lobe; the cerebellum tucks in at the lower back, and the brainstem
// descends between them. Cells fill in more densely toward the back.
const R = 10.5;
const H = (R * Math.sqrt(3)) / 2;

const inEllipse = ([x, y]: Point, cx: number, cy: number, rx: number, ry: number) => ((x - cx) / rx) ** 2 + ((y - cy) / ry) ** 2 <= 1;
const nearSegment = ([x, y]: Point, [ax, ay]: Point, [bx, by]: Point, r: number) => {
  const t = Math.max(0, Math.min(1, ((x - ax) * (bx - ax) + (y - ay) * (by - ay)) / ((bx - ax) ** 2 + (by - ay) ** 2)));
  return Math.hypot(x - (ax + t * (bx - ax)), y - (ay + t * (by - ay))) <= r;
};
const BRAIN = {
  // The cerebrum's dome, rounding down to the occipital pole at the back, its underside held up
  // so the temporal lobe can bulge beneath it.
  cerebrum: (p: Point) => (inEllipse(p, 448, 166, 140, 90) || inEllipse(p, 546, 190, 58, 48)) && p[1] <= 232,
  temporal: (p: Point) => inEllipse(p, 424, 238, 80, 30),
  // Where the brainstem meets the cerebrum, between the temporal lobe and the cerebellum.
  core: (p: Point) => inEllipse(p, 496, 236, 32, 17),
  cerebellum: (p: Point) => inEllipse(p, 550, 264, 44, 29),
  brainstem: (p: Point) => nearSegment(p, [490, 236], [512, 340], 13),
};
// The gaps that make it read as a brain: the lateral fissure between the frontal and temporal
// lobes, and the tentorium between the back of the cerebrum and the cerebellum. Each runs in
// from the outline and stops short of the middle.
const GAPS = [
  (p: Point) => nearSegment(p, [320, 238], [378, 224], 7),
  (p: Point) => p[0] > 528 && nearSegment(p, [528, 240], [616, 232], 6),
];
const inBrain = (p: Point) => Object.values(BRAIN).some((part) => part(p)) && !GAPS.some((gap) => gap(p));

/** A flat-topped hex grid over the outline's box, keeping the cells whose centres fall inside. */
const cells: Point[] = [];
for (let col = 0; ; col++) {
  const x = 302 + col * 1.5 * R;
  if (x > 624) break;
  for (let y = 76 + (col % 2) * H; y < 352; y += 2 * H) {
    if (inBrain([x, y])) cells.push([x, y]);
  }
}
const X0 = Math.min(...cells.map((c) => c[0]));
const X1 = Math.max(...cells.map((c) => c[0]));
/** Deterministic jitter, so the fill reads as organic rather than banded. */
const jitter = (i: number) => {
  const v = Math.sin(i * 127.1 + 311.7) * 43758.5453;
  return v - Math.floor(v);
};

/** `wave` (0 at the front, 1 at the back) times each cell's fill as a sweep from the records' entry. */
export const LATTICE: {at: Point; fill: number; wave: number}[] = cells.map((at, i) => {
  const wave = (at[0] - X0) / (X1 - X0);
  return {at, wave, fill: Math.min(0.6, 0.03 + 0.45 * wave ** 1.6 + 0.12 * jitter(i))};
});

// Each row lands on the left vertex of the frontmost cell level with it.
const frontAt = (y: number): Point => {
  const level = cells.filter((c) => Math.abs(c[1] - y) <= H);
  const [x, cy] = level.reduce((a, b) => (b[0] < a[0] ? b : a));
  return [x - R, cy];
};
const ENDS: Point[] = ROWS.map((row) => frontAt(row.y));

/** When a cell starts filling: a 0.4-long sweep from the front of the brain to the back. */
export const latticeStart = (wave: number, fillSpeed = 1) => 0.24 + (wave * 0.4) / fillSpeed;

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
          // `fillSpeed` compresses both each cell's fill and the sweep from front to back.
          const start = latticeStart(cell.wave, fillSpeed);
          const t = p(start, start + 0.16 / fillSpeed);
          return <Hex key={i} at={cell.at} r={R} fill={cell.fill * t + 0.04 * t} opacity={Math.min(1, t * 1.6)} strokeOpacity={0.5} />;
        })}
      </Stage>
    </SceneShell>
  );
};
