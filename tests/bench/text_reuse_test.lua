-- In-game check of perf_shims' text drawable reuse. Build it with the selftest
-- (which plays into a round) and watch for the TEXTREUSE marker:
--   python3 web/build_pwa.py --out DIR --extra-lua tests/selftest.lua \
--     --extra-lua tests/bench/text_reuse_test.lua \
--     --append-main "require('selftest') require('text_reuse_test')"
--   uv run --with playwright==1.64.0 python tests/bench/selftest_web.py DIR --marker TEXTREUSE
-- Once a hand is dealt it waits 60 frames, then compares every text node of
-- every live UIBox (G.I.UIBOX) with a fresh love.graphics.newText(font,
-- {G.C.WHITE, text}): same font, width and height. It also needs
-- the reuse to have happened (G.HUD_blind recalculates each frame).

local getTime = love.timer.getTime
local function out(...) print("TEXTREUSE", ...) end

local function walk(node, f)
	if type(node) ~= "table" then return end
	f(node)
	for _, c in pairs(node.children or {}) do walk(c, f) end
end

local function check()
	local S = package.loaded["lovely_bake.perf_shims"]
	local stats = S and S.text_reuse
	if type(stats) ~= "table" or stats.disabled then return false, "text reuse not installed" end
	local n, bad, first = 0, 0, nil
	for _, box in ipairs(G.I and G.I.UIBOX or {}) do
		walk(box.UIRoot, function(e)
			local cfg = e.config
			local d = cfg and cfg.text_drawable
			if e.UIT == G.UIT.T and d and cfg.text and cfg.lang then
				local font = (cfg.font or cfg.lang.font).FONT
				local fresh = love.graphics.newText(font, { G.C.WHITE, cfg.text })
				n = n + 1
				local same = d:getFont() == font and d:getWidth() == fresh:getWidth() and d:getHeight() == fresh:getHeight()
				if not same then
					bad = bad + 1
					first = first or string.format("'%s': font same %s, %sx%s vs fresh %sx%s", tostring(cfg.text), tostring(d:getFont() == font), d:getWidth(), d:getHeight(),
						fresh:getWidth(), fresh:getHeight())
				end
				fresh:release()
			end
		end)
	end
	out(string.format("checked %d text nodes, %d differ; reused %d, made %d", n, bad, stats.reused, stats.made))
	if bad > 0 then return false, first end
	if n == 0 then return false, "no text nodes found" end
	if stats.reused == 0 then return false, "no reuse happened" end
	return true
end

local state, frames, t0 = "wait", 0, getTime()
local inner_run = love.run
love.run = function(...)
	local frame = inner_run(...)
	if type(frame) ~= "function" then return frame end
	return function()
		local a, b = frame()
		if a == nil and state ~= "done" and G and G.STATES then
			if state == "wait" and G.STATE == G.STATES.SELECTING_HAND and G.hand and #G.hand.cards >= 5 and G.HUD_blind then
				state, frames = "count", 0
			elseif state == "count" then
				frames = frames + 1
				if frames >= 60 then
					state = "done"
					local ok, res, why = pcall(check)
					if not ok then out("FAIL error " .. tostring(res))
					elseif res then out("PASS")
					else out("FAIL " .. tostring(why)) end
				end
			elseif getTime() - t0 > 240 then
				state = "done"
				out("FAIL timeout waiting for a round")
			end
		end
		return a, b
	end
end
out("hooked")
