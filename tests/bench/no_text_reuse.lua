-- A/B baseline helper: turn off perf_shims' text drawable reuse in a test build.
--   run_bench.py --extra-lua tests/bench/no_text_reuse.lua
-- Main.lua requires this after perf_shims loaded and before love.load, where
-- perf_shims would install the reuse. A filled M.text_reuse makes it skip.
local S = package.loaded["lovely_bake.perf_shims"]
assert(type(S) == "table" and S.install_text_reuse, "perf_shims with text reuse not loaded")
S.text_reuse = { disabled = true, reused = 0, made = 0 }
print("NO_TEXT_REUSE: perf_shims text reuse disabled")
