#!/usr/bin/env python3
"""Run the gameplay self-test (or the pack test) in a web build in headless Chromium.

    uv run --with playwright==1.64.0 python tests/bench/selftest_web.py --build
    uv run --with playwright==1.64.0 python tests/bench/selftest_web.py DIR [--port 8792]

--build makes a test copy of dist/Balatro-modded.love (--love) in --out with
the current web/ code, tests/fast_start.lua and tests/<--lua>.lua, then runs
it. tests/fast_start.lua skips the intro splash and the fixed menu waits;
--real-delays leaves it out. With DIR it runs an existing build, made for
example with:

    python3 web/build_pwa.py --out DIR --extra-lua tests/selftest.lua \
        --append-main "require('selftest')"

It serves the build on 127.0.0.1, loads index.html from an empty profile,
prints the lines that start with --marker (default: SELFTEST), and exits 0
only on a "<marker> PASS" or a bare
"<marker> DONE" line with no page error. tests/bench/unlock_test.lua uses
--marker UNLOCKTEST.
"""
import argparse
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent.parent


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("web", type=Path, nargs="?", help="existing build to run (or use --build)")
    ap.add_argument("--build", action="store_true", help="build a test copy first, into --out")
    ap.add_argument("--lua", default="selftest", help="test driver for --build (tests/<name>.lua)")
    ap.add_argument("--love", type=Path, default=ROOT / "dist/Balatro-modded.love")
    ap.add_argument("--out", type=Path, help="build folder for --build (default: /tmp/claude-501/<lua>-web)")
    ap.add_argument("--real-delays", action="store_true",
                    help="with --build: leave out tests/fast_start.lua (keep the splash and menu waits)")
    ap.add_argument("--port", type=int, default=8792)
    ap.add_argument("--timeout", type=float, default=300, help="seconds (default 300)")
    ap.add_argument("--marker", help="line prefix to watch, for example UNLOCKTEST")
    a = ap.parse_args()
    a.marker = a.marker or a.lua.upper()
    if a.build:
        a.web = a.out or Path("/tmp/claude-501") / f"{a.lua}-web"
        fast = not a.real_delays
        cmd = [sys.executable, str(ROOT / "web/build_pwa.py"), "--love", str(a.love), "--out", str(a.web)]
        if fast:
            cmd += ["--extra-lua", str(ROOT / "tests/fast_start.lua")]
        cmd += ["--extra-lua", str(ROOT / f"tests/{a.lua}.lua"),
                "--append-main", ("require('fast_start') " if fast else "") + f"require('{a.lua}')"]
        print("$ " + " ".join(cmd), flush=True)
        if subprocess.run(cmd, cwd=ROOT, stdout=subprocess.DEVNULL).returncode:
            sys.exit("selftest_web: build failed")
    elif a.web is None:
        ap.error("give a build folder or --build")
    from playwright.sync_api import sync_playwright

    server = subprocess.Popen([sys.executable, str(ROOT / "web/serve.py"), str(a.web), str(a.port)],
                              stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    lines, errors, verdict = [], [], None
    try:
        import socket
        for _ in range(50):  # until the server accepts connections
            with socket.socket() as s:
                if s.connect_ex(("127.0.0.1", a.port)) == 0:
                    break
            if server.poll() is not None:
                sys.exit(f"selftest_web: server exited (port {a.port} in use?)")
            time.sleep(0.1)
        with sync_playwright() as pw:
            sys.path.insert(0, str(Path(__file__).resolve().parent))
            from run_bench import launch
            browser, _ = launch(pw, "metal")
            try:
                page = browser.new_page(viewport={"width": 844, "height": 390}, device_scale_factor=2)
                page.on("console", lambda m: lines.append(m.text))
                page.on("pageerror", lambda e: errors.append(str(e)))
                page.on("dialog", lambda d: (errors.append("dialog: " + d.message), d.dismiss()))
                page.goto(f"http://127.0.0.1:{a.port}/index.html", wait_until="commit")
                t0 = time.time()
                while time.time() - t0 < a.timeout and verdict is None:
                    page.wait_for_timeout(250)
                    for l in lines:
                        w = l.split()  # selftest.lua prints tab-separated fields
                        if w[:2] == [a.marker, "PASS"] or w == [a.marker, "DONE"]:
                            verdict = "PASS"
                        elif (w[:2] in ([a.marker, "FAIL"], [a.marker, "TIMEOUT"], [a.marker, "STUCK"],
                                        [a.marker, "ERROR"])
                              or (w[:2] == [a.marker, "DONE"] and len(w) > 2)
                              or "Oops! The game crashed" in l):
                            verdict = "FAIL"
            finally:
                browser.close()
    finally:
        server.terminate()
        server.wait()
    for l in lines:
        if l.startswith(a.marker) or "Oops" in l or "perf_shims" in l or l.startswith("FASTSTART"):
            print(l)
    for e in errors:
        print("PAGE ERROR:", e)
    print("RESULT:", verdict or "TIMEOUT")
    sys.exit(0 if verdict == "PASS" and not errors else 1)


if __name__ == "__main__":
    main()
