import {useId} from 'react';
import {useCurrentFrame} from 'remotion';
import {useProgress} from '../anim';
import {Caption} from '../components/Caption';
import {Cloud, Device, Link, MESH, MESH_LINKS, Padlock, midpoint, type DeviceKind} from '../components/Diagram';
import {SceneShell} from '../components/SceneShell';
import {Stage} from '../components/Stage';
import {color} from '../theme';
import type {CaptionCard} from '../timeline';
import {CopyBadge} from './common';

// The mesh shrinks left to make room for the cloud it never connects to.
const MESH_SCALE = 0.76;
const MESH_CENTER: [number, number] = [248, 202];
const OUTLINE = {x: 46, y: 46, w: 404, h: 316, r: 30};

/** A dashed boundary closes around every machine; the third-party cloud stays outside it. */
export const Boundary: React.FC<{cards: CaptionCard[]}> = ({cards}) => {
  const frame = useCurrentFrame();
  const p = useProgress();
  const settle = p(0, 0.25);
  const scale = 1 + (MESH_SCALE - 1) * settle;
  const cx = 320 + (MESH_CENTER[0] - 320) * settle;
  const cy = 203 + (MESH_CENTER[1] - 203) * settle;
  const draw = p(0.2, 0.55);
  const cloud = p(0.45, 0.65);
  // Unique per player: the web embed can put several on one page.
  const maskId = `boundary-${useId().replace(/[^a-zA-Z0-9]/g, '')}`;

  return (
    <SceneShell>
      <Caption cards={cards} />
      <Stage>
        <g transform={`translate(${cx} ${cy}) scale(${scale}) translate(-320 -203)`}>
          {MESH_LINKS.map(([a, b]) => (
            <Link key={`${a}-${b}`} a={MESH[a].at} b={MESH[b].at} />
          ))}
          {MESH_LINKS.map(([a, b], i) => (
            <Padlock key={`lock-${i}`} at={midpoint(MESH[a].at, MESH[b].at)} />
          ))}
          {(Object.keys(MESH) as DeviceKind[]).map((kind) => (
            <Device key={kind} kind={kind} at={MESH[kind].at} label={MESH[kind].label} activity={kind === 'server' ? 1 : 0} frame={frame} />
          ))}
          {(Object.keys(MESH) as DeviceKind[]).map((kind) => (
            <CopyBadge key={`badge-${kind}`} at={MESH[kind].at} fill={1} />
          ))}
        </g>
        {/* The dashed outline is revealed by a solid stroke drawing on underneath a mask. */}
        <mask id={maskId} maskUnits="userSpaceOnUse">
          <rect
            {...{x: OUTLINE.x, y: OUTLINE.y, width: OUTLINE.w, height: OUTLINE.h, rx: OUTLINE.r}}
            fill="none"
            stroke="#fff"
            strokeWidth={8}
            pathLength={1}
            strokeDasharray={`${draw} 1`}
          />
        </mask>
        <rect
          {...{x: OUTLINE.x, y: OUTLINE.y, width: OUTLINE.w, height: OUTLINE.h, rx: OUTLINE.r}}
          fill={color.accent}
          fillOpacity={0.045 * p(0.45, 0.7)}
        />
        <rect
          {...{x: OUTLINE.x, y: OUTLINE.y, width: OUTLINE.w, height: OUTLINE.h, rx: OUTLINE.r}}
          fill="none"
          stroke={color.accent}
          strokeWidth={1.8}
          strokeDasharray="7 7"
          mask={`url(#${maskId})`}
        />
        <Cloud at={[552, 204 + Math.sin(frame / 24) * 3]} scale={1.5} opacity={cloud * 0.8} />
      </Stage>
    </SceneShell>
  );
};
