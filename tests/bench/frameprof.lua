-- Test-only wall-clock profiler for round frames. Add it to a bench build:
--   uv run --with playwright==1.64.0 python tests/bench/run_bench.py --runs 1 \
--     --out /tmp/claude-501/rcpu-prof --extra-lua tests/bench/frameprof.lua
-- When the main menu appears it wraps every Lua function in the game's class
-- tables (Card, CardArea, UIBox, ...), in G.FUNCS, SMODS, JokerDisplay,
-- Cartomancer and Handy, and every global Lua function. In the round (hand
-- dealt) it times up to FRAMES frames with love.timer.getTime() and prints one
-- "HOTSPOT {json}" line (phase "frameprof_round"): per function the self time
-- (minus wrapped callees) and inclusive time (outermost call only) in ms per
-- frame, plus the time between Game:update's own timer_checkpoint() calls.
-- The sampling profiler in bench.lua counts VM instructions, which misses C
-- and JS time (fact #79); this one reads the clock.
-- Wrapping costs time on every call. "overhead_us_per_call" estimates it, so
-- frame totals here are inflated; compare shares, not absolute frame times.
-- Set FRAMEPROF_CFG = {phase = "scoring"} before require to profile the
-- scoring animation instead (the bench hook plays a hand after its window).

local getTime = love.timer.getTime
local CFG = rawget(_G, "FRAMEPROF_CFG") or {}
local FRAMES = CFG.frames or 90
local MAX_S = CFG.max_s or 7

local function json(v)
	local t = type(v)
	if t == "number" then
		if v ~= v or v == math.huge or v == -math.huge then return "null" end
		return string.format("%.5g", v)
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

local on = false
local acc = {}
local depth = 0
local child = {} -- child[d] = wrapped time spent in callees of the call at depth d
local seen = {}  -- raw function -> true, so a function shared by two tables is wrapped once
local nwrapped = 0
local text_changes = {}
local SKIP = { timer_checkpoint = true, error = true, assert = true, pcall = true, xpcall = true, require = true,
	setmetatable = true, getmetatable = true, type = true, tostring = true, tonumber = true, unpack = true, select = true,
	next = true, pairs = true, ipairs = true, print = true, load = true, loadstring = true, loadfile = true, dofile = true,
	run = true, errhand = true, errorhandler = true, threaderror = true }

local function make(raw, label)
	local a = acc[label]
	if not a then a = { self = 0, incl = 0, n = 0, d = 0 }; acc[label] = a end
	local function finish(t0, ...)
		local el = getTime() - t0
		local c = child[depth] or 0
		depth = depth - 1
		a.self = a.self + el - c
		a.d = a.d - 1
		if a.d == 0 then a.incl = a.incl + el end
		if depth > 0 then child[depth] = child[depth] + el end
		return ...
	end
	return function(...)
		if not on then return raw(...) end
		a.n = a.n + 1
		a.d = a.d + 1
		depth = depth + 1
		child[depth] = 0
		return finish(getTime(), raw(...))
	end
end

local function is_lua(f)
	local ok, info = pcall(debug.getinfo, f, "S")
	return ok and info and info.what == "Lua"
end

local function wrap(tbl, key, label)
	local raw = rawget(tbl, key)
	if type(raw) ~= "function" or seen[raw] or SKIP[key] or not is_lua(raw) then return end
	local w = make(raw, label)
	seen[raw], seen[w] = true, true
	rawset(tbl, key, w)
	nwrapped = nwrapped + 1
end

local function wrap_table(tbl, prefix, sep)
	if type(tbl) ~= "table" then return end
	local keys = {}
	for k, v in pairs(tbl) do
		if type(k) == "string" and type(v) == "function" then keys[#keys + 1] = k end
	end
	for _, k in ipairs(keys) do wrap(tbl, k, prefix .. sep .. k) end
end

-- Game:update calls timer_checkpoint(label, 'update') after each of its
-- phases; love.update resets it. Record the time between calls.
local sections, sec_last, sec_order = {}, nil, {}
local function checkpoint(label, kind, reset)
	G.PREV_GARB = G.PREV_GARB or 0
	if kind ~= "update" or not on then return end
	local now = getTime()
	if reset then sec_last = now; return end
	if sec_last and label then
		if not sections[label] then sections[label] = 0; sec_order[#sec_order + 1] = label end
		sections[label] = sections[label] + (now - sec_last)
	end
	sec_last = now
end

local function wrap_all()
	rawset(_G, "timer_checkpoint", checkpoint)
	local classes = { "Object", "Node", "Moveable", "Sprite", "AnimatedSprite", "DynaText", "UIBox", "UIElement",
		"CardArea", "Card", "Blind", "Back", "Tag", "Particles", "Card_Character", "Controller", "EventManager",
		"Event", "Game" }
	for _, name in ipairs(classes) do wrap_table(rawget(_G, name), name, ":") end
	wrap_table(G.FUNCS, "G.FUNCS", ".")
	for _, name in ipairs({ "SMODS", "JokerDisplay", "Cartomancer", "Handy", "PB_UTIL", "Paperback" }) do
		local t = rawget(_G, name)
		if type(t) == "table" then
			wrap_table(t, name, ".")
			for k, v in pairs(t) do
				if type(k) == "string" and type(v) == "table" and getmetatable(v) == nil then wrap_table(v, name .. "." .. k, ".") end
			end
		end
	end
	-- Sub-classes made by SMODS (SMODS.Center, SMODS.Joker, ...) carry calculate,
	-- update and loc_vars functions on the center tables; G.P_CENTERS entries hold them.
	for key, c in pairs(G.P_CENTERS or {}) do
		if type(c) == "table" then
			for _, m in ipairs({ "update", "calculate", "check_for_unlock", "loc_vars", "in_pool", "draw" }) do
				wrap(c, m, "P_CENTERS." .. tostring(key) .. "." .. m)
			end
		end
	end
	wrap_table(_G, "_G", ".")
	wrap_table(love, "love", ".")
	if love.graphics then
		wrap_table(love.graphics, "love.graphics", ".")
	end
	-- C functions the game calls often: wrapped by name, Lua or not.
	local function wrapc(tbl, key, label)
		local raw = rawget(tbl, key)
		if type(raw) ~= "function" or seen[raw] then return end
		local w = make(raw, label)
		seen[raw], seen[w] = true, true
		rawset(tbl, key, w)
		nwrapped = nwrapped + 1
	end
	wrapc(_G, "collectgarbage", "collectgarbage")
	wrapc(_G, "tostring", "tostring")
	wrapc(love.graphics, "newText", "love.graphics.newText (C)")
	-- Text object methods (C), through the shared metatable.
	local ok, txt = pcall(love.graphics.newText, love.graphics.getFont(), "x")
	local mt = ok and getmetatable(txt)
	if mt then
		local idx = type(rawget(mt, "__index")) == "table" and rawget(mt, "__index") or mt
		for _, k in ipairs({ "set", "setf", "add", "getWidth", "getHeight", "getDimensions", "clear" }) do
			wrapc(idx, k, "Text:" .. k .. " (C)")
		end
	end
	-- Which text elements change their string, per frame.
	local ut = rawget(UIElement, "update_text")
	if ut then
		rawset(UIElement, "update_text", function(self, ...)
			if not on then return ut(self, ...) end
			local before, hadd = self.config.prev_value, self.config.text_drawable
			local r = ut(self, ...)
			if self.config.prev_value ~= before or not hadd then
				local key = tostring(self.config.id) .. " ref=" .. tostring(self.config.ref_value) .. " " .. type(self.config.prev_value)
					.. (hadd and "" or " NEW_DRAWABLE") .. " '" .. tostring(self.config.text):sub(1, 30) .. "'"
				text_changes[key] = (text_changes[key] or 0) + 1
			end
			return r
		end)
	end
	for _, k in ipairs({ "draw", "push", "pop", "translate", "rotate", "scale", "setColor", "setShader",
		"rectangle", "polygon", "print", "setCanvas", "setBlendMode" }) do
		wrapc(love.graphics, k, "love.graphics." .. k .. " (C)")
	end
end

local function overhead()
	local raw = function(x) return x end
	local w = make(raw, "_calibration")
	local n = 20000
	local was = on
	on = true
	local t = getTime()
	for i = 1, n do w(i) end
	local wrapped = getTime() - t
	t = getTime()
	for i = 1, n do raw(i) end
	local plain = getTime() - t
	on = was
	acc._calibration = nil
	return (wrapped - plain) / n * 1e6
end

local function report(frames, wall, phase)
	local rows = {}
	for label, a in pairs(acc) do
		if a.n > 0 then rows[#rows + 1] = { label, a.self, a.incl, a.n } end
		a.self, a.incl, a.n = 0, 0, 0
	end
	local per = function(x) return math.floor(x / frames * 1e6 + 0.5) / 1000 end
	local calls = 0
	for _, r in ipairs(rows) do calls = calls + r[4] end
	table.sort(rows, function(a, b) return a[2] > b[2] end)
	local by_self = {}
	for i = 1, math.min(45, #rows) do
		local r = rows[i]
		by_self[i] = { r[1], per(r[2]), per(r[3]), math.floor(r[4] / frames * 10 + 0.5) / 10 }
	end
	table.sort(rows, function(a, b) return a[3] > b[3] end)
	local by_incl = {}
	for i = 1, math.min(60, #rows) do
		local r = rows[i]
		by_incl[i] = { r[1], per(r[3]), per(r[2]), math.floor(r[4] / frames * 10 + 0.5) / 10 }
	end
	local tc = {}
	for k, n in pairs(text_changes) do tc[#tc + 1] = { k, n } end
	table.sort(tc, function(a, b) return a[2] > b[2] end)
	local text_top = {}
	for i = 1, math.min(15, #tc) do text_top[i] = tc[i][1] .. " x" .. math.floor(tc[i][2] / frames * 10 + 0.5) / 10 .. "/frame" end
	text_changes = {}
	local micro = {}
	local font = G.LANG and G.LANG.font and G.LANG.font.FONT
	if font then
		local W = G.C.WHITE
		local function us(n, f)
			local t = getTime()
			for i = 1, n do f(i) end
			return math.floor((getTime() - t) / n * 1e7 + 0.5) / 10
		end
		micro.newText_colored_us = us(10, function() return love.graphics.newText(font, { W, "Score at least" }) end)
		micro.newText_plain_us = us(10, function() return love.graphics.newText(font, "Score at least") end)
		local txt = love.graphics.newText(font, { W, "Score at least" })
		micro.set_same_us = us(50, function() txt:set({ W, "Score at least" }) end)
		micro.set_alternate_us = us(50, function(i) txt:set({ W, i % 2 == 0 and "Reward: " or "Score at least" }) end)
		micro.newText_fresh_color_us = us(10, function() return love.graphics.newText(font, { { 1, 1, 1, 1 }, "Score at least" }) end)
		micro.newText_colored_again_us = us(10, function() return love.graphics.newText(font, { W, "Score at least" }) end)
		micro.white_mt = tostring(getmetatable(W)) .. " n=" .. #W .. " " .. tostring(W[1]) .. "," .. tostring(W[4])
		micro.getWidth_us = us(200, function() return font:getWidth("Score at least") end)
	end
	local S = package.loaded["lovely_bake.perf_shims"]
	if type(S) == "table" and type(S.text_reuse) == "table" then
		micro.text_reuse_reused, micro.text_reuse_made = S.text_reuse.reused, S.text_reuse.made
	end
	local sec = {}
	for i, l in ipairs(sec_order) do sec[i] = { l, per(sections[l]) } end
	print("HOTSPOT " .. json({
		phase = "frameprof_" .. phase, frames = frames, wall_ms_per_frame = per(wall),
		wrapped_functions = nwrapped, calls_per_frame = math.floor(calls / frames),
		overhead_us_per_call = math.floor(overhead() * 100 + 0.5) / 100,
		columns = "label, self ms/frame, inclusive ms/frame, calls/frame (by_incl: label, incl, self, calls)",
		by_self = by_self, by_incl = by_incl, sections = sec, text_changes = text_top, micro = micro,
	}))
end

local state, frames, t0 = "wait_menu", 0, nil
local want = CFG.phase or "round"
local function step()
	if not G or not G.STATES then return end
	local now = getTime()
	if state == "wait_menu" then
		if G.STATE == G.STATES.MENU and G.MAIN_MENU_UI and not G.OVERLAY_MENU then
			local t = getTime()
			wrap_all()
			print("FRAMEPROF wrapped " .. nwrapped .. " functions in " .. math.floor((getTime() - t) * 1000) .. " ms")
			state = "wait"
		end
	elseif state == "wait" then
		local ready
		if want == "scoring" then
			ready = G.STATE == G.STATES.HAND_PLAYED
		else
			ready = G.STATE == G.STATES.SELECTING_HAND and G.hand and #G.hand.cards >= 5
		end
		if ready then state, t0 = "settle", now end
	elseif state == "settle" then
		if now - t0 > (want == "scoring" and 0.3 or 1) then
			state, frames, t0, on = "run", 0, now, true
			for k in pairs(sections) do sections[k] = 0 end
			for _, a in pairs(acc) do a.self, a.incl, a.n = 0, 0, 0 end
		end
	elseif state == "run" then
		frames = frames + 1
		if frames >= FRAMES or now - t0 > MAX_S then
			on = false
			report(frames, now - t0, want)
			state = "done"
		end
	end
end

local inner_run = love.run
love.run = function(...)
	local frame = inner_run(...)
	if type(frame) ~= "function" then return frame end
	return function()
		depth = 0
		local a, b = frame()
		if a == nil then
			local ok, err = pcall(step)
			if not ok then print("HOTSPOT error " .. tostring(err)); state = "done"; on = false end
		end
		return a, b
	end
end
print("FRAMEPROF hooked")
