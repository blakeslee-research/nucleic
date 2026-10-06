import {AbsoluteFill, Sequence, interpolate, useCurrentFrame} from 'remotion';
import {SceneLength} from './anim';
import {Backdrop} from './components/Backdrop';
import {BrandBar} from './components/BrandBar';
import {useBrandFonts} from './fonts';
import {End} from './scenes/End';
import {Heal} from './scenes/Heal';
import {Hook} from './scenes/Hook';
import {Mesh} from './scenes/Mesh';
import {Mirror} from './scenes/Mirror';
import {Sandbox} from './scenes/Sandbox';
import {Boundary} from './scenes/Boundary';
import {Send} from './scenes/Send';
import {Whole} from './scenes/Whole';
import {cuts, sceneFrames, sceneStarts, type Beat, type CutId} from './timeline';

/** Each scene runs this many frames past its slot, cross-dissolving into the next. */
const OVERLAP = 8;

const SceneFor: React.FC<{beat: Beat}> = ({beat}) => {
  switch (beat.id) {
    case 'hook':
      return <Hook cards={beat.cards} />;
    case 'mesh':
      return <Mesh cards={beat.cards} />;
    case 'whole':
      return <Whole cards={beat.cards} />;
    case 'mirror':
      return <Mirror cards={beat.cards} />;
    case 'heal':
      return <Heal cards={beat.cards} />;
    case 'send':
      return <Send cards={beat.cards} />;
    case 'sandbox':
      return <Sandbox cards={beat.cards} />;
    case 'boundary':
      return <Boundary cards={beat.cards} />;
    case 'end':
      return <End />;
  }
};

export type CutProps = {cut: CutId};

export const Cut: React.FC<CutProps> = ({cut}) => {
  useBrandFonts();
  const frame = useCurrentFrame();
  const beats = cuts[cut];
  const starts = sceneStarts(cut);
  // Hydrangea's watermark is on from the first beat and steps aside for the end card's full lockup.
  const brandIn = 4;
  const brandOut = starts[beats.length - 1];
  const brandOpacity = interpolate(frame, [brandIn, brandIn + 15, brandOut - 4, brandOut + 6], [0, 1, 1, 0], {
    extrapolateLeft: 'clamp',
    extrapolateRight: 'clamp',
  });
  return (
    <AbsoluteFill>
      <Backdrop />
      <BrandBar opacity={brandOpacity} />
      {beats.map((beat, i) => {
        const frames = sceneFrames(beat);
        const last = i === beats.length - 1;
        return (
          <Sequence key={`${beat.id}-${i}`} from={starts[i]} durationInFrames={frames + (last ? 0 : OVERLAP)} name={beat.id}>
            <SceneLength.Provider value={frames}>
              <SceneFor beat={beat} />
            </SceneLength.Provider>
          </Sequence>
        );
      })}
    </AbsoluteFill>
  );
};
