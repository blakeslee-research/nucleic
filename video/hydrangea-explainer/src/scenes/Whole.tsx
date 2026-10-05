import {useCurrentFrame} from 'remotion';
import {bezierPoint, useProgress} from '../anim';
import {Caption} from '../components/Caption';
import {Hex, type Point} from '../components/Diagram';
import {SceneShell} from '../components/SceneShell';
import {Stage} from '../components/Stage';
import {color, font} from '../theme';
import type {CaptionCard} from '../timeline';

const ROWS = [
  {name: 'transcript', note: 'every word', y: 150},
  {name: 'history', note: 'every change', y: 200},
  {name: 'workspace', note: 'every edit', y: 250},
];

// The page's lattice (website hydrangea.html, second figure), re-centred on y = 200.
const R = 36;
const LATTICE: {at: Point; fill: number; label?: string}[] = [
  {at: [366, 184], fill: 0},
  {at: [420, 153], fill: 0},
  {at: [420, 215], fill: 0},
  {at: [474, 184], fill: 0.12},
  {at: [474, 246], fill: 0.08, label: 'kept'},
  {at: [528, 153], fill: 0.18},
  {at: [528, 215], fill: 0.34},
  {at: [582, 184], fill: 0.6, label: 'sealed'},
  {at: [582, 246], fill: 0.24, label: 'yours'},
];

const ROW_END = 240;
const curve = (y: number, i: number): [Point, Point, Point, Point] => {
  const to = LATTICE[i === 0 ? 1 : i === 1 ? 0 : 2].at;
  const end: Point = [to[0] - R + 4, to[1]];
  return [[ROW_END, y], [ROW_END + 48, y], [end[0] - 50, end[1]], end];
};

/** Session records crystallising into the permanent, sealed lattice. */
export const Whole: React.FC<{cards: CaptionCard[]}> = ({cards}) => {
  const frame = useCurrentFrame();
  const p = useProgress();
  const flowing = p(0.18, 0.28) * (1 - p(0.9, 1));

  return (
    <SceneShell>
      <Caption cards={cards} />
      <Stage>
        {ROWS.map((row, i) => {
          const t = p(0.03 + i * 0.07, 0.18 + i * 0.07);
          return (
            <g key={row.name} opacity={t} transform={`translate(${(1 - t) * -24} 0)`}>
              <rect x={14} y={row.y - 19} width={ROW_END - 14} height={38} rx={10} fill={color.panel} stroke={color.line} />
              <text x={32} y={row.y + 4.5} fontFamily={font.mono} fontSize={13} fill={color.inkSoft}>
                {row.name}
                <tspan fill={color.inkFaint}> · {row.note}</tspan>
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
          const t = p(0.24 + i * 0.05, 0.4 + i * 0.05);
          return <Hex key={i} at={cell.at} r={R} fill={cell.fill * t + 0.04 * t} opacity={Math.min(1, t * 1.6)} strokeOpacity={0.5} />;
        })}
        {LATTICE.filter((c) => c.label).map((cell, i) => (
          <text
            key={cell.label}
            x={cell.at[0]}
            y={cell.at[1] + 4}
            textAnchor="middle"
            fontFamily={font.mono}
            fontSize={11.5}
            fill={cell.fill > 0.5 ? '#fff' : color.accentDeep}
            opacity={p(0.7 + i * 0.05, 0.8 + i * 0.05)}
          >
            {cell.label}
          </text>
        ))}
        <g fontFamily={font.mono} fontSize={12} fill={color.inkFaint} textAnchor="middle" opacity={p(0.55, 0.7)}>
          <text x={122} y={310}>live session</text>
          <text x={474} y={310}>the permanent record</text>
        </g>
      </Stage>
    </SceneShell>
  );
};
