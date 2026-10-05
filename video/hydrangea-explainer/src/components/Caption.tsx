import {interpolate, useCurrentFrame, useVideoConfig} from 'remotion';
import {useSceneLength} from '../anim';
import {useLayout} from '../layout';
import {color, font, gradientText} from '../theme';
import type {CaptionCard} from '../timeline';

const FADE = 9;

/** Burned-in caption cards, cross-fading on each card's `at`. */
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
        const enter = interpolate(frame, [start, start + FADE + (i === 0 ? 8 : 0)], [0, 1], {
          extrapolateLeft: 'clamp',
          extrapolateRight: 'clamp',
        });
        const exit = interpolate(frame, [end - FADE, end], [1, 0], {extrapolateLeft: 'clamp', extrapolateRight: 'clamp'});
        const opacity = Math.min(enter, exit);
        const rise = (1 - enter) * 26 - (1 - exit) * 14;
        return (
          <div
            key={i}
            style={{
              position: 'absolute',
              inset: 0,
              display: 'flex',
              flexDirection: 'column',
              justifyContent: 'center',
              alignItems: box.align === 'center' ? 'center' : 'flex-start',
              textAlign: box.align,
              opacity,
              transform: `translateY(${rise}px)`,
            }}
          >
            {card.eyebrow ? (
              <div
                style={{
                  fontFamily: font.mono,
                  fontSize: type.eyebrow,
                  letterSpacing: '0.16em',
                  textTransform: 'uppercase',
                  color: color.accentDeep,
                  marginBottom: type.eyebrow * 0.9,
                }}
              >
                {card.eyebrow}
              </div>
            ) : null}
            <div
              style={{
                fontFamily: font.sans,
                fontWeight: 600,
                fontSize: type.title,
                lineHeight: 1.06,
                letterSpacing: '-0.03em',
                color: color.ink,
                textWrap: 'balance',
              }}
            >
              {card.title}
              {card.em ? (
                <>
                  <br />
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
                </>
              ) : null}
            </div>
            {card.sub ? (
              <div
                style={{
                  fontFamily: font.sans,
                  fontSize: type.sub,
                  lineHeight: 1.45,
                  color: color.inkSoft,
                  marginTop: type.sub * 0.85,
                  maxWidth: '30ch',
                  textWrap: 'balance',
                }}
              >
                {card.sub}
              </div>
            ) : null}
          </div>
        );
      })}
    </div>
  );
};
