# Hydrangea explainer

Infographic explainer videos for Hydrangea, built with [Remotion](https://www.remotion.dev) (React + TypeScript), in the visual language of `website/technologies/hydrangea.html`.

It is pitched at both individuals and organisations: data stays on hardware the owner controls, keys never leave the owner's devices, work survives a machine failing, and agents run on self-hosted servers.

Copy rules:
- one short line per scene
- a neutral voice, with no "you/your"
- nothing that assumes a single laptop or a company
- no internal terms such as shards, manifests or lanes
- Hydrangea is one thing, never "three layers" or a merger

| Cut | Length | Story |
|---|---|---|
| `full` | 66.6 s | "Meet Hydrangea" title → hook → mesh → continuity → your infrastructure (agent handoff) → runs anywhere, even in the cloud → the cloud grows to a fleet → a data center goes dark and its agents move → record → sandboxed, balanced, placed where it fits (agents balanced across hosts, workspaces placed by fit) → seen at every layer (a dive into one workspace: one agent action traced through shell, applications and kernel) → end card |
| `short` | 30 s | title → hook → mesh → record → seen at every layer → continuity → end card |

Branding is Hydrangea's throughout: its mark (`public/hydrangea-mark.svg`: the flower head of the hydrangea.blakeslee.xyz favicon in its light-scheme colours, without the stem and with an extra ring; regenerate with `node scripts/make-hydrangea-mark.mjs`) and wordmark appear on the "Meet Hydrangea" title card, as a corner watermark with a "Blakeslee Research" byline from the second beat on, and on the end card above the Blakeslee Research wordmark (`public/blakeslee-research.svg`, copied from `website/` and recoloured to the corner byline's gray, `color.inkFaint` `#8b8590`). Nucleic is not mentioned anywhere in the video.

Each cut renders at 16:9 (1920×1080), 1:1 (1080×1080) and 9:16 (1080×1920). Captions are burned in, so the videos work muted.

## Commands

```sh
npm install
npx remotion browser ensure     # once: fetches Chrome headless shell
npm run score                    # the soundtrack → public/score/ (studio and render run it first)
npm run studio                   # live preview / scrub every composition
npm run render                   # all six MP4s + posters + .srt → out/
npm run render -- --only Short-9x16
npm run render -- --stills [--at 0.5]   # review PNGs per scene, no video
npm run srt                      # captions + script/VO.md only
npm run web:build                # web embed → web/dist/
```

Rendering writes every frame to the temp dir first (about 0.5 GB for the full cut at 1080p). If renders die partway through with `Page crashed!`, `target-closed` or "Chrome ran out of memory or disk space", check free disk space. Point the temp dir somewhere roomy with `TMPDIR=$PWD/out/.tmp npm run render`.

## Outputs (`out/`, git-ignored)

- `hydrangea-{full,short}-{16x9,1x1,9x16}.mp4`: H.264, CRF 18, 30 fps, with the generated score as 48 kHz stereo AAC
- `hydrangea-…-poster.jpg`: poster frame (the mesh, fully drawn)
- `hydrangea-{full,short}.srt`: the burned-in captions as sidecar subtitles

## Editing

- **Copy, timing and VO** all live in `src/timeline.ts`. Scenes time their animation as fractions of their own length, so changing a beat's `seconds` retimes it cleanly. Caption cards switch at their `at` offsets.
- **`script/VO.md`** is generated from the timeline. It flags any narration line that won't fit its scene at 150 wpm. To lay in recorded VO, set each beat's `seconds` to the recorded section length, re-render (the score follows), and mix the VO over the score, ducking it under the voice:

  ```sh
  ffmpeg -i video.mp4 -i vo.wav -filter_complex \
    "[1:a]asplit[vo][key];[0:a][key]sidechaincompress=threshold=0.03:ratio=5:attack=30:release=500[bed];[bed][vo]amix=inputs=2:duration=first:normalize=0[a]" \
    -map 0:v -map "[a]" -c:v copy -c:a aac out.mp4
  ```

## Score

`npm run score` synthesises each cut's soundtrack (`scripts/score/`, plain TypeScript, no samples) into `public/score/hydrangea-{cut}.wav` (git-ignored). It is generated from `src/timeline.ts` and from the timing constants each scene exports, so every sound lands on the frame its picture does, and retiming a beat retimes the music. `scripts/score/cues.ts` is the cue sheet:

- each machine keeps one pitch throughout (laptop A, desktop F♯, server D, phone B), so what lands on the server resolves home
- anything that travels (a link drawing, a heartbeat, a chat, a moving session, a workspace request) is a tone gliding from its source's pitch to its destination's, panned along its path and as loud as the token is visible
- arrivals are plucks, settled states are bells, and every green tick is the same "ok" chime (the receiving machine's pitch plus its fifth)
- traffic pulses sound as each dot crosses its link's padlock
- the chord changes on the cut: D at the title, B minor as a laptop closes, G for the mesh, E minor into C as a host fails, home to D as the server takes over, and A resolving to D on the end card

The mix sits about 18 dB RMS below full scale, so a VO laid over it needs only light ducking. The web embed doesn't play the score; the compositions do, through `Cut`'s `score` prop.
- **Look:** `src/theme.ts` holds the site tokens, and `src/layout.ts` holds the per-aspect layout. Diagrams are authored once in a 640×400 space and scaled into each layout's stage.

## Web embed

`npm run web:build` produces a single self-contained `web/dist/hydrangea-explainer.js` (React, the Remotion player and both fonts inlined; ~245 kB gzipped) and `web/dist/demo.html`.

```html
<div data-hydrangea-explainer data-cut="full" data-format="auto"></div>
<script src="/hydrangea-explainer.js"></script>
```

`data-format="auto"` picks 16:9 at ≥720 px, otherwise 1:1, or 9:16 on tall narrow viewports. The player autoplays muted and loops. Under `prefers-reduced-motion` it waits on the poster frame until the viewer presses play.

Remotion is free for individuals and companies of up to three people; larger organisations need a [company license](https://www.remotion.dev/license).
