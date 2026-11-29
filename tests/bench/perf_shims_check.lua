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

-- Rough timing under LuaJIT (the web build runs PUC Lua, so only the ratio hints).
local clock = os.clock
local tbl = { m_steel = true }
local t0 = clock(); for _ = 1, 200000 do orig_copy(tbl) end
local t1 = clock(); for _ = 1, 200000 do copy_table(tbl) end
local t2 = clock()
print(string.format("copy_table {m_steel=true}: original %.2f us, shim %.2f us (LuaJIT)", (t1 - t0) * 5, (t2 - t1) * 5))

if fails > 0 then print("PERF SHIMS FAIL (" .. fails .. ")"); os.exit(1) end
print("PERF SHIMS OK")
