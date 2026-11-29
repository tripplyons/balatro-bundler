"""Check the web packaging and love.js transforms against the local game and vendored runtimes.

Run with python3 tests/bench/build_transforms_check.py [path/to/game.love].
Requires Node and LuaJIT.
"""
import io
from pathlib import Path
import re
import subprocess
import sys
import zipfile

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "web"))
import build_pwa
import lovejs_patches


def check_startup_atlases(original, web):
    game = "game.lua"
    reset_files = build_pwa._ATLAS_RESET_FILES
    marker = b"shims.startup_atlas_pass"
    sources = {name: original.read(name) for name in (game, *reset_files)}
    assert marker + b"(self, false)" in web.read(game)
    for name in reset_files:
        assert marker + b"(G, true)" in web.read(name), name
    # A changed core atlas loop or an incompatible baked SMODS reset leaves
    # both passes on the original code path.
    for name, old, new in (
        (game, b'"x/BlindChips.png"', b'"x/custom-chips.png"'),
        (reset_files[-1], b"G:set_render_settings() -- restore originals", b"G:custom_render_settings() -- restore originals"),
    ):
        assert old in sources[name]
        modified = io.BytesIO()
        with zipfile.ZipFile(modified, "w") as changed:
            for entry, data in sources.items():
                changed.writestr(entry, data.replace(old, new, 1) if entry == name else data)
        with zipfile.ZipFile(modified) as changed:
            assert build_pwa.patch_atlas_passes(changed) == {}, name


def check_game(path):
    data, problems = build_pwa.convert_love(path, skip_unsupported=False, threads=False)
    assert not problems
    sound_manager = "engine/sound_manager.lua"
    with zipfile.ZipFile(path) as original, zipfile.ZipFile(io.BytesIO(data)) as web:
        check_startup_atlases(original, web)
        for item in original.infolist():
            if item.filename.lower().endswith((".ogg", ".mp3", ".png")):
                output = web.getinfo(item.filename)
                assert output.compress_type == zipfile.ZIP_STORED, item.filename
                assert output.CRC == item.CRC and output.file_size == item.file_size, item.filename
        source = original.read(sound_manager).decode()
        patched = web.read(sound_manager).decode()
        assert patched != source
        assert build_pwa.patch_sound_manager(source + source) == source + source
        assert build_pwa.patch_sound_manager("custom_loader()") == "custom_loader()"

    # Run the packaged sound thread. Its initial channel request ends the
    # loop, leaving its ordinary PLAY_SOUND and RESTART_MUSIC paths available.
    setup = """
package.loaded['love.audio'] = true
package.loaded['love.sound'] = true
package.loaded['love.system'] = true
local created = {}
local channel = {push = function() end, demand = function() return {type='kill'} end}
love = {
    system = {getOS = function() return 'Web' end},
    thread = {getChannel = function() return channel end},
    filesystem = {getDirectoryItems = function() return {'tap.ogg', 'music1.ogg', 'ignore.txt'} end},
    audio = {
        newSource = function(path, mode)
            created[#created + 1] = {path, mode}
            return {setVolume = function() end, setPitch = function() end}
        end,
        play = function() end,
    },
}
"""
    checks = """
assert(#created == 0 and SOURCES.tap and SOURCES.music1 and not SOURCES.ignore)
local args = {sound_code='tap', sound_settings={volume=100, game_sounds_volume=100, music_volume=100},
    dt=0.01, pitch_mod=1, desired_track='music1'}
PLAY_SOUND(args)
RESTART_MUSIC(args)
assert(#created == 2)
assert(created[1][1] == 'resources/sounds/tap.ogg' and created[1][2] == 'static')
assert(created[2][1] == 'resources/sounds/music1.ogg' and created[2][2] == 'stream')
"""
    subprocess.run(["luajit", "-"], input=setup + "\n(function()\n" + patched + "\nend)()\n" + checks,
                   text=True, check=True)


def check_lovejs(flavor):
    source = (ROOT / "web/lovejs" / flavor / "love.js").read_text()
    glue = lovejs_patches.patch(source, main=True)
    # Exercise the emitted draw functions with observable GL calls. These
    # functions are followed by another declaration in the pinned Emscripten output.
    names = ["_glVertexAttribPointerAdaptor"] + [
        "_emscripten_gl" + name for name in (
            "VertexAttribPointer", "EnableVertexAttribArray", "DisableVertexAttribArray", "DrawArrays", "DrawElements"
        )
    ]
    functions = []
    for name in names:
        match = re.search(r"function " + name + r"\([^)]*\)\{.*?\}(?=function )", glue)
        if not match:
            raise AssertionError(f"missing generated function {name} in {flavor}")
        functions.append(match.group())
    assert lovejs_patches.SAVE_DIRTY in glue
    test = Path(__file__).with_name("glue_checks.js").read_text()
    subprocess.run(["node", "-"], input="\n".join(functions) + "\n" + test.replace(
        "/* install save hooks */", lovejs_patches.SAVE_DIRTY), text=True, check=True)


if __name__ == "__main__":
    check_game(Path(sys.argv[1]) if len(sys.argv) > 1 else ROOT / "dist/Balatro-modded.love")
    for flavor in ("compat", "release"):
        check_lovejs(flavor)
    print("BUILD TRANSFORMS OK")
