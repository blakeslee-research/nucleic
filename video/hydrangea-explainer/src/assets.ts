import {staticFile} from 'remotion';

// The renderer serves public/ through staticFile; the web embed bundles its assets itself
// and swaps the resolver before mounting the player (same pattern as fonts.ts).
let resolve = (file: string) => staticFile(file);

export const setAssetResolver = (fn: (file: string) => string) => {
  resolve = fn;
};

export const asset = (file: string) => resolve(file);

/** Hydrangea's mark: the hydrangea.blakeslee.xyz favicon, light-scheme colours baked in. */
export const HYDRANGEA_MARK = {file: 'hydrangea-mark.svg'} as const;

