import {AbsoluteFill, useCurrentFrame} from 'remotion';
import {useProgress} from '../anim';
import {NucleicMark} from '../components/Diagram';
import {SceneShell} from '../components/SceneShell';
import {useLayout} from '../layout';
import {color, font, gradientText} from '../theme';

export const SITE_URL = 'nucleic.blakeslee.xyz';

/** The Nucleic mark draws on; "Powered by Hydrangea" and the URL follow. */
export const End: React.FC = () => {
  const frame = useCurrentFrame();
  const p = useProgress();
  const {width, height, orientation} = useLayout();
  const u = Math.min(width, height) / 1080;
  const mark = (orientation === 'landscape' ? 230 : 260) * u;
  const line = (from: number) => {
    const t = p(from, from + 0.18);
    return {opacity: t, transform: `translateY(${(1 - t) * 18}px)`};
  };

  return (
    <SceneShell fadeOut={0}>
      <AbsoluteFill style={{alignItems: 'center', justifyContent: 'center', flexDirection: 'column', textAlign: 'center'}}>
        <NucleicMark size={mark} draw={p(0.02, 0.4)} spin={frame * 0.25} />
        <div style={{...line(0.3), marginTop: 46 * u, fontFamily: font.sans, fontWeight: 600, fontSize: 104 * u, letterSpacing: '-0.035em', color: color.ink}}>
          Nucleic
        </div>
        <div
          style={{
            ...line(0.4),
            marginTop: 20 * u,
            fontFamily: font.mono,
            fontSize: 25 * u,
            letterSpacing: '0.18em',
            textTransform: 'uppercase',
          }}
        >
          <span style={{color: color.inkFaint}}>Powered by </span>
          <span style={{backgroundImage: gradientText, WebkitBackgroundClip: 'text', backgroundClip: 'text', color: 'transparent'}}>Hydrangea</span>
        </div>
        <div
          style={{
            ...line(0.52),
            marginTop: 54 * u,
            fontFamily: font.mono,
            fontSize: 28 * u,
            color: color.ink,
            padding: `${14 * u}px ${30 * u}px`,
            border: `1px solid ${color.line}`,
            borderRadius: 999,
            background: color.panel,
          }}
        >
          {SITE_URL}
        </div>
      </AbsoluteFill>
    </SceneShell>
  );
};
