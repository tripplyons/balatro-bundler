-- Paired in-load A/B for one draw function. Cross-load comparisons in this
-- browser carry about 0.3 ms of noise per round frame (the same build differs
-- between loads by that much), which hides changes smaller than that. This
-- probe instead runs two implementations of one function on alternating round
-- frames of a single load, so both see the same hand, jokers, and clock, and
-- prints the per-frame cost of each.
--
-- Build it into a bench copy and run one load:
--   python3 web/build_pwa.py --love dist/Balatro-modded.love --out /tmp/ab \
--     --extra-lua tests/fast_start.lua --extra-lua tests/bench/bench.lua \
--     --extra-lua tests/bench/abfunc.lua \
--     --append-main "require('fast_start') ABFUNC_CFG={} require('abfunc') \
--       BENCH_CFG={settle=0.3,window=4.0,play_window=0.4} require('bench')"
--   uv run --with playwright==1.64.0 python tests/bench/run_bench.py \
--     --web /tmp/ab --runs 1
-- The result is one "Hotspot, run 1, abfunc_card_draw" line: stock and plan
-- ms per frame, and delta_ms (plan minus stock). The window must outlast the
-- probe's 0.5 s settle plus ABFUNC_CFG.frames (60) frames per variant; at about
-- 50 frames per second, 4 s is enough.
--
-- Currently one pair is registered: smods' Card:draw as perf_shims captured it
-- against the same call with perf_shims' DrawStep plan (M.raw_card_draw and
-- M.fast_card_draw). Timing each call adds a fixed overhead to both variants,
-- so compare the delta, not the absolute cost.
local getTime = love.timer.getTime
local CFG = rawget(_G, "ABFUNC_CFG") or {}
local FRAMES = CFG.frames or 60 -- measured frames per variant
local FUNCTION = CFG.func or "card_draw"

local function json(v)
	local t = type(v)
	if t == "number" then
		if v ~= v or v == math.huge or v == -math.huge then return "null" end
		return string.format("%.6g", v)
	elseif t == "string" then
		return '"' .. v:gsub('[%c"\\]', " ") .. '"'
	elseif t == "boolean" then
		return tostring(v)
	elseif t == "table" then
		if #v > 0 then
			local parts = {}
			for i = 1, #v do parts[i] = json(v[i]) end
			return "[" .. table.concat(parts, ",") .. "]"
		end
		local parts = {}
		for k, x in pairs(v) do parts[#parts + 1] = json(tostring(k)) .. ":" .. json(x) end
		table.sort(parts)
		return "{" .. table.concat(parts, ",") .. "}"
	end
	return "null"
end

local function median(t)
	local c = {}
	for i = 1, #t do c[i] = t[i] end
	table.sort(c)
	local n = #c
	if n == 0 then return 0 end
	if n % 2 == 1 then return c[(n + 1) / 2] end
	return (c[n / 2] + c[n / 2 + 1]) / 2
end

local function mean(t)
	local s = 0
	for i = 1, #t do s = s + t[i] end
	return #t > 0 and s / #t or 0
end

local variants, order = {}, {}

local function add_variant(label, fn)
	variants[label] = { fn = fn, frames = {}, calls = 0 }
	order[#order + 1] = label
end

local phase, t0, frame_i, cur = "wait", 0, 0, 1
local acc, calls = 0, 0

local function make_hook()
	if FUNCTION ~= "card_draw" then return nil end
	local M = package.loaded["lovely_bake.perf_shims"]
	if type(M) ~= "table" or type(M.raw_card_draw) ~= "function" or type(M.fast_card_draw) ~= "function" then
		return nil
	end
	add_variant("stock", M.raw_card_draw)
	add_variant("plan", M.fast_card_draw)
	return function(self, layer)
		local v = variants[order[cur]]
		local t = getTime()
		local r = v.fn(self, layer)
		acc = acc + getTime() - t
		calls = calls + 1
		return r
	end
end

local function finish()
	local out = { phase = "abfunc_" .. FUNCTION, frames = FRAMES, order = order }
	for _, label in ipairs(order) do
		local v = variants[label]
		out[label .. "_ms_per_frame"] = mean(v.frames)
		out[label .. "_median_ms_per_frame"] = median(v.frames)
		out[label .. "_calls_per_frame"] = v.calls / math.max(#v.frames, 1)
	end
	if #order == 2 then
		local a, b = variants[order[1]], variants[order[2]]
		out.delta_mean_ms = mean(b.frames) - mean(a.frames)
		out.delta_median_ms = median(b.frames) - median(a.frames)
		out.delta_pct = out.delta_mean_ms / math.max(mean(a.frames), 1e-9) * 100
	end
	print("HOTSPOT " .. json(out))
end

local function fail(what)
	print("HOTSPOT " .. json({ phase = "abfunc_" .. FUNCTION, error = what }))
end

local function step()
	if not G or not G.STATES then return end
	if phase == "wait" then
		if G.STATE == G.STATES.SELECTING_HAND and G.hand and #G.hand.cards >= 5 then
			phase, t0 = "settle", getTime()
		end
	elseif phase == "settle" then
		if getTime() - t0 > 0.5 then
			local hook = make_hook()
			if not hook then
				phase = "done"
				return fail("perf_shims raw_card_draw/fast_card_draw not available")
			end
			Card.draw = hook
			phase, frame_i = "run", 0
		end
	elseif phase == "run" then
		-- The frame that just ended was drawn by `cur`; keep its total, then switch.
		local v = variants[order[cur]]
		if calls > 0 then
			v.frames[#v.frames + 1] = acc * 1000
			v.calls = v.calls + calls
		end
		acc, calls = 0, 0
		frame_i = frame_i + 1
		if frame_i >= FRAMES * #order then
			phase = "done"
			pcall(finish)
			return
		end
		cur = cur % #order + 1
	end
end

local inner_run = love.run
love.run = function(...)
	local frame = inner_run(...)
	if type(frame) ~= "function" then return end
	return function()
		local a, b = frame()
		if a == nil then pcall(step) end
		return a, b
	end
end
