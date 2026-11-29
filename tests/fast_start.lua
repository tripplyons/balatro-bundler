-- Test-only fast start. Do not ship it. The shipped web app and .zim keep the
-- game's start-up delays (user decision, board hint #74).
--
-- Build a test copy with it:
--   python3 web/build_pwa.py --out DIR --extra-lua tests/fast_start.lua \
--     --extra-lua tests/selftest.lua --append-main "require('fast_start') require('selftest')"
--
-- It cuts two waits and changes nothing else:
--   1. The intro splash. Game:splash_screen goes to Game:main_menu() on the
--      first frame, as the game's own "Skip splash" option does. The saved
--      G.SETTINGS.skip_splash value is not touched.
--   2. The fixed waits inside Game:main_menu (4.05 s after the splash, 1.5 s
--      after a skipped splash, 3 s after "Main menu" from a run, plus the
--      logo, title card and delay() events). While main_menu runs, every
--      Event with trigger 'after' gets delay 0. The events keep their order,
--      their blocking flags and their functions, so set_main_menu_UI, the
--      lock_input release and the title card swap all still run, in the same
--      order. Eases (trigger 'ease', where delay is a duration) keep their
--      length. Events that check_for_unlock queues during main_menu (unlock
--      popups) keep their delays.
-- Events created after main_menu returns, and all in-run events, are unchanged.
--
-- It prints "FASTSTART menu <context> cut <n> delays (<s> s)" for each menu
-- entry, and sets the global FAST_START so test drivers can see it is on.
FAST_START = { menus = 0, cut_s = 0 }

local function say(...) print("FASTSTART", ...) end

local active = false
local cut_n, cut_s = 0, 0

local orig_init = Event.init
function Event:init(config)
	if active and type(config) == "table" and config.trigger == "after"
		and type(config.delay) == "number" and config.delay > 0 then
		cut_n, cut_s = cut_n + 1, cut_s + config.delay
		config.delay = 0
	end
	return orig_init(self, config)
end

-- Unlock checks during main_menu keep their real timing.
local orig_check = check_for_unlock
function check_for_unlock(...)
	local was = active
	active = false
	local r = { orig_check(...) }
	active = was
	return unpack(r)
end

local orig_menu = Game.main_menu
function Game:main_menu(change_context, ...)
	local was = active
	active, cut_n, cut_s = true, 0, 0
	-- No pcall, so a crash inside main_menu keeps its real stack trace.
	local r = { orig_menu(self, change_context, ...) }
	active = was
	FAST_START.menus = FAST_START.menus + 1
	FAST_START.cut_s = FAST_START.cut_s + cut_s
	say("menu", tostring(change_context or "start"), "cut", cut_n, ("delays (%.2f s)"):format(cut_s))
	return unpack(r)
end

-- Like the splash, enter the menu from an event, so the first Game:update has
-- run (on a new profile it creates G.SETTINGS.tutorial_progress, which
-- main_menu reads). Calling main_menu() straight from start_up crashes there.
function Game:splash_screen()
	say("splash skipped")
	self:prep_stage(G.STAGES.MAIN_MENU, G.STATES.SPLASH, true)
	G.E_MANAGER:add_event(Event({ func = function()
		G:main_menu()
		return true
	end }))
end

say("on")
