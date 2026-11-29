-- Test-only: checks the check_for_unlock({type='min_hand_size'}) cache in
-- web/runtime/perf_shims.lua inside the real game. Build and run:
--   python3 web/build_pwa.py --out DIR --extra-lua tests/bench/unlock_test.lua \
--     --append-main "require('unlock_test')"
--   uv run --with playwright==1.64.0 python tests/bench/selftest_web.py DIR --marker UNLOCKTEST
-- From a new profile it starts a run, waits for the hand, then:
--   1. counts real runs of the cached call over 3 s of idle round frames;
--   2. makes a steel Queen through Card methods the cache watches
--      (SMODS.change_base, Card:set_ability) and times the Paperback
--      hotel_guest unlock;
--      (in practice smods' own uncached check_for_unlock({type='modify_deck'})
--      fires it at once);
--   3. right after a real run, gives a King a polychrome edition by plain
--      assignment, which the cache signature does not see, and times the
--      Paperback black_rainbows unlock (the half-second safety net);
--   4. right after a real run, sets a card's perma_bonus to 10 and changes the
--      money; the money is in the signature, so the Paperback tutor unlock
--      must come on the next frame.
-- Steps 3 and 4 must unlock through a min_hand_size call. Prints UNLOCKTEST lines.
local getTime = love.timer.getTime
local function say(...) print("UNLOCKTEST", ...) end
local step, t_step = "menu", nil
local res = {}
local function go(s) step, t_step = s, getTime() end
local function since() return getTime() - t_step end
local function locked() return G.CONTROLLER and G.CONTROLLER.locked end

-- Which check_for_unlock type is running when unlock_card fires.
local running_type, unlocked_by = nil, {}
local function hook_unlocks()
	local inner = check_for_unlock
	check_for_unlock = function(args, ...)
		local prev = running_type
		running_type = type(args) == "table" and args.type or tostring(args)
		local r = { inner(args, ...) }
		running_type = prev
		return unpack(r)
	end
	local raw_unlock = unlock_card
	unlock_card = function(card, ...)
		if card and card.key then unlocked_by[card.key] = { type = running_type, t = getTime() } end
		return raw_unlock(card, ...)
	end
end

local function fail(msg)
	say("FAIL", msg)
	step = "done"
end

local function tick()
	if step == "done" or not G or not G.STATES then return end
	t_step = t_step or getTime()
	if getTime() > 400 then return fail("timeout at step " .. step) end
	if step == "menu" then
		if G.STATE == G.STATES.MENU and G.OVERLAY_MENU and not locked() and G.FUNCS.exit_overlay_menu then
			G.FUNCS.exit_overlay_menu()
		elseif G.STATE == G.STATES.MENU and G.MAIN_MENU_UI and not G.OVERLAY_MENU and since() > 1 then
			local S = package.loaded["lovely_bake.perf_shims"]
			if type(S) ~= "table" or not S.unlock_cache then return fail("perf_shims unlock cache not loaded") end
			res.S = S
			hook_unlocks()
			G.FUNCS.start_run(nil, { stake = 1, seed = "UNLOCK1" })
			go("blind")
		end
	elseif step == "blind" then
		if G.STATE == G.STATES.BLIND_SELECT and G.blind_select_opts and not locked() then
			local btn = G.blind_select_opts.small and G.blind_select_opts.small:get_UIE_by_ID("select_blind_button")
			if btn then G.FUNCS.select_blind(btn); go("hand") end
		end
	elseif step == "hand" then
		if G.STATE == G.STATES.SELECTING_HAND and G.hand and #G.hand.cards >= 5 and not locked() and since() > 1 then
			local st = res.S.unlock_cache
			res.calls0, res.runs0, res.t0 = st.calls, st.runs, getTime()
			go("idle")
		end
	elseif step == "idle" then
		if since() >= 3 then
			local st = res.S.unlock_cache
			local calls, runs = st.calls - res.calls0, st.runs - res.runs0
			say("idle", string.format("%d calls, %d real runs in %.1f s (%.0f%% skipped)", calls, runs, getTime() - res.t0,
				calls > 0 and (1 - runs / calls) * 100 or 0))
			if calls < 30 then return fail("cached call not reached: " .. calls .. " calls") end
			if runs > calls / 3 then return fail("cache skips too few calls") end
			res.idle = { calls = calls, runs = runs }
			-- 2. steel Queen -> Paperback Hotel Guest
			local hg = G.P_CENTERS.j_paperback_hotel_guest
			if not hg or hg.unlocked then return fail("hotel_guest missing or already unlocked") end
			local c = G.hand.cards[1]
			SMODS.change_base(c, nil, "Queen")
			c:set_ability(G.P_CENTERS.m_steel, nil, true)
			say("made a steel Queen", c.base.value, c.config.center.key)
			res.t_hg = getTime()
			go("wait_hg")
		end
	elseif step == "wait_hg" then
		local u = unlocked_by.j_paperback_hotel_guest
		if u then
			res.hg_delay, res.hg_type = u.t - res.t_hg, u.type
			say("hotel_guest unlocked by", u.type, string.format("after %.3f s", res.hg_delay))
			if res.hg_delay > 1 then return fail("hotel_guest unlock too late") end
			local br, tu = G.P_CENTERS.j_paperback_black_rainbows, G.P_CENTERS.j_paperback_tutor
			if not br or br.unlocked or not tu or tu.unlocked then return fail("black_rainbows or tutor missing or unlocked") end
			for _, v in ipairs(G.playing_cards) do
				local id = v:get_id()
				if id == 13 and not res.king then res.king = v end
				if id >= 2 and id <= 10 and not res.low then res.low = v end
			end
			if not res.king or not res.low then return fail("no King or no 2-10 card") end
			res.mark = res.S.unlock_cache.runs
			go("set_br")
		elseif since() > 3 then
			return fail("hotel_guest did not unlock within 3 s")
		end
	elseif step == "set_br" then
		-- Right after a real run, make a polychrome King by plain assignment,
		-- which the signature does not see: only the safety net can catch it.
		if res.S.unlock_cache.runs > res.mark then
			res.king.edition = { key = "e_polychrome", polychrome = true, type = "polychrome" }
			res.t_br = getTime()
			say("set a polychrome edition on a King by assignment")
			go("wait_br")
		end
	elseif step == "wait_br" then
		local u = unlocked_by.j_paperback_black_rainbows
		if u then
			res.br_delay = u.t - res.t_br
			say("black_rainbows unlocked by", u.type, string.format("after %.3f s (safety net)", res.br_delay))
			if u.type ~= "min_hand_size" then return fail("black_rainbows unlocked by " .. tostring(u.type)) end
			if res.br_delay > res.S.unlock_cache.interval + 0.25 then return fail("black_rainbows delay above the interval") end
			if res.br_delay < res.S.unlock_cache.interval * 0.5 then say("note: safety-net delay shorter than expected") end
			res.mark = res.S.unlock_cache.runs
			go("set_tu")
		elseif since() > 3 then
			return fail("black_rainbows did not unlock within 3 s")
		end
	elseif step == "set_tu" then
		-- Right after a real run, raise perma_bonus by assignment and change the
		-- money: the signature sees the money, so the next frame reruns.
		if res.S.unlock_cache.runs > res.mark then
			res.low.ability.perma_bonus = 10
			G.GAME.dollars = G.GAME.dollars + 1
			res.t_tu = getTime()
			say("set perma_bonus = 10 and changed money")
			go("wait_tu")
		end
	elseif step == "wait_tu" then
		local u = unlocked_by.j_paperback_tutor
		if u then
			res.tu_delay = u.t - res.t_tu
			say("tutor unlocked by", u.type, string.format("after %.3f s (signature change)", res.tu_delay))
			if u.type ~= "min_hand_size" then return fail("tutor unlocked by " .. tostring(u.type)) end
			if res.tu_delay > 0.2 then return fail("signature change did not rerun at once") end
			say("PASS", string.format("idle skip %d/%d; hotel_guest %.3f s via %s; black_rainbows %.3f s via safety net; tutor %.3f s via signature (interval %.2f s)",
				res.idle.calls - res.idle.runs, res.idle.calls, res.hg_delay, res.hg_type, res.br_delay, res.tu_delay, res.S.unlock_cache.interval))
			step = "done"
		elseif since() > 3 then
			return fail("tutor did not unlock within 3 s")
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
			local ok, err = pcall(tick)
			if not ok then fail("error: " .. tostring(err)) end
		end
		return a, b
	end
end
say("hooked")
