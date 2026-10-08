import {useId} from 'react';
import {Easing, useCurrentFrame} from 'remotion';
import {lerp, usePop, useProgress, useSceneLength} from '../anim';
import {Caption} from '../components/Caption';
import {CARD, Device, Link, MESH, MESH_LINKS, Padlock, lockPoint, midpoint, type DeviceKind, type Point} from '../components/Diagram';
import {SceneShell} from '../components/SceneShell';
import {Stage} from '../components/Stage';
import {color} from '../theme';
import type {CaptionCard} from '../timeline';
import {CENTER, CLOUD_BOX, CLOUDS, CloudCard, MESH_BOX, RevealBox, SCALE, type Box} from './Boundary';
import {AgentBadge, CopyBadge} from './common';

// Two beats share this picture. 'grow' picks up exactly where the Boundary scene ends, in the
// same mesh coordinates, then pans over to the cloud while the cloud's box widens into a fleet
// of VMs. 'outage' opens on that finished fleet, splits it into three regions, then shows the
// range of failures it rides out: first one VM fails and its agent hops to a neighbour, then a
// whole region goes dark and its agents move to another region.

// Camera as (point at the stage centre, scale). The start matches Boundary's resting transform.
export const START = {x: 320 + (320 - CENTER[0]) / SCALE, y: 203 + (203 - CENTER[1]) / SCALE, s: SCALE};
// The fleet is centred and fills the stage; the owner's machines slide off to the left, still linked.
export const END = {x: 1328, y: 203, s: 0.4};

// A triangular lattice of VMs, seven columns wide. The Boundary scene's three VMs are part of it
// (column 0's middle and column 1), so they stay put while the rest arrive around them.
export const FLEET: Point[] = Array.from({length: 7}, (_, c) =>
  (c % 2 ? [79, 327] : [-45, 203, 451]).map((y): Point => [726 + 200 * c, y]),
).flat();
export const isOriginal = (p: Point) => CLOUDS.some((c) => c[0] === p[0] && c[1] === p[1]);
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
export const distance = (p: Point) => Math.hypot(p[0] - ORIGIN[0], p[1] - ORIGIN[1]);
export const FARTHEST = Math.max(...FLEET.map(distance));
// New VMs arrive outward from the original three.
export const arriveAt = (pt: Point) => (isOriginal(pt) ? -1 : 0.26 + (distance(pt) / FARTHEST) * 0.3);

export const panEase = Easing.bezier(0.45, 0, 0.25, 1);

// The fleet as three regions, by column: two, three and two columns wide.
const COLUMN = (p: Point) => Math.round((p[0] - 726) / 200);
export const siteOf = (p: Point) => (COLUMN(p) <= 1 ? 0 : COLUMN(p) <= 4 ? 1 : 2);
const SITES = [0, 1, 2];
export const LOST = 2;
const siteBox = (site: number): Box => {
  const xs = FLEET.filter((pt) => siteOf(pt) === site).map((pt) => pt[0]);
  const pad = CARD.w / 2 + 34;
  const x = Math.min(...xs) - pad;
  return {x, y: FLEET_BOX.y, w: Math.max(...xs) + pad - x, h: FLEET_BOX.h, r: FLEET_BOX.r};
};
const touchesLost = ([i, j]: [number, number]) => siteOf(FLEET[i]) === LOST || siteOf(FLEET[j]) === LOST;

// Agents running across the fleet; the two on the lost site move to the middle one.
// The mild failure: one VM in a healthy region.
export const FAILED_VM = 9;
const touchesFailed = ([i, j]: [number, number]) => i === FAILED_VM || j === FAILED_VM;
export const OUTAGE = {
  split: [0.02, 0.14],
  agents: 0.05,
  vmFail: [0.18, 0.22],
  dark: [0.4, 0.48],
};
// Each agent that has to move: where to, and when. The one on the failed VM hops to a
// neighbour; the two in the dark region cross into the middle one.
export const AGENTS: {vm: number; to?: number; move?: [number, number]}[] = [
  {vm: 1},
  {vm: 6},
  {vm: 9, to: 12, move: [0.23, 0.33]},
  {vm: 14, to: 11, move: [0.5, 0.66]},
  {vm: 16, to: 8, move: [0.5, 0.66]},
];
const agentSpot = (vm: number): Point => [FLEET[vm][0] + 34, FLEET[vm][1] - 30];

/**
 * The cloud side of the picture grows from three VMs to a fleet, all of it one mesh ('grow'), or
 * that fleet loses a VM, then a whole region, and carries on ('outage'). `handOff` blanks the diagram once
 * 'grow' ends so the 'outage' beat, which opens on the same picture, takes over with a cut;
 * `frameOffset` carries the traffic's phase across that cut so nothing jumps.
 */
export const Scale: React.FC<{cards: CaptionCard[]; mode?: 'grow' | 'outage'; handOff?: boolean; frameOffset?: number}> = ({
  cards,
  mode = 'grow',
  handOff = false,
  frameOffset = 0,
}) => {
  const sceneFrame = useCurrentFrame();
  const frame = sceneFrame + frameOffset;
  const length = useSceneLength();
  const progress = useProgress();
  const spring = usePop();
  const outage = mode === 'outage';
  // In 'outage' the growth has all happened: everything is drawn as 'grow' left it.
  const p: typeof progress = (...args) => (outage ? 1 : progress(...args));
  const pop: typeof spring = (...args) => (outage ? 1 : spring(...args));
  const o: typeof progress = (...args) => (outage ? progress(...args) : 0);
  const split = o(OUTAGE.split[0], OUTAGE.split[1]);
  const dark = o(OUTAGE.dark[0], OUTAGE.dark[1]);
  const vmFail = o(OUTAGE.vmFail[0], OUTAGE.vmFail[1]);
  // How far a link is down: through the failed VM, or into the dark region.
  const down = (link: [number, number]) => Math.max(touchesLost(link) ? dark : 0, touchesFailed(link) ? vmFail : 0);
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
  const appear = FLEET.map((pt) => (isOriginal(pt) ? 1 : pop(arriveAt(pt))));
  const live = p(0.66, 0.76);
  const id = useId().replace(/[^a-zA-Z0-9]/g, '');

  return (
    <SceneShell fadeIn={0}>
      <Caption cards={cards} />
      <Stage opacity={handOff && sceneFrame >= length ? 0 : 1}>
        <g transform={`translate(320 203) scale(${cam.s}) translate(${-cam.x} ${-cam.y})`}>
          <g opacity={owner}>
            <RevealBox box={MESH_BOX} draw={1} fill={1} dash="12 12" maskId={`scale-mesh-${id}`} />
          </g>
          <g opacity={1 - split}>
            <RevealBox box={box} draw={1} fill={1} dash="1.5 9" maskId={`scale-cloud-${id}`} stroke={(1.8 / SCALE) * weight} />
          </g>
          {/* The fleet, seen as three regions; the lost one greys over. */}
          {split > 0
            ? SITES.map((site) => {
                const b = siteBox(site);
                return (
                  <g key={`site-${site}`} opacity={split}>
                    <RevealBox box={b} draw={1} fill={1} dash="1.5 9" maskId={`scale-site-${site}-${id}`} stroke={(1.8 / SCALE) * weight} />
                    {site === LOST ? <rect x={b.x} y={b.y} width={b.w} height={b.h} rx={b.r} fill={color.inkFaint} opacity={0.12 * dark} /> : null}
                  </g>
                );
              })
            : null}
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
            return drawn > 0 ? (
              <Link key={`fl-${i}-${j}`} a={FLEET[i]} b={FLEET[j]} progress={drawn} width={2 * weight} broken={down([i, j])} />
            ) : null;
          })}
          {FLEET_LINKS.filter(([i, j]) => isOriginal(FLEET[i]) && isOriginal(FLEET[j])).map(([i, j]) => (
            <Padlock key={`fll-${i}-${j}`} at={midpoint(FLEET[i], FLEET[j])} opacity={detail} />
          ))}
          {/* Traffic across the fleet and back to the owner's Server once it's all joined. */}
          {[
            ...FLEET_LINKS.map(([i, j]): [Point, Point, number] => [FLEET[i], FLEET[j], down([i, j])]),
            ...CLOUDS.map((c): [Point, Point, number] => [MESH.server.at, c, 0]),
          ].map(
            ([a, b, gone], k) => {
              const t = (((frame / 36 + k * 0.37) % 1) + 1) % 1;
              const along = k % 2 ? 1 - t : t;
              return (
                <circle
                  key={`pulse-${k}`}
                  cx={a[0] + (b[0] - a[0]) * along}
                  cy={a[1] + (b[1] - a[1]) * along}
                  r={3.2 * weight}
                  fill={color.accent}
                  opacity={live * 0.8 * Math.sin(t * Math.PI) * (1 - gone)}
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
            <g key={`vm-${i}`} opacity={1 - 0.6 * Math.max(siteOf(c) === LOST ? dark : 0, i === FAILED_VM ? vmFail : 0)}>
              <CloudCard at={c} appear={appear[i]} label={isOriginal(c) ? detail : 0} />
            </g>
          ))}
          {CLOUDS.map((c, i) => (
            <CopyBadge key={`cloud-badge-${i}`} at={c} fill={1} opacity={detail} />
          ))}
          {/* Agents at work across the fleet; those on the lost site move and pick up again. */}
          {outage
            ? AGENTS.map((agent, i) => {
                const show = spring(OUTAGE.agents + i * 0.02, 16);
                const move = agent.move ? progress(agent.move[0], agent.move[1], panEase) : 0;
                const from = agentSpot(agent.vm);
                const to = agent.to === undefined ? from : agentSpot(agent.to);
                const at: Point = [lerp(from[0], to[0], move), lerp(from[1], to[1], move)];
                const ok = agent.move ? progress(agent.move[1] - 0.02, agent.move[1] + 0.03, Easing.out(Easing.back(2))) : 0;
                return (
                  <g key={`agent-${i}`}>
                    <AgentBadge at={at} r={24} scale={Math.min(1, show)} halo={move > 0 && move < 1 ? 1 : 0} />
                    {ok > 0 ? (
                      <g transform={`translate(${at[0] + 20} ${at[1] + 18}) scale(${ok * 2.2})`}>
                        <circle r={8} fill={color.green} />
                        <path d="M-3.6 0.2l2.4 2.4l4.8 -4.8" fill="none" stroke="#fff" strokeWidth={1.8} strokeLinecap="round" strokeLinejoin="round" />
                      </g>
                    ) : null}
                  </g>
                );
              })
            : null}
        </g>
      </Stage>
    </SceneShell>
  );
};
