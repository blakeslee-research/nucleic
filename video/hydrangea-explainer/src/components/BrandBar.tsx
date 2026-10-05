import {useLayout} from '../layout';
import {color, font} from '../theme';
import {NucleicMark} from './Diagram';

/** The site header's lockup — mark, "Nucleic", divider, "Hydrangea" — as a quiet watermark. */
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
        gap: s * 0.45,
        height: s,
        opacity,
        fontFamily: font.sans,
        fontSize: s * 0.72,
        fontWeight: 600,
        letterSpacing: '-0.01em',
      }}
    >
      <NucleicMark size={s} />
      <span style={{color: color.ink}}>Nucleic</span>
      <span style={{width: 1.5, height: s * 0.7, background: color.line}} />
      <span style={{color: color.inkFaint, fontWeight: 500}}>Hydrangea</span>
    </div>
  );
};
