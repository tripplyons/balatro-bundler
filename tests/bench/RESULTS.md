# Web bundle benchmark results

## November 28 startup, rendering, and scoring

Three interleaved pairs compared commit `0021288` with the optimized build on
an Apple M3 Max. Both ran in headless Chromium 156.0.8078.4 with Playwright
1.64.0 and ANGLE Metal at 844×390 CSS pixels, DPR 2. The service worker served
every measured load. All six runs played the same seeded hand and reported
15 chips. These measurements apply to this Mac and browser.

The table gives the median across three loads per build and the sample
standard deviation (SD) across those loads. For a p95 row, each sample is
one load's 95th percentile frame. With this small sample we use twice the
larger of the before and after SDs as a noise threshold.

| Metric | Before | SD | After | SD |
| --- | ---: | ---: | ---: | ---: |
| Navigation to menu buttons (ms) | 20,159.00 | 51.49 | 19,180.10 | 3.32 |
| Game initialization, `love.load` (ms) | 1,739.96 | 31.82 | 800.67 | 6.72 |
| Menu CPU, median (ms) | 2.78 | 0.27 | 2.72 | 0.22 |
| Menu CPU, p95 (ms) | 3.28 | 0.13 | 3.32 | 0.18 |
| Menu interval, median (ms) | 16.67 | 0.01 | 16.66 | 0.00 |
| Menu interval, p95 (ms) | 17.04 | 0.32 | 16.88 | 0.45 |
| Round CPU, median (ms) | 6.45 | 0.28 | 5.60 | 0.10 |
| Round CPU, p95 (ms) | 10.45 | 0.59 | 7.59 | 0.11 |
| Round update, median (ms) | 3.23 | 0.16 | 2.78 | 0.06 |
| Round draw, median (ms) | 3.04 | 0.11 | 2.69 | 0.02 |
| Round interval, median (ms) | 27.51 | 1.84 | 23.88 | 0.61 |
| Round interval, p95 (ms) | 28.87 | 1.90 | 25.26 | 0.47 |
| Round draw calls per frame | 191 | 0 | 98 | 0 |
| Round shader switches per frame | 76 | 0 | 13 | 0 |
| Round canvas switches per frame | 4 | 0 | 2 | 0 |
| Scoring CPU, median (ms) | 6.55 | 0.26 | 5.86 | 0.09 |
| Scoring CPU, p95 (ms) | 23.13 | 0.52 | 9.31 | 0.41 |
| Scoring interval, median (ms) | 22.23 | 0.38 | 21.82 | 0.31 |
| Scoring interval, p95 (ms) | 26.06 | 1.69 | 24.68 | 0.44 |
| Peak Wasm heap (MiB) | 256 | 0 | 256 | 0 |
| Round Lua heap peak (MiB) | 25.30 | 0.76 | 21.48 | 0.09 |
| Round texture memory (MiB) | 79.20 | 0.00 | 64.87 | 0.00 |

Initialization fell by 939 ms (54%). The loader made 44 audio sources
instead of 124, loaded one font instead of nine, and created 135 images
instead of 235 before the menu. Median time inside those calls fell from
724 to 213 ms for audio, 322 to 3 ms for fonts, and 285 to 163 ms for
images. These timings can overlap with other loader work. The benchmark
`game.data` grew by 0.83 MiB (1.2%) with the new shims and stored media
entries. A first network download was outside the measurement window.

Round frames used 93 fewer draw calls and 63 fewer shader switches.
The scoring CPU p95 fell by 13.82 ms (60%). Both the scoring improvement and
the initialization improvement exceeded twice the larger SD. The round
frame interval improved in each pair, but its median difference (3.63 ms)
fell just below the 3.68 ms threshold. The 0.04 ms increase in menu CPU
p95 was also within the measured variation.

### Gameplay checks

All five Lua checks and the build-transform checks passed. The browser
self-test selected the small blind, played five cards, and finished the hand
with 108 chips. All seven scenarios passed in 258 seconds, including all 41
booster packs and the deliberate crash-screen test.

### Reproduce the comparison

Run these commands from the project root with the local game archive in
`dist/`. Each invocation primes the service worker, plays one warm-up from a
new profile, then measures one load. The A/B pair runs three times in order.
Both builds use 1x textures, the same seeded hand, and the normal splash and
menu delays.

```sh
ab=$(mktemp -d)
mkdir "$ab/base"
git archive 0021288 web | tar -x -C "$ab/base"
cfg="BENCH_CFG={settle=2.0,window=10.0,play_window=8.0} require('bench')"
for side in A B; do
  builder=web/build_pwa.py
  if [ "$side" = A ]; then builder="$ab/base/web/build_pwa.py"; fi
  python3 "$builder" --love "$PWD/dist/Balatro-modded.love" --out "$ab/$side" \
    --extra-lua tests/bench/bench.lua --append-main "$cfg"
done
for pair in 1 2 3; do
  for side in A B; do
    uv run --with playwright==1.64.0 python tests/bench/run_bench.py \
      --web "$ab/$side" --runs 1 --gpu metal --json "$ab/$side$pair.json"
  done
done
```

## November 27 baseline and first optimizations

Measured on 2026-11-27 with `tests/bench/run_bench.py`. The second run of the
A/B below repeats the first with per-frame draw statistics added; the code
under test did not change between them.

- A (before): the code installed in `~/Library/Application Support/Balatro/mobile-bundle`
  before this work, built with its own `web/build_pwa.py`.
- B (after): the code later committed as `0021288`.

Both use the same `dist/Balatro-modded.love` (the same mods) and the same
`tests/bench/bench.lua` hook.

All numbers come from headless Chromium 156 (Playwright 1.64.0,
`--use-angle=metal`) on an M3 Max Mac, at 844x390 CSS px with pixel ratio 2
(canvas 1688x780). They do not come from an iPhone. CPU numbers (load time,
`love.load`, Lua frame work, heap size) carry over roughly in proportion; an
iPhone runs the same wasm more slowly. GPU-bound numbers (frame intervals when
the CPU work is below them) depend on the GPU and WebGL implementation, and
can differ a lot in iPhone Safari.

### Commands

```sh
CFG="BENCH_CFG={settle=2.0,window=10.0,play_window=8.0}"
# A: copy the installed code and build it with the bench hook
cp -R "$HOME/Library/Application Support/Balatro/mobile-bundle" /tmp/claude-501/fin-base-src
cd /tmp/claude-501/fin-base-src
python3 web/build_pwa.py --love "$WS/dist/Balatro-modded.love" --out /tmp/claude-501/ivl-A \
  --extra-lua "$WS/tests/bench/bench.lua" --append-main "$CFG require('bench')"

# B: the same from this folder
cd "$WS"
python3 web/build_pwa.py --love dist/Balatro-modded.love --out /tmp/claude-501/ivl-B \
  --extra-lua tests/bench/bench.lua --append-main "$CFG require('bench')"

# Interleaved: A, B, A, B, 3 measured loads each (plus one warm-up load from an
# empty profile per invocation), on a quiet machine
for round in 1 2; do for b in A B; do
  uv run --with playwright==1.64.0 python tests/bench/run_bench.py \
    --web /tmp/claude-501/ivl-$b --runs 3 --port 8811 --label ivl-$b-s$round \
    --json /tmp/claude-501/ivl-bench/$b-s$round.json
done; done
```

`$WS` is this folder. Each invocation starts a new browser with an empty
profile, so B's profile starts at 1x textures and A's at 2x, as a new player's
would.

### Results

Median and standard deviation of 6 loads each.

| Metric | A median | A stdev | B median | B stdev | change |
|---|---|---|---|---|---|
| Load to main menu buttons (ms) | 20841 | 23.1 | 20014 | 42.5 | -4% |
| Load to menu state, splash over (ms) | 16797 | 23.8 | 15974 | 42.9 | -5% |
| love.load (ms) | 2450 | 13.6 | 1657 | 16.3 | -32% |
| Menu frame CPU work, median (ms) | 2.7 | 0.2 | 2.6 | 0.2 | -3% |
| Menu frame CPU work, p95 (ms) | 3.1 | 0.7 | 3.0 | 0.5 | -4% |
| Menu frame interval, median (ms) | 16.7 | 0.0 | 16.7 | 0.0 | +0% |
| Menu frame interval, p95 (ms) | 18.2 | 0.2 | 18.3 | 0.2 | +0% |
| Round frame CPU work, median (ms) | 22.9 | 0.1 | 6.5 | 0.0 | -72% |
| Round frame CPU work, p95 (ms) | 23.3 | 0.1 | 10.9 | 0.4 | -53% |
| Round love.update, median (ms) | 20.5 | 0.0 | 3.4 | 0.0 | -84% |
| Round love.draw, median (ms) | 2.2 | 0.0 | 3.0 | 0.0 | +33% |
| Round frame interval, median (ms) | 23.0 | 0.1 | 27.0 | 0.5 | +17% |
| Round frame interval, p95 (ms) | 23.4 | 0.1 | 28.1 | 0.6 | +20% |
| Round draw calls per frame | 191 | 0 | 191 | 0 | 0% |
| Round shader switches per frame | 76 | 0 | 76 | 0 | 0% |
| Round canvas switches per frame | 4 | 0 | 4 | 0 | 0% |
| Scoring frame CPU work, median (ms) | 21.8 | 0.1 | 6.7 | 0.1 | -69% |
| Scoring frame CPU work, p95 (ms) | 22.9 | 0.1 | 25.1 | 1.2 | +9% |
| Scoring frame interval, median (ms) | 21.9 | 0.1 | 21.7 | 0.2 | -1% |
| Peak wasm heap (MB) | 634 | 0.0 | 256 | 0.0 | -60% |
| Wasm heap at menu (MB) | 634 | 0.0 | 256 | 0.0 | -60% |
| Lua heap max in round (KB) | 79374 | 1717 | 25826 | 217 | -67% |

"Frame CPU work" is the main-thread time inside one game frame. "Frame
interval" is the time between frame starts; love.js runs one frame per
`requestAnimationFrame`, so it cannot go below 16.7 ms. Draw calls and
switches come from `love.graphics.getStats()` after each `love.draw`.

The first A/B run (before the draw statistics were added) gave the same
picture: round interval 22.9 vs 27.0 ms, round CPU work 22.8 vs 6.5 ms, peak
heap 631 vs 256 MB.

### What got better

- Peak wasm heap: 634 to 256 MB. 256 MB is the initial wasm memory, so the
  heap never grows. Causes: `build_pwa.py` no longer copies `game.data` into
  the heap, and new profiles start at 1x textures.
- Round and scoring frame CPU work: about 70% less, from `perf_shims.lua`
  (text object reuse and the unlock check cache).
- `love.load`: 0.8 s shorter, from the 1x textures. Load to the main menu is
  0.8 s shorter; the splash and the fixed menu delay are unchanged.

### What got worse, and why

#### Round frame interval

The round frame interval went from 23.0 to 27.0 ms median (43 to 37 frames
per second in this headless browser). B does not draw more: both builds make
191 draw calls, 76 shader switches and 4 canvas switches per round frame.

The cause is how Chromium schedules frames, not extra work. Each round frame
costs Chromium about 21-22 ms outside the page's main thread (GPU process and
compositor), in A and in B. When the main thread works for a long time per
frame, Chromium overlaps that cost with the next frame, and the interval is
the larger of the two: about 22-23 ms. When the main thread is fast, Chromium
usually waits until the previous frame is drawn before it starts the next
one, so the two costs add up: 6.5 + 21 = 27 ms. This looks like Chromium's
main-thread latency recovery, which assumes that drawing is fast.

Evidence, round window, median of 3 loads each:

| Build | Round interval (ms) | Round CPU work (ms) | love.draw (ms) |
|---|---|---|---|
| A (before) | 23.0 | 22.9 | 2.2 |
| B (final code) | 27.4 | 6.5 | 3.0 |
| B, `string.format` shim off | 26.9 | 6.6 | 3.0 |
| B, `copy_table` shim off | 27.1 | 6.5 | 3.0 |
| B, unlock check cache off | 22.4 | 9.7 | 2.2 |
| B, only text reuse on | 22.5 | 9.9 | 2.2 |
| B + 1.5 ms busy-wait per round frame | 25.7 | 7.5 | 2.8 |
| B + 3.3 ms busy-wait | 22.4 | 8.9 | 2.6 |
| B + 8 ms busy-wait | 22.1 | 13.7 | 2.7 |
| B + 16 ms busy-wait | 21.6 | 21.4 | 2.6 |
| B at pixel ratio 1 (canvas 844x390, 2 loads) | 25.9 | 6.2 | 2.9 |

- Adding CPU work makes B's frames come faster. The switch lies at about
  8-9 ms of main-thread work per frame. Above it, the interval is about
  22 ms whatever the CPU work is.
- Turning off the unlock check cache brings the interval back only because
  the check adds 3.2 ms of Lua per frame and pushes B over the switch point.
  The format and `copy_table` shims do not matter.
- The state can flip within one load: in one B load with the `copy_table`
  shim off, the interval was 27 ms for 150 frames and then 21.6 ms for the
  rest of the window, at 5.7 ms CPU work. Scoring frames in B already run in
  the faster state (21.7 ms at 6.7 ms CPU work).
- In B the next frame starts 20.8 ms after the previous one's main-thread
  work ends; in A it starts 0.1 ms after. Frame starts are spread evenly over
  the 16.7 ms display period in both builds, so this is not vsync phase.
- At a quarter of the pixels (pixel ratio 1) the interval drops only from
  27.4 to 25.9 ms, so the 21 ms cost depends on the number of draw calls and
  state changes, not on fill rate.

So the slower interval cannot be fixed inside `perf_shims.lua` without
spending CPU time for nothing: a busy-wait that pads each frame to about
9 ms would bring the interval to 22.4 ms, but it would burn CPU time and
battery on fast devices and does nothing where frames are already longer.
It was not added. On an iPhone, Safari uses a different frame scheduler, and
the slower CPU makes round frames longer anyway, so this effect is not
expected to carry over. That is an inference; nothing was measured on an
iPhone.

Variant builds: `tests/bench/shims_off.lua` (`SHIMS_OFF={format=true}`,
`copy`, `unlock`, `text`) and `BENCH_CFG.spin_ms` in `tests/bench/bench.lua`.
`run_bench.py --shims-off unlock` and `--spin-ms 8` build the same variants.
The builds measured above were made like this:

```sh
python3 web/build_pwa.py --love dist/Balatro-modded.love --out /tmp/claude-501/ivl-Bnounlock \
  --extra-lua tests/bench/bench.lua --extra-lua tests/bench/shims_off.lua \
  --append-main "SHIMS_OFF={unlock=true} require('shims_off') $CFG require('bench')"
python3 web/build_pwa.py --love dist/Balatro-modded.love --out /tmp/claude-501/ivl-Bspin8 \
  --extra-lua tests/bench/bench.lua \
  --append-main "BENCH_CFG={settle=2.0,window=10.0,play_window=8.0,spin_ms=8} require('bench')"
```

#### Scoring frame CPU work p95

22.9 to 25.1 ms. Per load, B gave 22.5-25.7 ms. These few long frames come
from HandyBalatro's scoring GC budget (the user chose not to change the mod),
so the spread between loads is large. The median scoring work fell 69%.

No other metric got worse beyond noise.
