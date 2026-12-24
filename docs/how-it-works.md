# Technical details

How the builds work, and what they change. To install the game, see the
[README](../README.md).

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

## Build options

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

## What the web build changes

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

## Kiwix (.zim) build

`build_all.py` builds the `.zim` from the current mods.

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

### Full screen in Kiwix

The ZIM includes a full screen button over the blind and score panel. Tap
it to enter or leave full screen in readers that support the Fullscreen API.
On iPhone and iPad, Kiwix uses a scroll strip above the game. Swipe the
strip up or tap the button to hide the reader's bars. Tap the button again
to show them.

## Performance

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
remains unmeasured. [Full results and reproduction commands](../tests/bench/RESULTS.md)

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
