-- Test-only diagnostic for the perf hot spots in fact #66. Add it after the
-- bench hook:
--   python3 web/build_pwa.py --out DIR --extra-lua tests/bench/bench.lua \
--     --extra-lua tests/bench/hotspots.lua --append-main "require('bench') require('hotspots')"
-- run_bench.py --hotspots does this. The bench hook drives the game; this file
-- watches. On the menu and in the round it times a list of functions per frame
-- (outermost call only), then runs microbenchmarks in the real wasm Lua: the
-- compat51 string.format wrapper against raw format, coop_threads.tick, and one
-- check_for_unlock({type='min_hand_size'}). Microbenchmarks cause one long
-- frame, so never compare frame times from a --hotspots run with normal runs.
-- It prints one "HOTSPOT {json}" line per phase.

local getTime = love.timer.getTime
local FRAMES = 120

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
		local parts = {}
		if #v > 0 then
			for i = 1, #v do parts[i] = json(v[i]) end
			return "[" .. table.concat(parts, ",") .. "]"
		end
		for k, x in pairs(v) do parts[#parts + 1] = json(tostring(k)) .. ":" .. json(x) end
		table.sort(parts)
		return "{" .. table.concat(parts, ",") .. "}"
	end
	return "null"
end

-- Per-function accumulators, active only while `on` is true.
local on = false
local acc = {}
local function wrap(tbl, key, label)
	local raw = tbl and tbl[key]
	if type(raw) ~= "function" then return end
	local a = { ms = 0, n = 0 }
	acc[label] = a
	local depth = 0
	local function done(t, ...)
		depth = depth - 1
		if depth == 0 then a.ms = a.ms + (getTime() - t) * 1000 end
		return ...
	end
	tbl[key] = function(...)
		if not on then return raw(...) end
		a.n = a.n + 1
		depth = depth + 1
		if depth > 1 then return done(nil, raw(...)) end
		return done(getTime(), raw(...))
	end
end

local wrapped = false
local function wrap_all()
	if wrapped then return end
	wrapped = true
	wrap(_G, "check_for_unlock", "check_for_unlock")
	wrap(_G, "eval_card", "eval_card")
	wrap(_G, "copy_table", "copy_table")
	wrap(_G, "nuGC", "nuGC")
	wrap(string, "format", "string.format")
	if CardArea then
		wrap(CardArea, "update", "CardArea:update")
		wrap(CardArea, "handle_card_limit", "CardArea:handle_card_limit")
		wrap(CardArea, "count_property", "CardArea:count_property")
		wrap(CardArea, "draw", "CardArea:draw")
	end
	if Card then
		wrap(Card, "update", "Card:update")
		wrap(Card, "draw", "Card:draw")
		wrap(Card, "get_id", "Card:get_id")
	end
	if SMODS then
		wrap(SMODS, "get_enhancements", "SMODS.get_enhancements")
		wrap(SMODS, "has_enhancement", "SMODS.has_enhancement")
		wrap(SMODS, "calculate_context", "SMODS.calculate_context")
	end
	if Moveable then wrap(Moveable, "move", "Moveable:move") end
	wrap(_G, "modulate_sound", "modulate_sound")
	wrap(_G, "update_canvas_juice", "update_canvas_juice")
	if G.FUNCS then wrap(G.FUNCS, "tutorial_controller", "G.FUNCS.tutorial_controller") end
	if EventManager then wrap(EventManager, "update", "EventManager:update") end
	local ch = G.SOUND_MANAGER and G.SOUND_MANAGER.channel
	local chm = ch and getmetatable(ch)
	if chm and type(chm.__index) == "table" then wrap(chm.__index, "push", "Channel:push (runs the sound thread)") end
	if Game then wrap(Game, "update", "Game:update") end
	if love.update then wrap(love, "update", "love.update") end
	if love.draw then wrap(love, "draw", "love.draw") end
end

local function snapshot(frames)
	local out = {}
	for k, a in pairs(acc) do
		if a.n > 0 then
			out[k] = { ms_per_frame = math.floor(a.ms / frames * 1000 + 0.5) / 1000, calls_per_frame = math.floor(a.n / frames * 10 + 0.5) / 10 }
		end
		a.ms, a.n = 0, 0
	end
	return out
end

-- Time n calls of f; returns microseconds per call.
local function us(n, f, ...)
	local t = getTime()
	for _ = 1, n do f(...) end
	return math.floor((getTime() - t) / n * 1e7 + 0.5) / 10
end

local function upvalue(f, name)
	if type(f) ~= "function" then return nil end
	for i = 1, 60 do
		local n, v = debug.getupvalue(f, i)
		if not n then return nil end
		if n == name then return v end
	end
end

-- Bytes of decoded pixels behind the game's atlases (LOVE 11 keeps each
-- image's ImageData in the wasm heap). Mipmaps live only on the GPU.
local function atlas_bytes()
	local out, seen = { n = 0, mb = 0 }, {}
	for _, tname in ipairs({ "ASSET_ATLAS", "ANIMATION_ATLAS" }) do
		for _, a in pairs(G[tname] or {}) do
			local img = type(a) == "table" and a.image
			if img and not seen[img] and img.getPixelDimensions then
				seen[img] = true
				local w, h = img:getPixelDimensions()
				out.n = out.n + 1
				out.mb = out.mb + w * h * 4 / 1048576
			end
		end
	end
	out.mb = math.floor(out.mb * 10 + 0.5) / 10
	return out
end

-- PUC Lua check that the current string.format and copy_table give the same
-- results as the compat51 wrapper and Balatro's original.
local function equivalence(inner)
	local slow = upvalue(inner, "slow")
	local r = { format_cases = 0, format_mismatch = 0, copy_cases = 0, copy_mismatch = 0 }
	if slow then
		local t = {}
		local cases = {
			{ "%d", 1 }, { "%s", nil }, { "%s", true }, { "%s", t }, { "%s|%s", "a", nil }, { "%s %d", "a", 2 },
			{ "%s %s %s", 1, "b", false }, { "%s %s %s", 1, 2, 3 }, { "%d", "abc" }, { "%d" }, { "%s" },
			{ "%5s", nil }, { "%q", "a\nb" }, { "%s %s %s %s", "a", "b", "c", t }, { "plain" }, { "%d", "12" },
		}
		for _, c in ipairs(cases) do
			local n = table.maxn(c)
			local ok1, r1 = pcall(slow, unpack(c, 1, n))
			local ok2, r2 = pcall(inner, unpack(c, 1, n))
			r.format_cases = r.format_cases + 1
			if ok1 ~= ok2 or r1 ~= r2 then
				r.format_mismatch = r.format_mismatch + 1
				r.format_first_mismatch = tostring(r1) .. " / " .. tostring(r2)
			end
		end
	end
	local S = package.loaded["lovely_bake.perf_shims"]
	if type(S) == "table" and S.raw_copy_table then
		local function ser(v, depth)
			if type(v) ~= "table" then return type(v) .. ":" .. tostring(v) end
			if depth > 6 then return "deep" end
			local parts = {}
			for k, x in next, v do parts[#parts + 1] = ser(k, depth + 1) .. "=" .. ser(x, depth + 1) end
			local mt = getmetatable(v)
			return "{" .. table.concat(parts, ",") .. (mt and ("|mt" .. ser(mt, depth + 1)) or "") .. "}"
		end
		local samples = {}
		for _, c in ipairs(G.playing_cards or {}) do samples[#samples + 1] = c.ability end
		for k, v in pairs(G.P_CENTERS or {}) do
			if #samples > 300 then break end
			if type(v.config) == "table" then samples[#samples + 1] = v.config end
		end
		for _, v in ipairs(samples) do
			r.copy_cases = r.copy_cases + 1
			if ser(S.raw_copy_table(v), 0) ~= ser(copy_table(v), 0) then r.copy_mismatch = r.copy_mismatch + 1 end
		end
		local tbl = { m_steel = true }
		r.copy_table_raw_us = us(50000, S.raw_copy_table, tbl)
		r.copy_table_shim_us = us(50000, upvalue(copy_table, "raw") or copy_table, tbl)
	end
	return r
end

local function micro_menu()
	local r = {}
	local fmt = string.format
	-- The wrapper we time is whatever string.format is now (compat51's, or the
	-- perf_shims fast path), minus our own wrap() layer.
	local inner = upvalue(fmt, "raw") or fmt
	local raw = upvalue(inner, "raw_format") or upvalue(upvalue(inner, "slow") or inner, "raw_format")
	r.equivalence = equivalence(inner)
	r.atlases = atlas_bytes()
	r.format_wrapper_us = us(100000, inner, "Expected a table as parameter %d", 1)
	r.format_wrapper_2args_us = us(100000, inner, "%s:%d", "abc", 7)
	r.format_wrapper_nil_us = us(20000, inner, "%s", nil)
	if raw then
		r.format_raw_us = us(100000, raw, "Expected a table as parameter %d", 1)
		r.format_raw_2args_us = us(100000, raw, "%s:%d", "abc", 7)
	end
	local coop = package.loaded["lovely_bake.coop_threads"]
	if coop and coop.tick then r.coop_tick_us = us(20000, coop.tick) end
	r.texture_scaling = G and G.SETTINGS and G.SETTINGS.GRAPHICS and G.SETTINGS.GRAPHICS.texture_scaling
	r.lua_kb = math.floor(collectgarbage("count"))
	return r
end

local function micro_round()
	local r = {}
	local f = upvalue(check_for_unlock, "raw") or check_for_unlock
	r.check_for_unlock_min_hand_size_us = us(200, f, { type = "min_hand_size" })
	-- Same call with Balatro's copy_table and with the perf_shims one,
	-- alternated in this frame so machine load affects both alike.
	local S = package.loaded["lovely_bake.perf_shims"]
	if type(S) == "table" and S.raw_copy_table then
		local cur = copy_table
		local a, b = 0, 0
		for _ = 1, 5 do
			copy_table = S.raw_copy_table
			a = a + us(40, f, { type = "min_hand_size" })
			copy_table = S.copy_table
			b = b + us(40, f, { type = "min_hand_size" })
		end
		copy_table = cur
		r.check_for_unlock_with_raw_copy_table_us = a / 5
		r.check_for_unlock_with_shim_copy_table_us = b / 5
	end
	r.playing_cards = G.playing_cards and #G.playing_cards
	local locked = 0
	for _, c in pairs(G.P_CENTERS or {}) do if c.unlocked == false and c.check_for_unlock then locked = locked + 1 end end
	r.locked_centers_with_check = locked
	-- The ten most costly locked-center checks (each called 20 times). The
	-- game calls them anyway every frame with the same argument.
	local per = {}
	for _, c in ipairs(G.P_LOCKED or {}) do
		if not c.unlocked and type(c.check_for_unlock) == "function" then
			local t0 = getTime()
			for _ = 1, 20 do c:check_for_unlock({ type = "min_hand_size" }) end
			per[#per + 1] = { c.key or "?", (getTime() - t0) / 20 * 1e6 }
		end
	end
	table.sort(per, function(a, b) return a[2] > b[2] end)
	local sum = 0
	for _, p in ipairs(per) do sum = sum + p[2] end
	r.locked_checks_total_us = math.floor(sum)
	r.locked_checks_top = {}
	for i = 1, math.min(10, #per) do r.locked_checks_top[i] = per[i][1] .. " " .. math.floor(per[i][2]) .. "us" end
	if fetch_achievements then r.fetch_achievements_us = us(50, fetch_achievements) end
	local tg = G.playing_cards and G.playing_cards[1]
	if tg then
		r.get_id_us = us(2000, tg.get_id, tg)
		r.get_enhancements_us = us(2000, upvalue(SMODS.get_enhancements, "raw") or SMODS.get_enhancements, tg)
	end
	r.lua_kb = math.floor(collectgarbage("count"))
	return r
end

local phase, frames, t_phase = "wait_menu", 0, nil
local function step()
	if not G or not G.STATES then return end
	local now = getTime()
	if phase == "wait_menu" then
		if G.STATE == G.STATES.MENU and G.MAIN_MENU_UI and not G.OVERLAY_MENU then
			wrap_all()
			phase, t_phase = "menu_settle", now
		end
	elseif phase == "menu_settle" then
		if now - t_phase > 3 then phase, frames, on = "menu", 0, true end
	elseif phase == "menu" then
		frames = frames + 1
		if frames >= FRAMES then
			on = false
			local per = snapshot(frames)
			print("HOTSPOT " .. json({ phase = "menu", per_frame = per, micro = micro_menu() }))
			phase = "wait_round"
		end
	elseif phase == "wait_round" then
		if G.STATE == G.STATES.SELECTING_HAND and G.hand and #G.hand.cards >= 5 then
			phase, t_phase = "round_settle", now
		end
	elseif phase == "round_settle" then
		if now - t_phase > 3 then phase, frames, on = "round", 0, true end
	elseif phase == "round" then
		frames = frames + 1
		if frames >= FRAMES then
			on = false
			local per = snapshot(frames)
			print("HOTSPOT " .. json({ phase = "round", per_frame = per, micro = micro_round() }))
			phase = "done"
		end
	end
end

local inner_run = love.run
love.run = function(...)
	local frame = inner_run(...)
	if type(frame) ~= "function" then return frame end
	return function()
		local a, b = frame()
		if a == nil then
			local ok, err = pcall(step)
			if not ok then print("HOTSPOT error " .. tostring(err)); phase = "done"; on = false end
		end
		return a, b
	end
end
print("HOTSPOT hooked")
