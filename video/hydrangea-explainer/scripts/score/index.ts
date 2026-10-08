// Renders the score for each cut to public/score/hydrangea-{cut}.flac, which Cut.tsx plays.
//
//   npm run score               both cuts
//   npm run score -- short      one cut
//
// The score is generated from src/timeline.ts and the scenes' own timing constants (see
// cues.ts), so re-run it whenever a beat's length or a scene's choreography changes. `render`
// and `studio` do so automatically.
import {mkdir, writeFile} from 'node:fs/promises';
import path from 'node:path';
import {fileURLToPath} from 'node:url';
import {FPS} from '../../src/theme';
import {cutFrames, cuts, sceneFrames, sceneStarts, type CutId} from '../../src/timeline';
import {SCENES} from './cues';
import {Bus, flac, master, pcm16} from './synth';

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '../..');
const outDir = path.join(root, 'public', 'score');

const scoreFile = (cut: CutId) => `score/hydrangea-${cut}.flac`;

const renderCut = (cut: CutId) => {
  const beats = cuts[cut];
  const starts = sceneStarts(cut);
  const bus = new Bus(cutFrames(cut) / FPS);
  beats.forEach((beat, i) =>
    SCENES[beat.id](bus, {
      beat,
      cut,
      start: starts[i] / FPS,
      len: beat.seconds,
      frames: sceneFrames(beat),
      prev: beats[i - 1],
      next: beats[i + 1],
    }),
  );
  return master(bus);
};

const requested = process.argv.slice(2).filter((a): a is CutId => a === 'full' || a === 'short');
await mkdir(outDir, {recursive: true});
for (const cut of requested.length ? requested : (['full', 'short'] as const)) {
  const started = Date.now();
  const {L, R, rmsDb} = renderCut(cut);
  const file = path.join(root, 'public', scoreFile(cut));
  await writeFile(file, flac(pcm16(L, R)));
  console.log(`wrote ${path.relative(root, file)} (${(L.length / 48000).toFixed(2)} s, ${rmsDb.toFixed(1)} dBFS RMS, ${Date.now() - started} ms)`);
}
