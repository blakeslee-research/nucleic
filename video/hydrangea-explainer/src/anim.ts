import {createContext, useContext} from 'react';
import {Easing, interpolate, spring, useCurrentFrame, useVideoConfig} from 'remotion';

// Scenes time their beats as fractions of their own length, so the same scene plays
// cleanly in the 84 s cut and the compressed 30 s cut.

/** Length of the scene currently rendering, in frames. Provided by the cut's <Sequence>s. */
export const SceneLength = createContext(1);
export const useSceneLength = () => useContext(SceneLength);

const ease = Easing.bezier(0.2, 0.7, 0.2, 1);

/** 0→1 across [from, to] (fractions of the scene), eased like the site's .rise. */
export const useProgress = () => {
  const frame = useCurrentFrame();
  const durationInFrames = useSceneLength();
  return (from: number, to: number, easing = ease) =>
    interpolate(frame, [from * durationInFrames, to * durationInFrames], [0, 1], {
      extrapolateLeft: 'clamp',
      extrapolateRight: 'clamp',
      easing,
    });
};

/** A gentle spring that starts at `from` (fraction of the scene). */
export const usePop = () => {
  const frame = useCurrentFrame();
  const {fps} = useVideoConfig();
  const durationInFrames = useSceneLength();
  return (from: number, damping = 14) =>
    spring({frame: frame - from * durationInFrames, fps, config: {damping, stiffness: 120, mass: 0.7}});
};

export const lerp = (a: number, b: number, t: number) => a + (b - a) * t;

/** Point along a cubic Bézier, used to fly shards and jobs along mesh links. */
export const bezierPoint = (
  p0: [number, number],
  p1: [number, number],
  p2: [number, number],
  p3: [number, number],
  t: number,
): [number, number] => {
  const u = 1 - t;
  const a = u * u * u;
  const b = 3 * u * u * t;
  const c = 3 * u * t * t;
  const d = t * t * t;
  return [a * p0[0] + b * p1[0] + c * p2[0] + d * p3[0], a * p0[1] + b * p1[1] + c * p2[1] + d * p3[1]];
};
