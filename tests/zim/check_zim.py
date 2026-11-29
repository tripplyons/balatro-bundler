#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.10"
# dependencies = ["libzim>=3.4"]
# ///
"""Check that a .zim built by web/build_zim.py is valid and complete.

usage: uv run --python 3.12 tests/zim/check_zim.py [ZIM] [--fetch-tools] [--serve] [--port 8781]

1. zimcheck -A (openZIM zim-tools), when installed. --fetch-tools downloads it
   (see tests/zim/zimtools.py). Without it, this step is skipped with a note.
2. Reader checks with python-libzim: checksum, main page, the files the game
   needs and their mimetypes, USE_SW = false in index.html, no sw.js, game.data
   size equal to the size game.js expects, and game.data holding the baked game.
3. --serve: start kiwix-serve on 127.0.0.1:PORT, fetch every entry through
   /content/<book>/ and compare the bytes and Content-Type with the archive.
Exits non-zero on the first failed check.
"""
import argparse
import hashlib
import io
import json
import re
import subprocess
import sys
import time
import urllib.error
import urllib.request
import zipfile
from pathlib import Path

from libzim.reader import Archive

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import zimtools  # noqa: E402

REQUIRED = {
    "index.html": "text/html",
    "game.js": "application/javascript",
    "love.js": "application/javascript",
    "love.wasm": "application/wasm",
    "game.data": "application/octet-stream",
    "manifest.webmanifest": "application/manifest+json",
}


def ok(msg):
    print(f"  ok    {msg}", flush=True)


def fail(msg):
    print(f"  FAIL  {msg}", flush=True)
    sys.exit(1)


def entry_bytes(zim: Archive, path: str) -> bytes:
    return bytes(zim.get_entry_by_path(path).get_item().content)


def run_zimcheck(path: Path, allow_fetch: bool) -> None:
    print("zimcheck", flush=True)
    exe = zimtools.get("zimcheck", allow_fetch)
    if exe is None:
        print("  skip  zimcheck not installed (pass --fetch-tools, or set ZIMCHECK)", flush=True)
        return
    r = subprocess.run([str(exe), "-A", str(path)], capture_output=True, text=True)
    lines = (r.stdout + r.stderr).splitlines()
    for line in lines:
        if not line.startswith("[INFO]") and not line.startswith("  Verifying"):
            print(f"        {line}", flush=True)
    status = next((l for l in lines if "Overall Test Status" in l), "no status line")
    if r.returncode != 0:
        fail(f"zimcheck exit {r.returncode}: {status}")
    ok(f"{exe.name} -A: {status.split('] ')[-1]}")


def reader_checks(path: Path) -> Archive:
    print("reader (python-libzim)", flush=True)
    zim = Archive(path)
    if hasattr(zim, "check") and not zim.check():
        fail("archive checksum does not match")
    ok(f"checksum {zim.checksum}" if hasattr(zim, "checksum") else "opened")
    main = zim.main_entry.get_item().path
    if main != "index.html":
        fail(f"main page is {main}, not index.html")
    ok("main page index.html")
    for p, mime in REQUIRED.items():
        if not zim.has_entry_by_path(p):
            fail(f"missing {p}")
        got = zim.get_entry_by_path(p).get_item().mimetype
        if got != mime:
            fail(f"{p} mimetype {got}, want {mime}")
    ok("files and mimetypes: " + ", ".join(REQUIRED))
    if zim.has_entry_by_path("sw.js"):
        fail("sw.js is in the archive; Kiwix serves the files, so the .zim must not use a service worker")
    html = entry_bytes(zim, "index.html").decode()
    if "var USE_SW = false;" not in html or "var USE_SW = true;" in html:
        fail("index.html does not set USE_SW = false")
    ok("index.html: USE_SW = false, no sw.js")
    game_js = entry_bytes(zim, "game.js").decode()
    m = re.search(r'"remote_package_size":\s*(\d+)', game_js)
    data = entry_bytes(zim, "game.data")
    if not m or int(m.group(1)) != len(data):
        fail(f"game.js expects game.data of {m and m.group(1)} bytes, archive has {len(data)}")
    ok(f"game.data {len(data) / 1e6:.1f} MB, matches game.js")
    with zipfile.ZipFile(io.BytesIO(data)) as z:
        names = z.namelist()
        main_lua = z.read("main.lua").decode("utf-8", "replace")
    if "lovely_bake/boot.lua" not in names or 'require("lovely_bake.boot")' not in main_lua.splitlines()[0]:
        fail("game.data is not a baked build (no lovely_bake boot)")
    mods = sorted({n.split("/")[1] for n in names if n.startswith("Mods/") and n.count("/") >= 2})
    ok(f"game.data: {len(names)} files, mods: {', '.join(mods)}")
    meta = {k: bytes(zim.get_metadata(k)) for k in zim.metadata_keys}
    for k in ("Name", "Title", "Language", "Description", "Date"):
        if k not in meta:
            fail(f"metadata {k} missing")
    if not any(k.startswith("Illustration_48x48") for k in meta):
        fail("no 48x48 illustration")
    ok(f"metadata Name={meta['Name'].decode()} Date={meta['Date'].decode()}, illustration")
    return zim


def serve_checks(path: Path, zim: Archive, port: int, allow_fetch: bool) -> None:
    print("kiwix-serve", flush=True)
    exe = zimtools.get("kiwix-serve", allow_fetch)
    if exe is None:
        fail("kiwix-serve not installed (pass --fetch-tools, or set KIWIX_SERVE)")
    proc = subprocess.Popen([str(exe), "-i", "127.0.0.1", "-p", str(port), str(path)],
                            stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    base = f"http://127.0.0.1:{port}"
    try:
        for _ in range(50):
            try:
                cat = urllib.request.urlopen(base + "/catalog/v2/entries", timeout=2).read().decode()
                break
            except (urllib.error.URLError, ConnectionError):
                if proc.poll() is not None:
                    fail(f"kiwix-serve exited: {proc.stdout.read()}")
                time.sleep(0.2)
        else:
            fail(f"kiwix-serve did not answer on port {port}")
        m = re.search(r'href="(/content/[^"]+)"', cat)
        if not m:
            fail("kiwix-serve catalog has no content link")
        root = base + m.group(1).rstrip("/") + "/"
        ok(f"{exe.name} serves the book at {root}")
        n = 0
        for e in zim.iter_by_path():  # user entries (content namespace) only
            item = e.get_item()  # follows redirects
            with urllib.request.urlopen(root + e.path, timeout=30) as r:
                body, ctype = r.read(), r.headers.get("Content-Type", "")
            if hashlib.sha256(body).digest() != hashlib.sha256(bytes(item.content)).digest():
                fail(f"{e.path}: served bytes differ from the archive (toolbar injected?)")
            if ctype.split(";")[0] != item.mimetype:
                fail(f"{e.path}: served as {ctype}, archive says {item.mimetype}")
            n += 1
        ok(f"{n} entries served byte-identical with matching Content-Type (love.wasm: application/wasm)")
    finally:
        proc.terminate()
        proc.wait(5)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("zim", type=Path, nargs="?", default=HERE.parent.parent / "dist/Balatro-modded.zim")
    ap.add_argument("--fetch-tools", action="store_true", help="download zimcheck and kiwix-serve if missing")
    ap.add_argument("--serve", action="store_true", help="also check the files through kiwix-serve")
    ap.add_argument("--port", type=int, default=8781)
    a = ap.parse_args()
    if not a.zim.is_file():
        fail(f"{a.zim} not found")
    print(f"checking {a.zim} ({a.zim.stat().st_size / 1e6:.1f} MB)", flush=True)
    run_zimcheck(a.zim, a.fetch_tools)
    zim = reader_checks(a.zim)
    if a.serve:
        serve_checks(a.zim, zim, a.port, a.fetch_tools)
    print("ZIM CHECK PASS", flush=True)


if __name__ == "__main__":
    main()
