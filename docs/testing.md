# Testing

## Browser and unit tests

Run the browser checks with the sandbox off if you run them from an agent:
Chromium cannot start inside the macOS agent sandbox. They use Playwright
1.64.0, which uses the cached `chromium_headless_shell-1248`; install it with
`uv run --with playwright==1.64.0 playwright install chromium-headless-shell`
if it is missing.

Unit tests (seconds):

```sh
luajit tests/bit_check.lua web/runtime/compat51.lua
luajit tests/coop_check.lua
luajit tests/bench/perf_shims_check.lua
luajit tests/bench/load_shims_check.lua
luajit tests/bench/render_shims_check.lua
python3 tests/bench/build_transforms_check.py  # also requires Node.js and the local .love
```

Test builds skip the game's start-up waits by default. The runners below add
`tests/fast_start.lua` to their test copy. It skips the intro splash and cuts
the fixed waits inside `Game:main_menu` (4.05 s after the splash, 3 s after
"Main menu" from a run), and changes nothing else. Each runner takes
`--real-delays` to leave it out. The shipped web app and the .zim never
include it, and the benchmark keeps the real waits unless you pass
`--fast-start`. See `tests/scenario/README.md` for what it does in detail.

The test drivers also never wait a fixed time. Each step polls for the state
it needs (`G.STATE`, the controller lock, an empty event queue, a console
line, `document.fullscreenElement`), and each timeout only turns a stuck step
into a failure. With the switch, the scenario suite and the self-test also
run at game speed 4, the fastest speed in the game's Options menu.

Times in headless Chromium on an M3 Max Mac (they will differ on other
machines; `check_menu.py` and `check_fullscreen.py` were given `--love` so
that they skip `build_love.py`):

| Test | Before this change | Switch only | Switch and polling |
|---|---|---|---|
| Scenario suite, 7 scenarios | 813-1056 s | 787 s | 284 s |
| Web self-test (run only) | 40.1 s with `--real-delays` | 24.0 s | 12.6 s |
| `check_menu.py`, 4 runs | 130 s with `--real-delays` | 69 s | 52 s |
| `check_fullscreen.py` | not timed | 233 s, `probe-layout` failed | 134 s, 4 cases (145 s with `probe-scroll`) |

The `probe-layout` failure with the switch alone came from the old fixed
3 s popup wait: the driver started a run before the menu had settled and
never reached blind select. The polling version waits for a settled menu.

Gameplay self-test in a web build (starts a run and plays a hand; prints
`SELFTEST PASS`):

```sh
uv run --with playwright==1.64.0 python tests/bench/selftest_web.py --build
```

It builds a test copy in `/tmp/claude-501/selftest-web` and runs it. To run
the self-test in a build you made yourself, build it with
`python3 web/build_pwa.py --out DIR --extra-lua tests/selftest.lua --append-main "require('selftest')"`
and pass `DIR` instead of `--build`.

Scenario suite (about 6 minutes):

```sh
uv run --python 3.12 tests/scenario/run.py
```

It plays the web build in headless Chromium: menus, every booster pack (41
packs in 7 kinds, a pick from each), the shop, consumables, the drag areas, a boss blind,
game over, and a deliberate crash. It fails on any crash screen, page error,
dialog, or hang. `--scen packs,shop` runs only some scenarios. See
`tests/scenario/README.md`. The older single-file pack test
(`tests/packtest.lua`) is gone: the `packs` and `shop` scenarios open every
pack, pick from each, and buy and open a shop pack.

Benchmark (about 70 s per load):

```sh
uv run --with playwright==1.64.0 python tests/bench/run_bench.py --runs 5
```

It builds a test copy with a timing hook and reports load time to the main
menu, menu and round frame times (median and p95), and peak wasm heap. It
keeps the game's start-up waits, so its load times compare with
`tests/bench/RESULTS.md`. `--fast-start` adds `tests/fast_start.lua`; the
report then says its load times are not comparable. See
`tests/bench/README.md`.

ZIM checks:

```sh
python3 tests/zim/zimtools.py fetch     # once: zimcheck and kiwix-serve into tests/zim/.tools
uv run --python 3.12 tests/zim/check_zim.py --serve
uv run --python 3.12 tests/zim/check_menu.py --shots /tmp/zim-shots      # about 1 minute
uv run --python 3.12 tests/zim/check_fullscreen.py                       # about 2.5 minutes
```

`zimtools.py fetch` downloads the openZIM and Kiwix release binaries and
checks their MD5 sums. Homebrew has no kiwix-tools formula.

`check_zim.py` runs `zimcheck -A`, then reads the archive with python-libzim:
checksum, main page, the files the game needs and their mimetypes,
`USE_SW = false`, no `sw.js`, and a `game.data` of the size `game.js`
expects. `--serve` starts kiwix-serve and checks that every file comes back
byte for byte with the right `Content-Type` under `/content/balatro-modded/`.
`build_all.py` runs it without `--serve`; with no zimcheck installed, it skips
that step and says so.

`check_menu.py` serves the .zim with kiwix-serve and loads it in headless
Chromium. It passes when smods finishes loading, the loading screen goes away,
the game still draws frames 20 s later, and there is no crash screen, page
error, dialog, failed request, or `love.wasm` served with the wrong mimetype.
It also builds a probe copy with `tests/zim/menu_probe.lua`, which prints
`ZIMPROBE PASS` once `G.STATE` is the main menu and a save file reads back,
and loads that copy three times: with normal storage, with no IndexedDB, and
with no IndexedDB and no localStorage. The last two mimic in-app viewers. In
the no-IndexedDB run the saves must land in localStorage; in the last run the
page must show the "cannot store data" notice. `--no-probe` checks only the
archive itself. `--shots DIR` keeps a screenshot of each run. The probe copy
has `tests/fast_start.lua`; `--real-delays` leaves it out. The real-archive
run always loads the .zim as shipped, with the game's own waits.

`check_fullscreen.py` checks the full screen button from the .zim served by
kiwix-serve: with the Fullscreen API, and without it (the scroll strip) with
a stand-in for Kiwix iOS's scroll handler. Its `probe-layout` case walks the
menu, blind select, a round, round end, the shop, and an open pack at iPhone
and iPad sizes, with notch insets, and fails if the button overlaps any card,
card area, game button, or skip tag. `--cases real-api,probe-api,probe-kiwix`
skips the layout case. `probe-scroll` (the strip without the Kiwix stand-in)
no longer runs by default, because `probe-kiwix` runs the same steps and
checks; pass it in `--cases` to run it. As in `check_menu.py`, the
probe archive has `tests/fast_start.lua` unless you pass `--real-delays`.

When `tests/zim/zimserve.py` is the only reader at hand, it serves a .zim the
same way kiwix-serve does, from python-libzim.

All browser checks run in headless Chromium on a Mac. Kiwix and Safari on iOS
use WebKit, so the checks show that the build and the archive are sound, not
that the iOS apps run them. Headless Chromium has no browser bars, so the
scroll strip was not tested on an iPhone or in Kiwix.

## Test on the Mac

`tests/` holds a self-test that starts a run, plays a hand, and saves
screenshots. It needs a LÖVE 11.5 binary that is not fused to a game, for
example a copy of `Balatro.app` with `Contents/Resources/Balatro.love` removed:

```sh
python3 tests/make_test_love.py dist/Balatro-modded.love /tmp/selftest.love
python3 test_run.py /tmp/LoveTest.app/Contents/MacOS/love /tmp/selftest.love /tmp/selftest.log 170 HOME=/tmp/lovehome
grep SELFTEST /tmp/selftest.log
```

Setting `HOME` keeps the test saves out of your real save folder.
