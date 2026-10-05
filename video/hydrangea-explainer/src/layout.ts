import {useVideoConfig} from 'remotion';

export type Orientation = 'landscape' | 'square' | 'portrait';

export type Box = {x: number; y: number; w: number; h: number};

export type Layout = {
  orientation: Orientation;
  width: number;
  height: number;
  /** Where caption cards sit. */
  caption: Box & {align: 'left' | 'center'};
  /** Where the 640×400 diagram is drawn. */
  stage: Box;
  /** Free-form area for HTML content (the payoff tiles), not bound to the diagram's aspect. */
  panel: Box;
  /** Where the small Nucleic | Hydrangea mark sits, or null when there's no room for it. */
  brand: {x: number; y: number; size: number; align: 'left' | 'center'} | null;
  type: {eyebrow: number; title: number; sub: number};
};

/** Every diagram is authored in this coordinate space and scaled into `stage`. */
export const DIAGRAM = {w: 640, h: 400} as const;

const fitDiagram = (cx: number, cy: number, maxW: number, maxH: number): Box => {
  const w = Math.min(maxW, (maxH * DIAGRAM.w) / DIAGRAM.h);
  const h = (w * DIAGRAM.h) / DIAGRAM.w;
  return {x: cx - w / 2, y: cy - h / 2, w, h};
};

export const layoutFor = (width: number, height: number): Layout => {
  const ratio = width / height;
  if (ratio > 1.2) {
    // Split, like the page's .split beats: text left, figure right.
    const stage = fitDiagram(width * 0.7, height * 0.52, width * 0.54, height * 0.74);
    return {
      orientation: 'landscape',
      width,
      height,
      caption: {x: width * 0.07, y: height * 0.2, w: width * 0.38, h: height * 0.64, align: 'left'},
      stage,
      panel: {x: stage.x + stage.w * 0.04, y: height * 0.2, w: stage.w * 0.92, h: height * 0.64},
      brand: {x: width * 0.07, y: height * 0.085, size: 26, align: 'left'},
      type: {eyebrow: 22, title: 72, sub: 30},
    };
  }
  if (ratio < 0.83) {
    // Content stays inside the middle band that vertical-video UI leaves uncovered.
    return {
      orientation: 'portrait',
      width,
      height,
      caption: {x: width * 0.07, y: height * 0.15, w: width * 0.86, h: height * 0.3, align: 'center'},
      stage: fitDiagram(width / 2, height * 0.615, width * 0.96, height * 0.4),
      panel: {x: width * 0.06, y: height * 0.47, w: width * 0.88, h: height * 0.38},
      brand: {x: width / 2, y: height * 0.09, size: 30, align: 'center'},
      type: {eyebrow: 25, title: 84, sub: 35},
    };
  }
  const stage = fitDiagram(width / 2, height * 0.66, width * 0.9, height * 0.54);
  return {
    orientation: 'square',
    width,
    height,
    caption: {x: width * 0.07, y: height * 0.06, w: width * 0.86, h: height * 0.3, align: 'center'},
    stage,
    panel: stage,
    brand: null,
    type: {eyebrow: 19, title: 58, sub: 25},
  };
};

export const useLayout = (): Layout => {
  const {width, height} = useVideoConfig();
  return layoutFor(width, height);
};
