import {Easing, useCurrentFrame} from 'remotion';
import {useProgress, useSceneLength} from '../anim';
import {Caption} from '../components/Caption';
import {Device} from '../components/Diagram';
import {SceneShell} from '../components/SceneShell';
import {Stage} from '../components/Stage';
import type {CaptionCard} from '../timeline';

const lidEase = Easing.bezier(0.55, 0, 0.35, 1);

/** A laptop running an agent; the work freezes, then the lid folds shut. */
export const Hook: React.FC<{cards: CaptionCard[]}> = ({cards}) => {
  const frame = useCurrentFrame();
  const length = useSceneLength();
  const p = useProgress();
  const appear = p(0, 0.16);
  const freezeAt = Math.round(length * 0.42);
  const lid = p(0.46, 0.66, lidEase);

  return (
    <SceneShell fadeIn={0}>
      <Caption cards={cards} />
      <Stage>
        <Device
          kind="laptop"
          at={[320, 200 + (1 - appear) * 16]}
          scale={2.4}
          opacity={appear * (1 - p(0.66, 0.85) * 0.35)}
          highlight={1 - p(0.42, 0.56)}
          activity={1}
          frame={frame}
          frozenFrame={freezeAt}
          lid={lid}
        />
      </Stage>
    </SceneShell>
  );
};
