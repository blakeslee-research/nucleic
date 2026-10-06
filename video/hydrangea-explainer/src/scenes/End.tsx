import {AbsoluteFill, Img} from 'remotion';
import {useProgress} from '../anim';
import {BLAKESLEE_WORDMARK, asset} from '../assets';
import {HydrangeaMark, NucleicMark} from '../components/Diagram';
import {SceneShell} from '../components/SceneShell';
import {useLayout} from '../layout';
import {color, font} from '../theme';

export const SITE_URL = 'nucleic.blakeslee.xyz';

/**
 * Hydrangea's lockup blooms in; the one mention of Nucleic follows as the call to action.
 */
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
            ...rise(0.28),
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
        {/* The call to action: the only place Nucleic appears. */}
        <div
          style={{
            ...rise(0.48),
            marginTop: 56 * u,
            display: 'flex',
            alignItems: 'center',
            gap: 16 * u,
            padding: `${16 * u}px ${30 * u}px ${16 * u}px ${22 * u}px`,
            borderRadius: 999,
            border: `1px solid ${color.line}`,
            background: color.panel,
            boxShadow: '0 20px 50px -34px rgba(40,30,50,.45)',
          }}
        >
          <NucleicMark size={40 * u} />
          <span style={{fontFamily: font.sans, fontSize: 34 * u, fontWeight: 600, letterSpacing: '-0.01em', color: color.ink}}>
            Try it in Nucleic
          </span>
        </div>
        <div style={{...rise(0.58), marginTop: 22 * u, fontFamily: font.mono, fontSize: 24 * u, color: color.inkSoft}}>{SITE_URL}</div>
      </AbsoluteFill>
      {/* The maker's mark, as in the website footer. */}
      <AbsoluteFill style={{justifyContent: 'flex-end', alignItems: 'center', paddingBottom: height * (orientation === 'portrait' ? 0.12 : 0.07)}}>
        <Img src={asset(BLAKESLEE_WORDMARK.file)} style={{...rise(0.66), height: 64 * u, width: 64 * u * BLAKESLEE_WORDMARK.aspect}} />
      </AbsoluteFill>
    </SceneShell>
  );
};
