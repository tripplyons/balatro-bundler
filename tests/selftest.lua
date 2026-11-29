-- Test-only. Drives a run: main menu -> start run -> small blind -> play 5 cards.
-- Prints SELFTEST lines and saves screenshots to the save dir, then quits.
-- It never waits a fixed time: each step polls for the game state it needs.
local step, t0, shots = "menu", nil, 0
local quiet_frames = 0
local function say(...) print("SELFTEST", ...) end
-- The base event queue has nothing left to run (perpetual background events
-- that neither block nor can be blocked, and no_delete timers, do not count),
-- and no unlock popup is queued.
local function events_idle()
	for _, e in ipairs(G.E_MANAGER and G.E_MANAGER.queues.base or {}) do
		if not e.complete and not e.no_delete and (e.blocking ~= false or e.blockable ~= false) then return false end
	end
	return #G.E_MANAGER.queues.unlock == 0
end
local function shot(name)
	shots = shots + 1
	love.graphics.captureScreenshot(("selftest_%d_%s.png"):format(shots, name))
end

local function tick()
	if not G or not G.STATES then return end
	t0 = t0 or love.timer.getTime()
	local el = love.timer.getTime() - t0
	if not _renderer_said then _renderer_said = true; say("renderer", love.graphics.getRendererInfo()) end
	if el > 150 then
		say("TIMEOUT at step", step, "state", G.STATE, "locked", G.CONTROLLER and tostring(G.CONTROLLER.locked), "menu_ui", tostring(G.MAIN_MENU_UI), "save dir", love.filesystem.getSaveDirectory())
		love.event.quit(2); return
	end
	if math.floor(el / 10) ~= (_selftest_last or -1) then
		_selftest_last = math.floor(el / 10)
		say("status", string.format("%.0fs", el), "step", step, "state", G.STATE, "locked", G.CONTROLLER and tostring(G.CONTROLLER.locked), "menu_ui", tostring(G.MAIN_MENU_UI ~= nil))
	end
	if G.CONTROLLER and G.CONTROLLER.locked then return end

	-- First-run unlock popups: close each as it comes. Start once the menu has
	-- had no popup, no queued unlock, and no pending event for 10 frames.
	if step == "menu" and G.STATE == G.STATES.MENU and G.OVERLAY_MENU then
		quiet_frames = 0
		say("closing popup")
		G.FUNCS.exit_overlay_menu()
	elseif step == "menu" and G.STATE == G.STATES.MENU and G.MAIN_MENU_UI and events_idle()
		and quiet_frames < 10 then
		quiet_frames = quiet_frames + 1
	elseif step == "menu" and G.STATE == G.STATES.MENU and G.MAIN_MENU_UI and events_idle() then
		say("main menu reached", string.format("%.1fs", el), "mods:", SMODS and #SMODS.mod_list or "?")
		-- With tests/fast_start.lua, use the fastest speed the Options menu
		-- offers, so the hand scores in a quarter of the time.
		if FAST_START then G.SETTINGS.GAMESPEED = 4 end
		shot("menu")
		G.FUNCS.start_run(nil, { stake = 1, seed = "BAKETEST" })
		step = "blind"
	elseif step == "blind" and G.STATE == G.STATES.BLIND_SELECT and G.blind_select_opts then
		local opt = G.blind_select_opts.small
		local btn = opt and opt:get_UIE_by_ID("select_blind_button")
		if btn then
			shot("blind_select")
			G.FUNCS.select_blind(btn)
			step = "hand"
			say("small blind selected")
		end
	elseif step == "hand" and G.STATE == G.STATES.SELECTING_HAND and G.hand and #G.hand.cards >= 5 then
		for i = 1, 5 do G.hand:add_to_highlighted(G.hand.cards[i], true) end
		shot("hand")
		G.FUNCS.play_cards_from_highlighted()
		step = "scored"
		say("played 5 cards")
	elseif step == "scored" and G.GAME and G.GAME.chips and to_number and to_number(G.GAME.chips) > 0
		or step == "scored" and G.GAME and type(G.GAME.chips) == "number" and G.GAME.chips > 0 then
		say("score after hand:", tostring(G.GAME.chips), "jokers area:", G.jokers and #G.jokers.cards)
		shot("scored")
		step = "done"
	elseif step == "done" and events_idle() and (G.STATE == G.STATES.SELECTING_HAND
		or G.STATE == G.STATES.ROUND_EVAL or G.STATE == G.STATES.GAME_OVER) then
		-- The hand has finished scoring and the game waits for input again.
		say("hand resolved, state", G.STATE, "chips", tostring(G.GAME.chips))
		say("PASS")
		love.event.quit(0)
	end
end

local old_update = love.update
function love.update(dt)
	old_update(dt)
	local ok, err = pcall(tick)
	if not ok then say("ERROR", err); love.event.quit(3) end
end
