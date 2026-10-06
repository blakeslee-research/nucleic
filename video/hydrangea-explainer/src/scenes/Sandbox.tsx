import {Easing, useCurrentFrame} from 'remotion';
import {usePop, useProgress} from '../anim';
import {Caption} from '../components/Caption';
import type {Point} from '../components/Diagram';
import {SceneShell} from '../components/SceneShell';
import {Stage} from '../components/Stage';
import {color, font} from '../theme';
import type {CaptionCard} from '../timeline';
import {lerpPoint} from './common';

// Hydrangea's control system in one beat: each agent is isolated in its own environment,
// placed on the machine with room, risky actions wait for approval, and everything is logged.

type SandboxKind = 'container' | 'linux' | 'mac';
type HostId = 'desktop' | 'server';

const LABEL: Record<SandboxKind, string> = {container: 'container', linux: 'Linux VM', mac: 'macOS VM'};

const HOSTS: Record<HostId, {x: number; label: string}> = {
  desktop: {x: 40, label: 'Desktop'},
  server: {x: 340, label: 'Server'},
};
const HOST = {y: 60, w: 260, h: 176};
const TILE = {w: 104, h: 76};
const SLOTS = 2;
const slotAt = (host: HostId, slot: number): Point => [HOSTS[host].x + 20 + slot * (TILE.w + 12), HOST.y + 64];

const JOBS: {host: HostId; slot: number; kind: SandboxKind}[] = [
  {host: 'server', slot: 0, kind: 'container'},
  {host: 'desktop', slot: 0, kind: 'linux'},
  {host: 'server', slot: 1, kind: 'container'},
  {host: 'desktop', slot: 1, kind: 'mac'},
];
const START = 0.03;
const STEP = 0.07;
const FLIGHT = 0.07;
const ORIGIN: Point = [320, 22];
const arrival = (i: number) => START + i * STEP + FLIGHT;
const travel = Easing.bezier(0.45, 0, 0.25, 1);

// One sandbox asks before a risky step, then gets the go-ahead.
const GATED = 2;
const ASK = 0.42;
const APPROVED = 0.62;

// The activity ledger: one row per event, in the order they happen.
type LedgerKind = 'start' | 'ask' | 'ok';
const LEDGER: {at: number; kind: LedgerKind}[] = [
  ...JOBS.map((_, i) => ({at: arrival(i), kind: 'start' as const})),
  {at: ASK, kind: 'ask'},
  {at: APPROVED, kind: 'ok'},
];
const LEDGER_BOX = {x: 40, y: 256, w: 560, h: 92};

const SandboxIcon: React.FC<{kind: SandboxKind}> = ({kind}) => {
  const common = {fill: 'none', stroke: color.ink, strokeWidth: 1.6, strokeLinecap: 'round' as const, strokeLinejoin: 'round' as const};
  switch (kind) {
    case 'container':
      return (
        <g {...common}>
          <path d="M12 3l8 4.5v9L12 21l-8-4.5v-9z" />
          <path d="M4 7.5l8 4.5 8-4.5M12 12v9" />
        </g>
      );
    case 'linux':
      return (
        <g {...common}>
          <rect x={3} y={4} width={18} height={16} rx={2.5} />
          <path d="M7 10l3 2.2L7 14.4M12.5 15h4.5" />
        </g>
      );
    case 'mac':
      return (
        <g {...common}>
          <rect x={3} y={4} width={18} height={16} rx={2.5} />
          <path d="M3 8.5h18" />
          <g fill={color.ink} stroke="none">
            <circle cx={5.8} cy={6.3} r={0.9} />
            <circle cx={8.3} cy={6.3} r={0.9} />
            <circle cx={10.8} cy={6.3} r={0.9} />
          </g>
        </g>
      );
  }
};

/** A shield badge: amber "?" while waiting for approval, green tick once given. */
const GateBadge: React.FC<{at: Point; ask: number; ok: number; frame: number}> = ({at, ask, ok, frame}) => {
  const waiting = ask > 0 && ok < 1;
  const ring = (frame / 18) % 1;
  return (
    <g transform={`translate(${at[0]} ${at[1]}) scale(${Math.max(ask, ok)})`}>
      {waiting ? <circle r={11 + ring * 9} fill="none" stroke={color.amber} strokeWidth={1.4} opacity={(1 - ring) * 0.7 * (1 - ok)} /> : null}
      <path d="M0 -12l9 3.5v5.5c0 6-4 9.5-9 11.5c-5-2-9-5.5-9-11.5v-5.5z" fill={ok > 0.5 ? color.green : color.amber} />
      {ok > 0.5 ? (
        <path d="M-4 0.5l2.8 2.8l5.4 -5.4" fill="none" stroke="#fff" strokeWidth={2} strokeLinecap="round" strokeLinejoin="round" />
      ) : (
        <text y={4.5} textAnchor="middle" fontFamily={font.sans} fontWeight={700} fontSize={12} fill="#fff">
          ?
        </text>
      )}
    </g>
  );
};

const SandboxTile: React.FC<{at: Point; kind: SandboxKind; appear: number; frame: number; seed: number; paused: number}> = ({
  at,
  kind,
  appear,
  frame,
  seed,
  paused,
}) => {
  const working = Math.min(1, Math.max(0, appear * 2 - 1)) * (1 - paused * 0.7);
  const load = 0.35 + 0.65 * Math.abs(Math.sin(frame / (12 + seed * 3) + seed));
  return (
    <g
      transform={`translate(${at[0] + TILE.w / 2} ${at[1] + TILE.h / 2}) scale(${0.85 + 0.15 * appear}) translate(${-TILE.w / 2} ${-TILE.h / 2})`}
      opacity={Math.min(1, appear * 1.5)}
    >
      <rect width={TILE.w} height={TILE.h} rx={12} fill={color.panel} stroke={color.accent} strokeWidth={1.5} strokeDasharray="5 4" />
      <g transform={`translate(${TILE.w / 2 - 12} 10)`}>
        <SandboxIcon kind={kind} />
      </g>
      <text x={TILE.w / 2} y={50} textAnchor="middle" fontFamily={font.mono} fontSize={11} fill={color.inkSoft}>
        {LABEL[kind]}
      </text>
      <rect x={18} y={60} width={(TILE.w - 36) * load} height={3.4} rx={1.7} fill={color.accent} opacity={working * 0.85} />
    </g>
  );
};

/** One ledger row: an icon for the kind of event, and a grey bar standing in for its detail. */
const LedgerRow: React.FC<{x: number; y: number; kind: LedgerKind; appear: number}> = ({x, y, kind, appear}) => {
  const tint = kind === 'ask' ? color.amber : kind === 'ok' ? color.green : color.accent;
  return (
    <g opacity={appear} transform={`translate(${x + (1 - appear) * 12} ${y})`}>
      <circle cx={6} cy={0} r={5} fill={tint} opacity={0.9} />
      <rect x={18} y={-2.5} width={kind === 'start' ? 74 : 54} height={5} rx={2.5} fill={color.line} />
    </g>
  );
};

export const Sandbox: React.FC<{cards: CaptionCard[]}> = ({cards}) => {
  const frame = useCurrentFrame();
  const p = useProgress();
  const pop = usePop();
  const ask = p(ASK, ASK + 0.04, Easing.out(Easing.back(2)));
  const ok = p(APPROVED, APPROVED + 0.04, Easing.out(Easing.back(2)));
  const gatedAt = slotAt(JOBS[GATED].host, JOBS[GATED].slot);

  return (
    <SceneShell>
      <Caption cards={cards} />
      <Stage>
        {(Object.keys(HOSTS) as HostId[]).map((host, h) => {
          const x = HOSTS[host].x;
          const enter = pop(h * 0.03, 16);
          // Each sandbox that lands here eases the capacity meter up by one slot.
          const filled = JOBS.reduce((n, j, i) => (j.host === host ? n + p(arrival(i), arrival(i) + 0.05) : n), 0);
          return (
            <g key={host} opacity={Math.min(1, enter * 1.4)} transform={`translate(0 ${(1 - Math.min(1, enter)) * 12})`}>
              <rect x={x} y={HOST.y} width={HOST.w} height={HOST.h} rx={18} fill={color.panel} stroke={color.line} style={{filter: 'drop-shadow(0 10px 18px rgba(40,30,50,.08))'}} />
              <text x={x + 20} y={HOST.y + 30} fontFamily={font.mono} fontSize={13} fill={color.inkSoft}>
                {HOSTS[host].label}
              </text>
              <rect x={x + 150} y={HOST.y + 22} width={90} height={7} rx={3.5} fill={color.panel2} />
              <rect x={x + 150} y={HOST.y + 22} width={(90 * filled) / SLOTS} height={7} rx={3.5} fill={color.accent} />
              {Array.from({length: SLOTS}, (_, slot) => {
                const [sx, sy] = slotAt(host, slot);
                return <rect key={slot} x={sx} y={sy} width={TILE.w} height={TILE.h} rx={12} fill="none" stroke={color.line2} strokeWidth={1.2} />;
              })}
            </g>
          );
        })}
        {JOBS.map((job, i) => (
          <SandboxTile
            key={i}
            at={slotAt(job.host, job.slot)}
            kind={job.kind}
            appear={p(arrival(i) - 0.01, arrival(i) + 0.06)}
            frame={frame}
            seed={i}
            paused={i === GATED ? ask * (1 - ok) : 0}
          />
        ))}
        <GateBadge at={[gatedAt[0] + TILE.w - 4, gatedAt[1] + 4]} ask={ask} ok={ok} frame={frame} />
        {JOBS.map((job, i) => {
          const t = p(START + i * STEP, arrival(i), travel);
          if (t <= 0 || t >= 1) return null;
          const [sx, sy] = slotAt(job.host, job.slot);
          const [x, y] = lerpPoint(ORIGIN, [sx + TILE.w / 2, sy + TILE.h / 2], t);
          return (
            <g key={`t-${i}`} transform={`translate(${x - 15} ${y - 12})`} opacity={Math.min(1, Math.sin(t * Math.PI) * 2.5)}>
              <path d="M6 0h18a6 6 0 0 1 6 6v8a6 6 0 0 1-6 6H12l-5 4.5V20H6a6 6 0 0 1-6-6V6a6 6 0 0 1 6-6z" fill={color.accent} />
              <path d="M8 7.5h14M8 12.5h9" stroke="#fff" strokeWidth={1.8} strokeLinecap="round" />
            </g>
          );
        })}
        {/* The ledger: every start, ask and approval is recorded as it happens. */}
        <g opacity={pop(0.08, 16)}>
          <rect {...{x: LEDGER_BOX.x, y: LEDGER_BOX.y, width: LEDGER_BOX.w, height: LEDGER_BOX.h}} rx={14} fill={color.panel} stroke={color.line} />
          <g transform={`translate(${LEDGER_BOX.x + 18} ${LEDGER_BOX.y + 26})`} fill="none" stroke={color.inkSoft} strokeWidth={1.5} strokeLinecap="round">
            <path d="M0 -8h12M0 -2h12M0 4h8" />
          </g>
          {LEDGER.map((row, i) => {
            const col = Math.floor(i / 2);
            const line = i % 2;
            return (
              <LedgerRow
                key={i}
                x={LEDGER_BOX.x + 52 + col * 172}
                y={LEDGER_BOX.y + 30 + line * 32}
                kind={row.kind}
                appear={p(row.at, row.at + 0.05)}
              />
            );
          })}
        </g>
      </Stage>
    </SceneShell>
  );
};
