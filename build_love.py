#!/usr/bin/env python3
"""Bundle a Lovely + Steamodded Balatro install into one .love file.

A phone LOVE runtime (for example LOVE for Android 11.5) cannot inject Lovely.
This script bakes Lovely's work into plain files:

* Patched game files come from Lovely's dump (Mods/lovely/dump) and replace
  the vanilla files from Balatro.love.
* Patched mod buffers (load(src, '=[SMODS ...]')) and patched Lovely modules
  are stored under lovely_bake/buffers and swapped in at load time.
* Lovely modules ([patches.module]) become package.preload entries.
* A `lovely` module and a love.filesystem-backed `nativefs` replace the
  native pieces. The mods ship inside the .love under Mods/.

The dump must match the current mods. Launch the modded game once after
changing mods, or pass --refresh-dump to let this script do it.
"""

from __future__ import annotations

import argparse
import json
import os
import signal
import subprocess
import sys
import re
import tempfile
import time
import tomllib
import zipfile
from pathlib import Path

HOME = Path.home()
DEFAULT_GAME_DIR = HOME / "Library/Application Support/Steam/steamapps/common/Balatro"
DEFAULT_MODS_DIR = HOME / "Library/Application Support/Balatro/Mods"
SCRIPT_DIR = Path(__file__).resolve().parent
RUNTIME_DIR = SCRIPT_DIR / "runtime"
LOVE_MODS = "Mods"  # mod directory inside the .love
SKIP_PARTS = {".git", ".github", ".vscode", ".idea", "__MACOSX", ".DS_Store"}

BOOT_LINE = 'require("lovely_bake.boot") '

# Applied after the dump. smods already carries the other mobile fixes
# (landscape, touch text input). Its mobile flags in globals.lua only cover
# Android and iOS; love.js reports "Web", so turn them on everywhere. The
# controller patch keeps touch controls on for mouse events too (love.js can
# send mouse moves on phones, and key presses select the mouse), but leaves a
# real mouse cursor visible.
MOBILE_PATCHES = {
    "globals.lua": [
        (
            "if love.system.getOS() == 'Android' or love.system.getOS() == 'iOS' then",
            "if true then -- every bundle uses the mobile UI",
        ),
    ],
    "engine/controller.lua": [
        ("    touch = false,\n", "    touch = true,\n"),
        ("    mouse = true,\n", "    mouse = false,\n"),
        (
            "function Controller:set_HID_flags(HID_type, button)",
            "function Controller:set_HID_flags(HID_type, button) "
            "local real_mouse = HID_type == 'mouse'; if real_mouse then HID_type = 'touch' end",
        ),
        (
            "        if self.HID.mouse then \n            love.mouse.setVisible(true)",
            "        if real_mouse then \n            love.mouse.setVisible(true)",
        ),
    ],
    "main.lua": [
        (
            "G.FPS_CAP = G.FPS_CAP or 500",
            "if not G.FPS_CAP and (love.system.getOS() == 'Android' or love.system.getOS() == 'iOS') then "
            "local _, _, _wf = love.window.getMode(); G.FPS_CAP = (_wf and _wf.refreshrate and _wf.refreshrate > 0) "
            "and _wf.refreshrate or 60 end G.FPS_CAP = G.FPS_CAP or 500",
        ),
    ],
}

# Drag areas to buy, sell, and use cards, ported from the official phone app.
# The mod has no license, so it is not stored in this repository: the build
# fetches this commit once into .cache/ and adds it to the bundle only. The
# desktop game's Mods folder stays as it is.
DRAG_MOD_URL = "https://github.com/eramdam/sticky-fingers.git"
DRAG_MOD_COMMIT = "4a73d330ccf6c1684d63292148db2745eaf368a6"
DRAG_MOD_IDS = {"eramdam.sticky-fingers", "Bmdragparts"}


def log(msg: str) -> None:
    print(msg, flush=True)


def fail(msg: str) -> None:
    print(f"error: {msg}", file=sys.stderr)
    sys.exit(1)


def skipped(rel: Path) -> bool:
    return any(p in SKIP_PARTS for p in rel.parts)


def active_mods(mods_dir: Path) -> list[Path]:
    blacklist: set[str] = set()
    bl = mods_dir / "lovely" / "blacklist.txt"
    if bl.exists():
        for line in bl.read_text(encoding="utf-8", errors="replace").splitlines():
            line = line.strip()
            if line and not line.startswith("#"):
                blacklist.add(line)
    mods = []
    for d in sorted(mods_dir.iterdir()):
        if not d.is_dir() or d.name == "lovely" or d.name.startswith("."):
            continue
        if (d / ".lovelyignore").exists() or d.name in blacklist:
            log(f"  skip disabled mod: {d.name}")
            continue
        mods.append(d)
    return mods


def mod_files(mod: Path):
    for root, dirs, files in os.walk(mod):
        dirs[:] = [x for x in dirs if x not in SKIP_PARTS]
        for f in files:
            p = Path(root) / f
            if not skipped(p.relative_to(mod)):
                yield p


def lovely_tomls(mod: Path) -> list[Path]:
    out = []
    if (mod / "lovely.toml").is_file():
        out.append(mod / "lovely.toml")
    if (mod / "lovely").is_dir():
        out += sorted((mod / "lovely").rglob("*.toml"))
    return out


def collect_modules(mods: list[Path]) -> list[dict]:
    modules: list[dict] = []
    seen: set[str] = set()
    for mod in mods:
        for toml_path in lovely_tomls(mod):
            try:
                data = tomllib.loads(toml_path.read_text(encoding="utf-8"))
            except Exception as e:  # noqa: BLE001
                log(f"  warn: cannot parse {toml_path}: {e}")
                continue
            for patch in data.get("patches", []):
                m = patch.get("module")
                if not m or m["name"] in seen:
                    continue
                seen.add(m["name"])
                source = m["source"].replace("\\", "/")
                if not (mod / source).is_file():
                    log(f"  warn: module {m['name']} source missing: {mod.name}/{source}")
                modules.append({
                    "name": m["name"],
                    "mod": mod.name,
                    "source": source,
                    "load_now": bool(m.get("load_now", False)),
                    "nativefs": source.lower().endswith("nativefs.lua"),
                })
    return modules


# ---------------------------------------------------------------------------
# Minimal Lovely patch engine, used only for buffers that Lovely patches but
# that are missing from the dump: the game's shader files (Lovely does not dump
# them) and buffers that were never loaded during the dump run (for example
# the crash handler). Supports pattern, regex, and copy patches. The dump stays
# the source of truth wherever it has the buffer.

def collect_patches(mods: list[Path]) -> list[dict]:
    """All pattern/regex/copy patches in Lovely's order (priority ascending)."""
    found = []
    order = 0
    for mod in mods:
        for toml_path in lovely_tomls(mod):
            try:
                data = tomllib.loads(toml_path.read_text(encoding="utf-8"))
            except Exception:  # noqa: BLE001
                continue
            prio = data.get("manifest", {}).get("priority", 0)
            for patch in data.get("patches", []):
                for kind in ("pattern", "regex", "copy"):
                    if kind in patch:
                        p = dict(patch[kind])
                        targets = p.get("target", [])
                        p["targets"] = targets if isinstance(targets, list) else [targets]
                        p.update(kind=kind, priority=prio, order=order, mod_path=mod,
                                 origin=f"{toml_path.relative_to(mod.parent)}")
                        found.append(p)
                        order += 1
    found.sort(key=lambda p: (p["priority"], p["order"]))
    return found


def _wild_re(pat: str) -> re.Pattern:
    out = ""
    for ch in pat:
        out += ".*" if ch == "*" else "." if ch == "?" else re.escape(ch)
    return re.compile(out + r"\Z", re.S)


def _payload_lines(payload: str, indent: str) -> list[str]:
    lines = payload.split("\n")
    if lines and lines[-1] == "":
        lines.pop()
    return [indent + l for l in lines]


def apply_pattern(text: str, p: dict) -> tuple[str, int]:
    lines = text.split("\n")
    pats = [_wild_re(l.strip()) for l in p["pattern"].strip("\n").split("\n")]
    times = p.get("times")
    out, i, hits = [], 0, 0
    while i < len(lines):
        window = lines[i:i + len(pats)]
        if (times is None or hits < times) and len(window) == len(pats) and all(
                r.match(l.strip()) for r, l in zip(pats, window)):
            hits += 1
            indent = re.match(r"[ \t]*", window[0]).group(0) if p.get("match_indent") else ""
            new = _payload_lines(p.get("payload", ""), indent)
            pos = p.get("position", "at")
            if pos == "before":
                out += new + window
            elif pos == "after":
                out += window + new
            else:
                out += new
            i += len(pats)
        else:
            out.append(lines[i])
            i += 1
    return "\n".join(out), hits


def _interp(template: str, m: re.Match) -> str:
    """Lovely payload interpolation: $name, ${name}, $1."""
    def sub(x):
        key = x.group(1) or x.group(2)
        try:
            v = m.group(int(key) if key.isdigit() else key)
        except IndexError:
            return ""  # like Rust regex expand: unknown group -> empty
        return v or ""
    return re.sub(r"\$\{(\w+)\}|\$(\w+)", sub, template)


def apply_regex(text: str, p: dict) -> tuple[str, int]:
    pat = re.compile(re.sub(r"\(\?<(\w+)>", r"(?P<\1>", p["pattern"]))
    pos = p.get("position", "at")
    root = p.get("root_capture")
    prepend = p.get("line_prepend", "")
    times = p.get("times")
    hits = 0
    out, last = [], 0
    for m in pat.finditer(text):
        if times is not None and hits >= times:
            break
        hits += 1
        payload = _interp(p.get("payload", ""), m)
        if prepend:
            pre = _interp(prepend, m)
            payload = "\n".join(pre + l if l.strip() else l for l in payload.split("\n"))
        g = 0
        if root is not None:
            key = str(root).lstrip("$")
            g = int(key) if key.isdigit() else key
        a, b = m.span(g)
        if pos == "before":
            repl_span, repl = (a, a), payload
        elif pos == "after":
            repl_span, repl = (b, b), payload
        else:
            repl_span, repl = (a, b), payload
        out.append(text[last:repl_span[0]])
        out.append(repl)
        last = repl_span[1]
    out.append(text[last:])
    return "".join(out), hits


def apply_copy(text: str, p: dict) -> tuple[str, int]:
    parts = []
    for src in p.get("sources", []):
        parts.append((p["mod_path"] / src).read_text(encoding="utf-8"))
    if "payload" in p:
        parts.append(p["payload"])
    blob = "\n".join(parts)
    if p.get("position", "append") == "prepend":
        return blob + "\n" + text, 1
    return text + "\n" + blob, 1


KIND_ORDER = {"copy": 0, "pattern": 1, "regex": 2}


def bake_undumped_buffer(name: str, text: str, patches: list[dict],
                         group_by_kind: bool = False) -> tuple[str, list[str]]:
    notes = []
    todo = [p for p in patches if name in p["targets"]]
    if group_by_kind:
        todo.sort(key=lambda p: KIND_ORDER[p["kind"]])  # stable: keeps priority order
    for p in todo:
        fn = {"pattern": apply_pattern, "regex": apply_regex, "copy": apply_copy}[p["kind"]]
        if "payload" in p:
            p = dict(p, payload=p["payload"].replace("{{lovely_hack:patch_dir}}", str(p["mod_path"])))
        text, n = fn(text, p)
        if n == 0:
            notes.append(f"no match in {name}: {p['origin']} {p.get('pattern', '')[:50]!r}")
    return text, notes


def mod_ids(mods: list[Path]) -> dict[str, Path]:
    """Map Steamodded mod ids (used in '=[SMODS id "file"]' buffers) to folders."""
    ids: dict[str, Path] = {}
    for mod in mods:
        if (mod / "version.lua").is_file() and (mod / "src" / "preflight").is_dir():
            ids["_"] = mod  # Steamodded's own files use the id "_"
        for j in mod.glob("*.json"):
            try:
                data = json.loads(j.read_text(encoding="utf-8"))
            except Exception:  # noqa: BLE001
                continue
            if isinstance(data, dict) and isinstance(data.get("id"), str):
                ids.setdefault(data["id"], mod)
    return ids


def drag_mod() -> Path:
    """Folder with the pinned Sticky Fingers commit, fetched on the first build."""
    dest = SCRIPT_DIR / ".cache" / DRAG_MOD_COMMIT[:12] / "sticky-fingers"
    if dest.is_dir():
        return dest
    log(f"  fetching {DRAG_MOD_URL} at {DRAG_MOD_COMMIT[:12]}")
    dest.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=dest.parent) as tmp:
        tree = Path(tmp) / "mod"
        for cmd in (["init", "-q", str(tree)],
                    ["-C", str(tree), "fetch", "-q", "--depth", "1", DRAG_MOD_URL, DRAG_MOD_COMMIT],
                    ["-C", str(tree), "checkout", "-q", DRAG_MOD_COMMIT]):
            if subprocess.run(["git", *cmd]).returncode:
                fail("cannot fetch the drag areas mod. Check the network, or pass --no-drag-areas.")
        try:
            tree.rename(dest)
        except OSError:
            if not dest.is_dir():  # another build may have finished first
                raise
    return dest


def newest_mtime(paths) -> tuple[float, Path | None]:
    best, which = 0.0, None
    for p in paths:
        t = p.stat().st_mtime
        if t > best:
            best, which = t, p
    return best, which


def refresh_dump(game_dir: Path, mods_dir: Path, timeout: float) -> None:
    """Launch the game through Lovely until smods finishes loading, then quit."""
    log_dir = mods_dir / "lovely" / "log"
    before = set(log_dir.glob("*.log")) if log_dir.exists() else set()
    env = dict(os.environ, DYLD_INSERT_LIBRARIES="liblovely.dylib")
    love_bin = game_dir / "Balatro.app/Contents/MacOS/love"
    log("  launching modded Balatro to regenerate the Lovely dump ...")
    proc = subprocess.Popen([str(love_bin)], cwd=game_dir, env=env,
                            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                            start_new_session=True)
    start = time.time()
    done = False
    try:
        while time.time() - start < timeout and proc.poll() is None:
            time.sleep(2)
            new = [p for p in log_dir.glob("*.log") if p not in before]
            if new and "Injected [INTERNAL]" in newest_mtime(new)[1].read_text(errors="replace"):
                done = True
                time.sleep(5)
                break
    finally:
        if proc.poll() is None:
            os.killpg(proc.pid, signal.SIGTERM)
            try:
                proc.wait(10)
            except subprocess.TimeoutExpired:
                os.killpg(proc.pid, signal.SIGKILL)
    if not done:
        fail("the modded game did not finish loading; check the newest log in Mods/lovely/log")
    log("  dump refreshed")


def load_dump(dump_dir: Path) -> list[tuple[str, Path]]:
    """Return (buffer_name, patched_file) for every dumped buffer."""
    out = []
    for meta in sorted(dump_dir.rglob("*.json")):
        try:
            name = json.loads(meta.read_text(encoding="utf-8"))["buffer_name"]
        except Exception:  # noqa: BLE001
            continue
        src = meta.with_suffix("") if meta.name.endswith(".json") else meta
        if src.is_file():
            out.append((name, src))
    return out


def lua_str(s: str) -> str:
    return json.dumps(s)  # JSON string escapes are valid Lua for this content


def build_index(buffers: dict[str, str], modules: list[dict], lovely_version: str) -> str:
    lines = ["-- Generated by build_love.py. Do not edit.", "return {",
             f"  mod_dir = {lua_str(LOVE_MODS)},",
             f"  lovely_version = {lua_str(lovely_version)},",
             "  buffers = {"]
    for name, path in sorted(buffers.items()):
        lines.append(f"    [{lua_str(name)}] = {lua_str(path)},")
    lines.append("  },")
    lines.append("  modules = {")
    for m in modules:
        lines.append(
            "    { name = %s, mod = %s, source = %s, load_now = %s, nativefs = %s },"
            % (lua_str(m["name"]), lua_str(m["mod"]), lua_str(m["source"]),
               str(m["load_now"]).lower(), str(m["nativefs"]).lower()))
    lines.append("  },")
    lines.append("}")
    return "\n".join(lines) + "\n"


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--game-dir", type=Path, default=DEFAULT_GAME_DIR)
    ap.add_argument("--mods-dir", type=Path, default=DEFAULT_MODS_DIR)
    ap.add_argument("--out", type=Path, default=SCRIPT_DIR / "dist" / "Balatro-modded.love")
    ap.add_argument("--identity", default="Balatro",
                    help="LOVE save identity (save folder name on the phone)")
    ap.add_argument("--refresh-dump", action="store_true",
                    help="launch the modded game through Lovely first to regenerate Mods/lovely/dump")
    ap.add_argument("--allow-stale-dump", action="store_true",
                    help="build even if mod files are newer than the dump")
    ap.add_argument("--no-drag-areas", action="store_true",
                    help="leave out the drag areas to buy, sell, and use cards")
    ap.add_argument("--refresh-timeout", type=float, default=180)
    args = ap.parse_args()

    game_love = args.game_dir / "Balatro.app/Contents/Resources/Balatro.love"
    mods_dir = args.mods_dir.resolve()
    dump_dir = mods_dir / "lovely" / "dump"
    if not game_love.is_file():
        fail(f"Balatro.love not found: {game_love}")
    if not (mods_dir / "smods").is_dir() and not any(mods_dir.glob("*/version.lua")):
        log("  warn: Steamodded not found in the mods dir")

    log("Collecting mods")
    mods = active_mods(mods_dir)
    log("  " + ", ".join(m.name for m in mods))

    if args.refresh_dump:
        refresh_dump(args.game_dir, mods_dir, args.refresh_timeout)

    if not (dump_dir / "main.lua").is_file():
        fail(f"no Lovely dump at {dump_dir}. Launch the modded game once, or pass --refresh-dump.")
    dump_time = (dump_dir / "main.lua").stat().st_mtime
    toml_time, toml_newest = newest_mtime(t for m in mods for t in lovely_tomls(m))
    src_time, src_newest = newest_mtime(p for m in mods for p in mod_files(m) if p.suffix == ".lua")
    newest, which = max((toml_time, toml_newest), (src_time, src_newest), key=lambda x: x[0])
    if newest > dump_time:
        msg = (f"the Lovely dump is older than {which}. Launch the modded game once, "
               "or pass --refresh-dump.")
        if args.allow_stale_dump:
            log(f"  warn: {msg}")
        else:
            fail(msg)

    log("Reading Lovely modules")
    modules = collect_modules(mods)
    for m in modules:
        log(f"  {m['name']:<32} {m['mod']}/{m['source']}"
            + ("  [load_now]" if m["load_now"] else "") + ("  [nativefs shim]" if m["nativefs"] else ""))

    log("Reading Lovely dump")
    dumped = load_dump(dump_dir)
    mods_abs = str(mods_dir)

    def rewrite(text: str) -> str:
        return text.replace(mods_abs + "/", LOVE_MODS + "/").replace(mods_abs, LOVE_MODS)

    with zipfile.ZipFile(game_love) as zf:
        game_names = set(zf.namelist())
    game_overrides: dict[str, str] = {}
    buffers: dict[str, str] = {}
    baked_files: dict[str, str] = {}
    skipped_buffers = []
    for name, path in dumped:
        text = rewrite(path.read_text(encoding="utf-8", errors="surrogateescape"))
        if name in game_names:
            game_overrides[name] = text
        elif name.startswith("=[love "):
            skipped_buffers.append(name)  # LOVE internals; boot.lua covers the known one
        elif name.startswith("="):
            rel = "lovely_bake/buffers/" + path.relative_to(dump_dir).as_posix()
            buffers[name] = rel
            baked_files[rel] = text
        else:
            skipped_buffers.append(name)
    log(f"  {len(game_overrides)} patched game files, {len(buffers)} patched mod buffers")
    for name in skipped_buffers:
        log(f"  note: not baked as a file: {name}")

    # Shaders: patched by Lovely through apply_patches(filename) but not dumped.
    patches = collect_patches(mods)
    targets = {t for p in patches for t in p["targets"]}
    shader_files = {n.rsplit("/", 1)[1]: n for n in game_names
                    if n.startswith("resources/shaders/") and n.endswith(".fs")}
    with zipfile.ZipFile(game_love) as zf:
        for short, full in sorted(shader_files.items()):
            if short not in targets:
                continue
            text, notes = bake_undumped_buffer(short, zf.read(full).decode("utf-8"), patches)
            rel = f"lovely_bake/buffers/shaders/{short}"
            buffers[short] = rel
            baked_files[rel] = text
            log(f"  baked shader patches: {short}")
            for n in notes:
                log(f"  warn: {n}")

    # Targets that were not loaded during the dump run (crash handler, unused
    # game threads): patch them with the minimal engine above.
    covered = set(buffers) | set(game_overrides) | {n for n, _ in dumped} | {"GLSL_ES_PATCHES.fs"}
    ids = mod_ids(mods)
    with zipfile.ZipFile(game_love) as zf:
        for t in sorted(targets - covered):
            m = re.fullmatch(r'=\[SMODS (\S+) "(.+)"\]', t)
            if t in game_names and t.endswith(".lua"):
                src, dest = zf.read(t).decode("utf-8"), None
            elif m and m.group(1) in ids and (ids[m.group(1)] / m.group(2)).is_file():
                src = (ids[m.group(1)] / m.group(2)).read_text(encoding="utf-8")
                dest = "lovely_bake/buffers/extra/" + ids[m.group(1)].name + "/" + m.group(2)
            else:
                log(f"  note: patch target not baked (mod not installed or never loaded): {t}")
                continue
            text, notes = bake_undumped_buffer(t, src, patches)
            text = rewrite(text)
            if dest is None:
                game_overrides[t] = text
            else:
                buffers[t] = dest
                baked_files[dest] = text
            log(f"  baked with fallback engine: {t}")
            for n in notes:
                log(f"  warn: {n}")

    # Mods added to the bundle only are not in the dump: apply their patches here.
    if args.no_drag_areas:
        pass
    elif DRAG_MOD_IDS & set(mod_ids(mods)):
        log("  drag areas: using the drag mod from the mods folder")
    else:
        extra = drag_mod()
        extra_patches = collect_patches([extra])
        with zipfile.ZipFile(game_love) as zf:
            for t in sorted({t for p in extra_patches for t in p["targets"]}):
                src = game_overrides.get(t) or zf.read(t).decode("utf-8")
                game_overrides[t], notes = bake_undumped_buffer(t, src, extra_patches)
                if notes:
                    fail("drag areas: " + "; ".join(notes) + ". Pass --no-drag-areas to build without them.")
        game_overrides["functions/misc_functions.lua"] += '\nrequire("lovely_bake.drag_areas")\n'
        mods.append(extra)
        log("  added drag areas (Sticky Fingers)")

    leftovers = [n for n, t in {**game_overrides, **baked_files}.items() if str(HOME) in t]
    for n in leftovers:
        log(f"  warn: {n} still contains a path under {HOME}")

    # main.lua: boot the Lovely replacement on line 1 (keeps line numbers).
    game_overrides["main.lua"] = BOOT_LINE + game_overrides["main.lua"]

    for fname, patches in MOBILE_PATCHES.items():
        text = game_overrides[fname]
        for old, new in patches:
            if old not in text:
                fail(f"mobile patch anchor not found in {fname}: {old!r}")
            text = text.replace(old, new, 1)
        game_overrides[fname] = text

    with zipfile.ZipFile(game_love) as zf:
        conf = game_overrides.get("conf.lua") or zf.read("conf.lua").decode("utf-8")
    anchor = "function love.conf(t)"
    if anchor not in conf:
        fail("conf.lua anchor not found")
    game_overrides["conf.lua"] = conf.replace(anchor, f"{anchor}\n\tt.identity = {lua_str(args.identity)}", 1)

    lovely_version = "0.0.0"
    vlog = sorted((mods_dir / "lovely" / "log").glob("*.log"))
    if vlog:
        for line in vlog[-1].read_text(errors="replace").splitlines()[:5]:
            if "Lovely " in line:
                lovely_version = line.split("Lovely ", 1)[1].split()[0]
                break

    out = args.out
    out.parent.mkdir(parents=True, exist_ok=True)
    tmp = out.with_suffix(".love.tmp")
    log(f"Writing {out}")
    count = 0
    with zipfile.ZipFile(tmp, "w", zipfile.ZIP_DEFLATED, compresslevel=6) as zout:
        with zipfile.ZipFile(game_love) as zin:
            for info in zin.infolist():
                if info.is_dir():
                    continue
                if info.filename in game_overrides:
                    zout.writestr(info.filename, game_overrides.pop(info.filename).encode("utf-8", "surrogateescape"))
                else:
                    zout.writestr(info.filename, zin.read(info))
                count += 1
        for name, text in game_overrides.items():  # files not in vanilla
            zout.writestr(name, text.encode("utf-8", "surrogateescape"))
            count += 1
        for mod in mods:
            for p in mod_files(mod):
                arc = f"{LOVE_MODS}/{mod.name}/{p.relative_to(mod).as_posix()}"
                zout.write(p, arc)
                count += 1
        for p in sorted(RUNTIME_DIR.glob("*.lua")):
            zout.write(p, f"lovely_bake/{p.name}")
            count += 1
        zout.writestr("lovely_bake/index.lua", build_index(buffers, modules, lovely_version))
        for rel, text in baked_files.items():
            zout.writestr(rel, text.encode("utf-8", "surrogateescape"))
            count += 1
    tmp.replace(out)
    log(f"Done: {count} files, {out.stat().st_size / 1e6:.1f} MB")


if __name__ == "__main__":
    main()
