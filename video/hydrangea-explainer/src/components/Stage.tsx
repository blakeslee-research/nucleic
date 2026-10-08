import {DIAGRAM, useLayout} from '../layout';

/** Places a diagram authored in 640×400 space into the layout's stage box. */
export const Stage: React.FC<{children: React.ReactNode; opacity?: number}> = ({children, opacity = 1}) => {
  const {stage} = useLayout();
  return (
    <svg
      viewBox={`0 0 ${DIAGRAM.w} ${DIAGRAM.h}`}
      width={stage.w}
      height={stage.h}
      style={{position: 'absolute', left: stage.x, top: stage.y, overflow: 'visible', opacity}}
    >
      {children}
    </svg>
  );
};
