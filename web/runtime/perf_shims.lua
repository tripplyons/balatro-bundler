-- Per-frame CPU shims for the web build (PUC Lua 5.1 in wasm). Web builds only.
-- Load it once at the end of main.lua, after compat51.lua and the game's
-- functions/misc_functions.lua, and before love.load (mods load there):
--   require("lovely_bake.perf_shims")
-- The string.format, copy_table and text drawable shims give the same results
-- as the code they replace; only the cost changes. The check_for_unlock cache
-- may delay an unlock by up to half a second (approved by the user). Tests:
-- luajit tests/bench/perf_shims_check.lua, tests/bench/unlock_test.lua and
-- tests/bench/text_reuse_test.lua.
if rawget(_G, "jit") or rawget(_G, "__LOVELY_BAKE_PERF_SHIMS") then return end
rawset(_G, "__LOVELY_BAKE_PERF_SHIMS", true)

local M = {}
local type, select, next, getmetatable, setmetatable = type, select, next, getmetatable, setmetatable

local function upvalue(f, name)
	if type(f) ~= "function" then return nil end
	for i = 1, 255 do
		local n, v = debug.getupvalue(f, i)
		if not n then return nil end
		if n == name then return v end
	end
end

-- string.format -------------------------------------------------------------
-- compat51.lua wraps string.format so %s accepts any value, as in LuaJIT. Its
-- wrapper checks each argument with select(i, ...), which costs about twice a
-- raw call. Here calls with up to three arguments, all strings or numbers, go
-- straight to the C function under the raw pcall. If that call fails, the
-- compat51 wrapper runs it again and raises its own error, so results and error
-- messages (which name the failing file and line) stay exactly the same.
do
	local slow = string.format
	local raw_format = upvalue(slow, "raw_format")
	local raw_pcall = upvalue(pcall, "raw_pcall") -- compat51's pcall wrapper keeps the original
	if type(raw_format) == "function" and type(raw_pcall) == "function" and upvalue(slow, "fix_format") then
		local function plain(v)
			local t = type(v)
			return t == "string" or t == "number"
		end
		string.format = function(fmt, ...)
			local n = select("#", ...)
			if n == 1 then
				local a = ...
				if plain(a) then
					local ok, r = raw_pcall(raw_format, fmt, a)
					if ok then return r end
				end
			elseif n == 2 then
				local a, b = ...
				if plain(a) and plain(b) then
					local ok, r = raw_pcall(raw_format, fmt, a, b)
					if ok then return r end
				end
			elseif n == 3 then
				local a, b, c = ...
				if plain(a) and plain(b) and plain(c) then
					local ok, r = raw_pcall(raw_format, fmt, a, b, c)
					if ok then return r end
				end
			end
			return slow(fmt, ...)
		end
		M.format_fast = true
	end
end

-- copy_table ----------------------------------------------------------------
-- Balatro's copy_table (functions/misc_functions.lua) calls itself for every
-- key and value, tables or not. smods' enhancement cache copies a table on each
-- read, so a round frame makes about 3000 such calls. This version recurses
-- only into tables. It recurses through the global name, as the original
-- does, visits keys in the same order, and sets the metatable the same way
-- (setmetatable(copy, nil) does nothing, so it is skipped).
do
	local raw_copy = rawget(_G, "copy_table")
	if type(raw_copy) == "function" then
		M.raw_copy_table = raw_copy
		local function fast_copy(O)
			if type(O) ~= "table" then return O end
			local copy = {}
			for k, v in next, O, nil do
				if type(k) == "table" then k = copy_table(k) end
				if type(v) == "table" then v = copy_table(v) end
				copy[k] = v
			end
			local mt = getmetatable(O)
			if mt ~= nil then setmetatable(copy, copy_table(mt)) end
			return copy
		end
		rawset(_G, "copy_table", fast_copy)
		M.copy_table = fast_copy
	end
end

-- check_for_unlock({type = 'min_hand_size'}) ----------------------------------
-- smods' CardArea:handle_card_limit makes this call for G.hand on every frame.
-- It runs every locked card's unlock check (275 in a new profile, mostly
-- Paperback jokers that scan the whole deck), which took 2.7-5.8 ms of each
-- round frame in headless Chrome. The user approved caching it with a short
-- delay ("caching checks is fine"). Only a call whose argument is exactly
-- {type = 'min_hand_size'} is cached; every other check_for_unlock call runs
-- as before. A cached call runs for real when any of these changed since the
-- last real run: a card change counter (set_ability, set_edition, set_seal,
-- set_base, add_sticker, remove_sticker), hand size, card counts in hand,
-- deck, playing cards, jokers and consumables, the joker cards themselves,
-- money, round, ante, game state, or the run. Otherwise it runs at least every
-- INTERVAL seconds, so changes the signature does not see (for example a
-- card's perma_bonus) unlock within that delay. Unlocks are never lost.
-- Skipped runs also skip Card:get_id's math.random draws for rankless cards.
-- Seeded results do not depend on them: pseudorandom() and
-- pseudorandom_element() call math.randomseed before each draw.
do
	local raw_cfu = rawget(_G, "check_for_unlock")
	local getTime = love and love.timer and love.timer.getTime
	if type(raw_cfu) == "function" and getTime then
		local INTERVAL = 0.5
		local stats = { calls = 0, runs = 0, interval = INTERVAL }
		M.unlock_cache = stats
		local counter = 0
		local hooked = false
		local cur, last = { n = 0 }, { n = 0 }
		local last_run = -math.huge

		-- Card methods are hooked on first use, after smods and the mods have
		-- replaced them (smods redefines several in src/overrides.lua).
		local function hook_cards()
			hooked = true
			if type(Card) ~= "table" then return end
			for _, name in ipairs({ "set_ability", "set_edition", "set_seal", "set_base", "add_sticker", "remove_sticker" }) do
				local raw = Card[name]
				if type(raw) == "function" then
					Card[name] = function(...)
						counter = counter + 1
						return raw(...)
					end
				end
			end
		end

		local function count(area) return area and area.cards and #area.cards end

		-- Fill t with the current signature; return the number of slots.
		local function snapshot(t)
			local GG, hand, game = G, G.hand, G.GAME
			local cfg = hand and hand.config
			t[1] = counter
			t[2] = cfg and cfg.card_limits and cfg.card_limits.total_slots
			t[3] = cfg and cfg.card_limit
			t[4] = count(hand)
			t[5] = GG.playing_cards
			t[6] = GG.playing_cards and #GG.playing_cards
			t[7] = count(GG.deck)
			t[8] = count(GG.consumeables)
			t[9] = game
			t[10] = game and game.dollars
			t[11] = game and game.round
			t[12] = game and game.round_resets and game.round_resets.ante
			t[13] = game and game.starting_params and game.starting_params.hand_size
			t[14] = GG.STATE
			local jokers = GG.jokers and GG.jokers.cards
			t[15] = jokers and #jokers
			local n = 15
			if jokers then
				for i = 1, #jokers do
					local j = jokers[i]
					t[n + 1], t[n + 2] = j, j.config and j.config.center
					n = n + 2
				end
			end
			for i = n + 1, t.n do t[i] = nil end
			t.n = n
			return n
		end

		local function same(a, b)
			if a.n ~= b.n then return false end
			for i = 1, a.n do
				if a[i] ~= b[i] then return false end
			end
			return true
		end

		local function cached(args)
			if type(args) ~= "table" or args.type ~= "min_hand_size" then return false end
			local k = next(args)
			if next(args, k) ~= nil then return false end -- other fields: not the per-frame call
			if type(G) ~= "table" then return false end
			if not hooked then hook_cards() end
			stats.calls = stats.calls + 1
			snapshot(cur)
			local now = getTime()
			if now - last_run < INTERVAL and same(cur, last) then return true end
			cur, last = last, cur
			last_run = now
			stats.runs = stats.runs + 1
			return false
		end

		local function cfu(args, ...)
			if cached(args) then return end
			return raw_cfu(args, ...)
		end
		rawset(_G, "check_for_unlock", cfu)
		M.check_for_unlock = cfu
		M.raw_check_for_unlock = raw_cfu
	end
end

-- Text drawable reuse ---------------------------------------------------------
-- smods' G.FUNCS.HUD_blind_debuff (src/overrides.lua) calls
-- G.HUD_blind:recalculate() on every frame of a run. UIBox:calculate_xywh sets
-- config.text_drawable = nil on every text node, so UIElement:update_text
-- makes a new love.graphics.newText(font, {G.C.WHITE, text}) for each of them
-- (3 per frame: "Score at least", the blind's chip count, "Reward: "). In
-- love.js one such call costs 1.4-1.6 ms; Text:set costs about 1 us.
-- Here a text node whose drawable was dropped gets back the Text object that
-- update_text made for it before, refilled with :set({G.C.WHITE, text}). In
-- LOVE 11, newText(font, t) builds an empty Text and calls set(t), so the
-- result is the same. Reuse happens only with the same font, and only for a
-- Text that update_text itself made (or reused), never for one other code put
-- there. Everything else in update_text (the ref_value check, recalculate,
-- JokerDisplay's version) still runs unchanged. Installed after love.load, so
-- it wraps whatever update_text the mods left.
do
	local function install(UIE)
		UIE = UIE or rawget(_G, "UIElement")
		if M.text_reuse or type(UIE) ~= "table" then return M.text_reuse end
		local raw = UIE.update_text
		if type(raw) ~= "function" then return end
		local spare = setmetatable({}, { __mode = "k" }) -- config -> { Text, font.FONT }
		local stats = { reused = 0, made = 0 }
		M.text_reuse = stats
		local function font_of(cfg)
			local lang = cfg.lang
			local f = cfg.font or (lang and lang.font)
			return f and f.FONT
		end
		-- After the original made a new Text, keep it for the next recalculate.
		local function remember(cfg, ...)
			local d = cfg.text_drawable
			if d ~= nil then
				spare[cfg] = { d, font_of(cfg) }
				stats.made = stats.made + 1
			end
			return ...
		end
		UIE.update_text = function(self, ...)
			local cfg = self.config
			local mine -- nil: nothing to make; false: the original makes a Text now
			if cfg and cfg.text and not cfg.text_drawable then
				-- The original sets cfg.lang this way before newText.
				cfg.lang = cfg.lang or G.LANG
				local s = spare[cfg]
				if s and s[2] ~= nil and s[2] == font_of(cfg) then
					s[1]:set({ G.C.WHITE, cfg.text })
					cfg.text_drawable = s[1]
					stats.reused = stats.reused + 1
					mine = s[1]
				else
					mine = false -- the original makes it in this call
				end
			end
			if mine ~= false then return raw(self, ...) end
			return remember(cfg, raw(self, ...))
		end
		return stats
	end
	M.install_text_reuse = install
	local raw_load = love and love.load
	if type(raw_load) == "function" then
		local function after(...)
			install()
			return ...
		end
		love.load = function(...)
			return after(raw_load(...))
		end
	end
end

package.loaded["lovely_bake.perf_shims"] = M
return M
