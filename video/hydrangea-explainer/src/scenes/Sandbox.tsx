import {Easing, useCurrentFrame} from 'remotion';
import {bezierPoint, usePop, useProgress} from '../anim';
import {Caption} from '../components/Caption';
import type {Point} from '../components/Diagram';
import {SceneShell} from '../components/SceneShell';
import {Stage} from '../components/Stage';
import {color, font} from '../theme';
import type {CaptionCard} from '../timeline';
import {AgentBadge} from './common';

// Hydrangea's control system in one beat: agents are spread evenly across every machine; the
// scratch workspaces they ask for (containers, VMs) are placed on whichever host suits the job;
// a risky step waits for approval; and everything is logged.

type SandboxKind = 'container' | 'linux' | 'mac';
type HostId = 'laptop' | 'desktop' | 'server';

const LABEL: Record<SandboxKind, string> = {container: 'container', linux: 'Linux VM', mac: 'macOS VM'};

// What each host is good for, shown as a chip beside its name: macOS VMs need a Mac, and the
// Linux box is where Linux VMs belong.
const HOSTS: Record<HostId, {x: number; label: string; chip?: string}> = {
  laptop: {x: 20, label: 'Laptop'},
  desktop: {x: 230, label: 'Desktop', chip: 'macOS'},
  server: {x: 440, label: 'Server', chip: 'Linux'},
};
const HOST_ORDER: HostId[] = ['laptop', 'desktop', 'server'];
const HOST = {y: 52, w: 180, h: 192};
const TILE = {w: 72, h: 62};
const SLOTS = 2;
const slotAt = (host: HostId, slot: number): Point => [HOSTS[host].x + 13 + slot * (TILE.w + 10), HOST.y + 90];

// Agents arrive round-robin, so every host ends up running the same number.
const AGENTS_PER_HOST = 2;
const AGENT_R = 11;
const agentAt = (i: number): Point => {
  const host = HOST_ORDER[i % HOST_ORDER.length];
  const slot = Math.floor(i / HOST_ORDER.length);
  return [HOSTS[host].x + 26 + slot * 30, HOST.y + 60];
};
const AGENT_COUNT = HOST_ORDER.length * AGENTS_PER_HOST;
const ORIGIN: Point = [320, 4];
const AGENT_START = 0.03;
const AGENT_STEP = 0.03;
const AGENT_FLIGHT = 0.08;
const agentLanded = (i: number) => AGENT_START + i * AGENT_STEP + AGENT_FLIGHT;

// Workspaces requested by agents, each placed on the host that suits it, which is often not
// the agent's own: the laptop's agent gets its macOS VM on the Mac desktop, the desktop's agent
// its Linux VM on the server; light containers stay close to home.
const WORKSPACES: {agent: number; host: HostId; slot: number; kind: SandboxKind}[] = [
  {agent: 0, host: 'desktop', slot: 0, kind: 'mac'},
  {agent: 1, host: 'server', slot: 0, kind: 'linux'},
  {agent: 2, host: 'server', slot: 1, kind: 'container'},
  {agent: 3, host: 'laptop', slot: 0, kind: 'container'},
];
const REQUEST_START = 0.3;
const REQUEST_STEP = 0.06;
const REQUEST_FLIGHT = 0.09;
const requestAt = (i: number) => REQUEST_START + i * REQUEST_STEP;
const placed = (i: number) => requestAt(i) + REQUEST_FLIGHT;
const travel = Easing.bezier(0.45, 0, 0.25, 1);

/** The route a request takes from its agent to its workspace, through the gap between the
 *  agents and the workspace slots so it never crosses a host's name. */
const requestCurve = (i: number): [Point, Point, Point, Point] => {
  const w = WORKSPACES[i];
  const a = agentAt(w.agent);
  const [sx, sy] = slotAt(w.host, w.slot);
  const lane = (a[1] + AGENT_R + sy) / 2;
  return [[a[0], a[1] + AGENT_R], [a[0], lane + 4], [sx + TILE.w / 2, lane - 4], [sx + TILE.w / 2, sy]];
};
const curvePath = (c: [Point, Point, Point, Point]) => `M${c[0][0]},${c[0][1]} C${c[1][0]},${c[1][1]} ${c[2][0]},${c[2][1]} ${c[3][0]},${c[3][1]}`;
const mix = (a: Point, b: Point, t: number): Point => [a[0] + (b[0] - a[0]) * t, a[1] + (b[1] - a[1]) * t];
/** The first `t` of a cubic curve (de Casteljau), so a dotted route can draw on behind its pulse. */
const curveUpTo = ([p0, p1, p2, p3]: [Point, Point, Point, Point], t: number): [Point, Point, Point, Point] => {
  const a = mix(p0, p1, t);
  const b = mix(p1, p2, t);
  const c = mix(p2, p3, t);
  const d = mix(a, b, t);
  const e = mix(b, c, t);
  return [p0, a, d, mix(d, e, t)];
};

// One workspace asks before a risky step, then gets the go-ahead.
const GATED = 1;
const ASK = 0.52;
const APPROVED = 0.68;

// The activity ledger: one row per event, in the order they happen.
type LedgerKind = 'start' | 'ask' | 'ok';
const LEDGER: {at: number; kind: LedgerKind}[] = [
  ...WORKSPACES.map((_, i) => ({at: placed(i), kind: 'start' as const})),
  {at: ASK, kind: 'ask'},
  {at: APPROVED, kind: 'ok'},
];
const LEDGER_BOX = {x: 20, y: 262, w: 600, h: 86};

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
      <rect width={TILE.w} height={TILE.h} rx={11} fill={color.panel} stroke={color.accent} strokeWidth={1.5} strokeDasharray="5 4" />
      <g transform={`translate(${TILE.w / 2 - 12} 7)`}>
        <SandboxIcon kind={kind} />
      </g>
      <text x={TILE.w / 2} y={44} textAnchor="middle" fontFamily={font.mono} fontSize={10.5} fill={color.inkSoft}>
        {LABEL[kind]}
      </text>
      <rect x={14} y={51} width={(TILE.w - 28) * load} height={3.2} rx={1.6} fill={color.accent} opacity={working * 0.85} />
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
  const gated = WORKSPACES[GATED];
  const gatedAt = slotAt(gated.host, gated.slot);

  return (
    <SceneShell>
      <Caption cards={cards} />
      <Stage>
        {HOST_ORDER.map((host, h) => {
          const {x, label, chip} = HOSTS[host];
          const enter = pop(h * 0.03, 16);
          // Each workspace placed here eases the capacity meter up by one slot.
          const filled = WORKSPACES.reduce((n, w, i) => (w.host === host ? n + p(placed(i), placed(i) + 0.05) : n), 0);
          const chipW = chip ? chip.length * 6.6 + 14 : 0;
          return (
            <g key={host} opacity={Math.min(1, enter * 1.4)} transform={`translate(0 ${(1 - Math.min(1, enter)) * 12})`}>
              <rect x={x} y={HOST.y} width={HOST.w} height={HOST.h} rx={18} fill={color.panel} stroke={color.line} style={{filter: 'drop-shadow(0 10px 18px rgba(40,30,50,.08))'}} />
              <text x={x + 16} y={HOST.y + 28} fontFamily={font.mono} fontSize={13} fill={color.inkSoft}>
                {label}
              </text>
              {chip ? (
                <g transform={`translate(${x + HOST.w - 16 - chipW} ${HOST.y + 15})`}>
                  <rect width={chipW} height={18} rx={9} fill={color.panel2} />
                  <text x={chipW / 2} y={12.5} textAnchor="middle" fontFamily={font.mono} fontSize={10.5} fill={color.inkSoft}>
                    {chip}
                  </text>
                </g>
              ) : null}
              {Array.from({length: SLOTS}, (_, slot) => {
                const [sx, sy] = slotAt(host, slot);
                return <rect key={slot} x={sx} y={sy} width={TILE.w} height={TILE.h} rx={11} fill="none" stroke={color.line2} strokeWidth={1.2} />;
              })}
              <rect x={x + 16} y={HOST.y + HOST.h - 22} width={HOST.w - 32} height={6} rx={3} fill={color.panel2} />
              <rect x={x + 16} y={HOST.y + HOST.h - 22} width={((HOST.w - 32) * filled) / SLOTS} height={6} rx={3} fill={color.accent} />
            </g>
          );
        })}
        {/* Each request's route, left faintly in place: an agent keeps using a workspace that may
            live on another machine. */}
        {WORKSPACES.map((_, i) => {
          const drawn = p(requestAt(i), placed(i), travel);
          return drawn > 0 ? (
            <path
              key={`route-${i}`}
              d={curvePath(curveUpTo(requestCurve(i), drawn))}
              fill="none"
              stroke={color.accent}
              strokeWidth={1.5}
              strokeDasharray="2 5"
              strokeLinecap="round"
              opacity={0.55}
            />
          ) : null;
        })}
        {WORKSPACES.map((w, i) => (
          <SandboxTile
            key={i}
            at={slotAt(w.host, w.slot)}
            kind={w.kind}
            appear={p(placed(i) - 0.01, placed(i) + 0.06)}
            frame={frame}
            seed={i}
            paused={i === GATED ? ask * (1 - ok) : 0}
          />
        ))}
        <GateBadge at={[gatedAt[0] + TILE.w - 4, gatedAt[1] + 4]} ask={ask} ok={ok} frame={frame} />
        {/* Agents settling onto the hosts, and those flying in. */}
        {Array.from({length: AGENT_COUNT}, (_, i) => {
          const start = AGENT_START + i * AGENT_STEP;
          const t = p(start, agentLanded(i), travel);
          if (t <= 0) return null;
          const to = agentAt(i);
          const at: Point = [ORIGIN[0] + (to[0] - ORIGIN[0]) * t, ORIGIN[1] + (to[1] - ORIGIN[1]) * t];
          return <AgentBadge key={`agent-${i}`} at={at} r={AGENT_R} opacity={Math.min(1, t * 3)} />;
        })}
        {/* A request in flight: a small pulse riding the route to where its workspace will run. */}
        {WORKSPACES.map((_, i) => {
          const t = p(requestAt(i), placed(i), travel);
          if (t <= 0 || t >= 1) return null;
          const [x, y] = bezierPoint(...requestCurve(i), t);
          return (
            <g key={`req-${i}`} opacity={Math.min(1, Math.sin(t * Math.PI) * 2.5)}>
              <circle cx={x} cy={y} r={9} fill={color.accent} opacity={0.18} />
              <circle cx={x} cy={y} r={4.5} fill={color.accent} />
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
                x={LEDGER_BOX.x + 52 + col * 182}
                y={LEDGER_BOX.y + 28 + line * 30}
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
