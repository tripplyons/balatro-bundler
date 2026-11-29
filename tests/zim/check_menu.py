#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.10"
# dependencies = ["playwright==1.64.0"]
# ///
"""Load the game from a .zim through kiwix-serve in headless Chromium (Playwright)
and check that it reaches the main menu with no crash.

usage: uv run --python 3.12 tests/zim/check_menu.py [--zim dist/Balatro-modded.zim] [--love PATH]
                                                    [--no-probe] [--real-delays] [--port 8781] [--shots DIR]

Needs kiwix-serve (python3 tests/zim/zimtools.py fetch) and Playwright's
headless Chromium. playwright 1.64.0 uses chromium_headless_shell-1248; if it
is missing, run: uv run --with playwright==1.64.0 playwright install chromium-headless-shell

Two archives, each served by its own kiwix-serve, so each has its own storage:
  real   the .zim under test, on PORT. Passes when smods finishes loading, the
         loading screen is gone, and 20 s later the game still draws frames
         with no crash.
  probe  the same game built from --love (default: a fresh build_love.py run)
         plus tests/zim/menu_probe.lua, on PORT+1. Passes when the game prints
         "ZIMPROBE PASS": G.STATE is the main menu, the main menu UI exists
         and has settled (no popup, no queued unlock, no pending event for
         10 frames), and a file written to the save folder reads back. The probe build
         also has tests/fast_start.lua, which skips the intro splash and the
         fixed menu waits; --real-delays leaves it out. The real archive is
         always the .zim as shipped, with the game's own delays.
Runs: real with normal storage, then probe with normal storage, with no
IndexedDB (noidb), and with no IndexedDB and a localStorage that throws
(nostore), as in-app viewers such as the Kiwix app may have. Every run fails
on "Oops! The game crashed", a page error, a dialog, a failed request, or
love.wasm not served as application/wasm. Exits non-zero if any run fails.
One browser at a time; it is closed at the end.
"""
import argparse
import json
import re
import shutil
import subprocess
import sys
import tempfile
import time
import urllib.request
from pathlib import Path

from playwright.sync_api import sync_playwright

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent.parent
sys.path.insert(0, str(HERE))
import zimtools  # noqa: E402

UV_PY = ["uv", "run", "--quiet", "--python", "3.12"]
# WebGL in headless Chromium on any machine: software rendering through SwiftShader.
CHROME_ARGS = ["--use-angle=swiftshader", "--enable-unsafe-swiftshader", "--autoplay-policy=no-user-gesture-required"]
# Requests the browser makes on its own; the game never asks for these.
IGNORED_REQUESTS = re.compile(r"/favicon\.ico$")
BUDGET_S = 150

STORAGE_SHIMS = {
    "full": None,
    "noidb": "Object.defineProperty(window, 'indexedDB', { get: () => undefined, configurable: true });",
    "nostore": "Object.defineProperty(window, 'indexedDB', { get: () => undefined, configurable: true });"
               "Object.defineProperty(window, 'localStorage', { get: () => { throw new Error('denied'); }, configurable: true });",
}

STATE_JS = """() => {
  const L = window.gameLog || [];
  const s = document.getElementById("status");
  const notice = [...document.querySelectorAll("div")].map(d => d.textContent).find(t => /cannot store data/.test(t)) || null;
  let idb, ls, lsSaves = 0;
  try { idb = typeof window.indexedDB; } catch (e) { idb = "throws"; }
  try { ls = typeof window.localStorage; lsSaves = Object.keys(window.localStorage).filter(k => /^lovejs-saves:/.test(k)).length; } catch (e) { ls = "throws"; }
  return {
    crash: L.filter(l => /Oops! The game crashed/.test(l)).slice(0, 1),
    loaded: L.some(l => /Injected \\[INTERNAL\\]/.test(l)),
    status: s ? s.textContent : null,
    statusShown: s ? getComputedStyle(s).display !== "none" : false,
    notice, idb, ls, lsSaves,
    canvas: !!document.querySelector("canvas"),
    noStorageLog: L.some(l => /No IndexedDB or localStorage/.test(l)),
  };
}"""

# Frames drawn in 2 s: the love.js main loop runs on requestAnimationFrame.
FRAMES_JS = """() => new Promise(res => { let n = 0; const t = performance.now();
  (function f() { n++; if (performance.now() - t < 2000) requestAnimationFrame(f); else res(n); })(); })"""


def sh(cmd):
    print("$ " + " ".join(map(str, cmd)), flush=True)
    r = subprocess.run([str(c) for c in cmd], cwd=ROOT, stdout=subprocess.DEVNULL)
    if r.returncode != 0:
        sys.exit(f"check_menu: command failed with exit code {r.returncode}")


def build_probe(stage: Path, love: Path | None, fast: bool = True) -> Path:
    if love is None:
        love = stage / "Balatro-modded.love"
        sh([sys.executable, "build_love.py", "--out", love])
    web = stage / "web-probe"
    fast_lua = ["--extra-lua", ROOT / "tests/fast_start.lua"] if fast else []
    sh([sys.executable, "web/build_pwa.py", "--love", love, "--out", web, *fast_lua,
        "--extra-lua", HERE / "menu_probe.lua",
        "--append-main", ("require('fast_start') " if fast else "") + "require('menu_probe')"])
    zim = stage / "probe.zim"
    sh(UV_PY + ["web/build_zim.py", "--web", web, "--out", zim])
    return zim


def start_kiwix(exe: Path, zim: Path, port: int) -> tuple[subprocess.Popen, str]:
    proc = subprocess.Popen([str(exe), "-i", "127.0.0.1", "-p", str(port), str(zim)],
                            stdout=subprocess.DEVNULL, stderr=subprocess.STDOUT)
    for _ in range(50):
        try:
            cat = urllib.request.urlopen(f"http://127.0.0.1:{port}/catalog/v2/entries", timeout=2).read().decode()
            m = re.search(r'href="(/content/[^"]+)"', cat)
            if m:
                return proc, f"http://127.0.0.1:{port}{m.group(1).rstrip('/')}/index.html"
        except OSError:
            if proc.poll() is not None:
                sys.exit(f"check_menu: kiwix-serve exited (port {port} in use?)")
        time.sleep(0.2)
    proc.terminate()
    sys.exit(f"check_menu: kiwix-serve did not answer on port {port}")


def run_case(browser, url: str, storage: str, probe: bool, settle_s: float, shot: Path) -> dict:
    ctx = browser.new_context(viewport={"width": 1280, "height": 720})  # fresh storage per run
    if STORAGE_SHIMS[storage]:
        ctx.add_init_script(STORAGE_SHIMS[storage])
    page = ctx.new_page()
    r = {"dialogs": [], "pageErrors": [], "failedRequests": [], "probeLines": [], "mimes": {}}
    t0 = time.monotonic()
    page.on("dialog", lambda d: (r["dialogs"].append(d.message), d.dismiss()))
    page.on("pageerror", lambda e: r["pageErrors"].append(str(e)[:300]))
    page.on("requestfailed", lambda q: r["failedRequests"].append(f"{q.url} {q.failure}"))

    def on_response(q):
        name = q.url.split("?")[0].rsplit("/", 1)[-1]
        if q.status >= 400 and not IGNORED_REQUESTS.search(q.url):
            r["failedRequests"].append(f"{q.status} {q.url}")
        if re.search(r"\.(wasm|js|data|html)$", name):
            r["mimes"][name] = q.headers.get("content-type")
    page.on("response", on_response)
    page.on("console", lambda m: m.text.startswith("ZIMPROBE")
            and r["probeLines"].append(f"{time.monotonic() - t0:.1f}s " + m.text.replace("\t", " ")))

    page.goto(url)
    st, ready_at, saw_notice = None, None, False
    while time.monotonic() - t0 < BUDGET_S:
        page.wait_for_timeout(250)
        st = page.evaluate(STATE_JS)
        saw_notice = saw_notice or bool(st["notice"])
        if st["crash"]:
            st["crashLog"] = page.evaluate("() => (window.gameLog || []).slice(-30)")
            break
        if probe:
            ready = any(re.search(r"ZIMPROBE (PASS|TIMEOUT|ERROR|SAVE fail)", l) for l in r["probeLines"])
        else:
            ready = st["loaded"]
        if ready and ready_at is None:
            ready_at = time.monotonic()
        # With no IndexedDB, the shell flushes saves to localStorage every 5 s
        # (web/shell/index.html); wait for them, up to 15 s after ready.
        waiting_saves = storage == "noidb" and probe and not st["lsSaves"] and ready_at is not None \
            and time.monotonic() - ready_at < 15
        if ready_at is not None and time.monotonic() - ready_at >= settle_s and not waiting_saves:
            break
    st["framesIn2s"] = page.evaluate(FRAMES_JS)
    late = page.evaluate(STATE_JS)  # a crash during the frame count still counts
    if late["crash"] and not st["crash"]:
        st["crash"] = late["crash"]
    page.screenshot(path=str(shot), type="jpeg", quality=60)
    ctx.close()

    r.update(seconds=round(time.monotonic() - t0, 1), shot=str(shot), state=st, sawNotice=saw_notice,
             readyAfter=None if ready_at is None else round(ready_at - t0, 1))
    reasons = []
    if st["crash"]:
        reasons.append("crash: " + st["crash"][0])
    if st["statusShown"] and st["status"]:
        reasons.append("status still shown: " + st["status"])
    if not st["canvas"]:
        reasons.append("no canvas")
    if st["framesIn2s"] < 5:
        reasons.append(f"only {st['framesIn2s']} frames in 2 s")
    if ready_at is None:
        reasons.append("no ZIMPROBE result" if probe else "smods never finished loading")
    if probe and not any("ZIMPROBE PASS" in l for l in r["probeLines"]):
        reasons.append("no ZIMPROBE PASS")
    # The notice goes away after 8 s, so the love.js log line counts too.
    if storage == "nostore" and not (saw_notice or st["noStorageLog"]):
        reasons.append("no 'cannot store data' notice or log")
    if storage == "noidb" and probe and not st["lsSaves"]:
        reasons.append("saves did not fall back to localStorage")
    for key in ("dialogs", "pageErrors", "failedRequests"):
        if r[key]:
            reasons.append(f"{key}: {r[key]}")
    if r["mimes"].get("love.wasm") != "application/wasm":
        reasons.append(f"love.wasm served as {r['mimes'].get('love.wasm')}")
    r["reasons"], r["ok"] = reasons, not reasons
    return r


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--zim", type=Path, default=ROOT / "dist/Balatro-modded.zim")
    ap.add_argument("--love", type=Path, help="baked .love for the probe archive (default: run build_love.py)")
    ap.add_argument("--no-probe", action="store_true", help="only check the real archive")
    ap.add_argument("--real-delays", action="store_true",
                    help="build the probe archive without tests/fast_start.lua (keep the splash and menu waits)")
    ap.add_argument("--port", type=int, default=8781, help="kiwix-serve port; the probe uses PORT+1")
    ap.add_argument("--shots", type=Path, help="keep JPEG screenshots in this folder")
    ap.add_argument("--json", type=Path, help="write all results to this file")
    a = ap.parse_args()

    if not a.zim.is_file():
        sys.exit(f"check_menu: {a.zim} not found")
    kiwix = zimtools.get("kiwix-serve", allow_fetch=False)
    if kiwix is None:
        sys.exit("check_menu: kiwix-serve not found. Run: python3 tests/zim/zimtools.py fetch")
    stage = Path(tempfile.mkdtemp(prefix="zim-menu-"))
    shots = a.shots or stage
    shots.mkdir(parents=True, exist_ok=True)
    procs, results = [], {}
    try:
        probe = None if a.no_probe else build_probe(stage, a.love, fast=not a.real_delays)
        p, real_url = start_kiwix(kiwix, a.zim.resolve(), a.port)
        procs.append(p)
        cases = [("real-full", real_url, "full", False)]
        if probe:
            p, probe_url = start_kiwix(kiwix, probe, a.port + 1)
            procs.append(p)
            cases += [(f"probe-{s}", probe_url, s, True) for s in ("full", "noidb", "nostore")]
        with sync_playwright() as pw:
            browser = pw.chromium.launch(headless=True, args=CHROME_ARGS)
            try:
                for name, url, storage, is_probe in cases:
                    print(f"\n== {name}: {url} storage={storage}", flush=True)
                    # The probe reports the settled menu itself. The real archive
                    # has no probe and keeps the game's start-up delays, so it gets
                    # 20 s after smods loads: long enough to pass the splash and
                    # reach the menu (about 16 s after loading in headless Chromium).
                    r = results[name] = run_case(browser, url, storage, is_probe, 0 if is_probe else 20,
                                                 shots / f"{name}.jpg")
                    st = r["state"]
                    print(f"   {'PASS' if r['ok'] else 'FAIL'}  ready after {r['readyAfter']} s, "
                          f"{st['framesIn2s']} frames in 2 s; probe: {[l.split(' ', 1)[1] for l in r['probeLines']]}\n"
                          f"   idb={st['idb']} localStorage={st['ls']} ls_saves={st['lsSaves']} "
                          f"no_storage_log={st['noStorageLog']} notice_seen={r['sawNotice']}\n"
                          f"   mimes={r['mimes']}", flush=True)
                    for reason in r["reasons"]:
                        print(f"   - {reason}", flush=True)
                    if st.get("crashLog"):
                        print("   crash log:\n     " + "\n     ".join(st["crashLog"]), flush=True)
            finally:
                browser.close()
    finally:
        for p in procs:
            p.terminate()
            p.wait(5)
        shutil.rmtree(stage, ignore_errors=True)
    if a.json:
        a.json.write_text(json.dumps(results, indent=1))
    failed = [n for n, r in results.items() if not r["ok"]]
    if failed or not results:
        sys.exit(f"\nMENU CHECK FAIL: {', '.join(failed) or 'no runs'}")
    print(f"\nMENU CHECK PASS ({len(results)} runs: {', '.join(results)})", flush=True)


if __name__ == "__main__":
    main()
