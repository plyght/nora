# Nora launch film: brief

Written with the `screens-to-video` method (StewdioAI/stewdio-skills): one idea, a hook
before any UI, the feature doing its own mechanism with rising pace, one turn, an end
card, and a camera that cuts between macro, close, medium and wide about every two
seconds. Built from the **real app**, not a rebuild: the source is one take of the
native SwiftUI app, recorded from the iOS Simulator.

## The take

`scripts/film.sh <udid> <Nora.app> nora-tour.mp4` (or record the Simulator in Matte)
launches `-NoraDemo YES -NoraIntelligenceDemo YES -NoraFilm YES`, and the app plays this
timeline by itself (`ios/Nora/App/FilmDirector.swift`):

| take time | what happens on screen |
|---|---|
| 0-3s | Today: the three score rings fill, the day's sentence |
| 3.0 / 4.6 / 6.2s | score switches to Sleep, Activity, Readiness: each ring clicks |
| 8.0s | the HRV tile zooms open into its detail view |
| 10.2 / 11.8s | range switches 7 days, then 90 days: the chart redraws |
| 13.6s | detail closes back into the tile |
| 15s | Sleep tab: hypnogram replays left to right |
| 19.5s | Activity tab: movement by hour grows in |
| 23s | Trends |
| 27.5-32s | Live: beat-by-beat heart rate |
| 33-39s | Ask Nora: a question streams its answer |
| 40s+ | the 3D ring in its finish |

CI records the same take on every build (`screenshots` artifact, `film/nora-tour.mp4`).

## Script

```
in matte, new project nora-launch, create a 30s launch film for nora, in dark studio launch film (near-black seamless, one floating graphite phone with a long soft shadow, the app's own colours as the only accents), the ui is the real recording, one-to-one:

1. 0-3s: "your ring, finally yours." blurs into focus word by word like m1, on a2's near-black; "yours." lands in readiness green
2. 3-7s: the phone rises from below like a1 with today already filling its three rings (take 0-3s); macro on the rings as sleep is chosen (take 3.0s)
3. 7-13s: the score clicks sleep -> activity -> readiness, each a macro cut 0.3s before the change (take 3-6.5s); "every score, explained." titles in on the left
4. 13-18s: the hrv tile zooms open (take 8s), the chart redraws 7 days -> 90 days, faster (take 10-12.5s)
5. 18-24s, the turn: the vitals tiles peel off the screen as frosted-glass cards like m3 and float around the phone, the camera pulls back to the whole cloud of them; "nothing leaves your phone." on a3's frosted glass
6. 24-27s: back inside, live heart rate beating (take 27.5-31s); a5's floating chip carries "72 bpm, live"
7. 27-30s: end card like a4, "Nora" with a green dot, mono "for your ring. on iphone."

calm, ease-in-out, the camera never fully stops; 16:9, 1920x1080, 30fps, no music

camera: cut like k1 0-9s
#   t      in     framing  zoom  roll  tilt         looks at
1   0.0    -      wide     1.0   0     flat         hook line (no phone)
2   3.0    push   medium   1.4   -8    lean-right   phone rising, rings
3   4.6    cut    macro    3.4   -18   laid-right   the sleep ring
4   6.4    cut    wide     1.0   2     flat         phone right of centre, title left
5   8.0    push   close    1.9   12    lean-left    the score number
6   9.6    cut    macro    3.0   -22   laid-right   switcher, tracking across
7   11.2   cut    medium   1.6   8     lean-left    what the switch did
8   13.0   cut    macro    3.3   16    laid-left    the hrv tile, on the tap
9   14.6   cut    close    2.1   -10   lean-right   the detail chart redrawing
10  18.0   cut    macro    4.0   0     flat         the tiles, as they lift
11  18.4   glide  wide     0.5   0     flat         pull back over 2.3s to the cloud of cards
12  21.5   cut    medium   1.3   -10   lean-right   drifting across the cards, title on glass
13  24.0   fade   macro    3.3   16    laid-left    the beating heart figure
14  25.6   cut    medium   1.5   -6    lean-right   following the chip out
15  27.0   fade   wide     1.0   0     flat         end card, creeping 1.0 -> 1.04

refs:
- a1 block 52995494: look, the floating phone with the long soft shadow, beats 2-4, taken dark (https://www.are.na/block/52995494, channel mobile-motion-mnpotx847ma)
- a2 block 52995377: palette, the dark variant: near-black seamless, the phone in graphite, beat 1 onward (https://www.are.na/block/52995377, channel mobile-motion-mnpotx847ma)
- a3 block 52995354: material, frosted glass for the turn's cards and the caption pill (https://www.are.na/block/52995354, channel mobile-motion-mnpotx847ma)
- a4 block 52995372: composition, big centred title + one coloured dot, beat 7 (https://www.are.na/block/52995372, channel mobile-motion-mnpotx847ma)
- a5 block 52995477: detail, a label floating free of the ui, beat 6 (https://www.are.na/block/52995477, channel mobile-motion-mnpotx847ma)
- m1 block 52995427: motion, beat 1: per-word blur-to-sharp entrance 0-2.5s, reused for every title (https://www.are.na/block/52995427, channel mobile-motion-mnpotx847ma)
- m2 block 52995472: motion, beat 4: zooming from one item out to the whole collection, subject swapped for the chart's range (https://www.are.na/block/52995472, channel mobile-motion-mnpotx847ma)
- m3 block 52995377: motion, beat 5 (the turn): glass widgets peeling off the phone, subject swapped for nora's vitals tiles (https://www.are.na/block/52995377, channel mobile-motion-mnpotx847ma)
- k1 block 52995376: camera, a new shot every 0.75-1.5s alternating macro / whole / medium, macro laid back 25-35deg, medium rolled 6-8deg, shots creep ~4%/s, 0-9s (https://www.are.na/block/52995376, channel mobile-motion-mnpotx847ma)
- u1 nora-tour.mp4: ui, the native app, one-to-one, take times as above
```

fill-ins:
- the turn is the vitals peeling off as glass cards (privacy: "nothing leaves your phone"); the alternative is the 3D ring growing out of the phone to fill the frame (take 40s+)
- copy is written fresh; "your ring, finally yours." could be "an oura ring, without the cloud." if naming the ring is fine
- no music; the beats sit at 3, 7, 13, 18, 24, 27s for a track to be laid on later

## Building it in Matte

1. Record: Matte → iOS Simulator, start recording, then launch the take (or import `nora-tour.mp4`).
2. Device: iPhone 3D mockup, graphite/black finish; background near-black (#0B0B0C).
3. Director: mark the targets in the shot table (rings, switcher, HRV tile, chart, heart figure) at their take times and let it plan the moves; keep the cut rhythm (a new shot every 1.2-2.5s, macro for every tap, wide at most 40% of the film).
4. Titles: the four lines above, per-word blur-in, Geist or SF Pro, 64px+ at 1080p.
5. Export H.264, 1920x1080, 30fps.
