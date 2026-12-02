-- Per-frame CPU & GC shims for the web build (PUC Lua 5.1 in wasm). Web builds
-- only. Load once at the end of main.lua, after compat51.lua and the game's
-- functions/misc_functions.lua, and before love.load (mods load there):
--   require("lovely_bake.perf_shims")
-- The string.format, copy_table, text drawable, nuGC, SMODS enhancement/eval,
-- SMODS Card:draw dispatch, Moveable, HUD_blind_debuff and Handy merge shims
-- preserve gameplay results; only the CPU/GC cost changes. The check_for_unlock
-- cache may delay an unlock by up to half a second (approved by the user). Tests:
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
end

-- eval_card sticker & area_set fast path --------------------------------------
-- functions/common_events.lua's eval_card loops all ~18 SMODS.Sticker entries
-- calling card:calculate_sticker(context, k) even when card.ability[k] is nil
-- or sticker.calculate is nil, and allocates an area_set = {} lookup table on
-- every call. Installed before love.load so SMODS and Paperback wrap this fast
-- base cleanly; scoring / end-of-round branches with mod lovely patches delegate
-- straight to the original eval_card.
do
	local function install(raw_fn)
		local is_global = raw_fn == nil
		raw_fn = raw_fn or rawget(_G, "eval_card")
		if type(raw_fn) ~= "function" then return nil end
		if is_global and M.eval_card_stats then return M.eval_card_stats end
		local stats = { calls = 0, fast = 0, fallback = 0 }
		local function fast_eval_card(card, context)
			stats.calls = stats.calls + 1
			local S = rawget(_G, "SMODS")
			local GG = rawget(_G, "G")
			if not S or not S.Sticker or not S.Stickers or not GG then
				stats.fallback = stats.fallback + 1
				return raw_fn(card, context)
			end
			context = context or {}
			if not context.repetition_only then
				local ca = context.cardarea
				if (context.main_scoring and (ca == GG.play or ca == GG.hand))
					or (context.end_of_round and ca == GG.hand and context.playing_card_end_of_round) then
					stats.fallback = stats.fallback + 1
					return raw_fn(card, context)
				end
			end
			stats.fast = stats.fast + 1
			local ability = card.ability
			if not card:can_calculate(context.ignore_debuff, context.remove_playing_cards or context.joker_type_destroyed) then
				if ability.rental then
					local ret = {}
					ret[S.Stickers.rental] = card:calculate_sticker(context, "rental")
					return ret, {}
				end
				return {}, {}
			end
			local other = context.other_card
			if other and other.can_calculate and not other:can_calculate(context.ignore_other_debuff or context.ignore_debuff) then
				local vanilla_debuff_handling = false
				local cdh = S.custom_debuff_handling
				if cdh then
					local ckey = card.config.center_key
					for i = 1, #cdh do
						if ckey == cdh[i] then
							vanilla_debuff_handling = true
							break
						end
					end
				end
				if not vanilla_debuff_handling then return {}, {} end
			end

			local ret = {}
			local stickers = S.Stickers
			local buf = S.Sticker.obj_buffer

			if context.repetition_only then
				if ability.set == "Enhanced" then
					local enhancement = card:calculate_enhancement(context)
					if enhancement then ret.enhancement = enhancement end
				end
				if context.extra_enhancement then return ret end
				if card.edition then
					local edition = card:calculate_edition(context)
					if edition then ret.edition = edition end
				end
				if card.seal then
					local seals = card:calculate_seal(context)
					if seals then ret.seals = seals end
				end
				for i = 1, #buf do
					local k = buf[i]
					if ability[k] then
						local v = stickers[k]
						if v and type(v.calculate) == "function" then
							local sticker = card:calculate_sticker(context, k)
							if sticker then ret[v] = sticker end
						end
					end
				end
				if ability.repetitions and ability.repetitions > 0 then
					ret.seals = ret.seals or { card = card, message = localize("k_again_ex") }
					ret.seals.repetitions = (ret.seals.repetitions and ret.seals.repetitions + ability.repetitions) or ability.repetitions
				end
				if ability.perma_repetitions and ability.perma_repetitions > 0 then
					ret.seals = ret.seals or { card = card, message = localize("k_again_ex") }
					ret.seals.repetitions = (ret.seals.repetitions and ret.seals.repetitions + ability.perma_repetitions) or ability.perma_repetitions
				end
				return ret
			end

			if ability.set == "Enhanced" then
				local enhancement = card:calculate_enhancement(context)
				if enhancement then ret.enhancement = enhancement end
			end
			if context.extra_enhancement then return ret end
			if card.edition then
				local edition = card:calculate_edition(context)
				if edition then ret.edition = edition end
			end
			if card.seal then
				local seals = card:calculate_seal(context)
				if seals then ret.seals = seals end
			end
			for i = 1, #buf do
				local k = buf[i]
				if ability[k] then
					local v = stickers[k]
					if v and type(v.calculate) == "function" then
						local sticker = card:calculate_sticker(context, k)
						if sticker then ret[v] = sticker end
					end
				end
			end

			local post_trig = {}
			local area = card.area
			if area then
				local areas = S.get_card_areas("jokers")
				local in_joker_area = false
				for i = 1, #areas do
					if areas[i] == area then
						in_joker_area = true
						break
					end
				end
				if in_joker_area then
					local jokers, triggered = card:calculate_joker(context)
					if jokers == true then jokers = { remove = true } end
					if type(jokers) ~= "table" then jokers = nil end
					if jokers or triggered then
						ret.jokers = jokers
						if not (jokers and jokers.no_retrigger) then
							local retriggers = S.calculate_retriggers(card, context, ret)
							if next(retriggers) then
								ret.retriggers = retriggers
							end
						end
						if S.optional_features.post_trigger and S.can_context_post_trigger(context) then
							S.calculate_context({
								blueprint_card = context.blueprint_card,
								post_trigger = true,
								other_card = card,
								other_context = context,
								other_ret = ret,
							}, post_trig)
						end
					end
				end
			end

			return ret, post_trig
		end
		if is_global then
			M.raw_eval_card = raw_fn
			M.eval_card = fast_eval_card
			M.eval_card_stats = stats
			rawset(_G, "eval_card", fast_eval_card)
			return stats
		end
		return fast_eval_card, stats
	end
	M.install_eval_card = install
	if type(rawget(_G, "eval_card")) == "function" then
		install()
	end
end

-- nuGC scoring GC spike fix ---------------------------------------------------
-- HandyBalatro raises nuGC's time_budget to 33.3 ms during HAND_PLAYED, and
-- vanilla nuGC ignores collectgarbage("step", 1)'s cycle-complete return value
-- while calling love.timer.getTime() (WASM->JS) up to 1000 times per frame.
-- Here we break as soon as a GC cycle finishes, step in larger chunks (8 KB)
-- with batched clock checks, and cap the per-frame web budget while preserving
-- memory_ceiling emergency collection and collectgarbage("stop").
do
	local function install(opts)
		local custom = type(opts) == "table"
		if not custom and M.nugc then return M.nugc end
		local raw = (custom and opts.raw) or rawget(_G, "nuGC")
		local getTime = (custom and opts.getTime) or (love and love.timer and love.timer.getTime)
		local cg = (custom and opts.collectgarbage) or collectgarbage
		if type(raw) ~= "function" or type(getTime) ~= "function" then return nil end

		local STEP_SIZE = (custom and opts.step_size) or 8
		local MAX_STEPS = (custom and opts.max_steps) or 125
		local CHECK_EVERY = (custom and opts.check_every) or 2
		local DEFAULT_BUDGET = (custom and opts.default_budget) or 3e-4
		local HAND_PLAYED_BUDGET = (custom and opts.hand_played_budget) or 1.5e-3
		local MAX_BUDGET = (custom and opts.max_budget) or 1.5e-3
		local stats = { calls = 0, steps = 0, cycle_breaks = 0, emergency = 0 }

		local function fast_nugc(time_budget, memory_ceiling, disable_otherwise)
			stats.calls = stats.calls + 1
			local GG = rawget(_G, "G")
			if time_budget == nil then
				if GG and GG.STATES and GG.STATE == GG.STATES.HAND_PLAYED then
					time_budget = HAND_PLAYED_BUDGET
				else
					time_budget = DEFAULT_BUDGET
				end
			elseif time_budget > MAX_BUDGET then
				time_budget = MAX_BUDGET
			end
			memory_ceiling = memory_ceiling or 300

			if time_budget > 0 then
				local start_time = getTime()
				local steps = 0
				while steps < MAX_STEPS do
					local finished = cg("step", STEP_SIZE)
					steps = steps + 1
					if finished then
						stats.cycle_breaks = stats.cycle_breaks + 1
						break
					end
					if steps % CHECK_EVERY == 0 and getTime() - start_time >= time_budget then
						break
					end
				end
				stats.steps = stats.steps + steps
			end

			if cg("count") / 1024 > memory_ceiling then
				cg("collect")
				stats.emergency = stats.emergency + 1
			end
			if disable_otherwise then
				cg("stop")
			end
		end

		if not custom then
			M.raw_nuGC = raw
			M.nuGC = fast_nugc
			M.nugc = stats
			rawset(_G, "nuGC", fast_nugc)
			return stats
		end
		return fast_nugc, stats
	end
	M.install_nugc = install
end

-- SMODS enhancement cache & Card:should_hide_front ----------------------------
-- Eliminates double enh_cache:read / double copy_table on hit, adds zero-copy
-- raw reads for SMODS.has_enhancement and SMODS.has_playing_card_property,
-- removes temporary {} allocations and reuses one weak metatable on clear().
-- Always run the SMODS context on a cache miss. Mods can dispatch through
-- helpers and construct context keys dynamically.
do
	local WEAK_K = { __mode = "k" }

	local function install(SMODS_tbl, Card_tbl)
		local custom = SMODS_tbl ~= nil or Card_tbl ~= nil
		if not custom and M.smods_enh then return M.smods_enh end
		local S = SMODS_tbl or rawget(_G, "SMODS")
		local C = Card_tbl or rawget(_G, "Card")
		if type(S) ~= "table" or type(S.enh_cache) ~= "table" or type(S.get_enhancements) ~= "function" then
			return nil
		end

		local stats = {
			cache_hits = 0,
			context_calcs = 0,
			clears = 0,
		}
		local enh_cache = S.enh_cache

		local function copy_enh_map(src, omit_key)
			local ret = {}
			for k, v in next, src do
				if k ~= omit_key then
					ret[k] = type(v) == "table" and copy_table(v) or v
				end
			end
			return ret
		end

		enh_cache.clear = function(self)
			stats.clears = stats.clears + 1
			if self.data == nil or next(self.data) ~= nil then
				self.data = setmetatable({}, WEAK_K)
			end
		end
		enh_cache.read = function(self, key, extra_only)
			local raw = self.data[key]
			if not raw then return nil end
			return copy_enh_map(raw, extra_only and key.config.center.key or nil)
		end
		enh_cache.read_raw = function(self, key)
			return self.data[key]
		end
		if enh_cache.data == nil then
			enh_cache.data = setmetatable({}, WEAK_K)
		else
			setmetatable(enh_cache.data, WEAK_K)
		end

		local function compute_enhancements(card, GG)
			stats.context_calcs = stats.context_calcs + 1
			local centers = GG.P_CENTERS
			local enhancements = {}
			local ckey = card.config.center.key
			if ckey ~= "c_base" and centers[ckey] then
				enhancements[ckey] = true
			end
			local calc_return = {}
			S.calculate_context({ other_card = card, check_enhancement = true, no_blueprint = true }, calc_return)
			for _, eval in next, calc_return do
				for key, eval2 in next, eval do
					if type(eval2) == "table" then
						for key2 in next, eval2 do
							if centers[key2] then enhancements[key2] = true end
						end
					else
						if centers[key] then enhancements[key] = true end
					end
				end
			end
			enh_cache:write(card, enhancements)
			return enhancements
		end

		S.get_enhancements = function(card, extra_only)
			local GG = rawget(_G, "G")
			if not S.optional_features.quantum_enhancements or not GG.hand or GG.OVERLAY_MENU then
				return not extra_only and card.ability.set == "Enhanced" and { [card.config.center.key] = true } or {}
			end
			local cached = enh_cache.data[card]
			if cached then
				stats.cache_hits = stats.cache_hits + 1
				return copy_enh_map(cached, extra_only and card.config.center.key or nil)
			end
			local computed = compute_enhancements(card, GG)
			return copy_enh_map(computed, extra_only and card.config.center.key or nil)
		end

		S.has_enhancement = function(card, key)
			local ckey = card.config.center.key
			if ckey == key then return true end
			local GG = rawget(_G, "G")
			if not S.optional_features.quantum_enhancements or not GG.hand or GG.OVERLAY_MENU then
				return false
			end
			local cached = enh_cache.data[card]
			if cached then
				stats.cache_hits = stats.cache_hits + 1
				return cached[key] and true or false
			end
			local computed = compute_enhancements(card, GG)
			return computed[key] and true or false
		end

		S.has_playing_card_property = function(card, key)
			local GG = rawget(_G, "G")
			local centers = GG.P_CENTERS
			local ckey = card.config.center.key
			if key == "should_hide_front" then
				if card.ability.set == "Enhanced" then
					local c = centers[ckey]
					if c and c[key] then return true end
				end
			else
				if not S.optional_features.quantum_enhancements or not GG.hand or GG.OVERLAY_MENU then
					if card.ability.set == "Enhanced" then
						local c = centers[ckey]
						if c and c[key] then return true end
					end
				else
					local cached = enh_cache.data[card]
					if cached then
						stats.cache_hits = stats.cache_hits + 1
						for k in next, cached do
							local c = centers[k]
							if c and c[key] then return true end
						end
					else
						local computed = compute_enhancements(card, GG)
						for k in next, computed do
							local c = centers[k]
							if c and c[key] then return true end
						end
					end
				end
			end
			local ed = card.edition
			if ed then
				local ek = ed.key
				local ec = ek and centers[ek]
				if ec and ec[key] then return true end
			end
			local seal = card.seal
			if seal then
				local sc = GG.P_SEALS[seal]
				if sc and sc[key] then return true end
			end
			local ability = card.ability
			if ability and S.Stickers then
				for k, v in next, S.Stickers do
					if v[key] and ability[k] then return true end
				end
			end
			return false
		end

		if type(C) == "table" and type(C.should_hide_front) == "function" then
			C.should_hide_front = function(self)
				local dc = self.delay_center
				if dc and dc.replace_base_card then return true end
				return S.has_playing_card_property(self, "replace_base_card")
			end
		end

		if not custom then
			M.smods_enh = stats
		end
		return stats
	end
	M.install_smods_enh = install
end

-- Moveable:align_to_major / move / get_major ----------------------------------
-- Vanilla align_to_major unconditionally sets self.NEW_ALIGNMENT = true on
-- every frame, defeating Moveable:move's STATIONARY fast path and forcing
-- move_with_major + get_major + EMPTY() on hundreds of stationary UI elements.
-- Here align_to_major only sets NEW_ALIGNMENT when alignment actually changes,
-- Moveable:move fast-paths settled Major and Minor nodes while preserving all
-- velocity, juice, zoom, hover, drag, pinch, parallax, and custom method
-- overrides (such as JokerDisplayBox:move_wh), and get_major reuses its cache
-- tables without calling EMPTY().
do
	local string_find = string.find

	local function install(Moveable_tbl, opts)
		local custom = Moveable_tbl ~= nil
		if not custom and M.moveable and type(opts) ~= "table" then return M.moveable end
		local MV = Moveable_tbl or rawget(_G, "Moveable")
		if type(MV) ~= "table" or type(MV.move) ~= "function" or type(MV.align_to_major) ~= "function" then
			return nil
		end
		-- A settled major's _ps_m snapshot already equals its live rect, so the
		-- 13 unconditional stores are dead work. Last write wins is identical.
		local resnapshot_stationary = type(opts) == "table" and opts.resnapshot_stationary == true

		local raw_glue_to_major = MV.glue_to_major
		local raw_move_juice = MV.move_juice
		local raw_move_xy = MV.move_xy
		local raw_move_r = MV.move_r
		local raw_move_scale = MV.move_scale
		local raw_move_wh = MV.move_wh
		local raw_calc_parrallax = MV.calculate_parrallax
		local raw_move_with_major = MV.move_with_major
		local stats = {
			minor_skips = 0,
			minor_calcs = 0,
			major_stationary = 0,
			major_moving = 0,
		}

		local function fast_align_to_major(self)
			local al = self.alignment
			local atype = al.type
			local type_changed = atype ~= al.prev_type
			if type_changed then
				al.type_list = {
					a = atype == "a",
					m = string_find(atype, "m", 1, true),
					c = string_find(atype, "c", 1, true),
					b = string_find(atype, "b", 1, true),
					t = string_find(atype, "t", 1, true),
					l = string_find(atype, "l", 1, true),
					r = string_find(atype, "r", 1, true),
					i = string_find(atype, "i", 1, true),
				}
				al.prev_type = atype
			end
			local tl = al.type_list
			if not tl then return end
			local major = self.role.major
			if tl.a or not major then
				if type_changed then self.NEW_ALIGNMENT = true end
				return
			end

			local majorT = major.T
			local T = self.T
			local midT = self.Mid.T
			local aoff = al.offset
			local roff = self.role.offset
			local old_ox, old_oy = roff.x, roff.y
			local old_tx, old_ty = T.x, T.y
			local ox, oy = old_ox, old_oy

			if tl.m then
				ox = 0.5 * majorT.w - midT.w / 2 + aoff.x - midT.x + T.x
			end
			if tl.c then
				oy = 0.5 * majorT.h - midT.h / 2 + aoff.y - midT.y + T.y
			end
			if tl.b then
				if tl.i then
					oy = aoff.y + majorT.h - T.h
				else
					oy = aoff.y + majorT.h
				end
			end
			if tl.r then
				if tl.i then
					ox = aoff.x + majorT.w - T.w
				else
					ox = aoff.x + majorT.w
				end
			end
			if tl.t then
				if tl.i then
					oy = aoff.y
				else
					oy = aoff.y - T.h
				end
			end
			if tl.l then
				if tl.i then
					ox = aoff.x
				else
					ox = aoff.x - T.w
				end
			end

			ox = ox or 0
			oy = oy or 0
			local tx = majorT.x + ox
			local ty = majorT.y + oy

			local po = al.prev_offset
			if type_changed or al._prev_major ~= major or not po
				or po.x ~= aoff.x or po.y ~= aoff.y
				or ox ~= old_ox or oy ~= old_oy
				or tx ~= old_tx or ty ~= old_ty then
				self.NEW_ALIGNMENT = true
			end

			roff.x, roff.y = ox, oy
			T.x, T.y = tx, ty
			al._prev_major = major
			if not po then
				al.prev_offset = { x = aoff.x, y = aoff.y }
			else
				po.x, po.y = aoff.x, aoff.y
			end
		end

		local function fast_get_major(self)
			local role = self.role
			if role.role_type ~= "Major" and role.major ~= self and role.xy_bond ~= "Weak" and role.r_bond ~= "Weak" then
				local frame = self.FRAME
				local fm = frame.MAJOR
				if not fm or G.REFRESH_FRAME_MAJOR_CACHE then
					fm = fm or frame.OLD_MAJOR
					if not fm then fm = {} end
					frame.MAJOR = fm
					local off = fm.offset or self.temp_offs
					if not off then
						off = {}
						self.temp_offs = off
					end
					local major = role.major:get_major()
					fm.major = major.major
					fm.offset = off
					local moff = major.offset
					local roff = role.offset
					local lp = self.layered_parallax
					off.x = moff.x + roff.x + lp.x
					off.y = moff.y + roff.y + lp.y
				end
				return fm
			else
				local args = self.ARGS
				local gm = args.get_major
				if not gm then
					gm = { major = self, offset = { x = 0, y = 0 } }
					args.get_major = gm
				else
					gm.major = self
					local off = gm.offset
					if not off then
						gm.offset = { x = 0, y = 0 }
					else
						off.x = 0
						off.y = 0
					end
				end
				return gm
			end
		end

		local function fast_move(self, dt)
			local GG = G
			local frame = self.FRAME
			local gframe = GG.FRAMES.MOVE
			if frame.MOVE >= gframe then return end
			frame.OLD_MAJOR = frame.MAJOR
			frame.MAJOR = nil
			frame.MOVE = gframe
			if not self.created_on_pause and GG.SETTINGS.paused then return end

			local al = self.alignment
			if self.align_to_major ~= fast_align_to_major then
				self:align_to_major()
			elseif al then
				local tl = al.type_list
				if al.type ~= al.prev_type or (tl and not tl.a) then
					fast_align_to_major(self)
				end
			end

			self.CALCING = nil
			local role = self.role
			local rtype = role.role_type
			if rtype == "Glued" then
				local major = role.major
				if major then
					if self.glue_to_major ~= raw_glue_to_major then
						self:glue_to_major(major)
					else
						-- Moveable:glue_to_major inlined; self.T is the major's
						-- own T by then, so the centering term uses mT.w.
						local mT, mVT = major.T, major.VT
						local VT = self.VT
						self.T = mT
						VT.x = mVT.x + (0.5 * (1 - mVT.w / mT.w) * mT.w)
						VT.y = mVT.y
						VT.w = mVT.w
						VT.h = mVT.h
						VT.r = mVT.r
						VT.scale = mVT.scale
						self.pinch = major.pinch
						self.shadow_parrallax = major.shadow_parrallax
					end
				end
			elseif rtype == "Minor" and role.major then
				local major = role.major
				if major.FRAME.MOVE < gframe then major:move(dt) end
				local stat = major.STATIONARY
				self.STATIONARY = stat
				local T = self.T
				local VT = self.VT
				local roff = role.offset
				local lp = self.layered_parallax
				local room = GG.ROOM
				local room_w = room and room.T.w
				local cfg = self.config
				local need = (not stat) or self.NEW_ALIGNMENT or (cfg and cfg.refresh_movement)
					or self.juice or GG.REFRESH_FRAME_MAJOR_CACHE
					or self.move_with_major ~= raw_move_with_major
					or self.calculate_parrallax ~= raw_calc_parrallax
				if not need then
					if role.xy_bond == "Weak" then
						local vel = self.velocity
						if self.move_xy ~= raw_move_xy
							or T.x ~= VT.x or T.y ~= VT.y
							or vel.x > 0.01 or vel.x < -0.01
							or vel.y > 0.01 or vel.y < -0.01 then
							need = true
						end
					end
					if not need and role.r_bond == "Weak" then
						local vel = self.velocity
						if self.move_r ~= raw_move_r or T.r ~= VT.r or vel.x ~= 0 or vel.r ~= 0 then
							need = true
						end
					end
					if not need and role.scale_bond == "Weak" then
						local vel = self.velocity
						local states = self.states
						local zoom_add = self.zoom and states
							and ((states.drag and states.drag.is and 0.1 or 0) + (states.hover and states.hover.is and 0.05 or 0))
							or 0
						if self.move_scale ~= raw_move_scale
							or (T.scale + zoom_add) ~= VT.scale
							or vel.scale > 0.001 or vel.scale < -0.001 then
							need = true
						end
					end
					if not need and role.wh_bond == "Weak" then
						local pinch = self.pinch
						if self.move_wh ~= raw_move_wh
							or (T.w ~= VT.w and not pinch.x)
							or (T.h ~= VT.h and not pinch.y)
							or (VT.w > 0 and pinch.x)
							or (VT.h > 0 and pinch.y) then
							need = true
						end
					end
				end
				local st = self._ps_m
				if not need then
					if not st
						or st[1] ~= major
						or st[2] ~= roff.x or st[3] ~= roff.y
						or st[4] ~= lp.x or st[5] ~= lp.y
						or st[6] ~= T.x or st[7] ~= T.y or st[8] ~= T.w or st[9] ~= T.h
						or st[10] ~= T.r or st[11] ~= T.scale
						or st[12] ~= room_w
						or st[13] ~= VT.x or st[14] ~= VT.y or st[15] ~= VT.w or st[16] ~= VT.h
						or st[17] ~= VT.r or st[18] ~= VT.scale then
						need = true
					end
				end
				if need then
					self.CALCING = true
					self:move_with_major(dt)
					if not st then
						st = {}
						self._ps_m = st
						self.STATIONARY = false
					elseif st[1] ~= major
						or st[2] ~= roff.x or st[3] ~= roff.y
						or st[4] ~= lp.x or st[5] ~= lp.y
						or st[6] ~= T.x or st[7] ~= T.y or st[8] ~= T.w or st[9] ~= T.h
						or st[10] ~= T.r or st[11] ~= T.scale
						or st[12] ~= room_w
						or st[13] ~= VT.x or st[14] ~= VT.y or st[15] ~= VT.w or st[16] ~= VT.h
						or st[17] ~= VT.r or st[18] ~= VT.scale then
						self.STATIONARY = false
					end
					st[1] = major
					st[2], st[3] = roff.x, roff.y
					st[4], st[5] = lp.x, lp.y
					st[6], st[7], st[8], st[9] = T.x, T.y, T.w, T.h
					st[10], st[11] = T.r, T.scale
					st[12] = room_w
					st[13], st[14], st[15], st[16] = VT.x, VT.y, VT.w, VT.h
					st[17], st[18] = VT.r, VT.scale
					stats.minor_calcs = stats.minor_calcs + 1
				else
					stats.minor_skips = stats.minor_skips + 1
				end
			elseif rtype == "Major" then
				self.STATIONARY = true
				local T = self.T
				local VT = self.VT
				local vel = self.velocity
				local juice = self.juice
				if juice or self.move_juice ~= raw_move_juice then
					self:move_juice(dt)
					juice = self.juice
				end
				if self.move_xy ~= raw_move_xy
					or T.x ~= VT.x or T.y ~= VT.y
					or vel.x > 0.01 or vel.x < -0.01
					or vel.y > 0.01 or vel.y < -0.01 then
					self:move_xy(dt)
				end
				if self.move_r ~= raw_move_r
					or T.r ~= VT.r or vel.x ~= 0 or vel.r ~= 0 or juice then
					self:move_r(dt, vel)
				end
				local states = self.states
				local zoom_add = self.zoom and states
					and ((states.drag and states.drag.is and 0.1 or 0) + (states.hover and states.hover.is and 0.05 or 0))
					or 0
				if self.move_scale ~= raw_move_scale
					or (T.scale + zoom_add) ~= VT.scale
					or vel.scale > 0.001 or vel.scale < -0.001 or juice then
					self:move_scale(dt)
				end
				local pinch = self.pinch
				if self.move_wh ~= raw_move_wh
					or (T.w ~= VT.w and not pinch.x)
					or (T.h ~= VT.h and not pinch.y)
					or (VT.w > 0 and pinch.x)
					or (VT.h > 0 and pinch.y) then
					self:move_wh(dt)
				end
				local room = GG.ROOM
				local room_w = room and room.T.w
				local st = self._ps_m
				if not st then
					st = {}
					self._ps_m = st
					self.STATIONARY = false
					if self.calculate_parrallax == raw_calc_parrallax then
						if room_w then
							local hw = room_w * 0.5
							self.shadow_parrallax.x = (T.x + T.w * 0.5 - hw) / hw * 1.5
						end
					else
						self:calculate_parrallax()
					end
				else
					if st[1] ~= T.x or st[2] ~= T.y or st[3] ~= T.w or st[4] ~= T.h
						or st[5] ~= T.r or st[6] ~= T.scale
						or st[7] ~= VT.x or st[8] ~= VT.y or st[9] ~= VT.w or st[10] ~= VT.h
						or st[11] ~= VT.r or st[12] ~= VT.scale then
						self.STATIONARY = false
					end
					if self.calculate_parrallax ~= raw_calc_parrallax then
						self:calculate_parrallax()
					elseif room_w and (st[1] ~= T.x or st[3] ~= T.w or st[13] ~= room_w) then
						local hw = room_w * 0.5
						self.shadow_parrallax.x = (T.x + T.w * 0.5 - hw) / hw * 1.5
					end
				end
				if self.STATIONARY and not resnapshot_stationary then
					-- Every compared slot still equals the live rect; only
					-- room_w can be stale after the parallax branch above.
					if st[13] ~= room_w then st[13] = room_w end
					stats.major_stationary = stats.major_stationary + 1
				else
					st[1], st[2], st[3], st[4] = T.x, T.y, T.w, T.h
					st[5], st[6] = T.r, T.scale
					st[7], st[8], st[9], st[10] = VT.x, VT.y, VT.w, VT.h
					st[11], st[12] = VT.r, VT.scale
					st[13] = room_w
					if self.STATIONARY then
						stats.major_stationary = stats.major_stationary + 1
					else
						stats.major_moving = stats.major_moving + 1
					end
				end
			end

			if al and al.lr_clamp then
				self:lr_clamp()
			end
			self.NEW_ALIGNMENT = false
		end

		MV.align_to_major = fast_align_to_major
		MV.move = fast_move
		MV.get_major = fast_get_major

		if not custom then
			M.moveable = stats
		end
		return stats
	end
	M.install_moveable = install
end

-- SMODS Card:draw DrawStep plan ----------------------------------------------
-- smods' Card:draw (src/card_draw.lua) loops over SMODS.DrawStep.obj_buffer and
-- calls DrawStep:check_conditions for every step, then the step's func. Each
-- check_conditions is a Lua method call that looks up the layer and walks the
-- step's conditions table, which walks again through check_individual_condition
-- for the three built-in keys. A round draws 32 cards per frame over 28 steps
-- with the current mod set: about 900 method calls per frame just to decide
-- what to draw.
-- Here Card:draw runs the same steps in the same order and calls the same func,
-- but resolves each step once, per layer:
--   kind 0: no conditions, so the step runs as soon as its layer matches;
--   kind 1: only the built-in vortex/facing/front_hidden keys, compared inline;
--   kind 2: anything else (mod conditions, an overridden check_conditions or
--           check_individual_condition), which calls the original method.
-- A condition key that is not one of the three built-ins also falls back to the
-- original method, so a table changed after install still behaves as before.
-- Plans are rebuilt when the registered step count changes, so steps added after
-- load are picked up. Steps' layers, conditions and methods are read at
-- registration time by smods and the mods, before this installs.
do
	local next, type = next, type

	local function install(C_tbl, S_tbl)
		local custom = C_tbl ~= nil or S_tbl ~= nil
		if not custom and M.draw_plan then return M.draw_plan end
		local C = C_tbl or rawget(_G, "Card")
		local S = S_tbl or rawget(_G, "SMODS")
		if type(C) ~= "table" or type(S) ~= "table" then return nil end
		local cls, steps = S.DrawStep, S.DrawSteps
		if type(cls) ~= "table" or type(steps) ~= "table" or type(cls.obj_buffer) ~= "table" then return nil end
		local buf = cls.obj_buffer
		local base_cc, base_cic = cls.check_conditions, cls.check_individual_condition
		local raw_draw = C.draw
		if type(base_cc) ~= "function" or type(base_cic) ~= "function" or type(raw_draw) ~= "function" then
			return nil
		end

		local stats = { calls = 0, plans = 0 }
		local plans, plan_n = {}, {}

		local function build(layer)
			stats.plans = stats.plans + 1
			local plan, n = {}, 0
			for i = 1, #buf do
				local step = steps[buf[i]]
				if type(step) == "table" then
					-- A step that overrides check_conditions may ignore the layer
					-- test inside it, so it is evaluated for every layer, as smods
					-- does. Everything else is filtered by layer here.
					local kind
					if step.check_conditions ~= base_cc then
						kind = 2
					elseif not step.layers[layer] then
						kind = nil
					elseif next(step.conditions) == nil then
						kind = 0
					elseif step.check_individual_condition == base_cic then
						kind = 1
					else
						kind = 2
					end
					if kind then
						n = n + 2
						plan[n - 1], plan[n] = step, kind
					end
				end
			end
			plans[layer], plan_n[layer] = plan, #buf
			return plan
		end

		local function fast_draw(self, layer)
			layer = layer or "both"
			self.hover_tilt = 1
			if not self.states.visible then return end
			local plan = plans[layer]
			if not plan or plan_n[layer] ~= #buf then plan = build(layer) end
			stats.calls = stats.calls + 1
			local i = 1
			while i <= #plan do
				local step = plan[i]
				local kind = plan[i + 1]
				i = i + 2
				if kind == 0 then
					step.func(self, layer)
				elseif kind == 1 then
					local cond = step.conditions
					local ok = true
					for ck, cv in next, cond do
						if ck == "facing" then
							if self.sprite_facing ~= cv then ok = false break end
						elseif ck == "vortex" then
							local vv = self.vortex
							if (not not vv) ~= cv then ok = false break end
						elseif ck == "front_hidden" then
							local vv = self.front_hidden
							if (not not vv) ~= cv then ok = false break end
						else
							ok = step:check_conditions(self, layer)
							break
						end
					end
					if ok then
						step.func(self, layer)
					end
				else
					if step:check_conditions(self, layer) then
						step.func(self, layer)
					end
				end
			end
		end

		if not custom then
			M.raw_card_draw = raw_draw
			M.fast_card_draw = fast_draw
			M.draw_plan = stats
		end
		C.draw = fast_draw
		return stats, fast_draw
	end
	M.install_draw_plan = install
end

-- G.FUNCS.HUD_blind_debuff dirty guard ----------------------------------------
-- SMODS' G.FUNCS.HUD_blind_debuff (src/overrides.lua:9-47) calls
-- e.UIBox:recalculate() on every frame even when nothing in the blind debuff
-- UI changed. Skip calling into it when blind, lines, child count, padding,
-- and blind chip display are unchanged.
do
	local function install(G_tbl)
		local custom = G_tbl ~= nil
		if not custom and M.hud_blind_debuff then return M.hud_blind_debuff end
		local GG = G_tbl or rawget(_G, "G")
		if type(GG) ~= "table" or type(GG.FUNCS) ~= "table" or type(GG.FUNCS.HUD_blind_debuff) ~= "function" then
			return nil
		end
		local raw = GG.FUNCS.HUD_blind_debuff
		local stats = { calls = 0, runs = 0, skipped = 0 }
		local last_e, last_uibox, last_blind, last_lines, last_num, last_pad
		local last_chips, last_chip_text, last_disabled
		local last_vals = {}

		GG.FUNCS.HUD_blind_debuff = function(e, ...)
			stats.calls = stats.calls + 1
			local curG = G_tbl or rawget(_G, "G")
			local blind = curG and curG.GAME and curG.GAME.blind
			local lines = blind and blind.loc_debuff_lines
			if e and blind and lines and e.config and e.children and curG.HUD_blind == e.UIBox then
				local num_lines = #lines
				while num_lines > 0 and lines[num_lines] == "" do
					num_lines = num_lines - 1
				end
				local padding = 0.05
				if num_lines > 5 then
					local excess_height = (0.3 + padding) * (num_lines - 5)
					padding = padding - excess_height / (num_lines + 1)
				end
				if not blind.update_loc_debuff_lines
					and e == last_e and e.UIBox == last_uibox and blind == last_blind
					and lines == last_lines and num_lines == last_num
					and num_lines == #e.children and padding == e.config.padding and padding == last_pad
					and blind.chips == last_chips and blind.chip_text == last_chip_text
					and blind.disabled == last_disabled then
					local same = true
					for i = 1, num_lines do
						if lines[i] ~= last_vals[i] then
							same = false
							break
						end
					end
					if same then
						stats.skipped = stats.skipped + 1
						return
					end
				end
				stats.runs = stats.runs + 1
				local r = raw(e, ...)
				last_e, last_uibox, last_blind, last_lines = e, e.UIBox, blind, lines
				last_num, last_pad = num_lines, e.config.padding
				last_chips, last_chip_text, last_disabled = blind.chips, blind.chip_text, blind.disabled
				for i = 1, num_lines do last_vals[i] = lines[i] end
				for i = num_lines + 1, #last_vals do last_vals[i] = nil end
				return r
			end
			last_e = nil
			stats.runs = stats.runs + 1
			return raw(e, ...)
		end

		if not custom then
			M.raw_hud_blind_debuff = raw
			M.hud_blind_debuff = stats
		end
		return stats
	end
	M.install_hud_blind_debuff = install
end

-- HandyBalatro table_shallow_merge fast path ----------------------------------
-- Mods/HandyBalatro/src/core/utils/table.lua:80 allocates { source, ... } and
-- eagerly evaluates string.format inside assert() on every call. Handle the
-- common 0/1/2-source paths with zero allocations and format errors only on
-- failure, keeping exact behavior and error messages.
do
	local error = error
	local string_format = string.format

	local function install(Handy_tbl)
		local custom = Handy_tbl ~= nil
		if not custom and M.handy_merge then return M.handy_merge end
		local H = Handy_tbl or rawget(_G, "Handy")
		if type(H) ~= "table" or type(H.utils) ~= "table" or type(H.utils.table_shallow_merge) ~= "function" then
			return nil
		end
		local raw = H.utils.table_shallow_merge
		local function fast_shallow_merge(target, source, ...)
			if type(target) ~= "table" then
				error("Target is not a table", 2)
			end
			local n = select("#", ...)
			if n == 0 then
				if source == nil then return target end
				if type(source) ~= "table" then
					error("Expected a table as parameter 1", 2)
				end
				for k, v in next, source do
					target[k] = v
				end
				return target
			elseif n == 1 then
				local b = ...
				if source ~= nil then
					if type(source) ~= "table" then
						error("Expected a table as parameter 1", 2)
					end
					if b ~= nil then
						if type(b) ~= "table" then
							error("Expected a table as parameter 2", 2)
						end
						for k, v in next, source do target[k] = v end
						for k, v in next, b do target[k] = v end
						return target
					end
					for k, v in next, source do target[k] = v end
					return target
				elseif b == nil then
					return target
				end
			end
			local tables_to_merge = { source, ... }
			local len = #tables_to_merge
			if len == 0 then return target end
			for k, t in ipairs(tables_to_merge) do
				if type(t) ~= "table" then
					error(string_format("Expected a table as parameter %d", k), 2)
				end
			end
			for i = 1, len do
				local from = tables_to_merge[i]
				for k, v in pairs(from) do
					target[k] = v
				end
			end
			return target
		end
		H.utils.table_shallow_merge = fast_shallow_merge
		if not custom then
			M.raw_handy_merge = raw
			M.handy_merge = true
		end
		return fast_shallow_merge
	end
	M.install_handy_merge = install
end

-- Post-love.load installation -------------------------------------------------
-- Mods load during love.load and override UIElement.update_text, nuGC, SMODS,
-- Moveable subclasses (JokerDisplayBox:move_wh), G.FUNCS.HUD_blind_debuff, and
-- Handy.utils. Install all post-load shims right after raw_load(...) returns.
do
	local raw_load = love and love.load
	if type(raw_load) == "function" then
		local function after(...)
			M.install_text_reuse()
			M.install_nugc()
			M.install_smods_enh()
			M.install_moveable()
			M.install_draw_plan()
			M.install_hud_blind_debuff()
			M.install_handy_merge()
			return ...
		end
		love.load = function(...)
			return after(raw_load(...))
		end
	end
end

package.loaded["lovely_bake.perf_shims"] = M
return M
