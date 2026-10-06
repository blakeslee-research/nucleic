// Self-contained web embed of the explainer. Drop the built script on a page and add
//
//   <div data-hydrangea-explainer data-cut="full" data-format="auto"></div>
//
// data-cut:    full | short                (default full)
// data-format: auto | 16x9 | 1x1 | 9x16    (default auto: follows the container's width)
//
// Plays muted and loops. Under prefers-reduced-motion it waits on a still poster frame
// until the viewer presses play.
import {Player} from '@remotion/player';
import {useEffect, useMemo, useState} from 'react';
import {createRoot} from 'react-dom/client';
import hanken from '../public/fonts/hanken-grotesk.woff2?url';
import spline from '../public/fonts/spline-sans-mono.woff2?url';
import hydrangeaMark from '../public/hydrangea-mark.svg?url';
import {setAssetResolver} from '../src/assets';
import {Cut} from '../src/Cut';
import {setFontResolver} from '../src/fonts';
import {FORMATS, type FormatId} from '../src/Root';
import {FPS} from '../src/theme';
import {cutFrames, cuts, sceneFrames, sceneStarts, type CutId} from '../src/timeline';

setFontResolver((file) => (file.startsWith('hanken') ? hanken : spline));
setAssetResolver(() => hydrangeaMark);

const pickFormat = (width: number): FormatId => {
  if (width >= 720) return '16x9';
  return window.innerHeight > window.innerWidth * 1.3 ? '9x16' : '1x1';
};

/** The mesh fully drawn: the frame that explains itself without motion. */
const posterFrame = (cut: CutId) => {
  const i = cuts[cut].findIndex((b) => b.id === 'mesh');
  return sceneStarts(cut)[i] + Math.round(sceneFrames(cuts[cut][i]) * 0.9);
};

const Explainer: React.FC<{host: HTMLElement; cut: CutId; format: FormatId | 'auto'}> = ({host, cut, format}) => {
  const [width, setWidth] = useState(host.clientWidth);
  useEffect(() => {
    const ro = new ResizeObserver(([entry]) => setWidth(entry.contentRect.width));
    ro.observe(host);
    return () => ro.disconnect();
  }, [host]);

  const reduceMotion = useMemo(() => window.matchMedia('(prefers-reduced-motion: reduce)').matches, []);
  const chosen = format === 'auto' ? pickFormat(width) : format;
  const {width: w, height: h} = FORMATS[chosen];

  return (
    <Player
      // Switching format remounts, so the new aspect starts cleanly.
      key={chosen}
      component={Cut}
      inputProps={{cut}}
      durationInFrames={cutFrames(cut)}
      fps={FPS}
      compositionWidth={w}
      compositionHeight={h}
      style={{width: '100%', aspectRatio: `${w} / ${h}`, borderRadius: 20, overflow: 'hidden'}}
      controls
      // The video carries no audio; muting up front lets browsers honour autoPlay.
      initiallyMuted
      loop
      autoPlay={!reduceMotion}
      initialFrame={reduceMotion ? posterFrame(cut) : 0}
      clickToPlay
      doubleClickToFullscreen
      allowFullscreen
      // Licensing confirmed for this project (Remotion is free for teams of up to three).
      acknowledgeRemotionLicense
    />
  );
};

const isCut = (v: string | undefined): v is CutId => v === 'full' || v === 'short';
const isFormat = (v: string | undefined): v is FormatId => v === '16x9' || v === '1x1' || v === '9x16';

export const mount = (host: HTMLElement) => {
  const cut = isCut(host.dataset.cut) ? host.dataset.cut : 'full';
  const format = isFormat(host.dataset.format) ? host.dataset.format : 'auto';
  host.setAttribute('role', 'region');
  host.setAttribute('aria-label', `Hydrangea explainer video, ${Math.round(cutFrames(cut) / FPS)} seconds, captioned`);
  createRoot(host).render(<Explainer host={host} cut={cut} format={format} />);
};

const mountAll = () => document.querySelectorAll<HTMLElement>('[data-hydrangea-explainer]').forEach(mount);

if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', mountAll);
else mountAll();
