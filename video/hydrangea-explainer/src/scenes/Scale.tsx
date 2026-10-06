import {useId} from 'react';
import {Easing, useCurrentFrame} from 'remotion';
import {lerp, usePop, useProgress} from '../anim';
import {Caption} from '../components/Caption';
import {Device, Link, MESH, MESH_LINKS, Padlock, lockPoint, midpoint, type DeviceKind, type Point} from '../components/Diagram';
import {SceneShell} from '../components/SceneShell';
import {Stage} from '../components/Stage';
import {color} from '../theme';
import type {CaptionCard} from '../timeline';
import {CENTER, CLOUD_BOX, CLOUDS, CloudCard, MESH_BOX, RevealBox, SCALE, type Box} from './Boundary';
import {CopyBadge} from './common';

// Picks up exactly where the Boundary scene ends, in the same mesh coordinates, then pans over
// to the cloud while the cloud's box widens into a fleet of VMs.

// Camera as (point at the stage centre, scale). The start matches Boundary's resting transform.
const START = {x: 320 + (320 - CENTER[0]) / SCALE, y: 203 + (203 - CENTER[1]) / SCALE, s: SCALE};
// The fleet is centred and fills the stage; the owner's machines slide off to the left, still linked.
const END = {x: 1328, y: 203, s: 0.4};

// A triangular lattice of VMs, seven columns wide. The Boundary scene's three VMs are part of it
// (column 0's middle and column 1), so they stay put while the rest arrive around them.
const FLEET: Point[] = Array.from({length: 7}, (_, c) =>
  (c % 2 ? [79, 327] : [-45, 203, 451]).map((y): Point => [726 + 200 * c, y]),
).flat();
const isOriginal = (p: Point) => CLOUDS.some((c) => c[0] === p[0] && c[1] === p[1]);
// Nearest neighbours only, so traffic between any two VMs takes the fewest hops.
const FLEET_LINKS: [number, number][] = FLEET.flatMap((a, i) =>
  FLEET.flatMap((b, j): [number, number][] => {
    if (j <= i) return [];
    const dx = Math.abs(a[0] - b[0]);
    const dy = Math.abs(a[1] - b[1]);
    return (dx === 200 && dy === 124) || (dx === 0 && dy === 248) ? [[i, j]] : [];
  }),
);
const FLEET_BOX: Box = {x: CLOUD_BOX.x, y: -140, w: 1358, h: 686, r: CLOUD_BOX.r};

const ORIGIN = midpoint(CLOUDS[0], midpoint(CLOUDS[1], CLOUDS[2]));
const distance = (p: Point) => Math.hypot(p[0] - ORIGIN[0], p[1] - ORIGIN[1]);
const FARTHEST = Math.max(...FLEET.map(distance));

const panEase = Easing.bezier(0.45, 0, 0.25, 1);

/** The cloud side of the picture grows from three VMs to a fleet, all of it one mesh. */
export const Scale: React.FC<{cards: CaptionCard[]}> = ({cards}) => {
  const frame = useCurrentFrame();
  const p = useProgress();
  const pop = usePop();
  const pan = p(0.04, 0.46, panEase);
  const cam = {x: lerp(START.x, END.x, pan), y: lerp(START.y, END.y, pan), s: lerp(START.s, END.s, pan)};
  // Keep strokes at the Boundary scene's on-screen weight as the view pulls back.
  const weight = SCALE / cam.s;
  // Fine detail (padlocks, badges, labels) bows out as the view pulls back; the owner's
  // machines dim as they slide to the edge.
  const detail = 1 - p(0.04, 0.3);
  const owner = 1 - 0.45 * pan;
  const grow = p(0.18, 0.5, panEase);
  const box: Box = {
    x: FLEET_BOX.x,
    y: lerp(CLOUD_BOX.y, FLEET_BOX.y, grow),
    w: lerp(CLOUD_BOX.w, FLEET_BOX.w, grow),
    h: lerp(CLOUD_BOX.h, FLEET_BOX.h, grow),
    r: FLEET_BOX.r,
  };
  // New VMs arrive outward from the original three.
  const arriveAt = (pt: Point) => (isOriginal(pt) ? -1 : 0.26 + (distance(pt) / FARTHEST) * 0.3);
  const appear = FLEET.map((pt) => (isOriginal(pt) ? 1 : pop(arriveAt(pt))));
  const live = p(0.66, 0.76);
  const id = useId().replace(/[^a-zA-Z0-9]/g, '');

  return (
    <SceneShell fadeIn={0}>
      <Caption cards={cards} />
      <Stage>
        <g transform={`translate(320 203) scale(${cam.s}) translate(${-cam.x} ${-cam.y})`}>
          <g opacity={owner}>
            <RevealBox box={MESH_BOX} draw={1} fill={1} dash="12 12" maskId={`scale-mesh-${id}`} />
          </g>
          <RevealBox box={box} draw={1} fill={1} dash="1.5 9" maskId={`scale-cloud-${id}`} stroke={(1.8 / SCALE) * weight} />
          <g opacity={owner}>
            {MESH_LINKS.map(([a, b]) => (
              <Link key={`${a}-${b}`} a={MESH[a].at} b={MESH[b].at} width={2 * weight} />
            ))}
            {MESH_LINKS.map(([a, b], i) => (
              <Padlock key={`lock-${i}`} at={lockPoint(a, b)} opacity={detail} />
            ))}
          </g>
          {CLOUDS.map((c, i) => (
            <Link key={`sc-${i}`} a={MESH.server.at} b={c} width={2 * weight} />
          ))}
          {CLOUDS.map((c, i) => (
            <Padlock key={`scl-${i}`} at={midpoint(MESH.server.at, c)} opacity={detail} />
          ))}
          {FLEET_LINKS.map(([i, j]) => {
            const original = isOriginal(FLEET[i]) && isOriginal(FLEET[j]);
            const from = Math.max(arriveAt(FLEET[i]), arriveAt(FLEET[j])) + 0.04;
            const drawn = original ? 1 : p(from, from + 0.1);
            // A zero-length line still paints its round cap, so skip links that haven't started.
            return drawn > 0 ? <Link key={`fl-${i}-${j}`} a={FLEET[i]} b={FLEET[j]} progress={drawn} width={2 * weight} /> : null;
          })}
          {FLEET_LINKS.filter(([i, j]) => isOriginal(FLEET[i]) && isOriginal(FLEET[j])).map(([i, j]) => (
            <Padlock key={`fll-${i}-${j}`} at={midpoint(FLEET[i], FLEET[j])} opacity={detail} />
          ))}
          {/* Traffic across the fleet and back to the owner's Server once it's all joined. */}
          {[...FLEET_LINKS.map(([i, j]): [Point, Point] => [FLEET[i], FLEET[j]]), ...CLOUDS.map((c): [Point, Point] => [MESH.server.at, c])].map(
            ([a, b], k) => {
              const t = (((frame / 36 + k * 0.37) % 1) + 1) % 1;
              const along = k % 2 ? 1 - t : t;
              return (
                <circle
                  key={`pulse-${k}`}
                  cx={a[0] + (b[0] - a[0]) * along}
                  cy={a[1] + (b[1] - a[1]) * along}
                  r={3.2 * weight}
                  fill={color.accent}
                  opacity={live * 0.8 * Math.sin(t * Math.PI)}
                />
              );
            },
          )}
          <g opacity={owner}>
            {(Object.keys(MESH) as DeviceKind[]).map((kind) => (
              <Device key={kind} kind={kind} at={MESH[kind].at} label={MESH[kind].label} activity={kind === 'server' ? 1 : 0} frame={frame} />
            ))}
            {(Object.keys(MESH) as DeviceKind[]).map((kind) => (
              <CopyBadge key={`badge-${kind}`} at={MESH[kind].at} fill={1} opacity={detail} />
            ))}
          </g>
          {FLEET.map((c, i) => (
            <CloudCard key={`vm-${i}`} at={c} appear={appear[i]} label={isOriginal(c) ? detail : 0} />
          ))}
          {CLOUDS.map((c, i) => (
            <CopyBadge key={`cloud-badge-${i}`} at={c} fill={1} opacity={detail} />
          ))}
        </g>
      </Stage>
    </SceneShell>
  );
};
