import {useEffect, useState} from 'react';
import {continueRender, delayRender, staticFile} from 'remotion';

// The renderer serves public/ through staticFile; the web embed bundles the files itself
// and swaps the resolver before mounting the player.
let resolve = (file: string) => staticFile(`fonts/${file}`);

export const setFontResolver = (fn: (file: string) => string) => {
  resolve = fn;
};

let loading: Promise<void> | null = null;

const ensureFonts = () =>
  (loading ??= Promise.all(
    [
      new FontFace('Hanken Grotesk', `url(${resolve('hanken-grotesk.woff2')}) format('woff2')`, {weight: '400 700'}),
      new FontFace('Spline Sans Mono', `url(${resolve('spline-sans-mono.woff2')}) format('woff2')`, {weight: '400 500'}),
    ].map(async (face) => {
      document.fonts.add(await face.load());
    }),
  ).then(() => undefined));

/** Holds the frame until both brand fonts are ready, so no frame renders in a fallback face. */
export const useBrandFonts = () => {
  const [handle] = useState(() => delayRender('Loading brand fonts'));
  useEffect(() => {
    ensureFonts()
      .catch((err) => console.error('Brand fonts failed to load', err))
      .finally(() => continueRender(handle));
  }, [handle]);
};
