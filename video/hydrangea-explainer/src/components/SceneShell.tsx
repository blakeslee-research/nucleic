import {AbsoluteFill, interpolate, useCurrentFrame} from 'remotion';
import {useSceneLength} from '../anim';

/**
 * Fades each scene in over its first frames and out over the overlap the cut gives it past
 * its slot, so consecutive scenes cross-dissolve instead of cutting.
 */
export const SceneShell: React.FC<{children: React.ReactNode; fadeIn?: number; fadeOut?: number}> = ({
  children,
  fadeIn = 8,
  fadeOut = 8,
}) => {
  const frame = useCurrentFrame();
  const length = useSceneLength();
  const opacity = Math.min(
    fadeIn ? interpolate(frame, [0, fadeIn], [0, 1], {extrapolateRight: 'clamp'}) : 1,
    fadeOut ? interpolate(frame, [length, length + fadeOut], [1, 0], {extrapolateLeft: 'clamp', extrapolateRight: 'clamp'}) : 1,
  );
  return <AbsoluteFill style={{opacity}}>{children}</AbsoluteFill>;
};
