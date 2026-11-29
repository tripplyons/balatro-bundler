#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.10"
# dependencies = ["playwright==1.64.0"]
# ///
"""Check the full screen button and its scroll fallback in the game served from
a .zim by kiwix-serve, in headless Chromium (Playwright).

usage: uv run --python 3.12 tests/zim/check_fullscreen.py [--zim dist/Balatro-modded.zim]
                                                          [--love PATH] [--port 8812] [--shots DIR]
                                                          [--real-delays]

Two archives, each served by its own kiwix-serve:
  real   the .zim under test, on PORT
  probe  the same game built from --love (default: a fresh build_love.py run)
         plus a Lua probe that prints FSPROBE lines for every LÖVE resize,
         mouse press and touch press, on PORT+1. The probe build also has
         tests/fast_start.lua, which skips the intro splash and the fixed menu
         waits; --real-delays leaves it out. The real archive is always the
         .zim as shipped, with the game's own delays.
The page runs at 844x390 CSS px with devicePixelRatio 3, like an iPhone in
landscape, so the shell's cap of 2 device px per CSS px shows in canvas.width.

Default cases: real-api, probe-api, probe-kiwix, probe-layout (--cases picks
others). The checks never wait a fixed time: each step polls for what it
needs (fullscreenElement, a LÖVE resize or press line, scrollY at rest, the
probe's rects line once the layout is still), and the timeouts only turn a stuck step into a
failure. The real case starts once smods has loaded; the probe cases start at
the probe's settled main menu.

Cases, one fresh browser context each:
  real-api       Fullscreen API present. Click the button: document.fullscreenElement
                 is set, the canvas fills the viewport at 2 px per CSS px, the icon
                 swaps. Click again: full screen ends.
  probe-api      As real-api, plus: while in full screen, resize the viewport;
                 LÖVE gets a resize event with the new size, and a click on the
                 game reaches LÖVE at the right coordinates. A click on the
                 button does not reach LÖVE.
  probe-scroll   (not run by default; probe-kiwix covers it)
                 requestFullscreen and webkitRequestFullscreen deleted and
                 fullscreenEnabled false. The page shows the strip; a touch swipe
                 on the strip scrolls the page by the strip height; the canvas then
                 fills innerHeight; a swipe on the canvas does not scroll; growing
                 the viewport (bars collapsing) resizes the game; a tap on the game
                 reaches LÖVE at the right coordinates; the button scrolls back.
  probe-kiwix    As probe-scroll, plus a stand-in for Kiwix iOS: a
                 window.webkit.messageHandlers.scrollHandler that records messages,
                 and Kiwix's own onscroll code from kiwix-apple Support/injection.js.
                 The swipe must make that code send "down" (it needs more than 50 px
                 of scroll), and the button must send "up" and "down".
  probe-layout   "--fslayout" in the game's arguments starts a Lua driver that walks
                 menu, blind select, a round with 6 jokers and 3 consumables (the
                 rightmost of each selected, so their Use/Sell tabs show), round end,
                 shop, and an open Mega Arcana pack. At each state it prints the screen
                 rects of card areas, cards, clickable game buttons, and skip tags. At
                 iPhone and iPad sizes (LAYOUT_VIEWS, plus notch insets in NOTCH_VIEWS)
                 the button plus TAP_MARGIN must overlap none of them. Then the
                 Fullscreen API is made to refuse: the page must fall back to scroll
                 mode, the button must sit on the strip, and after the swipe the button
                 must again clear the game UI. Screenshots NAME-STATE-WxH.png, and
                 -boxes.png with the rects drawn (red: overlap, magenta: the button).
Every case fails on "Oops! The game crashed", a page error, or a dialog.
Exits non-zero if any case fails. One browser at a time; it is closed at the end.
"""
import argparse
import json
import re
import shutil
import sys
import tempfile
import time
from pathlib import Path

from playwright.sync_api import sync_playwright

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent.parent
sys.path.insert(0, str(HERE))
import check_menu as cm  # noqa: E402
import zimtools  # noqa: E402

VIEW = {"width": 844, "height": 390}
DPR = 3
CAP = 2  # index.html caps devicePixelRatio at 2
STRIP_H = 64
BUDGET_S = 150

PROBE_LUA = r"""-- Test-only, for tests/zim/check_fullscreen.py.
local function say(...) print("FSPROBE", ...) end
local function dims()
	local w, h = love.graphics.getDimensions()
	local pw, ph = love.graphics.getPixelDimensions()
	return w, h, pw, ph
end
local H = love.handlers
local function wrap(name, fmt)
	local old = H[name]
	H[name] = function(...)
		local ok, err = pcall(fmt, ...)
		if not ok then say("ERROR", err) end
		if old then return old(...) end
	end
end
wrap("resize", function(w, h) say("resize", w, h, dims()) end)
wrap("mousepressed", function(x, y, b, istouch) say("press", x, y, tostring(istouch), dims()) end)
wrap("touchpressed", function(id, x, y) say("touch", x, y, dims()) end)
-- The base event queue has nothing left to run (perpetual background events
-- that neither block nor can be blocked, and no_delete timers, do not count).
local function events_idle()
	for _, e in ipairs(G.E_MANAGER and G.E_MANAGER.queues.base or {}) do
		if not e.complete and not e.no_delete and (e.blocking ~= false or e.blockable ~= false) then return false end
	end
	return true
end
-- MENU once the main menu is up and settled; first-run popups are closed as
-- they come, as in menu_probe.lua. No fixed waits.
local told, quiet_n = false, 0
local function tick()
	if told or not (G and G.STATES and G.STATE == G.STATES.MENU) then quiet_n = 0; return end
	if G.CONTROLLER and G.CONTROLLER.locked then quiet_n = 0; return end
	if G.OVERLAY_MENU then
		quiet_n = 0
		if G.FUNCS.exit_overlay_menu then G.FUNCS.exit_overlay_menu() end
		return
	end
	if not G.MAIN_MENU_UI or not events_idle() or #G.E_MANAGER.queues.unlock > 0 then quiet_n = 0; return end
	quiet_n = quiet_n + 1
	if quiet_n < 10 then return end
	told = true
	say("MENU", dims())
end
local old_update = love.update
function love.update(dt)
	old_update(dt)
	local ok, err = pcall(tick)
	if not ok then told = true; say("ERROR", err) end
end
-- Layout driver: only with "--fslayout" in the love.js arguments.
local layout_on = false
for _, v in ipairs(arg or {}) do if v == "--fslayout" then layout_on = true end end
if layout_on then
	local now = love.timer.getTime
	local function locked() return G.CONTROLLER and G.CONTROLLER.locked end
	local function wait_until(cond, timeout, what)
		local t = now() + timeout
		while now() < t do
			local v = cond()
			if v then return v end
			coroutine.yield()
		end
		error("layout: timeout waiting for " .. what, 0)
	end
	-- No lock, no pending base event, no STOP_USE, for 3 frames in a row.
	local function settle(what)
		local n = 0
		wait_until(function()
			if not locked() and events_idle() and not (G.GAME and G.GAME.STOP_USE and G.GAME.STOP_USE > 0) then
				n = n + 1
			else
				n = 0
			end
			return n >= 3
		end, 60, "the game to settle after " .. what)
	end
	local advance = false
	wrap("keypressed", function(key) if key == "f8" then advance = true end end)
	-- Screen rects in LÖVE window units, the same units as mouse positions.
	local function rect(n)
		local s = G.TILESCALE * G.TILESIZE
		local c = (n.container and n.container ~= n) and n.container.T or { x = 0, y = 0 }
		local T = n.VT or n.T
		return (T.x + c.x) * s, (T.y + c.y) * s, T.w * s, T.h * s
	end
	local function onscreen(x, y, w, h)
		local gw, gh = love.graphics.getDimensions()
		return w > 0 and h > 0 and x < gw and y < gh and x + w > 0 and y + h > 0
	end
	local function collect()
		local out, nums = {}, {}
		local function add(kind, name, n)
			local x, y, w, h = rect(n)
			if onscreen(x, y, w, h) then
				out[#out + 1] = ("%s:%s:%.1f,%.1f,%.1f,%.1f"):format(kind, name, x, y, w, h)
				nums[#nums + 1] = x; nums[#nums + 1] = y; nums[#nums + 1] = w; nums[#nums + 1] = h
			end
		end
		for _, k in ipairs({ "consumeables", "jokers", "hand", "deck", "play", "shop_jokers", "shop_vouchers",
			"shop_booster", "pack_cards" }) do
			local a = G[k]
			if a and a.T and a.states and a.states.visible ~= false then add("area", k, a) end
		end
		for _, card in ipairs(G.I.CARD or {}) do
			if card.states and card.states.visible and card.area and card.area ~= G.deck then
				add("card", (card.area.config and card.area.config.type or "?") .. "/" ..
					tostring(card.config and card.config.center_key or card.base and card.base.id or "?"), card)
			end
		end
		local function walk(node, box)
			if not node or not node.states or node.states.visible == false then return end
			if node.config and node.config.button then add("button", tostring(node.config.button), node) end
			for _, ch in pairs(node.children or {}) do
				if type(ch) == "table" and ch.states then walk(ch, box) end
			end
		end
		for _, box in ipairs(G.I.UIBOX or {}) do
			if box.states and box.states.visible ~= false and box.UIRoot then walk(box.UIRoot, box) end
		end
		-- Skip tags sit in their own UIBoxes; a tap shows the tag's info.
		for i, box in ipairs(G.HUD_tags or {}) do
			if box.states and box.states.visible ~= false then add("tag", "tag" .. i, box) end
		end
		return table.concat(out, ";"), nums
	end
	local function close_to(a, b)
		if not a or #a ~= #b then return false end
		for i = 1, #a do if math.abs(a[i] - b[i]) > 1 then return false end end
		return true
	end
	-- Hold a state until the test presses F8. Every frame, collect the rects.
	-- Print them ("rects NAME W H ...") once they have moved less than 1 unit
	-- for 10 frames in a row (cards ease into place after a resize), and print
	-- them anyway after 60 frames at one size, because the menu and blind
	-- select animate all the time. No fixed waits.
	local function hold(name)
		advance = false
		say("LAYOUT", name)
		local size, at_size, last, same, printed = nil, 0, nil, 0, false
		local t_end = now() + 120
		while not advance and now() < t_end do
			local gw, gh = love.graphics.getDimensions()
			local r, nums = collect()
			if gw .. "x" .. gh ~= size then size, at_size, last, same, printed = gw .. "x" .. gh, 0, nil, 0, false end
			at_size = at_size + 1
			if close_to(last, nums) then
				same = same + 1
			else
				if same >= 10 then printed = false end -- it was still and moved again
				same = 0
			end
			last = nums
			if (same == 10 and not printed) or (at_size == 60 and not printed) then
				printed = true
				say("rects", name, gw .. " " .. gh .. " " .. r)
			end
			coroutine.yield()
		end
		say("LAYOUT-END", name, advance and "advanced" or "timeout")
	end
	local function run()
		wait_until(function() return told end, 300, "menu")
		hold("menu")
		G.SETTINGS.tutorial_complete = true
		G.SETTINGS.tutorial_progress = nil
		G.FUNCS.start_run(nil, { stake = 1, seed = "FSLAYOUT" })
		wait_until(function() return G.STATE == G.STATES.BLIND_SELECT and G.blind_select_opts and not locked() end,
			60, "blind select")
		-- Two tags that wait for a boss win, so they stay in the HUD through the shop.
		for _ = 1, 2 do add_tag(Tag("tag_investment")) end
		settle("adding tags")
		hold("blind")
		local opt = G.blind_select_opts.small
		G.FUNCS.select_blind(opt:get_UIE_by_ID("select_blind_button"))
		wait_until(function() return G.STATE == G.STATES.SELECTING_HAND and #G.hand.cards > 0 and not locked() end,
			60, "hand")
		G.jokers.config.card_limit = 6
		G.consumeables.config.card_limit = 3
		for _, k in ipairs({ "j_joker", "j_greedy_joker", "j_lusty_joker", "j_wrathful_joker", "j_gluttenous_joker",
			"j_jolly" }) do SMODS.add_card({ key = k, area = G.jokers }) end
		for _, k in ipairs({ "c_pluto", "c_magician", "c_aura" }) do SMODS.add_card({ key = k, area = G.consumeables }) end
		settle("adding cards")
		-- A highlighted joker or consumable grows a Use/Sell button on its right
		-- side: highlight the rightmost of each, the cards nearest the corner.
		G.hand:add_to_highlighted(G.hand.cards[1], true)
		G.jokers:add_to_highlighted(G.jokers.cards[#G.jokers.cards])
		G.consumeables:add_to_highlighted(G.consumeables.cards[#G.consumeables.cards])
		settle("highlighting")
		hold("round")
		G.jokers:unhighlight_all()
		G.consumeables:unhighlight_all()
		G.hand:unhighlight_all()
		G.GAME.blind.chips = 1
		for i = 1, math.min(5, #G.hand.cards) do G.hand:add_to_highlighted(G.hand.cards[i], true) end
		G.FUNCS.play_cards_from_highlighted()
		wait_until(function() return G.STATE == G.STATES.ROUND_EVAL and not locked() end, 90, "round eval")
		settle("the round-eval rows")
		hold("eval")
		local btn
		for _, box in ipairs(G.I.UIBOX or {}) do
			local function f(n)
				if btn or not n then return end
				if n.config and n.config.button == "cash_out" then btn = n return end
				for _, ch in pairs(n.children or {}) do if type(ch) == "table" and ch.states then f(ch) end end
			end
			f(box.UIRoot)
		end
		G.FUNCS.cash_out(btn)
		wait_until(function() return G.STATE == G.STATES.SHOP and G.shop_jokers and G.shop_booster and not locked() end,
			60, "shop")
		settle("opening the shop")
		hold("shop")
		local card = Card(G.play.T.x + G.play.T.w / 2 - G.CARD_W * 1.27 / 2, G.play.T.y + G.play.T.h / 2 - G.CARD_H * 1.27 / 2,
			G.CARD_W * 1.27, G.CARD_H * 1.27, G.P_CARDS.empty, G.P_CENTERS.p_arcana_mega_1,
			{ bypass_discovery_center = true, bypass_discovery_ui = true })
		card.cost = 0
		card.from_tag = true
		G.FUNCS.use_card({ config = { ref_table = card } })
		card:start_materialize()
		wait_until(function() return G.pack_cards and G.pack_cards.cards and #G.pack_cards.cards > 0 and not locked() end,
			60, "pack")
		settle("the pack dealing")
		hold("pack")
		say("LAYOUT", "done")
	end
	local co = coroutine.create(run)
	local up = love.update
	function love.update(dt)
		up(dt)
		if coroutine.status(co) ~= "dead" then
			local ok, err = coroutine.resume(co)
			if not ok then say("ERROR", "layout: " .. tostring(err)) end
		end
	end
end
say("loaded")
"""

NO_API_JS = """
delete Element.prototype.requestFullscreen;
delete Element.prototype.webkitRequestFullscreen;
delete Element.prototype.webkitRequestFullScreen;
for (const k of ["fullscreenEnabled", "webkitFullscreenEnabled"])
  Object.defineProperty(Document.prototype, k, { get: () => false, configurable: true });
"""

# A stand-in for Kiwix iOS: the script message handler, and Kiwix's onscroll
# code copied from kiwix-apple Support/injection.js (it runs at document end).
KIWIX_JS = """
window.__kiwix = [];
window.webkit = { messageHandlers: { scrollHandler: { postMessage: (m) => window.__kiwix.push(m) } } };
document.addEventListener("DOMContentLoaded", () => {
  var lastYOffset = 0;
  var lastDirection = undefined;
  window.onscroll = function() {
    const element = document.documentElement;
    const maxYOffset = element.scrollHeight - element.clientHeight;
    const yOffset = Math.min(Math.max(element.scrollTop, 0), maxYOffset);
    if (lastYOffset < yOffset && 50 < yOffset && lastDirection != "down") {
      lastDirection = "down";
      window.webkit?.messageHandlers?.scrollHandler?.postMessage("down");
    } else if (yOffset < lastYOffset && lastDirection != "up") {
      lastDirection = "up";
      window.webkit?.messageHandlers?.scrollHandler?.postMessage("up");
    }
    lastYOffset = yOffset;
  };
});
"""

# Adds "--fslayout" to the love.js arguments, which starts the probe's layout
# driver (the same trick as tests/scenario/run.py).
LAYOUT_ARG_JS = """
(() => {
  let mod;
  Object.defineProperty(window, "Module", {
    configurable: true,
    get() { return mod; },
    set(m) {
      mod = m;
      if (m && Array.isArray(m.arguments)) m.arguments = m.arguments.concat(["--fslayout"]);
    },
  });
})();
"""

# Makes requestFullscreen refuse once window.__fsRefuse is set, so the layout
# case can switch the page from api mode to scroll mode at run time.
REFUSE_JS = """
(() => {
  const real = Element.prototype.requestFullscreen;
  if (!real) return;
  Element.prototype.requestFullscreen = function (...a) {
    if (window.__fsRefuse) return Promise.reject(new TypeError("refused by the test"));
    return real.apply(this, a);
  };
})();
"""

# iPhone and iPad sizes in CSS px (DPR 3 for all; only the CSS size moves the
# game's layout). Landscape first: that is how the game is played.
LAYOUT_VIEWS = [(844, 390), (932, 430), (874, 402), (667, 375), (1180, 820), (390, 844)]
# Landscape iPhones with a notch or Dynamic Island: the safe-area insets Safari
# reports there (left/right, bottom), applied through CDP
# Emulation.setSafeAreaInsetsOverride so the real env() rules run.
NOTCH_VIEWS = [(844, 390, 47, 21), (932, 430, 47, 21), (874, 402, 62, 20)]
LAYOUT_STATES = ["menu", "blind", "round", "eval", "shop", "pack"]
TAP_MARGIN = 4  # CSS px around the button that must also stay clear of game UI

OVERLAY_JS = """(boxes) => {
  let o = document.getElementById("__fsoverlay");
  if (o) o.remove();
  if (!boxes) return;
  o = document.createElement("div");
  o.id = "__fsoverlay";
  o.style.cssText = "position:fixed;inset:0;pointer-events:none;z-index:99";
  for (const b of boxes) {
    const d = document.createElement("div");
    d.style.cssText = `position:fixed;left:${b.x}px;top:${b.y}px;width:${b.w}px;height:${b.h}px;` +
      `outline:1px solid ${b.c};box-sizing:border-box`;
    o.appendChild(d);
  }
  document.body.appendChild(o);
}"""

GEOM_JS = """() => {
  const c = document.getElementById("canvas"), r = c.getBoundingClientRect();
  const b = document.getElementById("fsbtn"), s = document.getElementById("fsstrip");
  const br = b.getBoundingClientRect(), sr = s.getBoundingClientRect();
  return {
    fsElement: (document.fullscreenElement || document.webkitFullscreenElement || null)?.tagName || null,
    state: window.fullscreenState || null, kiwix: window.__kiwix || null,
    scrollY: window.scrollY, innerW: innerWidth, innerH: innerHeight, dpr: devicePixelRatio,
    canvas: { w: c.width, h: c.height, left: r.left, top: r.top, cssW: r.width, cssH: r.height },
    button: { shown: !b.hidden && br.width > 0, title: b.title, x: br.left + br.width / 2, y: br.top + br.height / 2,
              left: br.left, top: br.top, w: br.width, h: br.height },
    strip: { shown: getComputedStyle(s).display !== "none", x: sr.left + sr.width / 2, y: sr.top + sr.height / 2,
             h: sr.height, text: s.textContent },
    hint: document.getElementById("fshint").hidden ? null : document.getElementById("fshint").textContent,
    scrollable: document.documentElement.scrollHeight - document.documentElement.clientHeight,
  };
}"""


class Case:
    def __init__(self, name: str, page, log: list, shots: Path):
        self.name, self.page, self.log, self.shots = name, page, log, shots
        self.fails: list[str] = []
        self.notes: list[str] = []
        self.layout: dict = {}

    def check(self, ok: bool, what: str):
        (self.notes if ok else self.fails).append(("ok   " if ok else "FAIL ") + what)
        print(f"   {'ok  ' if ok else 'FAIL'} {what}", flush=True)
        return ok

    def geom(self) -> dict:
        return self.page.evaluate(GEOM_JS)

    def wait(self, ms: int):
        self.page.wait_for_timeout(ms)

    def until(self, cond, timeout_s: float = 5, what: str = "") -> bool:
        """Poll cond() every 50 ms until it is true or timeout_s passes. The
        timeout is a failure guard: the check after it reports what is wrong."""
        t_end = time.monotonic() + timeout_s
        while True:
            try:
                if cond():
                    return True
            except Exception:
                pass
            if time.monotonic() > t_end:
                return False
            self.page.wait_for_timeout(50)

    def frames(self, n: int = 2):
        """Let the page draw n animation frames."""
        self.page.evaluate("(n) => new Promise(r => { const f = () => (n-- <= 0 ? r() : requestAnimationFrame(f)); f(); })", n)

    def shot(self, tag: str):
        p = self.shots / f"{self.name}-{tag}.png"
        self.page.screenshot(path=str(p))
        self.notes.append(f"screenshot {p}")

    def probe(self, kind: str) -> list[list[str]]:
        return [l.split()[2:] for l in self.log if l.startswith(f"FSPROBE {kind}")]

    def fills(self, g: dict, what: str):
        c = g["canvas"]
        self.check(abs(c["cssW"] - g["innerW"]) <= 1 and abs(c["cssH"] - g["innerH"]) <= 1
                   and abs(c["top"]) <= 1 and abs(c["left"]) <= 1,
                   f"{what}: canvas fills the viewport (css {c['cssW']:.0f}x{c['cssH']:.0f} at "
                   f"{c['left']:.0f},{c['top']:.0f}; viewport {g['innerW']}x{g['innerH']})")
        self.check(c["w"] == round(c["cssW"] * CAP) and c["h"] == round(c["cssH"] * CAP),
                   f"{what}: drawing buffer {c['w']}x{c['h']} = css size x {CAP} (DPR {DPR} capped)")

    def input_reaches_love(self, x: float, y: float, touch: bool):
        """Press at viewport (x, y) and check LÖVE gets it at the matching game coordinates."""
        g = self.geom()
        before = len(self.log)
        if touch:
            self.page.touchscreen.tap(x, y)
        else:
            self.page.mouse.click(x, y)
        pressed = lambda: [l.split()[1:] for l in self.log[before:]
                           if l.startswith("FSPROBE press") or l.startswith("FSPROBE touch")]
        self.until(pressed, 3)
        new = pressed()
        if not self.check(bool(new), f"{'tap' if touch else 'click'} at {x:.0f},{y:.0f} reaches LÖVE ({new[:2]})"):
            return
        c = g["canvas"]
        _, px, py, *rest = new[0]
        gw, gh = float(rest[-4]), float(rest[-3])
        ex, ey = (x - c["left"]) * gw / c["cssW"], (y - c["top"]) * gh / c["cssH"]
        self.check(abs(float(px) - ex) <= 3 and abs(float(py) - ey) <= 3,
                   f"LÖVE position {float(px):.0f},{float(py):.0f} matches expected {ex:.0f},{ey:.0f}")


def wait_ready(case: Case, probe: bool, t0: float) -> bool:
    """Probe archive: wait for the probe's MENU line (main menu up and settled).
    Real archive: wait until smods has loaded and the loading screen is gone;
    the button does not need the menu, and check_menu.py checks that the real
    archive reaches it."""
    while time.monotonic() - t0 < BUDGET_S:
        case.wait(250)
        st = case.page.evaluate(cm.STATE_JS)
        if st["crash"]:
            return case.check(False, "game crashed while loading: " + st["crash"][0])
        ready = any(l.startswith("FSPROBE MENU") for l in case.log) if probe else st["loaded"]
        if ready:
            return case.check(True, f"game ready after {time.monotonic() - t0:.1f} s")
    return case.check(False, "game never reached the menu")


def api_case(case: Case, probe: bool):
    page = case.page
    g = case.geom()
    case.check(g["state"] and g["state"]["mode"] == "api", f"mode is api ({g['state']})")
    case.check(g["button"]["shown"] and g["button"]["title"] == "Full screen", f"button shown: {g['button']}")
    case.check(not g["strip"]["shown"] and g["scrollable"] <= 0, "no scroll strip, page does not scroll")
    case.check(g["dpr"] == CAP, f"devicePixelRatio reads {g['dpr']} (real {DPR})")
    case.fills(g, "before")
    presses = len(case.probe("press")) + len(case.probe("touch"))
    page.mouse.click(g["button"]["x"], g["button"]["y"])
    case.until(lambda: (lambda g: g["fsElement"] == "HTML" and g["button"]["title"] == "Exit full screen"
                        and abs(g["canvas"]["cssH"] - g["innerH"]) <= 1)(case.geom()))
    case.frames()
    g = case.geom()
    case.check(g["fsElement"] == "HTML", f"document.fullscreenElement is {g['fsElement']}")
    case.check(g["button"]["title"] == "Exit full screen", f"button now '{g['button']['title']}'")
    case.fills(g, "in full screen")
    case.shot("fullscreen")
    if probe:
        case.check(len(case.probe("press")) + len(case.probe("touch")) == presses,
                   "the click on the button did not reach LÖVE")
        # Headless Chromium cannot resize a full screen window, so change the
        # viewport through device metrics emulation instead.
        before = len(case.probe("resize"))
        case.page.context.new_cdp_session(page).send("Emulation.setDeviceMetricsOverride", {
            "width": 780, "height": 360, "deviceScaleFactor": DPR, "mobile": False})
        case.until(lambda: any(r[:2] == ["780", "360"] for r in case.probe("resize")[before:]))
        case.frames()
        g = case.geom()
        rs = case.probe("resize")[before:]
        case.check(bool(rs) and rs[-1][:2] == ["780", "360"] and rs[-1][4:6] == ["1560", "720"],
                   f"LÖVE resize event after the viewport change: {rs[-1:] or 'none'}")
        case.fills(g, "after resize in full screen")
        case.input_reaches_love(g["innerW"] * 0.5, g["innerH"] * 0.6, touch=False)
    page.mouse.click(case.geom()["button"]["x"], case.geom()["button"]["y"])
    case.until(lambda: (lambda g: g["fsElement"] is None and g["button"]["title"] == "Full screen"
                        and abs(g["canvas"]["cssH"] - g["innerH"]) <= 1)(case.geom()))
    case.frames()
    g = case.geom()
    case.check(g["fsElement"] is None, f"second click leaves full screen (fullscreenElement {g['fsElement']})")
    case.check(g["button"]["title"] == "Full screen", f"button back to '{g['button']['title']}'")
    case.fills(g, "after leaving full screen")


def swipe(case: Case, cdp, x: float, y: float, dy: float):
    cdp.send("Input.synthesizeScrollGesture", {"x": int(x), "y": int(y), "yDistance": int(dy),
                                               "gestureSourceType": "touch", "speed": 600})
    # The gesture has ended when the call returns; wait until the page stops scrolling.
    last = [None, 0]

    def still():
        y_now = case.page.evaluate("() => window.scrollY")
        last[1] = last[1] + 1 if y_now == last[0] else 0
        last[0] = y_now
        return last[1] >= 3
    case.until(still, 3)


def scroll_case(case: Case, cdp, kiwix: bool):
    page = case.page
    g = case.geom()
    case.check(g["state"] and g["state"]["mode"] == "scroll", f"mode is scroll ({g['state']})")
    case.check(g["button"]["shown"], "button shown")
    case.check(g["strip"]["shown"] and abs(g["strip"]["h"] - STRIP_H) < 1, f"strip shown: {g['strip']}")
    case.check(g["scrollable"] == STRIP_H, f"page scrolls by {g['scrollable']} px (want {STRIP_H})")
    c = g["canvas"]
    case.check(abs(c["top"] - STRIP_H) <= 1 and abs(c["cssH"] - g["innerH"]) <= 1,
               f"game sits below the strip at top {c['top']:.0f}, height {c['cssH']:.0f}")
    case.shot("strip")
    # A swipe on the game must not scroll the page.
    swipe(case, cdp, g["innerW"] / 2, g["innerH"] * 0.7, -200)
    case.check(case.geom()["scrollY"] == 0, f"swipe on the game: scrollY {case.geom()['scrollY']} (want 0)")
    # A swipe on the strip scrolls the page past the strip.
    swipe(case, cdp, g["strip"]["x"], g["strip"]["y"], -200)
    g = case.geom()
    case.check(g["scrollY"] >= STRIP_H - 1, f"swipe on the strip: scrollY {g['scrollY']} (want {STRIP_H})")
    case.fills(g, "after the swipe")
    case.check(g["button"]["title"] == "Exit full screen", f"button now '{g['button']['title']}'")
    if kiwix:
        case.check(g["kiwix"] and g["kiwix"][0] == "down", f"Kiwix onscroll sent {g['kiwix']} (want 'down')")
    case.shot("scrolled")
    # Bars collapsing make the window taller: the game follows, and LÖVE resizes.
    before = len(case.probe("resize"))
    page.set_viewport_size({"width": VIEW["width"], "height": VIEW["height"] + 40})
    want = [str(VIEW["width"]), str(VIEW["height"] + 40)]
    case.until(lambda: any(r[:2] == want for r in case.probe("resize")[before:]))
    case.frames()
    g = case.geom()
    rs = case.probe("resize")[before:]
    case.check(bool(rs) and rs[-1][:2] == want, f"LÖVE resize event after the window grew: {rs[-1:] or 'none'}")
    case.check(g["scrollY"] >= STRIP_H - 1, f"still scrolled to the game (scrollY {g['scrollY']})")
    case.fills(g, "after the window grew")
    case.input_reaches_love(g["innerW"] * 0.5, g["innerH"] * 0.6, touch=True)
    case.input_reaches_love(g["innerW"] * 0.2, g["innerH"] * 0.3, touch=False)
    # The button scrolls back up (and tells Kiwix to show its bars), then down again.
    presses = len(case.probe("press")) + len(case.probe("touch"))
    page.touchscreen.tap(g["button"]["x"], g["button"]["y"])
    case.until(lambda: (lambda g: g["scrollY"] == 0 and g["strip"]["shown"])(case.geom()), 3)
    case.frames()
    g = case.geom()
    case.check(g["scrollY"] == 0 and g["strip"]["shown"], f"button tap scrolls back to the strip (scrollY {g['scrollY']})")
    case.check(len(case.probe("press")) + len(case.probe("touch")) == presses, "the tap on the button did not reach LÖVE")
    page.touchscreen.tap(g["button"]["x"], g["button"]["y"])
    case.until(lambda: case.geom()["scrollY"] >= STRIP_H - 1, 3)
    case.frames()
    g = case.geom()
    case.check(g["scrollY"] >= STRIP_H - 1, f"second button tap scrolls to the game (scrollY {g['scrollY']})")
    if kiwix:
        case.check(g["kiwix"][-1] == "down" and "up" in g["kiwix"][1:],
                   f"Kiwix messages {g['kiwix']} (want 'up' then 'down' after the taps)")
    else:
        case.notes.append(f"hint after button tap: {g['hint']}")


def latest_rects(case: Case, state: str, w: int, h: int, since: int, timeout_s: float = 12):
    """Wait for the probe's rect list for STATE at game size WxH, printed after log index SINCE,
    once the probe reports it (still for 10 frames, or 60 frames at that size). Returns
    (gw, gh, [(kind, name, x, y, w, h)]) in LÖVE units, or None."""
    def find():
        # The probe prints a rects line once the layout at a size is still.
        # Use the newest rects line for this state, if it is for this size.
        last = None
        for l in case.log[since:]:
            if l.startswith(f"FSPROBE rects {state} "):
                last = l.split(" ", 5)
        if last and len(last) >= 5 and last[3] == str(w) and last[4] == str(h):
            return last[5] if len(last) > 5 else ""
        return None
    case.until(find, timeout_s)
    seen = find()
    if seen is None:
        return None
    items = []
    for it in filter(None, seen.split(";")):
        kind, name, xywh = it.split(":", 2)
        x, y, rw, rh = (float(v) for v in xywh.split(","))
        items.append((kind, name, x, y, rw, rh))
    return w, h, items


def overlaps(a, b) -> bool:
    ax, ay, aw, ah = a
    bx, by, bw, bh = b
    return ax < bx + bw and bx < ax + aw and ay < by + bh and by < ay + ah


def check_layout(case: Case, state: str, view: tuple, tag: str, since: int):
    """The button (plus TAP_MARGIN) must not overlap any card, card area, or
    clickable game button the probe reports, at the current viewport."""
    case.frames(2)  # let the shell's resize handler lay out the canvas
    g = case.geom()
    c = g["canvas"]
    r = latest_rects(case, state, round(c["cssW"]), round(c["cssH"]), since)
    if not case.check(r is not None, f"{tag}: probe rects for game size {c['cssW']:.0f}x{c['cssH']:.0f}"):
        return
    gw, gh, items = r
    sx, sy = c["cssW"] / gw, c["cssH"] / gh
    b = g["button"]
    if not b["shown"]:
        case.check(False, f"{tag}: button shown")
        return
    m = TAP_MARGIN
    brect = (b["left"] - m, b["top"] - m, b["w"] + 2 * m, b["h"] + 2 * m)
    hits, boxes = [], []
    for kind, name, x, y, w, h in items:
        css = (c["left"] + x * sx, c["top"] + y * sy, w * sx, h * sy)
        hit = overlaps(brect, css)
        if hit:
            hits.append(f"{kind} {name} at {css[0]:.0f},{css[1]:.0f} {css[2]:.0f}x{css[3]:.0f}")
        boxes.append({"x": css[0], "y": css[1], "w": css[2], "h": css[3],
                      "c": "#f00" if hit else {"area": "#0f0", "card": "#0ff", "button": "#ff0", "tag": "#f80"}[kind]})
    boxes.append({"x": brect[0], "y": brect[1], "w": brect[2], "h": brect[3], "c": "#f0f"})
    case.layout[tag] = {"view": [round(g["innerW"]), round(g["innerH"])], "button": brect,
                        "rects": [[b2["x"], b2["y"], b2["w"], b2["h"], i[0], i[1]] for b2, i in zip(boxes, items)]}
    kinds = {k: sum(1 for i in items if i[0] == k) for k in ("area", "card", "button", "tag")}
    case.check(not hits, f"{tag}: button {b['left']:.0f},{b['top']:.0f} {b['w']:.0f}x{b['h']:.0f} (+{m} px) "
               f"clear of {kinds} {hits or ''}")
    case.page.evaluate(OVERLAY_JS, boxes)
    case.shot(f"{tag}-boxes")
    case.page.evaluate(OVERLAY_JS, None)
    case.shot(tag)


def layout_case(case: Case, cdp):
    """Walk the probe's layout driver through menu, blind select, a round with
    jokers and consumables held, round end, shop, and an open Mega Arcana pack.
    At each state and iPhone/iPad size, check the button against game UI."""
    page = case.page
    since = 0
    for state in LAYOUT_STATES:
        t_end = time.monotonic() + 120
        while not any(l == f"FSPROBE LAYOUT {state}" for l in case.log[since:]):
            if time.monotonic() > t_end or any(l.startswith("FSPROBE ERROR") for l in case.log):
                case.check(False, f"layout driver reached '{state}' "
                           f"({[l for l in case.log if l.startswith('FSPROBE ERROR')][:1]})")
                return
            case.wait(100)
        since = next(i for i in range(since, len(case.log)) if case.log[i] == f"FSPROBE LAYOUT {state}")
        for w, h in LAYOUT_VIEWS:
            page.set_viewport_size({"width": w, "height": h})
            check_layout(case, state, (w, h), f"{state}-{w}x{h}", since)
        if state in ("round", "shop", "pack"):
            for w, h, side, bottom in NOTCH_VIEWS:
                page.set_viewport_size({"width": w, "height": h})
                cdp.send("Emulation.setSafeAreaInsetsOverride",
                         {"insets": {"left": side, "right": side, "top": 0, "bottom": bottom}})
                check_layout(case, state, (w, h), f"{state}-notch{side}-{w}x{h}", since)
            cdp.send("Emulation.setSafeAreaInsetsOverride", {"insets": {"left": 0, "right": 0, "top": 0, "bottom": 0}})
        page.set_viewport_size(VIEW)
        if state == LAYOUT_STATES[-1]:
            # The same check in scroll mode: make the API refuse, tap the button
            # (the page falls back to the strip), then swipe to the game.
            page.evaluate("() => { window.__fsRefuse = true; }")
            g = case.geom()
            page.touchscreen.tap(g["button"]["x"], g["button"]["y"])
            case.until(lambda: (lambda g: g["state"]["mode"] == "scroll" and g["strip"]["shown"])(case.geom()))
            case.frames()
            g = case.geom()
            case.check(g["state"]["mode"] == "scroll" and g["strip"]["shown"],
                       f"a refused request switches to scroll mode ({g['state']}, hint {g['hint']!r})")
            b, st = g["button"], g["strip"]
            case.check(b["top"] >= st["y"] - st["h"] / 2 and b["top"] + b["h"] <= st["y"] + st["h"] / 2,
                       f"before the swipe the button sits on the strip, not on the game "
                       f"(button y {b['top']:.0f}-{b['top'] + b['h']:.0f}, strip height {st['h']:.0f})")
            case.shot(f"{state}-scroll-strip")
            swipe(case, cdp, g["strip"]["x"], g["strip"]["y"], -200)
            g = case.geom()
            case.check(g["scrollY"] >= STRIP_H - 1, f"swipe on the strip: scrollY {g['scrollY']}")
            for w, h in LAYOUT_VIEWS[:2]:
                page.set_viewport_size({"width": w, "height": h})
                check_layout(case, state, (w, h), f"{state}-scroll-{w}x{h}", since)
            page.set_viewport_size(VIEW)
        page.keyboard.press("F8")
    case.until(lambda: any(l.startswith("FSPROBE LAYOUT-END pack") for l in case.log), 5)
    case.check(any(l.startswith("FSPROBE LAYOUT-END pack advanced") for l in case.log)
               or any(l == "FSPROBE LAYOUT done" for l in case.log), "layout driver finished")


def run_case(browser, name: str, url: str, init: list[str], probe: bool, shots: Path) -> dict:
    ctx = browser.new_context(viewport=VIEW, device_scale_factor=DPR, has_touch=True)
    for js in init:
        ctx.add_init_script(js)
    page = ctx.new_page()
    log, errors, dialogs = [], [], []
    page.on("console", lambda m: log.append(m.text.replace("\t", " ")))
    page.on("pageerror", lambda e: errors.append(str(e)[:300]))
    page.on("dialog", lambda d: (dialogs.append(d.message), d.dismiss()))
    case = Case(name, page, log, shots)
    t0 = time.monotonic()
    page.goto(url)
    try:
        if wait_ready(case, probe, t0):
            if name == "probe-layout":
                layout_case(case, ctx.new_cdp_session(page))
            elif "scroll" in name or "kiwix" in name:
                scroll_case(case, ctx.new_cdp_session(page), kiwix="kiwix" in name)
            else:
                api_case(case, probe)
            case.frames(10)  # a crash right after the last step still shows
    except Exception as e:  # report and go on to the next case
        case.check(False, f"exception: {type(e).__name__}: {e}")
    st = page.evaluate(cm.STATE_JS)
    case.check(not st["crash"], f"no crash screen {st['crash'] or ''}")
    case.check(not errors, f"no page errors {errors or ''}")
    case.check(not dialogs, f"no dialogs {dialogs or ''}")
    probe_errors = [l for l in log if l.startswith("FSPROBE ERROR")]
    case.check(not probe_errors, f"no probe errors {probe_errors or ''}")
    warn = [l for l in log if "fullscreen refused" in l]
    ctx.close()
    return {"ok": not case.fails, "fails": case.fails, "notes": case.notes, "warnings": warn, "layout": case.layout,
            "seconds": round(time.monotonic() - t0, 1),
            "probe": [l for l in log if l.startswith("FSPROBE")][-20:]}


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--zim", type=Path, default=ROOT / "dist/Balatro-modded.zim")
    ap.add_argument("--love", type=Path, help="baked .love for the probe archive (default: run build_love.py)")
    ap.add_argument("--port", type=int, default=8812, help="kiwix-serve port; the probe uses PORT+1")
    ap.add_argument("--shots", type=Path, help="keep PNG screenshots in this folder")
    ap.add_argument("--json", type=Path, help="write all results to this file")
    # probe-scroll is left out by default: probe-kiwix runs the same steps and
    # checks, plus the Kiwix messages (the shell differs only in a hint that
    # needs navigator.standalone === false, which Chromium never reports).
    ap.add_argument("--cases", default="real-api,probe-api,probe-kiwix,probe-layout")
    ap.add_argument("--real-delays", action="store_true",
                    help="build the probe archive without tests/fast_start.lua (keep the splash and menu waits)")
    a = ap.parse_args()

    if not a.zim.is_file():
        sys.exit(f"check_fullscreen: {a.zim} not found")
    kiwix = zimtools.get("kiwix-serve", allow_fetch=False)
    if kiwix is None:
        sys.exit("check_fullscreen: kiwix-serve not found. Run: python3 tests/zim/zimtools.py fetch")
    wanted = a.cases.split(",")
    stage = Path(tempfile.mkdtemp(prefix="zim-fs-"))
    shots = a.shots or stage
    shots.mkdir(parents=True, exist_ok=True)
    procs, results = [], {}
    try:
        cases = []
        if "real-api" in wanted:
            p, real_url = cm.start_kiwix(kiwix, a.zim.resolve(), a.port)
            procs.append(p)
            cases.append(("real-api", real_url, [], False))
        if any(c.startswith("probe-") for c in wanted):
            (stage / "fs_probe.lua").write_text(PROBE_LUA)
            love = a.love
            if love is None:
                love = stage / "Balatro-modded.love"
                cm.sh([sys.executable, "build_love.py", "--out", love])
            web = stage / "web-probe"
            fast = not a.real_delays
            fast_lua = ["--extra-lua", ROOT / "tests/fast_start.lua"] if fast else []
            cm.sh([sys.executable, "web/build_pwa.py", "--love", love, "--out", web, *fast_lua,
                   "--extra-lua", stage / "fs_probe.lua",
                   "--append-main", ("require('fast_start') " if fast else "") + "require('fs_probe')"])
            zim = stage / "probe.zim"
            cm.sh(cm.UV_PY + ["web/build_zim.py", "--web", web, "--out", zim])
            p, probe_url = cm.start_kiwix(kiwix, zim, a.port + 1)
            procs.append(p)
            inits = {"probe-api": [], "probe-scroll": [NO_API_JS], "probe-kiwix": [NO_API_JS, KIWIX_JS],
                     "probe-layout": [LAYOUT_ARG_JS, REFUSE_JS]}
            cases += [(n, probe_url, inits[n], True) for n in inits if n in wanted]
        with sync_playwright() as pw:
            browser = pw.chromium.launch(headless=True, args=cm.CHROME_ARGS)
            try:
                for name, url, init, is_probe in cases:
                    print(f"\n== {name}: {url}", flush=True)
                    r = results[name] = run_case(browser, name, url, init, is_probe, shots)
                    print(f"   {'PASS' if r['ok'] else 'FAIL'} {name} ({r['seconds']} s)", flush=True)
                    if not r["ok"]:
                        print("   last probe lines:\n     " + "\n     ".join(r["probe"]), flush=True)
            finally:
                browser.close()
    finally:
        for p in procs:
            p.terminate()
            p.wait(5)
        shutil.rmtree(stage, ignore_errors=True)
    if a.json:
        a.json.write_text(json.dumps(results, indent=1))
    failed = [n for n, r in results.items() if not r["ok"]]
    if failed or not results:
        sys.exit(f"\nFULLSCREEN CHECK FAIL: {', '.join(failed) or 'no runs'}")
    print(f"\nFULLSCREEN CHECK PASS ({len(results)} cases: {', '.join(results)})", flush=True)


if __name__ == "__main__":
    main()
