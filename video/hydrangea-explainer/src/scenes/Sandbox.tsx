import {Easing, useCurrentFrame} from 'remotion';
import {usePop, useProgress} from '../anim';
import {Caption} from '../components/Caption';
import type {Point} from '../components/Diagram';
import {SceneShell} from '../components/SceneShell';
import {Stage} from '../components/Stage';
import {color, font} from '../theme';
import type {CaptionCard} from '../timeline';
import {lerpPoint} from './common';

type SandboxKind = 'container' | 'linux' | 'mac';
type HostId = 'desktop' | 'server';

const LABEL: Record<SandboxKind, string> = {container: 'container', linux: 'Linux VM', mac: 'macOS VM'};

// Two hosts, each with four sandbox slots and a capacity meter.
const HOSTS: Record<HostId, {x: number; label: string}> = {
  desktop: {x: 40, label: 'Desktop'},
  server: {x: 340, label: 'Server'},
};
const HOST = {y: 92, w: 260, h: 256};
const TILE = {w: 104, h: 76};
const SLOTS = 4;
const slotAt = (host: HostId, slot: number): Point => {
  const x0 = HOSTS[host].x + 20 + (slot % 2) * (TILE.w + 12);
  const y0 = HOST.y + 46 + Math.floor(slot / 2) * (TILE.h + 12);
  return [x0, y0];
};

// Chats arrive one at a time; each lands on whichever host has more free room, in the
// lightest environment that fits the job.
const JOBS: {host: HostId; slot: number; kind: SandboxKind}[] = [
  {host: 'server', slot: 0, kind: 'container'},
  {host: 'desktop', slot: 0, kind: 'linux'},
  {host: 'server', slot: 1, kind: 'container'},
  {host: 'desktop', slot: 1, kind: 'mac'},
  {host: 'server', slot: 2, kind: 'linux'},
  {host: 'desktop', slot: 2, kind: 'container'},
];
const START = 0.06;
const STEP = 0.095;
const FLIGHT = 0.08;
const ORIGIN: Point = [320, 40];
const travel = Easing.bezier(0.45, 0, 0.25, 1);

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

/** One sandbox: dashed walls, its environment's icon and name, and a working agent. */
const SandboxTile: React.FC<{at: Point; kind: SandboxKind; appear: number; frame: number; seed: number}> = ({at, kind, appear, frame, seed}) => {
  const working = Math.min(1, Math.max(0, appear * 2 - 1));
  const load = 0.35 + 0.65 * Math.abs(Math.sin(frame / (12 + seed * 3) + seed));
  return (
    <g transform={`translate(${at[0] + TILE.w / 2} ${at[1] + TILE.h / 2}) scale(${0.85 + 0.15 * appear}) translate(${-TILE.w / 2} ${-TILE.h / 2})`} opacity={Math.min(1, appear * 1.5)}>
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

/** Agents land in isolated sandboxes, spread across the machines with room for them. */
export const Sandbox: React.FC<{cards: CaptionCard[]}> = ({cards}) => {
  const frame = useCurrentFrame();
  const p = useProgress();
  const pop = usePop();
  const arrival = (i: number) => START + i * STEP + FLIGHT;

  return (
    <SceneShell>
      <Caption cards={cards} />
      <Stage>
        {(Object.keys(HOSTS) as HostId[]).map((host, h) => {
          const x = HOSTS[host].x;
          const enter = pop(0.0 + h * 0.04, 16);
          // Each sandbox that lands here eases the meter up by one slot.
          const filled = JOBS.reduce((n, j, i) => (j.host === host ? n + p(arrival(i), arrival(i) + 0.05) : n), 0);
          return (
            <g key={host} opacity={Math.min(1, enter * 1.4)} transform={`translate(0 ${(1 - Math.min(1, enter)) * 12})`}>
              <rect x={x} y={HOST.y} width={HOST.w} height={HOST.h} rx={18} fill={color.panel} stroke={color.line} style={{filter: 'drop-shadow(0 10px 18px rgba(40,30,50,.08))'}} />
              <text x={x + 20} y={HOST.y + 28} fontFamily={font.mono} fontSize={13} fill={color.inkSoft}>
                {HOSTS[host].label}
              </text>
              {/* Capacity: how much of this machine the sandboxes are using. */}
              <rect x={x + 150} y={HOST.y + 20} width={90} height={7} rx={3.5} fill={color.panel2} />
              <rect x={x + 150} y={HOST.y + 20} width={(90 * filled) / SLOTS} height={7} rx={3.5} fill={color.accent} />
              {Array.from({length: SLOTS}, (_, slot) => {
                const [sx, sy] = slotAt(host, slot);
                return <rect key={slot} x={sx} y={sy} width={TILE.w} height={TILE.h} rx={12} fill="none" stroke={color.line2} strokeWidth={1.2} />;
              })}
            </g>
          );
        })}
        {JOBS.map((job, i) => {
          const at = slotAt(job.host, job.slot);
          return <SandboxTile key={i} at={at} kind={job.kind} appear={p(arrival(i) - 0.01, arrival(i) + 0.06)} frame={frame} seed={i} />;
        })}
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
      </Stage>
    </SceneShell>
  );
};
