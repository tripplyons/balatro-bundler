# Balatro modded .love bundler

`build_love.py` turns this Mac's Lovely + Steamodded setup into one
`Balatro-modded.love` that runs on a plain LÖVE 11.5 runtime with no Lovely,
such as LÖVE for Android.

The output contains the game and your mods. Keep it for your own devices.

## Build

```sh
cd ~/Library/Application\ Support/Balatro/mobile-bundle
python3 build_love.py                 # writes dist/Balatro-modded.love
python3 build_love.py --refresh-dump  # first launch the modded game to refresh Lovely's dump
```

The build reads Lovely's dump in `Mods/lovely/dump`. That dump only reflects
the mods as they were the last time the modded game started. After you add,
remove, or update a mod, launch the modded game once (or pass
`--refresh-dump`), then build again. The script refuses to build when a mod
file is newer than the dump. `--allow-stale-dump` overrides that check.

Other options: `--out PATH`, `--identity NAME` (save folder name, default
`Balatro`), `--mods-dir`, `--game-dir`.

## Mobile UI and touch controls

Every output (.love, web app, and .zim) uses the game's mobile settings,
whatever system it runs on: larger card text, no Quit button, and no Video
settings tab. A mouse works like a finger: press and hold a card to read it,
click to select, drag to move. `MOBILE_PATCHES` in `build_love.py` sets this.

Drag a card to buy, sell, redeem, open, select, or use it: the matching areas
appear while you hold it. The buttons still work too. The areas come from
[Sticky Fingers](https://github.com/eramdam/sticky-fingers), a port of the
official phone app's code. The first build needs a network connection: it
fetches one pinned commit into `.cache/` (the mod has no license, so this
repository does not include it) and adds it to the bundle, not to your desktop
Mods folder. If a drag mod is already in your Mods folder, the build uses that
one. `--no-drag-areas` leaves the areas out. `runtime/drag_areas.lua` adds the
packs whose cards can be kept, which the mod does not handle.

Jokers sell on the right side, above the deck. The phone app's place is over
the consumables; to use that, turn on Mods > Sticky Fingers > Config >
"Vanilla Joker sell target".

## Install on the phone

- Android: install LÖVE 11.5 for Android, copy the .love to the phone, and
  open it with the LÖVE app.
- iOS: there is no LÖVE app in the App Store. Use the web app below, or a
  self-built LÖVE 11.5 iOS app that can load a .love file.

Saves on the phone are separate from the desktop saves.

## Web app for iOS (offline)

`web/build_pwa.py` turns the .love into a web app that runs in Safari on
love.js (LÖVE 11.5 compiled to WebAssembly). After the first visit, a service
worker keeps all files on the phone, so the game starts with no network.

```sh
python3 build_love.py           # the web build starts from the .love
python3 web/build_pwa.py        # writes dist/web (about 77 MB)
python3 web/serve.py            # optional: test at http://127.0.0.1:8765/
```

To install it on the phone:

1. Put the files in `dist/web` on an HTTPS server that you control. Service
   workers do not run on plain HTTP, except on 127.0.0.1. Keep the address
   private: the files contain the game and your mods.
2. Open the address in Safari once while online. The page downloads all
   files ("Saving the game for offline use"), reloads, and starts the game.
3. Tap Share, then Add to Home Screen.
4. Start the game from that icon once while the server is still up. A home
   screen app has its own storage, separate from Safari's, so it downloads
   the files again on its first start. After that it runs offline, with its
   own saves.

To update, rebuild and upload `dist/web` again. The next start while online
fetches the new version, and the start after that uses it. Saves stay.

### Kiwix (.zim)

One command builds `dist/Balatro-modded.zim` (about 73 MB) for the Kiwix
reader app from the current mods:

```sh
python3 build_all.py                    # about 10 s
python3 build_all.py --refresh-dump     # first launch the modded game to refresh Lovely's dump
```

It runs `build_love.py`, then `web/build_pwa.py`, then `web/build_zim.py` in
a temporary folder, checks the archive with `tests/zim/check_zim.py`, and only
then replaces `dist/Balatro-modded.zim`. If a step fails, it stops with a
non-zero exit code and names the step, and the old .zim stays. It does not
touch `dist/web` or `dist/Balatro-modded.love`. It needs `uv`, which runs
python-libzim and Pillow under Python 3.12 and fetches them on the first run.
`--keep-stage` keeps the temporary folder; `--allow-stale-dump` is passed to
`build_love.py`. To pack an existing `dist/web` instead, run
`uv run --python 3.12 web/build_zim.py`.

The .zim copy has no service worker, because Kiwix already serves the files
offline: `build_zim.py` sets `USE_SW = false` in `index.html` and leaves out
`sw.js`. Saves go to IndexedDB, or to localStorage if the viewer has no
IndexedDB. If the viewer offers neither, the game still runs, shows a notice,
and loses progress when it closes. Kiwix's storage is separate from Safari's
and from the home screen app's.

To put it on an iPhone, install Kiwix from the App Store and copy the .zim to
the phone with AirDrop or the Files app. In Kiwix, open the library, tap the
button that opens a file, and pick `Balatro-modded.zim`. Kiwix can also open
it from the share sheet of AirDrop or Files. The Kiwix iOS app was not tested
here; the checks below use kiwix-serve and headless Chromium on the Mac.

#### Full screen in Kiwix

The ZIM includes a full screen button over the blind and score panel. Tap
it to enter or leave full screen in readers that support the Fullscreen API.
On iPhone and iPad, Kiwix uses a scroll strip above the game. Swipe the
strip up or tap the button to hide the reader's bars. Tap the button again
to show them.

### What the web build changes

In `web/`:

| Problem | Fix |
| --- | --- |
| love.js runs PUC Lua 5.1, not LuaJIT | `lua51.py` rewrites `goto`, `\z`, `\x` and `\u{}` at build time. `runtime/compat51.lua` adds `bit`, `load(string)`, `math.log(x, base)`, and other missing functions |
| PUC Lua 5.1's `math.randomseed` drops the fraction of the seed, so every seeded pick returned the same value and opening a booster pack hung | `runtime/compat51.lua` spreads the whole seed over 31 bits |
| LÖVE errors from C++ (missing file, bad shader) corrupt the Lua state | `lovejs_patches.py` turns them into normal Lua errors |
| love.js's OpenAL `alSourceStopv` passes a source id where it expects the source object, so any Lua error ended on a fatal `TypeError` page instead of the game's crash screen | `lovejs_patches.py` looks the source up first |
| The love.js build without pthreads never starts threads, so there is no audio and no saving | `runtime/coop_threads.lua` runs each thread as a coroutine on the main thread |
| WebGL 1 limits | Images whose sides are not powers of two load without mipmaps; `int` loop bounds in shaders become `const`. `shader_fixes.py` bounds `while` loops and makes integer literals float in mod shaders, so all mod shaders compile |
| iOS closes pages that use too much memory | New profiles start with 1x textures (Options > Graphics > Pixel Smoothing switches to 2x; a saved choice wins). `build_pwa.py` stops love.js from copying `game.data` (71 MB) into the wasm heap |
| Round frames spent most of their time in Lua | `runtime/perf_shims.lua` reuses text objects and caches one repeated unlock check (see Performance) |
| iOS skips the unload event, so saves could be lost | The page flushes changed saves every 5 seconds and requests a flush when it is hidden |
| love.js shows an alert for every LÖVE error, even caught ones | The page logs those to the console instead |
| love.js stops loading if IndexedDB is missing | `lovejs_patches.py` falls back to localStorage, then to memory only |

`--threads` uses the love.js build with pthreads instead. It needs
cross-origin isolation and currently stalls while the game loads, so it is off
by default.

Known limits of the web app:

- Seeded runs repeat on the web, but the same seed gives a different run than
  on the desktop. LuaJIT and the web build use different random number
  generators.
- An unlock that depends on hand size can show up to 0.5 s late, because
  `perf_shims.lua` caches that check (see Performance).
- Mod updaters are skipped. HTTPS requests from mods do not work.
- Sound starts after the first tap, because iOS blocks audio until then.

### Performance

The web build starts the English profile with one font and loads other fonts
and unused deck art on demand. The sound manager creates sources when the
game requests them. Textures, audio, and fonts still ship in the offline bundle.

During a round, the renderer batches ordinary text, skips redundant shader
changes, and draws the last screen effect directly to the screen when
antialiasing does not need a separate canvas. The Lua runtime reuses text
objects, caches repeated enhancement lookups, and stops incremental garbage
collection when a cycle completes. Card draw resolves SMODS' draw steps once
per layer, and the startup metatable proxy leaves the `Game` class once mods
finish loading. The existing `min_hand_size` unlock check can take up to
0.5 seconds to report an unlock.

Three alternating before-and-after pairs on an M3 Max produced the following
medians in headless Chromium 156 with ANGLE Metal at 844×390 CSS pixels and
pixel ratio 2. The baseline is commit `0021288`.

| Metric | Before | After |
| --- | ---: | ---: |
| Game initialization | 1.74 s | 0.80 s |
| Navigation to menu buttons | 20.16 s | 19.18 s |
| Round draw calls per frame | 191 | 98 |
| Round shader switches per frame | 76 | 13 |
| Round CPU work, median | 6.45 ms | 5.60 ms |
| Scoring CPU work, p95 | 23.13 ms | 9.31 ms |
| Peak Wasm heap | 256 MiB | 256 MiB |

The benchmark archive grew by 0.83 MiB. The normal splash and menu delays
account for most of the 19.18 seconds to the menu. iPhone Safari timing
remains unmeasured. [Full results and reproduction commands](tests/bench/RESULTS.md)

### Tests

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

Scenario suite (about 5 minutes):

```sh
uv run --python 3.12 tests/scenario/run.py
```

It plays the web build in headless Chromium: menus, every booster pack (41
packs in 7 kinds, a pick from each), the shop, consumables, a boss blind,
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

## How it works

Lovely patches the game in memory at startup. The phone has no Lovely, so the
build bakes the results into plain files:

| Lovely feature | Baked replacement |
| --- | --- |
| Patched game Lua files | Copied from `Mods/lovely/dump` over the vanilla files |
| Patched mod buffers (`=[SMODS id "file"]`) | Stored in `lovely_bake/buffers`, swapped in by a `load` wrapper |
| Patched game shaders (not dumped by Lovely) | Patched at build time by a small Lovely-compatible engine |
| `[patches.module]` modules | `package.preload` entries, including `load_now` modules |
| `require "lovely"` | `runtime/common.lua` (`mod_dir = "Mods"`, `apply_patches`, vars) |
| nativefs (FFI, host paths) | `runtime/nativefs.lua` on top of `love.filesystem` |
| smods GLSL ES shader repair regexes | `runtime/glsl_es.lua`, a Lua port |
| LÖVE shader header patch (`highp`) | Wrapper around `love.graphics._shaderCodeToGLSL` |
| Lovely injection into threads | `love.thread.newThread` wrapper that boots the shims |

`main.lua` gets `require("lovely_bake.boot")` added to line 1, so line numbers
in crash reports still match. On Android and iOS the FPS cap follows the
screen refresh rate. smods already carries the other mobile fixes.

## Limits

- Do not enable or disable mods in the in-game Mods menu on the phone. Their
  Lovely patches are fixed in the build. Change mods on the Mac and rebuild.
- Mod updaters and HTTPS (libcurl) do not work on the phone. They fail quietly.
- Buffers that were not loaded during the dump run (the crash handler, an
  unused HTTP thread) are patched with the fallback engine. On this setup it
  reproduced 19 of 24 Lovely-dumped game files exactly, ignoring whitespace,
  so treat those three buffers as best effort.
- The OpenGL ES shader path could not be tested on macOS. macOS ignores
  `LOVE_GRAPHICS_USE_OPENGLES`.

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
