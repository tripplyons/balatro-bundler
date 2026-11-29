#!/usr/bin/env python3
"""Copy a built .love and append the self-test to the end of main.lua.

usage: make_test_love.py IN.love OUT.love
"""
import sys
import zipfile
from pathlib import Path

src, dst = sys.argv[1:3]
selftest = (Path(__file__).parent / "selftest.lua").read_bytes()
with zipfile.ZipFile(src) as zin, zipfile.ZipFile(dst, "w", zipfile.ZIP_DEFLATED) as zout:
    for info in zin.infolist():
        data = zin.read(info)
        if info.filename == "main.lua":
            data += b"\nrequire('selftest')\n"
        zout.writestr(info, data)
    zout.writestr("selftest.lua", selftest)
print("wrote", dst)
