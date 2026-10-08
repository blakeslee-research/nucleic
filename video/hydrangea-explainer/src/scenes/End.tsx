import {AbsoluteFill} from 'remotion';
import {useProgress} from '../anim';
import {BlakesleeLogo} from '../components/BlakesleeLogo';
import {HydrangeaMark} from '../components/Diagram';
import {SceneShell} from '../components/SceneShell';
import {useLayout} from '../layout';
import {color, font, gradientText} from '../theme';

/** Hydrangea's lockup blooms in, then the tagline, then the maker's mark. */
export const End: React.FC = () => {
  const p = useProgress();
  const {width, height, orientation} = useLayout();
  const u = Math.min(width, height) / 1080;
  const mark = (orientation === 'landscape' ? 210 : 240) * u;
  const rise = (from: number) => {
    const t = p(from, from + 0.16);
    return {opacity: t, transform: `translateY(${(1 - t) * 16}px)`};
  };

  return (
    <SceneShell fadeOut={0}>
      <AbsoluteFill style={{alignItems: 'center', justifyContent: 'center', flexDirection: 'column', textAlign: 'center'}}>
        <HydrangeaMark size={mark} bloom={p(0.02, 0.4)} />
        <div
          style={{
            ...rise(0.14),
            marginTop: 34 * u,
            fontFamily: font.sans,
            fontWeight: 600,
            fontSize: 112 * u,
            letterSpacing: '-0.035em',
            color: color.ink,
          }}
        >
          Hydrangea
        </div>
        <div style={{...rise(0.26), marginTop: 14 * u, fontFamily: font.sans, fontWeight: 500, fontSize: 50 * u, letterSpacing: '-0.02em', color: color.inkSoft}}>
          So thought{' '}
          <span style={{backgroundImage: gradientText, WebkitBackgroundClip: 'text', backgroundClip: 'text', color: 'transparent', fontWeight: 600}}>
            never stops.
          </span>
        </div>
      </AbsoluteFill>
      {/* The maker's mark, as in the website footer. */}
      <AbsoluteFill style={{justifyContent: 'flex-end', alignItems: 'center', paddingBottom: height * (orientation === 'portrait' ? 0.12 : 0.07)}}>
        <BlakesleeLogo height={78 * u} style={rise(0.46)} />
      </AbsoluteFill>
    </SceneShell>
  );
};
