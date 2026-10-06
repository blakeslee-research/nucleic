import {interpolate, useCurrentFrame, useVideoConfig} from 'remotion';
import {useSceneLength} from '../anim';
import {useLayout} from '../layout';
import {color, font, gradientText} from '../theme';
import type {CaptionCard} from '../timeline';

const FADE = 9;

/** One burned-in line per card, with the card's `em` tail in the site's gradient. */
export const Caption: React.FC<{cards: CaptionCard[]}> = ({cards}) => {
  const frame = useCurrentFrame();
  const {fps} = useVideoConfig();
  const sceneLength = useSceneLength();
  const {caption: box, type} = useLayout();

  return (
    <div style={{position: 'absolute', left: box.x, top: box.y, width: box.w, height: box.h}}>
      {cards.map((card, i) => {
        const start = Math.round(card.at * fps);
        const end = i + 1 < cards.length ? Math.round(cards[i + 1].at * fps) : sceneLength + FADE;
        if (frame < start - 1 || frame > end + FADE) return null;
        // The first card arrives with the scene, so it rises in; later cards swap in place.
        const enter = interpolate(frame, [start + 2, start + FADE + (i === 0 ? 10 : 0)], [0, 1], {
          extrapolateLeft: 'clamp',
          extrapolateRight: 'clamp',
        });
        const exit = interpolate(frame, [end - FADE, end], [1, 0], {extrapolateLeft: 'clamp', extrapolateRight: 'clamp'});
        return (
          <div
            key={i}
            style={{
              position: 'absolute',
              inset: 0,
              display: 'flex',
              alignItems: 'center',
              justifyContent: box.align === 'center' ? 'center' : 'flex-start',
              opacity: Math.min(enter, exit),
              transform: `translateY(${(1 - enter) * 22}px)`,
            }}
          >
            <div
              style={{
                fontFamily: font.sans,
                fontWeight: 600,
                fontSize: type.title,
                lineHeight: 1.08,
                letterSpacing: '-0.03em',
                color: color.ink,
                textAlign: box.align,
                textWrap: 'balance',
              }}
            >
              {card.title ? `${card.title} ` : null}
              {card.em ? (
                <span
                  style={{
                    backgroundImage: gradientText,
                    WebkitBackgroundClip: 'text',
                    backgroundClip: 'text',
                    color: 'transparent',
                    // Keep descenders inside the clipped background.
                    paddingBottom: '0.08em',
                  }}
                >
                  {card.em}
                </span>
              ) : null}
            </div>
          </div>
        );
      })}
    </div>
  );
};
