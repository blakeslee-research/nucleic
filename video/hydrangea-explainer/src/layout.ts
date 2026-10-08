import {useVideoConfig} from 'remotion';

export type Orientation = 'landscape' | 'square' | 'portrait';

export type Box = {x: number; y: number; w: number; h: number};

export type Layout = {
  orientation: Orientation;
  width: number;
  height: number;
  /** Where the scene's one line sits. */
  caption: Box & {align: 'left' | 'center'};
  /** Where the 640×400 diagram is drawn. */
  stage: Box;
  /** Where the small Hydrangea watermark sits, or null when there's no room for it. */
  brand: {x: number; y: number; size: number; align: 'left' | 'center'} | null;
  type: {title: number};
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
    // One line across the top, the figure large beneath it.
    return {
      orientation: 'landscape',
      width,
      height,
      caption: {x: width * 0.06, y: height * 0.12, w: width * 0.88, h: height * 0.16, align: 'center'},
      stage: fitDiagram(width / 2, height * 0.62, width * 0.9, height * 0.64),
      brand: {x: width * 0.045, y: height * 0.07, size: 30, align: 'left'},
      type: {title: 76},
    };
  }
  if (ratio < 0.83) {
    // Content stays inside the middle band that vertical-video UI leaves uncovered.
    return {
      orientation: 'portrait',
      width,
      height,
      caption: {x: width * 0.08, y: height * 0.17, w: width * 0.84, h: height * 0.2, align: 'center'},
      stage: fitDiagram(width / 2, height * 0.56, width * 0.98, height * 0.4),
      brand: {x: width / 2, y: height * 0.09, size: 30, align: 'center'},
      type: {title: 88},
    };
  }
  return {
    orientation: 'square',
    width,
    height,
    caption: {x: width * 0.07, y: height * 0.05, w: width * 0.86, h: height * 0.22, align: 'center'},
    stage: fitDiagram(width / 2, height * 0.62, width * 0.96, height * 0.66),
    brand: {x: width / 2, y: height * 0.955, size: 22, align: 'center'},
    type: {title: 64},
  };
};

export const useLayout = (): Layout => {
  const {width, height} = useVideoConfig();
  return layoutFor(width, height);
};
