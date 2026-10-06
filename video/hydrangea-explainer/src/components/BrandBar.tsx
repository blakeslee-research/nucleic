import {useLayout} from '../layout';
import {color, font} from '../theme';
import {HydrangeaMark} from './Diagram';

/** Hydrangea's lockup — mark, wordmark, and the Blakeslee Research byline — as a quiet watermark. */
export const BrandBar: React.FC<{opacity: number}> = ({opacity}) => {
  const {brand} = useLayout();
  if (!brand) return null;
  const s = brand.size;
  return (
    <div
      style={{
        position: 'absolute',
        top: brand.y - s / 2,
        left: brand.align === 'left' ? brand.x : 0,
        right: brand.align === 'center' ? 0 : undefined,
        display: 'flex',
        justifyContent: brand.align === 'center' ? 'center' : 'flex-start',
        alignItems: 'center',
        gap: s * 0.4,
        height: s,
        opacity,
        fontFamily: font.sans,
        fontSize: s * 0.78,
        fontWeight: 600,
        letterSpacing: '-0.01em',
        color: color.ink,
      }}
    >
      <HydrangeaMark size={s * 1.25} />
      <span>Hydrangea</span>
      {/* Divider and byline, styled like the site header's .fname. */}
      <span style={{width: 1.5, height: s * 0.7, background: color.line}} />
      <span style={{color: color.inkFaint, fontWeight: 500}}>Blakeslee Research</span>
    </div>
  );
};
