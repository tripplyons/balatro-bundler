#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.10"
# dependencies = ["libzim>=3.4", "pillow"]
# ///
"""Pack the web app (dist/web from build_pwa.py) into one .zim file for Kiwix.

usage: uv run --python 3.12 web/build_zim.py [--web dist/web] [--out dist/Balatro-modded.zim]

To build the .zim from the current mods in one step, use `python3 build_all.py`.

Kiwix serves the files from the archive, so the copy in the .zim does not use
the service worker: index.html gets USE_SW = false and sw.js is left out.
"""
import argparse
import datetime
import hashlib
import io
import sys
from pathlib import Path

from libzim.writer import Compression, Creator, Hint, Item, StringProvider
from PIL import Image

HERE = Path(__file__).resolve().parent
SHELL = HERE / "shell"

MIMETYPES = {
    ".html": "text/html",
    ".js": "application/javascript",
    ".wasm": "application/wasm",
    ".data": "application/octet-stream",
    ".png": "image/png",
    ".webmanifest": "application/manifest+json",
}
# Already compressed (game.data is a zip archive) or too small to matter.
NO_COMPRESS = {".data", ".png"}


class FileItem(Item):
    def __init__(self, path: str, data: bytes, mimetype: str, compress: bool, front: bool = False):
        super().__init__()
        self.path, self.data, self.mimetype = path, data, mimetype
        self.hints = {Hint.COMPRESS: compress, Hint.FRONT_ARTICLE: front}

    def get_path(self):
        return self.path

    def get_title(self):
        return "Balatro" if self.path == "index.html" else ""

    def get_mimetype(self):
        return self.mimetype

    def get_contentprovider(self):
        return StringProvider(self.data)

    def get_hints(self):
        return self.hints


def zim_index_html(text: str) -> str:
    old = "var USE_SW = true;"
    if old not in text:
        raise SystemExit("index.html has no USE_SW switch; rebuild dist/web with the current build_pwa.py")
    text = text.replace(old, "var USE_SW = false;", 1)
    for slot, filename in (
        ("  /* ZIM_FULLSCREEN_STYLE */", "zim_fullscreen.css"),
        ("<!-- ZIM_FULLSCREEN_CONTROLS -->", "zim_fullscreen.html"),
        ("// ZIM_FULLSCREEN_SCRIPT", "zim_fullscreen.js"),
    ):
        # Older web builds already have these sections inline.
        if slot in text:
            text = text.replace(slot, (SHELL / filename).read_text().rstrip("\n"), 1)
    return text


def icon48(web: Path) -> bytes:
    img = Image.open(web / "icons/icon-192.png").convert("RGBA").resize((48, 48), Image.LANCZOS)
    buf = io.BytesIO()
    img.save(buf, "PNG")
    return buf.getvalue()


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--web", type=Path, default=HERE.parent / "dist/web")
    ap.add_argument("--out", type=Path, default=HERE.parent / "dist/Balatro-modded.zim")
    a = ap.parse_args()

    if not (a.web / "index.html").exists():
        raise SystemExit(f"{a.web}/index.html not found. Run web/build_pwa.py first.")
    files = sorted(p for p in a.web.rglob("*") if p.is_file() and p.name not in ("sw.js", ".DS_Store"))
    a.out.parent.mkdir(parents=True, exist_ok=True)
    a.out.unlink(missing_ok=True)

    with Creator(a.out).config_indexing(False, "eng").config_compression(Compression.zstd) as zim:
        zim.set_mainpath("index.html")
        seen: dict[bytes, str] = {}  # content hash -> first path with that content
        for p in files:
            rel = p.relative_to(a.web).as_posix()
            data = p.read_bytes()
            if rel == "index.html":
                data = zim_index_html(data.decode()).encode()
            mime = MIMETYPES.get(p.suffix)
            if not mime:
                raise SystemExit(f"no mimetype for {rel}")
            digest = hashlib.sha256(mime.encode() + b"\0" + data).digest()
            if digest in seen:
                # Identical files (build_pwa.py can reuse one icon for two sizes).
                # A redirect stores the bytes once; zimcheck warns about duplicates.
                zim.add_redirection(rel, "", seen[digest], {Hint.FRONT_ARTICLE: False})
                continue
            seen[digest] = rel
            zim.add_item(FileItem(rel, data, mime, p.suffix not in NO_COMPRESS, rel == "index.html"))
        zim.add_illustration(icon48(a.web), 48)
        for name, value in {
            "Name": "balatro-modded",
            "Title": "Balatro (modded)",
            "Description": "Balatro with Steamodded and mods, running on love.js",
            "Language": "eng",
            "Creator": "LocalThunk",
            "Publisher": "Personal build",
            "Date": datetime.date.today().isoformat(),
            "Tags": "_category:games;_pictures:yes;_videos:no;_details:yes",
        }.items():
            zim.add_metadata(name, value)

    print(f"wrote {a.out} ({a.out.stat().st_size / 1e6:.1f} MB, {len(files)} files)", flush=True)


if __name__ == "__main__":
    sys.exit(main())
