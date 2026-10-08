import {useId} from 'react';
import {Easing, useCurrentFrame} from 'remotion';
import {bezierPoint, usePop, useProgress} from '../anim';
import {Caption} from '../components/Caption';
import {CARD, Device, Link, MESH, MESH_LINKS, type DeviceKind, type Point} from '../components/Diagram';
import {SceneShell} from '../components/SceneShell';
import {Stage} from '../components/Stage';
import {DIAGRAM} from '../layout';
import {color} from '../theme';
import type {CaptionCard} from '../timeline';
import {AgentBadge, lerpPoint} from './common';
import {ORDER} from './Mesh';

// The closing: the camera pulls back out of the guarded workspace to the whole mesh. The
// workspace shrinks onto the server and becomes its shield badge; the same shield then appears
// on every machine that runs agents (SHIELDS) while they keep working and one moves across
// (MOVE): everything still running, everything in check. The phone runs no agents, so it is
// shown still: part of the mesh, nothing more. Fractions of the beat.

export const PULL = {start: 0.03, end: 0.42};
/** The mesh fades in once the camera is most of the way out, so it never shows blown up. */
const REVEAL = {start: 0.24, end: 0.4};
/** The machines that run agents. */
export const AGENT_HOSTS: DeviceKind[] = ['laptop', 'desktop', 'server'];
/** Shields pop on, server first, then outward. */
export const SHIELD_ORDER: DeviceKind[] = ['server', 'laptop', 'desktop'];
export const SHIELDS = {start: 0.42, step: 0.05};
export const MOVE = {start: 0.6, end: 0.8, from: 'laptop' as DeviceKind, to: 'server' as DeviceKind};

/** A card's corners, in mesh space. */
const corner = (kind: DeviceKind, side: 'left' | 'right'): Point => {
  const [x, y] = MESH[kind].at;
  return [x + (side === 'left' ? -1 : 1) * (CARD.w / 2 - 6), y - CARD.h / 2 + 6];
};
/** The server's shield sits where the workspace lands. */
const LANDING = corner('server', 'right');
/** Where the workspace starts (the centre of the 'guard' picture's kernel frame), and how much bigger. */
const STACK_AT: Point = [320, 200];
const STACK_ZOOM = 9.6;
const pullEase = Easing.bezier(0.5, 0, 0.2, 1);

/** The workspace as a small icon: a dashed box of four layers, the kernel's shielded. 26×32. */
const Workspace: React.FC<{at: Point; opacity: number}> = ({at, opacity}) => (
  <g transform={`translate(${at[0] - 13} ${at[1] - 16})`} opacity={opacity}>
    <rect width={26} height={32} rx={3} fill={color.panel} stroke={color.accent} strokeWidth={1.5} strokeDasharray="5 4" vectorEffect="non-scaling-stroke" />
    {[0, 1, 2, 3].map((i) => (
      <rect key={i} x={2.2} y={2.2 + i * 7.2} width={21.6} height={6} rx={1.4} fill={color.accent} fillOpacity={0.05 + i * 0.05} />
    ))}
  </g>
);

/** A machine's guard: a shield with a tick, in the mark's blue. */
const ShieldBadge: React.FC<{at: Point; on: number}> = ({at, on}) =>
  on > 0 ? (
    <g transform={`translate(${at[0]} ${at[1]}) scale(${on})`}>
      <circle r={10} fill={color.panel} stroke={color.accent} strokeWidth={1.3} />
      <path d="M0 -6l4.8 1.9v3.3c0 3-2.1 5.3-4.8 6.2-2.7-.9-4.8-3.2-4.8-6.2v-3.3z" fill={color.accent} fillOpacity={0.18} stroke={color.accent} strokeWidth={1.2} strokeLinejoin="round" />
      <path d="M-2 0.2l1.4 1.5 2.8-2.9" fill="none" stroke={color.accentDeep} strokeWidth={1.3} strokeLinecap="round" strokeLinejoin="round" />
    </g>
  ) : null;

export const Closing: React.FC<{cards: CaptionCard[]}> = ({cards}) => {
  const frame = useCurrentFrame();
  const p = useProgress();
  const pop = usePop();
  const e = p(PULL.start, PULL.end, pullEase);
  // Zoom eases geometrically so the pull-back reads as steady; the workspace slides from where
  // the stack sat to its place on the server.
  const zoom = STACK_ZOOM ** (1 - e);
  const at = lerpPoint(STACK_AT, LANDING, e);
  const mesh = p(REVEAL.start, REVEAL.end);
  const moving = p(MOVE.start, MOVE.end, Easing.bezier(0.45, 0, 0.25, 1));
  // Unique per player: the web embed can put several on one page.
  const maskId = `closing-pull-${useId().replace(/[^a-zA-Z0-9]/g, '')}`;

  return (
    <SceneShell>
      <Caption cards={cards} />
      <Stage>
        {/* While the camera is still close, the mesh stays inside the diagram's box rather than
            spilling over the caption, with feathered edges so the box itself never shows. */}
        <filter id={`${maskId}-soft`} x="-10%" y="-10%" width="120%" height="120%">
          <feGaussianBlur stdDeviation={14} />
        </filter>
        <mask id={maskId} maskUnits="userSpaceOnUse" x={-120} y={-120} width={DIAGRAM.w + 240} height={DIAGRAM.h + 240}>
          <rect x={-10} y={-10} width={DIAGRAM.w + 20} height={DIAGRAM.h + 20} fill="#fff" filter={`url(#${maskId}-soft)`} />
        </mask>
        <g mask={e < 1 ? `url(#${maskId})` : undefined}>
        <g transform={`translate(${at[0]} ${at[1]}) scale(${zoom}) translate(${-LANDING[0]} ${-LANDING[1]})`}>
          <g opacity={mesh}>
            {MESH_LINKS.map(([a, b]) => (
              <Link key={`${a}-${b}`} a={MESH[a].at} b={MESH[b].at} progress={1} />
            ))}
            {/* Traffic, as in the mesh beat. */}
            {MESH_LINKS.map(([a, b], i) => {
              const t = ((frame / 40 + i * 0.29) % 1 + 1) % 1;
              const [x, y] = lerpPoint(MESH[a].at, MESH[b].at, i % 2 ? 1 - t : t);
              return <circle key={`pulse-${i}`} cx={x} cy={y} r={3.2} fill={color.accent} opacity={0.8 * Math.sin(t * Math.PI)} />;
            })}
            {ORDER.map((kind) => (
              <Device key={kind} kind={kind} at={MESH[kind].at} label={MESH[kind].label} highlight={1} activity={AGENT_HOSTS.includes(kind) ? 1 : 0} frame={frame} />
            ))}
            {/* Each machine's agent, at work; the laptop's moves to the server part way through. */}
            {AGENT_HOSTS.map((kind) => {
              const home = corner(kind, 'left');
              if (kind !== MOVE.from) return <AgentBadge key={`agent-${kind}`} at={home} r={10} />;
              // Out along the link between the two machines, settling beside the desktop's agent.
              const dest: Point = [corner(MOVE.to, 'left')[0] + 22, corner(MOVE.to, 'left')[1]];
              const a = MESH[MOVE.from].at;
              const b = MESH[MOVE.to].at;
              const route = bezierPoint(home, lerpPoint(a, b, 0.3), lerpPoint(a, b, 0.7), dest, moving);
              return <AgentBadge key={`agent-${kind}`} at={route} r={10} halo={Math.sin(moving * Math.PI)} />;
            })}
          </g>
          {/* The workspace lands on the server and turns into its shield. */}
          <Workspace at={LANDING} opacity={1 - p(PULL.end - 0.06, PULL.end)} />
          {SHIELD_ORDER.map((kind, i) => (
            <ShieldBadge key={kind} at={corner(kind, 'right')} on={i === 0 ? p(PULL.end - 0.06, PULL.end) : Math.min(1, pop(SHIELDS.start + (i - 1) * SHIELDS.step))} />
          ))}
        </g>
        </g>
      </Stage>
    </SceneShell>
  );
};
