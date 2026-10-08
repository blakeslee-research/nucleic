import {AbsoluteFill} from 'remotion';
import {color} from '../theme';

/** The page's paper with its 26 px dot grid and a faint Hydrangea-accent glow. */
export const Backdrop: React.FC = () => (
  <AbsoluteFill
    style={{
      backgroundColor: color.paper,
      backgroundImage: [
        `radial-gradient(70% 60% at 80% 18%, color-mix(in srgb, ${color.accent} 9%, transparent), transparent 70%)`,
        `radial-gradient(60% 50% at 10% 95%, color-mix(in srgb, ${color.pink} 5%, transparent), transparent 70%)`,
        `radial-gradient(${color.line} 1.6px, transparent 1.6px)`,
      ].join(','),
      backgroundSize: 'auto, auto, 34px 34px',
      backgroundPosition: '0 0, 0 0, -17px -17px',
    }}
  />
);
