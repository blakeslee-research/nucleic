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
| `full` | 81.2 s | "Meet Hydrangea" title → hook → mesh → continuity → agents move without stopping (an agent moves laptop → desktop → server) → runs anywhere, even in the cloud → the cloud grows to a fleet → one VM fails, then a whole region goes dark, and their agents move → record → agents spread evenly, each on the right host (agents balanced across hosts, workspaces placed by fit) → every action traced down to the kernel (a dive into one workspace: one agent action traced through shell, applications and kernel) → free to work, safe by design (the stack's kernel row opens into a gate: a `node` process started by `npm test` writes its test output through it, but its write to a locked deploy file is stopped at the gate) → always running, always in check (the camera pulls back out of the workspace to the live mesh, with agents and a shield on every machine that runs them) → end card |
| `short` | 30 s | title → hook → mesh → record → every action traced → continuity → end card |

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
- **Look:** `src/theme.ts` holds the site tokens, and `src/layout.ts` holds the per-aspect layout. Diagrams are authored once in a 640×400 space and scaled into each layout's stage.

## Score

`npm run score` synthesises each cut's soundtrack (`scripts/score/`, plain TypeScript, no samples) into `public/score/hydrangea-{cut}.flac` (lossless; git-ignored). It is generated from `src/timeline.ts` and from the timing constants each scene exports, so every sound lands on the frame its picture does, and retiming a beat retimes the music.

It is written to sit under narration, so the link to the picture should be felt rather than noticed. The chords carry the story, and individual sounds are quiet hints. Nothing loops or alarms, notes above E5 are progressively quieter, and the master dips 6 dB around 2.8 kHz (where speech is most intelligible) with a gentle cut above 6 kHz. `scripts/score/cues.ts` is the cue sheet:

- each machine keeps one pitch throughout (laptop A, desktop F♯, server D, phone B), so what lands on the server resolves home
- anything that travels (a link drawing, a chat, a moving session, a copy, a workspace request) is a soft tone gliding from its source's pitch to its destination's, panned along its path and as loud as the token is visible
- arrivals are plucks, settled states are bells, and every green tick is the same "ok" bell (the receiving machine's pitch, its fifth faintly above)
- network traffic is a sparse, low murmur: a few of the pulses, about one a second
- the chord changes on the cut: D at the title, B minor as a laptop closes, G for the mesh, E minor as a host fails, a darker C once it drops off, home to D as the server takes over, and A resolving to D on the end card

The mix sits about 18 dB RMS below full scale; lay the VO over it with the ducking command above. The web embed doesn't play the score; the compositions do, through `Cut`'s `score` prop.

## Web embed

`npm run web:build` produces a single self-contained `web/dist/hydrangea-explainer.js` (React, the Remotion player and both fonts inlined; ~245 kB gzipped) and `web/dist/demo.html`.

```html
<div data-hydrangea-explainer data-cut="full" data-format="auto"></div>
<script src="/hydrangea-explainer.js"></script>
```

`data-format="auto"` picks 16:9 at ≥720 px, otherwise 1:1, or 9:16 on tall narrow viewports. The player autoplays muted and loops. Under `prefers-reduced-motion` it waits on the poster frame until the viewer presses play.

Remotion is free for individuals and companies of up to three people; larger organisations need a [company license](https://www.remotion.dev/license).
