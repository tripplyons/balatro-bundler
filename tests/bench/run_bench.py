#!/usr/bin/env python3
"""Benchmark the love.js web build in headless Chrome (Playwright).

    uv run --with playwright python tests/bench/run_bench.py --runs 3
    uv run --with playwright python tests/bench/run_bench.py --web DIR --runs 5 --label after

Without --web it builds a test copy from dist/Balatro-modded.love with the
current web/ code plus the tests/bench/bench.lua hook. It serves the copy on
127.0.0.1 (ports 8791-8799) and starts one headless Chromium. It installs the
service worker, does one warm-up load from an empty save (that makes a
profile and closes the unlock popups), then loads the game --runs times.
Each load waits for the main menu, samples frames on the menu, starts a seeded
run, samples frames with the hand dealt, plays a hand and samples the scoring
animation.

It prints a markdown table (mean, standard deviation, min, max per metric)
and a load profile, and writes the raw data as JSON. See tests/bench/README.md.
"""
import argparse
import glob
import json
import os
import socket
import statistics
import subprocess
import sys
import time
import zipfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent.parent
GPU_ARGS = {
    # The real GPU through ANGLE's Metal backend. Closest to a phone, which also has a GPU.
    "metal": ["--use-angle=metal"],
    # Software rendering on the CPU. Slower GPU work; use it to compare with
    # machines that have no GPU access.
    "swiftshader": ["--use-angle=swiftshader", "--enable-unsafe-swiftshader"],
    # Whatever Chromium picks. The headless shell picks SwiftShader on macOS.
    "default": [],
}


def log(*a):
    print("[bench]", *a, file=sys.stderr, flush=True)


def free_port(lo=8791, hi=8799):
    for port in range(lo, hi + 1):
        with socket.socket() as s:
            try:
                s.bind(("127.0.0.1", port))
                return port
            except OSError:
                continue
    raise SystemExit(f"no free port in {lo}-{hi}")


def build(love: Path, out: Path, cfg: dict, hotspots: bool = False, extra=()):
    lua_cfg = "BENCH_CFG={" + ",".join(f"{k}={json.dumps(v)}" for k, v in cfg.items()) + "}"
    main = f"{lua_cfg} require('bench')"
    cmd = [sys.executable, str(ROOT / "web/build_pwa.py"), "--love", str(love), "--out", str(out),
           "--extra-lua", str(HERE / "bench.lua")]
    for path, req in extra:  # (file or None, Lua run before the bench hook)
        if path:
            cmd += ["--extra-lua", str(path)]
        main = f"{req} {main}"
    if hotspots:
        cmd += ["--extra-lua", str(HERE / "hotspots.lua")]
        main += " require('hotspots')"
    cmd += ["--append-main", main]
    log("building:", " ".join(cmd))
    t = time.time()
    subprocess.run(cmd, check=True, cwd=ROOT, stdout=subprocess.DEVNULL)
    log(f"built {out} in {time.time() - t:.0f} s")


def has_hook(web: Path) -> bool:
    try:
        with zipfile.ZipFile(web / "game.data") as z:
            return "bench.lua" in z.namelist()
    except (OSError, zipfile.BadZipFile):
        return False


def launch(pw, gpu: str):
    args = GPU_ARGS[gpu]
    try:
        return pw.chromium.launch(headless=True, args=args), "playwright default"
    except Exception as e:
        if "Executable doesn't exist" not in str(e):
            raise
    # This Playwright wants a newer browser than the one in the cache. Use the newest cached one.
    cache = Path(os.environ.get("PLAYWRIGHT_BROWSERS_PATH", Path.home() / "Library/Caches/ms-playwright"))
    found = sorted(glob.glob(str(cache / "chromium_headless_shell-*/chrome-headless-shell-*/chrome-headless-shell")) +
                   glob.glob(str(cache / "chromium_headless_shell-*/chrome-linux/headless_shell")))
    if not found:
        raise SystemExit("no Chromium for Playwright; run: uv run --with playwright playwright install chromium-headless-shell")
    return pw.chromium.launch(headless=True, args=args, executable_path=found[-1]), found[-1]


def prime(ctx, base: str) -> dict:
    """Install the service worker, so loads come from its cache like on a phone."""
    page = ctx.new_page()
    page.goto(base + "manifest.webmanifest")
    r = page.evaluate("""async () => {
      const t = performance.now();
      const reg = await navigator.serviceWorker.register("sw.js");
      const sw = reg.installing || reg.waiting || reg.active;
      if (sw.state !== "activated") await new Promise((res, rej) => sw.addEventListener("statechange", () => {
        if (sw.state === "activated") res();
        if (sw.state === "redundant") rej(new Error("service worker install failed"));
      }));
      return { sw_install_ms: Math.round(performance.now() - t), caches: await caches.keys() };
    }""")
    page.close()
    return r


def clear_saves(ctx, base: str):
    page = ctx.new_page()
    page.goto(base + "manifest.webmanifest")
    page.evaluate("""async () => {
      localStorage.clear(); sessionStorage.clear();
      for (const db of await indexedDB.databases()) await new Promise(res => {
        const q = indexedDB.deleteDatabase(db.name); q.onsuccess = q.onerror = q.onblocked = res; });
    }""")
    page.close()


def parse_bench(lines):
    out = {}
    for line in lines:
        parts = line.split(" ", 2)
        if len(parts) == 3 and parts[0] == "BENCH" and parts[2][:1] in "{[":
            try:
                out[parts[1]] = json.loads(parts[2])
            except json.JSONDecodeError:
                pass
    return out


def one_load(ctx, base: str, timeout_s: float) -> dict:
    page = ctx.new_page()
    lines, errors = [], []
    page.on("console", lambda m: lines.append(m.text) if m.text.startswith(("BENCH", "HOTSPOT")) or "Oops" in m.text else None)
    page.on("pageerror", lambda e: errors.append(str(e)))
    page.on("dialog", lambda d: (errors.append("dialog: " + d.message), d.dismiss()))
    page.goto(base + "index.html", wait_until="commit")
    t0 = time.time()
    state = "running"
    heap_menu = None
    heap_js = "() => window.Module && window.Module.heapBytes ? window.Module.heapBytes() : null"
    while time.time() - t0 < timeout_s:
        page.wait_for_timeout(500)
        if heap_menu is None and any(l.startswith("BENCH menu") for l in lines):
            heap_menu = page.evaluate(heap_js)  # wasm memory when the menu buttons appear
        if any(l.startswith("BENCH done") for l in lines):
            state = "done"
            break
        if any("Oops! The game crashed" in l for l in lines):
            state = "crash"
            break
    r = {"state": state, "errors": errors, "wall_s": round(time.time() - t0, 1), "heap_menu_bytes": heap_menu}
    hot = [json.loads(l.split(" ", 1)[1]) for l in lines if l.startswith("HOTSPOT {")]
    if hot:
        r["hotspots"] = hot
    if state == "crash":
        page.wait_for_timeout(1000)
        r["crash_log"] = page.evaluate("() => (window.gameLog || []).slice(-60)")
    res = parse_bench(lines).get("result") if state == "done" else None
    if res:
        for k in ("windows", "prof", "lua_kb", "marks"):
            if isinstance(res.get(k), list):  # the Lua encoder writes an empty table as []
                res[k] = {}
    windows = (res or {}).get("windows") or {}
    r.update(page.evaluate("""(wins) => {
      const B = window.__bench || {};
      const res = (n) => {
        const e = performance.getEntriesByType("resource").find(x => x.name.endsWith("/" + n));
        return e ? { start_ms: Math.round(e.startTime), end_ms: Math.round(e.responseEnd), dur_ms: Math.round(e.duration),
                     sw: e.workerStart > 0 } : null;
      };
      let gl = null;
      try {
        const c = document.createElement("canvas").getContext("webgl");
        const ext = c.getExtension("WEBGL_debug_renderer_info");
        gl = ext ? c.getParameter(ext.UNMASKED_RENDERER_WEBGL) : c.getParameter(c.RENDERER);
      } catch (e) {}
      const raf = {};
      for (const [k, w] of Object.entries(wins)) if (B.rafWindow && w.t0_ms) raf[k] = B.rafWindow(w.t0_ms, w.t1_ms);
      const M = window.Module;
      return {
        js_now_ms: performance.now(),
        heap_bytes: M && M.heapBytes ? M.heapBytes() : null,
        sw_controlled: !!(navigator.serviceWorker && navigator.serviceWorker.controller),
        first_print_ms: B.first_print_ms, deps_done_ms: B.deps_done_ms, wasm: B.wasm || [],
        res: { "love.js": res("love.js"), "love.wasm": res("love.wasm"), "game.data": res("game.data") },
        view: { w: innerWidth, h: innerHeight, dpr: devicePixelRatio, canvas: M && M.canvas ? [M.canvas.width, M.canvas.height] : null },
        webgl: gl, ua: navigator.userAgent, raf,
      };
    }""", windows))
    page.close()  # free the wasm heap before the next load
    r["bench"] = lines
    if state != "done":
        return r
    if not res:
        r["state"] = "no-result"
        return r
    r["result"], r["hooked"] = res, parse_bench(lines).get("hooked")
    if res.get("status") != "ok":
        r["state"] = "bench-" + str(res.get("status"))
    return r


def pctl(values, p):
    s = sorted(values)
    if not s:
        return None
    import math
    return round(s[max(0, min(len(s) - 1, math.ceil(p * len(s)) - 1))], 2)


def metrics(r: dict) -> dict:
    """Flatten one load into the numbers the table shows."""
    res = r["result"]
    marks = res["marks"]
    m = {
        "load_to_menu_ms": marks.get("menu"),
        "load_to_menu_state_ms": marks.get("menu_state"),
        "first_print_ms": r.get("first_print_ms"),
        "boot_to_main_end_ms": marks.get("main_end"),
        "love_load_ms": marks["load_end"] - marks["run_called"] if "load_end" in marks else None,
        "load_end_to_menu_ms": marks["menu"] - marks["load_end"] if "menu" in marks else None,
        "popups_closed": res.get("popups_closed", 0),
    }
    wasm = [w for w in r.get("wasm", []) if w.get("end_ms")]
    if wasm:
        m["wasm_instantiate_ms"] = sum(w["end_ms"] - w["start_ms"] for w in wasm)
    if r.get("deps_done_ms"):
        m["deps_done_ms"] = r["deps_done_ms"]
    gd = (r.get("res") or {}).get("game.data")
    if gd:
        m["game_data_fetch_ms"] = gd["dur_ms"]
    for w in ("splash", "menu", "round", "scoring"):
        win = res.get("windows", {}).get(w)
        if not win:
            continue
        for kind in ("frame", "work", "update", "draw"):
            for st in ("median_ms", "p95_ms"):
                m[f"{w}_{kind}_{st}"] = (win.get(kind) or {}).get(st)
        m[f"{w}_fps"] = win.get("fps")
        for gk, gv in (win.get("gfx") or {}).items():
            if isinstance(gv, dict) and gk in GFX_KEYS:
                m[f"{w}_gfx_{gk}_median"] = gv.get("median")
        m[f"{w}_lua_kb_max"] = win.get("lua_kb_max")
        raf = (r.get("raf") or {}).get(w)
        if raf and len(raf["start"]) > 2:
            iv = [b - a for a, b in zip(raf["start"], raf["start"][1:])]
            m[f"{w}_raf_interval_median_ms"] = pctl(iv, 0.5)
            m[f"{w}_raf_interval_p95_ms"] = pctl(iv, 0.95)
            m[f"{w}_raf_callback_median_ms"] = pctl(raf["dur"], 0.5)
            m[f"{w}_raf_callback_p95_ms"] = pctl(raf["dur"], 0.95)
    if r.get("heap_bytes"):
        m["peak_wasm_heap_mb"] = r["heap_bytes"] / 1048576
    if r.get("heap_menu_bytes"):
        m["heap_at_menu_mb"] = r["heap_menu_bytes"] / 1048576
    m["lua_kb_menu"] = res.get("lua_kb", {}).get("menu")
    m["shaders_compiled"] = res.get("shaders_compiled")
    return {k: (round(v, 2) if isinstance(v, float) else v) for k, v in m.items()}


# love.graphics.getStats() fields that bench.lua records per frame.
GFX_KEYS = ("drawcalls", "drawcallsbatched", "canvasswitches", "shaderswitches", "texturememory", "canvases", "images", "fonts")

ORDER = [
    ("load_to_menu_ms", "Load: navigation to main menu buttons (ms)"),
    ("load_to_menu_state_ms", "  navigation to menu state, splash over (ms)"),
    ("wasm_instantiate_ms", "  love.wasm compile + instantiate (ms)"),
    ("deps_done_ms", "  navigation to game.data mounted (ms)"),
    ("first_print_ms", "  navigation to first Lua print (ms)"),
    ("boot_to_main_end_ms", "  navigation to end of main.lua (ms)"),
    ("love_load_ms", "  love.load = Game:start_up + mods (ms)"),
    ("load_end_to_menu_ms", "  love.load end to menu: splash + 4 s menu delay (ms)"),
    ("game_data_fetch_ms", "  game.data fetch from SW cache (ms)"),
]
for _w in ("splash", "menu", "round", "scoring"):
    ORDER += [
        (f"{_w}_frame_median_ms", f"{_w.capitalize()}: frame interval median (ms)"),
        (f"{_w}_frame_p95_ms", "  frame interval p95 (ms)"),
        (f"{_w}_work_median_ms", "  frame CPU work median (ms)"),
        (f"{_w}_work_p95_ms", "  frame CPU work p95 (ms)"),
        (f"{_w}_update_median_ms", "  love.update median (ms)"),
        (f"{_w}_draw_median_ms", "  love.draw median (ms)"),
        (f"{_w}_raf_interval_median_ms", "  rAF interval median, JS (ms)"),
        (f"{_w}_raf_callback_p95_ms", "  rAF callback p95, JS (ms)"),
        (f"{_w}_fps", "  frames per second"),
        (f"{_w}_gfx_drawcalls_median", "  draw calls per frame, median"),
        (f"{_w}_gfx_canvasswitches_median", "  canvas switches per frame, median"),
        (f"{_w}_gfx_shaderswitches_median", "  shader switches per frame, median"),
        (f"{_w}_gfx_texturememory_median", "  texture memory, median (bytes)"),
    ]
ORDER += [
    ("peak_wasm_heap_mb", "Peak wasm heap (MB)"),
    ("heap_at_menu_mb", "  wasm heap when the menu appears (MB)"),
    ("lua_kb_menu", "Lua heap at menu (KB)"),
    ("round_lua_kb_max", "Lua heap max in round (KB)"),
    ("shaders_compiled", "Shaders compiled"),
    ("popups_closed", "Popups closed before the menu"),
]


def table(runs_m):
    n = len(runs_m)
    lines = ["| Metric | median | mean | stdev | min | max | " + " | ".join(f"run {i + 1}" for i in range(n)) + " |",
             "|" + "---|" * (6 + n)]
    for key, label in ORDER:
        vals = [m.get(key) for m in runs_m]
        nums = [v for v in vals if isinstance(v, (int, float))]
        if not nums:
            continue
        mean = statistics.mean(nums)
        sd = statistics.stdev(nums) if len(nums) > 1 else 0.0
        f = (lambda x: f"{x:.0f}") if max(abs(v) for v in nums) >= 100 else (lambda x: f"{x:.1f}")
        cells = [f(statistics.median(nums)), f(mean), f(sd), f(min(nums)), f(max(nums))] + [f(v) if isinstance(v, (int, float)) else "-" for v in vals]
        lines.append(f"| {label} | " + " | ".join(cells) + " |")
    return "\n".join(lines)


def summary(runs_m):
    s = {}
    for key, _ in ORDER:
        nums = [m[key] for m in runs_m if isinstance(m.get(key), (int, float))]
        if nums:
            s[key] = {"median": round(statistics.median(nums), 2), "mean": round(statistics.mean(nums), 2),
                      "stdev": round(statistics.stdev(nums), 2) if len(nums) > 1 else 0.0,
                      "min": min(nums), "max": max(nums), "n": len(nums)}
    return s


def phase_list(phases):
    """(name, ms) per boot_timer phase. Vanilla calls name the step that starts;
    smods calls report the step that just finished ("[0086] Injected Atlas in
    964 ms"), so an smods phase takes the name of the call that ends it."""
    import re
    out = []
    for i, ph in enumerate(phases):
        if ph.get("dur_ms") is None:
            continue
        start = ph["name"]
        end = phases[i + 1]["name"] if i + 1 < len(phases) else ""
        if start.startswith("STEAMODDED - ") and "Inject" not in start:
            name = "smods: " + start[len("STEAMODDED - "):]  # "Loading Mods", "Saving Unlocks": a step that starts
        elif re.match(r"STEAMODDED - \[\d+\] Injected ", end):
            name = "smods: inject " + re.sub(r"^STEAMODDED - \[\d+\] Injected | in [\d.]+ ms$", "", end)
        elif start == "end":
            name = "after start_up: splash + menu delay"
        else:
            name = ph["name"]
        out.append((name, ph["dur_ms"]))
    return out


def profile_report(runs):
    """Mean load-time cost per boot phase and per wrapped function, plus Lua hot spots."""
    phases, prof = {}, {}
    for r in runs:
        for name, dur in phase_list(r["result"].get("phases", [])):
            phases.setdefault(name, []).append(dur)
        for k, b in r["result"].get("prof", {}).items():
            prof.setdefault(k, []).append((b["ms"], b["n"]))
    lines = ["| Boot phase (boot_timer), 10 ms or more | mean ms |", "|---|---|"]
    for name, v in phases.items():
        if statistics.mean(v) >= 10:
            lines.append(f"| {name} | {statistics.mean(v):.0f} |")
    lines += ["", "| Function during load (inclusive; buckets overlap) | mean ms | calls |", "|---|---|---|"]
    for k, v in sorted(prof.items(), key=lambda kv: -statistics.mean(x[0] for x in kv[1])):
        lines.append(f"| {k} | {statistics.mean(x[0] for x in v):.0f} | {statistics.mean(x[1] for x in v):.0f} |")
    for w in ("splash", "menu", "round", "scoring"):
        p = (runs[0]["result"].get("windows", {}).get(w) or {}).get("profile")
        if not p:
            continue
        lines += ["", f"Lua profile, {w} window, run 1 ({p['total_ms']:.0f} ms sampled):", "",
                  "| Lua function (time incl. C calls it makes) | ms | % |", "|---|---|---|"]
        for e in p["top"][:15]:
            lines.append(f"| {e['fn']} | {e['ms']:.0f} | {e['pct']} |")
        if p.get("incl"):
            lines += ["", f"Inclusive (function and everything it calls), {w} window:", "",
                      "| Lua function | ms | % |", "|---|---|---|"]
            for e in p["incl"][:25]:
                lines.append(f"| {e['fn']} | {e['ms']:.0f} | {e['pct']} |")
    return "\n".join(lines)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--web", type=Path, help="existing web build that includes bench.lua (skip the build)")
    ap.add_argument("--love", type=Path, default=ROOT / "dist/Balatro-modded.love", help="the .love to build from")
    ap.add_argument("--out", type=Path, default=Path("/tmp/claude-501/bench-build"), help="where to write the test build")
    ap.add_argument("--runs", type=int, default=3)
    ap.add_argument("--port", type=int, default=0, help="default: first free port in 8791-8799")
    ap.add_argument("--gpu", choices=sorted(GPU_ARGS), default="metal", help="WebGL backend (default: metal)")
    ap.add_argument("--viewport", default="844x390", help="CSS size of the page. Default: an iPhone 14/15 in landscape")
    ap.add_argument("--dpr", type=float, default=2.0,
                    help="device pixel ratio. The shell caps it at 2, so an iPhone renders 1688x780 pixels")
    ap.add_argument("--settle", type=float, default=2.0, help="seconds to wait before each sampling window")
    ap.add_argument("--window", type=float, default=10.0, help="menu and round sampling window in seconds")
    ap.add_argument("--play-window", type=float, default=8.0, help="scoring sampling window in seconds")
    ap.add_argument("--lua-profile", action="store_true",
                    help="build with the Lua sampling profiler on (slows frames; for finding hot spots, not for numbers)")
    ap.add_argument("--load-timeout", type=float, default=300, help="seconds to wait for one load to finish")
    ap.add_argument("--json", type=Path, help="write raw results here (default: <build>/bench-results.json)")
    ap.add_argument("--label", default="", help="label stored in the JSON, for example 'baseline'")
    ap.add_argument("--hotspots", action="store_true",
                    help="add tests/bench/hotspots.lua: per-frame cost of hot functions plus microbenchmarks "
                         "(causes long frames; do not compare frame times with normal runs)")
    ap.add_argument("--extra-lua", type=Path, action="append", default=[],
                    help="extra Lua file to bake in; the build requires it (by file name) before the bench hook")
    ap.add_argument("--require", action="append", default=[],
                    help="Lua module to require before the bench hook, for example lovely_bake.perf_shims")
    ap.add_argument("--shims-off", default="",
                    help="comma list of perf_shims parts to turn off in the test build: format,copy,unlock,text "
                         "(adds tests/bench/shims_off.lua)")
    ap.add_argument("--fast-start", action="store_true",
                    help="add tests/fast_start.lua: skip the intro splash and the fixed menu waits. Off by default, "
                         "so load-time numbers stay comparable with RESULTS.md")
    ap.add_argument("--spin-ms", type=float, default=0,
                    help="busy-wait this many ms at the start of love.update in each round frame (test only)")
    args = ap.parse_args()
    width, height = (int(x) for x in args.viewport.lower().split("x"))

    if args.web:
        if args.fast_start:
            raise SystemExit("--fast-start needs a build: leave out --web")
        web = args.web
        if not has_hook(web):
            raise SystemExit(f"{web}/game.data has no bench.lua. Build without --web, or with "
                             "--extra-lua tests/bench/bench.lua --append-main \"require('bench')\".")
    else:
        web = args.out
        cfg = {"settle": args.settle, "window": args.window, "play_window": args.play_window}
        if args.lua_profile:
            cfg["profile"] = True
        if args.spin_ms:
            cfg["spin_ms"] = args.spin_ms
        extra = [(p, f"require('{p.stem}')") for p in args.extra_lua]
        if args.shims_off:
            parts = [x.strip() for x in args.shims_off.split(",") if x.strip()]
            bad = set(parts) - {"format", "copy", "unlock", "text"}
            if bad:
                raise SystemExit(f"--shims-off: unknown part(s) {sorted(bad)}")
            flags = ",".join(f"{x}=true" for x in parts)
            extra.append((HERE / "shims_off.lua", f"SHIMS_OFF={{{flags}}} require('shims_off')"))
        extra += [(None, f"require('{m}')") for m in args.require]
        if args.fast_start:  # the last entry is required first
            extra.append((ROOT / "tests/fast_start.lua", "require('fast_start')"))
        build(args.love, web, cfg, args.hotspots, extra)

    from playwright.sync_api import sync_playwright  # imported late so --help works without it

    port = args.port or free_port()
    base = f"http://127.0.0.1:{port}/"
    server = subprocess.Popen([sys.executable, str(ROOT / "web/serve.py"), str(web), str(port)],
                              stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    runs, errors, warmup, exe = [], [], None, None
    try:
        time.sleep(1)
        if server.poll() is not None:
            raise SystemExit(f"server on port {port} did not start")
        with sync_playwright() as pw:
            browser, exe = launch(pw, args.gpu)
            try:
                log(f"chromium {browser.version} ({exe}), flags {GPU_ARGS[args.gpu]}")
                ctx = browser.new_context(viewport={"width": width, "height": height}, device_scale_factor=args.dpr,
                                          service_workers="allow")
                ctx.add_init_script(path=str(HERE / "init.js"))
                log("service worker installed:", prime(ctx, base))
                for i in range(-1, args.runs):
                    # Load -1 is the warm-up: an empty save, so it makes a profile and
                    # closes the unlock popups a new profile shows. Not in the stats.
                    if i < 0:
                        clear_saves(ctx, base)
                    log("warm-up load (empty save)" if i < 0 else f"run {i + 1}/{args.runs}")
                    r = one_load(ctx, base, args.load_timeout)
                    if r["state"] != "done":
                        dump = Path(os.environ.get("BB_THREAD_STORAGE") or os.environ.get("TMPDIR") or "/tmp") / f"bench-failed-{int(time.time())}.json"
                        dump.write_text(json.dumps(r, indent=1))
                        msg = f"load {i + 1} ended as {r['state']} after {r['wall_s']} s (raw: {dump})"
                        if r.get("crash_log"):
                            msg += "\n" + "\n".join(r["crash_log"])
                        log(msg)
                        errors.append(msg)
                        continue
                    r["metrics"] = m = metrics(r)
                    # performance.now() read just after Lua's getTime(); a small positive
                    # offset confirms both use the same clock (ms since navigation).
                    r["clock_offset_ms"] = round(r["js_now_ms"] - r["result"]["lua_now_ms"])
                    if not (-50 <= r["clock_offset_ms"] <= 20000):
                        log(f"warning: clock offset {r['clock_offset_ms']} ms; load times are not since navigation")
                    log(f"  menu at {m.get('load_to_menu_ms')} ms; menu work p95 {m.get('menu_work_p95_ms')} ms; "
                        f"round work median {m.get('round_work_median_ms')} ms; heap {m.get('peak_wasm_heap_mb')} MB; "
                        f"clock offset {r['clock_offset_ms']} ms")
                    if i < 0:
                        warmup = r
                    else:
                        runs.append(r)
            finally:
                browser.close()
    finally:
        server.terminate()
        server.wait()

    if not runs:
        raise SystemExit("no successful runs:\n" + "\n".join(errors))
    runs_m = [r["metrics"] for r in runs]
    env = {k: runs[0].get(k) for k in ("webgl", "ua", "view", "sw_controlled")}
    env.update(gpu=args.gpu, chromium_flags=GPU_ARGS[args.gpu], executable=exe,
               renderer=(runs[0].get("hooked") or {}).get("renderer"), lua_profile=args.lua_profile,
               fast_start=args.fast_start)
    report = {"label": args.label, "web": str(web), "time": time.strftime("%Y-%m-%d %H:%M:%S"),
              "env": env, "summary": summary(runs_m), "runs": runs, "warmup": warmup, "errors": errors}
    jpath = args.json or (web / "bench-results.json")
    jpath.write_text(json.dumps(report, indent=1))

    print(f"## Benchmark: {args.label or web} ({len(runs)} runs, {len(errors)} failed)\n")
    print(f"Headless Chromium {env['ua'].split('HeadlessChrome/')[-1].split(' ')[0]}, flags {GPU_ARGS[args.gpu]}, "
          f"WebGL: {env['webgl']}; viewport {env['view']}; service worker controlled: {env['sw_controlled']}"
          + ("; Lua profiler ON (frame times inflated)" if args.lua_profile else "")
          + ("; FAST START (splash and menu waits skipped; load times not comparable)" if args.fast_start else "")
          + "\n")
    print(table(runs_m))
    if warmup:
        w = warmup["metrics"]
        print(f"\nWarm-up load from an empty save (not in the table): menu at {w.get('load_to_menu_ms')} ms, "
              f"{w.get('popups_closed')} popup(s) closed, heap {w.get('peak_wasm_heap_mb')} MB")
    print()
    print(profile_report(runs))
    for i, r in enumerate(runs):
        for h in r.get("hotspots") or []:
            print(f"\nHotspots, run {i + 1}, {h.get('phase')}: " + json.dumps(h, sort_keys=True))
    print(f"\nRaw data: {jpath}")
    if errors:
        print("\nFailed loads:\n" + "\n".join(errors))
        sys.exit(1)


if __name__ == "__main__":
    main()
