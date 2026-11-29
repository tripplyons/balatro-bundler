-- Test-only benchmark hook for the web build. run_bench.py adds it with
--   --extra-lua tests/bench/bench.lua --append-main "require('bench')"
-- It runs at the end of main.lua, times the rest of the boot, waits for the
-- main menu, samples frames on the menu, starts a seeded run, selects the
-- small blind, samples frames with the hand dealt, plays a hand and samples
-- the scoring animation. It prints one "BENCH result {json}" line at the end.
--
-- Times come from love.timer.getTime(). In love.js it reads performance.now()
-- (seconds since navigation start); run_bench.py checks this offset.
--
-- Settings: set the global BENCH_CFG before require('bench'), for example
--   BENCH_CFG = { settle = 2, window = 10, play_window = 8 }

local getTime = love.timer.getTime
local T_MAIN_END = getTime()
local cfg = type(BENCH_CFG) == "table" and BENCH_CFG or {}
local SETTLE = cfg.settle or 2          -- seconds to wait before each window
local WINDOW = cfg.window or 10         -- menu and round sampling window, seconds
local PLAY_WINDOW = cfg.play_window or 8 -- scoring window after playing a hand
local TIMEOUT = cfg.timeout or 480      -- give up this many seconds after navigation
local SEED = cfg.seed or "BENCH1"
local PROFILE = cfg.profile             -- true: sample Lua functions in each window (slows frames)
-- Test only: busy-wait this many ms at the start of love.update in the named
-- window (cfg.spin_window, default "round"), to see how the frame interval
-- depends on CPU work before the draw.
local SPIN_MS = tonumber(cfg.spin_ms)
local SPIN_WINDOW = cfg.spin_window or "round"

-- Tiny JSON encoder (numbers, strings, booleans, arrays, string-keyed tables).
local function json(v)
	local t = type(v)
	if t == "number" then
		if v ~= v or v == math.huge or v == -math.huge then return "null" end
		if math.floor(v) == v and math.abs(v) < 1e15 then return string.format("%d", v) end
		return string.format("%.6g", v)
	elseif t == "string" then
		return '"' .. v:gsub('[%c"\\]', function(c)
			if c == '"' then return '\\"' elseif c == "\\" then return "\\\\" end
			return string.format("\\u%04x", c:byte())
		end) .. '"'
	elseif t == "boolean" then
		return tostring(v)
	elseif t == "table" then
		local parts = {}
		if #v > 0 or next(v) == nil then
			for i = 1, #v do parts[i] = json(v[i]) end
			return "[" .. table.concat(parts, ",") .. "]"
		end
		local keys = {}
		for k in pairs(v) do keys[#keys + 1] = tostring(k) end
		table.sort(keys)
		for _, k in ipairs(keys) do parts[#parts + 1] = json(k) .. ":" .. json(v[k]) end
		return "{" .. table.concat(parts, ",") .. "}"
	end
	return "null"
end

local function say(kind, data) print("BENCH " .. kind .. " " .. json(data)) end
local function ms(s) return math.floor(s * 1e5 + 0.5) / 100 end -- seconds -> ms, 2 decimals
local function luakb() return math.floor(collectgarbage("count")) end

local R = {
	cfg = { settle = SETTLE, window = WINDOW, play_window = PLAY_WINDOW, seed = SEED },
	marks = { main_end = ms(T_MAIN_END) }, -- ms since navigation start
	phases = {},                           -- boot_timer phases: { name, start_ms, dur_ms }
	prof = {},                             -- load-time cost by function
	windows = {},
	lua_kb = { main_end = luakb() },
}
local function mark(name) R.marks[name] = ms(getTime()) end

---------------------------------------------------------------------------
-- Load profile: wrap costly loaders until the main menu shows up. Only the
-- outermost call of each kind counts, so nested calls are not counted twice.
-- Buckets overlap (newImage reads a file), so they do not sum to the total.
---------------------------------------------------------------------------
local unpack = unpack or table.unpack
local profiling = true
local function wrap(tbl, key, bucket)
	local raw = tbl and tbl[key]
	if type(raw) ~= "function" then return end
	local b = { ms = 0, n = 0 }
	R.prof[bucket] = b
	local depth = 0
	tbl[key] = function(...)
		if not profiling or depth > 0 then return raw(...) end
		depth = depth + 1
		local t = getTime()
		local r = { pcall(raw, ...) }
		depth = depth - 1
		b.ms = b.ms + (getTime() - t) * 1000
		b.n = b.n + 1
		if not r[1] then error(r[2], 0) end
		return unpack(r, 2, table.maxn(r))
	end
end
wrap(love.graphics, "newImage", "love.graphics.newImage")
wrap(love.graphics, "newShader", "love.graphics.newShader")
wrap(love.graphics, "newCanvas", "love.graphics.newCanvas")
wrap(love.graphics, "newFont", "love.graphics.newFont")
wrap(love.graphics, "setNewFont", "love.graphics.setNewFont")
wrap(love.image, "newImageData", "love.image.newImageData")
wrap(love.audio, "newSource", "love.audio.newSource")
wrap(love.sound, "newSoundData", "love.sound.newSoundData")
wrap(love.filesystem, "read", "love.filesystem.read")
wrap(love.filesystem, "load", "love.filesystem.load")
wrap(love.filesystem, "getDirectoryItems", "love.filesystem.getDirectoryItems")
wrap(love.filesystem, "getInfo", "love.filesystem.getInfo")
wrap(_G, "load", "load")
wrap(_G, "loadstring", "loadstring")
wrap(_G, "require", "require")
wrap(_G, "boot_timer", "boot_timer (draws the loading bar)")
wrap(love.graphics, "present", "love.graphics.present")

-- Record boot_timer phase changes (Game:start_up and smods stages).
if type(boot_timer) == "function" then
	local raw_bt = boot_timer
	local last
	boot_timer = function(label, nxt, progress)
		local t = getTime()
		if last then last.dur_ms = ms(t) - last.start_ms end
		last = { name = tostring(nxt), start_ms = ms(t) }
		R.phases[#R.phases + 1] = last
		local r = { raw_bt(label, nxt, progress) }
		return unpack(r)
	end
	R.close_phase = function()
		if last and not last.dur_ms then last.dur_ms = ms(getTime()) - last.start_ms end
	end
end

-- Count shader compiles across the whole run (not only the load).
local shader_count = 0
do
	local raw = love.graphics.newShader
	love.graphics.newShader = function(...)
		shader_count = shader_count + 1
		return raw(...)
	end
end

---------------------------------------------------------------------------
-- Optional Lua profiler (cfg.profile). A count hook fires every 1000 VM
-- instructions and charges the time since the last hook to the running Lua
-- function, so time in C functions (love.graphics.*) goes to their Lua caller.
---------------------------------------------------------------------------
-- "self" charges the function running at the hook; "incl" charges every
-- distinct function on the stack (up to 40 levels), like a call-tree total.
local prof_acc, prof_incl, prof_last
local function fkey(info)
	return (info.short_src or "?") .. ":" .. (info.linedefined or 0) .. " " .. (info.name or "?")
end
local function prof_hook()
	local t = getTime()
	local dt = t - prof_last
	local info = debug.getinfo(2, "Sn")
	if info then
		local key = fkey(info)
		prof_acc[key] = (prof_acc[key] or 0) + dt
		local seen = { [key] = true }
		prof_incl[key] = (prof_incl[key] or 0) + dt
		for level = 3, 42 do
			local up = debug.getinfo(level, "Sn")
			if not up then break end
			if up.what ~= "C" then
				local k = fkey(up)
				if not seen[k] then
					seen[k] = true
					prof_incl[k] = (prof_incl[k] or 0) + dt
				end
			end
		end
	end
	prof_last = getTime()
end
local function start_profile()
	prof_acc, prof_incl, prof_last = {}, {}, getTime()
	debug.sethook(prof_hook, "", 1000)
end
local function top_of(acc, total, n)
	local list = {}
	for k, v in pairs(acc) do list[#list + 1] = { k, v } end
	table.sort(list, function(a, b) return a[2] > b[2] end)
	local top = {}
	for i = 1, math.min(n, #list) do
		top[i] = { fn = list[i][1], ms = ms(list[i][2]), pct = math.floor(list[i][2] / total * 1000 + 0.5) / 10 }
	end
	return top
end
local function stop_profile()
	debug.sethook()
	local total = 0
	for _, v in pairs(prof_acc) do total = total + v end
	if total <= 0 then return nil end
	return { total_ms = ms(total), top = top_of(prof_acc, total, 30), incl = top_of(prof_incl, total, 40) }
end

---------------------------------------------------------------------------
-- Frame sampling
---------------------------------------------------------------------------
local win -- current window: { name, t0, intervals = {}, work = {}, lua_max }
local function start_window(name, length)
	win = { name = name, t0 = getTime(), length = length, intervals = {}, work = {}, upd = {}, drw = {},
		gstats = {}, lua_max = 0, gc_kb0 = luakb() }
	if PROFILE then start_profile() end
end

local function pct(sorted, p)
	if #sorted == 0 then return nil end
	local i = math.max(1, math.min(#sorted, math.ceil(p * #sorted)))
	return sorted[i]
end

local function summarize(list)
	local s = {}
	for i, v in ipairs(list) do s[i] = v end
	table.sort(s)
	local sum = 0
	for _, v in ipairs(s) do sum = sum + v end
	return {
		n = #s,
		median_ms = s[1] and ms(pct(s, 0.5)),
		p95_ms = s[1] and ms(pct(s, 0.95)),
		p99_ms = s[1] and ms(pct(s, 0.99)),
		max_ms = s[1] and ms(s[#s]),
		mean_ms = s[1] and ms(sum / #s),
	}
end

-- Median and max of each love.graphics.getStats() field over the window.
local function summarize_stats(list)
	local keys, out = {}, {}
	for _, st in ipairs(list) do for k in pairs(st) do keys[k] = true end end
	for k in pairs(keys) do
		local v = {}
		for _, st in ipairs(list) do if type(st[k]) == "number" then v[#v + 1] = st[k] end end
		table.sort(v)
		if v[1] then out[k] = { median = pct(v, 0.5), max = v[#v], min = v[1] } end
	end
	out.n = #list
	return out
end

local function end_window()
	local w = win
	win = nil
	w.gfx = summarize_stats(w.gstats)
	local dur = getTime() - w.t0
	R.windows[w.name] = {
		t0_ms = ms(w.t0),
		t1_ms = ms(getTime()),
		seconds = math.floor(dur * 100 + 0.5) / 100,
		fps = math.floor(#w.intervals / dur * 10 + 0.5) / 10,
		-- Time between frame starts. On the web this follows requestAnimationFrame,
		-- so it cannot go below the display interval (16.7 ms at 60 Hz).
		frame = summarize(w.intervals),
		-- CPU time the main thread spent inside one frame (events, update, draw,
		-- present). This is the number to cut; it shows headroom below vsync.
		work = summarize(w.work),
		update = summarize(w.upd),  -- love.update alone (game logic, events, animation)
		draw = summarize(w.drw),    -- love.draw alone (building draw calls)
		gfx = w.gfx,                -- love.graphics.getStats() per frame: median, max
		profile = PROFILE and stop_profile() or nil,
		lua_kb_max = w.lua_max,
		lua_kb_start = w.gc_kb0,
	}
end

---------------------------------------------------------------------------
-- Driver: a small state machine run after each frame.
---------------------------------------------------------------------------
local step, step_t = "wait_menu", nil
local function goto_step(s) step, step_t = s, getTime() end
local function since() return getTime() - (step_t or getTime()) end
local done = false

local function finish(status, extra)
	if done then return end
	done = true
	profiling = false
	R.status = status
	R.extra = extra
	R.shaders_compiled = shader_count
	R.lua_kb.finish = luakb()
	R.marks.finish = ms(getTime())
	R.lua_now_ms = ms(getTime())
	for _, b in pairs(R.prof) do b.ms = math.floor(b.ms * 10 + 0.5) / 10 end
	R.close_phase = nil
	say("result", R)
	print("BENCH done " .. status)
end

local function locked() return G.CONTROLLER and G.CONTROLLER.locked end

local function tick()
	if done or not G or not G.STATES then return end
	if getTime() > TIMEOUT then
		return finish("timeout", { step = step, state = G.STATE })
	end
	if step == "wait_menu" then
		if G.STATE == G.STATES.MENU and not R.marks.menu_state then
			-- Game:main_menu() ran: the splash is over and the title cards fly in.
			-- The menu buttons follow after a fixed 4 s event delay.
			mark("menu_state")
			if win and win.name == "splash" then end_window() end
		end
		if G.OVERLAY_MENU and not locked() and G.FUNCS.exit_overlay_menu and G.STATE == G.STATES.MENU then
			G.FUNCS.exit_overlay_menu() -- unlock popups on a new profile
			R.popups_closed = (R.popups_closed or 0) + 1
			R.marks["popup_" .. R.popups_closed] = ms(getTime())
		elseif G.STATE == G.STATES.MENU and G.MAIN_MENU_UI and not G.OVERLAY_MENU then
			mark("menu")
			R.lua_kb.menu = luakb()
			profiling = false
			if R.close_phase then R.close_phase() end
			say("menu", { ms = R.marks.menu })
			goto_step("menu_settle")
		end
	elseif step == "menu_settle" then
		if G.OVERLAY_MENU and not locked() and G.FUNCS.exit_overlay_menu then
			G.FUNCS.exit_overlay_menu() -- late popups
			R.popups_closed = (R.popups_closed or 0) + 1
		end
		if since() >= SETTLE and not G.OVERLAY_MENU then
			start_window("menu", WINDOW)
			goto_step("menu_sample")
		end
	elseif step == "menu_sample" then
		if since() >= WINDOW then
			end_window()
			mark("run_start")
			G.FUNCS.start_run(nil, { stake = 1, seed = SEED })
			goto_step("wait_blind")
		end
	elseif step == "wait_blind" then
		if G.STATE == G.STATES.BLIND_SELECT and G.blind_select_opts and not locked() then
			local opt = G.blind_select_opts.small
			local btn = opt and opt:get_UIE_by_ID("select_blind_button")
			if btn then
				mark("blind_select")
				G.FUNCS.select_blind(btn)
				goto_step("wait_hand")
			end
		end
	elseif step == "wait_hand" then
		if G.STATE == G.STATES.SELECTING_HAND and G.hand and #G.hand.cards >= 5 and not locked() then
			mark("hand_dealt")
			goto_step("round_settle")
		end
	elseif step == "round_settle" then
		if since() >= SETTLE then
			start_window("round", WINDOW)
			goto_step("round_sample")
		end
	elseif step == "round_sample" then
		if since() >= WINDOW then
			end_window()
			if G.STATE == G.STATES.SELECTING_HAND and not locked() then
				for i = 1, 5 do G.hand:add_to_highlighted(G.hand.cards[i], true) end
				G.FUNCS.play_cards_from_highlighted()
				mark("hand_played")
				start_window("scoring", PLAY_WINDOW)
				goto_step("scoring_sample")
			else
				finish("ok", { note = "hand not playable; scoring window skipped", state = G.STATE })
			end
		end
	elseif step == "scoring_sample" then
		if since() >= PLAY_WINDOW then
			end_window()
			R.chips = G.GAME and tostring(G.GAME.chips)
			finish("ok")
		end
	end
end

-- Time love.update and love.draw separately while a window is open.
for _, pair in ipairs({ { "update", "upd" }, { "draw", "drw" } }) do
	local name, field = pair[1], pair[2]
	local raw = love[name]
	if raw then
		love[name] = function(...)
			if not win then return raw(...) end
			local t = getTime()
			if SPIN_MS and name == "update" and win.name == SPIN_WINDOW then
				local stop = t + SPIN_MS / 1000
				while getTime() < stop do end
			end
			raw(...)
			local list = win and win[field]
			if list then list[#list + 1] = getTime() - t end
			-- getStats counts since the last present; love.run presents after love.draw.
			if name == "draw" and win and love.graphics.getStats then
				local st = love.graphics.getStats()
				if type(st) == "table" then win.gstats[#win.gstats + 1] = st end
			end
		end
	end
end

---------------------------------------------------------------------------
-- Hook love.run: love.load runs inside it, then each frame.
---------------------------------------------------------------------------
local inner_run = love.run
love.run = function(...)
	mark("run_called")
	local frame = inner_run(...)
	mark("load_end")
	R.lua_kb.load_end = luakb()
	if type(frame) ~= "function" then return frame end
	local prev
	local first = true
	return function()
		local s = getTime()
		local a, b = frame()
		local e = getTime()
		if first then
			first = false
			mark("first_frame_end")
			start_window("splash", 0) -- ends when the main menu state starts
		end
		if win then
			if prev then win.intervals[#win.intervals + 1] = s - prev end
			win.work[#win.work + 1] = e - s
			local kb = collectgarbage("count")
			if kb > win.lua_max then win.lua_max = math.floor(kb) end
		end
		prev = s
		if a == nil then
			local ok, err = pcall(tick)
			if not ok then finish("error", { err = tostring(err), step = step }) end
		end
		return a, b
	end
end

say("hooked", { main_end_ms = R.marks.main_end, renderer = { love.graphics.getRendererInfo() } })
