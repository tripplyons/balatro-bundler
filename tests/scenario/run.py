#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.10"
# dependencies = ["playwright==1.64.0"]
# ///
"""Scenario suite: drive the modded web game through gameplay scenarios in
headless Chromium (Playwright) and fail on any crash, page error, dialog, or hang.

usage:
  UV_CACHE_DIR=/tmp/claude-501/uv uv run --python 3.12 tests/scenario/run.py
  ... run.py --scen packs,shop          # only some scenarios
  ... run.py --web DIR                  # test an existing build (must contain scenario.lua)
  ... run.py --no-crash-check           # leave out the deliberate-crash scenario
  ... run.py --real-delays              # keep the intro splash and the menu waits

Without --web it builds a test copy of dist/Balatro-modded.love with the
current web/ code plus tests/fast_start.lua and tests/scenario/scenario.lua
(web/build_pwa.py --extra-lua). tests/fast_start.lua skips the intro splash
and the fixed waits inside Game:main_menu, which saves about 20 s per page
load and a few seconds per return to the menu, and scenario.lua then runs at
game speed 4. --real-delays leaves it out (and keeps game speed 1).
The shipped web app and .zim never include it.
It serves the copy on 127.0.0.1 (first free port in 8801-8809)
and starts one headless Chromium.

Each page load passes "--scen <remaining scenarios>" to the game through
love.js's Module.arguments. The Lua driver runs them in order and returns to
the main menu between them. When a scenario crashes or hangs, the runner
records it, saves a screenshot and the game log, and loads a fresh page with
the scenarios after it.

Scenarios (see scenario.lua): menus, packs, shop, consumables, drag, boss, gameover,
and crash. "crash" calls error() on purpose and passes when the game's
"Oops! The game crashed" screen appears with no page error after it (love.js
used to throw "TypeError ... _alSourceStopv" while stopping audio there).

A scenario fails on: "Oops! The game crashed" (except in "crash"), an uncaught
page error, a dialog, a renderer crash, a Lua-side failure (SCEN fail), no game
output for HANG_S seconds (the page is frozen), or its time budget.
Prints PASS/FAIL per scenario and a summary; exits 1 if any scenario fails.
Artifacts (screenshots, logs, report.json) go to --out.
"""
import argparse
import json
import os
import re
import socket
import subprocess
import sys
import time
from pathlib import Path

from playwright.sync_api import sync_playwright

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent.parent
ALL = ["menus", "packs", "shop", "consumables", "drag", "boss", "gameover", "crash"]
# Seconds a scenario may take, from its "begin" line.
BUDGET = {"packs": 1200, "menus": 300}
DEFAULT_BUDGET = 300
BOOT_BUDGET = 300   # page load to "menu-ready"
HANG_S = 45         # no game output for this long = frozen page (the game prints a heartbeat every 5 s)
POLL_MS = 250       # how often the runner reads new game output
CHROME_ARGS = ["--use-angle=swiftshader", "--enable-unsafe-swiftshader", "--autoplay-policy=no-user-gesture-required"]
TMP = Path("/tmp/claude-501") if Path("/tmp/claude-501").is_dir() else Path(os.environ.get("TMPDIR", "/tmp"))

# Runs before the page's scripts: append "--scen LIST" to the love.js
# arguments and count animation frames.
INIT_JS = """(list) => {
  window.__scenFrames = 0;
  const raf = window.requestAnimationFrame.bind(window);
  window.requestAnimationFrame = cb => raf(ts => { window.__scenFrames++; return cb(ts); });
  let mod;
  Object.defineProperty(window, "Module", {
    configurable: true,
    get() { return mod; },
    set(m) {
      mod = m;
      if (m && Array.isArray(m.arguments)) m.arguments = m.arguments.concat(["--scen", list]);
    },
  });
}"""


def log(*a):
    print(*a, flush=True)


def free_port(lo=8801, hi=8809):
    for port in range(lo, hi + 1):
        with socket.socket() as s:
            try:
                s.bind(("127.0.0.1", port))
                return port
            except OSError:
                continue
    sys.exit(f"run.py: no free port in {lo}-{hi}")


def build(love: Path, out: Path, fast: bool = True):
    cmd = [sys.executable, str(ROOT / "web/build_pwa.py"), "--love", str(love), "--out", str(out)]
    if fast:
        cmd += ["--extra-lua", str(ROOT / "tests/fast_start.lua")]
    cmd += ["--extra-lua", str(HERE / "scenario.lua"),
            "--append-main", ("require('fast_start') " if fast else "") + "require('scenario')"]
    log("$ " + " ".join(cmd))
    t = time.time()
    r = subprocess.run(cmd, cwd=ROOT, stdout=subprocess.DEVNULL)
    if r.returncode:
        sys.exit(f"run.py: build failed (exit {r.returncode})")
    log(f"built {out} in {time.time() - t:.0f} s")


def start_server(web: Path, port: int) -> subprocess.Popen:
    p = subprocess.Popen([sys.executable, str(ROOT / "web/serve.py"), str(web), str(port)],
                         stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    for _ in range(50):
        with socket.socket() as s:
            if s.connect_ex(("127.0.0.1", port)) == 0:
                return p
        if p.poll() is not None:
            sys.exit(f"run.py: server exited (port {port} in use?)")
        time.sleep(0.1)
    p.terminate()
    sys.exit("run.py: server did not start")


class Load:
    """One page load that runs a list of scenarios."""

    def __init__(self, browser, url, scens, out: Path, n: int):
        self.scens, self.out, self.n = scens, out, n
        self.ctx = browser.new_context(viewport={"width": 1280, "height": 720})  # fresh storage
        self.ctx.add_init_script(script=f"({INIT_JS})({json.dumps(','.join(scens))})")
        self.page = self.ctx.new_page()
        self.t0 = time.monotonic()
        self.lines = []          # recent console lines (game prints and errors), trimmed
        self.scen = []           # every SCEN line, split on tabs, never trimmed
        self.events = []         # (kind, scenario, text) for page errors, dialogs, crashes
        self.cur = None          # scenario that is running
        self.last_out = time.monotonic()
        self.renderer_crashed = False
        self.cdp, self.finger = None, None
        p = self.page
        p.on("console", self.on_console)
        p.on("pageerror", lambda e: self.events.append(("pageerror", self.cur, f"{e.name}: {e.message}\n{e.stack or ''}")))
        p.on("dialog", self.on_dialog)
        p.on("crash", lambda _: (setattr(self, "renderer_crashed", True), self.events.append(("renderer-crash", self.cur, ""))))
        self.t0 = time.monotonic()
        p.goto(url, wait_until="commit")

    def on_dialog(self, d):
        self.events.append(("dialog", self.cur, f"{d.type}: {d.message}"))
        try:
            d.dismiss()
        except Exception:
            pass

    def on_console(self, m):
        t = m.text
        self.last_out = time.monotonic()
        self.lines.append(f"{time.monotonic() - self.t0:7.1f} {t}")
        if t.startswith("SCEN"):
            self.scen.append(t.split("\t"))
        if len(self.lines) > 6000:
            del self.lines[:2000]
        if "Oops! The game crashed" in t:
            self.events.append(("oops", self.cur, t))

    def touch(self, kind, x, y):
        """Send a finger press, move, or release, as the "drag" scenario asks."""
        if self.cdp is None:
            self.cdp = self.ctx.new_cdp_session(self.page)
            self.finger = (x, y)
        def send(typ, *pts):
            self.cdp.send("Input.dispatchTouchEvent", {"type": typ, "touchPoints": [{"x": px, "y": py} for px, py in pts]})
        if kind == "down":
            send("touchStart", (x, y))
        elif kind == "move":
            x0, y0 = self.finger
            for i in range(1, 9):
                send("touchMove", (x0 + (x - x0) * i / 8, y0 + (y - y0) * i / 8))
                self.page.wait_for_timeout(16)
        else:
            send("touchEnd")
        self.finger = (x, y)

    def scen_lines(self):
        return self.scen

    def save(self, tag: str, live=True):
        """Screenshot, console log, and window.gameLog for a failure. live=False
        skips page.evaluate, which never returns on a frozen page."""
        base = self.out / f"load{self.n}-{tag}"
        try:
            self.page.screenshot(path=str(base) + ".png", timeout=15000)
        except Exception as e:
            log(f"   (screenshot failed: {str(e).splitlines()[0]})")
        try:
            if not live:
                raise RuntimeError("frozen")
            gl = self.page.evaluate("() => (window.gameLog || []).join('\\n')")
            Path(str(base) + ".gamelog.txt").write_text(gl)
        except Exception:
            pass
        Path(str(base) + ".console.txt").write_text("\n".join(self.lines))
        return str(base)

    def close(self):
        try:
            self.ctx.close()
        except Exception:
            pass


def crash_text(load: Load, max_lines=80):
    """The crash screen text the game printed: the 'Oops' line and the lines after it."""
    for i, l in enumerate(load.lines):
        if "Oops! The game crashed" in l:
            return "\n".join(x[8:] for x in load.lines[i:i + max_lines])
    return None


def run_load(browser, url, scens, out: Path, n: int, results: dict):
    """Run scens in one page; return the scenarios that did not get to run."""
    log(f"\n== load {n}: {','.join(scens)}")
    L = Load(browser, url, scens, out, n)
    seen = 0
    begun_at = None
    ready = False
    todo = list(scens)

    def finish(name, ok, reason, extra=None):
        r = results.setdefault(name, {})
        r.update(ok=ok, reason=reason, load=n, seconds=round(time.monotonic() - (begun_at or L.t0), 1), **(extra or {}))
        log(f"   {'PASS' if ok else 'FAIL'} {name}" + ("" if ok else f": {reason}"))
        if name in todo:
            todo.remove(name)

    def event_fails(name):
        evs = [e for e in L.events if e[1] == name and e[0] != "oops"]
        return evs

    try:
        while True:
            L.page.wait_for_timeout(POLL_MS)
            now = time.monotonic()
            lines = L.scen_lines()
            for parts in lines[seen:]:
                kind = parts[1] if len(parts) > 1 else ""
                if kind not in ("hb",):
                    log("   " + " ".join(parts[1:])[:300])
                if kind == "touch":
                    L.touch(parts[2], float(parts[3]), float(parts[4]))
                elif kind == "shot":
                    L.page.screenshot(path=str(out / f"{L.cur}-{re.sub(r'[^A-Za-z0-9_-]+', '_', parts[2])}.png"))
                elif kind == "menu-ready":
                    ready = True
                elif kind == "begin":
                    L.cur, begun_at = parts[2], now
                elif kind == "pass":
                    evs = event_fails(parts[2])
                    if evs:
                        finish(parts[2], False, f"{evs[0][0]}: {evs[0][2][:300]}", {"events": evs})
                    else:
                        finish(parts[2], True, "")
                    L.cur = None
                elif kind == "fail":
                    tag = L.save(parts[2])
                    finish(parts[2], False, "SCEN fail: " + parts[3] if len(parts) > 3 else "SCEN fail",
                           {"artifacts": tag, "events": event_fails(parts[2])})
                    L.cur = None
                elif kind == "abort":
                    L.save("abort")
                    log("   driver aborted: " + " ".join(parts[2:]))
                    return todo
                elif kind == "all-done":
                    return todo
            seen = len(lines)

            # A crash screen.
            oops = [e for e in L.events if e[0] == "oops"]
            if oops:
                name = L.cur or "boot"
                # Let love.js finish its error path (love.audio.stop used to throw
                # there): wait until the page has printed nothing for 1 s, at most 4 s.
                t_end = time.monotonic() + 4
                while time.monotonic() < t_end and time.monotonic() - L.last_out < 1:
                    L.page.wait_for_timeout(100)
                text = crash_text(L)
                evs = [e for e in L.events if e[0] == "pageerror"]
                tag = L.save(name)
                if name == "crash":
                    bad = [e for e in evs if re.search(r"TypeError|_alSourceStopv|setSourceState", e[2])]
                    if bad:
                        finish(name, False, "crash screen shown, but love.js then threw: " + bad[0][2][:400],
                               {"crash": text, "events": evs, "artifacts": tag})
                    elif "SCEN deliberate crash" not in (text or ""):
                        finish(name, False, "crash screen shows a different error", {"crash": text, "artifacts": tag})
                    else:
                        finish(name, True, "", {"crash": text, "events": evs})
                else:
                    first = (text or oops[0][2]).splitlines()
                    finish(name, False, "Oops! The game crashed: " + " / ".join(first[1:3])[:400],
                           {"crash": text, "events": evs, "artifacts": tag})
                return [s for s in todo if s != name] if name != "boot" else []

            if L.renderer_crashed:
                name = L.cur or "boot"
                finish(name, False, "renderer process crashed (out of memory?)", {"artifacts": L.save(name)})
                return [s for s in todo if s != name]

            # Dialogs and page errors fail the running scenario right away.
            for kind, name, text in L.events:
                if kind in ("dialog", "pageerror") and name and name in todo and name == L.cur:
                    # A Lua crash logs its Oops around the same time; give it up to 3 s.
                    t_end = time.monotonic() + 3
                    while time.monotonic() < t_end and not any(e[0] == "oops" for e in L.events):
                        L.page.wait_for_timeout(100)
                    if any(e[0] == "oops" for e in L.events):
                        break
                    tag = L.save(name)
                    finish(name, False, f"{kind}: {text[:400]}", {"events": event_fails(name), "artifacts": tag})
                    return [s for s in todo if s != name]

            # Hangs and budgets.
            silent = now - L.last_out
            if silent > HANG_S and (ready or now - L.t0 > 60):
                name = L.cur or "boot"
                tag = L.save(name, live=False)
                finish(name, False, f"hang: no game output for {silent:.0f} s (page frozen)", {"artifacts": tag})
                return [s for s in todo if s != name] if name != "boot" else []
            if not ready and now - L.t0 > BOOT_BUDGET:
                finish("boot", False, f"main menu not ready after {BOOT_BUDGET} s", {"artifacts": L.save("boot")})
                return []
            if L.cur and begun_at and now - begun_at > BUDGET.get(L.cur, DEFAULT_BUDGET):
                name = L.cur
                tag = L.save(name)
                finish(name, False, f"over its {BUDGET.get(name, DEFAULT_BUDGET)} s budget", {"artifacts": tag})
                return [s for s in todo if s != name]
    finally:
        Path(out / f"load{n}.console.txt").write_text("\n".join(L.lines))
        L.close()


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--scen", default=",".join(ALL), help="comma-separated scenarios (default: all)")
    ap.add_argument("--no-crash-check", action="store_true", help="leave out the deliberate-crash scenario")
    ap.add_argument("--web", type=Path, help="test this build instead of building one")
    ap.add_argument("--love", type=Path, default=ROOT / "dist/Balatro-modded.love")
    ap.add_argument("--build-dir", type=Path, default=TMP / "scen-build")
    ap.add_argument("--out", type=Path, default=TMP / "scen-out", help="screenshots, logs, report.json")
    ap.add_argument("--port", type=int, help="default: first free port in 8801-8809")
    ap.add_argument("--real-delays", action="store_true",
                    help="build without tests/fast_start.lua: keep the intro splash and the menu waits")
    a = ap.parse_args()

    scens = [s for s in a.scen.split(",") if s]
    if a.no_crash_check:
        scens = [s for s in scens if s != "crash"]
    if "crash" in scens:  # it ends the page, so it runs last
        scens = [s for s in scens if s != "crash"] + ["crash"]
    a.out.mkdir(parents=True, exist_ok=True)
    web = a.web
    if web is None:
        build(a.love, a.build_dir, fast=not a.real_delays)
        web = a.build_dir
    port = a.port or free_port()
    server = start_server(web, port)
    url = f"http://127.0.0.1:{port}/index.html"
    log(f"serving {web} at {url}")
    results, t0 = {}, time.time()
    try:
        with sync_playwright() as pw:
            browser = pw.chromium.launch(headless=True, args=CHROME_ARGS)
            try:
                todo, n = scens, 0
                while todo:
                    n += 1
                    left = run_load(browser, url, todo, a.out, n, results)
                    if left == todo:  # nothing ran; do not loop forever
                        for s in left:
                            results.setdefault(s, {"ok": False, "reason": "did not run (driver aborted)"})
                        break
                    todo = left
            finally:
                browser.close()
    finally:
        server.terminate()
        server.wait(timeout=10)

    for s in scens:
        results.setdefault(s, {"ok": False, "reason": "did not run"})
    order = (["boot"] if "boot" in results else []) + scens
    log("\n== summary")
    for s in order:
        r = results[s]
        log(f"{'PASS' if r['ok'] else 'FAIL'}  {s:12s} {r.get('seconds', '-')!s:>7} s  {r.get('reason', '')[:200]}")
    fails = [s for s in order if not results[s]["ok"]]
    log(f"\n{len(order) - len(fails)} of {len(order)} passed in {time.time() - t0:.0f} s; artifacts in {a.out}")
    for s in fails:
        if results[s].get("crash"):
            log(f"\n-- crash text for {s}:\n{results[s]['crash']}")
    (a.out / "report.json").write_text(json.dumps({"scenarios": order, "results": results}, indent=1, default=str))
    sys.exit(1 if fails else 0)


if __name__ == "__main__":
    main()
