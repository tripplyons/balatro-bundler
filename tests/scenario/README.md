# Scenario suite

The scenario suite plays the modded web build in headless Chromium and fails on any crash, page error, dialog, or hang.

## Run it

```sh
UV_CACHE_DIR=/tmp/claude-501/uv uv run --python 3.12 tests/scenario/run.py
```

Chromium cannot start inside the Claude Code sandbox on macOS (it fails with `bootstrap_check_in ... Permission denied`), so run the command with the sandbox off. Playwright is pinned to 1.64.0, which uses the cached `chromium_headless_shell-1248`. If that browser is missing, run `uv run --with playwright==1.64.0 playwright install chromium-headless-shell`.

The runner does these steps:

1. It builds a test copy of `dist/Balatro-modded.love` with the current `web/` code plus `tests/fast_start.lua` and `tests/scenario/scenario.lua`, in `/tmp/claude-501/scen-build`.
2. It serves the copy on the first free port in 8801-8809.
3. It loads the game in one headless Chromium and runs the scenarios.
4. It prints PASS or FAIL for each scenario and a summary, and exits 1 if any scenario fails.

A full run takes about 5 minutes (284 s) on an M3 Max Mac in headless Chromium. The `packs` scenario takes about 3 of them.

Options:

- `--scen packs,shop` runs only the named scenarios.
- `--no-crash-check` leaves out the deliberate-crash scenario.
- `--web DIR` tests an existing build. The build must contain `scenario.lua`.
- `--out DIR` sets where screenshots, logs, and `report.json` go. The default is `/tmp/claude-501/scen-out`.
- `--real-delays` leaves `tests/fast_start.lua` out of the test copy, so the game keeps its intro splash and menu waits.

## Fast start

`tests/fast_start.lua` is a test-only switch that the runner adds by default. It cuts two start-up waits and changes nothing else:

- The intro splash. `Game:splash_screen` goes to the main menu on the first frame, as the game's own "Skip splash" option does. It does not change the saved `skip_splash` setting.
- The fixed waits inside `Game:main_menu`: 4.05 s after the splash, 3 s after "Main menu" from a run, and the logo and title card delays. While `main_menu` runs, every event with trigger `after` gets delay 0. The events keep their order, blocking flags, and functions, so the menu UI and the input unlock still run in the same order. Unlock popups that `check_for_unlock` queues keep their delays.

It prints `FASTSTART menu <context> cut <n> delays (<s> s)` for each menu entry and sets the global `FAST_START`. When `FAST_START` is set, `scenario.lua` also sets the game speed to 4, the fastest the Options menu offers, so in-run animations take a quarter of the time. The same game code runs at every speed. `--real-delays` keeps speed 1.

The shipped web app and the .zim never include it: `build_all.py` and `web/build_zim.py` do not pass `--extra-lua`. The benchmark (`tests/bench/run_bench.py`) keeps the real waits by default, so its load times stay comparable, and takes `--fast-start` to opt in.

## No fixed waits

`scenario.lua` does not sleep. After each action it polls for the condition the next step needs: a `G.STATE`, the controller lock released, an open or closed overlay, a card count, or a settled game. The game is settled when it has no controller lock, no `STOP_USE`, and no pending event in the base queue for 3 frames in a row. Two kinds of events do not count: events marked `no_delete` (long-lived timers such as `start_run`'s 3.5 s load lock, which the lock already covers) and events that neither block nor can be blocked (such as the perpetual background-spin event that `start_run` adds). On the main menu the driver closes each unlock popup as it appears and starts once the menu has had no popup, no queued unlock, and no pending event for 10 frames. It closes a popup before it checks for the menu UI. A popup pauses the game, and with the real waits it can open before the event that builds the menu UI has run. That event then never runs, so a driver that waited for the menu UI first would never close the popup. Each timeout only turns a stuck step into a failure.

The runner reads new game output every 250 ms. After a crash screen it waits until the page has printed nothing for 1 s, at most 4 s, so that a love.js error after the crash screen still counts.

Full-suite times in headless Chromium on an M3 Max Mac, in seconds:

| Scenario | Before (real waits, fixed sleeps) | Fast start only | Fast start, polling, speed 4 |
|---|---|---|---|
| boot to first ready menu | 25.7 | 5.6 | 1.4 |
| `menus` | - | 66.2 | 10.8 |
| `packs` | - | 442.1 | 172.0 |
| `shop` | - | 70.2 | 23.5 |
| `consumables` | - | 83.2 | 25.2 |
| `boss` | - | 58.2 | 23.0 |
| `gameover` | - | 24.1 | 7.3 |
| `crash` | - | 4.9 | 1.9 |
| whole suite | 813-1056 | 787 | 284 (290 wall) |

The "before" suite times come from earlier runs on the board (facts #119 and #94). The 25.7 s boot time comes from a `--real-delays` run of the old driver (intent #133). Each column passed 7 of 7 and picked a card from all 41 packs.

With `--real-delays` the polling driver still works, at game speed 1: `--scen menus,shop,crash` passes 3 of 3 in 89 s (95 s wall), with the first ready menu at 18.5 s. With the switch the same three scenarios take 43 s (49 s wall).

## Scenarios

| Name | What it does |
|---|---|
| `menus` | On the main menu, opens Options and Settings, every collection page (including the second jokers page), the smods Mods menu, and each loaded mod's page. |
| `packs` | Starts a run with the tutorial off and opens every booster pack the game defines, every kind and size, base game and mods (41 packs in 7 kinds with the current mods). It picks a card from each pack with the game's own USE or SELECT check, and highlights 1-3 hand cards when a tarot or spectral needs them. It raises the joker and consumable limits so picks have room. It fails if it picks nothing from any base-game kind (Arcana, Buffoon, Celestial, Spectral, Standard). |
| `shop` | Plays the small blind with two real hands, then forces a win. It cashes out, buys a joker (rerolling if needed), buys and opens a pack and picks a card, rerolls, sells the joker, and leaves the shop. Then it opens Run Info, the deck view, and Options in the run. |
| `consumables` | In a hand, adds and uses tarots (The Magician, The Hermit), planets (Pluto, Jupiter), and spectrals (Aura, Familiar, Sigil), plus a Paperback minor arcana card if one is usable. Then it beats the blind and cashes out. |
| `drag` | Sends real touch events to drag cards onto the buy, buy and use, sell, redeem, open, select, and use areas, in the shop, in packs, and in a second run. It checks which areas show, the result of each drop, and that a drop elsewhere or an unaffordable card does nothing. Takes about 75 s. It saves a screenshot of each drag in `--out`. |
| `boss` | Skips the small and big blinds (tags apply), plays one real hand against the boss blind, forces the win, and cashes out. |
| `gameover` | Plays the last hand against an unbeatable blind and waits on the game-over screen. |
| `crash` | Calls `error()` in a game event on purpose. It passes when the "Oops! The game crashed" screen shows that error and no page error follows. love.js used to throw `TypeError ... _alSourceStopv` there. |

Between scenarios the driver goes back to the main menu. Each page load starts with fresh storage, so unlock popups appear and the driver closes them.

## How a scenario fails

- The game shows "Oops! The game crashed". The runner prints the crash text and stack trace, saves a screenshot and the game log, and reloads the page with the scenarios after it.
- An uncaught page error, a dialog, or a renderer crash.
- A step waits longer than its timeout. The driver prints `SCEN fail <name> timeout ...` with the game state, including the first pending events in the base queue (`trigger/delay@file:line`).
- A hang: the game prints a heartbeat every 5 s, and no output for 45 s means the page is frozen.
- A watchdog in the driver raises a Lua error when the Lua heap passes 300 MB or one frame runs longer than 25 s. That turns an endless loop into a crash screen with a stack trace. The watchdog message starts with `SCEN watchdog` and is not a game error, but the stack under it shows where the game was stuck.
- A scenario runs over its time budget (20 min for `packs`, 5 min for the others).

## Files

- `scenario.lua` is the Lua driver. It is test-only and is not part of the shipped build. It reads `--scen a,b,c` from the love.js arguments and prints `SCEN` lines.
- `run.py` builds, serves, drives Chromium, and reports.

The numbers and behavior come from headless Chromium with SwiftShader (software WebGL) on a Mac. Timing on an iPhone differs.
