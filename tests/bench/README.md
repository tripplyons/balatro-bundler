# Web build benchmark

`run_bench.py` measures the love.js web build in headless Chromium through
Playwright. It reports load time to the main menu, frame times on the menu and
during a round, and the peak wasm heap.

## Run it

```sh
uv run --with playwright python tests/bench/run_bench.py --runs 3 --label baseline
```

This builds a test copy from `dist/Balatro-modded.love` with the current
`web/` code into `/tmp/claude-501/bench-build`, serves it on the first free
port in 8791-8799, and runs the loads. It prints a markdown table and writes
the raw data to `<build>/bench-results.json` (or `--json FILE`). One load takes
about 65 s, plus one warm-up load.

To compare two builds, run each with the same options, one after the other,
and compare the median columns. Treat a difference smaller than about two
stdevs as noise. A busy Mac makes single loads slow: in the baseline, one of
five loads had a 2.5x slower round.

Useful options:

| Option | Effect |
| --- | --- |
| `--web DIR` | Use an existing build. It must contain the hook: build with `--extra-lua tests/bench/bench.lua --append-main "require('bench')"` |
| `--love FILE`, `--out DIR` | Build from another .love, or into another folder |
| `--runs N` | Measured loads (default 3) |
| `--gpu metal\|swiftshader\|default` | WebGL backend. `metal` (default) passes `--use-angle=metal` and uses the Mac's GPU. `swiftshader` renders on the CPU. `default` lets Chromium pick, which on macOS is SwiftShader |
| `--viewport 844x390 --dpr 2` | Page size and pixel ratio. The default matches an iPhone 14 or 15 in landscape; the shell caps the ratio at 2, so the canvas is 1688x780 |
| `--window S`, `--play-window S`, `--settle S` | Sampling window lengths (10, 8 and 2 s) |
| `--hotspots` | Build into `--out` with `hotspots.lua`: per-frame time and call counts of chosen game functions over 120 menu and 120 round frames, plus micro-benchmarks (format wrapper, coop tick, check_for_unlock). It prints `HOTSPOT {json}` lines, and the report repeats them. Its wrappers add time, so compare only its own numbers |
| `--extra-lua FILE`, `--require MOD` | Add a Lua file to the test build and require it (by file stem), or require a module that is already in the build, before the bench hook. Example: `--require lovely_bake.perf_shims` |
| `--shims-off unlock,copy` | Build with `shims_off.lua`, which turns off the named `perf_shims.lua` parts (`format`, `copy`, `unlock`, `text`) before `love.load`, for an A/B. See `RESULTS.md` |
| `--spin-ms N` | Busy-wait N ms at the start of `love.update` in each round frame. It shows how the frame interval depends on CPU work; test only |
| `--lua-profile` | Build into `--out` with a Lua sampling profiler and print, per window, the hottest functions by self time and by inclusive time (the function plus everything it calls). It slows frames up to 10x, so only the percentages count; never compare its frame times with normal runs. PUC Lua guesses function names from call sites, so trust the `file:line` part |

Playwright 1.65 expects a Chromium build that may not be in the cache. The
script then falls back to the newest `chromium_headless_shell-*` in
`~/Library/Caches/ms-playwright`. The table header names the executable,
Chromium version, flags and WebGL renderer.

## Fast iteration

A measured load takes about 65 s, and about 18 s of it is the scripted splash
and the fixed menu waits. Two things make the loop short enough to try several
changes in a row.

- `--fast-start` adds `tests/fast_start.lua`, the switch the scenario suite
  uses. The page reaches the menu in about 1 s instead of 19 s. Load times stop
  being comparable with `RESULTS.md`, so use it for round-frame work only.
- A short `BENCH_CFG` samples for less time. Bake it into the build:
  `--extra-lua tests/bench/bench.lua --append-main "BENCH_CFG={settle=0.3,window=1.5,play_window=0.4} require('bench')"`.
  One load then takes about 13 s.

One driver invocation (browser start, service worker, warm-up load and one
measured load) takes about 35 s with both.

Round-frame noise between loads is about 0.3 ms at the median, which hides
smaller changes. `abfunc.lua` measures the change itself: it runs two
implementations of one function on alternating frames of a single load, so both
see the same cards and the same clock, and prints the per-frame cost of each.
See its header for the commands and the `Card:draw` pair it registers.

For a whole-frame comparison of two builds, build both with the switches above
and alternate them: `run_bench.py --web BUILD --runs 3` for each, in the order
A, B, A, B, and compare the medians. One browser start covers each invocation,
so a six-load pair takes about three minutes.

## What one load does

1. Before the first load, the script installs the service worker, so every load
   reads the game files from its cache, as the phone does after the first visit.
2. The warm-up load starts from an empty save. A new profile shows unlock
   popups ("Blue Deck Unlocked") that block the menu. The hook closes them.
   The warm-up is reported on its own line, not in the table.
3. Each measured load keeps the profile the warm-up made. `tests/bench/bench.lua`,
   appended to `main.lua`, waits for the main menu buttons, waits 2 s, samples
   10 s of menu frames, starts a run with seed `BENCH1`, selects the small
   blind, waits 2 s after the hand is dealt, samples 10 s of frames, plays the
   first five cards and samples 8 s of the scoring animation. It prints one
   `BENCH result {json}` line.

## Metrics

All times are milliseconds since navigation start. `love.timer.getTime()` in
love.js reads `performance.now()`; the script checks this on every load
(`clock_offset_ms` in the JSON, normally 200-300 ms: the delay between the Lua
print and the JS read).

| Metric | Meaning |
| --- | --- |
| Load: navigation to main menu buttons | First frame where `G.MAIN_MENU_UI` exists and no popup is open |
| navigation to menu state | `Game:main_menu()` ran: the splash is over. The buttons follow after a fixed 4.05 s event delay in the game |
| love.load | `Game:start_up()`, including smods mod loading and asset injection |
| love.wasm compile, game.data mounted, first Lua print | Browser-side marks from `init.js` (a Playwright init script) |
| Frame interval | Time between frame starts. love.js runs one frame per `requestAnimationFrame`, so it cannot go below 16.7 ms on a 60 Hz display |
| Frame CPU work | Main-thread time inside one game frame: events, `love.update`, `love.draw`, present. This shows the headroom below the display interval |
| love.update, love.draw | The two parts of the work, timed on their own |
| Draw calls, shader and canvas switches | `love.graphics.getStats()` after each `love.draw`, median per window (`<window>_gfx_*_median` in the JSON) |
| rAF interval, rAF callback | The same frames seen from JS (`init.js` wraps `requestAnimationFrame`). They match the Lua numbers; they are a cross-check |
| Peak wasm heap | `Module.heapBytes()` at the end of the load. Wasm memory only grows, so this is the peak |
| wasm heap when the menu appears | `Module.heapBytes()` at the first menu frame. The difference to the peak is what a run adds |
| Lua heap | `collectgarbage("count")` at the menu and the maximum during the round |

The load profile below the table lists `boot_timer` phases (each named by the
step it starts) and the time spent in wrapped loader functions until the menu
appears (`love.graphics.newImage`, `love.audio.newSource`, `load`, and others).
The buckets overlap: `newImage` includes its file read.

## Headless Chrome is not an iPhone

The numbers come from headless Chromium on a Mac, not from Safari on an
iPhone. Use them to compare builds on the same machine, not as phone numbers.

- CPU-bound numbers (load time, `love.load`, Lua frame work, heap size) carry
  over best. An iPhone CPU runs this wasm slower than an M-series Mac, so
  expect larger values on the phone, in roughly the same proportions.
- GPU-bound numbers (frame interval when the CPU work is well below it) depend
  on the GPU and the WebGL implementation. Safari's WebGL on an iPhone can
  differ a lot from ANGLE on Metal on a Mac, and SwiftShader is slower again.
- Other programs on the Mac (other test browsers, builds) add noise. Run each
  comparison back to back and look at the stdev column.

## Files

- `run_bench.py`: builds, serves, drives Chromium, prints the report.
- `bench.lua`: the in-game hook (timing marks, frame sampling, the scripted run).
- `init.js`: the Playwright init script (wasm, first print, rAF timing).
- `hotspots.lua`: the `--hotspots` diagnostic.
- `perf_shims_check.lua`: `luajit tests/bench/perf_shims_check.lua` checks that
  `web/runtime/perf_shims.lua` returns what the code it replaces returns
  (string.format, copy_table), that the check_for_unlock cache reruns when
  it must, and that the text drawable reuse draws the same text as Balatro's
  `update_text` with fewer `newText` calls. Prints `PERF SHIMS OK`.
- `selftest_web.py`: runs `tests/selftest.lua` (or another test that prints
  `<marker> PASS`) in a web build in headless Chromium. See its docstring.
- `unlock_test.lua`: an in-game test that Paperback unlocks still fire with the
  check_for_unlock cache on. Run it with `selftest_web.py --marker UNLOCKTEST`.
- `abfunc.lua`: paired in-load A/B for one draw function, used when a change is
  smaller than load-to-load noise. See "Fast iteration".
- `frameprof.lua`: a wall-clock profiler for round frames. Add it with
  `--extra-lua tests/bench/frameprof.lua`. At the main menu it wraps about 3000
  Lua functions (class methods, `G.FUNCS`, the SMODS, JokerDisplay,
  Cartomancer, Handy and Paperback tables, center hooks, globals, and some C
  functions such as `love.graphics.newText`). For up to 90 round frames it
  prints self and inclusive ms per frame, the time between `Game:update`'s own
  `timer_checkpoint` calls, which text nodes made a new drawable, and a few
  micro-benchmarks, as a `HOTSPOT {json}` line. Each wrapped call costs about
  0.5 us, so compare shares, not frame times. It reads the clock, so unlike
  `--lua-profile` it also sees time spent in C and JS.
  `frameprof_scoring.lua` (pass it after `frameprof.lua`) profiles the scoring
  animation instead.
- `text_reuse_test.lua`: an in-game check of the text drawable reuse in
  `perf_shims.lua`. Each reused `Text` must match a fresh `newText` in font,
  width and height. Build it with `tests/selftest.lua` and run
  `selftest_web.py DIR --marker TEXTREUSE`.
- `no_text_reuse.lua`: turns the text drawable reuse off in a test build, for
  an A/B: `run_bench.py --extra-lua tests/bench/no_text_reuse.lua`.
