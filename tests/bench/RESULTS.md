# Web bundle benchmark results

## December 1 settled-major snapshot and glue inlining

A second profiling pass at `4ac6ccf` looked at what `Moveable:move` still does
for nodes that are not moving. Two pieces of that work change nothing:

- A settled major's 18-slot `_ps_m` snapshot already matches its live rect, yet
  the shim wrote all 13 T/VT slots back on every frame. The comparison that
  proves they match runs immediately above the writes. The writes are skipped
  when the comparison passes; `room_w` is still stored, because the parallax
  branch above can change it without touching the rect.
- `Moveable:glue_to_major` is a four-line assignment of the major's transform
  into the glued node, but the shim called it through the class metatable 158
  times per frame. The body is inlined when `glue_to_major` is still the base
  method; an overridden method still goes through the call.

Both are position-identical by construction, not by tolerance: the skipped
writes store values the preceding comparison just proved equal, and the inlined
glue uses the same arithmetic in the same order.

Measurement, paired in one load on 145 settled majors (`mvab` probe, min of
eight blocks of 120 simulated frames each):

| Arm | ms per frame |
| --- | --- |
| resnapshot every frame (`4ac6ccf`) | 0.1876 |
| skip identical writes | 0.1656 |

The glue microbench in the same load put the call at 0.373 us and the inlined
body at 0.269 us, 0.016 ms over 158 calls. Together 0.038 ms, about 0.8% of the
4.890 ms round frame. That is below the 0.3 ms cross-load noise, so the figures
above are the evidence; a cross-load comparison cannot show this.

`perf_shims_check.lua` diffs the shim's transform snapshots against the
unshimmed class over a scripted move sequence and still reports
`stationary skips=57/60`, so the skip path is entered as before. The seven
scenario suite runs pass.

### Rejected on measurement

- Inlining `Moveable:lr_clamp` into `move`: it ran 0 times in 60 settled
  frames. No node in a round has `alignment.lr_clamp`. Dead code either way.
- A longer lifetime for `SMODS.enh_cache`: `compute_enhancements` runs one full
  `SMODS.calculate_context` per uncached card per frame (8 calls and about
  0.29 ms), all for distinct cards, and the only clear site is
  `game.lua:2591`, once per `Game:update`. The set it builds depends on live
  joker state, so keeping it longer would change what a card scores.
- Batching `Particles:draw`: 0.148 ms per frame for three systems holding 67
  particles. Not worth the visual risk.
- The `check_for_unlock` cache already collapses 441 calls into 23 real runs
  over 60 frames.

## December 1 round-frame draw dispatch and a post-load metatable

This pass profiled round frames at `e7aa983` and removed two per-frame costs
that the profile supported: the SMODS `Card:draw` DrawStep condition calls, and
the `Game` class metatable proxy that `load_shims.lua` left installed for the
rest of the session. Round frame CPU work fell 0.245 ms, from 5.135 to 4.890 ms
at the median of six loads each, alternated in one browser (a paired in-load
measurement puts the draw part alone at 0.185 ms).

### Where the round frame went

`--hotspots` on HEAD, 120 round frames, 32 cards drawn per frame (median per
frame; call counts are per frame):

| Function | ms | calls |
| --- | --- | --- |
| `Game:update` | 2.464 | 1 |
| `love.update` | 2.537 | 1 |
| `love.draw` | 2.370 | 1 |
| `CardArea:draw` | 1.060 | 7 |
| `Card:draw` | 1.054 | 32 |
| `Moveable:move` | 0.938 | 514 |
| `nuGC` | 0.342 | 1 |
| `SMODS.calculate_context` | 0.301 | 9.8 |
| `CardArea:handle_card_limit` | 0.167 | 7 |
| `check_for_unlock` | 0.153 | 1 |
| `eval_card` | 0.133 | 78.7 |
| `Card:update` | 0.101 | 53 |
| `Card:get_id` | 0.100 | 13.3 |

`Card:draw` is SMODS' loop over `SMODS.DrawStep.obj_buffer` (28 steps with the
current mod set). It called `DrawStep:check_conditions`, a Lua method, once per
step per card: 896 calls and returns per frame, of which 11 steps per card had
no conditions to check and 17 had only the built-in `facing`, `vortex` and
`front_hidden` keys.

The `Game` proxy came from `load_shims.lua` section 4. It exists to catch
SMODS' wrap of `Game.set_render_settings` while the mods load, but it stayed on
the class afterwards, so every lookup of a name `Game` does not define went
through a Lua `__index` function. A counting proxy over 60 round frames saw 385
such lookups per frame, and a microbenchmark in the same load put a miss
through the proxy at 0.091 us against 0.026 us with the plain `Object`
metatable: 0.025 ms per frame.

### Changes

- `web/runtime/perf_shims.lua`: `Card:draw` now runs a per-layer plan built
  once from `obj_buffer`. Steps without conditions run when their layer
  matches; steps whose conditions are the three built-in keys compare them
  inline; anything else (mod conditions, an overridden `check_conditions` or
  `check_individual_condition`, or an unknown key appearing at runtime) calls
  the original method. A step added after install is picked up when the
  registered step count changes. `perf_shims_check.lua` compares the whole
  sequence of step funcs, arguments included, against smods' loop.
- `web/runtime/load_shims.lua`: the proxy now stores the final
  `set_render_settings` wrapper as a plain field and restores the original
  metatable when the game's `love.load` returns. Lazy atlas loading, which the
  wrapper drives, is unchanged; `load_shims_check.lua` asserts the proxy is
  installed during `love.load` and gone after it.

### Measurement

Load-to-load noise in this browser is about 0.3 ms per round frame at the
median, which is larger than either change, so the primary evidence is a paired
measurement: `tests/bench/abfunc.lua` runs both implementations on alternating
frames of the same load.

Paired in-load, one load, 60 frame pairs, 32 `Card:draw` calls per frame:

| Variant | mean ms/frame | median ms/frame |
| --- | --- | --- |
| smods `Card:draw` | 1.108 | 1.120 |
| `DrawStep` plan | 0.924 | 0.935 |
| delta | -0.185 | -0.185 |

A second load with the same probe gave -0.180 ms mean (-16.5%). The per-call
clock reads inflate both variants equally (the hotspot run reports 1.054 ms
without them); the delta is what the change is worth.

Cross-load check, two builds (HEAD and the change), fast-start, 1.5 s sampling
windows, six loads each alternated in one browser:

| Metric | HEAD | change | delta |
| --- | --- | --- | --- |
| Round frame CPU work, median (ms) | 5.135 | 4.890 | -0.245 (-4.8%) |
| Round frame CPU work, p95 (ms) | 7.285 | 6.950 | -0.335 |
| Round `love.draw`, median (ms) | 2.480 | 2.330 | -0.150 |
| Round `love.update`, median (ms) | 2.380 | 2.310 | -0.070 |
| Round frame interval, median (ms) | 23.560 | 23.695 | +0.135 |
| Round load-to-load stdev (ms) | 0.251 | 0.125 | |

The draw delta matches the paired measurement; the `love.update` delta is the
metatable change plus noise. The frame interval did not move, which is expected
while the frame stays GPU- and compositor-bound (see the November 27 notes).

### Checks

`luajit tests/bench/perf_shims_check.lua` and
`luajit tests/bench/load_shims_check.lua` pass. The seven-scenario browser
suite (`uv run --python 3.12 tests/scenario/run.py`) passed 7 of 7 in 260 s on
the change, and round loads still report a 256 MB peak wasm heap.

### What is left

- `Moveable:move`: 514 calls per frame. The existing shim already skips
  settled nodes; what remains is the per-object bookkeeping (frame stamps,
  alignment, an 18-slot change check) on card sprites whose major did not move.
- `nuGC`: 0.342 ms is the collector's own 0.3 ms budget. Lowering it defers
  the work; the wasm heap already sits at its 256 MB ceiling, so this needs a
  real allocation reduction first, not a smaller budget.
- `SMODS.calculate_context`: 9.8 calls per frame at about 30 us. Each is a
  cache miss: `Game:update` clears the enhancement cache every frame, and
  queries for about ten cards per frame recompute.
- Draw work outside `CardArea`: about 1.3 ms of `love.draw` is not in any
  wrapped function. It is immediate-mode UI plus the cost of each
  `love.graphics` call crossing into JavaScript.
- Startup: `love.load` is about 0.7-0.9 s. The 18 s that follows is the
  scripted splash and the fixed menu waits, which `tests/fast_start.lua` skips
  for tests.

### Reproduce

```sh
# Profile (unchanged options from earlier sections)
uv run --with playwright==1.64.0 python tests/bench/run_bench.py --runs 1 --hotspots

# Paired in-load card_draw A/B (one load, about 35 s with fast start)
python3 web/build_pwa.py --love dist/Balatro-modded.love --out /tmp/ab \
  --extra-lua tests/fast_start.lua --extra-lua tests/bench/bench.lua \
  --extra-lua tests/bench/abfunc.lua \
  --append-main "require('fast_start') ABFUNC_CFG={} require('abfunc') BENCH_CFG={settle=0.3,window=4.0,play_window=0.4} require('bench')"
uv run --with playwright==1.64.0 python tests/bench/run_bench.py --web /tmp/ab --runs 1

# The shim checks
luajit tests/bench/perf_shims_check.lua && luajit tests/bench/load_shims_check.lua
```

## November 29 vanilla atlas startup reuse

Reusing the decoded pixels for 17 vanilla atlases cut mean `love.load` from
786.28 ms at `44ee05a` to 723.82 ms with the atlas patch. The mean savings of
62.46 ms (7.94%) exceeded the 32.43 ms variation threshold. Both startup
passes still construct their own LÖVE Images. The cache shares only the
matching decoded PNG data between the first render settings pass and the
Steamodded vanilla atlas reset.

### Baseline profile

A separate warmed `44ee05a` run took 19,225.2 ms from navigation to menu
buttons. The service worker supplied `game.data` in 37 ms. The archive
dependency completed at 70.75 ms, the first Lua print came at 147.26 ms, and
`main.lua` ended at 295.63 ms. `love.load` took 806.51 ms. The scripted
splash took another 14,072.39 ms from load end to menu state, and the menu
buttons followed 4,050.4 ms later. Those waits dominate the warmed startup.
On a first visit, the build also has to fetch the roughly 72 MB archive.
ZIP inspection puts about 97% of its bytes in fonts and media. The request
starts after Wasm initialization and startup save sync. The warmed timings
measure the service worker's local response.

The stock benchmark used `boot_timer` marks and inclusive loader timers.
The largest boot phases were Steamodded atlas injection (281 ms), core
shaders (154 ms), mod loading (108 ms), and localization (100 ms).
A separate instrumented run wrapped the image, shader, and sound APIs with
`love.timer.getTime`, recorded paths, and grouped calls by `love.load` or
splash. During `love.load`, 132 `newImageData` calls took 298.73 ms, 23
`newShader` calls took 191.73 ms, and 135 `newImage` calls took 167.16 ms.
These scopes overlap. The second pass over the same 17 vanilla PNGs used
69.83 ms in `newImage`, including 64.80 ms in PNG decodes. The equivalent
warm-up decode sum was 64.92 ms. The second vanilla `Jokers.png` decode
alone used 21.32 ms. The splash created 36 sound sources in 181.44 ms,
including 151.49 ms in nested `newSoundData` calls. It recreated
`whoosh1.ogg` 31 times for 62.38 ms. That work falls within the scripted
splash window.

In the stock run, steady round frames took 5.40 ms of game CPU work and
23.42 ms between frame starts at the median. LÖVE reported 98 draw calls and
335 automatically batched draws per round frame. Scoring CPU work was 8.97 ms
at p95. The JavaScript gap from callback return to the next animation frame
had a 17.78 ms median in the round. Round Lua heap peaked at 21.41 MiB,
texture memory was 64.87 MiB by LÖVE's estimate, and Wasm capacity was
256 MiB.

The attribution run timed existing `Game:update` checkpoints and wrapped
selected update and draw functions. The round movement loop took 1.47 ms at
the median. The moveable update loop took 0.56 ms at the median overall and
3.83 ms in the 22 highest-CPU round frames. `CardArea:draw` and `UIBox:draw`
had inclusive medians of 1.16 and 1.06 ms. During scoring,
`EventManager:update` and `nuGC` reached 1.94 and 1.64 ms at p95.

A Chromium DevTools Protocol trace captured `gpu`, `viz`, `cc`, `benchmark`,
and `blink.user_timing` events. The bounded buffer lost its startup marker.
The three game frame windows survived and were aligned against independent
JavaScript animation-frame timestamps with 0.013 ms p95 alignment error.
GPU-process `WebGL` spans, substantially overlapping
`CommandBufferStub::OnAsyncFlush`, averaged 7.65, 23.48, and 20.70 ms of
elapsed time per menu, round, and scoring frame. The same spans used 0.74,
1.74, and 1.59 ms of GPU-process thread CPU time per frame. Viz
`Display::DrawAndSwap` took about 0.06 ms per frame. The WebGL spans include
off-CPU time and leave GPU hardware execution, driver waits, and scheduling
unresolved. For frame-time work, these timings give a place to check whether
compatible card and UI draws can issue fewer WebGL submissions.

### Matched 1x results

The comparison used a MacBook Pro with an Apple M3 Max (12 performance and
4 efficiency CPU cores, 64 GiB RAM) on macOS 27.2.1 (26B131). It ran
Playwright 1.64.0 and headless Chromium 156.0.8078.4 with
`--use-angle=metal`, which reported the Apple M3 Max ANGLE Metal renderer.
The executable was
`~/Library/Caches/ms-playwright/chromium_headless_shell-1248/chrome-headless-shell-mac-arm64/chrome-headless-shell`.
The viewport was 844×390 CSS pixels at DPR 2, for a 1688×780 canvas. The
game used 1x atlases on the bundled love.js compat runtime (LÖVE 11.5, PUC
Lua 5.1).

Both builds used the same local `dist/Balatro-modded.love` and byte-identical
`main.lua` and `bench.lua`. The input archive SHA-256 was
`d495499fe23bd6637614d939198de07019a1ed41d46dbda0ea23e807829bd60c`.
The only changed archive entries were the two marked startup call sites in
`game.lua` and the direct and baked Steamodded sources, plus the load shim.
Each invocation started a new browser context, primed the service worker,
cleared saves for one full warm-up, and then measured one load in the same
context. The startup delays were enabled. The game settled for 2 s before
each 10 s menu and round sample, then played the first five cards of the
small blind hand and sampled scoring for 8 s. The six measured loads and
the six warm-ups each completed with seed `BENCH1`, **15 chips**, a
service-worker cache hit for `game.data`, and zero page errors.

The columns follow execution order. SD is the sample standard deviation
across three loads for each build. Each frame metric summarizes one sample
window per load.

| Metric | A1 | B1 | A2 | B2 | A3 | B3 | A mean ± SD | B mean ± SD |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `love.load` (ms) | 801.60 | 742.30 | 781.58 | 711.97 | 775.67 | 717.20 | 786.28 ± 13.59 | 723.82 ± 16.21 |
| Navigation to menu buttons (ms) | 19,177.50 | 19,146.90 | 19,209.90 | 19,098.20 | 19,164.50 | 19,162.50 | 19,183.97 ± 23.38 | 19,135.87 ± 33.54 |
| `newImageData` time before menu (ms) | 302.90 | 235.50 | 294.60 | 225.90 | 290.20 | 227.90 | 295.90 ± 6.45 | 229.77 ± 5.06 |
| Round CPU work, median (ms) | 5.64 | 5.67 | 5.63 | 5.61 | 5.68 | 5.55 | 5.65 ± 0.03 | 5.61 ± 0.06 |
| Round frame interval, median (ms) | 24.49 | 24.31 | 24.47 | 24.37 | 24.28 | 24.23 | 24.41 ± 0.12 | 24.30 ± 0.07 |
| Scoring CPU work, p95 (ms) | 9.41 | 10.32 | 9.26 | 9.44 | 9.67 | 10.05 | 9.45 ± 0.21 | 9.94 ± 0.45 |

The three `love.load` savings were 59.30, 69.61, and 58.47 ms, with a paired
sample SD of 6.21 ms. The threshold is twice the larger of the two builds'
sample SDs. `newImageData` calls fell from 132 to 115 in every measured and
warm-up load. The navigation-to-buttons difference was 48.10 ms against
its 67.09 ms threshold. The round and scoring timing changes in the table
were also within measured variation. The median round draw count was 98 in every
load.

### Memory and archive cost

The patch added 1,196 bytes of compressed Lua to `game.data`
(72,348,745 to 72,349,941 bytes). Wasm linear-memory capacity at the menu
and its high-water capacity were both 256 MiB in every measured load.
LÖVE's texture estimate at the menu and during the round was 64.87 MiB
in both builds. The Lua heap at `love.load` end grew from 22.12 to 22.40 MiB
(values within 0.01 MiB per build). Lua heap at the menu moved from
14.98 ± 0.01 to 15.10 ± 0.06 MiB, and round peak from 21.58 ± 0.10 to
21.72 ± 0.11 MiB. The latter movements were within the measured spread.

The 17 RGBA8 images contain 15.48 MiB of decoded pixels at 1x and 61.93 MiB
at 2x. The cache holds references to already decoded pixels, which may
extend their residency. It drops a reference on reuse and clears any
remainder at reset or `love.load` exit. Lua heap size, Wasm capacity, and
LÖVE's texture estimate measure different parts of memory use. The runs did
not measure the transient peak of live native ImageData or browser and
driver memory.

### Gameplay checks

The five LuaJIT checks and the build-transform check ran against the
integrated patch. Four Lua checks and the build-transform check exited 0
on the first pass. The performance shim check initially exited 1 on
`copy_table sample 8 key order`, then exited 0 in all 12 repeat runs. The
same check failed once in 12 runs on the untouched `44ee05a` source. A
temporary probe comparing two calls to the original `copy_table` also
failed the same order assertion once in 12 runs. The test and the two
runtime files it loads are byte-identical across builds.

The Chromium self-test with ANGLE Metal selected the small blind and
resolved five cards for **108 chips** with seed `BAKETEST`. It exited 0
with no page errors.

The seven-scenario suite exited 0 after 259 s with SwiftShader at 1280×720
CSS pixels, DPR 1, the test-only fast start, and game speed 4. The verdicts
below use the runner's elapsed times. The self-test and suite used separate
loopback servers and separate builds.

| Scenario | Verdict | Time (s) | Observed result |
| --- | --- | ---: | --- |
| `menus` | PASS | 9.6 | Options and Settings, 15 collection pages, the second joker page, and all five mod pages. |
| `packs` | PASS | 156.7 | Opened and picked a card from all 41 packs across seven kinds. |
| `shop` | PASS | 21.2 | Played two ordinary hands, forced a win, cashed out, bought a joker and pack, picked a card, rerolled, sold a joker, and opened the in-run menus. |
| `consumables` | PASS | 23.5 | Used all seven required base-game consumables and cashed out. The optional Paperback Page of Wands was unusable in this run and the driver skipped it. |
| `boss` | PASS | 20.2 | Skipped two blinds, applied their tags, played a hand against The Coda, forced a win, and reached ante 2. |
| `gameover` | PASS | 6.8 | Lost the last hand against the test blind and reached the game-over overlay. |
| `crash` | PASS | 1.8 | Captured the deliberate Lua crash screen and expected error text with zero page errors. |

A separate 2x smoke ran one fresh-profile load per build with ANGLE Metal,
844×390 CSS pixels, DPR 2, and the real splash and menu delays. A temporary
Lua hook set `G.SETTINGS.GRAPHICS.texture_scaling = 2` before `love.load`
and counted the 17 named vanilla paths through `love.image.newImageData`
during the load. The baseline decoded each path twice (34 total). The
atlas patch decoded each once (17 total). Both reached the main menu at
2x with the same LÖVE texture estimate of 243,661,034 bytes (232.37 MiB)
and exited 0 with no page errors. This smoke covered startup to menu.
The Lua checks covered graphics scale changes and reinjection. The 2x
smoke supplied no saved-setting reload, gameplay, or peak native-memory
measurement.

### Reproduce the comparison and checks

From the checkout with the atlas patch, set `love_file` to your absolute path
to the same local archive. The commands create their own build folders,
cache, and logs. They need Python 3, uv, LuaJIT, Node.js, and the Chromium
headless shell for Playwright 1.64.0. If the browser is missing, install it
with `uv run --with playwright==1.64.0 playwright install chromium-headless-shell`.
On macOS, run Chromium from a shell that allows Mach service registration.
Run the browser commands serially on an otherwise idle host.

```sh
set -eu
repo=$PWD
love_file=/Users/tripp/projects/balatro-bundler/dist/Balatro-modded.love
work=$(mktemp -d)
export UV_CACHE_DIR="$work/uv-cache"
export PYTHONDONTWRITEBYTECODE=1
printf 'Results directory %s\n' "$work"
shasum -a 256 "$love_file"

mkdir "$work/base-src"
git archive 44ee05a web tests/bench/bench.lua | tar -x -C "$work/base-src"
hook="$repo/tests/bench/bench.lua"
cmp "$work/base-src/tests/bench/bench.lua" "$hook"
cfg="BENCH_CFG={settle=2.0,window=10.0,play_window=8.0} require('bench')"
python3 "$work/base-src/web/build_pwa.py" --love "$love_file" --out "$work/A" \
  --extra-lua "$hook" --append-main "$cfg" > "$work/A-build.log" 2>&1
python3 web/build_pwa.py --love "$love_file" --out "$work/B" \
  --extra-lua "$hook" --append-main "$cfg" > "$work/B-build.log" 2>&1

# For a separate stock baseline profile, run the same benchmark against A.
# The extra path timers and Chromium trace described above were a separate load.
for pair in 1 2 3; do
  for side in A B; do
    label="$side$pair"
    uv run --with playwright==1.64.0 python tests/bench/run_bench.py \
      --web "$work/$side" --runs 1 --port 8796 --gpu metal --viewport 844x390 \
      --dpr 2 --label "$label" --json "$work/$label.json" > "$work/$label.log" 2>&1
  done
done

python3 - "$work" <<'PY'
import json
import statistics
import sys
from pathlib import Path

folder = Path(sys.argv[1])
values = {"A": [], "B": []}
environment = None
for pair in range(1, 4):
    for side in values:
        label = f"{side}{pair}"
        report = json.loads((folder / f"{label}.json").read_text())
        measured, = report["runs"]
        environment = environment or report["env"]
        assert report["env"] == environment, label
        assert not report["errors"], label
        for load in (report["warmup"], measured):
            result = load["result"]
            assert (result["cfg"]["seed"], result["chips"], result["status"]) == ("BENCH1", "15", "ok"), label
            assert load["res"]["game.data"]["sw"] and not load["errors"], label
        marks = measured["result"]["marks"]
        values[side].append(round(marks["load_end"] - marks["run_called"], 2))
values["A−B"] = [round(a - b, 2) for a, b in zip(values["A"], values["B"])]
for label, samples in values.items():
    print(label, samples, "mean", round(statistics.mean(samples), 2),
          "sample SD", round(statistics.stdev(samples), 2))
PY
```

Run the checks from the same shell. The Chromium self-test and suite
each build a separate test copy and serve it on loopback. Their logs,
including the deliberate crash screen and scenario report, go under
`$work`.

```sh
luajit tests/bit_check.lua web/runtime/compat51.lua
luajit tests/coop_check.lua
luajit tests/bench/perf_shims_check.lua
luajit tests/bench/load_shims_check.lua
luajit tests/bench/render_shims_check.lua
python3 tests/bench/build_transforms_check.py "$love_file"

uv run --with playwright==1.64.0 python tests/bench/selftest_web.py \
  --build --love "$love_file" --out "$work/selftest-web" --port 8792 \
  > "$work/selftest.log" 2>&1
uv run --python 3.12 tests/scenario/run.py --love "$love_file" \
  --build-dir "$work/scenario-web" --out "$work/scenario-report" --port 8801 \
  > "$work/scenarios.log" 2>&1
```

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
