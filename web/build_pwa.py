#!/usr/bin/env python3
"""Turn dist/Balatro-modded.love into an offline web app (PWA) built on love.js.

usage: python3 web/build_pwa.py [--love PATH] [--out DIR] [--threads]

Steps:
  1. Rewrite every .lua file to Lua 5.1 syntax (web/lua51.py).
  2. Add the Lua 5.1 / love.js shims (web/runtime/*.lua).
  3. Package the result with love.js and add the PWA shell
     (index.html, service worker, manifest, icons).
"""
import argparse
import hashlib
import io
import json
import re
import shutil
import sys
import zipfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import lovejs_patches  # noqa: E402
import lua51  # noqa: E402
import shader_fixes  # noqa: E402

LOVEJS = HERE / "lovejs"
SHELL = HERE / "shell"
RUNTIME = HERE / "runtime"
COMPAT_LINE = 'require("lovely_bake.compat51") '
LATE_LINE = '\nrequire("lovely_bake.compat51_late")\n'
ICON_SOURCES = [
    Path.home() / "Library/Application Support/Steam/steamapps/common/Balatro/Balatro.app/Contents/Resources/GameIcon.icns",
    Path.home() / "Library/Application Support/Steam/steamapps/common/Balatro/Balatro.app/Contents/Resources/OS X AppIcon.icns",
]


def log(msg):
    print(msg, flush=True)


_LOOP = re.compile(r"for\s*\(\s*int\s+\w+\s*=\s*-?\s*(\w+)\s*;\s*\w+\s*[<>=!]+\s*-?\s*(\w+)")


def fix_glsl(text: str) -> tuple[str, int]:
    """WebGL 1 (GLSL ES 1.00) needs constant loop bounds. Make `int n = 4;`
    locals that are only used as loop bounds `const int n = 4;`."""
    names = {n for m in _LOOP.finditer(text) for n in m.groups() if not n.isdigit()}
    fixed = 0
    for n in sorted(names):
        decl = re.compile(r"(?<!const )\bint\s+" + n + r"\s*=\s*(-?\d+)\s*;")
        assigns = re.findall(r"\b" + n + r"\s*(?:[-+*/]?=(?!=)|\+\+|--)", text)
        if len(decl.findall(text)) == 1 and len(assigns) == 1:
            text = decl.sub(lambda m: f"const int {n} = {m.group(1)};", text)
            fixed += 1
    return text, fixed


_STORED_EXTS = (".png", ".ogg", ".mp3")

# engine/sound_manager.lua preloads all 80 resources/sounds/*.ogg synchronously
# on startup (473 ms inside love.load under coop_threads.lua), then MODULATE()
# immediately releases every non-playing source and RESTART_MUSIC() replaces
# all music sources on frame 1. Keep SOURCES[sound_code] = {} so RESTART_MUSIC,
# AMBIENT, and PLAY_SOUND find every key and create sources on demand.
_SOUND_PRELOAD = re.compile(
    r"for _, filename in ipairs\(sound_files\) do\r?\n"
    r"[ \t]*local extension = string\.sub\(filename, -4\)\r?\n"
    r"[ \t]*for i = 1, 1 do\r?\n"
    r"[ \t]*if extension == '\.ogg' then\r?\n"
    r"[ \t]*LOAD_CHANNEL:push\('audio file - '\.\.filename\)\r?\n"
    r"[ \t]*local sound_code = string\.sub\(filename, 1, -5\)\r?\n"
    r"[ \t]*local s = \{\r?\n"
    r"[ \t]*sound = love\.audio\.newSource\(\"resources/sounds/\"\.\.filename,string\.find\(sound_code,'music'\) and \"stream\" or 'static'\),\r?\n"
    r"[ \t]*filepath = \"resources/sounds/\"\.\.filename\r?\n"
    r"[ \t]*\}\r?\n"
    r"[ \t]*SOURCES\[sound_code\] = \{\}\r?\n"
    r"[ \t]*table\.insert\(SOURCES\[sound_code\], s\)\r?\n"
    r"[ \t]*s\.sound_code = sound_code\r?\n"
    r"[ \t]*s\.sound:setVolume\(0\)\r?\n"
    r"[ \t]*love\.audio\.play\(s\.sound\)\r?\n"
    r"[ \t]*s\.sound:stop\(\)\r?\n"
    r"[ \t]*end\r?\n"
    r"[ \t]*end\r?\n"
    r"[ \t]*end"
)

_SOUND_PRELOAD_REPL = (
    "for _, filename in ipairs(sound_files) do\n"
    "    local extension = string.sub(filename, -4)\n"
    "    if extension == '.ogg' then\n"
    "        local sound_code = string.sub(filename, 1, -5)\n"
    "        SOURCES[sound_code] = {}\n"
    "    end\n"
    "end"
)


def patch_sound_manager(text: str) -> str:
    new, n = _SOUND_PRELOAD.subn(_SOUND_PRELOAD_REPL, text)
    if n != 1:
        log(f"audio: found {n} standard preload loops, keeping the bundled sound manager")
        return text
    return new


_ATLAS_START = "    self:set_render_settings()\n\n    self:set_language()"
_ATLAS_RESET = (
    "        pre_inject_class = function(self)\n"
    "            G:set_render_settings() -- restore originals first in case a texture pack was disabled\n"
    "        end,"
)
_ATLAS_RESET_FILES = (
    "Mods/smods/src/game_object.lua",
    "lovely_bake/buffers/SMODS/_/src/game_object.lua",
)


def patch_atlas_passes(archive: zipfile.ZipFile) -> dict[str, bytes]:
    """Mark the two matching startup passes, or leave all sources untouched."""
    names = ("game.lua", *_ATLAS_RESET_FILES)
    if not all(name in archive.namelist() for name in names):
        return {}
    sources = {name: archive.read(name) for name in names}
    game = sources["game.lua"]
    render_settings = re.search(
        rb"^function Game:set_render_settings\(\)\n.*?^end\n(?=\nfunction Game:init_window\()",
        game, re.M | re.S,
    )
    # Fingerprint the known atlas loops and settings. Updated or patched
    # renderers fall back to their original image loading.
    if not render_settings or hashlib.sha256(render_settings[0]).hexdigest() != (
        "0eb6ff25cd5862b645b12226b9e693a66452fb2cd9e6d1bc733af3c0b435839a"
    ):
        return {}

    def marked_call(indent, owner, reset):
        return (
            f'{indent}local shims = package.loaded["lovely_bake.load_shims"]\n'
            f"{indent}if shims and shims.startup_atlas_pass then\n"
            f"{indent}    shims.startup_atlas_pass({owner}, {reset})\n"
            f"{indent}else\n"
            f"{indent}    {owner}:set_render_settings()\n"
            f"{indent}end"
        )

    if game.count(_ATLAS_START.encode()) != 1 or any(
        sources[name].count(_ATLAS_RESET.encode()) != 1 for name in _ATLAS_RESET_FILES
    ):
        return {}
    start = _ATLAS_START.replace("    self:set_render_settings()", marked_call("    ", "self", "false"))
    reset = _ATLAS_RESET.replace(_ATLAS_RESET.splitlines()[1], marked_call("            ", "G", "true"))
    return {
        "game.lua": game.replace(_ATLAS_START.encode(), start.encode()),
        **{name: sources[name].replace(_ATLAS_RESET.encode(), reset.encode()) for name in _ATLAS_RESET_FILES},
    }


def convert_love(src: Path, skip_unsupported: bool, threads: bool) -> tuple[bytes, list[str]]:
    out = io.BytesIO()
    problems, changed = [], 0
    with zipfile.ZipFile(src) as zin, zipfile.ZipFile(out, "w", zipfile.ZIP_DEFLATED, compresslevel=6) as zout:
        names = set(zin.namelist())
        if "lovely_bake/boot.lua" not in names:
            raise SystemExit(f"{src} is not a build_love.py output (no lovely_bake/boot.lua)")
        atlas_sources = patch_atlas_passes(zin)
        for info in zin.infolist():
            name = info.filename
            data = atlas_sources[name] if name in atlas_sources else zin.read(info)
            is_lua = name.endswith(".lua") or (
                name.startswith("lovely_bake/buffers/") and not name.endswith((".fs", ".vs", ".glsl", "/")))
            if is_lua:
                text = data.decode("utf-8", errors="surrogateescape")
                try:
                    new, notes = lua51.convert(text)
                except lua51.Unsupported as e:
                    problems.append(f"{name}: {e}")
                    new = text
                if new != text:
                    changed += 1
                if name == "main.lua":
                    if not new.startswith('require("lovely_bake.boot")'):
                        raise SystemExit("main.lua does not start with the bake boot line")
                    new = COMPAT_LINE + new + LATE_LINE
                elif name == "conf.lua":
                    new += (RUNTIME / "web_conf.lua").read_text()
                elif name == "engine/sound_manager.lua":
                    new = patch_sound_manager(new)
                data = new.encode("utf-8", errors="surrogateescape")
            elif name.endswith((".fs", ".vs", ".glsl")):
                orig = data.decode("utf-8", errors="surrogateescape")
                text, n = fix_glsl(orig)
                if n:
                    log(f"glsl: {name}: {n} loop bound(s) made const")
                if name.startswith("Mods/"):
                    text, notes = shader_fixes.fix(text)
                    if notes:
                        log(f"glsl: {name}: " + ", ".join(notes))
                if text != orig:
                    data = text.encode("utf-8", errors="surrogateescape")
            if name == "lovely_bake/thread_boot.lua":
                data = (RUNTIME / "thread_boot.lua").read_bytes()
            zi = zipfile.ZipInfo(name, date_time=info.date_time)
            if name.lower().endswith(_STORED_EXTS):
                zi.compress_type = zipfile.ZIP_STORED
                zout.writestr(zi, data)
            else:
                zi.compress_type = zipfile.ZIP_DEFLATED if name.endswith(".lua") else info.compress_type
                zout.writestr(zi, data, compresslevel=6)
        # Fixed timestamps keep the output, and so the version hash, the same
        # for the same input. A new hash makes phones download everything again.
        def add(name, data):
            zi = zipfile.ZipInfo(name, date_time=(2000, 1, 1, 0, 0, 0))
            zi.compress_type = zipfile.ZIP_DEFLATED
            zout.writestr(zi, data, compresslevel=6)
        for f in sorted(RUNTIME.glob("*.lua")):
            if f.name not in ("thread_boot.lua", "web_conf.lua"):
                add(f"lovely_bake/{f.name}", f.read_bytes())
        add("lovely_bake/web_build.lua", f"return {{ threads = {str(threads).lower()} }}\n")
    log(f"lua51: rewrote {changed} Lua files")
    if problems:
        msg = "lua51: cannot convert:\n  " + "\n  ".join(problems)
        if not skip_unsupported:
            raise SystemExit(msg + "\n(--skip-unsupported keeps these files unchanged)")
        log(msg)
    return out.getvalue(), problems


def icns_pngs(path: Path) -> dict[int, bytes]:
    """PNG images stored in a macOS .icns file, by width."""
    d = path.read_bytes()
    out, i = {}, 8
    while i + 8 <= len(d):
        n = int.from_bytes(d[i + 4:i + 8], "big")
        body = d[i + 8:i + n]
        if body[:8] == b"\x89PNG\r\n\x1a\n":
            out[int.from_bytes(body[16:20], "big")] = body
        i += max(n, 8)
    return out


def make_icons(out: Path) -> None:
    """icons/icon-{180,192,512}.png from the game's macOS icon (closest size >= target)."""
    icon_dir = out / "icons"
    icon_dir.mkdir(exist_ok=True)
    src = next((p for p in ICON_SOURCES if p.exists()), None)
    pngs = icns_pngs(src) if src else {}
    if not pngs:
        raise SystemExit("game icon not found; pass --game-dir or add an icon to ICON_SOURCES")
    for size in (180, 192, 512):
        best = min((w for w in pngs if w >= size), default=max(pngs))
        (icon_dir / f"icon-{size}.png").write_bytes(pngs[best])


def patch_game_js(text: str, meta: dict) -> str:
    text = text.replace("{{{create_file_paths}}}", "").replace("{{{metadata}}}", json.dumps(meta))
    # The service worker already keeps game.data offline. Skip love.js's second
    # copy in IndexedDB, which would double the storage use.
    old = "      openDatabase(\n"
    if old not in text:
        raise SystemExit("love.js game.js layout changed: openDatabase call not found")
    text = text.replace(old, "      (function(ok, fail) { fail('package cache disabled'); })(\n", 1)
    return no_heap_copy(text)


# file_packager's processPackageData copies all of game.data into the wasm heap
# (malloc), then hands MEMFS a view of that copy. MEMFS.write refuses to own a
# view of the heap (buffer.buffer === HEAP8.buffer sets canOwn = false), so it
# slices a second copy in JS anyway, and the heap copy is never read or freed.
# That costs about 70 MB of wasm heap that never shrinks. Hand MEMFS the
# downloaded bytes instead, which is what file_packager --no-heap-copy emits.
# MEMFS then owns them (canOwn = true) and file reads copy from them as before.
_HEAP_COPY = re.compile(
    r"var ptr = Module\['getMemory'\]\(byteArray\.length\);\s*"
    r"Module\['HEAPU8'\]\.set\(byteArray, ptr\);\s*"
    r"DataRequest\.prototype\.byteArray = Module\['HEAPU8'\]\.subarray\(ptr, ptr\s*\+\s*byteArray\.length\);")


def no_heap_copy(text: str) -> str:
    text, n = _HEAP_COPY.subn("DataRequest.prototype.byteArray = byteArray;", text)
    if n != 1:
        raise SystemExit(f"love.js game.js layout changed: game.data heap copy found {n} times, expected 1")
    if "getMemory" in text or "HEAPU8" in text:
        raise SystemExit("love.js game.js layout changed: another heap copy of game.data remains")
    return text


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--love", type=Path, default=HERE.parent / "dist/Balatro-modded.love")
    ap.add_argument("--out", type=Path, default=HERE.parent / "dist/web")
    ap.add_argument("--threads", action="store_true",
                    help="use the love.js build with pthreads (needs COOP/COEP; currently stalls while loading)")
    ap.add_argument("--memory", type=int, default=256 * 1024 * 1024,
                    help="initial wasm memory in bytes (it grows as needed)")
    ap.add_argument("--skip-unsupported", action="store_true")
    ap.add_argument("--extra-lua", type=Path, action="append", default=[],
                    help="add a Lua file to the game root (tests)")
    ap.add_argument("--append-main", default="", help="Lua code appended to main.lua (tests)")
    a = ap.parse_args()

    if not a.love.exists():
        raise SystemExit(f"{a.love} not found. Run build_love.py first.")
    data, _ = convert_love(a.love, a.skip_unsupported, threads=a.threads)
    if a.extra_lua or a.append_main:
        buf = io.BytesIO()
        with zipfile.ZipFile(io.BytesIO(data)) as zin, zipfile.ZipFile(buf, "w", zipfile.ZIP_DEFLATED) as zout:
            for info in zin.infolist():
                d = zin.read(info)
                if info.filename == "main.lua" and a.append_main:
                    d += ("\n" + a.append_main + "\n").encode()
                zout.writestr(info, d)
            for f in a.extra_lua:
                text = lua51.convert(f.read_text())[0]
                zout.writestr(zipfile.ZipInfo(f.name, date_time=(2000, 1, 1, 0, 0, 0)), text)
        data = buf.getvalue()

    flavor = LOVEJS / ("release" if a.threads else "compat")
    out = a.out
    if out.exists():
        shutil.rmtree(out)
    out.mkdir(parents=True)

    package_id = hashlib.sha256(data).hexdigest()[:12]
    meta = {
        "package_uuid": package_id,
        "remote_package_size": len(data),
        "files": [{"filename": "/game.love", "crunched": 0, "start": 0, "end": len(data), "audio": False}],
    }
    (out / "game.data").write_bytes(data)
    (out / "game.js").write_text(patch_game_js((LOVEJS / "game.js").read_text(), meta))
    (out / "love.js").write_text(lovejs_patches.patch((flavor / "love.js").read_text(), main=True))
    shutil.copy(flavor / "love.wasm", out / "love.wasm")
    if (flavor / "love.worker.js").exists():
        shutil.copy(flavor / "love.worker.js", out / "love.worker.js")
    make_icons(out)

    html = (SHELL / "index.html").read_text()
    html = html.replace("{{MEMORY}}", str(a.memory)).replace("{{THREADS}}", "true" if a.threads else "false")
    (out / "index.html").write_text(html)
    shutil.copy(SHELL / "manifest.webmanifest", out / "manifest.webmanifest")

    files = sorted(p.relative_to(out).as_posix() for p in out.rglob("*") if p.is_file())
    files = ["./"] + [f for f in files if f != "sw.js"]
    # The service worker cache name. It must change when any file changes,
    # or phones keep the old copy.
    h = hashlib.sha256()
    for f in files[1:]:
        h.update(f.encode() + b"\0" + (out / f).read_bytes())
    version = h.hexdigest()[:12]
    sw = (SHELL / "sw.js").read_text()
    sw = sw.replace("{{VERSION}}", version).replace("{{FILES}}", json.dumps(files, indent=2))
    (out / "sw.js").write_text(sw)
    total = sum(p.stat().st_size for p in out.rglob("*") if p.is_file())
    log(f"wrote {out} ({total / 1e6:.1f} MB, version {version})")


if __name__ == "__main__":
    main()
