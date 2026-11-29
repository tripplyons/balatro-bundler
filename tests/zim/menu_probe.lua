-- Test-only, for tests/zim/check_menu.py. Prints ZIMPROBE lines to the console:
--   ZIMPROBE MENU <seconds>   G.STATE is the main menu and the main menu UI exists
--   ZIMPROBE SAVE ok|fail     a file written to the save folder reads back the same
--   ZIMPROBE PASS             both of the above
-- It closes the first-run unlock popups as they come, so that the main menu UI
-- shows, and reports MENU once the menu has had no popup, no queued unlock and
-- no pending event for 10 frames. It never waits a fixed time. It does not quit.
local t0, done, quiet = nil, false, 0
local function say(...) print("ZIMPROBE", ...) end
local function events_idle()
	for _, e in ipairs(G.E_MANAGER and G.E_MANAGER.queues.base or {}) do
		if not e.complete and not e.no_delete and (e.blocking ~= false or e.blockable ~= false) then return false end
	end
	return #G.E_MANAGER.queues.unlock == 0
end

local function tick()
	if done or not G or not G.STATES then return end
	t0 = t0 or love.timer.getTime()
	local el = love.timer.getTime() - t0
	if el > 150 then
		done = true
		say("TIMEOUT", "state", tostring(G.STATE), "menu_ui", tostring(G.MAIN_MENU_UI ~= nil))
		return
	end
	if G.STATE ~= G.STATES.MENU or (G.CONTROLLER and G.CONTROLLER.locked) then quiet = 0; return end
	if G.OVERLAY_MENU then
		quiet = 0
		if G.FUNCS.exit_overlay_menu then G.FUNCS.exit_overlay_menu() end
		return
	end
	if not G.MAIN_MENU_UI or not events_idle() then quiet = 0; return end
	quiet = quiet + 1
	if quiet < 10 then return end
	done = true
	say("MENU", string.format("%.1f", el), "mods", SMODS and SMODS.mod_list and #SMODS.mod_list or "?")
	local text = "zimprobe " .. os.time()
	local ok = love.filesystem.write("zimprobe.txt", text) and love.filesystem.read("zimprobe.txt") == text
	love.filesystem.remove("zimprobe.txt")
	say("SAVE", ok and "ok" or "fail", love.filesystem.getSaveDirectory())
	if ok then say("PASS") end
end

local old_update = love.update
function love.update(dt)
	old_update(dt)
	local ok, err = pcall(tick)
	if not ok then done = true; say("ERROR", err) end
end
