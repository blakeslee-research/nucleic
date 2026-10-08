import {Composition} from 'remotion';
import {Cut} from './Cut';
import {FPS} from './theme';
import {cutFrames, type CutId} from './timeline';

export const FORMATS = {
  '16x9': {width: 1920, height: 1080},
  '1x1': {width: 1080, height: 1080},
  '9x16': {width: 1080, height: 1920},
} as const;

export type FormatId = keyof typeof FORMATS;

export const compositionId = (cut: CutId, format: FormatId) => `${cut === 'full' ? 'Full' : 'Short'}-${format}`;

export const COMPOSITIONS = (['full', 'short'] as const).flatMap((cut) =>
  (Object.keys(FORMATS) as FormatId[]).map((format) => ({id: compositionId(cut, format), cut, format})),
);

export const RemotionRoot: React.FC = () => (
  <>
    {COMPOSITIONS.map(({id, cut, format}) => (
      <Composition
        key={id}
        id={id}
        component={Cut}
        durationInFrames={cutFrames(cut)}
        fps={FPS}
        width={FORMATS[format].width}
        height={FORMATS[format].height}
        defaultProps={{cut, score: true}}
      />
    ))}
  </>
);
