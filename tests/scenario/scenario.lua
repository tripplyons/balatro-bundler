-- Test-only scenario driver for the web build. Do not ship it.
-- tests/scenario/run.py builds a copy with:
--   python3 web/build_pwa.py --out DIR --extra-lua tests/scenario/scenario.lua --append-main "require('scenario')"
-- and picks the scenarios at page load by adding "--scen a,b,c" to love.js's
-- Module.arguments. Without --scen it runs every scenario except "crash".
--
-- Each scenario is a coroutine that calls the game's own functions (G.FUNCS,
-- Card:open, use_card, ...) the way the buttons do, and waits for the game
-- state between steps. It never waits a fixed time: each step polls for the
-- condition it needs (G.STATE, the controller lock, an empty event queue), and
-- the timeouts only turn a stuck step into a failure. Output lines, all
-- starting with "SCEN":
--   SCEN begin <name>            SCEN step <name> <text>
--   SCEN pass <name> <seconds>   SCEN fail <name> <reason>
--   SCEN hb <seconds> ...        (heartbeat every 5 s, from Game:update)
--   SCEN expect-crash            (the "crash" scenario is about to error())
--   SCEN abort <reason>          (cannot get back to the main menu)
--   SCEN all-done
-- A watchdog turns runaway loops (Lua heap above 300 MB, or one frame running
-- longer than 25 s) into a Lua error, so the game shows its crash screen with
-- a stack trace instead of freezing the page.
local ALL = { "menus", "packs", "shop", "consumables", "drag", "boss", "gameover" }
local say = function(...) print("SCEN", ...) end
local now = function() return love.timer.getTime() end

------------------------------------------------------------------------------
-- Watchdog
local HEAP_KB = 300 * 1024 -- a normal run uses 15-60 MB of Lua heap
local FRAME_S = 25
local last_frame_at, watchdog_on = nil, false
debug.sethook(function()
	if not watchdog_on then return end
	if collectgarbage("count") > HEAP_KB then
		collectgarbage("collect")
		if collectgarbage("count") > HEAP_KB then
			watchdog_on = false
			error(("SCEN watchdog: Lua heap above %d MB"):format(HEAP_KB / 1024), 2)
		end
	end
	if last_frame_at and now() - last_frame_at > FRAME_S then
		watchdog_on = false
		error(("SCEN watchdog: one frame ran longer than %d s"):format(FRAME_S), 2)
	end
end, "", 100000)

------------------------------------------------------------------------------
-- Scenario list from the command line ("--scen a,b,c").
local function wanted()
	for i, v in ipairs(arg or {}) do
		if v == "--scen" and arg[i + 1] then
			local list = {}
			for name in arg[i + 1]:gmatch("[^,]+") do list[#list + 1] = name end
			return list
		end
	end
	return ALL
end

------------------------------------------------------------------------------
-- Coroutine helpers. Only scenario code yields.
local Fail = {}
local function fail(msg) error(setmetatable({ msg = msg }, Fail), 0) end
local cur = nil -- name of the running scenario
local diag -- defined below

local function locked() return G.CONTROLLER and G.CONTROLLER.locked end
local function step(...) say("step", cur, ...) end

local function sleep(s) -- only for the failure paths below
	local t = now() + s
	while now() < t do coroutine.yield() end
end

local function frames(n) for _ = 1, n or 1 do coroutine.yield() end end

local function wait_until(cond, timeout, what)
	local t = now() + timeout
	while true do
		local ok, v = pcall(cond)
		if ok and v then return v end
		if now() > t then
			fail(("timeout %ds waiting for %s (%s)%s"):format(timeout, what, diag(),
				ok and "" or "; last check raised: " .. tostring(v)))
		end
		coroutine.yield()
	end
end

-- Events still to run in the base queue. Two kinds are left out: events
-- marked no_delete (long-lived timers such as start_run's 3.5 s load lock,
-- which the controller lock already covers, and Paperback's colour reset),
-- and events that neither block nor can be blocked (background work such as
-- start_run's perpetual background-spin event, game.lua:2383).
local function counts(e)
	return not e.complete and not e.no_delete and (e.blocking ~= false or e.blockable ~= false)
end
local function pending_events()
	local q = G.E_MANAGER and G.E_MANAGER.queues and G.E_MANAGER.queues.base
	local n = 0
	for _, e in ipairs(q or {}) do
		if counts(e) then n = n + 1 end
	end
	return n
end

local function quiet()
	return not locked() and pending_events() == 0 and not (G.GAME and G.GAME.STOP_USE and G.GAME.STOP_USE > 0)
end

-- Wait until the game has nothing left to animate or resolve: no lock, no
-- pending base event, no STOP_USE, for 3 frames in a row (an event can queue
-- another one on the next frame).
local function settle(what, timeout)
	local n = 0
	wait_until(function()
		if quiet() then n = n + 1 else n = 0 end
		return n >= 3
	end, timeout or 30, "game to settle" .. (what and (" after " .. what) or ""))
end

local function idle(state, timeout, what)
	return wait_until(function() return G.STATE == state and not locked() end, timeout or 30, what)
end

-- Depth-first search of a UIBox for the first node whose config.button is name.
local function find_button(box, name)
	local seen = {}
	local function walk(n)
		if type(n) ~= "table" or seen[n] then return nil end
		seen[n] = true
		if n.config and n.config.button == name then return n end
		for _, c in pairs(n.children or {}) do
			local f = walk(c)
			if f then return f end
		end
		-- Some nodes hold a nested UIBox (config.object).
		local o = n.config and n.config.object
		if type(o) == "table" and o.UIRoot then return walk(o.UIRoot) end
	end
	return walk(box and box.UIRoot)
end

local function card_name(c)
	return c and (c.config and c.config.center and c.config.center.key or c.base and c.base.name) or "?"
end

-- One line of game state for failure messages.
function diag()
	local play = {}
	for _, c in ipairs(G.play and G.play.cards or {}) do play[#play + 1] = card_name(c) end
	local evs = {}
	for _, e in ipairs(G.E_MANAGER and G.E_MANAGER.queues.base or {}) do
		if counts(e) and #evs < 4 then
			local info = debug.getinfo(e.func, "S")
			evs[#evs + 1] = ("%s/%s%s@%s:%s"):format(tostring(e.trigger), tostring(e.delay), e.blocking and "/b" or "",
				info and info.short_src or "?", info and info.linedefined or "?")
		end
	end
	return ("state %s, locked %s, STOP_USE %s, G.play [%s], hand %d (%d highlighted), pack_choices %s, overlay %s, base events %d [%s], unlock queue %d"):format(
		tostring(G.STATE), tostring(G.CONTROLLER and G.CONTROLLER.locked), tostring(G.GAME and G.GAME.STOP_USE),
		table.concat(play, " "), G.hand and #G.hand.cards or -1, G.hand and #G.hand.highlighted or -1,
		tostring(G.GAME and G.GAME.pack_choices), tostring(G.OVERLAY_MENU ~= nil), pending_events(), table.concat(evs, " "),
		G.E_MANAGER and #G.E_MANAGER.queues.unlock or -1)
end

------------------------------------------------------------------------------
-- Game actions
local function close_overlay()
	if G.OVERLAY_MENU then
		G.FUNCS.exit_overlay_menu()
		wait_until(function() return not G.OVERLAY_MENU end, 10, "overlay to close")
		settle("closing the overlay")
	end
end

-- Open an overlay or page and let it draw a few frames.
local function show(f, ...)
	f(...)
	settle("opening a menu")
	frames(3)
end

-- Wait for a settled main menu. Unlock popups (an overlay) can come up
-- after the menu appears; close each one, and finish only when no popup is
-- queued, the base queue is empty, and the menu has stayed that way for 10
-- frames.
local function menu_settled(timeout, what)
	local n = 0
	wait_until(function()
		if G.STATE ~= G.STATES.MENU then n = 0; return false end
		-- Close a popup before checking for the menu UI: a popup pauses the
		-- game, and with the real delays it can open before the event that
		-- builds the menu UI has run, which then never runs.
		if G.OVERLAY_MENU then
			n = 0
			if not locked() then G.FUNCS.exit_overlay_menu() end
			return false
		end
		if not G.MAIN_MENU_UI or #G.E_MANAGER.queues.unlock > 0 or not quiet() then n = 0; return false end
		n = n + 1
		return n >= 10
	end, timeout, what)
end

local function go_menu()
	close_overlay()
	if G.STATE ~= G.STATES.MENU then G.FUNCS.go_to_menu() end
	-- menu_settled also waits for G.STATE and the menu UI. A separate wait
	-- for the menu UI first would deadlock if a popup paused the game before
	-- the event that builds the menu UI ran.
	menu_settled(120, "main menu with no popup")
end

local function start_run(seed)
	close_overlay()
	G.SETTINGS.tutorial_complete = true
	G.SETTINGS.tutorial_progress = nil
	step("start_run seed " .. seed .. ", tutorial off")
	G.FUNCS.start_run(nil, { stake = 1, seed = seed })
	wait_until(function()
		return G.STATE == G.STATES.BLIND_SELECT and G.blind_select_opts and not locked()
	end, 60, "blind select after start_run")
	settle("start_run")
end

local function on_deck() return string.lower(G.GAME.blind_on_deck or "Small") end

local function select_blind()
	local which = on_deck()
	local opt = G.blind_select_opts and G.blind_select_opts[which]
	local btn = opt and opt:get_UIE_by_ID("select_blind_button")
	if not btn then fail("no select button for " .. which .. " blind") end
	step("select " .. which .. " blind: " .. tostring(G.GAME.round_resets.blind_choices[G.GAME.blind_on_deck]))
	G.FUNCS.select_blind(btn)
	wait_until(function()
		return G.STATE == G.STATES.SELECTING_HAND and G.hand and #G.hand.cards > 0 and not locked()
	end, 60, "hand dealt")
	settle("dealing the hand")
end

-- Play up to 5 cards. force: "win" makes any hand beat the blind, "lose"
-- makes this the last hand and unbeatable.
local function play_hand(force)
	idle(G.STATES.SELECTING_HAND, 60, "selecting hand")
	G.hand:unhighlight_all()
	if force == "win" then G.GAME.blind.chips = 1 end
	if force == "lose" then
		G.GAME.current_round.hands_left = 1
		G.GAME.blind.chips = 1e12
	end
	local n = math.min(5, #G.hand.cards)
	for i = 1, n do G.hand:add_to_highlighted(G.hand.cards[i], true) end
	local played = {}
	for _, c in ipairs(G.play.cards) do played[#played + 1] = card_name(c) end
	step(("play %d cards (%s), %d highlighted, blind chips %s, hands left %s%s"):format(n, force or "real",
		#G.hand.highlighted, tostring(G.GAME.blind.chips), tostring(G.GAME.current_round.hands_left),
		#played > 0 and (", G.play already holds: " .. table.concat(played, " ")) or ""))
	local hands = G.GAME.current_round.hands_left
	G.FUNCS.play_cards_from_highlighted()
	-- The button handler returns early (and plays nothing) in some states.
	wait_until(function()
		return G.GAME.current_round.hands_left < hands or G.STATE ~= G.STATES.SELECTING_HAND
	end, 10, "the hand to be played")
	wait_until(function()
		return not locked() and (G.STATE == G.STATES.SELECTING_HAND or G.STATE == G.STATES.ROUND_EVAL
			or G.STATE == G.STATES.GAME_OVER)
	end, 90, "hand scored")
	step("scored " .. tostring(G.GAME.chips) .. ", state " .. tostring(G.STATE))
end

-- One real hand, then forced wins until the round ends.
local function beat_blind(real_hands)
	for i = 1, 6 do
		if G.STATE == G.STATES.ROUND_EVAL then break end
		play_hand(i > (real_hands or 1) and "win" or nil)
	end
	if G.STATE ~= G.STATES.ROUND_EVAL then fail("blind not beaten, state " .. tostring(G.STATE)) end
end

local function cash_out()
	local btn = wait_until(function()
		-- The id is "cash_out_button" in the base game; search by action too.
		if G.STATE ~= G.STATES.ROUND_EVAL then return false end
		local b = G.round_eval and find_button(G.round_eval, "cash_out")
		if b then return b end
		for _, box in ipairs(G.I.UIBOX or {}) do
			b = find_button(box, "cash_out")
			if b then return b end
		end
	end, 60, "cash out button (G.round_eval " .. tostring(G.round_eval) .. ")")
	settle("the round-eval rows") -- the rows and dollars count up as events
	step("cash out, dollars " .. tostring(G.GAME.dollars))
	G.FUNCS.cash_out(btn)
	wait_until(function()
		return G.STATE == G.STATES.SHOP and G.shop_jokers and G.shop_booster and not locked()
	end, 60, "shop")
	settle("opening the shop")
end

local function in_pack()
	return G.booster_pack and G.pack_cards and G.pack_cards.cards and #G.pack_cards.cards > 0
end

-- Pick one card the way the pack's USE / SELECT button does. Tarot and
-- spectral packs deal a hand first, and many of their cards need 1-3
-- highlighted hand cards, so try 0, 1, 2, then 3 highlighted cards. The
-- game's checks run at once on the highlighted list, so no wait is needed
-- between tries. If nothing is usable, settle and try once more.
local function pick_one()
	local function usable(c)
		-- A SELECT button (cards that go to an area, such as Paperback's
		-- E.G.O. gifts) is live when the game's own check sets its button.
		if G.FUNCS.can_select_from_booster then
			local e = { config = { ref_table = c } }
			local ok = pcall(G.FUNCS.can_select_from_booster, e)
			if ok and e.config.button == "use_card" then return true end
		end
		if c.ability.consumeable then return c:can_use_consumeable() end
		if c.ability.set == "Joker" then return #G.jokers.cards < G.jokers.config.card_limit end
		return true
	end
	for pass = 1, 2 do
		if pass == 2 then settle("a pack with no usable card yet", 20) end
		for want = 0, 3 do
			if not in_pack() then return nil end
			local n_hl = 0
			if G.hand and G.hand.cards then
				G.hand:unhighlight_all()
				for i = 1, math.min(want, #G.hand.cards) do G.hand:add_to_highlighted(G.hand.cards[i], true) end
				n_hl = #G.hand.highlighted
			end
			for _, c in ipairs(G.pack_cards.cards) do
				if usable(c) then
					G.FUNCS.use_card({ config = { ref_table = c } })
					return card_name(c) .. (n_hl > 0 and (" with %d highlighted"):format(n_hl) or "")
				end
			end
			if n_hl < want then break end -- no more hand cards to highlight
		end
	end
end

-- After a pick: close the pack (mega packs allow more picks) and wait until
-- the game is back in back_state.
local function finish_pack(back_state)
	local n = 0
	wait_until(function()
		if quiet() then n = n + 1 else n = 0 end
		if n < 3 then return false end
		if not G.booster_pack and G.STATE == back_state then return true end
		-- Mega packs leave choices; press Skip once the pick has played out.
		if in_pack() and (G.GAME.pack_choices or 0) > 0 then
			n = 0
			G.FUNCS.skip_booster()
		end
		return false
	end, 45, "pack closed (pack_choices " .. tostring(G.GAME.pack_choices) .. ")")
end

local function skip_blind()
	local which = on_deck()
	local opt = G.blind_select_opts and G.blind_select_opts[which]
	local btn = find_button(opt, "skip_blind")
	if not btn then fail("no skip button for " .. which .. " blind") end
	local tag = btn.config.ref_table
	step("skip " .. which .. " blind, tag " .. tostring(tag and tag.key))
	G.FUNCS.skip_blind(btn)
	wait_until(function() return on_deck() ~= which end, 20, "next blind on deck")
	settle("the skip and its tag") -- skip animation, tag effects
	-- Some tags open a free booster pack right away; pick from it.
	wait_until(function()
		return in_pack() and not locked() or G.STATE == G.STATES.BLIND_SELECT and G.blind_select_opts and not locked()
	end, 60, "blind select or tag pack after skip")
	if in_pack() then
		settle("a tag pack dealing")
		local name = pick_one()
		step("a tag opened a pack; picked " .. tostring(name))
		if not name then G.FUNCS.skip_booster() end
		finish_pack(G.STATES.BLIND_SELECT)
	end
	wait_until(function()
		return G.STATE == G.STATES.BLIND_SELECT and G.blind_select_opts and not locked()
	end, 60, "blind select after skip")
	settle("blind select")
end

local function open_free(key)
	local card = Card(G.play.T.x + G.play.T.w / 2 - G.CARD_W * 1.27 / 2, G.play.T.y + G.play.T.h / 2 - G.CARD_H * 1.27 / 2,
		G.CARD_W * 1.27, G.CARD_H * 1.27, G.P_CARDS.empty, G.P_CENTERS[key],
		{ bypass_discovery_center = true, bypass_discovery_ui = true })
	card.cost = 0
	card.from_tag = true
	G.FUNCS.use_card({ config = { ref_table = card } })
	card:start_materialize()
end

------------------------------------------------------------------------------
-- Scenarios
local S = {}

function S.menus()
	local pages = {
		"your_collection", "your_collection_jokers", "your_collection_consumables", "your_collection_tarots",
		"your_collection_planets", "your_collection_spectrals", "your_collection_vouchers",
		"your_collection_enhancements", "your_collection_editions", "your_collection_seals",
		"your_collection_decks", "your_collection_boosters", "your_collection_tags", "your_collection_blinds",
		"your_collection_other_gameobjects",
	}
	step("options")
	show(G.FUNCS.options)
	show(G.FUNCS.settings)
	close_overlay()
	for _, f in ipairs(pages) do
		if G.FUNCS[f] then
			step("collection page " .. f)
			show(G.FUNCS[f])
		else
			step("no G.FUNCS." .. f .. " (skipped)")
		end
	end
	-- Second page of jokers, where modded jokers start.
	if G.FUNCS.your_collection_joker_page then
		show(G.FUNCS.your_collection_jokers)
		step("collection jokers page 2")
		show(G.FUNCS.your_collection_joker_page, { cycle_config = { current_option = 2 } })
	end
	close_overlay()
	if not G.FUNCS.mods_button then fail("no G.FUNCS.mods_button (smods menu missing)") end
	step("mods menu")
	show(G.FUNCS.mods_button)
	for _, mod in ipairs(SMODS.mod_list or {}) do
		local f = G.FUNCS["openModUI_" .. tostring(mod.id)]
		if f and mod.can_load ~= false and not mod.disabled then
			step("mod page " .. mod.id)
			show(f, {})
		end
	end
	close_overlay()
end

function S.packs()
	start_run("SCENPACK")
	G.GAME.dollars = 1000
	G.jokers.config.card_limit = 100 -- room for every Buffoon pick
	-- Tarots such as The Emperor fill the 2 consumable slots, and a full area
	-- disables SELECT on cards that go there (Paperback E.G.O. gifts).
	G.consumeables.config.card_limit = 100
	local keys, kinds = {}, {}
	for k, c in pairs(G.P_CENTERS) do
		if c.set == "Booster" then keys[#keys + 1] = k; kinds[c.kind or "?"] = true end
	end
	table.sort(keys)
	local kl = {}
	for k in pairs(kinds) do kl[#kl + 1] = k end
	table.sort(kl)
	say("kinds", cur, #keys, table.concat(kl, " "))
	local BASE = { Arcana = true, Buffoon = true, Celestial = true, Spectral = true, Standard = true }
	local picked_kinds, nopick = {}, {}
	for i, key in ipairs(keys) do
		local kind = G.P_CENTERS[key].kind or "?"
		step(("open %d/%d %s kind %s"):format(i, #keys, key, kind))
		open_free(key)
		wait_until(in_pack, 40, "pack " .. key .. " to open")
		settle("pack " .. key .. " dealing") -- cards deal in
		local name = pick_one()
		if name then
			picked_kinds[kind] = true
			step("picked " .. key .. " " .. name)
		else
			nopick[#nopick + 1] = key
			local cards = {}
			for _, c in ipairs(G.pack_cards and G.pack_cards.cards or {}) do cards[#cards + 1] = card_name(c) end
			step("no usable card in " .. key .. " [" .. table.concat(cards, " ") .. "]; " .. diag() .. "; skipping it")
			G.FUNCS.skip_booster()
		end
		finish_pack(G.STATES.BLIND_SELECT)
	end
	local missing = {}
	for k in pairs(BASE) do if not picked_kinds[k] then missing[#missing + 1] = k end end
	if #missing > 0 then fail("no card picked from base kinds: " .. table.concat(missing, " ")) end
	if #nopick > 0 then step("packs with no usable pick (not a failure): " .. table.concat(nopick, " ")) end
end

function S.shop()
	start_run("SCENSHOP")
	select_blind()
	beat_blind(2)
	cash_out()
	G.GAME.dollars = math.max(G.GAME.dollars, 200)
	local joker
	for r = 0, 8 do
		for _, c in ipairs(G.shop_jokers.cards) do
			if c.ability.set == "Joker" then joker = c; break end
		end
		if joker then break end
		step("no joker in shop, reroll")
		G.FUNCS.reroll_shop()
		settle("reroll")
		idle(G.STATES.SHOP, 30, "shop after reroll")
	end
	if not joker then fail("no joker in shop after 8 rerolls") end
	step("buy joker " .. card_name(joker) .. " for $" .. tostring(joker.cost))
	local before = #G.jokers.cards
	G.FUNCS.buy_from_shop({ config = { ref_table = joker } })
	wait_until(function() return #G.jokers.cards > before and not locked() end, 20, "joker bought")
	settle("buying the joker")
	local pack = G.shop_booster.cards[1]
	if not pack then fail("no pack in shop") end
	local d0 = G.GAME.dollars
	step("buy pack " .. card_name(pack) .. " kind " .. tostring(pack.config.center.kind) .. " for $" .. tostring(pack.cost))
	G.FUNCS.use_card({ config = { ref_table = pack } })
	wait_until(in_pack, 40, "shop pack to open")
	settle("the shop pack dealing")
	local name = pick_one()
	step("picked from shop pack: " .. tostring(name))
	if not name then G.FUNCS.skip_booster() end
	finish_pack(G.STATES.SHOP)
	step(("dollars %s -> %s"):format(tostring(d0), tostring(G.GAME.dollars)))
	step("reroll shop")
	G.FUNCS.reroll_shop()
	settle("reroll")
	idle(G.STATES.SHOP, 30, "shop after reroll")
	local j = G.jokers.cards[#G.jokers.cards]
	if j then
		step("sell joker " .. card_name(j))
		local nj = #G.jokers.cards
		G.FUNCS.sell_card({ config = { ref_table = j } })
		wait_until(function() return #G.jokers.cards < nj end, 20, "joker sold")
		settle("selling the joker")
	end
	step("leave shop")
	G.FUNCS.toggle_shop()
	wait_until(function()
		return G.STATE == G.STATES.BLIND_SELECT and G.blind_select_opts and not locked()
	end, 40, "blind select after shop")
	settle("blind select")
	step("in-run menus: run info, deck info, options")
	show(G.FUNCS.run_info); close_overlay()
	show(G.FUNCS.deck_info); close_overlay()
	show(G.FUNCS.options); close_overlay()
end

function S.consumables()
	start_run("SCENCONS")
	select_blind()
	G.consumeables.config.card_limit = 10
	-- key, hand cards to highlight. Planet/tarot/spectral from the base game,
	-- then a mod consumable when one is defined.
	local list = {
		{ "c_magician", 2 }, { "c_hermit", 0 }, { "c_pluto", 0 }, { "c_jupiter", 0 },
		{ "c_aura", 1 }, { "c_familiar", 0 }, { "c_sigil", 0 },
	}
	for _, set in ipairs({ "paperback_minor_arcana", "Paperback_Minor_Arcana" }) do
		for k, c in pairs(G.P_CENTERS) do
			if c.set == set then list[#list + 1] = { k, 0, optional = true }; break end
		end
	end
	local used = {}
	for _, e in ipairs(list) do
		local key, n = e[1], e[2]
		if not G.P_CENTERS[key] then
			if not e.optional then fail("no center " .. key) end
		else
			idle(G.STATES.SELECTING_HAND, 30, "hand before " .. key)
			local c = SMODS.add_card({ key = key, area = G.consumeables })
			settle("adding " .. key)
			G.hand:unhighlight_all()
			for i = 1, math.min(n, #G.hand.cards) do G.hand:add_to_highlighted(G.hand.cards[i], true) end
			if not c:can_use_consumeable() then
				if e.optional then
					step("cannot use " .. key .. " here (optional, skipped)")
				else
					fail("can_use_consumeable false for " .. key)
				end
			else
				step(("use %s (%s) with %d highlighted"):format(key, tostring(c.ability.set), n))
				G.FUNCS.use_card({ config = { ref_table = c } })
				settle("using " .. key, 40)
				idle(G.STATES.SELECTING_HAND, 40, "hand after using " .. key)
				used[#used + 1] = key
			end
		end
	end
	step("used " .. table.concat(used, " "))
	beat_blind(1)
	cash_out()
end

-- Drag cards onto the buy, sell, and use areas with real touch events. The
-- runner sends the touches ("SCEN touch down|move|up x y"), so this covers
-- the whole path from the browser to the drop.
local areas = {} -- areas of the current drag, by their text without the price
local function to_px(t, fx, fy)
	local s = G.TILESCALE * G.TILESIZE
	return (t.x + t.w * fx + G.ROOM.T.x) * s, (t.y + t.h * fy + G.ROOM.T.y) * s
end

-- Drag card to the area labelled label (nil: drop it on empty table).
-- expect lists every area that must show, in any order.
local function drag(card, label, expect)
	settle("before a drag")
	local still = 0
	wait_until(function() -- cards slide back after a drop
		local near = math.abs(card.VT.x - card.T.x) < 0.05 and math.abs(card.VT.y - card.T.y) < 0.05
		still = near and still + 1 or 0
		return still >= 5
	end, 10, "the card to come to rest")
	areas = {}
	-- Upper left of the card: hand and joker cards overlap to the right.
	local x, y = to_px(card.VT, 0.3, 0.3)
	step(("drag %s to %s"):format(card_name(card), label or "nowhere"))
	say("touch", "down", x, y)
	wait_until(function() return G.CONTROLLER.dragging.target == card and next(areas) end, 10, "drag areas")
	frames(3)
	local got = {}
	for k in pairs(areas) do got[#got + 1] = k end
	table.sort(got); table.sort(expect)
	if table.concat(got, ",") ~= table.concat(expect, ",") then
		fail(("areas for %s: %s, expected %s"):format(card_name(card), table.concat(got, ","), table.concat(expect, ",")))
	end
	local tx, ty
	if label then tx, ty = to_px(areas[label].T, 0.5, 0.5) else tx, ty = to_px(G.ROOM.T, 0.02, 0.98) end
	say("touch", "move", tx, ty)
	wait_until(function()
		local c = G.CONTROLLER.cursor_position
		return math.abs(c.x - tx) < 3 and math.abs(c.y - ty) < 3
	end, 10, "the finger to arrive")
	frames(3)
	say("shot", card_name(card) .. "-" .. (label or "nowhere"))
	say("touch", "up", tx, ty)
	wait_until(function() return not G.CONTROLLER.dragging.target end, 10, "the drop")
	frames(3)
	settle("the drop")
end

local function add_to_shop(key, cost)
	local c = SMODS.create_card({ key = key, area = G.shop_jokers, bypass_discovery_center = true })
	create_shop_card_ui(c, c.ability.set, G.shop_jokers)
	G.shop_jokers:emplace(c)
	c.cost = cost
	settle("adding " .. key .. " to the shop")
	return c
end

local function check(ok, what) if not ok then fail("after the drop: " .. what) end end

function S.drag()
	if not create_drag_target_from_card then fail("this build has no drag areas") end
	local raw_drag_target = drag_target
	local function label_of(text)
		if type(text) ~= "table" then return text end
		local out = {}
		for _, l in ipairs(text) do
			if l:sub(1, 1) ~= "$" then out[#out + 1] = l end
		end
		return table.concat(out, " ")
	end
	drag_target = function(args)
		areas[label_of(args.text)] = args.cover
		return raw_drag_target(args)
	end
	local function ml(key) return label_of(localize(key)) end
	local BUY, BUY_USE, SELL = ml("ml_buy_target"), ml("ml_buy_and_use_target"), ml("ml_sell_target")
	local OPEN, REDEEM = ml("ml_open_target"), ml("ml_redeem_target")
	local USE, SELECT = localize("b_use"), localize("b_select")

	start_run("SCENDRAG")
	select_blind()
	beat_blind(0)
	cash_out()
	-- Only the cards under test, so that none cover each other.
	for i = #G.shop_jokers.cards, 1, -1 do G.shop_jokers.cards[i]:remove() end
	G.GAME.dollars = 100

	local joker = add_to_shop("j_joker", 5)
	drag(joker, nil, { BUY })
	check(joker.area == G.shop_jokers and G.GAME.dollars == 100, "a drop outside the areas did something")
	joker.cost = 1000
	drag(joker, BUY, { BUY })
	check(joker.area == G.shop_jokers and G.GAME.dollars == 100, "bought a card that costs too much")
	joker.cost = 5
	drag(joker, BUY, { BUY })
	check(joker.area == G.jokers and G.GAME.dollars == 95, "joker not bought")

	local pluto = add_to_shop("c_pluto", 3)
	local both = { BUY, BUY_USE }
	drag(pluto, BUY, both)
	check(pluto.area == G.consumeables, "planet not bought")
	local level = G.GAME.hands["High Card"].level
	drag(pluto, USE, { USE, SELL })
	check(G.GAME.hands["High Card"].level == level + 1, "planet not used")
	level = G.GAME.hands["Pair"].level
	drag(add_to_shop("c_mercury", 3), BUY_USE, both)
	check(G.GAME.hands["Pair"].level == level + 1 and #G.consumeables.cards == 0, "planet not bought and used")

	local dollars = G.GAME.dollars
	local fool = SMODS.add_card({ key = "c_hermit", area = G.consumeables })
	settle("adding a tarot")
	drag(fool, SELL, { USE, SELL })
	check(#G.consumeables.cards == 0 and G.GAME.dollars == dollars + fool.sell_cost, "consumable not sold")
	drag(joker, SELL, { SELL })
	check(#G.jokers.cards == 0, "joker not sold")

	local voucher = G.shop_vouchers.cards[1]
	local key = voucher.config.center.key
	drag(voucher, REDEEM, { REDEEM })
	wait_until(function() return G.GAME.used_vouchers[key] and G.STATE == G.STATES.SHOP end, 30, "voucher redeemed")

	-- Packs: open one by dragging, then pick with each kind of area.
	local function open_pack(key)
		local pack = G.shop_booster.cards[1]
		if key or not pack then
			open_free(key or "p_buffoon_normal_1")
		else
			drag(pack, OPEN, { OPEN })
		end
		wait_until(in_pack, 40, "the pack to open")
		settle("the pack dealing")
	end
	open_pack()
	G.FUNCS.skip_booster()
	finish_pack(G.STATES.SHOP)

	open_pack("p_buffoon_normal_1")
	drag(G.pack_cards.cards[1], SELECT, { SELECT })
	finish_pack(G.STATES.SHOP)
	check(#G.jokers.cards == 1, "pack joker not selected")

	open_pack("p_celestial_normal_1")
	local planet = G.pack_cards.cards[1]
	local used = G.GAME.consumeable_usage_total and G.GAME.consumeable_usage_total.all or 0
	drag(planet, USE, { USE })
	finish_pack(G.STATES.SHOP)
	check(G.GAME.consumeable_usage_total.all == used + 1, "pack planet not used")

	-- A pack whose cards can be kept or used (smods select_card).
	local center = G.P_CENTERS.p_celestial_normal_1
	local old = center.select_card
	center.select_card = function() return "consumeables", true end
	for _, how in ipairs({ SELECT, USE }) do
		open_pack("p_celestial_normal_1")
		used = G.GAME.consumeable_usage_total.all
		local kept = #G.consumeables.cards
		drag(G.pack_cards.cards[1], how, { SELECT, USE })
		finish_pack(G.STATES.SHOP)
		if how == SELECT then
			check(#G.consumeables.cards == kept + 1 and G.GAME.consumeable_usage_total.all == used, "pack card not kept")
		else
			check(#G.consumeables.cards == kept and G.GAME.consumeable_usage_total.all == used + 1, "pack card not used")
		end
	end
	center.select_card = old

	-- The areas are cached: they must still work in a second run.
	go_menu()
	start_run("SCENDRAG2")
	select_blind()
	for _ = 1, 2 do
		local j = SMODS.add_card({ key = "j_joker", area = G.jokers })
		settle("adding a joker")
		drag(j, SELL, { SELL })
		check(#G.jokers.cards == 0, "joker not sold in the second run")
	end
	drag_target = raw_drag_target
end

function S.boss()
	start_run("SCENBOSS")
	skip_blind()
	skip_blind()
	if on_deck() ~= "boss" then fail("boss not on deck after two skips: " .. on_deck()) end
	select_blind()
	step("boss blind " .. tostring(G.GAME.blind and G.GAME.blind.config and G.GAME.blind.config.blind and
		G.GAME.blind.config.blind.key))
	play_hand() -- one real hand under the boss effect
	if G.STATE ~= G.STATES.ROUND_EVAL then beat_blind(0) end
	cash_out()
	step("ante now " .. tostring(G.GAME.round_resets.ante))
end

function S.gameover()
	start_run("SCENLOSE")
	select_blind()
	play_hand("lose")
	if G.STATE ~= G.STATES.GAME_OVER then
		wait_until(function() return G.STATE == G.STATES.GAME_OVER end, 30, "game over")
	end
	-- The game-over screen is an overlay; let it come up and draw.
	wait_until(function() return G.OVERLAY_MENU end, 30, "game over screen")
	step("game over screen")
	frames(10)
end

function S.crash()
	say("expect-crash")
	G.E_MANAGER:add_event(Event({ func = function() error("SCEN deliberate crash for the crash-screen check") end }))
	sleep(30)
	fail("deliberate error() did not crash the game")
end

------------------------------------------------------------------------------
-- Driver
local list = wanted()
local co, idx, t_scen, t0, last_hb = nil, 0, 0, nil, -1
local state = "boot" -- boot -> run -> done

local function runner()
	-- A new profile shows unlock popups (an overlay) before the menu buttons.
	-- Close them as they come, and start once the menu has settled.
	menu_settled(240, "first main menu")
	-- With tests/fast_start.lua, run at the fastest game speed the Options
	-- menu offers (4), so in-run animations take a quarter of the time. The
	-- same code runs at every speed; --real-delays keeps the default speed 1.
	if FAST_START then G.SETTINGS.GAMESPEED = 4 end
	watchdog_on = true
	say("menu-ready", ("%.1f"):format(now() - t0), "scenarios", table.concat(list, ","), "gamespeed", G.SETTINGS.GAMESPEED)
	for i, name in ipairs(list) do
		cur = name
		local f = S[name]
		local t = now()
		say("begin", name)
		local ok, err = true, nil
		if not f then
			ok, err = false, "unknown scenario"
		else
			-- Run the scenario in its own coroutine so a failure does not stop the rest.
			local sub = coroutine.create(f)
			while true do
				local rok, rerr = coroutine.resume(sub)
				if not rok then
					ok = false
					err = getmetatable(rerr) == Fail and rerr.msg
						or ("Lua error in test step: " .. tostring(rerr) .. "\n" .. debug.traceback(sub))
					break
				end
				if coroutine.status(sub) == "dead" then break end
				coroutine.yield()
			end
		end
		if ok then
			say("pass", name, ("%.1f"):format(now() - t))
		else
			say("fail", name, (tostring(err):gsub("\n", " | ")))
			sleep(3) -- leave the failed state on screen for the runner's screenshot
		end
		if i < #list then
			local back = coroutine.create(go_menu)
			while true do
				local rok, rerr = coroutine.resume(back)
				if not rok then
					say("abort", "cannot return to main menu: " ..
						tostring(getmetatable(rerr) == Fail and rerr.msg or rerr):gsub("\n", " | "))
					return
				end
				if coroutine.status(back) == "dead" then break end
				coroutine.yield()
			end
		end
	end
	say("all-done")
end

local function tick()
	if not G or not G.STATES then return end
	t0 = t0 or now()
	local el = now() - t0
	if math.floor(el / 5) ~= last_hb then
		last_hb = math.floor(el / 5)
		say("hb", ("%.0f"):format(el), "scen", cur or "-", "state", tostring(G.STATE), "locked",
			tostring(locked()), ("lua %.0fMB"):format(collectgarbage("count") / 1024))
	end
	if state == "boot" then
		co = coroutine.create(runner)
		state = "run"
	end
	if state == "run" then
		local ok, err = coroutine.resume(co)
		if not ok then
			say("abort", "driver error: " .. tostring(getmetatable(err) == Fail and err.msg or err):gsub("\n", " | "))
			state = "done"
		elseif coroutine.status(co) == "dead" then
			state = "done"
			watchdog_on = false
		end
	end
end

-- Hook Game:update, not love.update: some mods replace love.update after
-- main.lua runs, but they all keep calling Game:update.
local game_update = Game.update
function Game:update(dt)
	last_frame_at = now()
	game_update(self, dt)
	tick()
	last_frame_at = now()
end
say("loaded", "scenarios", table.concat(list, ","))
