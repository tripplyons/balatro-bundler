-- luajit tests/bench/render_shims_check.lua
-- Unit and equivalence tests for web/runtime/render_shims.lua covering:
--   - R1: Game:draw ScreenShader direct-to-screen (0/1/2/3 shaders), AA_CANVAS
--         fallback, CRT send_vars table reuse, SMODS.reset_stencil_stack skip
--   - R2a/b/c: lazy shader unbind & flush ordering, push("all")/pop resync,
--              Shader:send uniform dedup & invalidation, flame skip, dissolve
--              default-shader fast path, dissolve trimmed sends
--   - R3: DynaText & UIElement love.graphics.print equivalence, font restore,
--         perf_shims text_reuse compatibility, custom Text drawable fallback,
--         JokerDisplayDynaText
--   - R4: Node:draw_boundingrect (with under_overlay) & SMODS.resolve_ui_shaders

local fails = 0
local checks = 0
local function check(what, a, b)
	checks = checks + 1
	if a ~= b then
		fails = fails + 1
		print("FAIL " .. what .. ": got " .. tostring(a) .. ", expected " .. tostring(b))
	end
end

local function check_near(what, a, b, eps)
	checks = checks + 1
	eps = eps or 1e-9
	if type(a) ~= "number" or type(b) ~= "number" or math.abs(a - b) > eps then
		fails = fails + 1
		print("FAIL " .. what .. ": got " .. tostring(a) .. ", expected " .. tostring(b))
	end
end

local function fmt_color(c)
	if type(c) ~= "table" then return tostring(c) end
	return string.format("%.3f,%.3f,%.3f,%.3f", c[1] or 0, c[2] or 0, c[3] or 0, c[4] or 1)
end

-- Helper: load a fresh instance of render_shims.lua with jit hidden.
local function load_fresh_render_shims()
	rawset(_G, "__LOVELY_BAKE_RENDER_SHIMS", nil)
	package.loaded["lovely_bake.render_shims"] = nil
	local J = jit
	jit = nil
	local M = dofile("web/runtime/render_shims.lua")
	jit = J
	return M
end

-- Helper: build a mock love.graphics environment with full call logging.
local function make_mock_lg()
	local log = {}
	local state = {
		shader = nil,
		canvas = nil,
		font = "DEFAULT_FONT_20",
		color = { 1, 1, 1, 1 },
		tx = 0, ty = 0, sx = 1, sy = 1, rot = 0,
		stencil_test = nil,
		stack = {},
		raw_shader_switches = 0,
		raw_canvas_switches = 0,
		raw_clears = 0,
		raw_draws = 0,
		raw_prints = 0,
		raw_stencils = 0,
		raw_newtexts = 0,
	}

	local function push_log(op, detail)
		log[#log + 1] = detail and (op .. ":" .. detail) or op
	end

	local lg = {}
	function lg.setShader(sh)
		state.raw_shader_switches = state.raw_shader_switches + 1
		state.shader = sh
		push_log("setShader", sh and sh.name or "nil")
	end
	function lg.getShader()
		return state.shader
	end
	function lg.setCanvas(c)
		state.raw_canvas_switches = state.raw_canvas_switches + 1
		local target = (type(c) == "table" and c[1] and not c.is_canvas) and c[1] or c
		state.canvas = target
		push_log("setCanvas", target and target.name or "screen")
	end
	function lg.getCanvas()
		return state.canvas
	end
	function lg.clear(...)
		state.raw_clears = state.raw_clears + 1
		push_log("clear", state.canvas and state.canvas.name or "screen")
	end
	function lg.setColor(r, g, b, a)
		if type(r) == "table" then
			state.color = { r[1], r[2], r[3], r[4] or 1 }
		else
			state.color = { r, g, b, a or 1 }
		end
	end
	function lg.getFont()
		return state.font
	end
	function lg.setFont(f)
		state.font = f
	end
	function lg.getWidth() return 844 end
	function lg.getHeight() return 390 end
	function lg.push(kind)
		state.stack[#state.stack + 1] = {
			kind = kind,
			shader = state.shader,
			canvas = state.canvas,
			font = state.font,
			tx = state.tx, ty = state.ty, sx = state.sx, sy = state.sy, rot = state.rot,
		}
		push_log("push", kind or "transform")
	end
	function lg.pop()
		local top = table.remove(state.stack)
		if top then
			state.tx, state.ty, state.sx, state.sy, state.rot = top.tx, top.ty, top.sx, top.sy, top.rot
			if top.kind == "all" then
				state.shader = top.shader
				state.canvas = top.canvas
				state.font = top.font
			end
		end
		push_log("pop")
	end
	function lg.translate(x, y) state.tx = state.tx + (x or 0); state.ty = state.ty + (y or 0) end
	function lg.scale(x, y) state.sx = state.sx * (x or 1); state.sy = state.sy * (y or x or 1) end
	function lg.rotate(r) state.rot = state.rot + (r or 0) end
	function lg.draw(obj, ...)
		state.raw_draws = state.raw_draws + 1
		local name = type(obj) == "table" and (obj.name or obj.text or "tbl") or tostring(obj)
		push_log("draw", name .. "@sh=" .. (state.shader and state.shader.name or "nil")
			.. "@cv=" .. (state.canvas and state.canvas.name or "screen")
			.. "@col=" .. fmt_color(state.color))
	end
	function lg.print(txt, x, y, r, sx, sy, ox, oy)
		state.raw_prints = state.raw_prints + 1
		local s = type(txt) == "table" and table.concat((function()
			local out = {}
			for i = 2, #txt, 2 do out[#out + 1] = tostring(txt[i]) end
			return out
		end)()) or tostring(txt)
		push_log("print", string.format("%s@f=%s@sh=%s@col=%s@%.3f,%.3f,%.3f,%.3f,%.3f,%.3f,%.3f",
			s, tostring(state.font), state.shader and state.shader.name or "nil", fmt_color(state.color),
			x or 0, y or 0, r or 0, sx or 1, sy or 1, ox or 0, oy or 0))
	end
	for _, fn in ipairs({
		"printf", "rectangle", "polygon", "circle", "ellipse", "arc",
		"line", "points", "present", "drawInstanced", "drawLayer", "captureScreenshot",
	}) do
		lg[fn] = function()
			push_log(fn, "sh=" .. (state.shader and state.shader.name or "nil"))
		end
	end
	function lg.stencil(fn)
		state.raw_stencils = state.raw_stencils + 1
		push_log("stencil", "sh=" .. (state.shader and state.shader.name or "nil"))
		if fn then fn() end
	end
	function lg.setStencilTest(cmp, val)
		state.stencil_test = cmp and (cmp .. ":" .. tostring(val)) or nil
		push_log("setStencilTest", state.stencil_test or "off")
	end
	function lg.reset()
		state.shader = nil
		state.canvas = nil
		push_log("reset")
	end
	function lg.newText(font, content)
		state.raw_newtexts = state.raw_newtexts + 1
		local o = { font = font, is_text = true }
		function o:getFont() return self.font end
		function o:set(v)
			if type(v) == "table" then self.text = tostring(v[2]) else self.text = tostring(v) end
		end
		if content ~= nil then o:set(content) end
		return o
	end
	return lg, state, log
end

-- ============================================================================
-- 1. Guard test: skips under LuaJIT, loads when jit is nil, wraps love.load
-- ============================================================================
do
	rawset(_G, "__LOVELY_BAKE_RENDER_SHIMS", nil)
	package.loaded["lovely_bake.render_shims"] = nil
	local skipped = dofile("web/runtime/render_shims.lua")
	check("guard: returns nil under LuaJIT", skipped, nil)
	check("guard: flag not set under LuaJIT", rawget(_G, "__LOVELY_BAKE_RENDER_SHIMS"), nil)

	local lg = make_mock_lg()
	local load_ran = false
	love = { graphics = lg, load = function(arg) load_ran = true; return "loaded", arg end }
	local M = load_fresh_render_shims()
	check("guard: loads when jit is nil", type(M), "table")
	check("guard: package.loaded populated", package.loaded["lovely_bake.render_shims"], M)
	local r1, r2 = love.load("ok")
	check("love.load: runs original and preserves returns", load_ran and r1 == "loaded" and r2 == "ok", true)
	check("love.load: installs lazy_shader post-load", M.installed.lazy_shader, true)
	love = nil
end

-- ============================================================================
-- 2. R2c: Lazy shader unbind, flush ordering, push("all")/pop, reset
-- ============================================================================
do
	local lg, st, log = make_mock_lg()
	love = { graphics = lg }
	local M = load_fresh_render_shims()
	assert(M.install_lazy_shader(lg))

	local shA = { name = "dissolve" }
	local shB = { name = "foil" }

	-- Back-to-back dissolve -> nil -> dissolve elides unbind and rebind!
	lg.setShader(shA)
	lg.draw({ name = "card1" })
	lg.setShader()
	lg.setShader(shA)
	lg.draw({ name = "card2" })
	check("lazy shader: dissolve->nil->dissolve = 1 raw switch", st.raw_shader_switches, 1)
	check("lazy shader: elided_switches == 1", M.stats.elided_switches, 1)

	-- Redundant bind of already-active shader
	lg.setShader(shA)
	check("lazy shader: redundant bind = 0 raw switches", st.raw_shader_switches, 1)
	check("lazy shader: redundant_binds == 1", M.stats.redundant_binds, 1)

	-- Dissolve -> nil -> foil binds foil directly (no intervening raw nil)
	local sw_before = st.raw_shader_switches
	lg.setShader()
	lg.setShader(shB)
	check("lazy shader: nil->shB = 1 raw switch", st.raw_shader_switches - sw_before, 1)
	check("lazy shader: raw shader is shB", st.shader, shB)

	-- Every flushing call flushes pending unbind BEFORE executing!
	local flush_calls = {
		"draw", "print", "printf", "rectangle", "polygon", "circle",
		"ellipse", "arc", "line", "points", "setCanvas", "clear",
		"present", "stencil", "getShader", "drawInstanced", "drawLayer",
		"captureScreenshot",
	}
	for _, fn in ipairs(flush_calls) do
		lg.setShader(shA)
		lg.setShader()
		local n0 = #log
		if fn == "getShader" then
			local got = lg.getShader()
			check("lazy flush getShader returns nil", got, nil)
		elseif fn == "draw" then
			lg.draw({ name = "img" })
		elseif fn == "print" then
			lg.print("hi", 0, 0)
		else
			lg[fn]()
		end
		check("lazy flush " .. fn .. " unbound first", log[n0 + 1], "setShader:nil")
		check("lazy flush " .. fn .. " raw shader nil", st.shader, nil)
	end

	-- Plain push() does NOT flush pending unbind; push("all") DOES flush!
	lg.setShader(shA)
	lg.setShader()
	local n_plain = #log
	lg.push()
	check("lazy shader: plain push() does not flush", log[n_plain + 1], "push:transform")
	check("lazy shader: still bound to shA after plain push", st.shader, shA)
	lg.pop()

	local n_all = #log
	lg.push("all")
	check("lazy shader: push('all') flushes before push", log[n_all + 1], "setShader:nil")
	check("lazy shader: push('all') follows flush", log[n_all + 2], "push:all")
	lg.pop()

	-- push("all") with active shader A -> setShader(B) -> pop() resyncs bound_shader to A!
	lg.setShader(shA)
	lg.push("all")
	lg.setShader(shB)
	check("push('all'): inside bound to shB", st.shader, shB)
	lg.pop()
	check("push('all'): pop restored raw shA", st.shader, shA)
	local sw_after_pop = st.raw_shader_switches
	lg.setShader(shA)
	check("push('all'): resynced so setShader(shA) is redundant", st.raw_shader_switches, sw_after_pop)
	lg.setShader(shB)
	check("push('all'): setShader(shB) switches cleanly", st.raw_shader_switches, sw_after_pop + 1)

	-- reset() clears pending unbind and bound state
	lg.setShader(shA)
	lg.setShader()
	lg.reset()
	local b, l, p = M.shader_state()
	check("reset: clears bound/logical/pending", b == nil and l == nil and p == false, true)
	love = nil
end

-- ============================================================================
-- 3. R2c: Shader:send uniform deduplication & invalidation
-- ============================================================================
do
	local raw_sends = {}
	local shader_mt = {}
	shader_mt.__index = shader_mt
	function shader_mt:send(name, ...)
		raw_sends[#raw_sends + 1] = { sh = self.name, name = name, n = select("#", ...), v = (...) }
	end
	function shader_mt:sendColor(name, ...)
		raw_sends[#raw_sends + 1] = { sh = self.name, name = name, color = true }
	end

	local sh1 = setmetatable({ name = "dissolve" }, shader_mt)
	local sh2 = setmetatable({ name = "CRT" }, shader_mt)
	local stub = setmetatable({ name = "stub" }, shader_mt)
	SMODS = { shader_stub = stub }

	local M = load_fresh_render_shims()
	assert(M.install_uniform_dedup(shader_mt))

	-- Scalars & booleans
	sh1:send("hovering", 1)
	sh1:send("hovering", 1)
	sh1:send("hovering", 0)
	sh1:send("shadow", false)
	sh1:send("shadow", false)
	sh1:send("shadow", true)
	check("uniform dedup: scalars & bools sent 4 of 6", #raw_sends, 4)
	check("uniform dedup: deduped count == 2", M.stats.send_deduped, 2)

	-- Separate shader has independent cache
	sh2:send("hovering", 0)
	check("uniform dedup: sh2 independent cache", #raw_sends, 5)

	-- Mutable reused 2-element table (e.g. cursor_pos / CRT mouse_screen_pos)
	local pos = { 100, 200 }
	sh1:send("mouse_screen_pos", pos)
	sh1:send("mouse_screen_pos", pos)
	check("uniform dedup: same vec2 deduped", #raw_sends, 6)
	pos[1] = 150 -- mutated in place!
	sh1:send("mouse_screen_pos", pos)
	check("uniform dedup: mutated-in-place vec2 MUST send", #raw_sends, 7)
	sh1:send("mouse_screen_pos", { 150, 200 }) -- new table, same contents
	check("uniform dedup: equal new vec2 deduped", #raw_sends, 7)

	-- 4-element color table
	sh1:send("burn_colour_1", { 0, 0, 0, 0 })
	sh1:send("burn_colour_1", { 0, 0, 0, 0 })
	sh1:send("burn_colour_1", { 1, 0, 0, 1 })
	check("uniform dedup: vec4 dedup & change", #raw_sends, 9)

	-- sendColor invalidates cache for that uniform name
	sh1:sendColor("burn_colour_1", { 1, 0, 0, 1 })
	sh1:send("burn_colour_1", { 1, 0, 0, 1 })
	check("uniform dedup: sendColor invalidates prior cache", #raw_sends, 11)

	-- NaN never hits cache
	local nan = 0 / 0
	sh1:send("time", nan)
	sh1:send("time", nan)
	check("uniform dedup: NaN never deduped", #raw_sends, 13)

	-- Nested matrix, multi-arg, and userdata-like/string bypass & invalidate
	sh1:send("mat", { { 1, 0 }, { 0, 1 } })
	sh1:send("mat", { { 1, 0 }, { 0, 1 } })
	sh1:send("arr", 1, 2)
	sh1:send("arr", 1, 2)
	sh1:send("tex", "userdata_proxy")
	sh1:send("tex", "userdata_proxy")
	check("uniform dedup: matrix/multi-arg/other bypass cache", #raw_sends, 19)

	-- SMODS.shader_stub skipped
	stub:send("hovering", 1)
	check("uniform dedup: shader_stub skipped", #raw_sends, 19)

	SMODS = nil
end

-- ============================================================================
-- 4. R2a/b/c: Sprite:draw_shader fast paths (flame, dissolve default, trimmed)
-- ============================================================================
do
	local lg, st, log = make_mock_lg()
	love = { graphics = lg }

	local send_log = {}
	local shader_mt = {}
	shader_mt.__index = shader_mt
	function shader_mt:send(name, val)
		send_log[#send_log + 1] = self.name .. ":" .. name
	end

	local sh_dissolve = setmetatable({ name = "dissolve" }, shader_mt)
	local sh_flame = setmetatable({ name = "flame" }, shader_mt)
	local sh_foil = setmetatable({ name = "foil" }, shader_mt)

	G = {
		SETTINGS = { reduced_motion = false },
		CANV_SCALE = 1,
		TILESCALE = 2,
		TILESIZE = 20,
		BRUTE_OVERLAY = nil,
		DEBUG = false,
		C = { WHITE = { 1, 1, 1, 1 }, CLEAR = { 0, 0, 0, 0 } },
		CONTROLLER = { cursor_position = { x = 50, y = 60 } },
		SHADERS = { dissolve = sh_dissolve, flame = sh_flame, foil = sh_foil },
	}
	SMODS = { Shader = { obj_table = {} }, Shaders = {} }

	function prep_draw() lg.push() end
	function add_to_drawhash() end

	local pos_calls, dims_calls = 0, 0
	Sprite = {}
	Sprite.__index = Sprite
	function Sprite:get_pos_pixel() pos_calls = pos_calls + 1; return { 0, 0, 71, 95 } end
	function Sprite:get_image_dims() dims_calls = dims_calls + 1; return { 710, 475 } end
	function Sprite:draw_self(overlay)
		lg.setColor(overlay or G.BRUTE_OVERLAY or G.C.WHITE)
		lg.draw({ name = self.name or "sprite" })
	end
	function Sprite:draw_from(other_obj)
		lg.setColor(G.BRUTE_OVERLAY or G.C.WHITE)
		lg.draw({ name = (self.name or "sprite") .. "_from" })
	end
	-- Verbatim structure of engine/sprite.lua:74-140
	function Sprite:draw_shader(_shader, _shadow_height, _send, _no_tilt, other_obj, ms, mr, mx, my, custom_shader, tilt_shadow)
		if G.SETTINGS.reduced_motion then _no_tilt = true end
		local _draw_major = self.role.draw_major or self
		if _shadow_height then
			self.VT.y = self.VT.y - _draw_major.shadow_parrallax.y * _shadow_height
			self.VT.x = self.VT.x - _draw_major.shadow_parrallax.x * _shadow_height
			self.VT.scale = self.VT.scale * (1 - 0.2 * _shadow_height)
		end
		if custom_shader then
			if _send then
				for _, v in ipairs(_send) do
					G.SHADERS[_shader]:send(v.name, v.val or (v.func and v.func()) or v.ref_table[v.ref_value])
				end
			end
		else
			self.ARGS.prep_shader = self.ARGS.prep_shader or {}
			self.ARGS.prep_shader.cursor_pos = self.ARGS.prep_shader.cursor_pos or {}
			self.ARGS.prep_shader.cursor_pos[1] = _draw_major.tilt_var and _draw_major.tilt_var.mx * G.CANV_SCALE or G.CONTROLLER.cursor_position.x * G.CANV_SCALE
			self.ARGS.prep_shader.cursor_pos[2] = _draw_major.tilt_var and _draw_major.tilt_var.my * G.CANV_SCALE or G.CONTROLLER.cursor_position.y * G.CANV_SCALE
			local sh = G.SHADERS[_shader or "dissolve"]
			sh:send("mouse_screen_pos", self.ARGS.prep_shader.cursor_pos)
			sh:send("screen_scale", G.TILESCALE * G.TILESIZE * (_draw_major.mouse_damping or 1) * G.CANV_SCALE)
			sh:send("hovering", ((_shadow_height and not tilt_shadow) or _no_tilt) and 0 or (_draw_major.hover_tilt or 0) * (tilt_shadow or 1))
			sh:send("dissolve", math.abs(_draw_major.dissolve or 0))
			sh:send("time", 123.33412 * (_draw_major.ID / 1.14212 or 12.5123152) % 3000)
			sh:send("texture_details", self:get_pos_pixel())
			sh:send("image_details", self:get_image_dims())
			sh:send("burn_colour_1", _draw_major.dissolve_colours and _draw_major.dissolve_colours[1] or G.C.CLEAR)
			sh:send("burn_colour_2", _draw_major.dissolve_colours and _draw_major.dissolve_colours[2] or G.C.CLEAR)
			sh:send("shadow", not not _shadow_height)
		end
		lg.setShader(G.SHADERS[_shader or "dissolve"])
		if other_obj then self:draw_from(other_obj, ms, mr, mx, my) else self:draw_self() end
		lg.setShader()
		if _shadow_height then
			self.VT.y = self.VT.y + _draw_major.shadow_parrallax.y * _shadow_height
			self.VT.x = self.VT.x + _draw_major.shadow_parrallax.x * _shadow_height
			self.VT.scale = self.VT.scale / (1 - 0.2 * _shadow_height)
		end
	end

	AnimatedSprite = setmetatable({}, { __index = Sprite })
	AnimatedSprite.__index = AnimatedSprite
	function AnimatedSprite:draw_self()
		-- Original ignores overlay; render_shims updates it to accept overlay.
		if not self.states.visible then return end
		prep_draw(self, 1)
		lg.scale(1, 1)
		lg.setColor(G.C.WHITE)
		lg.draw(self.atlas.image, self.sprite)
		lg.pop()
	end

	local M = load_fresh_render_shims()
	assert(M.install_lazy_shader(lg))
	assert(M.install_uniform_dedup(shader_mt))
	assert(M.install_sprite_draw_shader())

	local function make_sprite(opts)
		opts = opts or {}
		return setmetatable({
			name = opts.name or "card",
			ID = opts.ID or 42,
			role = { draw_major = opts.major },
			ARGS = {},
			VT = { x = 10, y = 20, w = 2, h = 3, scale = 1 },
			T = { w = 2, h = 3 },
			scale = { x = 71, y = 95 },
			states = { visible = true },
			atlas = { image = { name = "atlas" }, px = 71, py = 95 },
			sprite = "quad",
			shadow_parrallax = { x = 1, y = -2 },
			hover_tilt = opts.hover_tilt or 0,
			dissolve = opts.dissolve or 0,
		}, opts.cls or Sprite)
	end

	-- R2b: flame skipped when amount < 0.1, drawn when >= 0.1
	local flame_sp = make_sprite({ name = "flame_chips" })
	local flame_arg = { timer = 1, real_intensity = 0.0 }
	local flame_send = {
		{ name = "time", ref_table = flame_arg, ref_value = "timer" },
		{ name = "amount", ref_table = flame_arg, ref_value = "real_intensity" },
	}
	flame_sp:draw_shader("flame", nil, flame_send, nil, nil, nil, nil, nil, nil, true)
	flame_arg.real_intensity = 0.099
	flame_sp:draw_shader("flame", nil, flame_send, nil, nil, nil, nil, nil, nil, true)
	check("R2b: flame < 0.1 skipped (0 draws)", st.raw_draws, 0)
	check("R2b: flame_skipped == 2", M.stats.flame_skipped, 2)
	flame_arg.real_intensity = 0.1
	flame_sp:draw_shader("flame", nil, flame_send, nil, nil, nil, nil, nil, nil, true)
	check("R2b: flame == 0.1 draws normally", st.raw_draws, 1)

	-- R2a: dissolve shadow & non-shadow with hovering <= 0, dissolve < 0.001
	local sp = make_sprite({ name = "c1", hover_tilt = 0, dissolve = 0 })
	local sw0 = st.raw_shader_switches
	local sends0 = #send_log
	sp:draw_shader("dissolve", 0.1)
	check("R2a shadow: drawn with default shader & shadow color",
		log[#log], "draw:c1@sh=nil@cv=screen@col=0.000,0.000,0.000,0.300")
	check_near("R2a shadow: VT.x restored", sp.VT.x, 10)
	check_near("R2a shadow: VT.y restored", sp.VT.y, 20)
	check_near("R2a shadow: VT.scale restored", sp.VT.scale, 1)
	sp:draw_shader("dissolve")
	check("R2a non-shadow: drawn with default shader & white",
		log[#log], "draw:c1@sh=nil@cv=screen@col=1.000,1.000,1.000,1.000")
	check("R2a: 0 dissolve sends used", #send_log - sends0, 0)
	check("R2a: only 1 raw switch (flush unbind from flame)", st.raw_shader_switches - sw0, 1)

	-- R2a: AnimatedSprite shadow gets shadow overlay color (not white!)
	local anim = make_sprite({ name = "blind_anim", cls = AnimatedSprite })
	anim:draw_shader("dissolve", 0.1)
	check("R2a AnimatedSprite shadow: uses shadow color",
		log[#log - 1], "draw:atlas@sh=nil@cv=screen@col=0.000,0.000,0.000,0.300")

	-- R2a: custom draw_self subclass with shadow does NOT take overlay fast path
	local custom_sp = make_sprite({ name = "custom_sub" })
	custom_sp.draw_self = function(self) lg.setColor(G.C.WHITE); lg.draw({ name = "custom_sub" }) end
	custom_sp:draw_shader("dissolve", 0.1)
	check("R2a custom draw_self shadow: uses dissolve shader",
		log[#log], "draw:custom_sub@sh=dissolve@cv=screen@col=1.000,1.000,1.000,1.000")

	-- R2a: G.BRUTE_OVERLAY disables default-shader fast path
	G.BRUTE_OVERLAY = { 0.5, 0.5, 0.5, 1 }
	sp:draw_shader("dissolve")
	check("R2a BRUTE_OVERLAY: uses dissolve shader",
		log[#log], "draw:c1@sh=dissolve@cv=screen@col=0.500,0.500,0.500,1.000")
	G.BRUTE_OVERLAY = nil

	-- R2c: hovering > 0, dissolve < 0.001 sends only 5 uniforms (skips pos_pixel/image_dims)
	-- and dedups across center+front of same card with 0 switches between them!
	M.invalidate_uniform_cache()
	send_log = {}
	pos_calls, dims_calls = 0, 0
	local card_major = { hover_tilt = 1, dissolve = 0, ID = 7, shadow_parrallax = { x = 1, y = -2 }, tilt_var = { mx = 12, my = 34 } }
	local center = make_sprite({ name = "center", major = card_major })
	local front = make_sprite({ name = "front", major = card_major })
	lg.setShader()
	lg.clear() -- ensure clean unbound state before counting
	local sw_pair = st.raw_shader_switches
	center:draw_shader("dissolve")
	front:draw_shader("dissolve")
	check("R2c trimmed: 1 raw shader bind for center+front pair", st.raw_shader_switches - sw_pair, 1)
	check("R2c trimmed: 0 get_pos_pixel calls", pos_calls, 0)
	check("R2c trimmed: 0 get_image_dims calls", dims_calls, 0)
	check("R2c trimmed: only 5 unique sends for center+front (0 on front)", #send_log, 5)

	-- Dissolve >= 0.001 uses full raw_draw_shader (all 10 uniforms including get_pos_pixel)
	card_major.dissolve = 0.5
	center:draw_shader("dissolve")
	check("R2c dissolve>=0.001: calls get_pos_pixel", pos_calls, 1)
	check("R2c dissolve>=0.001: calls get_image_dims", dims_calls, 1)

	-- reduced_motion = true forces _no_tilt -> hovering = 0 -> default-shader fast path!
	card_major.dissolve = 0
	G.SETTINGS.reduced_motion = true
	center:draw_shader("dissolve")
	check("R2a reduced_motion: takes default-shader fast path",
		log[#log], "draw:center@sh=nil@cv=screen@col=1.000,1.000,1.000,1.000")

	-- other_obj non-shadow takes default-shader fast path; other_obj shadow falls back to dissolve shader
	local other = make_sprite({ name = "other" })
	sp:draw_shader("dissolve", nil, nil, nil, other)
	check("R2a other_obj non-shadow: takes default-shader fast path",
		log[#log], "draw:c1_from@sh=nil@cv=screen@col=1.000,1.000,1.000,1.000")
	sp:draw_shader("dissolve", 0.1, nil, nil, other)
	check("R2a other_obj shadow: falls back to dissolve shader",
		log[#log], "draw:c1_from@sh=dissolve@cv=screen@col=1.000,1.000,1.000,1.000")

	G, SMODS, Sprite, AnimatedSprite, love, prep_draw, add_to_drawhash = nil, nil, nil, nil, nil, nil, nil
end

-- ============================================================================
-- 5. R1: Game:draw ScreenShader direct-to-screen (0/1/2/3 shaders) + CRT + stencil
-- ============================================================================
do
	local lg, st, log = make_mock_lg()
	love = { graphics = lg }

	local send_log = {}
	local shader_mt = {}
	shader_mt.__index = shader_mt
	function shader_mt:send(name, ...)
		send_log[#send_log + 1] = self.name .. ":" .. name
	end

	local sh_crt = setmetatable({ name = "CRT" }, shader_mt)
	local sh_s2 = setmetatable({ name = "S2" }, shader_mt)
	local sh_s3 = setmetatable({ name = "S3" }, shader_mt)

	local main_canvas = { name = "CANVAS", is_canvas = true, getPixelHeight = function() return 780 end }
	local canv_a = { name = "SHADER_A", is_canvas = true }
	local canv_b = { name = "SHADER_B", is_canvas = true }
	local aa_canvas = { name = "AA_CANVAS", is_canvas = true }

	local picker_draws = 0
	JokerDisplay = { draw_colour_picker = function() picker_draws = picker_draws + 1 end }

	G = {
		AA_CANVAS = nil,
		CANVAS = main_canvas,
		SHADER_CANVAS_A = canv_a,
		SHADER_CANVAS_B = canv_b,
		CANV_SCALE = 1,
		TILESCALE = 2,
		TILESIZE = 20,
		C = { WHITE = { 1, 1, 1, 1 } },
		SETTINGS = { GRAPHICS = { crt = 70, bloom = 1 } },
		TIMERS = { REAL = 10 },
		ARGS = {},
		CURSOR = { T = { x = 1, y = 2 } },
		CONTROLLER = { cursor_position = { x = 100, y = 200 } },
		SHADERS = { CRT = sh_crt, S2 = sh_s2, S3 = sh_s3 },
	}

	local crt_apply = true
	SMODS = {
		stencil_stack = {},
		stencil_canvas = { name = "STENCIL" },
		create_canvas = function() return { name = "NEW_CANV", is_canvas = true } end,
		ScreenShader = { obj_buffer = { "CRT" } },
		ScreenShaders = {
			CRT = {
				key = "CRT",
				shader = "CRT",
				should_apply = function() return crt_apply end,
				send_vars = function()
					local crt = G.SETTINGS.GRAPHICS.crt * 0.3
					return {
						distortion_fac = { 1.0 + 0.07 * crt / 100, 1.0 + 0.1 * crt / 100 },
						scale_fac = { 1.0 - 0.008 * crt / 100, 1.0 - 0.008 * crt / 100 },
						feather_fac = 0.01,
						bloom_fac = G.SETTINGS.GRAPHICS.bloom - 1,
						time = 400 + G.TIMERS.REAL,
						crt_intensity = 0.16 * crt / 100,
						glitch_intensity = 0,
						scanlines = G.CANVAS:getPixelHeight() * 0.75 / G.CANV_SCALE,
						mouse_screen_pos = G.video_control and { lg.getWidth() / 2, lg.getHeight() / 2 } or { G.ARGS.eased_cursor_pos.sx, G.ARGS.eased_cursor_pos.sy },
						screen_scale = G.TILESCALE * G.TILESIZE,
						hovering = 1,
					}
				end,
				draw = function(self, shader, canvas)
					lg.setShader(shader)
					lg.draw(canvas, 0, 0)
				end,
			},
			S2 = {
				key = "S2",
				shader = "S2",
				send_vars = function() return { strength = 0.5 } end,
				draw = function(self, shader, canvas)
					lg.setShader(shader)
					lg.draw(canvas, 0, 0)
				end,
			},
			S3 = {
				key = "S3",
				shader = "S3",
				draw = function(self, shader, canvas)
					lg.setShader(shader)
					lg.draw(canvas, 0, 0)
				end,
			},
		},
	}

	function SMODS.reset_stencil_stack()
		for k in pairs(SMODS.stencil_stack) do SMODS.stencil_stack[k] = nil end
		lg.setStencilTest()
		lg.stencil(function() end)
	end
	function SMODS.push_to_stencil_stack(fn)
		local old = #SMODS.stencil_stack
		local nxt = old + 1
		if old == 0 then SMODS.reset_stencil_stack() end
		SMODS.stencil_stack[nxt] = fn
		lg.stencil(function() fn(false) end, "increment", 1, true)
		lg.setStencilTest("equal", nxt)
	end
	function SMODS.pop_from_stencil_stack()
		local old = #SMODS.stencil_stack
		local nxt = old - 1
		local fn = SMODS.stencil_stack[old]
		if not fn then return end
		SMODS.stencil_stack[old] = nil
		if nxt == 0 then
			SMODS.reset_stencil_stack()
		else
			lg.stencil(function() fn(true) end, "decrement", 1, true)
			lg.setStencilTest("equal", nxt)
		end
	end

	-- Replica of game.lua:2886-3165 + SMODS & JokerDisplay Game:draw wrappers
	Game = {}
	function Game:draw()
		lg.setCanvas({ self.CANVAS, depthstencil = SMODS.stencil_canvas })
		lg.push()
		lg.setShader()
		lg.clear(0, 0, 0, 1)
		lg.draw({ name = "scene" })
		lg.pop()

		lg.setCanvas(G.AA_CANVAS)
		lg.push()
		lg.setColor(G.C.WHITE)
		if not G.recording_mode or G.video_control then
			G.ARGS.eased_cursor_pos = G.ARGS.eased_cursor_pos or {
				x = G.CURSOR.T.x, y = G.CURSOR.T.y,
				sx = G.CONTROLLER.cursor_position.x, sy = G.CONTROLLER.cursor_position.y,
			}
			G.screenwipe_amt = G.screenwipe_amt and (0.95 * G.screenwipe_amt) or 1
		end
		lg.draw(self.CANVAS, 0, 0)
		lg.pop()

		lg.setCanvas()
		lg.setShader()

		local last_canvas = self.CANVAS
		for _, key in ipairs(SMODS.ScreenShader.obj_buffer) do
			local shader = SMODS.ScreenShaders[key]
			if (shader.should_apply and shader:should_apply()) or (not shader.should_apply) then
				local shader_object = G.SHADERS[shader.shader]
				local current_canvas = (last_canvas == G.SHADER_CANVAS_A) and G.SHADER_CANVAS_B or G.SHADER_CANVAS_A
				if shader.send_vars then
					local vars = shader:send_vars()
					for k, v in pairs(vars) do
						shader_object:send(k, unpack((type(v) == "table" and v.array) and v.array or { v }))
					end
				end
				lg.setCanvas(current_canvas)
				shader:draw(shader_object, last_canvas)
				last_canvas = current_canvas
			end
		end
		lg.setCanvas()
		lg.setShader()
		if last_canvas then
			lg.clear({ 0, 0, 0, 1 })
			lg.draw(last_canvas, 0, 0)
		end
		if G.AA_CANVAS then
			lg.push()
			lg.draw(G.AA_CANVAS, 0, 0)
			lg.pop()
		end
	end
	local base_draw = Game.draw
	function Game:draw(...)
		SMODS.reset_stencil_stack()
		return base_draw(self, ...)
	end
	local smods_draw = Game.draw
	function Game:draw(...)
		smods_draw(self, ...)
		JokerDisplay.draw_colour_picker()
	end

	-- Snapshot reference CRT send_vars before shim
	G.ARGS.eased_cursor_pos = { x = 1, y = 2, sx = 100, sy = 200 }
	local ref_crt_vars = SMODS.ScreenShaders.CRT:send_vars()
	G.ARGS.eased_cursor_pos = nil

	local M = load_fresh_render_shims()
	assert(M.install_lazy_shader(lg))
	assert(M.install_uniform_dedup(shader_mt))
	assert(M.install_game_draw())

	-- Case 1: 1 active ScreenShader (CRT) -> 2 canvas switches, 1 fullscreen pass!
	local cv0, dr0, st0 = st.raw_canvas_switches, st.raw_draws, st.raw_stencils
	Game.draw(G)
	check("R1 1-shader: 2 canvas switches (was 4)", st.raw_canvas_switches - cv0, 2)
	check("R1 1-shader: 2 draws total (1 scene + 1 CRT pass, was 4)", st.raw_draws - dr0, 2)
	check("R1 1-shader: CRT drew CANVAS directly to screen",
		log[#log], "draw:CANVAS@sh=CRT@cv=screen@col=1.000,1.000,1.000,1.000")
	check("R1 1-shader: eased_cursor_pos initialized", G.ARGS.eased_cursor_pos.sx, 100)
	check("R1 1-shader: JokerDisplay picker still ran", picker_draws, 1)
	check("R1 1-shader: initial stencil reset ran once", st.raw_stencils - st0, 1)
	check("R1 1-shader: CRT sent 11 uniforms on frame 1", #send_log, 11)

	-- Frame 2 with CRT: stencil reset skipped, CRT send_vars table reused, only 'time' sent!
	G.TIMERS.REAL = 11
	local v1 = SMODS.ScreenShaders.CRT:send_vars()
	check("R1 CRT table reuse: same distortion_fac", v1.distortion_fac[1], ref_crt_vars.distortion_fac[1])
	check("R1 CRT table reuse: same distortion_fac[2]", v1.distortion_fac[2], ref_crt_vars.distortion_fac[2])
	check("R1 CRT table reuse: same scale_fac", v1.scale_fac[1], ref_crt_vars.scale_fac[1])
	check("R1 CRT table reuse: same crt_intensity", v1.crt_intensity, ref_crt_vars.crt_intensity)
	check("R1 CRT table reuse: same scanlines", v1.scanlines, ref_crt_vars.scanlines)
	check("R1 CRT table reuse: same mouse_screen_pos", v1.mouse_screen_pos[1], ref_crt_vars.mouse_screen_pos[1])
	local v2 = SMODS.ScreenShaders.CRT:send_vars()
	check("R1 CRT table reuse: returns identical table instance", v1, v2)
	check("R1 CRT table reuse: reuses nested dist table", v1.distortion_fac, v2.distortion_fac)

	send_log = {}
	st0 = st.raw_stencils
	Game.draw(G)
	check("R1 frame 2: stencil reset skipped", st.raw_stencils - st0, 0)
	check("R1 frame 2: stencil_skipped == 1", M.stats.stencil_skipped, 1)
	check("R1 frame 2: only CRT 'time' uniform sent (10 deduped!)", #send_log, 1)
	check("R1 frame 2: sent uniform is CRT:time", send_log[1], "CRT:time")

	-- Stencil push + pop MUST still run reset_stencil_stack when popping to 0!
	st0 = st.raw_stencils
	SMODS.push_to_stencil_stack(function() end)
	check("R1 stencil: push enabled stencil test", st.stencil_test, "equal:1")
	SMODS.pop_from_stencil_stack()
	check("R1 stencil: pop cleared stencil test to off", st.stencil_test, nil)
	check("R1 stencil: push + pop ran 2 stencil calls (no skipped pop reset)", st.raw_stencils - st0, 2)
	-- Next frame after clean pop skips reset again!
	st0 = st.raw_stencils
	Game.draw(G)
	check("R1 stencil: next frame after clean pop skips reset", st.raw_stencils - st0, 0)

	-- Case 2: 0 active ScreenShaders -> 2 canvas switches, 1 fullscreen blit of CANVAS to screen
	crt_apply = false
	cv0, dr0 = st.raw_canvas_switches, st.raw_draws
	Game.draw(G)
	check("R1 0-shaders: 2 canvas switches", st.raw_canvas_switches - cv0, 2)
	check("R1 0-shaders: 2 draws total (1 scene + 1 screen blit)", st.raw_draws - dr0, 2)
	check("R1 0-shaders: CANVAS drawn with default shader to screen",
		log[#log], "draw:CANVAS@sh=nil@cv=screen@col=1.000,1.000,1.000,1.000")

	-- Case 3: 2 active ScreenShaders (CRT -> A, S2 -> screen): 3 canvas switches, 2 shader passes
	crt_apply = true
	SMODS.ScreenShader.obj_buffer = { "CRT", "S2" }
	cv0, dr0 = st.raw_canvas_switches, st.raw_draws
	local log_i = #log
	Game.draw(G)
	check("R1 2-shaders: 3 canvas switches (CANVAS, A, screen)", st.raw_canvas_switches - cv0, 3)
	check("R1 2-shaders: 3 draws total (scene + CRT->A + S2->screen)", st.raw_draws - dr0, 3)
	-- Verify exact pass targets: CRT drew CANVAS onto SHADER_A, S2 drew SHADER_A onto screen
	local found_p1, found_p2 = false, false
	for i = log_i + 1, #log do
		if log[i] == "draw:CANVAS@sh=CRT@cv=SHADER_A@col=1.000,1.000,1.000,1.000" then found_p1 = true end
		if log[i] == "draw:SHADER_A@sh=S2@cv=screen@col=1.000,1.000,1.000,1.000" then found_p2 = true end
	end
	check("R1 2-shaders: pass 1 CRT CANVAS -> SHADER_A", found_p1, true)
	check("R1 2-shaders: pass 2 S2 SHADER_A -> screen", found_p2, true)

	-- Case 4: 3 active ScreenShaders (CRT -> A, S2 -> B, S3 -> screen): ping-pong A/B
	SMODS.ScreenShader.obj_buffer = { "CRT", "S2", "S3" }
	cv0, dr0 = st.raw_canvas_switches, st.raw_draws
	log_i = #log
	Game.draw(G)
	check("R1 3-shaders: 4 canvas switches (CANVAS, A, B, screen)", st.raw_canvas_switches - cv0, 4)
	check("R1 3-shaders: 4 draws total (scene + 3 passes)", st.raw_draws - dr0, 4)
	local p1, p2, p3 = false, false, false
	for i = log_i + 1, #log do
		if log[i] == "draw:CANVAS@sh=CRT@cv=SHADER_A@col=1.000,1.000,1.000,1.000" then p1 = true end
		if log[i] == "draw:SHADER_A@sh=S2@cv=SHADER_B@col=1.000,1.000,1.000,1.000" then p2 = true end
		if log[i] == "draw:SHADER_B@sh=S3@cv=screen@col=1.000,1.000,1.000,1.000" then p3 = true end
	end
	check("R1 3-shaders: pass 1 -> A, pass 2 -> B, pass 3 -> screen", p1 and p2 and p3, true)

	-- Case 5: G.AA_CANVAS ~= nil leaves original path untouched
	G.AA_CANVAS = aa_canvas
	SMODS.ScreenShader.obj_buffer = { "CRT" }
	local dir0 = M.stats.game_draw_direct
	Game.draw(G)
	check("R1 AA_CANVAS: does not use direct pass", M.stats.game_draw_direct, dir0)

	G, SMODS, Game, JokerDisplay, love = nil, nil, nil, nil, nil
end

-- ============================================================================
-- 6. R3: DynaText & UIElement print equivalence, font restore, custom Text fallback
-- ============================================================================
do
	local lg, st, log = make_mock_lg()
	love = { graphics = lg }

	local FONT_MAIN = {
		FONT = "FONT_BALATRO_50",
		FONTSCALE = 0.2,
		squish = 1,
		TEXT_OFFSET = { x = 2, y = -3 },
		TEXT_HEIGHT_SCALE = 0.8,
	}
	-- Mock getWidth/getHeight on FONT string? Use table font object!
	local love_font_obj = {
		name = "FONT_BALATRO_50",
		getWidth = function(_, s) return #s * 10 end,
		getHeight = function() return 20 end,
	}
	FONT_MAIN.FONT = love_font_obj

	G = {
		TILESIZE = 20,
		TILESCALE = 2,
		LANG = { font = FONT_MAIN },
		SETTINGS = { GRAPHICS = { shadows = "On" } },
		C = { WHITE = { 1, 1, 1, 1 }, UI = { TEXT_INACTIVE = { 0.4, 0.4, 0.4, 1 } } },
		UIT = { T = 1, B = 2 },
		DEBUG = false,
		under_overlay = false,
		TIMERS = { REAL = 5 },
		CONTROLLER = { is_cursor_down = false },
	}
	SMODS = {
		DynaTextEffects = {},
		resolve_ui_shaders = function(node, sh) return { sh and { shader = sh } or false } end,
	}
	utf8 = {
		chars = function(s)
			local i = 0
			return function()
				i = i + 1
				if i <= #s then return i, s:sub(i, i) end
			end
		end,
	}
	function format_ui_value(v) return tostring(v) end
	function prep_draw() lg.push() end
	function add_to_drawhash() end

	-- Capture normalized draw stream so love.graphics.draw(Text) and love.graphics.print(str)
	-- can be compared bit-for-bit on (text, font, color, x, y, r, sx, sy, ox, oy)!
	local captured = {}
	local orig_draw = lg.draw
	local orig_print = lg.print
	lg.draw = function(obj, x, y, r, sx, sy, ox, oy)
		if type(obj) == "table" and obj.is_text then
			captured[#captured + 1] = string.format("T:%s|f=%s|col=%s|%.4f,%.4f,%.4f,%.4f,%.4f,%.4f,%.4f|tx=%.4f",
				tostring(obj.text), tostring(obj.font.name), fmt_color(st.color),
				x or 0, y or 0, r or 0, sx or 1, sy or 1, ox or 0, oy or 0, st.tx)
		end
		return orig_draw(obj, x, y, r, sx, sy, ox, oy)
	end
	lg.print = function(txt, x, y, r, sx, sy, ox, oy)
		captured[#captured + 1] = string.format("T:%s|f=%s|col=%s|%.4f,%.4f,%.4f,%.4f,%.4f,%.4f,%.4f|tx=%.4f",
			tostring(txt), tostring(type(st.font) == "table" and st.font.name or st.font), fmt_color(st.color),
			x or 0, y or 0, r or 0, sx or 1, sy or 1, ox or 0, oy or 0, st.tx)
		return orig_print(txt, x, y, r, sx, sy, ox, oy)
	end

	-- 6A: DynaText verbatim update_text + draw (matching engine/text.lua)
	DynaText = {}
	DynaText.__index = DynaText
	function DynaText:draw_boundingrect() self.under_overlay = G.under_overlay end
	function DynaText:update_text(first_pass)
		self.config.W, self.config.H = 0, 0
		self.font_buffer = self.font
		for k, v in ipairs(self.config.string) do
			self.strings[k] = self.strings[k] or {}
			self.strings[k].font = self.font_buffer
			if self.strings[k].string ~= v or first_pass then
				self.strings[k].string = v
				self.strings[k].letters = {}
				local cur = 1
				for _, c in utf8.chars(v) do
					local let_tab = { letter = lg.newText(self.font.FONT, c), char = c, scale = 1 }
					self.strings[k].letters[cur] = let_tab
					local tx = self.font.FONT:getWidth(c) * self.scale * G.TILESCALE * self.font.FONTSCALE
					local ty = self.font.FONT:getHeight(c) * self.scale * G.TILESCALE * self.font.FONTSCALE * self.font.TEXT_HEIGHT_SCALE
					let_tab.offset = { x = 0, y = 0 }
					let_tab.dims = { x = tx / (self.font.FONTSCALE * G.TILESCALE), y = ty / (self.font.FONTSCALE * G.TILESCALE) }
					let_tab.pop_in = 1
					cur = cur + 1
				end
				self.strings[k].W = 2
				self.strings[k].H = 1
				self.strings[k].W_offset = 0.25
				self.strings[k].H_offset = 0.1
			end
		end
		if self.font_buffer then self.font = self.font_buffer; self.font_buffer = nil end
	end
	function DynaText:draw()
		self.font_buffer = self.font
		self.font = self.strings[self.focused_string].font or self.font_buffer or G.LANG.font
		self.text_offset = {
			x = self.font.TEXT_OFFSET.x * self.scale + (self.config.x_offset or 0),
			y = self.font.TEXT_OFFSET.y * self.scale + (self.config.y_offset or 0),
		}
		local letters = self.strings[self.focused_string].letters
		if self.shadow then
			prep_draw(self, 1)
			lg.translate(self.strings[self.focused_string].W_offset + self.text_offset.x * self.font.FONTSCALE / G.TILESIZE,
				self.strings[self.focused_string].H_offset + self.text_offset.y * self.font.FONTSCALE / G.TILESIZE)
			lg.setColor(0, 0, 0, 0.3 * self.colours[1][4])
			for k = 1, #letters do
				local letter = letters[k]
				local real_pop_in = self.config.min_cycle_time == 0 and 1 or letter.pop_in
				if letter.char ~= " " then -- reference excludes invisible space for equivalence check
					lg.draw(
						letter.letter,
						0.5 * (letter.dims.x - letter.offset.x) * self.font.FONTSCALE / G.TILESIZE - self.shadow_parrallax.x * self.scale / G.TILESIZE,
						0.5 * letter.dims.y * self.font.FONTSCALE / G.TILESIZE - self.shadow_parrallax.y * self.scale / G.TILESIZE,
						letter.r or 0,
						real_pop_in * self.scale * self.font.FONTSCALE / G.TILESIZE,
						real_pop_in * self.scale * self.font.FONTSCALE / G.TILESIZE,
						0.5 * letter.dims.x / self.scale,
						0.5 * letter.dims.y / self.scale
					)
				end
				lg.translate(letter.dims.x * self.font.FONTSCALE / G.TILESIZE, 0)
			end
			lg.pop()
		end
		prep_draw(self, 1)
		lg.translate(self.strings[self.focused_string].W_offset + self.text_offset.x * self.font.FONTSCALE / G.TILESIZE,
			self.strings[self.focused_string].H_offset + self.text_offset.y * self.font.FONTSCALE / G.TILESIZE)
		self.ARGS.draw_shadow_norm = self.ARGS.draw_shadow_norm or {}
		local sn = self.ARGS.draw_shadow_norm
		local len = math.sqrt(self.shadow_parrallax.y ^ 2 + self.shadow_parrallax.x ^ 2)
		sn.x = self.shadow_parrallax.x / len * self.font.FONTSCALE / G.TILESIZE
		sn.y = self.shadow_parrallax.y / len * self.font.FONTSCALE / G.TILESIZE
		for k = 1, #letters do
			local letter = letters[k]
			local real_pop_in = self.config.min_cycle_time == 0 and 1 or letter.pop_in
			lg.setColor(letter.prefix or letter.suffix or letter.colour or self.colours[k % #self.colours + 1])
			if letter.char ~= " " then
				lg.draw(
					letter.letter,
					0.5 * (letter.dims.x - letter.offset.x) * self.font.FONTSCALE / G.TILESIZE + sn.x,
					0.5 * (letter.dims.y - letter.offset.y) * self.font.FONTSCALE / G.TILESIZE + sn.y,
					letter.r or 0,
					real_pop_in * letter.scale * self.scale * self.font.FONTSCALE / G.TILESIZE,
					real_pop_in * letter.scale * self.scale * self.font.FONTSCALE / G.TILESIZE,
					0.5 * letter.dims.x / self.scale,
					0.5 * letter.dims.y / self.scale
				)
			end
			lg.translate(letter.dims.x * self.font.FONTSCALE / G.TILESIZE, 0)
		end
		lg.pop()
		self:draw_boundingrect()
		if self.font_buffer then self.font = self.font_buffer; self.font_buffer = nil end
	end

	-- 6B: UIElement verbatim update_text + draw_self (matching engine/ui.lua)
	UIElement = {}
	UIElement.__index = UIElement
	function UIElement:draw_boundingrect() self.under_overlay = G.under_overlay end
	function UIElement:update_text()
		if self.config and self.config.text and not self.config.text_drawable then
			self.config.lang = self.config.lang or G.LANG
			self.config.text_drawable = lg.newText((self.config.font or self.config.lang.font).FONT, { G.C.WHITE, self.config.text })
		end
		if self.config.ref_table and self.config.ref_table[self.config.ref_value] ~= self.config.prev_value then
			self.config.text = tostring(self.config.ref_table[self.config.ref_value])
			self.config.text_drawable:set(self.config.text)
			self.config.prev_value = self.config.ref_table[self.config.ref_value]
		end
	end
	function UIElement:draw_self()
		if not self.states.visible then return end
		local button_active = true
		if self.config.button_UIE and not self.config.button_UIE.config.button then button_active = false end
		if self.UIT == G.UIT.T and self.config.scale and self.config.colour[4] > 0.01 then
			self.ARGS.text_parallax = self.ARGS.text_parallax or {}
			local f = self.config.font or self.config.lang.font
			self.ARGS.text_parallax.sx = -self.shadow_parrallax.x * 0.5 / (self.config.scale * f.FONTSCALE)
			self.ARGS.text_parallax.sy = -self.shadow_parrallax.y * 0.5 / (self.config.scale * f.FONTSCALE)
			if (self.config.button_UIE and button_active) or (not self.config.button_UIE and self.config.shadow and G.SETTINGS.GRAPHICS.shadows == "On") then
				prep_draw(self, 0.97)
				if self.config.vert then lg.translate(0, self.VT.h); lg.rotate(-math.pi / 2) end
				if (self.config.shadow or (self.config.button_UIE and button_active)) and G.SETTINGS.GRAPHICS.shadows == "On" then
					lg.setColor(0, 0, 0, 0.3 * self.config.colour[4])
					lg.draw(
						self.config.text_drawable,
						(f.TEXT_OFFSET.x + (self.config.vert and -self.ARGS.text_parallax.sy or self.ARGS.text_parallax.sx)) * self.config.scale * f.FONTSCALE / G.TILESIZE,
						(f.TEXT_OFFSET.y + (self.config.vert and self.ARGS.text_parallax.sx or self.ARGS.text_parallax.sy)) * self.config.scale * f.FONTSCALE / G.TILESIZE,
						0,
						self.config.scale * f.squish * f.FONTSCALE / G.TILESIZE,
						self.config.scale * f.FONTSCALE / G.TILESIZE
					)
				end
				lg.pop()
			end
			prep_draw(self, 1)
			if self.config.vert then lg.translate(0, self.VT.h); lg.rotate(-math.pi / 2) end
			lg.setColor(button_active and self.config.colour or G.C.UI.TEXT_INACTIVE)
			lg.draw(
				self.config.text_drawable,
				f.TEXT_OFFSET.x * self.config.scale * f.FONTSCALE / G.TILESIZE,
				f.TEXT_OFFSET.y * self.config.scale * f.FONTSCALE / G.TILESIZE,
				0,
				self.config.scale * f.squish * f.FONTSCALE / G.TILESIZE,
				self.config.scale * f.FONTSCALE / G.TILESIZE
			)
			lg.pop()
		end
		self:draw_boundingrect()
	end

	local function make_dyna()
		return setmetatable({
			config = { string = { "A B!" }, min_cycle_time = 0 },
			strings = {},
			focused_string = 1,
			font = FONT_MAIN,
			scale = 0.5,
			shadow = true,
			colours = { { 1, 0.8, 0.2, 1 }, { 0.2, 0.6, 1, 1 } },
			shadow_parrallax = { x = 0.3, y = -0.4 },
			ARGS = {},
			states = { visible = true },
			children = {},
		}, DynaText)
	end

	local function make_uie(text, extra)
		local cfg = {
			text = text,
			scale = 0.45,
			colour = { 1, 1, 1, 1 },
			shadow = true,
		}
		for k, v in pairs(extra or {}) do cfg[k] = v end
		return setmetatable({
			UIT = G.UIT.T,
			config = cfg,
			ARGS = {},
			VT = { w = 3, h = 1 },
			shadow_parrallax = { x = 0.2, y = -0.5 },
			layered_parallax = { x = 0, y = 0 },
			states = { visible = true, collide = { can = false }, hover = { is = false }, drag = { is = false } },
		}, UIElement)
	end

	-- Record reference output BEFORE installing render_shims!
	local dt_ref = make_dyna()
	dt_ref:update_text(true)
	captured = {}
	dt_ref:draw()
	local ref_dyna_out = table.concat(captured, "\n")

	local uie_ref1 = make_uie("Score at least")
	local uie_ref2 = make_uie("300", { vert = true })
	local uie_ref3 = make_uie("Disabled", { button_UIE = { config = { button = nil } } })
	uie_ref1:update_text(); uie_ref2:update_text(); uie_ref3:update_text()
	captured = {}
	uie_ref1:draw_self(); uie_ref2:draw_self(); uie_ref3:draw_self()
	local ref_uie_out = table.concat(captured, "\n")

	-- Install perf_shims text_reuse FIRST, then render_shims text_print (exact load order!)
	rawset(_G, "__LOVELY_BAKE_PERF_SHIMS", nil)
	package.loaded["lovely_bake.perf_shims"] = nil
	local J = jit; jit = nil
	local P = dofile("web/runtime/perf_shims.lua")
	jit = J
	local reuse_stats = P.install_text_reuse(UIElement)

	local M = load_fresh_render_shims()
	assert(M.install_lazy_shader(lg))
	assert(M.install_text_print())

	-- DynaText with shim: 0 newText calls, identical glyph stream, font restored!
	local nt0 = st.raw_newtexts
	local dt_new = make_dyna()
	dt_new:update_text(true)
	check("R3 DynaText: 0 newText calls during update_text", st.raw_newtexts - nt0, 0)
	check("R3 DynaText: dynatext_newtext_skipped == 4", M.stats.dynatext_newtext_skipped, 4)

	captured = {}
	local dr0, pr0 = st.raw_draws, st.raw_prints
	dt_new:draw()
	local new_dyna_out = table.concat(captured, "\n")
	check("R3 DynaText: bit-for-bit identical glyph draws (shadow+main, space skipped)", new_dyna_out, ref_dyna_out)
	check("R3 DynaText: 0 raw Text draws, 6 prints (3 non-space chars x 2)", st.raw_draws - dr0 == 0 and st.raw_prints - pr0 == 6, true)
	check("R3 DynaText: font restored to DEFAULT_FONT_20", lg.getFont(), "DEFAULT_FONT_20")

	-- DynaText with custom SMODS.DynaTextEffects.draw_letter STILL calls newText!
	local custom_letter_seen = 0
	SMODS.DynaTextEffects.custom_fx = {
		draw_letter = function(_, _, letter)
			if letter.letter ~= nil then custom_letter_seen = custom_letter_seen + 1 end
		end,
	}
	local dt_fx = make_dyna()
	dt_fx.config.text_effect = "custom_fx"
	nt0 = st.raw_newtexts
	dt_fx:update_text(true)
	check("R3 DynaText custom draw_letter: still creates Text VBOs", st.raw_newtexts - nt0, 4)

	-- Dynamically attached draw_letter lazily materializes letter.letter if previously skipped!
	dt_new.config.text_effect = "custom_fx"
	custom_letter_seen = 0
	dt_new:draw()
	check("R3 DynaText dynamic custom_fx: lazily materializes all 4 letter Texts", custom_letter_seen, 4)
	check("R3 DynaText dynamic custom_fx: font restored", lg.getFont(), "DEFAULT_FONT_20")
	dt_new.config.text_effect = nil

	-- UIElement with text_outline draws 8 outline prints + 1 main + 1 shadow = 10 prints!
	local uie_out = make_uie("Hi", { text_outline = { 0, 0, 0, 1 } })
	uie_out:update_text()
	pr0 = st.raw_prints
	uie_out:draw_self()
	check("R3 UIElement text_outline: 10 prints (1 shadow + 8 outline + 1 main)", st.raw_prints - pr0, 10)
	check("R3 UIElement text_outline: font restored", lg.getFont(), "DEFAULT_FONT_20")

	-- UIElement with shim + perf_shims text_reuse: identical output, uses print, reuses Text!
	local ref_tbl = { score = "300" }
	local uie1 = make_uie("Score at least")
	local uie2 = make_uie("300", { vert = true, ref_table = ref_tbl, ref_value = "score" })
	local uie3 = make_uie("Disabled", { button_UIE = { config = { button = nil } } })
	uie1:update_text(); uie2:update_text(); uie3:update_text()

	-- Simulate UIBox:recalculate() dropping text_drawable and perf_shims reusing it!
	uie1.config.text_drawable = nil
	uie1:update_text()
	check("R3 UIElement: perf_shims text_reuse still works", reuse_stats.reused, 1)

	captured = {}
	dr0, pr0 = st.raw_draws, st.raw_prints
	uie1:draw_self(); uie2:draw_self(); uie3:draw_self()
	local new_uie_out = table.concat(captured, "\n")
	check("R3 UIElement: bit-for-bit identical draws (shadow, vert, inactive)", new_uie_out, ref_uie_out)
	check("R3 UIElement: 0 raw Text draws, 5 prints (2+2+1)", st.raw_draws - dr0 == 0 and st.raw_prints - pr0 == 5, true)
	check("R3 UIElement: font restored to DEFAULT_FONT_20", lg.getFont(), "DEFAULT_FONT_20")

	-- ref_table update still prints the updated text!
	ref_tbl.score = "999"
	uie2:update_text()
	captured = {}
	uie2:draw_self()
	check("R3 UIElement ref_table update: prints new value 999", captured[1]:sub(1, 5), "T:999")

	-- Custom mod Text drawable fallback: MUST call love.graphics.draw, NOT print!
	local custom_txt = lg.newText(love_font_obj, "MOD_CUSTOM")
	uie1.config.text_drawable = custom_txt
	dr0, pr0 = st.raw_draws, st.raw_prints
	local fb0 = M.stats.ui_text_fallback
	captured = {}
	uie1:draw_self()
	check("R3 UIElement custom Text: falls back to love.graphics.draw (2 calls)", st.raw_draws - dr0, 2)
	check("R3 UIElement custom Text: 0 prints", st.raw_prints - pr0, 0)
	check("R3 UIElement custom Text: ui_text_fallback incremented", M.stats.ui_text_fallback - fb0, 2)
	check("R3 UIElement custom Text: drew MOD_CUSTOM", captured[1]:sub(1, 12), "T:MOD_CUSTOM")

	-- JokerDisplayDynaText print path & font restore
	JokerDisplayDynaText = {}
	JokerDisplayDynaText.__index = JokerDisplayDynaText
	function JokerDisplayDynaText:_coloured_text() return { { 1, 1, 1, 1 }, "+4" } end
	function JokerDisplayDynaText:_set_drawable() end
	function JokerDisplayDynaText:draw() end
	local M2 = load_fresh_render_shims()
	assert(M2.install_text_print())
	local jd = setmetatable({
		strings = { { font = FONT_MAIN, entry_scale = 1 } },
		focused_string = 1,
		scale = 0.4,
	}, JokerDisplayDynaText)
	jd:_set_drawable()
	pr0 = st.raw_prints
	jd:draw()
	check("R3 JokerDisplayDynaText: draws via print", st.raw_prints - pr0, 1)
	check("R3 JokerDisplayDynaText: restores font", lg.getFont(), "DEFAULT_FONT_20")

	G, SMODS, DynaText, UIElement, JokerDisplayDynaText, utf8, love, prep_draw, add_to_drawhash, format_ui_value =
		nil, nil, nil, nil, nil, nil, nil, nil, nil, nil
end

-- ============================================================================
-- 7. R4: Node:draw_boundingrect & SMODS.resolve_ui_shaders
-- ============================================================================
do
	local dbr_raw_calls = 0
	local resolve_raw_calls = 0
	G = { DEBUG = false, under_overlay = true }
	Node = {
		draw_boundingrect = function(self)
			dbr_raw_calls = dbr_raw_calls + 1
			self.under_overlay = G.under_overlay
		end,
	}
	SMODS = {
		resolve_ui_shaders = function(node, sh, send)
			resolve_raw_calls = resolve_raw_calls + 1
			return { sh and { shader = sh, send = send } or false }
		end,
	}

	local M = load_fresh_render_shims()
	assert(M.install_draw_micro())

	-- Node:draw_boundingrect fast-returns when not G.DEBUG, preserving under_overlay!
	local n = {}
	Node.draw_boundingrect(n)
	check("R4 draw_boundingrect: skips raw when DEBUG=false", dbr_raw_calls, 0)
	check("R4 draw_boundingrect: sets under_overlay=true", n.under_overlay, true)
	G.under_overlay = false
	Node.draw_boundingrect(n)
	check("R4 draw_boundingrect: updates under_overlay=false", n.under_overlay, false)
	G.DEBUG = true
	Node.draw_boundingrect(n)
	check("R4 draw_boundingrect: runs raw when DEBUG=true", dbr_raw_calls, 1)

	-- SMODS.resolve_ui_shaders fast-paths nil/false, delegates real shaders
	local r_nil = SMODS.resolve_ui_shaders(n, nil, nil)
	local r_false = SMODS.resolve_ui_shaders(n, false, nil)
	check("R4 resolve_ui_shaders: skips raw for nil/false", resolve_raw_calls, 0)
	check("R4 resolve_ui_shaders: returns {false}", #r_nil == 1 and r_nil[1] == false, true)
	check("R4 resolve_ui_shaders: reuses shared table", r_nil, r_false)
	check("R4 resolve_ui_shaders: fast counter == 2", M.stats.resolve_ui_shaders_fast, 2)
	local r_sh = SMODS.resolve_ui_shaders(n, "foil", { 1 })
	check("R4 resolve_ui_shaders: delegates string shader to raw", resolve_raw_calls, 1)
	check("R4 resolve_ui_shaders: returns resolved shader", r_sh[1].shader, "foil")

	G, Node, SMODS = nil, nil, nil
end

if fails > 0 then
	print("RENDER SHIMS FAIL (" .. fails .. " of " .. checks .. ")")
	os.exit(1)
end
print("RENDER SHIMS OK (" .. checks .. " checks)")
