#!/usr/bin/env python3
"""Build dist/Balatro-modded.zim (for the Kiwix app) from the current mods.

usage: python3 build_all.py [--out dist/Balatro-modded.zim] [--stage DIR] [--keep-stage]
                            [--refresh-dump] [--allow-stale-dump] [--no-check]

Steps, each run as a separate process. The first step that fails stops the build
with a non-zero exit code, and the old .zim stays in place.
  1. build_love.py     -> STAGE/Balatro-modded.love
  2. web/build_pwa.py  -> STAGE/web
  3. web/build_zim.py  -> STAGE/Balatro-modded.zim (index.html gets USE_SW = false)
  4. tests/zim/check_zim.py on the staged .zim (zimcheck if installed, then libzim reader checks)
  5. move the staged .zim to --out

STAGE defaults to a temporary folder that is deleted at the end, unless --keep-stage
is set. A folder given with --stage is kept.
This command does not write dist/web or dist/Balatro-modded.love.
Steps 3 and 4 run python-libzim through `uv run --python 3.12`.
"""
import argparse
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent
UV_PY = ["uv", "run", "--quiet", "--python", "3.12"]


def step(n: int, title: str, cmd: list[str]) -> None:
    print(f"\n== step {n}: {title}\n$ {' '.join(map(str, cmd))}", flush=True)
    t0 = time.monotonic()
    try:
        r = subprocess.run([str(c) for c in cmd], cwd=ROOT)
    except FileNotFoundError as e:
        sys.exit(f"build_all: step {n} ({title}) could not start: {e}")
    if r.returncode != 0:
        sys.exit(f"build_all: step {n} ({title}) failed with exit code {r.returncode}")
    print(f"== step {n} ok ({time.monotonic() - t0:.1f} s)", flush=True)


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--out", type=Path, default=ROOT / "dist/Balatro-modded.zim")
    ap.add_argument("--stage", type=Path, help="staging folder (default: a new temporary folder)")
    ap.add_argument("--keep-stage", action="store_true", help="keep the staging folder")
    ap.add_argument("--refresh-dump", action="store_true", help="passed to build_love.py")
    ap.add_argument("--allow-stale-dump", action="store_true", help="passed to build_love.py")
    ap.add_argument("--no-check", action="store_true", help="skip step 4")
    a = ap.parse_args()

    if shutil.which("uv") is None:
        sys.exit("build_all: uv not found. Install it (brew install uv); it runs python-libzim.")
    stage = a.stage or Path(tempfile.mkdtemp(prefix="balatro-zim-"))
    stage.mkdir(parents=True, exist_ok=True)
    love, web, zim = stage / "Balatro-modded.love", stage / "web", stage / "Balatro-modded.zim"
    print(f"build_all: staging in {stage}", flush=True)
    t0 = time.monotonic()
    try:
        love_cmd = [sys.executable, "build_love.py", "--out", love]
        love_cmd += ["--refresh-dump"] * a.refresh_dump + ["--allow-stale-dump"] * a.allow_stale_dump
        step(1, "bake the .love from the current mods", love_cmd)
        step(2, "build the web app", [sys.executable, "web/build_pwa.py", "--love", love, "--out", web])
        step(3, "pack the .zim", UV_PY + ["web/build_zim.py", "--web", web, "--out", zim])
        if not a.no_check:
            step(4, "check the .zim", UV_PY + ["tests/zim/check_zim.py", zim])
        a.out.parent.mkdir(parents=True, exist_ok=True)
        shutil.move(str(zim), a.out)
    finally:
        if a.keep_stage or a.stage:
            print(f"build_all: kept {stage}", flush=True)
        else:
            shutil.rmtree(stage, ignore_errors=True)
    print(f"\nbuild_all: wrote {a.out} ({a.out.stat().st_size / 1e6:.1f} MB) in {time.monotonic() - t0:.0f} s",
          flush=True)


if __name__ == "__main__":
    main()
