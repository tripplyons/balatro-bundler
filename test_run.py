#!/usr/bin/env python3
"""Launch a .love with a plain LOVE binary (no Lovely), capture output, stop after a timeout.

usage: test_run.py LOVE_BINARY GAME.love LOGFILE [SECONDS] [extra env K=V ...]
"""
import os
import signal
import subprocess
import sys
import time

love, game, logfile = sys.argv[1:4]
secs = float(sys.argv[4]) if len(sys.argv) > 4 else 60
env = dict(os.environ)
env.pop("DYLD_INSERT_LIBRARIES", None)
for kv in sys.argv[5:]:
    k, v = kv.split("=", 1)
    env[k] = v
with open(logfile, "w") as out:
    p = subprocess.Popen([love, game], stdout=out, stderr=subprocess.STDOUT, env=env, start_new_session=True)
    start = time.time()
    while time.time() - start < secs and p.poll() is None:
        time.sleep(1)
    code = p.poll()
    if code is None:
        os.killpg(p.pid, signal.SIGTERM)
        try:
            p.wait(10)
        except subprocess.TimeoutExpired:
            os.killpg(p.pid, signal.SIGKILL)
        print(f"stopped after {secs:.0f}s (pid {p.pid})")
    else:
        print(f"exited early with code {code} after {time.time() - start:.0f}s")
