import {AbsoluteFill, Html5Audio, Sequence, interpolate, staticFile, useCurrentFrame} from 'remotion';
import {SceneLength} from './anim';
import {Backdrop} from './components/Backdrop';
import {BrandBar} from './components/BrandBar';
import {useBrandFonts} from './fonts';
import {Closing} from './scenes/Closing';
import {End} from './scenes/End';
import {Heal} from './scenes/Heal';
import {Hook} from './scenes/Hook';
import {Intro} from './scenes/Intro';
import {Mesh} from './scenes/Mesh';
import {Boundary} from './scenes/Boundary';
import {Sandbox} from './scenes/Sandbox';
import {Scale} from './scenes/Scale';
import {Send} from './scenes/Send';
import {Whole} from './scenes/Whole';
import {cuts, sceneFrames, sceneStarts, type Beat, type CutId} from './timeline';

/** Each scene runs this many frames past its slot, cross-dissolving into the next. */
const OVERLAP = 8;

const SceneFor: React.FC<{beat: Beat; cut: CutId; prev?: Beat; next?: Beat}> = ({beat, cut, prev, next}) => {
  switch (beat.id) {
    case 'hook':
      return <Hook cards={beat.cards} />;
    case 'intro':
      return <Intro />;
    case 'mesh':
      return <Mesh cards={beat.cards} />;
    case 'whole':
      // In the full cut the lattice fills twice as fast, on the pacing of a 9 s slot, and the
      // slot itself ends about a second after the last cell settles.
      return cut === 'full' ? <Whole cards={beat.cards} fillSpeed={2} actionSeconds={9} /> : <Whole cards={beat.cards} />;
    case 'heal':
      // The takeover lands as the second line ("Restored in milliseconds") comes in.
      return <Heal cards={beat.cards} takeoverSeconds={beat.cards[1]?.at} />;
    case 'send':
      return <Send cards={beat.cards} />;
    case 'boundary':
      return <Boundary cards={beat.cards} />;
    case 'scale':
      return <Scale cards={beat.cards} handOff={next?.id === 'outage'} />;
    case 'outage':
      // Opens on the finished fleet; the offset keeps its traffic moving through the cut.
      return <Scale cards={beat.cards} mode="outage" frameOffset={prev?.id === 'scale' ? sceneFrames(prev) : 0} />;
    case 'sandbox':
      return <Sandbox cards={beat.cards} handOff={next?.id === 'layers'} />;
    case 'layers':
      // Dives out of the sandbox picture when it comes straight after it.
      return <Sandbox cards={beat.cards} mode="layers" fromHosts={prev?.id === 'sandbox'} handOff={next?.id === 'guard'} />;
    case 'guard':
      // Carries on from the layers stack, clearing its trace for the next action.
      return <Sandbox cards={beat.cards} mode="guard" fromLayers={prev?.id === 'layers'} />;
    case 'closing':
      return <Closing cards={beat.cards} />;
    case 'end':
      return <End />;
  }
};

/** `score` plays the generated soundtrack (public/score/, from `npm run score`); the web embed leaves it off. */
export type CutProps = {cut: CutId; score?: boolean};

export const Cut: React.FC<CutProps> = ({cut, score = false}) => {
  useBrandFonts();
  const frame = useCurrentFrame();
  const beats = cuts[cut];
  const starts = sceneStarts(cut);
  // The video opens on the full title card; the corner watermark joins after it and steps
  // aside for the end card's lockup.
  const introIndex = beats.findIndex((b) => b.id === 'intro');
  const brandIn = introIndex >= 0 ? starts[introIndex + 1] : 4;
  const brandOut = starts[beats.length - 1];
  const brandOpacity = interpolate(frame, [brandIn, brandIn + 15, brandOut - 4, brandOut + 6], [0, 1, 1, 0], {
    extrapolateLeft: 'clamp',
    extrapolateRight: 'clamp',
  });
  return (
    <AbsoluteFill>
      <Backdrop />
      {score ? <Html5Audio src={staticFile(`score/hydrangea-${cut}.flac`)} /> : null}
      <BrandBar opacity={brandOpacity} />
      {beats.map((beat, i) => {
        const frames = sceneFrames(beat);
        const last = i === beats.length - 1;
        return (
          <Sequence key={`${beat.id}-${i}`} from={starts[i]} durationInFrames={frames + (last ? 0 : OVERLAP)} name={beat.id}>
            <SceneLength.Provider value={frames}>
              <SceneFor beat={beat} cut={cut} prev={beats[i - 1]} next={beats[i + 1]} />
            </SceneLength.Provider>
          </Sequence>
        );
      })}
    </AbsoluteFill>
  );
};
