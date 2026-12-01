-- luajit tests/bench/perf_shims_check.lua
-- Checks that web/runtime/perf_shims.lua returns exactly what the code it
-- replaces returns: the compat51 string.format wrapper and Balatro's
-- copy_table. Both files skip themselves under LuaJIT, so hide `jit` first.
local J = jit
jit = nil
dofile("web/runtime/compat51.lua")
local compat_format = string.format

-- Balatro's copy_table, verbatim from functions/misc_functions.lua.
function copy_table(O)
  local O_type = type(O)
  local copy
  if O_type == 'table' then
      copy = {}
      for k, v in next, O, nil do
          copy[copy_table(k)] = copy_table(v)
      end
      setmetatable(copy, copy_table(getmetatable(O)))
  else
      copy = O
  end
  return copy
end
local orig_copy = copy_table

-- Stubs for the check_for_unlock cache: a clock, a counting original, Card.
local now = 0
love = { timer = { getTime = function() return now end } }
local real_runs, last_args = 0, nil
function check_for_unlock(args) real_runs = real_runs + 1; last_args = args end
Card = { set_ability = function(self) self.ability = "set" end }
G = { hand = { cards = { 1, 2 }, config = { card_limits = { total_slots = 8 }, card_limit = 8 } },
	playing_cards = { 1, 2, 3 }, deck = { cards = {} }, consumeables = { cards = {} }, jokers = { cards = {} },
	GAME = { dollars = 4, round = 1, round_resets = { ante = 1 }, starting_params = { hand_size = 8 } }, STATE = 1 }

local S = dofile("web/runtime/perf_shims.lua")
jit = J
assert(S.format_fast, "format fast path not installed")
assert(copy_table ~= orig_copy and copy_table == S.copy_table, "copy_table not replaced")
local fast_format = string.format

local fails = 0
local function check(what, a, b)
	if a ~= b then
		fails = fails + 1
		print("FAIL " .. what .. ": " .. tostring(a) .. " ~= " .. tostring(b))
	end
end

-- string.format: same result, or the same error, for every case.
local t = {}
local cases = {
	{ "plain" }, { "%d", 1 }, { "%5.2f", 3.14159 }, { "%s", "x" }, { "%s", 12 }, { "%s", nil }, { "%s", true },
	{ "%s", t }, { "%s|%s", "a", nil }, { "%s %d", "a", 2 }, { "%s %s %s", 1, "b", false }, { "%s %s %s", 1, 2, 3 },
	{ "%d%%", 50 }, { "%s %s %s %s", "a", "b", "c", "d" }, { "%s %s %s %s", "a", "b", "c", t }, { "%q", "a\nb" },
	{ "%x", 255 }, { "%d", "12" }, { "%d", "abc" }, { "%d" }, { "%s" }, { "%s %d", nil, 3 }, { "%5s", nil },
	{ "%-8s|", true }, { "%c%c", 72, 105 }, { "%s", "x", "extra" }, { "Expected a table as parameter %d", 1 },
}
for i, c in ipairs(cases) do
	local n = select("#", unpack(c))
	n = table.maxn(c)
	local ok1, r1 = pcall(compat_format, unpack(c, 1, n))
	local ok2, r2 = pcall(fast_format, unpack(c, 1, n))
	check("format case " .. i .. " ok", ok1, ok2)
	if ok1 and ok2 then check("format case " .. i, r1, r2) end
end
-- nil as an explicit argument counts (select('#') sees it)
check("format explicit nil", compat_format("%s", nil), fast_format("%s", nil))
check("format method call", ("%d-%s"):format(4, "x"), compat_format("%d-%s", 4, "x"))

-- copy_table: same structure, same key order, same metatable handling.
local function same(a, b, path, any_order)
	if type(a) ~= type(b) then return path .. " type" end
	if type(a) ~= "table" then return a == b or (a ~= a and b ~= b) or path .. " value" end
	if a == b then return path .. " not copied" end
	local ka, kb = {}, {}
	for k in next, a do ka[#ka + 1] = tostring(type(k) == "table" and "tbl" or k) end
	for k in next, b do kb[#kb + 1] = tostring(type(k) == "table" and "tbl" or k) end
	if any_order then table.sort(ka); table.sort(kb) end
	if table.concat(ka, ",") ~= table.concat(kb, ",") then return path .. " key order" end
	for k, v in pairs(a) do
		if type(k) ~= "table" then
			local r = same(v, b[k], path .. "." .. tostring(k), any_order)
			if r ~= true then return r end
		end
	end
	local ma, mb = getmetatable(a), getmetatable(b)
	if (ma == nil) ~= (mb == nil) then return path .. " metatable" end
	if ma then
		local r = same(ma, mb, path .. ".<mt>", any_order)
		if r ~= true then return r end
	end
	return true
end
local mt = { __index = function() return 7 end, tag = "m" }
local samples = {
	1, "s", true, {}, { 1, 2, 3 }, { a = 1, b = { c = { d = "e" } }, [3] = false },
	setmetatable({ x = 1 }, mt), { [{ k = 1 }] = "tablekey", n = 2 }, { m_steel = true },
	{ ability = { set = "Enhanced", extra = { 1, 2, { 3 } } }, f = print },
}
for i = 1, 50 do samples[#samples + 1] = { i, tostring(i), { i * 2, { s = "x" .. i } }, flag = i % 2 == 0 } end
for i, v in ipairs(samples) do
	local r1, r2 = orig_copy(v), copy_table(v)
	local r = same(r1, r2, "sample " .. i)
	if r ~= true then fails = fails + 1; print("FAIL copy_table " .. r) end
	if type(v) == "table" then
		-- a copy may list keys in another order than its source (both versions)
		local r3 = same(v, r2, "src " .. i, true)
		if r3 ~= true then fails = fails + 1; print("FAIL copy_table vs source " .. r3) end
	end
end
-- __metatable that is not a table makes both raise the same error
local locked = setmetatable({}, { __metatable = "locked" })
local ok1, e1 = pcall(orig_copy, locked)
local ok2, e2 = pcall(copy_table, locked)
check("copy_table protected metatable ok", ok1, ok2)
check("copy_table protected metatable error", (tostring(e1):gsub("^.-:%d+: ", "")), (tostring(e2):gsub("^.-:%d+: ", "")))
-- a later wrapper on the global still sees nested tables, as with the original
local nested = 0
local inner = copy_table
copy_table = function(o) if type(o) == "table" then nested = nested + 1 end return inner(o) end
copy_table({ a = {}, b = { c = {} } })
copy_table = inner
check("copy_table recurses through the global", nested, 4)

-- check_for_unlock cache
assert(S.unlock_cache, "unlock cache not installed")
local function mhs() check_for_unlock({ type = "min_hand_size" }) end
local function expect(runs, what) check(what, real_runs, runs) end
mhs(); expect(1, "first call runs")
mhs(); mhs(); expect(1, "repeat calls in the interval are skipped")
check_for_unlock({ type = "money" }); expect(2, "other types always run")
check_for_unlock({ type = "min_hand_size", extra = 1 }); expect(3, "min_hand_size with more fields always runs")
mhs(); expect(3, "still cached")
local c = {}; Card.set_ability(c); check("hooked set_ability still works", c.ability, "set")
mhs(); expect(4, "card change reruns")
mhs(); expect(4, "cached again")
G.GAME.dollars = 5; mhs(); expect(5, "money change reruns")
G.hand.config.card_limits.total_slots = 7; mhs(); expect(6, "hand size change reruns")
G.hand.config.card_limit = 9; mhs(); expect(7, "card_limit change reruns")
G.jokers.cards[1] = { config = { center = {} } }; mhs(); expect(8, "new joker reruns")
G.jokers.cards[1] = { config = { center = {} } }; mhs(); expect(9, "replaced joker reruns")
G.playing_cards[4] = 4; mhs(); expect(10, "deck growth reruns")
G.STATE = 2; mhs(); expect(11, "state change reruns")
now = now + 0.3; mhs(); expect(11, "within the interval")
now = now + 0.25; mhs(); expect(12, "interval passed reruns (safety net)")
check("passes the same args table", last_args and last_args.type, "min_hand_size")
check("stats", S.unlock_cache.runs .. "/" .. S.unlock_cache.calls, "10/15")
G, Card, love = nil, nil, nil

-- Text drawable reuse: run the same script of update_text calls through
-- Balatro's update_text (verbatim, engine/ui.lua) with and without the shim
-- and compare what each text node would draw.
do
	local made = 0
	local function Text(font, t)
		local o = { font = font }
		function o:set(x) self.content = type(x) == "table" and ("W:" .. tostring(x[2])) or ("W:" .. tostring(x)) end
		o:set(t)
		return o
	end
	local function newText(font, t) made = made + 1; return Text(font, t) end
	local function make_class()
		local C = {}
		-- Balatro's UIElement:update_text, verbatim apart from the locals.
		function C:update_text()
			if self.config and self.config.text and not self.config.text_drawable then
				self.config.lang = self.config.lang or G.LANG
				self.config.text_drawable = newText((self.config.font or self.config.lang.font).FONT, {G.C.WHITE,self.config.text})
			end
			if self.config.ref_table and self.config.ref_table[self.config.ref_value] ~= self.config.prev_value then
				self.config.text = tostring(self.config.ref_table[self.config.ref_value])
				self.config.text_drawable:set(self.config.text)
				if not self.config.no_recalc and self.config.prev_value and string.len(self.config.prev_value) ~= string.len(self.config.text) then self.UIBox:recalculate() end
				self.config.prev_value = self.config.ref_table[self.config.ref_value]
			end
			return "r1", nil, "r3"
		end
		return C
	end
	local FONT_A, FONT_B = { FONT = "fontA" }, { FONT = "fontB" }
	G = { LANG = { font = FONT_A }, C = { WHITE = {} } }
	local function script(C)
		local recalcs = 0
		local box = { recalculate = function() recalcs = recalcs + 1 end }
		local ref = { v = "300" }
		local nodes = {
			{ config = { text = "Score at least" }, UIBox = box },
			{ config = { ref_table = ref, ref_value = "v", text = "300" }, UIBox = box },
			{ config = { text = "Reward: ", font = FONT_B }, UIBox = box },
		}
		local out, rets = {}, nil
		local function frame(drop)
			for _, n in ipairs(nodes) do
				if drop then n.config.text_drawable = nil end -- what UIBox:calculate_xywh does
				rets = { n.config and C.update_text(n) }
				rets.n = select("#", C.update_text(n))
			end
			local row = {}
			for i, n in ipairs(nodes) do
				local d = n.config.text_drawable
				row[i] = (d and (d.font .. "|" .. d.content) or "none") .. "|" .. tostring(n.config.text)
			end
			out[#out + 1] = table.concat(row, " / ")
		end
		frame(false); frame(true); frame(true)
		ref.v = "1200"; frame(false); frame(true)          -- ref value change, longer text
		nodes[1].config.text = "Other"; frame(true)          -- text changed by other code
		nodes[3].config.font = FONT_A; frame(true)            -- font change: must not reuse
		nodes[2].config.text_drawable = Text("fontB", "ext") -- a Text other code put there
		frame(false); nodes[2].config.text_drawable = nil; frame(true)
		G.LANG = { font = FONT_B }; nodes[1].config.lang = nil; frame(true) -- language change
		G.LANG = { font = FONT_A }
		return table.concat(out, "\n"), recalcs, rets
	end
	made = 0
	local ref_out, ref_recalcs, ref_rets = script(make_class())
	local ref_made = made
	local C2 = make_class()
	local stats = S.install_text_reuse(C2)
	made = 0
	local out, recalcs, rets = script(C2)
	check("text reuse: same drawn text every frame", out, ref_out)
	check("text reuse: same recalculate calls", recalcs, ref_recalcs)
	check("text reuse: same return values", rets.n .. tostring(rets[1]) .. tostring(rets[3]), ref_rets.n .. tostring(ref_rets[1]) .. tostring(ref_rets[3]))
	check("text reuse: fewer newText calls", made < ref_made, true)
	print(string.format("text reuse: newText calls %d -> %d (reused %d)", ref_made, made, stats.reused))
	G = nil
end

-- compat51_late.lua: optional load_shims/render_shims ordering & error propagation
do
	local order = {}
	local orig_loaded = {
		load = package.loaded["lovely_bake.load_shims"],
		perf = package.loaded["lovely_bake.perf_shims"],
		render = package.loaded["lovely_bake.render_shims"],
	}
	local orig_preload = {
		load = package.preload["lovely_bake.load_shims"],
		perf = package.preload["lovely_bake.perf_shims"],
		render = package.preload["lovely_bake.render_shims"],
	}
	local function reset_mods()
		package.loaded["lovely_bake.load_shims"] = nil
		package.loaded["lovely_bake.perf_shims"] = nil
		package.loaded["lovely_bake.render_shims"] = nil
		package.preload["lovely_bake.load_shims"] = nil
		package.preload["lovely_bake.perf_shims"] = nil
		package.preload["lovely_bake.render_shims"] = nil
	end

	-- Case 1: load_shims and render_shims absent (via love.filesystem.getInfo)
	reset_mods()
	package.preload["lovely_bake.perf_shims"] = function() order[#order + 1] = "perf"; return {} end
	love = { filesystem = { getInfo = function() return nil end } }
	local ok1, err1 = pcall(dofile, "web/runtime/compat51_late.lua")
	check("compat51_late: missing optional shims ok", ok1, true)
	if not ok1 then print("  err: " .. tostring(err1)) end
	check("compat51_late: only perf loaded when others absent", table.concat(order, ","), "perf")

	-- Case 2: both load_shims and render_shims present -> load -> perf -> render
	order = {}
	reset_mods()
	package.preload["lovely_bake.load_shims"] = function() order[#order + 1] = "load"; return {} end
	package.preload["lovely_bake.perf_shims"] = function() order[#order + 1] = "perf"; return {} end
	package.preload["lovely_bake.render_shims"] = function() order[#order + 1] = "render"; return {} end
	love = { filesystem = { getInfo = function() return { type = "file" } end } }
	local ok2 = pcall(dofile, "web/runtime/compat51_late.lua")
	check("compat51_late: all shims present ok", ok2, true)
	check("compat51_late: load -> perf -> render order", table.concat(order, ","), "load,perf,render")

	-- Case 3: runtime error in render_shims must NOT be swallowed
	reset_mods()
	package.preload["lovely_bake.perf_shims"] = function() return {} end
	package.preload["lovely_bake.render_shims"] = function() error("boom_render") end
	love = { filesystem = { getInfo = function(p) return p:find("render_shims", 1, true) and { type = "file" } or nil end } }
	local ok3, err3 = pcall(dofile, "web/runtime/compat51_late.lua")
	check("compat51_late: rethrows render_shims error", ok3, false)
	check("compat51_late: preserves error message", tostring(err3):find("boom_render", 1, true) ~= nil, true)

	-- Restore
	package.loaded["lovely_bake.load_shims"] = orig_loaded.load
	package.loaded["lovely_bake.perf_shims"] = orig_loaded.perf
	package.loaded["lovely_bake.render_shims"] = orig_loaded.render
	package.preload["lovely_bake.load_shims"] = orig_preload.load
	package.preload["lovely_bake.perf_shims"] = orig_preload.perf
	package.preload["lovely_bake.render_shims"] = orig_preload.render
	love = nil
end

-- nuGC shim: cycle-complete early exit, budget cap, HAND_PLAYED cap, ceiling, stop
do
	local t_now, time_calls = 0, 0
	local step_calls, step_sizes, collect_calls, stop_calls = 0, {}, 0, 0
	local finish_at, mem_kb = nil, 50 * 1024
	local function mock_time()
		time_calls = time_calls + 1
		return t_now
	end
	local function mock_cg(cmd, arg)
		if cmd == "step" then
			step_calls = step_calls + 1
			step_sizes[#step_sizes + 1] = arg
			t_now = t_now + 1e-4 -- 0.1 ms per step
			return finish_at ~= nil and step_calls == finish_at
		elseif cmd == "count" then
			return mem_kb
		elseif cmd == "collect" then
			collect_calls = collect_calls + 1
		elseif cmd == "stop" then
			stop_calls = stop_calls + 1
		end
	end
	local fast_nugc, stats = S.install_nugc({
		raw = function() end,
		getTime = mock_time,
		collectgarbage = mock_cg,
	})
	assert(fast_nugc, "install_nugc failed")

	-- 1) Cycle-complete early exit even with Handy's 33.3 ms budget
	G = { STATES = { HAND_PLAYED = 2, SELECTING_HAND = 1 }, STATE = 2 }
	finish_at = 3; t_now = 0; time_calls = 0; step_calls = 0; step_sizes = {}; collect_calls = 0; stop_calls = 0
	fast_nugc(0.0333, 300, true)
	check("nuGC: breaks on cycle complete", step_calls, 3)
	check("nuGC: step size > 1", step_sizes[1] >= 4, true)
	check("nuGC: batched getTime calls", time_calls <= 3, true)
	check("nuGC: cycle_breaks counter", stats.cycle_breaks, 1)
	check("nuGC: calls stop when disable_otherwise", stop_calls, 1)
	check("nuGC: no emergency collect under ceiling", collect_calls, 0)

	-- 2) Budget cap on web: 33.3 ms budget clamped to 1.5 ms (16 steps @ 0.1 ms = 1.6 ms with check_every=2)
	finish_at = nil; t_now = 0; time_calls = 0; step_calls = 0; stop_calls = 0
	fast_nugc(0.0333, 300, false)
	check("nuGC: caps 33.3ms budget to ~1.5ms", step_calls >= 14 and step_calls <= 18, true)
	check("nuGC: getTime batched on budget cap", time_calls < step_calls, true)
	check("nuGC: does not stop when disable_otherwise=false", stop_calls, 0)

	-- 3) HAND_PLAYED with nil budget uses 1.5 ms; normal state uses 0.3 ms
	t_now = 0; step_calls = 0
	fast_nugc(nil, 300, true)
	local hp_steps = step_calls
	G.STATE = 1; t_now = 0; step_calls = 0
	fast_nugc(nil, 300, true)
	local idle_steps = step_calls
	check("nuGC: HAND_PLAYED nil budget > idle nil budget", hp_steps > idle_steps, true)
	check("nuGC: idle nil budget stops around 0.3ms", idle_steps >= 2 and idle_steps <= 6, true)

	-- 4) memory_ceiling emergency collection
	mem_kb = 320 * 1024; collect_calls = 0; step_calls = 0
	fast_nugc(0, 300, true)
	check("nuGC: zero budget runs 0 steps", step_calls, 0)
	check("nuGC: emergency collect above ceiling", collect_calls, 1)
	check("nuGC: emergency stat", stats.emergency, 1)

	-- 5) Real collectgarbage smoke test
	local real_nugc = S.install_nugc({ raw = function() end, getTime = os.clock, collectgarbage = collectgarbage })
	real_nugc(3e-4, 300, false)
	G = nil
end

-- SMODS enhancement cache, has_enhancement, has_playing_card_property, should_hide_front, eval_card
do
	local calc_ctx_calls = 0
	local P_CENTERS = {
		c_base = { key = "c_base", set = "Default" },
		m_steel = { key = "m_steel", set = "Enhanced", is_metal = true },
		m_gold = { key = "m_gold", set = "Enhanced" },
		m_stone = { key = "m_stone", set = "Enhanced", replace_base_card = true, should_hide_front = true },
		m_lucky = { key = "m_lucky", set = "Enhanced" },
		e_foil = { key = "e_foil", set = "Edition" },
		e_hide = { key = "e_hide", set = "Edition", replace_base_card = true },
	}
	local P_SEALS = {
		Red = { key = "Red" },
		HideSeal = { key = "HideSeal", replace_base_card = true },
	}
	local Stickers = {
		eternal = { key = "eternal" },
		rental = { key = "rental", calculate = function(self, card, ctx) if ctx.end_of_round then return { dollars = -3 } end end },
		hide_st = { key = "hide_st", replace_base_card = true },
	}
	local obj_buffer = { "eternal", "rental", "hide_st" }
	for i = 1, 15 do
		local k = "dummy_" .. i
		Stickers[k] = { key = k }
		obj_buffer[#obj_buffer + 1] = k
	end

	local function make_card(center_key, opts)
		opts = opts or {}
		local c = {
			ability = { set = opts.set or (center_key == "c_base" and "Default" or "Enhanced") },
			config = { center = P_CENTERS[center_key] or { key = center_key, calculate = opts.calculate }, center_key = center_key },
			edition = opts.edition,
			seal = opts.seal,
			delay_center = opts.delay_center,
			area = opts.area,
			debuff = opts.debuff,
			sticker_calls = 0,
			joker_calls = 0,
		}
		if opts.stickers then
			for k, v in pairs(opts.stickers) do c.ability[k] = v end
		end
		function c:can_calculate(ignore_debuff) return not self.debuff or ignore_debuff end
		function c:calculate_enhancement() return nil end
		function c:calculate_edition() return nil end
		function c:calculate_seal() return nil end
		function c:calculate_sticker(ctx, k)
			self.sticker_calls = self.sticker_calls + 1
			local st = Stickers[k]
			if self.ability[k] and st and type(st.calculate) == "function" then
				return st:calculate(self, ctx)
			end
		end
		function c:calculate_joker(ctx)
			self.joker_calls = self.joker_calls + 1
			local calc = self.config.center.calculate
			if type(calc) == "function" then return calc(self.config.center, self, ctx) end
		end
		return c
	end

	local SMODS_mock = {
		optional_features = { quantum_enhancements = true, post_trigger = false },
		Stickers = Stickers,
		Sticker = { obj_buffer = obj_buffer },
		custom_debuff_handling = {},
		mod_list = {},
		Stakes = {},
		Challenges = {},
		enh_cache = {
			data = setmetatable({}, { __mode = "k" }),
			write = function(self, key, value) self.data[key] = value end,
			read = function(self, key, extra_only)
				if not self.data[key] then return end
				local ret = copy_table(self.data[key])
				if extra_only then ret[key.config.center.key] = nil end
				return ret
			end,
			clear = function(self) self.data = setmetatable({}, { __mode = "k" }) end,
		},
		get_card_areas = function(t)
			if t == "jokers" then return { G.jokers, G.consumeables, G.vouchers } end
			return {}
		end,
		calculate_retriggers = function() return {} end,
		can_context_post_trigger = function() return false end,
		get_enhancements = function() return {} end,
		has_enhancement = function() return false end,
		has_playing_card_property = function() return false end,
	}
	function SMODS_mock.calculate_context(ctx, return_table)
		calc_ctx_calls = calc_ctx_calls + 1
		if G.STAGE ~= G.STAGES.RUN then return end
		for _, area in ipairs({ G.jokers, G.consumeables, G.vouchers }) do
			for _, jc in ipairs(area.cards) do
				local calc = jc.config.center.calculate
				if type(calc) == "function" then
					local r = calc(jc.config.center, jc, ctx)
					if r then return_table[#return_table + 1] = { jokers = r } end
				end
			end
		end
		local bl = G.GAME and G.GAME.blind and G.GAME.blind.config and G.GAME.blind.config.blind
		if bl and type(bl.calculate) == "function" then
			local r = bl:calculate(G.GAME.blind, ctx)
			if r then return_table[#return_table + 1] = { individual = r } end
		end
	end

	local Card_mock = {
		should_hide_front = function(self)
			if (self.delay_center or {}).replace_base_card then return true end
			return SMODS_mock.has_playing_card_property(self, "replace_base_card")
		end,
	}

	G = {
		STAGES = { RUN = 2, MAIN_MENU = 1 },
		STAGE = 2,
		P_CENTERS = P_CENTERS,
		P_SEALS = P_SEALS,
		hand = { cards = {} },
		play = { cards = {} },
		jokers = { cards = {} },
		consumeables = { cards = {} },
		vouchers = { cards = {} },
		GAME = {},
	}
	-- Regular joker that does NOT check check_enhancement
	local plain_joker = make_card("j_plain", {
		set = "Joker",
		area = G.jokers,
		calculate = function(self, card, ctx) if ctx.joker_main then return { mult = 4 } end end,
	})
	G.jokers.cards[1] = plain_joker

	local enh_stats = S.install_smods_enh(SMODS_mock, Card_mock)
	assert(enh_stats, "install_smods_enh failed")

	-- enh_cache:clear reuses single weak metatable and skips alloc when empty
	local d0 = SMODS_mock.enh_cache.data
	local mt0 = getmetatable(d0)
	check("enh_cache: weak-k metatable", mt0 and mt0.__mode, "k")
	SMODS_mock.enh_cache:clear()
	check("enh_cache: clear when empty keeps same table", SMODS_mock.enh_cache.data == d0, true)
	SMODS_mock.enh_cache:write(plain_joker, { m_steel = true })
	SMODS_mock.enh_cache:clear()
	check("enh_cache: clear when non-empty clears entries", next(SMODS_mock.enh_cache.data), nil)
	check("enh_cache: clear reuses same metatable", getmetatable(SMODS_mock.enh_cache.data) == mt0, true)

	local base_card = make_card("c_base")
	local gold_card = make_card("m_gold")
	local stone_card = make_card("m_stone")
	local delay_stone = make_card("c_base", { delay_center = P_CENTERS.m_stone })
	local ed_hide = make_card("c_base", { edition = { key = "e_hide" } })
	local seal_hide = make_card("c_base", { seal = "HideSeal" })
	local sticker_hide = make_card("c_base", { stickers = { hide_st = true } })

	-- Each uncached card dispatches once. Repeated queries reuse its result.
	calc_ctx_calls = 0
	check("enh: base get_enhancements empty", next(SMODS_mock.get_enhancements(base_card)), nil)
	check("enh: gold get_enhancements", SMODS_mock.get_enhancements(gold_card).m_gold, true)
	check("enh: gold extra_only empty", next(SMODS_mock.get_enhancements(gold_card, true)), nil)
	check("enh: has_enhancement own", SMODS_mock.has_enhancement(gold_card, "m_gold"), true)
	check("enh: has_enhancement other", SMODS_mock.has_enhancement(gold_card, "m_steel"), false)
	check("should_hide_front: base false", Card_mock.should_hide_front(base_card), false)
	check("should_hide_front: stone true", Card_mock.should_hide_front(stone_card), true)
	check("should_hide_front: delay_center true", Card_mock.should_hide_front(delay_stone), true)
	check("should_hide_front: edition true", Card_mock.should_hide_front(ed_hide), true)
	check("should_hide_front: seal true", Card_mock.should_hide_front(seal_hide), true)
	check("should_hide_front: sticker true", Card_mock.should_hide_front(sticker_hide), true)
	check("enh: one dispatch per uncached card", calc_ctx_calls, 6)

	-- With ExtraCredit Alloy-style joker in play: calculate_context MUST run & cache!
	local alloy_joker = make_card("j_ec_alloy", {
		set = "Joker",
		area = G.jokers,
		calculate = function(self, card, ctx)
			if ctx.check_enhancement then
				if ctx.other_card.config.center.key == "m_gold" then return { m_steel = true } end
			end
		end,
	})
	G.jokers.cards[2] = alloy_joker
	SMODS_mock.enh_cache:clear()
	calc_ctx_calls = 0
	local e1 = SMODS_mock.get_enhancements(gold_card)
	check("enh alloy: has m_gold", e1.m_gold, true)
	check("enh alloy: has quantum m_steel", e1.m_steel, true)
	check("enh alloy: calculate_context ran once", calc_ctx_calls, 1)
	-- Mutating returned table must not corrupt cache
	e1.m_steel = nil
	local e2 = SMODS_mock.get_enhancements(gold_card, true)
	check("enh alloy: cache hit extra_only omits m_gold", e2.m_gold, nil)
	check("enh alloy: cache hit extra_only keeps m_steel", e2.m_steel, true)
	check("enh alloy: has_enhancement quantum m_steel (cache hit)", SMODS_mock.has_enhancement(gold_card, "m_steel"), true)
	check("enh alloy: has_playing_card_property quantum is_metal", SMODS_mock.has_playing_card_property(gold_card, "is_metal"), true)
	check("enh alloy: still only 1 calculate_context call on cache hits", calc_ctx_calls, 1)

	-- A mod can select a context key at runtime.
	SMODS_mock.enh_cache:clear()
	local keys = { enhancement = "check_enhancement" }
	local function inner_qstone(ctx)
		if ctx[keys.enhancement] and ctx.other_card.config.center.key == "c_base" then
			return { m_stone = true }
		end
	end
	G.jokers.cards[2] = make_card("j_wrap_stone", {
		set = "Joker",
		area = G.jokers,
		calculate = function(self, card, ctx) return inner_qstone(ctx) end,
	})
	check("enh upvalue joker: should_hide_front sees quantum m_stone", Card_mock.should_hide_front(base_card), true)
	check("enh upvalue joker: should_hide_front key ignores quantum", SMODS_mock.has_playing_card_property(base_card, "should_hide_front"), false)

	-- A fresh dispatch sees the removal of the joker.
	G.jokers.cards[2] = nil
	SMODS_mock.enh_cache:clear()
	calc_ctx_calls = 0
	check("enh after removal: base should_hide_front false", Card_mock.should_hide_front(base_card), false)
	check("enh after removal: one dispatch", calc_ctx_calls, 1)

	-- Active check_enhancement on blind also triggers calculate_context
	SMODS_mock.enh_cache:clear()
	calc_ctx_calls = 0
	G.GAME.blind = { config = { blind = { calculate = function(self, b, ctx) if ctx.check_enhancement then return { m_lucky = true } end end } } }
	check("enh blind handler: has quantum m_lucky", SMODS_mock.has_enhancement(base_card, "m_lucky"), true)
	check("enh blind handler: calculate_context ran", calc_ctx_calls, 1)
	G.GAME.blind = nil

	-- eval_card sticker & area_set fast path
	SMODS = SMODS_mock
	local fallback_calls = 0
	local function raw_eval_stub(card, ctx)
		fallback_calls = fallback_calls + 1
		return { playing_card = { chips = 10 } }, {}
	end
	local fast_eval, eval_stats = S.install_eval_card(raw_eval_stub)
	assert(fast_eval, "install_eval_card failed")

	-- Card with no stickers: 0 calculate_sticker calls (vs 18 in vanilla!)
	local hand_card = make_card("c_base", { area = G.hand })
	local er1, ep1 = fast_eval(hand_card, { check_enhancement = true })
	check("eval_card: 0 sticker calls on stickerless card", hand_card.sticker_calls, 0)
	check("eval_card: hand card skips calculate_joker", hand_card.joker_calls, 0)
	check("eval_card: returns empty ret and post_trig", next(er1) == nil and type(ep1) == "table", true)

	-- Card with eternal (no calculate) + rental (has calculate) in joker area
	local joker_with_stickers = make_card("j_plain", {
		set = "Joker",
		area = G.jokers,
		stickers = { eternal = true, rental = true },
		calculate = function(self, card, ctx) if ctx.end_of_round then return { message = "hi" } end end,
	})
	local er2, ep2 = fast_eval(joker_with_stickers, { end_of_round = true })
	check("eval_card: calls calculate_sticker ONLY for active sticker with calculate", joker_with_stickers.sticker_calls, 1)
	check("eval_card: rental sticker result captured", er2[Stickers.rental] and er2[Stickers.rental].dollars, -3)
	check("eval_card: joker in joker area runs calculate_joker", joker_with_stickers.joker_calls, 1)
	check("eval_card: joker result captured", er2.jokers and er2.jokers.message, "hi")
	check("eval_card: returns post_trig table", type(ep2), "table")

	-- repetition_only branch preserves repetitions & perma_repetitions
	localize = function(k) return k end
	local rep_card = make_card("c_base", { area = G.hand })
	rep_card.ability.repetitions = 1
	rep_card.ability.perma_repetitions = 2
	local rep_ret = fast_eval(rep_card, { repetition_only = true })
	check("eval_card: repetition_only sums repetitions", rep_ret.seals and rep_ret.seals.repetitions, 3)
	check("eval_card: repetition_only 0 sticker calls", rep_card.sticker_calls, 0)

	-- main_scoring on G.play delegates to raw_eval_card (preserving Paperback lovely patches)
	fallback_calls = 0
	local score_ret = fast_eval(hand_card, { cardarea = G.play, main_scoring = true })
	check("eval_card: main_scoring delegates to raw", fallback_calls, 1)
	check("eval_card: main_scoring returns raw result", score_ret.playing_card and score_ret.playing_card.chips, 10)

	-- Debuffed card with rental still evaluates rental
	local debuffed_rental = make_card("j_plain", { set = "Joker", area = G.jokers, debuff = true, stickers = { rental = true } })
	local dr_ret = fast_eval(debuffed_rental, { end_of_round = true })
	check("eval_card: debuffed rental evaluates rental", dr_ret[Stickers.rental] and dr_ret[Stickers.rental].dollars, -3)

	SMODS, G, localize = nil, nil, nil
end

-- Moveable:align_to_major / move / get_major differential test vs verbatim Balatro
do
	local empty_calls = 0
	function EMPTY(t)
		empty_calls = empty_calls + 1
		if not t then return {} end
		for k in pairs(t) do t[k] = nil end
		return t
	end
	MWM = { rotated_offset = {}, angles = {}, WH = {}, offs = {} }

	local function make_moveable_class()
		local MV = {}
		MV.__index = MV
		function MV:align_to_major()
			if self.alignment.type ~= self.alignment.prev_type then
				self.alignment.type_list = {
					a = self.alignment.type == "a",
					m = string.find(self.alignment.type, "m"),
					c = string.find(self.alignment.type, "c"),
					b = string.find(self.alignment.type, "b"),
					t = string.find(self.alignment.type, "t"),
					l = string.find(self.alignment.type, "l"),
					r = string.find(self.alignment.type, "r"),
					i = string.find(self.alignment.type, "i"),
				}
			end
			if not self.alignment.type_list then return end
			self.NEW_ALIGNMENT = true
			if self.alignment.type ~= self.alignment.prev_type then self.alignment.prev_type = self.alignment.type end
			if self.alignment.type_list.a or not self.role.major then return end
			if self.alignment.type_list.m then self.role.offset.x = 0.5 * self.role.major.T.w - (self.Mid.T.w) / 2 + self.alignment.offset.x - self.Mid.T.x + self.T.x end
			if self.alignment.type_list.c then self.role.offset.y = 0.5 * self.role.major.T.h - (self.Mid.T.h) / 2 + self.alignment.offset.y - self.Mid.T.y + self.T.y end
			if self.alignment.type_list.b then self.role.offset.y = self.alignment.type_list.i and (self.alignment.offset.y + self.role.major.T.h - self.T.h) or (self.alignment.offset.y + self.role.major.T.h) end
			if self.alignment.type_list.r then self.role.offset.x = self.alignment.type_list.i and (self.alignment.offset.x + self.role.major.T.w - self.T.w) or (self.alignment.offset.x + self.role.major.T.w) end
			if self.alignment.type_list.t then self.role.offset.y = self.alignment.type_list.i and self.alignment.offset.y or (self.alignment.offset.y - self.T.h) end
			if self.alignment.type_list.l then self.role.offset.x = self.alignment.type_list.i and self.alignment.offset.x or (self.alignment.offset.x - self.T.w) end
			self.role.offset.x = self.role.offset.x or 0
			self.role.offset.y = self.role.offset.y or 0
			self.T.x = self.role.major.T.x + self.role.offset.x
			self.T.y = self.role.major.T.y + self.role.offset.y
			self.alignment.prev_offset = self.alignment.prev_offset or {}
			self.alignment.prev_offset.x, self.alignment.prev_offset.y = self.alignment.offset.x, self.alignment.offset.y
		end
		function MV:hard_set_T(X, Y, W, H)
			self.T.x, self.T.y, self.T.w, self.T.h = X, Y, W, H
			self.velocity.x, self.velocity.y, self.velocity.r, self.velocity.scale = 0, 0, 0, 0
			self.VT.x, self.VT.y, self.VT.w, self.VT.h = X, Y, W, H
			self.VT.r, self.VT.scale = self.T.r, self.T.scale
			self:calculate_parrallax()
		end
		function MV:move_juice(dt)
			if self.juice and not self.juice.handled_elsewhere then
				if self.juice.end_time < G.TIMERS.REAL then
					self.juice = nil
				else
					self.juice.scale = self.juice.scale_amt * math.sin(50.8 * (G.TIMERS.REAL - self.juice.start_time)) * math.max(0, ((self.juice.end_time - G.TIMERS.REAL) / (self.juice.end_time - self.juice.start_time)) ^ 3)
					self.juice.r = self.juice.r_amt * math.sin(40.8 * (G.TIMERS.REAL - self.juice.start_time)) * math.max(0, ((self.juice.end_time - G.TIMERS.REAL) / (self.juice.end_time - self.juice.start_time)) ^ 2)
				end
			end
		end
		function MV:move(dt)
			if self.FRAME.MOVE >= G.FRAMES.MOVE then return end
			self.FRAME.OLD_MAJOR = self.FRAME.MAJOR
			self.FRAME.MAJOR = nil
			self.FRAME.MOVE = G.FRAMES.MOVE
			if not self.created_on_pause and G.SETTINGS.paused then return end
			self:align_to_major()
			self.CALCING = nil
			if self.role.role_type == "Glued" then
				if self.role.major then self:glue_to_major(self.role.major) end
			elseif self.role.role_type == "Minor" and self.role.major then
				if self.role.major.FRAME.MOVE < G.FRAMES.MOVE then self.role.major:move(dt) end
				self.STATIONARY = self.role.major.STATIONARY
				if (not self.STATIONARY) or self.NEW_ALIGNMENT or self.config.refresh_movement or self.juice or self.role.xy_bond == "Weak" or self.role.r_bond == "Weak" then
					self.CALCING = true
					self:move_with_major(dt)
				end
			elseif self.role.role_type == "Major" then
				self.STATIONARY = true
				self:move_juice(dt)
				self:move_xy(dt)
				self:move_r(dt, self.velocity)
				self:move_scale(dt)
				self:move_wh(dt)
				self:calculate_parrallax()
			end
			if self.alignment and self.alignment.lr_clamp then self:lr_clamp() end
			self.NEW_ALIGNMENT = false
		end
		function MV:move_with_major(dt)
			if self.role.role_type ~= "Minor" then return end
			local major_tab = self.role.major:get_major()
			self:move_juice(dt)
			if self.role.r_bond == "Weak" then
				MWM.rotated_offset.x, MWM.rotated_offset.y = self.role.offset.x + major_tab.offset.x, self.role.offset.y + major_tab.offset.y
			else
				if major_tab.major.VT.r < 0.0001 and major_tab.major.VT.r > -0.0001 then
					MWM.rotated_offset.x = self.role.offset.x + major_tab.offset.x
					MWM.rotated_offset.y = self.role.offset.y + major_tab.offset.y
				else
					MWM.angles.cos, MWM.angles.sin = math.cos(major_tab.major.VT.r), math.sin(major_tab.major.VT.r)
					MWM.WH.w, MWM.WH.h = -self.T.w / 2 + major_tab.major.T.w / 2, -self.T.h / 2 + major_tab.major.T.h / 2
					MWM.offs.x, MWM.offs.y = self.role.offset.x + major_tab.offset.x - MWM.WH.w, self.role.offset.y + major_tab.offset.y - MWM.WH.h
					MWM.rotated_offset.x = MWM.offs.x * MWM.angles.cos - MWM.offs.y * MWM.angles.sin + MWM.WH.w
					MWM.rotated_offset.y = MWM.offs.x * MWM.angles.sin + MWM.offs.y * MWM.angles.cos + MWM.WH.h
				end
			end
			self.T.x = major_tab.major.T.x + MWM.rotated_offset.x
			self.T.y = major_tab.major.T.y + MWM.rotated_offset.y
			if self.role.xy_bond == "Strong" then
				self.VT.x = major_tab.major.VT.x + MWM.rotated_offset.x
				self.VT.y = major_tab.major.VT.y + MWM.rotated_offset.y
			elseif self.role.xy_bond == "Weak" then
				self:move_xy(dt)
			end
			if self.role.r_bond == "Strong" then
				self.VT.r = self.T.r + major_tab.major.VT.r + (self.juice and self.juice.r or 0)
			elseif self.role.r_bond == "Weak" then
				self:move_r(dt, self.velocity)
			end
			if self.role.scale_bond == "Strong" then
				self.VT.scale = self.T.scale * (major_tab.major.VT.scale / major_tab.major.T.scale) + (self.juice and self.juice.scale or 0)
			elseif self.role.scale_bond == "Weak" then
				self:move_scale(dt)
			end
			if self.role.wh_bond == "Strong" then
				self.VT.x = self.VT.x + (0.5 * (1 - major_tab.major.VT.w / major_tab.major.T.w) * self.T.w)
				self.VT.w = self.T.w * (major_tab.major.VT.w / major_tab.major.T.w)
				self.VT.h = self.T.h * (major_tab.major.VT.h / major_tab.major.T.h)
			elseif self.role.wh_bond == "Weak" then
				self:move_wh(dt)
			end
			self:calculate_parrallax()
		end
		function MV:move_xy(dt)
			if (self.T.x ~= self.VT.x or math.abs(self.velocity.x) > 0.01) or (self.T.y ~= self.VT.y or math.abs(self.velocity.y) > 0.01) then
				self.velocity.x = G.exp_times.xy * self.velocity.x + (1 - G.exp_times.xy) * (self.T.x - self.VT.x) * 35 * dt
				self.velocity.y = G.exp_times.xy * self.velocity.y + (1 - G.exp_times.xy) * (self.T.y - self.VT.y) * 35 * dt
				if self.velocity.x * self.velocity.x + self.velocity.y * self.velocity.y > G.exp_times.max_vel * G.exp_times.max_vel then
					local av = math.sqrt(self.velocity.x * self.velocity.x + self.velocity.y * self.velocity.y)
					self.velocity.x = G.exp_times.max_vel * self.velocity.x / av
					self.velocity.y = G.exp_times.max_vel * self.velocity.y / av
				end
				self.STATIONARY = false
				self.VT.x = self.VT.x + self.velocity.x
				self.VT.y = self.VT.y + self.velocity.y
				if math.abs(self.VT.x - self.T.x) < 0.01 and math.abs(self.velocity.x) < 0.01 then self.VT.x = self.T.x; self.velocity.x = 0 end
				if math.abs(self.VT.y - self.T.y) < 0.01 and math.abs(self.velocity.y) < 0.01 then self.VT.y = self.T.y; self.velocity.y = 0 end
			end
		end
		function MV:move_scale(dt)
			local des = self.T.scale + (self.zoom and ((self.states.drag.is and 0.1 or 0) + (self.states.hover.is and 0.05 or 0)) or 0) + (self.juice and self.juice.scale or 0)
			if des ~= self.VT.scale or math.abs(self.velocity.scale) > 0.001 then
				self.STATIONARY = false
				self.velocity.scale = G.exp_times.scale * self.velocity.scale + (1 - G.exp_times.scale) * (des - self.VT.scale)
				self.VT.scale = self.VT.scale + self.velocity.scale
			end
		end
		function MV:move_wh(dt)
			if (self.T.w ~= self.VT.w and not self.pinch.x) or (self.T.h ~= self.VT.h and not self.pinch.y) or (self.VT.w > 0 and self.pinch.x) or (self.VT.h > 0 and self.pinch.y) then
				self.STATIONARY = false
				self.VT.w = self.VT.w + (8 * dt) * (self.pinch.x and -1 or 1) * self.T.w
				self.VT.h = self.VT.h + (8 * dt) * (self.pinch.y and -1 or 1) * self.T.h
				self.VT.w = math.max(math.min(self.VT.w, self.T.w), 0)
				self.VT.h = math.max(math.min(self.VT.h, self.T.h), 0)
			end
		end
		function MV:move_r(dt, vel)
			local des = self.T.r + 0.015 * vel.x / dt + (self.juice and self.juice.r * 2 or 0)
			if des ~= self.VT.r or math.abs(self.velocity.r) > 0.001 then
				self.STATIONARY = false
				self.velocity.r = G.exp_times.r * self.velocity.r + (1 - G.exp_times.r) * (des - self.VT.r)
				self.VT.r = self.VT.r + self.velocity.r
			end
			if math.abs(self.VT.r - self.T.r) < 0.001 and math.abs(self.velocity.r) < 0.001 then self.VT.r = self.T.r; self.velocity.r = 0 end
		end
		function MV:calculate_parrallax()
			if not G.ROOM then return end
			self.shadow_parrallax.x = (self.T.x + self.T.w / 2 - G.ROOM.T.w / 2) / (G.ROOM.T.w / 2) * 1.5
		end
		function MV:get_major()
			if (self.role.role_type ~= "Major" and self.role.major ~= self) and (self.role.xy_bond ~= "Weak" and self.role.r_bond ~= "Weak") then
				if not self.FRAME.MAJOR or G.REFRESH_FRAME_MAJOR_CACHE then
					self.FRAME.MAJOR = self.FRAME.MAJOR or EMPTY(self.FRAME.OLD_MAJOR)
					self.temp_offs = EMPTY(self.temp_offs)
					local major = self.role.major:get_major()
					self.FRAME.MAJOR.major = major.major
					self.FRAME.MAJOR.offset = self.FRAME.MAJOR.offset or self.temp_offs
					self.FRAME.MAJOR.offset.x, self.FRAME.MAJOR.offset.y = major.offset.x + self.role.offset.x + self.layered_parallax.x, major.offset.y + self.role.offset.y + self.layered_parallax.y
				end
				return self.FRAME.MAJOR
			else
				self.ARGS.get_major = self.ARGS.get_major or {}
				self.ARGS.get_major.major = self
				self.ARGS.get_major.offset = self.ARGS.get_major.offset or {}
				self.ARGS.get_major.offset.x, self.ARGS.get_major.offset.y = 0, 0
				return self.ARGS.get_major
			end
		end
		function MV:new(opts)
			opts = opts or {}
			local o = setmetatable({
				T = { x = opts.x or 0, y = opts.y or 0, w = opts.w or 2, h = opts.h or 2, r = opts.r or 0, scale = 1 },
				VT = { x = opts.x or 0, y = opts.y or 0, w = opts.w or 2, h = opts.h or 2, r = opts.r or 0, scale = 1 },
				velocity = { x = 0, y = 0, r = 0, scale = 0 },
				FRAME = { MOVE = -1 },
				ARGS = {},
				config = {},
				states = { drag = { is = false }, hover = { is = false } },
				pinch = { x = false, y = false },
				shadow_parrallax = { x = 0, y = -1.5 },
				layered_parallax = { x = 0, y = 0 },
				alignment = { type = opts.align or "a", offset = { x = opts.ax or 0, y = opts.ay or 0 }, prev_type = "", prev_offset = { x = 0, y = 0 } },
				role = {
					role_type = opts.role_type or "Major",
					major = opts.major,
					offset = { x = opts.ox or 0, y = opts.oy or 0 },
					xy_bond = opts.xy_bond or "Strong",
					wh_bond = opts.wh_bond or "Strong",
					r_bond = opts.r_bond or "Strong",
					scale_bond = opts.scale_bond or "Strong",
				},
				zoom = opts.zoom,
			}, self)
			o.Mid = o
			o:calculate_parrallax()
			return o
		end
		return MV
	end

	local function run_moveable_script(MV)
		G = {
			FRAMES = { MOVE = 0 },
			SETTINGS = { paused = false },
			TIMERS = { REAL = 0 },
			ROOM = { T = { w = 16, h = 9 } },
			exp_times = { xy = 0.5, r = 0.5, scale = 0.5, max_vel = 5 },
		}
		local root = MV:new({ x = 2, y = 3, w = 4, h = 3, role_type = "Major", zoom = true })
		local mid = MV:new({ w = 2, h = 1, role_type = "Minor", major = root, align = "cm", ax = 0.5, ay = -0.25 })
		local leaf = MV:new({ w = 1, h = 0.5, role_type = "Minor", major = mid, ox = 0.2, oy = 0.3 })
		local weak_child = MV:new({ w = 1.5, h = 1, role_type = "Minor", major = root, xy_bond = "Weak", scale_bond = "Weak", wh_bond = "Weak", ox = 1, oy = 1, zoom = true })
		local custom_wh_calls = 0
		local jd_box = MV:new({ w = 1, h = 1, role_type = "Major" })
		function jd_box:move_wh(dt)
			custom_wh_calls = custom_wh_calls + 1
			MV.move_wh(self, dt or 0.016)
		end
		local nodes = { root, mid, leaf, weak_child, jd_box }
		local snaps = {}
		local function step(n)
			for _ = 1, n do
				G.FRAMES.MOVE = G.FRAMES.MOVE + 1
				G.TIMERS.REAL = G.TIMERS.REAL + 0.016
				for _, node in ipairs(nodes) do node:move(0.016) end
			end
			local row = {}
			for _, node in ipairs(nodes) do
				row[#row + 1] = string.format("%.5f,%.5f,%.5f,%.5f,%.5f,%.5f|%.5f,%.5f,%.5f,%.5f,%.5f,%.5f|%.5f",
					node.T.x, node.T.y, node.T.w, node.T.h, node.T.r, node.T.scale,
					node.VT.x, node.VT.y, node.VT.w, node.VT.h, node.VT.r, node.VT.scale,
					node.shadow_parrallax.x)
			end
			snaps[#snaps + 1] = table.concat(row, " ; ")
		end

		step(5) -- settle
		root.T.x = 6; step(4) -- velocity motion
		root:hard_set_T(1, 2, 4, 3); step(3) -- hard_set_T jump on stationary Major
		root.juice = { scale = 0, scale_amt = 0.3, r = 0, r_amt = 0.2, start_time = G.TIMERS.REAL, end_time = G.TIMERS.REAL + 0.08 }; step(6) -- juice
		weak_child.states.hover.is = true; step(4); weak_child.states.hover.is = false; step(4) -- Weak scale_bond hover
		weak_child.pinch.x = true; step(4); weak_child.pinch.x = false; step(4) -- Weak wh_bond pinch
		mid.layered_parallax.x = 0.4; step(3) -- layered_parallax change
		mid.alignment.offset.x = 1.25; step(3) -- alignment offset change
		mid.alignment.type = "tr"; step(3) -- alignment type change
		G.ROOM.T.w = 20; step(3) -- room resize updates parallax
		step(10) -- long stationary stretch

		return table.concat(snaps, "\n"), custom_wh_calls
	end

	local MV_ref = make_moveable_class()
	empty_calls = 0
	local ref_snaps, ref_wh = run_moveable_script(MV_ref)
	local ref_empty = empty_calls

	local MV_shim = make_moveable_class()
	local mv_stats = S.install_moveable(MV_shim)
	assert(mv_stats, "install_moveable failed")
	empty_calls = 0
	local shim_snaps, shim_wh = run_moveable_script(MV_shim)
	local shim_empty = empty_calls

	check("Moveable: bit-for-bit identical transforms across all scenarios", shim_snaps, ref_snaps)
	check("Moveable: custom move_wh override always called", shim_wh, ref_wh)
	check("Moveable: stationary minors skipped move_with_major", mv_stats.minor_skips > 0, true)
	check("Moveable: stationary majors detected", mv_stats.major_stationary > 0, true)
	check("Moveable: get_major eliminates EMPTY() calls", shim_empty == 0 and ref_empty > 0, true)

	-- Dedicated 20-frame stationary UI tree check: after frame 1 settles, frames 2..20 skip 100%
	local MV_stat = make_moveable_class()
	local st_stats = S.install_moveable(MV_stat)
	G = {
		FRAMES = { MOVE = 0 },
		SETTINGS = { paused = false },
		TIMERS = { REAL = 0 },
		ROOM = { T = { w = 16, h = 9 } },
		exp_times = { xy = 0.5, r = 0.5, scale = 0.5, max_vel = 5 },
	}
	local sr = MV_stat:new({ x = 1, y = 1, w = 4, h = 3, role_type = "Major" })
	local sm = MV_stat:new({ w = 2, h = 1, role_type = "Minor", major = sr, align = "cm", ax = 0.5, ay = 0.5 })
	local sl = MV_stat:new({ w = 1, h = 0.5, role_type = "Minor", major = sm, ox = 0.2, oy = 0.2 })
	local sw = MV_stat:new({ x = 2, y = 2, w = 1, h = 1, role_type = "Minor", major = sr, xy_bond = "Weak", ox = 1, oy = 1 })
	for _ = 1, 20 do
		G.FRAMES.MOVE = G.FRAMES.MOVE + 1
		G.TIMERS.REAL = G.TIMERS.REAL + 0.016
		sr:move(0.016); sm:move(0.016); sl:move(0.016); sw:move(0.016)
	end
	check("Moveable stationary tree: 19/20 major stationary", st_stats.major_stationary, 19)
	check("Moveable stationary tree: 57/60 minor skips (100% after settle)", st_stats.minor_skips, 57)

	print(string.format("Moveable: dynamic skips=%d/%d, stationary skips=%d/%d, EMPTY calls %d -> %d",
		mv_stats.minor_skips, mv_stats.minor_skips + mv_stats.minor_calcs,
		st_stats.minor_skips, st_stats.minor_skips + st_stats.minor_calcs,
		ref_empty, shim_empty))
	G, EMPTY, MWM = nil, nil, nil
end

-- G.FUNCS.HUD_blind_debuff dirty check
do
	local recalcs = 0
	local box = {
		recalculate = function() recalcs = recalcs + 1 end,
		set_parent_child = function(self, def, parent)
			parent.children[#parent.children + 1] = { def = def, remove = function() end }
		end,
	}
	local G_mock = {
		UIT = { R = "R", T = "T" },
		C = { UI = { TEXT_LIGHT = {} } },
		HUD_blind = box,
		GAME = {
			blind = {
				chips = 300,
				chip_text = "300",
				disabled = false,
				loc_debuff_lines = { "All Hearts are debuffed", "" },
			},
		},
		FUNCS = {},
	}
	-- Verbatim SMODS HUD_blind_debuff structure
	G_mock.FUNCS.HUD_blind_debuff = function(e)
		local num_lines = #G_mock.GAME.blind.loc_debuff_lines
		while num_lines > 0 and G_mock.GAME.blind.loc_debuff_lines[num_lines] == "" do
			num_lines = num_lines - 1
		end
		local padding = 0.05
		if num_lines > 5 then
			local excess_height = (0.3 + padding) * (num_lines - 5)
			padding = padding - excess_height / (num_lines + 1)
		end
		e.config.padding = padding
		if G_mock.GAME.blind.update_loc_debuff_lines then
			for i = 1, #e.children do e.children[i]:remove(); e.children[i] = nil end
			G_mock.GAME.blind.update_loc_debuff_lines = nil
		end
		if num_lines > #e.children then
			for i = #e.children + 1, num_lines do
				e.UIBox:set_parent_child({ line = i }, e)
			end
		elseif num_lines < #e.children then
			for i = num_lines + 1, #e.children do e.children[i]:remove(); e.children[i] = nil end
		end
		e.UIBox:recalculate()
		assert(G_mock.HUD_blind == e.UIBox)
	end

	local hstats = S.install_hud_blind_debuff(G_mock)
	assert(hstats, "install_hud_blind_debuff failed")
	local elem = { config = {}, children = {}, UIBox = box }

	G_mock.FUNCS.HUD_blind_debuff(elem)
	check("HUD_blind_debuff: first call runs", recalcs, 1)
	G_mock.FUNCS.HUD_blind_debuff(elem)
	G_mock.FUNCS.HUD_blind_debuff(elem)
	check("HUD_blind_debuff: unchanged frames skip recalculate", recalcs, 1)
	check("HUD_blind_debuff: skipped count", hstats.skipped, 2)

	-- Line text change triggers recalculate
	G_mock.GAME.blind.loc_debuff_lines[1] = "All Spades are debuffed"
	G_mock.FUNCS.HUD_blind_debuff(elem)
	check("HUD_blind_debuff: text change reruns", recalcs, 2)
	G_mock.FUNCS.HUD_blind_debuff(elem)
	check("HUD_blind_debuff: skips again after text change", recalcs, 2)

	-- Adding a second non-empty line triggers recalculate
	G_mock.GAME.blind.loc_debuff_lines[2] = "Must play 5 cards"
	G_mock.FUNCS.HUD_blind_debuff(elem)
	check("HUD_blind_debuff: line count change reruns", recalcs, 3)
	check("HUD_blind_debuff: child count updated", #elem.children, 2)

	-- update_loc_debuff_lines flag triggers recalculate, and very next frame skips
	G_mock.GAME.blind.update_loc_debuff_lines = true
	G_mock.FUNCS.HUD_blind_debuff(elem)
	check("HUD_blind_debuff: update_loc_debuff_lines reruns", recalcs, 4)
	check("HUD_blind_debuff: flag cleared by raw", G_mock.GAME.blind.update_loc_debuff_lines, nil)
	G_mock.FUNCS.HUD_blind_debuff(elem)
	check("HUD_blind_debuff: next frame after flag skips", recalcs, 4)

	-- Blind chip change triggers recalculate
	G_mock.GAME.blind.chips = 600; G_mock.GAME.blind.chip_text = "600"
	G_mock.FUNCS.HUD_blind_debuff(elem)
	check("HUD_blind_debuff: blind chips change reruns", recalcs, 5)

	-- Assert failure still fires when HUD_blind ~= e.UIBox
	G_mock.HUD_blind = {}
	local ok_assert = pcall(G_mock.FUNCS.HUD_blind_debuff, elem)
	check("HUD_blind_debuff: preserves assert on mismatched UIBox", ok_assert, false)
end

-- HandyBalatro table_shallow_merge fast path
do
	-- Verbatim original from Mods/HandyBalatro/src/core/utils/table.lua:80-99
	local function orig_merge(target, source, ...)
		assert(type(target) == "table", "Target is not a table")
		local tables_to_merge = { source, ... }
		if #tables_to_merge == 0 then return target end
		for k, t in ipairs(tables_to_merge) do
			assert(type(t) == "table", string.format("Expected a table as parameter %d", k))
		end
		for i = 1, #tables_to_merge do
			local from = tables_to_merge[i]
			for k, v in pairs(from) do target[k] = v end
		end
		return target
	end

	local Handy_mock = { utils = { table_shallow_merge = orig_merge } }
	local fast_merge = S.install_handy_merge(Handy_mock)
	assert(fast_merge and Handy_mock.utils.table_shallow_merge == fast_merge, "install_handy_merge failed")

	-- Happy paths: 0, 1, 2, 3 sources, trailing nil, overwriting keys
	local merge_cases = {
		{ {}, nil },
		{ { a = 1 }, { b = 2 } },
		{ { a = 1, b = 2 }, { b = 20, c = 3 }, { c = 30, d = 4 } },
		{ { a = 1 }, { b = 2 }, { c = 3 }, { d = 4, a = 9 } },
		{ { x = 1 }, { y = 2 }, nil },
	}
	for i, mc in ipairs(merge_cases) do
		local t1, t2 = copy_table(mc[1]), copy_table(mc[1])
		local r1 = orig_merge(t1, unpack(mc, 2, table.maxn(mc)))
		local r2 = fast_merge(t2, unpack(mc, 2, table.maxn(mc)))
		check("handy merge case " .. i .. " returns target", r2 == t2, true)
		local cmp = same(r1, r2, "handy_" .. i, true)
		if cmp ~= true then fails = fails + 1; print("FAIL handy merge: " .. cmp) end
	end

	-- Error paths: exact error messages match original
	local err_cases = {
		{ "not_a_table", {} },
		{ nil, {} },
		{ {}, "bad1" },
		{ {}, {}, "bad2" },
		{ {}, {}, {}, 123 },
	}
	for i, ec in ipairs(err_cases) do
		local ok1, e1 = pcall(orig_merge, unpack(ec, 1, table.maxn(ec)))
		local ok2, e2 = pcall(fast_merge, unpack(ec, 1, table.maxn(ec)))
		check("handy merge err " .. i .. " ok", ok1, ok2)
		check("handy merge err " .. i .. " msg",
			(tostring(e1):gsub("^.-:%d+: ", "")),
			(tostring(e2):gsub("^.-:%d+: ", "")))
	end
end

-- SMODS DrawStep plan: same funcs, same order, same arguments as smods' Card:draw
do
	local function make_env()
		local E = { DrawSteps = {}, DrawStep = {} }
		local cls = E.DrawStep
		cls.obj_buffer = {}
		cls.layers = { card = true, both = true }
		cls.conditions = {}
		-- Verbatim from smods src/card_draw.lua.
		cls.check_individual_condition = function(self, card, layer, k, v)
			if k == 'vortex' then return not not card.vortex == v end
			if k == 'facing' then return card.sprite_facing == v end
			if k == 'front_hidden' then return not not card.front_hidden == v end
			return true
		end
		cls.check_conditions = function(self, card, layer)
			if not self.layers[layer] then return end
			for k, v in pairs(self.conditions) do
				if not self:check_individual_condition(card, layer, k, v) then return end
			end
			return true
		end
		return E
	end

	local function register(E, key, conditions, layers)
		local step = setmetatable({
			key = key,
			conditions = conditions or {},
			layers = layers or { both = true, card = true },
		}, { __index = E.DrawStep })
		E.DrawSteps[key] = step
		E.DrawStep.obj_buffer[#E.DrawStep.obj_buffer + 1] = key
		return step
	end

	-- Verbatim from smods src/card_draw.lua.
	local function smods_draw(E)
		return function(self, layer)
			layer = layer or 'both'
			self.hover_tilt = 1
			if not self.states.visible then return end
			for _, k in ipairs(E.DrawStep.obj_buffer) do
				if E.DrawSteps[k]:check_conditions(self, layer) then E.DrawSteps[k].func(self, layer) end
			end
		end
	end

	local function build()
		local E = make_env()
		register(E, "a_empty")
		register(E, "b_facing_front", { facing = "front" })
		register(E, "c_facing_back", { facing = "back" })
		register(E, "d_vortex", { vortex = true })
		register(E, "e_not_vortex", { vortex = false })
		register(E, "f_front_hidden", { front_hidden = true })
		register(E, "g_mixed", { facing = "front", vortex = false, front_hidden = false })
		register(E, "h_card_only", {}, { card = true })
		register(E, "i_shadow_only", { facing = "front" }, { shadow = true })
		register(E, "j_unknown_key", { not_a_builtin = true })
		local cic = register(E, "k_custom_cic", { facing = "front" })
		cic.check_individual_condition = function(self, card, layer, k, v) return card.id % 2 == 0 end
		local cc = register(E, "l_custom_cc", { facing = "front" })
		cc.check_conditions = function(self, card, layer) return card.id ~= 1 end
		return E
	end

	local cards = {
		{ id = 1, states = { visible = true }, sprite_facing = "front", vortex = false },
		{ id = 2, states = { visible = true }, sprite_facing = "back", vortex = true },
		{ id = 3, states = { visible = true }, sprite_facing = "front", vortex = true, front_hidden = true },
		{ id = 4, states = { visible = false }, sprite_facing = "front", vortex = false },
	}

	-- Run every card through every layer and record the step funcs that ran.
	local function run(E, install)
		local log = {}
		for k, step in pairs(E.DrawSteps) do
			step.func = function(card, layer)
				log[#log + 1] = k .. " " .. tostring(layer) .. " " .. tostring(card.id)
			end
		end
		local Card = { draw = smods_draw(E) }
		if install then
			local ret = install(Card, E)
			assert(type(ret) == "table", "draw plan install returned nothing")
		end
		for _, card in ipairs(cards) do
			for _, layer in ipairs({ "both", "card", "shadow" }) do Card.draw(card, layer) end
			Card.draw(card)
		end
		return Card, table.concat(log, ",")
	end

	local CardOrig, expected = run(build())
	local CardFast, got = run(build(), S.install_draw_plan)
	check("draw plan: same steps in the same order as smods Card:draw", got, expected)
	check("draw plan: drew a realistic number of steps", expected:find("a_empty both 1") ~= nil, true)

	-- A change to a card's state still changes which steps run.
	cards[1].sprite_facing = "back"
	cards[2].vortex = false
	local _, exp_changed = run(build())
	local _, got_changed = run(build(), S.install_draw_plan)
	check("draw plan: state changes handled", got_changed, exp_changed)
	cards[1].sprite_facing = "front"
	cards[2].vortex = true

	-- A step registered after install is picked up on the next draw.
	local E_fast = build()
	local CardFast2 = run(E_fast, S.install_draw_plan)
	register(E_fast, "z_late", { facing = "back" })
	local E_late = build()
	register(E_late, "z_late", { facing = "back" })
	local _, exp_late = run(E_late)
	local _, got_late = (function()
		local log = {}
		for k, step in pairs(E_fast.DrawSteps) do
			step.func = function(card, layer) log[#log + 1] = k .. " " .. tostring(layer) .. " " .. tostring(card.id) end
		end
		for _, card in ipairs(cards) do
			for _, layer in ipairs({ "both", "card", "shadow" }) do CardFast2.draw(card, layer) end
			CardFast2.draw(card)
		end
		return CardFast2, table.concat(log, ",")
	end)()
	check("draw plan: step added after install is picked up", got_late, exp_late)
end

-- Rough timing under LuaJIT (the web build runs PUC Lua, so only the ratio hints).
local clock = os.clock
local tbl = { m_steel = true }
local t0 = clock(); for _ = 1, 200000 do orig_copy(tbl) end
local t1 = clock(); for _ = 1, 200000 do copy_table(tbl) end
local t2 = clock()
print(string.format("copy_table {m_steel=true}: original %.2f us, shim %.2f us (LuaJIT)", (t1 - t0) * 5, (t2 - t1) * 5))

if fails > 0 then print("PERF SHIMS FAIL (" .. fails .. ")"); os.exit(1) end
print("PERF SHIMS OK")
