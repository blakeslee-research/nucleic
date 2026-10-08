import {BLAKESLEE_LOGO as L} from '../blakesleeLogo';
import {color} from '../theme';

// One-line layout: both words centred on the icon's height, "Research" after "Blakeslee"
// with a word space between them.
const LINE_Y = (L.viewBox.h - L.words.blakeslee.h) / 2;
const SPACE = 34;
const RESEARCH_X = L.words.blakeslee.x + L.words.blakeslee.w + SPACE;
const ONE_LINE_W = RESEARCH_X + L.words.research.w;
/** Leftward optical correction for the one-line logo, as a fraction of its width. */
const OPTICAL_SHIFT = 0.06;

/**
 * The Blakeslee Research logo in the corner byline's gray. `merge` 0 shows it as in the
 * source file (the two words stacked); 1 has them on one line beside the icon. The merge runs
 * in two steps so the words never cross: "Research" first slides right along its own line,
 * then both words settle onto one baseline.
 */
export const BlakesleeLogo: React.FC<{height: number; merge?: number; style?: React.CSSProperties}> = ({height, merge = 1, style}) => {
  const t = Math.max(0, Math.min(1, merge));
  const ease = (x: number) => x * x * (3 - 2 * x);
  const slide = ease(Math.min(1, t * 2));
  const settle = ease(Math.max(0, t * 2 - 1));
  const width = L.viewBox.w + (ONE_LINE_W - L.viewBox.w) * slide;
  const blakesleeDy = (LINE_Y - L.words.blakeslee.y) * settle;
  const researchDx = (RESEARCH_X - L.words.research.x) * slide;
  const researchDy = (LINE_Y - L.words.research.y) * settle;
  const renderedWidth = (height * width) / L.viewBox.h;
  // Optical centring: on one line, the dense icon sits left and the long light wordmark trails
  // right, so the box's true centre reads right-heavy. Nudge it left as the words spread out.
  // (A position offset, so it doesn't fight the caller's transform-based entrance animation.)
  const opticalShift = OPTICAL_SHIFT * renderedWidth * slide;
  return (
    <svg
      viewBox={`0 0 ${width} ${L.viewBox.h}`}
      height={height}
      width={renderedWidth}
      role="img"
      aria-label="Blakeslee Research"
      style={{display: 'block', overflow: 'visible', position: 'relative', left: -opticalShift, ...style}}
    >
      <g fill={color.inkFaint}>
        <path d={L.icon} fillRule="evenodd" />
        <path d={L.blakeslee} transform={`translate(0 ${blakesleeDy})`} />
        <path d={L.research} transform={`translate(${researchDx} ${researchDy})`} />
      </g>
    </svg>
  );
};
