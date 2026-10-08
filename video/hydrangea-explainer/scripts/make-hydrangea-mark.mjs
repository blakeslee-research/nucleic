// Writes public/hydrangea-mark.svg: the hydrangea.blakeslee.xyz favicon's flower head (same
// four-petal florets, same light-scheme gradient), without the stem and leaves, and with a
// middle ring added between the inner and outer rings.
//
//   node scripts/make-hydrangea-mark.mjs
import {writeFileSync} from 'node:fs';

const C = 50;
// Favicon floret geometry scaled ×1.25: petal centre offset, and the petal's short/long radii.
const OFFSET = 4.2;
const SHORT = 2.65;
const LONG = 3.5;

// [radius, count, scale, opacity, angle offset°, faces centre] — back rings first so front ones
// overlap them. Florets in the inner rings turn so a petal points at the flower's centre; the
// outer ring and the centre keep the favicon's upright orientation.
const RINGS = [
  [38, 18, 0.85, 0.7, 10, false],
  [26, 12, 0.94, 0.86, 0, true],
  [13.5, 6, 1, 1, 30, true],
  [0, 1, 1.04, 1, 0, false],
];

const r2 = (n) => Math.round(n * 100) / 100;

// Four petals around (x, y), the first pointing along `turn` degrees. Each petal is an ellipse
// whose long axis follows its own direction, rotated about its centre.
const floret = (x, y, s, turn = 0) => {
  const o = OFFSET * s;
  return [0, 90, 180, 270]
    .map((k) => {
      const deg = turn + k;
      const t = (deg * Math.PI) / 180;
      const cx = r2(x + Math.cos(t) * o);
      const cy = r2(y + Math.sin(t) * o);
      return `<ellipse cx="${cx}" cy="${cy}" rx="${r2(LONG * s)}" ry="${r2(SHORT * s)}" transform="rotate(${r2(deg)} ${cx} ${cy})"/>`;
    })
    .join('');
};

const groups = RINGS.map(([radius, count, scale, opacity, offset, facesCentre]) => {
  const florets = Array.from({length: count}, (_, k) => {
    const deg = offset + (360 / count) * k;
    const t = (deg * Math.PI) / 180;
    return floret(C + Math.cos(t) * radius, C + Math.sin(t) * radius, scale, facesCentre ? deg : 0);
  }).join('\n    ');
  return `  <g fill="url(#bloom)"${opacity < 1 ? ` opacity="${opacity}"` : ''}>\n    ${florets}\n  </g>`;
}).join('\n');

const svg = `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 100 100" width="100" height="100" role="img" aria-label="Hydrangea">
  <defs>
    <linearGradient id="bloom" x1="12" y1="10" x2="88" y2="86" gradientUnits="userSpaceOnUse">
      <stop offset="0" stop-color="#4a86d8"/>
      <stop offset=".52" stop-color="#7d59bd"/>
      <stop offset="1" stop-color="#cc5794"/>
    </linearGradient>
  </defs>
${groups}
</svg>
`;

writeFileSync(new URL('../public/hydrangea-mark.svg', import.meta.url), svg);
console.log('wrote public/hydrangea-mark.svg');
