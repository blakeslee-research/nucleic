import {AbsoluteFill, Easing} from 'remotion';
import {useProgress} from '../anim';
import {BlakesleeLogo} from '../components/BlakesleeLogo';
import {HydrangeaMark} from '../components/Diagram';
import {SceneShell} from '../components/SceneShell';
import {useLayout} from '../layout';
import {color, font, gradientText} from '../theme';

/** The opening title card: the mark opens, "Meet Hydrangea", then the maker. */
export const Intro: React.FC = () => {
  const p = useProgress();
  const {width, height, orientation} = useLayout();
  const u = Math.min(width, height) / 1080;
  const rise = (from: number) => {
    const t = p(from, from + 0.22);
    return {opacity: t, transform: `translateY(${(1 - t) * 18}px)`};
  };

  return (
    <SceneShell>
      <AbsoluteFill style={{alignItems: 'center', justifyContent: 'center', flexDirection: 'column', textAlign: 'center'}}>
        <HydrangeaMark size={(orientation === 'landscape' ? 220 : 250) * u} bloom={p(0.02, 0.38)} />
        <div
          style={{
            ...rise(0.22),
            marginTop: 40 * u,
            fontFamily: font.sans,
            fontWeight: 600,
            fontSize: 118 * u,
            letterSpacing: '-0.035em',
            lineHeight: 1.05,
            color: color.ink,
          }}
        >
          Meet{' '}
          <span style={{backgroundImage: gradientText, WebkitBackgroundClip: 'text', backgroundClip: 'text', color: 'transparent', paddingBottom: '0.08em'}}>
            Hydrangea
          </span>
        </div>
        {/* The maker's mark arrives as in its source file, two lines, then slides onto one. */}
        <BlakesleeLogo height={84 * u} merge={p(0.6, 0.84, Easing.bezier(0.45, 0, 0.25, 1))} style={{...rise(0.42), marginTop: 48 * u}} />
      </AbsoluteFill>
    </SceneShell>
  );
};
