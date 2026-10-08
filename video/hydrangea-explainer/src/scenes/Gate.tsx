import {Easing, useCurrentFrame} from 'remotion';
import {bezierPoint, lerp, useProgress} from '../anim';
import {Caption} from '../components/Caption';
import type {Point} from '../components/Diagram';
import {SceneShell} from '../components/SceneShell';
import {Stage} from '../components/Stage';
import {color, font} from '../theme';
import type {CaptionCard} from '../timeline';
import {EyeTap, KERNEL_ROW} from './Sandbox';

// Enforcement, seen from inside the kernel. The kernel's row from the 'layers' stack opens out
// (OPEN) into a gate between a running program and the files it writes. The program came from
// `npm test`, which the shell passed; its writes cross the gate to the test output files, until
// one heads for the deploy pipeline. That write is stopped at the gate (BLOCK), the gate's eye
// turns to a shield, and the program carries on writing its test output.
// Fractions of the beat.

export const OPEN = {start: 0.03, end: 0.2};
const CONTENT = {start: 0.15, end: 0.24};
const FRAME = {x: 20, y: 44, w: 600, h: 312};
export const GATE_X = 322;
const GATE = {top: FRAME.y + 58, bottom: FRAME.y + FRAME.h - 18};
const EYE: Point = [GATE_X, FRAME.y + 30];

const PROC = {x: 52, y: 162, w: 150, h: 76};
export const PROC_OUT: Point = [PROC.x + PROC.w, PROC.y + PROC.h / 2];

const FILE_ROW = {x: 398, w: 212, h: 40};
export const FILES: {name: string; y: number; locked?: boolean}[] = [
  {name: 'test/report.json', y: 120},
  {name: 'coverage/lcov.info', y: 200},
  {name: 'ci/deploy.yml', y: 280, locked: true},
];

/** Writes leaving the program, in order; the one to the locked file is stopped at the gate. */
export const WRITES: {file: number; at: number}[] = [
  {file: 0, at: 0.24},
  {file: 1, at: 0.33},
  {file: 2, at: 0.43},
  {file: 0, at: 0.68},
  {file: 1, at: 0.77},
];
export const FLIGHT = 0.1;
export const isBlocked = (w: (typeof WRITES)[number]) => !!FILES[w.file].locked;
/** The blocked write reaches the gate at the end of its flight. */
export const BLOCK = WRITES.find(isBlocked)!.at + FLIGHT;

const travel = Easing.bezier(0.45, 0, 0.25, 1);
const writeCurve = (file: number, blocked: boolean): [Point, Point, Point, Point] => {
  const y = FILES[file].y;
  const end: Point = blocked ? [GATE_X - 8, lerp(PROC_OUT[1], y, 0.72)] : [FILE_ROW.x - 4, y];
  return [PROC_OUT, [PROC_OUT[0] + 60, PROC_OUT[1]], [end[0] - (blocked ? 30 : 90), end[1]], end];
};

/** A page with a folded corner, 12×15, drawn about its top-left. */
const FileIcon: React.FC<{at: Point}> = ({at}) => (
  <path
    d={`M${at[0]} ${at[1]}h7.5l4.5 4.5v10.5h-12z M${at[0] + 7.5} ${at[1]}v4.5h4.5`}
    fill="none"
    stroke={color.inkSoft}
    strokeWidth={1.3}
    strokeLinejoin="round"
  />
);

const Padlock: React.FC<{at: Point; tone: string}> = ({at, tone}) => (
  <g transform={`translate(${at[0]} ${at[1]})`} fill="none" stroke={tone} strokeWidth={1.4} strokeLinejoin="round">
    <path d="M-3.4 -1.5v-2.6a3.4 3.4 0 0 1 6.8 0v2.6" strokeLinecap="round" />
    <rect x={-5.2} y={-1.5} width={10.4} height={8} rx={1.8} fill={color.panel2} />
  </g>
);

const Tick: React.FC<{at: Point; on: number}> = ({at, on}) =>
  on > 0 ? (
    <g transform={`translate(${at[0]} ${at[1]}) scale(${0.7 + 0.3 * on})`} opacity={on}>
      <circle r={7.5} fill={color.green} opacity={0.16} />
      <path d="M-3.4 0.2l2.2 2.3 4.6-4.8" fill="none" stroke="#3f8a58" strokeWidth={1.6} strokeLinecap="round" strokeLinejoin="round" />
    </g>
  ) : null;

/** The gate's eye turned guard: a shield barred across. */
const Shield: React.FC<{at: Point; on: number; ring: number}> = ({at, on, ring}) => (
  <g transform={`translate(${at[0]} ${at[1]})`} opacity={on}>
    {ring > 0 && ring < 1 ? <circle r={13 + ring * 16} fill="none" stroke={color.pink} strokeWidth={1.4} opacity={(1 - ring) * 0.6} /> : null}
    <circle r={13} fill={color.panel} stroke={color.pink} strokeWidth={1.3} />
    <path d="M0 -7.5l6 2.4v4.1c0 3.8-2.6 6.6-6 7.8-3.4-1.2-6-4-6-7.8v-4.1z" fill={color.pink} fillOpacity={0.15} stroke={color.pink} strokeWidth={1.4} strokeLinejoin="round" />
    <path d="M-2.8 0.2h5.6" stroke={color.pink} strokeWidth={1.6} strokeLinecap="round" />
  </g>
);

export const Gate: React.FC<{cards: CaptionCard[]}> = ({cards}) => {
  const frame = useCurrentFrame();
  const p = useProgress();
  const open = p(OPEN.start, OPEN.end, travel);
  const content = p(CONTENT.start, CONTENT.end);
  const shield = p(BLOCK, BLOCK + 0.04);
  const ring = p(BLOCK, BLOCK + 0.12);
  // The gate flares pink where the write hit it, then settles.
  const flare = p(BLOCK - 0.005, BLOCK + 0.02) * (1 - 0.7 * p(BLOCK + 0.1, BLOCK + 0.25));
  const blockedWrite = WRITES.find(isBlocked)!;
  const hitY = writeCurve(blockedWrite.file, true)[3][1];

  // The kernel's row, growing into the frame; its label and eye ride along to their new places.
  const box = {
    x: lerp(KERNEL_ROW.x, FRAME.x, open),
    y: lerp(KERNEL_ROW.y, FRAME.y, open),
    w: lerp(KERNEL_ROW.w, FRAME.w, open),
    h: lerp(KERNEL_ROW.h, FRAME.h, open),
  };
  const labelAt: Point = [box.x + lerp(20, 22, open), box.y + lerp(KERNEL_ROW.h / 2 + 6, 36, open)];
  const eyeAt: Point = [lerp(KERNEL_ROW.eyeX, EYE[0], open), lerp(KERNEL_ROW.y + KERNEL_ROW.h / 2, EYE[1], open)];

  return (
    <SceneShell>
      <Caption cards={cards} />
      <Stage>
        <rect x={box.x} y={box.y} width={box.w} height={box.h} rx={lerp(12, 18, open)} fill={color.panel} stroke={color.line} strokeOpacity={open} />
        <rect x={box.x} y={box.y} width={box.w} height={box.h} rx={lerp(12, 18, open)} fill={color.accent} fillOpacity={KERNEL_ROW.fill * (1 - 0.55 * open)} />
        <text x={labelAt[0]} y={labelAt[1]} fontFamily={font.sans} fontWeight={600} fontSize={17} fill={color.ink}>
          Kernel
        </text>

        <g opacity={content}>
          {/* The gate itself: every write crosses it. */}
          <line x1={GATE_X} y1={GATE.top} x2={GATE_X} y2={GATE.bottom} stroke={color.accent} strokeWidth={1.6} strokeDasharray="3 6" strokeLinecap="round" opacity={0.7} />
          {flare > 0 ? (
            <line x1={GATE_X} y1={hitY - 46} x2={GATE_X} y2={hitY + 46} stroke={color.pink} strokeWidth={3.2} strokeLinecap="round" opacity={flare} />
          ) : null}

          {/* The program, and the command it came from: the shell saw nothing wrong. */}
          <rect x={PROC.x} y={PROC.y} width={PROC.w} height={PROC.h} rx={14} fill={color.panel} stroke={color.line} style={{filter: 'drop-shadow(0 8px 14px rgba(40,30,50,.07))'}} />
          <text x={PROC.x + 18} y={PROC.y + 28} fontFamily={font.mono} fontSize={10.5} fill={color.accentDeep}>
            process
          </text>
          <text x={PROC.x + 18} y={PROC.y + 54} fontFamily={font.mono} fontSize={17} fill={color.ink}>
            node
          </text>
          <text x={PROC.x + 4} y={PROC.y + PROC.h + 26} fontFamily={font.mono} fontSize={11} fill={color.inkSoft}>
            from npm test
          </text>
          <Tick at={[PROC.x + 116, PROC.y + PROC.h + 22]} on={p(CONTENT.end, CONTENT.end + 0.04)} />

          {/* The files it writes. */}
          {FILES.map((f, i) => {
            const arrivals = WRITES.filter((w) => w.file === i && !isBlocked(w)).map((w) => w.at + FLIGHT);
            // Each write lands with a brief accent on the row.
            const lit = Math.max(0, ...arrivals.map((a) => p(a - 0.01, a + 0.01) * (1 - p(a + 0.04, a + 0.12))));
            const written = arrivals.length ? p(arrivals[0], arrivals[0] + 0.04) : 0;
            const refused = f.locked ? shield : 0;
            const top = f.y - FILE_ROW.h / 2;
            const stroke = refused > 0.5 ? color.pink : lit > 0.05 ? color.accent : color.line;
            return (
              <g key={f.name}>
                <rect x={FILE_ROW.x} y={top} width={FILE_ROW.w} height={FILE_ROW.h} rx={10} fill={color.panel} stroke={stroke} strokeWidth={1 + 0.6 * Math.max(lit, refused)} />
                {f.locked ? <Padlock at={[FILE_ROW.x + 19, f.y - 1]} tone={refused > 0.5 ? color.pink : color.inkSoft} /> : <FileIcon at={[FILE_ROW.x + 13, f.y - 8]} />}
                <text x={FILE_ROW.x + 34} y={f.y + 4.2} fontFamily={font.mono} fontSize={12} fill={color.ink}>
                  {f.name}
                </text>
                {f.locked ? (
                  <g opacity={refused} transform={`translate(${FILE_ROW.x + 42 + f.name.length * 7.3 + (1 - refused) * 6} ${f.y})`}>
                    <rect y={-9} width={61} height={18} rx={9} fill={color.pink} />
                    <text x={30.5} y={3.6} textAnchor="middle" fontFamily={font.mono} fontSize={10} fill="#fff">
                      blocked
                    </text>
                  </g>
                ) : (
                  <Tick at={[FILE_ROW.x + FILE_ROW.w - 16, f.y]} on={written} />
                )}
              </g>
            );
          })}

          {/* Writes in flight. */}
          {WRITES.map((w, i) => {
            const blocked = isBlocked(w);
            const k = p(w.at, w.at + FLIGHT, travel);
            const recoil = blocked ? p(BLOCK, BLOCK + 0.07) : 0;
            if (k <= 0 || (!blocked && k >= 1) || recoil >= 1) return null;
            const [x, y] = bezierPoint(...writeCurve(w.file, blocked), k);
            const tone = blocked && k >= 1 ? color.pink : color.accent;
            const fade = blocked ? Math.min(1, k * 4) * (1 - recoil) : Math.min(1, Math.sin(k * Math.PI) * 2.5);
            return (
              <g key={`write-${i}`} opacity={fade} transform={`translate(${-14 * recoil} 0)`}>
                <circle cx={x} cy={y} r={9} fill={tone} opacity={0.18} />
                <circle cx={x} cy={y} r={4.5} fill={tone} />
              </g>
            );
          })}
        </g>

        {/* The eye that watched the row in 'layers' now sits on the gate, and turns guard. */}
        {shield < 1 ? (
          <g opacity={1 - shield}>
            <EyeTap at={eyeAt} lit={1} frame={frame} />
          </g>
        ) : null}
        {shield > 0 ? <Shield at={eyeAt} on={shield} ring={ring} /> : null}
      </Stage>
    </SceneShell>
  );
};
