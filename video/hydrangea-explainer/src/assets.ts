import {staticFile} from 'remotion';

// The renderer serves public/ through staticFile; the web embed bundles its assets itself
// and swaps the resolver before mounting the player (same pattern as fonts.ts).
let resolve = (file: string) => staticFile(file);

export const setAssetResolver = (fn: (file: string) => string) => {
  resolve = fn;
};

export const asset = (file: string) => resolve(file);

/** The Blakeslee Research icon + wordmark, as used in the website footer. */
export const BLAKESLEE_WORDMARK = {file: 'blakeslee-research.svg', aspect: 982 / 392} as const;
