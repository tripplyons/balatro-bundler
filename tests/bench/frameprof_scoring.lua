-- Profile the scoring animation instead of the idle round. Pass it after frameprof.lua:
--   run_bench.py --extra-lua tests/bench/frameprof.lua --extra-lua tests/bench/frameprof_scoring.lua
-- run_bench.py requires the last --extra-lua first, so this sets the config
-- before frameprof.lua reads it.
FRAMEPROF_CFG = { phase = "scoring", frames = 120, max_s = 7 }
