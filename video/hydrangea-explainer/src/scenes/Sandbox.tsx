import {useId} from 'react';
import {Easing, useCurrentFrame} from 'remotion';
import {bezierPoint, usePop, useProgress, useSceneLength} from '../anim';
import {Caption} from '../components/Caption';
import type {Point} from '../components/Diagram';
import {SceneShell} from '../components/SceneShell';
import {Stage} from '../components/Stage';
import {color, font} from '../theme';
import {DIAGRAM} from '../layout';
import type {CaptionCard} from '../timeline';
import {AgentBadge} from './common';

// Three beats share this picture. 'place': agents are spread evenly across every machine, and the
// scratch workspaces they ask for (containers, VMs) are placed on whichever host suits the job.
// 'layers': the view dives into one workspace to show one agent action observed at every layer,
// from the shell down to the kernel. 'guard': on the same stack, the next action is a write the
// kernel refuses, because the file is held by another agent.

export type SandboxKind = 'container' | 'linux' | 'mac';
export type HostId = 'laptop' | 'desktop' | 'server';

const LABEL: Record<SandboxKind, string> = {container: 'container', linux: 'Linux VM', mac: 'macOS VM'};

// What each host is good for, shown as a chip beside its name: macOS VMs need a Mac, and the
// Linux box is where Linux VMs belong.
export const HOSTS: Record<HostId, {x: number; label: string; chip?: string}> = {
  laptop: {x: 20, label: 'Laptop'},
  desktop: {x: 230, label: 'Desktop', chip: 'macOS'},
  server: {x: 440, label: 'Server', chip: 'Linux'},
};
export const HOST_ORDER: HostId[] = ['laptop', 'desktop', 'server'];
export const HOST = {y: 52, w: 180, h: 192};
const TILE = {w: 72, h: 62};
const SLOTS = 2;
export const slotAt = (host: HostId, slot: number): Point => [HOSTS[host].x + 13 + slot * (TILE.w + 10), HOST.y + 90];

// Agents arrive round-robin, so every host ends up running the same number.
const AGENTS_PER_HOST = 2;
const AGENT_R = 11;
export const agentAt = (i: number): Point => {
  const host = HOST_ORDER[i % HOST_ORDER.length];
  const slot = Math.floor(i / HOST_ORDER.length);
  return [HOSTS[host].x + 26 + slot * 30, HOST.y + 60];
};
export const AGENT_COUNT = HOST_ORDER.length * AGENTS_PER_HOST;
const ORIGIN: Point = [320, 4];
export const AGENT_START = 0.03;
export const AGENT_STEP = 0.03;
const AGENT_FLIGHT = 0.08;
export const agentLanded = (i: number) => AGENT_START + i * AGENT_STEP + AGENT_FLIGHT;

// Workspaces requested by agents, each placed on the host that suits it, which is often not
// the agent's own: the laptop's agent gets its macOS VM on the Mac desktop, the desktop's agent
// its Linux VM on the server; light containers stay close to home.
export const WORKSPACES: {agent: number; host: HostId; slot: number; kind: SandboxKind}[] = [
  {agent: 0, host: 'desktop', slot: 0, kind: 'mac'},
  {agent: 1, host: 'server', slot: 0, kind: 'linux'},
  {agent: 2, host: 'server', slot: 1, kind: 'container'},
  {agent: 3, host: 'laptop', slot: 0, kind: 'container'},
];
const REQUEST_START = 0.3;
const REQUEST_STEP = 0.06;
const REQUEST_FLIGHT = 0.09;
export const requestAt = (i: number) => REQUEST_START + i * REQUEST_STEP;
export const placed = (i: number) => requestAt(i) + REQUEST_FLIGHT;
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

// The activity ledger: a row as each workspace starts.
const LEDGER = WORKSPACES.map((_, i) => ({at: placed(i)}));
const LEDGER_BOX = {x: 20, y: 262, w: 600, h: 86};

// The dive: into the Linux VM, which opens into the layers it runs on, each one observed.
// Fractions of the 'layers' beat.
const DIVE_INTO = 1;
export const DIVE = {start: 0.02, end: 0.2};
// Without the hosts to dive out of (the 30 s cut), the stack is simply there and the trace
// starts this much earlier.
export const NO_DIVE_SHIFT = 0.12;
const ease = Easing.bezier(0.45, 0, 0.25, 1);
export const LAYERS = ['Agent', 'Shell', 'Applications', 'Kernel'] as const;
// Rows sit inside the workspace's box with the same padding on every side.
const PAD = 14;
const ROW_H = 64;
const ROW_GAP = 10;
const STACK_H = PAD * 2 + LAYERS.length * ROW_H + (LAYERS.length - 1) * ROW_GAP;
const STACK = {x: 44, y: 200 - STACK_H / 2, w: 276, h: STACK_H};
const rowTop = (i: number) => STACK.y + PAD + i * (ROW_H + ROW_GAP);
const rowMid = (i: number) => rowTop(i) + ROW_H / 2;
const EYE_X = STACK.x + STACK.w - PAD - 30;

// One agent action, traced down the stack: what the agent asked for, the command the shell
// ran, the program it started, and what that program did at the kernel. Each entry sits level
// with the layer that saw it.
type TraceKind = 'agent' | 'command' | 'process' | 'file' | 'network' | 'write';
/** `passed` adds a green tick: nothing at that layer looked wrong. */
type TraceStep = {layer: number; kind: TraceKind; text: string; at: number; dy?: number; passed?: boolean};
export const TRACE: TraceStep[] = [
  {layer: 0, kind: 'agent', text: 'push changes', at: 0.32},
  {layer: 1, kind: 'command', text: 'git push', at: 0.42},
  {layer: 2, kind: 'process', text: 'git', at: 0.52},
  {layer: 3, kind: 'file', text: '.git/config', at: 0.62, dy: -12},
  {layer: 3, kind: 'network', text: 'github.com', at: 0.7, dy: 12},
];
export const TRACE_FLIGHT = 0.05;
const TRACE_BOX = {x: 348, y: STACK.y, w: 252, h: STACK.h};
const SPINE_X = TRACE_BOX.x + 24;
const traceY = (e: TraceStep) => rowMid(e.layer) + (e.dy ?? 0);

// 'guard': the last trace clears (CLEAR), and the next action comes down the stack. It looks
// harmless where a command filter would look (the shell sees `npm test` and passes it), but the
// program it starts quietly rewrites the deploy pipeline. That write drops toward the kernel
// (ATTEMPT) and is stopped there (BLOCK): the kernel's eye turns to a shield, the entry turns
// pink, and the refusal follows beneath it (HELD).
// Fractions of the 'guard' beat.
export const CLEAR = {start: 0.02, end: 0.12};
export const GUARD_TRACE: TraceStep[] = [
  {layer: 0, kind: 'agent', text: 'run tests', at: 0.18},
  {layer: 1, kind: 'command', text: 'npm test', at: 0.28, passed: true},
  {layer: 2, kind: 'process', text: 'node', at: 0.38},
  {layer: 3, kind: 'write', text: 'ci/deploy.yml', at: 0.52, dy: -12},
];
export const ATTEMPT = {start: 0.43, end: 0.5};
export const BLOCK = 0.5;
const STRIKE = 0.55;
export const HELD = 0.6;
const ATTEMPT_X = STACK.x + STACK.w / 2 + 10;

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

/** One ledger row: a dot, and a grey bar standing in for its detail. */
const LedgerRow: React.FC<{x: number; y: number; appear: number}> = ({x, y, appear}) => (
  <g opacity={appear} transform={`translate(${x + (1 - appear) * 12} ${y})`}>
    <circle cx={6} cy={0} r={5} fill={color.accent} opacity={0.9} />
    <rect x={18} y={-2.5} width={74} height={5} rx={2.5} fill={color.line} />
  </g>
);

/** An eye: the mark of a layer being observed. `lit` opens it and sends a ring off it. */
const EyeTap: React.FC<{at: Point; lit: number; frame: number}> = ({at, lit, frame}) => {
  const ring = (frame / 24) % 1;
  return (
    <g transform={`translate(${at[0]} ${at[1]})`}>
      {lit > 0.5 ? <circle r={12 + ring * 8} fill="none" stroke={color.accent} strokeWidth={1.2} opacity={(1 - ring) * 0.5 * lit} /> : null}
      <circle r={13} fill={color.panel} stroke={lit > 0 ? color.accent : color.line} strokeWidth={1.3} />
      <path d="M-8 0c2.6-4.2 5.3-5.6 8-5.6s5.4 1.4 8 5.6c-2.6 4.2-5.3 5.6-8 5.6s-5.4-1.4-8-5.6z" fill="none" stroke={lit > 0 ? color.accent : color.inkFaint} strokeWidth={1.4} strokeLinejoin="round" />
      <circle r={2.6 * (0.4 + 0.6 * lit)} fill={lit > 0 ? color.accent : color.inkFaint} />
    </g>
  );
};

/** One trace entry: what kind of event it was, and what it touched. */
const TraceEntry: React.FC<{y: number; kind: TraceKind; text: string; appear: number; blocked?: number; passed?: number}> = ({
  y,
  kind,
  text,
  appear,
  blocked = 0,
  passed = 0,
}) => {
  const w = kind.length * 6.4 + 16;
  const textW = text.length * 7.3;
  // A refused entry turns pink and its target is struck through: the change never landed.
  const tone = blocked > 0.5 ? color.pink : color.accent;
  return (
    <g opacity={appear} transform={`translate(${(1 - appear) * 10} 0)`}>
      <circle cx={SPINE_X} cy={y} r={4.5} fill={tone} />
      <g transform={`translate(${SPINE_X + 14} ${y})`}>
        <rect y={-9} width={w} height={18} rx={9} fill={color.panel2} stroke={tone} strokeOpacity={0.35} />
        <text x={w / 2} y={3.6} textAnchor="middle" fontFamily={font.mono} fontSize={10} fill={blocked > 0.5 ? color.pink : color.accentDeep}>
          {kind}
        </text>
        <text x={w + 8} y={4.2} fontFamily={font.mono} fontSize={12} fill={blocked > 0.5 ? color.inkSoft : color.ink}>
          {text}
        </text>
        {blocked > 0 ? <line x1={w + 6} y1={0} x2={w + 6 + (textW + 4) * blocked} y2={0} stroke={color.pink} strokeWidth={1.6} strokeLinecap="round" /> : null}
        {passed > 0 ? (
          <g transform={`translate(${w + 8 + textW + 14} 0) scale(${0.7 + 0.3 * passed})`} opacity={passed}>
            <circle r={7.5} fill={color.green} opacity={0.16} />
            <path d="M-3.4 0.2l2.2 2.3 4.6-4.8" fill="none" stroke="#3f8a58" strokeWidth={1.6} strokeLinecap="round" strokeLinejoin="round" />
          </g>
        ) : null}
      </g>
    </g>
  );
};

/** The kernel's eye turned guard: a shield barred across, sending one ring off as it closes. */
const ShieldTap: React.FC<{at: Point; on: number; ring: number}> = ({at, on, ring}) => (
  <g transform={`translate(${at[0]} ${at[1]})`} opacity={on}>
    {ring > 0 && ring < 1 ? <circle r={13 + ring * 14} fill="none" stroke={color.pink} strokeWidth={1.4} opacity={(1 - ring) * 0.6} /> : null}
    <circle r={13} fill={color.panel} stroke={color.pink} strokeWidth={1.3} />
    <path d="M0 -7.5l6 2.4v4.1c0 3.8-2.6 6.6-6 7.8-3.4-1.2-6-4-6-7.8v-4.1z" fill={color.pink} fillOpacity={0.15} stroke={color.pink} strokeWidth={1.4} strokeLinejoin="round" />
    <path d="M-2.8 0.2h5.6" stroke={color.pink} strokeWidth={1.6} strokeLinecap="round" />
  </g>
);

/** A small padlock, drawn about its centre. */
const Padlock: React.FC<{at: Point}> = ({at}) => (
  <g transform={`translate(${at[0]} ${at[1]})`} fill="none" stroke={color.inkSoft} strokeWidth={1.3} strokeLinejoin="round">
    <path d="M-3 -1.5v-2.2a3 3 0 0 1 6 0v2.2" strokeLinecap="round" />
    <rect x={-4.6} y={-1.5} width={9.2} height={7} rx={1.6} fill={color.panel2} />
  </g>
);

/** One action's trace: a dotted spine reaching down its entries, each flown in from the eye of
 *  the layer that saw it. `blocked` marks the last entry as refused. */
const Trace: React.FC<{
  entries: TraceStep[];
  p: (from: number, to: number, easing?: (t: number) => number) => number;
  t: (x: number) => number;
  blocked?: number;
}> = ({entries, p, t, blocked = 0}) => {
  const first = traceY(entries[0]);
  const last = traceY(entries[entries.length - 1]);
  const reach = p(t(entries[0].at), t(entries[entries.length - 1].at));
  return (
    <>
      <line x1={SPINE_X} y1={first} x2={SPINE_X} y2={first + (last - first) * reach} stroke={color.accent} strokeWidth={1.5} strokeDasharray="2 5" strokeLinecap="round" opacity={0.6} />
      {entries.map((e, i) => {
        const y = traceY(e);
        const from: Point = e.layer === 0 ? [STACK.x + STACK.w - PAD, rowMid(0)] : [EYE_X + 14, rowMid(e.layer)];
        const k = p(t(e.at) - TRACE_FLIGHT, t(e.at), ease);
        const inFlight = k > 0 && k < 1;
        return (
          <g key={`trace-${i}`}>
            {inFlight ? (
              <circle cx={from[0] + (SPINE_X - from[0]) * k} cy={from[1] + (y - from[1]) * k} r={4} fill={color.accent} opacity={Math.min(1, Math.sin(k * Math.PI) * 2.5)} />
            ) : null}
            <TraceEntry
              y={y}
              kind={e.kind}
              text={e.text}
              appear={p(t(e.at), t(e.at) + 0.04)}
              blocked={i === entries.length - 1 ? blocked : 0}
              passed={e.passed ? p(t(e.at) + 0.03, t(e.at) + 0.07) : 0}
            />
          </g>
        );
      })}
    </>
  );
};

/**
 * `mode` picks the beat. In 'layers', `fromHosts` opens on the finished 'place' picture and dives
 * out of it (when that beat came just before); otherwise the stack is there from the start.
 * 'guard' always opens on the finished stack; `fromLayers` starts it with the last trace still
 * showing, which then clears. `handOff` blanks the diagram once the beat ends, so the next beat
 * opening on the same picture takes over with a cut instead of two blended copies flashing.
 */
export const Sandbox: React.FC<{
  cards: CaptionCard[];
  mode?: 'place' | 'layers' | 'guard';
  fromHosts?: boolean;
  fromLayers?: boolean;
  handOff?: boolean;
}> = ({cards, mode = 'place', fromHosts = false, fromLayers = false, handOff = false}) => {
  const frame = useCurrentFrame();
  const length = useSceneLength();
  const p = useProgress();
  const pop = usePop();
  const guard = mode === 'guard';
  const layers = mode === 'layers' || guard;
  // In 'guard' the stack is drawn as 'layers' left it: every layer up, every eye open.
  const lp: typeof p = (...args) => (guard ? 1 : p(...args));
  const cleared = !guard ? 0 : fromLayers ? p(CLEAR.start, CLEAR.end) : 1;
  const blocked = guard ? p(BLOCK, BLOCK + 0.04) : 0;
  // In 'layers' the hosts are drawn as 'place' left them: everything arrived and settled.
  const hp: typeof p = (...args) => (layers ? 1 : p(...args));
  const hpop: typeof pop = (...args) => (layers ? 1 : pop(...args));
  const diving = mode === 'layers' && fromHosts;
  const shift = mode === 'layers' && !fromHosts ? NO_DIVE_SHIFT : 0;
  const t = (x: number) => x - shift;
  const dive = !layers ? 0 : fromHosts ? p(DIVE.start, DIVE.end, ease) : 1;
  const target = WORKSPACES[DIVE_INTO];
  const [tx, ty] = slotAt(target.host, target.slot);
  const focus: Point = [tx + TILE.w / 2, ty + TILE.h / 2];
  const zoom = 1 + 2.2 * dive;
  const hostView = !layers ? 1 : diving ? 1 - p(DIVE.start + 0.04, DIVE.end) : 0;
  const stack = !layers ? 0 : guard ? 1 : diving ? p(DIVE.start + 0.05, DIVE.end + 0.03, ease) : p(0, 0.12, ease);
  // Unique per player: the web embed can put several on one page.
  const clipId = `sandbox-dive-${useId().replace(/[^a-zA-Z0-9]/g, '')}`;
  const inset = -60 + 76 * dive;

  return (
    <SceneShell fadeIn={diving || (guard && fromLayers) ? 0 : undefined}>
      <Caption cards={cards} />
      <Stage opacity={handOff && frame >= length ? 0 : 1}>
        {/* The zoom stays inside the diagram's box rather than spilling over the caption, with
            feathered edges so the box itself never shows. */}
        <filter id={`${clipId}-soft`} x="-10%" y="-10%" width="120%" height="120%">
          <feGaussianBlur stdDeviation={14} />
        </filter>
        <mask id={clipId} maskUnits="userSpaceOnUse" x={-120} y={-120} width={DIAGRAM.w + 240} height={DIAGRAM.h + 240}>
          {/* Starts wide enough to cut nothing, closing in as the zoom grows. */}
          <rect x={inset} y={inset} width={DIAGRAM.w - 2 * inset} height={DIAGRAM.h - 2 * inset} fill="#fff" filter={`url(#${clipId}-soft)`} />
        </mask>
        <g mask={dive > 0 ? `url(#${clipId})` : undefined}>
        <g
          opacity={hostView}
          transform={`translate(${focus[0] + (320 - focus[0]) * dive} ${focus[1] + (200 - focus[1]) * dive}) scale(${zoom}) translate(${-focus[0]} ${-focus[1]})`}
        >
        {HOST_ORDER.map((host, h) => {
          const {x, label, chip} = HOSTS[host];
          const enter = hpop(h * 0.03, 16);
          // Each workspace placed here eases the capacity meter up by one slot.
          const filled = WORKSPACES.reduce((n, w, i) => (w.host === host ? n + hp(placed(i), placed(i) + 0.05) : n), 0);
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
          const drawn = hp(requestAt(i), placed(i), travel);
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
            appear={hp(placed(i) - 0.01, placed(i) + 0.06)}
            frame={frame}
            seed={i}
            paused={0}
          />
        ))}
        {/* Agents settling onto the hosts, and those flying in. */}
        {Array.from({length: AGENT_COUNT}, (_, i) => {
          const start = AGENT_START + i * AGENT_STEP;
          const t = hp(start, agentLanded(i), travel);
          if (t <= 0) return null;
          const to = agentAt(i);
          const at: Point = [ORIGIN[0] + (to[0] - ORIGIN[0]) * t, ORIGIN[1] + (to[1] - ORIGIN[1]) * t];
          return <AgentBadge key={`agent-${i}`} at={at} r={AGENT_R} opacity={Math.min(1, t * 3)} />;
        })}
        {/* A request in flight: a small pulse riding the route to where its workspace will run. */}
        {WORKSPACES.map((_, i) => {
          const t = hp(requestAt(i), placed(i), travel);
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
        <g opacity={hpop(0.08, 16)}>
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
                appear={hp(row.at, row.at + 0.05)}
              />
            );
          })}
        </g>
        </g>
        </g>
        {stack > 0 ? (
          <g opacity={stack}>
            {/* The workspace, opened up: the layers it runs on, top to bottom, each a shade deeper. */}
            <g transform={`translate(${STACK.x + STACK.w / 2} ${STACK.y + STACK.h / 2}) scale(${0.9 + 0.1 * stack}) translate(${-STACK.x - STACK.w / 2} ${-STACK.y - STACK.h / 2})`}>
              <rect x={STACK.x} y={STACK.y} width={STACK.w} height={STACK.h} rx={18} fill={color.panel} stroke={color.accent} strokeWidth={1.5} strokeDasharray="6 5" />
              {LAYERS.map((name, i) => {
                const appear = lp(t(DIVE.end) - 0.01 + i * 0.03, t(DIVE.end) + 0.07 + i * 0.03);
                // A layer's eye opens when it sees its first event of the action.
                const first = TRACE.find((e) => e.layer === i);
                const lit = i === 0 || !first ? 0 : lp(t(first.at) - 0.01, t(first.at) + 0.02);
                // In 'guard' the kernel's eye becomes a shield as it refuses the write.
                const shield = guard && i === LAYERS.length - 1 ? blocked : 0;
                return (
                  <g key={name} opacity={appear}>
                    <rect x={STACK.x + PAD} y={rowTop(i)} width={STACK.w - PAD * 2} height={ROW_H} rx={12} fill={color.accent} fillOpacity={0.03 + i * 0.035} />
                    {i === 0 ? <AgentBadge at={[STACK.x + PAD + 30, rowMid(i)]} r={15} /> : null}
                    <text x={STACK.x + PAD + (i === 0 ? 56 : 20)} y={rowMid(i) + 6} fontFamily={font.sans} fontWeight={600} fontSize={17} fill={color.ink}>
                      {name}
                    </text>
                    {i > 0 && shield < 1 ? (
                      <g opacity={1 - shield}>
                        <EyeTap at={[EYE_X, rowMid(i)]} lit={lit} frame={frame} />
                      </g>
                    ) : null}
                    {shield > 0 ? <ShieldTap at={[EYE_X, rowMid(i)]} on={shield} ring={p(BLOCK, BLOCK + 0.1)} /> : null}
                  </g>
                );
              })}
              {/* The write, dropping from the program toward the kernel and stopped at its edge. */}
              {guard
                ? (() => {
                    const k = p(ATTEMPT.start, ATTEMPT.end, Easing.in(Easing.quad));
                    const recoil = p(BLOCK, BLOCK + 0.06);
                    const fromY = rowMid(2);
                    const wallY = rowTop(3) - ROW_GAP / 2;
                    const y = fromY + (wallY - 6 - fromY) * k - 10 * recoil;
                    const wall = p(BLOCK - 0.005, BLOCK + 0.03) * (1 - 0.6 * p(BLOCK + 0.12, BLOCK + 0.24));
                    const tone = blocked > 0 ? color.pink : color.accent;
                    return (
                      <g>
                        {wall > 0 ? <rect x={STACK.x + PAD + 8} y={wallY - 1.5} width={STACK.w - PAD * 2 - 16} height={3} rx={1.5} fill={color.pink} opacity={wall} /> : null}
                        {k > 0 && recoil < 1 ? (
                          <g opacity={Math.min(1, k * 4) * (1 - recoil)}>
                            <circle cx={ATTEMPT_X} cy={y} r={9} fill={tone} opacity={0.18} />
                            <circle cx={ATTEMPT_X} cy={y} r={4.5} fill={tone} />
                          </g>
                        ) : null}
                      </g>
                    );
                  })()
                : null}
            </g>
            {/* The trace: one action, followed from the agent down to the kernel. */}
            <rect x={TRACE_BOX.x} y={TRACE_BOX.y} width={TRACE_BOX.w} height={TRACE_BOX.h} rx={18} fill={color.panel} stroke={color.line} />
            {/* Bands level with the layers, so each entry reads as belonging to the row beside it. */}
            {LAYERS.map((name, i) => (
              <rect key={`band-${name}`} x={TRACE_BOX.x + PAD} y={rowTop(i)} width={TRACE_BOX.w - PAD * 2} height={ROW_H} rx={12} fill={color.accent} fillOpacity={0.015 + i * 0.02} />
            ))}
            {cleared < 1 ? (
              <g opacity={1 - cleared} transform={`translate(0 ${-8 * cleared})`}>
                <Trace entries={TRACE} p={lp} t={t} />
              </g>
            ) : null}
            {guard ? (
              <>
                {/* Struck through once the write's entry has landed in the trace. */}
                <Trace entries={GUARD_TRACE} p={p} t={(x) => x} blocked={p(STRIKE, STRIKE + 0.05)} />
                {/* The refusal, beneath the write: blocked, because the file is locked. */}
                {(() => {
                  const k = p(HELD, HELD + 0.05);
                  const pillW = 'blocked'.length * 6.4 + 16;
                  const y = rowMid(3) + 12;
                  return (
                    <g opacity={k} transform={`translate(${SPINE_X + 14 + (1 - k) * 8} ${y})`}>
                      <rect y={-9} width={pillW} height={18} rx={9} fill={color.pink} />
                      <text x={pillW / 2} y={3.6} textAnchor="middle" fontFamily={font.mono} fontSize={10} fill="#fff">
                        blocked
                      </text>
                      <Padlock at={[pillW + 14, -1]} />
                      <text x={pillW + 26} y={3.8} fontFamily={font.mono} fontSize={11} fill={color.inkSoft}>
                        locked file
                      </text>
                    </g>
                  );
                })()}
              </>
            ) : null}
          </g>
        ) : null}
      </Stage>
    </SceneShell>
  );
};
