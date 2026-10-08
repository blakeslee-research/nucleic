import {useId} from 'react';
import {useCurrentFrame} from 'remotion';
import {usePop, useProgress, useSceneLength} from '../anim';
import {Caption} from '../components/Caption';
import {CARD, Cloud, Device, Link, MESH, MESH_LINKS, Padlock, lockPoint, midpoint, type DeviceKind, type Point} from '../components/Diagram';
import {SceneShell} from '../components/SceneShell';
import {Stage} from '../components/Stage';
import {color, font} from '../theme';
import type {CaptionCard} from '../timeline';
import {CopyBadge} from './common';

// Everything here is laid out in the mesh's own (unscaled) coordinates; the whole picture
// shrinks into place together, so cards and line weights stay consistent.
export const SCALE = 0.62;
export const CENTER: Point = [196, 205];

// Cloud VMs: a triangle to the right of the owner's machines, joined to each other and each
// joined to the Server.
export const CLOUDS: Point[] = [
  [726, 203],
  [926, 79],
  [926, 327],
];
export const CLOUD_LINKS: [number, number][] = [
  [0, 1],
  [0, 2],
  [1, 2],
];

// The owner's machines in a dashed box; the cloud in its own dotted box.
export const MESH_BOX = {x: 39, y: -15, w: 562, h: 436, r: 42};
export const CLOUD_BOX = {x: 649, y: -15, w: 358, h: 436, r: 42};
// Stroke widths are in mesh coordinates, so divide by the scale for on-screen weight.
const BOX_STROKE = 1.8 / SCALE;

export type Box = typeof MESH_BOX;

/** A rounded box whose outline is revealed by a solid stroke drawing on beneath a mask. */
export const RevealBox: React.FC<{box: Box; draw: number; fill: number; dash: string; maskId: string; stroke?: number}> = ({
  box,
  draw,
  fill,
  dash,
  maskId,
  stroke = BOX_STROKE,
}) => {
  const r = {x: box.x, y: box.y, width: box.w, height: box.h, rx: box.r};
  return (
    <>
      <mask id={maskId} maskUnits="userSpaceOnUse">
        <rect {...r} fill="none" stroke="#fff" strokeWidth={stroke * 5} pathLength={1} strokeDasharray={`${draw} 1`} />
      </mask>
      <rect {...r} fill={color.accent} fillOpacity={0.045 * fill} />
      <rect {...r} fill="none" stroke={color.accent} strokeWidth={stroke} strokeDasharray={dash} strokeLinecap="round" mask={`url(#${maskId})`} />
    </>
  );
};

export const CloudCard: React.FC<{at: Point; appear: number; label?: number}> = ({at, appear, label = 1}) => (
  <g opacity={Math.min(1, appear * 1.4)} transform={`translate(${at[0]} ${at[1]}) scale(${0.85 + 0.15 * Math.min(1, appear)})`}>
    {/* Opaque underlay so links ending at the card's centre stay hidden behind it. */}
    <rect x={-CARD.w / 2} y={-CARD.h / 2} width={CARD.w} height={CARD.h} rx={16} fill={color.paper} />
    <rect
      x={-CARD.w / 2}
      y={-CARD.h / 2}
      width={CARD.w}
      height={CARD.h}
      rx={16}
      fill={color.panel}
      stroke={color.line}
      style={{filter: 'drop-shadow(0 10px 18px rgba(40,30,50,.10))'}}
    />
    <Cloud at={[0, 2]} scale={0.95} />
    <text
      y={CARD.h / 2 + 17}
      textAnchor="middle"
      fontFamily={font.mono}
      fontSize={12}
      fill={color.inkSoft}
      stroke={color.paper}
      strokeWidth={5}
      strokeLinejoin="round"
      paintOrder="stroke"
      opacity={label}
    >
      Cloud VM
    </text>
  </g>
);

/**
 * The owner's machines sit in one box and a set of cloud VMs in another; the cloud VMs link to
 * each other and to the Server. Hydrangea runs anywhere, and the cloud is just more nodes.
 */
export const Boundary: React.FC<{cards: CaptionCard[]}> = ({cards}) => {
  const frame = useCurrentFrame();
  const length = useSceneLength();
  const p = useProgress();
  const pop = usePop();
  const settle = p(0, 0.22);
  const scale = 1 + (SCALE - 1) * settle;
  const cx = 320 + (CENTER[0] - 320) * settle;
  const cy = 203 + (CENTER[1] - 203) * settle;
  const meshBox = p(0.16, 0.42);
  const cloudBox = p(0.28, 0.52);
  const appear = CLOUDS.map((_, i) => pop(0.34 + i * 0.05));
  const peerLinks = p(0.5, 0.62);
  const serverLinks = p(0.56, 0.7);
  // Unique per player: the web embed can put several on one page.
  const id = useId().replace(/[^a-zA-Z0-9]/g, '');

  return (
    <SceneShell>
      <Caption cards={cards} />
      {/* The Scale scene opens on this exact picture, so hand over with a cut rather than a
          dissolve: two copies of the same diagram blended together read as a flash. */}
      <Stage opacity={frame < length ? 1 : 0}>
        <g transform={`translate(${cx} ${cy}) scale(${scale}) translate(-320 -203)`}>
          <RevealBox box={MESH_BOX} draw={meshBox} fill={p(0.3, 0.55)} dash="12 12" maskId={`mesh-box-${id}`} />
          <RevealBox box={CLOUD_BOX} draw={cloudBox} fill={p(0.4, 0.6)} dash="1.5 9" maskId={`cloud-box-${id}`} />
          {MESH_LINKS.map(([a, b]) => (
            <Link key={`${a}-${b}`} a={MESH[a].at} b={MESH[b].at} />
          ))}
          {MESH_LINKS.map(([a, b], i) => (
            <Padlock key={`lock-${i}`} at={lockPoint(a, b)} />
          ))}
          {/* Cloud links: between the VMs, then from each VM to the Server. Drawn before the
              cards so they tuck under them. */}
          {CLOUD_LINKS.map(([i, j]) => (
            <Link key={`cc-${i}-${j}`} a={CLOUDS[i]} b={CLOUDS[j]} progress={peerLinks} />
          ))}
          {CLOUDS.map((c, i) => (
            <Link key={`sc-${i}`} a={MESH.server.at} b={c} progress={serverLinks} />
          ))}
          {CLOUD_LINKS.map(([i, j]) => (
            <Padlock key={`ccl-${i}-${j}`} at={midpoint(CLOUDS[i], CLOUDS[j])} scale={peerLinks} opacity={peerLinks} />
          ))}
          {CLOUDS.map((c, i) => (
            <Padlock key={`scl-${i}`} at={midpoint(MESH.server.at, c)} scale={serverLinks} opacity={serverLinks} />
          ))}
          {(Object.keys(MESH) as DeviceKind[]).map((kind) => (
            <Device key={kind} kind={kind} at={MESH[kind].at} label={MESH[kind].label} activity={kind === 'server' ? 1 : 0} frame={frame} />
          ))}
          {(Object.keys(MESH) as DeviceKind[]).map((kind) => (
            <CopyBadge key={`badge-${kind}`} at={MESH[kind].at} fill={1} />
          ))}
          {CLOUDS.map((c, i) => (
            <CloudCard key={`cloud-${i}`} at={c} appear={appear[i]} />
          ))}
          {CLOUDS.map((c, i) => (
            <CopyBadge key={`cloud-badge-${i}`} at={c} fill={p(0.66 + i * 0.03, 0.76 + i * 0.03)} opacity={Math.min(1, appear[i])} />
          ))}
        </g>
      </Stage>
    </SceneShell>
  );
};
