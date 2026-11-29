-- Rendering, draw-call batching, shader-switch, uniform-dedup, and canvas-pass
-- shims for the web build (PUC Lua 5.1 in wasm). Web builds only.
-- Load it once at the end of main.lua, after perf_shims.lua and before
-- love.load (mods and perf_shims install their hooks in love.load):
--   require("lovely_bake.render_shims")
-- Every optimization preserves Balatro and mod visuals, shaders, animations,
-- and overlays. Tests: luajit tests/bench/render_shims_check.lua.
if rawget(_G, "jit") or rawget(_G, "__LOVELY_BAKE_RENDER_SHIMS") then return end
rawset(_G, "__LOVELY_BAKE_RENDER_SHIMS", true)

local M = {}
local type, select, pairs, ipairs, next, unpack = type, select, pairs, ipairs, next, unpack
local getmetatable, setmetatable, rawget, pcall, error, assert = getmetatable, setmetatable, rawget, pcall, error, assert
local math_abs, math_floor, math_ceil, math_min, math_sqrt, math_pi =
	math.abs, math.floor, math.ceil, math.min, math.sqrt, math.pi

local stats = {
	deferred_unbinds = 0,
	elided_switches = 0,
	redundant_binds = 0,
	flushed_unbinds = 0,
	send_calls = 0,
	send_deduped = 0,
	flame_skipped = 0,
	dissolve_default = 0,
	dissolve_trimmed = 0,
	game_draw_direct = 0,
	stencil_skipped = 0,
	dynatext_newtext_skipped = 0,
	dynatext_printed = 0,
	ui_text_printed = 0,
	ui_text_fallback = 0,
	resolve_ui_shaders_fast = 0,
}
M.stats = stats

local installed = {}
M.installed = installed

-- Shared state so stencil/canvas/shader wrappers stay coordinated even if
-- installed in any order.
local stencil_dirty = true
local reset_game_draw_pass = nil

-- R2c (part 1): Transparent lazy shader unbind --------------------------------
-- Sprite:draw_shader and SMODS UI shader helpers unbind the shader via
-- love.graphics.setShader() after every draw call. Back-to-back shader draws
-- (e.g. 16 consecutive dissolve draws across 8 cards) bounce
-- dissolve -> default -> dissolve with zero intervening draws.
-- Deferring setShader(nil) until a draw/state call that actually needs the
-- default shader turns dissolve -> nil -> dissolve into 0 WebGL switches.
local function install_lazy_shader(lg)
	lg = lg or (love and love.graphics)
	if installed.lazy_shader or type(lg) ~= "table" then return installed.lazy_shader end
	local raw_setShader = lg.setShader
	local raw_getShader = lg.getShader
	if type(raw_setShader) ~= "function" or type(raw_getShader) ~= "function" then return false end

	local bound_shader = raw_getShader()
	local logical_shader = bound_shader
	local pending_unbind = false
	local push_depth = 0
	local all_depths = {}

	local function flush_unbind()
		if pending_unbind then
			pending_unbind = false
			bound_shader = nil
			raw_setShader()
			stats.flushed_unbinds = stats.flushed_unbinds + 1
		end
	end

	lg.setShader = function(shader)
		if shader == nil then
			logical_shader = nil
			if bound_shader ~= nil then
				if not pending_unbind then
					pending_unbind = true
					stats.deferred_unbinds = stats.deferred_unbinds + 1
				end
			end
			return
		end
		logical_shader = shader
		if bound_shader == shader then
			if pending_unbind then
				pending_unbind = false
				stats.elided_switches = stats.elided_switches + 1
			else
				stats.redundant_binds = stats.redundant_binds + 1
			end
			return
		end
		pending_unbind = false
		bound_shader = shader
		return raw_setShader(shader)
	end

	lg.getShader = function()
		if pending_unbind then flush_unbind() end
		return raw_getShader()
	end

	local function wrap_flush(name)
		local raw = lg[name]
		if type(raw) ~= "function" then return end
		lg[name] = function(...)
			if pending_unbind then flush_unbind() end
			return raw(...)
		end
	end

	local flush_names = {
		"draw", "print", "printf", "rectangle", "polygon", "circle",
		"ellipse", "arc", "line", "points", "setCanvas", "clear",
		"present", "drawInstanced", "drawLayer", "captureScreenshot",
	}
	for i = 1, #flush_names do
		wrap_flush(flush_names[i])
	end

	-- stencil also marks stencil state dirty for R1's reset_stencil_stack skip.
	if type(lg.stencil) == "function" then
		local raw_stencil = lg.stencil
		lg.stencil = function(...)
			if pending_unbind then flush_unbind() end
			stencil_dirty = true
			return raw_stencil(...)
		end
	end
	if type(lg.setStencilTest) == "function" then
		local raw_setStencilTest = lg.setStencilTest
		lg.setStencilTest = function(compare, value)
			if compare ~= nil then stencil_dirty = true end
			if compare == nil then return raw_setStencilTest() end
			return raw_setStencilTest(compare, value)
		end
	end

	-- push("all") saves LOVE's active shader; flush first so it saves logical
	-- state, and resync on the matching pop(). Plain push() only saves transforms.
	if type(lg.push) == "function" and type(lg.pop) == "function" then
		local raw_push = lg.push
		local raw_pop = lg.pop
		lg.push = function(stack_type)
			push_depth = push_depth + 1
			if stack_type == "all" then
				if pending_unbind then flush_unbind() end
				all_depths[push_depth] = true
				return raw_push("all")
			end
			if stack_type == nil then
				return raw_push()
			end
			return raw_push(stack_type)
		end
		lg.pop = function()
			local depth = push_depth
			if depth > 0 then push_depth = depth - 1 end
			raw_pop()
			if all_depths[depth] then
				all_depths[depth] = nil
				bound_shader = raw_getShader()
				logical_shader = bound_shader
				pending_unbind = false
			end
		end
	end

	if type(lg.reset) == "function" then
		local raw_reset = lg.reset
		lg.reset = function(...)
			pending_unbind = false
			bound_shader = nil
			logical_shader = nil
			push_depth = 0
			for k in pairs(all_depths) do all_depths[k] = nil end
			stencil_dirty = true
			if reset_game_draw_pass then reset_game_draw_pass() end
			return raw_reset(...)
		end
	end

	M.flush_shader_unbind = flush_unbind
	M.shader_state = function()
		return bound_shader, logical_shader, pending_unbind
	end
	installed.lazy_shader = true
	return true
end
M.install_lazy_shader = install_lazy_shader

-- R2c (part 2): Per-shader uniform deduplication ------------------------------
-- Caches the last-sent value of scalar (number/boolean) and 2..4-element
-- numeric vector uniforms per shader (by value, reusing cache slot tables so
-- zero tables are allocated after warm-up). Bypasses and invalidates the cache
-- for userdata (Image/Canvas), multi-arg sends, nested/non-numeric tables,
-- NaNs, and Shader:sendColor.
local function install_uniform_dedup(shader_mt)
	if installed.uniform_dedup then return true end
	if not shader_mt then
		local sample = SMODS and SMODS.shader_stub
		if not sample and G and G.SHADERS then
			local _, sh = next(G.SHADERS)
			sample = sh
		end
		if sample ~= nil then
			shader_mt = getmetatable(sample)
		end
	end
	if type(shader_mt) ~= "table" or type(shader_mt.send) ~= "function" then
		return false
	end

	local raw_send = shader_mt.send
	local cache = setmetatable({}, { __mode = "k" })

	shader_mt.send = function(self, name, ...)
		if SMODS and self == SMODS.shader_stub then return end
		local sc = cache[self]
		local n = select("#", ...)
		if n ~= 1 then
			if sc then sc[name] = nil end
			stats.send_calls = stats.send_calls + 1
			return raw_send(self, name, ...)
		end

		local v = ...
		local tv = type(v)
		if tv == "number" or tv == "boolean" then
			local entry = sc and sc[name]
			-- NaN fails v == v so it never falsely hits the cache.
			if entry and entry.kind == 1 and entry[1] == v then
				stats.send_deduped = stats.send_deduped + 1
				return
			end
			raw_send(self, name, v)
			stats.send_calls = stats.send_calls + 1
			if v == v then
				if not sc then
					sc = {}
					cache[self] = sc
				end
				if not entry then
					entry = {}
					sc[name] = entry
				end
				entry.kind = 1
				entry[1] = v
			elseif sc then
				sc[name] = nil
			end
			return
		elseif tv == "table" then
			local len = #v
			if len >= 2 and len <= 4 then
				local v1, v2, v3, v4 = v[1], v[2], v[3], v[4]
				if type(v1) == "number" and type(v2) == "number"
					and (len < 3 or type(v3) == "number")
					and (len < 4 or type(v4) == "number")
					and v[len + 1] == nil
				then
					local entry = sc and sc[name]
					if entry and entry.kind == len
						and entry[1] == v1 and entry[2] == v2
						and (len < 3 or entry[3] == v3)
						and (len < 4 or entry[4] == v4)
					then
						stats.send_deduped = stats.send_deduped + 1
						return
					end
					raw_send(self, name, v)
					stats.send_calls = stats.send_calls + 1
					if v1 == v1 and v2 == v2 and (len < 3 or v3 == v3) and (len < 4 or v4 == v4) then
						if not sc then
							sc = {}
							cache[self] = sc
						end
						if not entry then
							entry = {}
							sc[name] = entry
						end
						entry.kind = len
						entry[1], entry[2], entry[3], entry[4] = v1, v2, v3, v4
					elseif sc then
						sc[name] = nil
					end
					return
				end
			end
		end

		if sc then sc[name] = nil end
		stats.send_calls = stats.send_calls + 1
		return raw_send(self, name, v)
	end

	if type(shader_mt.sendColor) == "function" then
		local raw_sendColor = shader_mt.sendColor
		shader_mt.sendColor = function(self, name, ...)
			if SMODS and self == SMODS.shader_stub then return end
			local sc = cache[self]
			if sc then sc[name] = nil end
			return raw_sendColor(self, name, ...)
		end
	end

	M.invalidate_uniform_cache = function(shader)
		if shader then
			cache[shader] = nil
		else
			for k in pairs(cache) do cache[k] = nil end
		end
	end
	installed.uniform_dedup = true
	return true
end
M.install_uniform_dedup = install_uniform_dedup

-- R1: Game:draw canvas/pass reduction + CRT table reuse + stencil skip --------
-- When G.AA_CANVAS == nil, Game:draw blits self.CANVAS -> screen (discarded by
-- clear), renders CRT into G.SHADER_CANVAS_A, then clears screen and blits
-- SHADER_CANVAS_A -> screen (4 canvas switches, 3 fullscreen passes).
-- Here we skip the wasted blit and render the final active ScreenShader
-- directly onto the cleared default framebuffer (2 canvas switches, 1 pass for
-- 0 or 1 active ScreenShaders; ping-pong A/B for earlier passes when 2+ are
-- active), while preserving SMODS.reset_stencil_stack(), G.DEBUG overlays, and
-- JokerDisplay.draw_colour_picker().
local function install_game_draw()
	if installed.game_draw then return true end
	local lg = love and love.graphics
	local GameCls = rawget(_G, "Game")
	if type(lg) ~= "table" or type(GameCls) ~= "table" or type(GameCls.draw) ~= "function" then
		return false
	end

	local EMPTY_BUF = {}
	local active_shaders = {}
	local pass_state = 0
	local active_canvas = nil
	local active_game = nil
	local saved_buf = nil

	reset_game_draw_pass = function()
		if saved_buf and SMODS and SMODS.ScreenShader then
			SMODS.ScreenShader.obj_buffer = saved_buf
		end
		saved_buf = nil
		pass_state = 0
		active_canvas = nil
		active_game = nil
	end

	local function send_screen_shader_vars(shader, shader_object)
		if not shader.send_vars then return end
		local vars = shader:send_vars()
		if not vars then return end
		for k, v in pairs(vars) do
			if type(v) == "table" and v.array then
				shader_object:send(k, unpack(v.array))
			else
				shader_object:send(k, v)
			end
		end
	end

	local function run_screen_shaders(game)
		local ss = SMODS.ScreenShader
		local table_map = SMODS.ScreenShaders
		local buf = ss.obj_buffer
		local count = 0
		for i = 1, #buf do
			local shader = table_map[buf[i]]
			if shader and ((not shader.should_apply) or shader:should_apply()) then
				count = count + 1
				active_shaders[count] = shader
			end
		end
		for i = count + 1, #active_shaders do
			active_shaders[i] = nil
		end

		local last_canvas = game.CANVAS
		if G and G.C and G.C.WHITE and type(lg.setColor) == "function" then
			lg.setColor(G.C.WHITE)
		end
		if count == 0 then
			lg.setCanvas()
			lg.setShader()
			lg.clear(0, 0, 0, 1)
			lg.draw(last_canvas, 0, 0)
			stats.game_draw_direct = stats.game_draw_direct + 1
			return
		end

		if count >= 2 then
			G.SHADER_CANVAS_A = G.SHADER_CANVAS_A or SMODS.create_canvas()
			G.SHADER_CANVAS_B = G.SHADER_CANVAS_B or SMODS.create_canvas()
			for i = 1, count - 1 do
				local shader = active_shaders[i]
				local shader_object = G.SHADERS[shader.shader]
				assert(shader_object, "Shader " .. tostring(shader.key) .. " not found in G.SHADERS")
				local current_canvas = (last_canvas == G.SHADER_CANVAS_A) and G.SHADER_CANVAS_B or G.SHADER_CANVAS_A
				send_screen_shader_vars(shader, shader_object)
				lg.setCanvas(current_canvas)
				if G.C and G.C.WHITE and type(lg.setColor) == "function" then
					lg.setColor(G.C.WHITE)
				end
				shader:draw(shader_object, last_canvas)
				last_canvas = current_canvas
			end
		end

		local final_shader = active_shaders[count]
		local final_obj = G.SHADERS[final_shader.shader]
		assert(final_obj, "Shader " .. tostring(final_shader.key) .. " not found in G.SHADERS")
		send_screen_shader_vars(final_shader, final_obj)
		lg.setCanvas()
		lg.setShader()
		lg.clear(0, 0, 0, 1)
		if G.C and G.C.WHITE and type(lg.setColor) == "function" then
			lg.setColor(G.C.WHITE)
		end
		final_shader:draw(final_obj, last_canvas)
		lg.setShader()
		stats.game_draw_direct = stats.game_draw_direct + 1
	end

	local prev_setCanvas = lg.setCanvas
	local prev_draw = lg.draw
	local prev_clear = lg.clear

	lg.setCanvas = function(c, ...)
		if pass_state == 0 then
			if c == nil and select("#", ...) == 0 then return prev_setCanvas() end
			return prev_setCanvas(c, ...)
		end
		if pass_state == 1 then
			if c == active_canvas or (type(c) == "table" and c[1] == active_canvas) then
				pass_state = 2
			end
			return prev_setCanvas(c, ...)
		elseif pass_state == 2 and c == nil then
			-- game.lua:3109 setCanvas(G.AA_CANVAS) -> nil: defer until ScreenShader pass.
			pass_state = 3
			return
		elseif pass_state == 4 and c == nil then
			-- game.lua:3121 setCanvas(): suppress game.lua's ScreenShader loop; we run it at line 3153.
			saved_buf = SMODS.ScreenShader.obj_buffer
			SMODS.ScreenShader.obj_buffer = EMPTY_BUF
			pass_state = 5
			return
		elseif pass_state == 5 and c == nil then
			-- game.lua:3153 setCanvas(): restore buffer and run our direct-to-screen pass.
			SMODS.ScreenShader.obj_buffer = saved_buf
			saved_buf = nil
			local game = active_game
			pass_state = 0
			run_screen_shaders(game)
			pass_state = 6
			return
		end
		if c == nil and select("#", ...) == 0 then return prev_setCanvas() end
		return prev_setCanvas(c, ...)
	end

	lg.draw = function(drawable, ...)
		if pass_state >= 3 and drawable == active_canvas then
			if pass_state == 3 then
				-- game.lua:3118 wasted self.CANVAS -> screen blit.
				pass_state = 4
				return
			elseif pass_state == 7 then
				-- game.lua:3157 final blit (already done in run_screen_shaders).
				pass_state = 0
				return
			end
		end
		return prev_draw(drawable, ...)
	end

	lg.clear = function(...)
		if pass_state == 6 then
			-- game.lua:3156 clear{0,0,0,1} (already cleared before final ScreenShader).
			pass_state = 7
			return
		end
		return prev_clear(...)
	end

	-- If lazy_shader wasn't installed, still ensure lg.reset clears pass_state.
	if not installed.lazy_shader and type(lg.reset) == "function" then
		local prev_reset = lg.reset
		lg.reset = function(...)
			reset_game_draw_pass()
			return prev_reset(...)
		end
	end

	local raw_game_draw = GameCls.draw
	GameCls.draw = function(self, ...)
		if G and G.AA_CANVAS == nil and self and self.CANVAS ~= nil
			and SMODS and SMODS.ScreenShader and SMODS.ScreenShaders
		then
			active_canvas = self.CANVAS
			active_game = self
			pass_state = 1
			raw_game_draw(self, ...)
			reset_game_draw_pass()
			return
		end
		return raw_game_draw(self, ...)
	end

	-- Reuse CRT send_vars tables instead of allocating 4 tables/frame.
	local crt_shader = SMODS and SMODS.ScreenShaders and SMODS.ScreenShaders.CRT
	if crt_shader and type(crt_shader.send_vars) == "function" then
		local dist = { 1, 1 }
		local scale = { 1, 1 }
		local mpos = { 0, 0 }
		local vars = {
			distortion_fac = dist,
			scale_fac = scale,
			feather_fac = 0.01,
			bloom_fac = 0,
			time = 400,
			crt_intensity = 0,
			glitch_intensity = 0,
			scanlines = 0,
			mouse_screen_pos = mpos,
			screen_scale = 0,
			hovering = 1,
		}
		crt_shader.send_vars = function()
			local g = G
			local gfx = g.SETTINGS.GRAPHICS
			local crt = gfx.crt * 0.3
			dist[1] = 1.0 + 0.07 * crt / 100
			dist[2] = 1.0 + 0.1 * crt / 100
			local sf = 1.0 - 0.008 * crt / 100
			scale[1] = sf
			scale[2] = sf
			vars.bloom_fac = gfx.bloom - 1
			vars.time = 400 + g.TIMERS.REAL
			vars.crt_intensity = 0.16 * crt / 100
			vars.scanlines = g.CANVAS:getPixelHeight() * 0.75 / g.CANV_SCALE
			if g.video_control then
				mpos[1] = lg.getWidth() / 2
				mpos[2] = lg.getHeight() / 2
			else
				local ec = g.ARGS.eased_cursor_pos
				mpos[1] = ec.sx
				mpos[2] = ec.sy
			end
			vars.screen_scale = g.TILESCALE * g.TILESIZE
			return vars
		end
		M.crt_send_vars_reused = true
	end

	-- Skip SMODS.reset_stencil_stack() when stencil stack is empty and clean.
	if SMODS and type(SMODS.reset_stencil_stack) == "function" then
		local noop = function() end
		local raw_push_stencil = SMODS.push_to_stencil_stack
		if type(raw_push_stencil) == "function" then
			SMODS.push_to_stencil_stack = function(...)
				local r = raw_push_stencil(...)
				stencil_dirty = true
				return r
			end
		end
		SMODS.reset_stencil_stack = function()
			local stack = SMODS.stencil_stack
			if not stencil_dirty and (not stack or #stack == 0) then
				stats.stencil_skipped = stats.stencil_skipped + 1
				return
			end
			if stack then
				for k in pairs(stack) do stack[k] = nil end
			end
			lg.setStencilTest()
			lg.stencil(noop)
			stencil_dirty = false
		end
		M.stencil_skip = true
	end

	installed.game_draw = true
	return true
end
M.install_game_draw = install_game_draw

-- R2a / R2b / R2c: Sprite:draw_shader fast paths ------------------------------
-- R2b: Skip flame shader draw when amount < 0.1 (flame.fs returns vec4(0)).
-- R2a: Draw dissolve with default shader when hovering <= 0 and dissolve < 0.001
--      (matches dissolve.fs:17-19, 76-78 bit-for-bit using setColor(0,0,0,0.3)
--      for shadows and G.C.WHITE for non-shadows).
-- R2c: When dissolve shader IS needed (hovering > 0) with dissolve < 0.001,
--      skip the 5 uniforms that dissolve.fs never reads on its early return.
local function install_sprite_draw_shader()
	if installed.sprite_draw_shader then return true end
	local SpriteCls = rawget(_G, "Sprite")
	local lg = love and love.graphics
	if type(SpriteCls) ~= "table" or type(SpriteCls.draw_shader) ~= "function" or type(lg) ~= "table" then
		return false
	end

	local SHADOW_COLOR = { 0, 0, 0, 0.3 }
	local overlay_draw_self = {}
	overlay_draw_self[SpriteCls.draw_self] = true

	-- AnimatedSprite:draw_self and StateSprite:draw_self hardcode G.C.WHITE;
	-- let them accept an optional overlay color like Sprite:draw_self so blind
	-- shadows can also take the default-shader fast path.
	local AnimCls = rawget(_G, "AnimatedSprite")
	if type(AnimCls) == "table" and type(AnimCls.draw_self) == "function" then
		AnimCls.draw_self = function(self, overlay)
			if not self.states.visible then return end
			prep_draw(self, 1)
			lg.scale(1 / (self.scale.x / self.VT.w), 1 / (self.scale.y / self.VT.h))
			lg.setColor(overlay or G.C.WHITE)
			lg.draw(
				self.atlas.image,
				self.sprite,
				(self.flipped_h and self.atlas.px or 0),
				(self.flipped_v and self.atlas.py or 0),
				0,
				self.VT.w / self.T.w * (self.flipped_h and -1 or 1),
				self.VT.h / self.T.h * (self.flipped_v and -1 or 1)
			)
			lg.pop()
		end
		overlay_draw_self[AnimCls.draw_self] = true
	end

	local StateCls = rawget(_G, "StateSprite")
	if type(StateCls) == "table" and type(StateCls.draw_self) == "function" then
		StateCls.draw_self = function(self, overlay)
			if not self.states.visible then return end
			prep_draw(self, 1)
			lg.scale(1 / (self.scale.x / self.VT.w), 1 / (self.scale.y / self.VT.h))
			lg.setColor(overlay or G.C.WHITE)
			lg.draw(
				self.atlas.image,
				self.sprite,
				(self.state.flipped_h and self.atlas.px or 0),
				(self.state.flipped_v and self.atlas.py or 0),
				0,
				self.VT.w / self.T.w * (self.state.flipped_h and -1 or 1),
				self.VT.h / self.T.h * (self.state.flipped_v and -1 or 1)
			)
			lg.pop()
		end
		overlay_draw_self[StateCls.draw_self] = true
	end

	local raw_draw_shader = SpriteCls.draw_shader
	SpriteCls.draw_shader = function(self, _shader, _shadow_height, _send, _no_tilt, other_obj, ms, mr, mx, my, custom_shader, tilt_shadow)
		local g = G
		local shader_obj_table = SMODS and SMODS.Shader and SMODS.Shader.obj_table

		-- R2b: flame.fs immediately returns vec4(0,0,0,0) when min(10, amount) < 0.1.
		if _shader == "flame" and custom_shader and _send and not g.DEBUG then
			local p_flame = shader_obj_table and shader_obj_table["flame"]
			if not (p_flame and type(p_flame.send_vars) == "function") then
				local entry = _send[2]
				if not (entry and entry.name == "amount") then
					entry = nil
					for i = 1, #_send do
						if _send[i].name == "amount" then
							entry = _send[i]
							break
						end
					end
				end
				if entry then
					local amt = entry.val or (entry.func and entry.func())
						or (entry.ref_table and entry.ref_table[entry.ref_value])
					if type(amt) == "number" and amt < 0.1 then
						stats.flame_skipped = stats.flame_skipped + 1
						return
					end
				end
			end
		end

		local shader_name = _shader or "dissolve"
		if not custom_shader and shader_name == "dissolve" then
			if g.SETTINGS and g.SETTINGS.reduced_motion then _no_tilt = true end
			local _draw_major = self.role.draw_major or self
			local dissolve = math_abs(_draw_major.dissolve or 0)
			if dissolve < 0.001 then
				local hovering = ((_shadow_height and not tilt_shadow) or _no_tilt) and 0
					or (_draw_major.hover_tilt or 0) * (tilt_shadow or 1)
				local p_shader = shader_obj_table and shader_obj_table["dissolve"]
				local has_send_vars = p_shader and type(p_shader.send_vars) == "function"

				-- R2a: default-shader fast path when vertex tilt is off and fragment
				-- is just tex (or shadow black @ 0.3 alpha).
				local can_overlay = (not _shadow_height)
					or (not other_obj and overlay_draw_self[self.draw_self])
				if hovering <= 0 and not _send and not g.BRUTE_OVERLAY and not has_send_vars and can_overlay then
					if _shadow_height then
						local sp = _draw_major.shadow_parrallax
						self.VT.y = self.VT.y - sp.y * _shadow_height
						self.VT.x = self.VT.x - sp.x * _shadow_height
						self.VT.scale = self.VT.scale * (1 - 0.2 * _shadow_height)
					end
					lg.setShader()
					if other_obj then
						self:draw_from(other_obj, ms, mr, mx, my)
					elseif _shadow_height then
						self:draw_self(SHADOW_COLOR)
					else
						self:draw_self()
					end
					if _shadow_height then
						local sp = _draw_major.shadow_parrallax
						self.VT.y = self.VT.y + sp.y * _shadow_height
						self.VT.x = self.VT.x + sp.x * _shadow_height
						self.VT.scale = self.VT.scale / (1 - 0.2 * _shadow_height)
					end
					stats.dissolve_default = stats.dissolve_default + 1
					return
				end

				-- R2c: hovering > 0 (or _send/overlay) with dissolve < 0.001: skip the
				-- 5 dissolve uniforms unused by dissolve.fs on its early return.
				if _shadow_height then
					local sp = _draw_major.shadow_parrallax
					self.VT.y = self.VT.y - sp.y * _shadow_height
					self.VT.x = self.VT.x - sp.x * _shadow_height
					self.VT.scale = self.VT.scale * (1 - 0.2 * _shadow_height)
				end

				local args = self.ARGS
				if not args then args = {}; self.ARGS = args end
				local prep = args.prep_shader
				if not prep then prep = {}; args.prep_shader = prep end
				local cpos = prep.cursor_pos
				if not cpos then cpos = {}; prep.cursor_pos = cpos end
				local canv_scale = g.CANV_SCALE
				local tv = _draw_major.tilt_var
				if tv then
					cpos[1] = tv.mx * canv_scale
					cpos[2] = tv.my * canv_scale
				else
					local cp = g.CONTROLLER.cursor_position
					cpos[1] = cp.x * canv_scale
					cpos[2] = cp.y * canv_scale
				end

				local sh = g.SHADERS["dissolve"]
				sh:send("mouse_screen_pos", cpos)
				sh:send("screen_scale", g.TILESCALE * g.TILESIZE * (_draw_major.mouse_damping or 1) * canv_scale)
				sh:send("hovering", hovering)
				sh:send("dissolve", dissolve)
				sh:send("shadow", not not _shadow_height)
				if _send then
					local smods_sh = SMODS and SMODS.Shaders and SMODS.Shaders["dissolve"]
					sh:send((smods_sh and smods_sh.original_key) or "dissolve", _send)
				end
				if has_send_vars then
					local major = self.role.major
					local parent_card = major and Card and major.is and major:is(Card) and major
					local sv = p_shader.send_vars(self, parent_card)
					if type(sv) == "table" then
						for key, value in pairs(sv) do
							sh:send(key, value)
						end
					end
				end

				lg.setShader(sh)
				if other_obj then
					self:draw_from(other_obj, ms, mr, mx, my)
				else
					self:draw_self()
				end
				lg.setShader()

				if _shadow_height then
					local sp = _draw_major.shadow_parrallax
					self.VT.y = self.VT.y + sp.y * _shadow_height
					self.VT.x = self.VT.x + sp.x * _shadow_height
					self.VT.scale = self.VT.scale / (1 - 0.2 * _shadow_height)
				end
				stats.dissolve_trimmed = stats.dissolve_trimmed + 1
				return
			end
		end

		return raw_draw_shader(self, _shader, _shadow_height, _send, _no_tilt, other_obj, ms, mr, mx, my, custom_shader, tilt_shadow)
	end

	installed.sprite_draw_shader = true
	return true
end
M.install_sprite_draw_shader = install_sprite_draw_shader

-- R3: Auto-batched love.graphics.print for DynaText & UIElement:draw_self -----
-- LOVE 11.5 draws each love.graphics.Text as its own unbatched VBO call, while
-- love.graphics.print batches glyphs into the shared AutoBatcher StreamBuffer.
-- Always restores the previous LOVE font so overlays (JokerDisplay colour
-- picker, debug FPS, crash handler) that rely on love.graphics.getFont() stay
-- unchanged.
local function install_text_print()
	if installed.text_print then return true end
	local lg = love and love.graphics
	if type(lg) ~= "table" or type(lg.print) ~= "function" or type(lg.setFont) ~= "function" or type(lg.getFont) ~= "function" then
		return false
	end

	local any_installed = false

	-- 3A: DynaText (engine/text.lua)
	local DynaCls = rawget(_G, "DynaText")
	if type(DynaCls) == "table" and type(DynaCls.update_text) == "function" and type(DynaCls.draw) == "function" then
		local skip_newtext = false
		if type(lg.newText) == "function" then
			local raw_newText = lg.newText
			lg.newText = function(font, text, ...)
				if skip_newtext then
					stats.dynatext_newtext_skipped = stats.dynatext_newtext_skipped + 1
					return nil
				end
				return raw_newText(font, text, ...)
			end
		end

		local function get_effect(self)
			local te = self.config and self.config.text_effect
			if not te then return nil end
			return SMODS and SMODS.DynaTextEffects and SMODS.DynaTextEffects[te] or nil
		end

		local raw_update_text = DynaCls.update_text
		DynaCls.update_text = function(self, first_pass)
			local eff = get_effect(self)
			if eff and (type(eff.draw_letter) == "function"
				or type(eff.draw_shadow) == "function"
				or type(eff.draw_override) == "function")
			then
				return raw_update_text(self, first_pass)
			end
			local prev = skip_newtext
			skip_newtext = true
			local ok, err = pcall(raw_update_text, self, first_pass)
			skip_newtext = prev
			if not ok then error(err, 0) end
		end

		local function draw_dyna_glyph(letter, x, y, r, sx, sy, ox, oy)
			local ch = letter.char
			if ch ~= nil then
				if ch == " " or ch == "" then return end
				lg.print(ch, x, y, r, sx, sy, ox, oy)
				stats.dynatext_printed = stats.dynatext_printed + 1
			elseif letter.letter ~= nil then
				lg.draw(letter.letter, x, y, r, sx, sy, ox, oy)
			end
		end

		DynaCls.draw = function(self)
			local eff = get_effect(self)
			if eff and type(eff.draw_override) == "function" then
				eff.draw_override(self)
				return
			end
			if self.children and self.children.particle_effect then
				self.children.particle_effect:draw()
			end

			local g = G
			local focused = self.strings[self.focused_string]
			self.font_buffer = self.font
			local font = focused.font or self.font_buffer or g.LANG.font
			self.font = font

			local to = self.text_offset
			if not to then to = {}; self.text_offset = to end
			to.x = font.TEXT_OFFSET.x * self.scale + (self.config.x_offset or 0)
			to.y = font.TEXT_OFFSET.y * self.scale + (self.config.y_offset or 0)

			local letters = focused.letters
			local num_letters = #letters
			local start_index = 1
			local end_index = num_letters
			local cfg = self.config
			if cfg.marquee and cfg.marquee ~= "no" then
				local padding = math_floor(num_letters / (cfg.marquee_width or 1)) - 1
				if self.dt and (self.dt - cfg.hold) / cfg.scroll_speed > (num_letters + math_ceil(padding / 4)) then
					self.dt = 0
				end
				if self.dt and self.dt > cfg.hold then
					start_index = 1 + (math_floor((self.dt - cfg.hold) / cfg.scroll_speed) % (num_letters + math_ceil(padding / 4)))
				end
				end_index = math_min(start_index + padding, num_letters)
			end

			local font_scale = font.FONTSCALE / g.TILESIZE
			local love_font = font.FONT
			local prev_font = lg.getFont()
			local font_swapped = false
			local has_draw_shadow = eff and type(eff.draw_shadow) == "function"
			local has_draw_letter = eff and type(eff.draw_letter) == "function"
			local min_cycle_zero = cfg.min_cycle_time == 0
			local self_scale = self.scale
			local inv_self_scale = 0.5 / self_scale
			local self_shaders = self.shaders
			local num_self_shaders = self_shaders and #self_shaders or 0
			local self_colours = self.colours
			local num_colours = #self_colours
			local cfg_outline = cfg.text_outline
			local cfg_outline_scale = cfg.text_outline_scale

			if not has_draw_shadow and not has_draw_letter and love_font and love_font ~= prev_font then
				lg.setFont(love_font)
				font_swapped = true
			end

			if self.shadow then
				prep_draw(self, 1)
				lg.translate(focused.W_offset + to.x * font_scale, focused.H_offset + to.y * font_scale)
				if cfg.spacing then lg.translate(cfg.spacing * font_scale, 0) end
				if cfg.shadow_colour then
					lg.setColor(cfg.shadow_colour)
				else
					lg.setColor(0, 0, 0, 0.3 * self_colours[1][4])
				end
				local sdx = self.shadow_parrallax.x * self_scale / g.TILESIZE
				local sdy = self.shadow_parrallax.y * self_scale / g.TILESIZE
				local base_scale = self_scale * font_scale

				for k = start_index, end_index do
					local letter = letters[k]
					local dims = letter.dims
					if has_draw_shadow then
						if letter.letter == nil and letter.char ~= nil and love_font and type(lg.newText) == "function" then
							letter.letter = lg.newText(love_font, letter.char)
						end
						eff.draw_shadow(self, k, letter)
					else
						local real_pop_in = min_cycle_zero and 1 or letter.pop_in
						if real_pop_in ~= 0 then
							if not font_swapped and letter.char ~= nil and love_font and love_font ~= prev_font then
								lg.setFont(love_font)
								font_swapped = true
							end
							local sh_cfg = (self.states.visible and letter.shader)
								or (self_shaders and self_shaders[k % num_self_shaders + 1])
							local l_outline = letter.text_outline or cfg_outline
							local sc = real_pop_in * base_scale
							local ox = dims.x * inv_self_scale
							local oy = dims.y * inv_self_scale
							local lr = letter.r or 0
							local base_x = dims.x - letter.offset.x
							local base_y = dims.y
							if not sh_cfg then
								if l_outline then
									local outline_scale = (letter.text_outline_scale or cfg_outline_scale or 1) * g.TILESIZE
									for ox_i = -1, 1 do
										for oy_i = -1, 1 do
											if ox_i ~= 0 or oy_i ~= 0 then
												draw_dyna_glyph(
													letter,
													0.5 * (base_x + ox_i * outline_scale) * font_scale - sdx,
													0.5 * (base_y + oy_i * outline_scale) * font_scale - sdy,
													lr, sc, sc, ox, oy
												)
											end
										end
									end
								end
								draw_dyna_glyph(
									letter,
									0.5 * base_x * font_scale - sdx,
									0.5 * base_y * font_scale - sdy,
									lr, sc, sc, ox, oy
								)
							else
								local letter_shaders = SMODS.resolve_ui_shaders(self, sh_cfg, nil)
								for si = 1, #letter_shaders do
									local v = letter_shaders[si]
									if v then self:set_letter_shader(v.shader, v.send, true, letter) end
									if l_outline then
										local outline_scale = (letter.text_outline_scale or cfg_outline_scale or 1) * g.TILESIZE
										for ox_i = -1, 1 do
											for oy_i = -1, 1 do
												if ox_i ~= 0 or oy_i ~= 0 then
													draw_dyna_glyph(
														letter,
														0.5 * (base_x + ox_i * outline_scale) * font_scale - sdx,
														0.5 * (base_y + oy_i * outline_scale) * font_scale - sdy,
														lr, sc, sc, ox, oy
													)
												end
											end
										end
									end
									draw_dyna_glyph(
										letter,
										0.5 * base_x * font_scale - sdx,
										0.5 * base_y * font_scale - sdy,
										lr, sc, sc, ox, oy
									)
									if v then self:set_letter_shader() end
								end
							end
						end
					end
					lg.translate(dims.x * font_scale, 0)
				end
				lg.pop()
			end

			prep_draw(self, 1)
			lg.translate(focused.W_offset + to.x * font_scale, focused.H_offset + to.y * font_scale)
			if cfg.spacing then lg.translate(cfg.spacing * font_scale, 0) end
			local _shadow_norm = self.ARGS.draw_shadow_norm
			if not _shadow_norm then _shadow_norm = {}; self.ARGS.draw_shadow_norm = _shadow_norm end
			local spx, spy = self.shadow_parrallax.x, self.shadow_parrallax.y
			local sp_len = math_sqrt(spy * spy + spx * spx)
			local snx = spx / sp_len * font_scale
			local sny = spy / sp_len * font_scale
			_shadow_norm.x, _shadow_norm.y = snx, sny
			local base_scale = self_scale * font_scale

			for k = start_index, end_index do
				local letter = letters[k]
				local dims = letter.dims
				local col = letter.prefix or letter.suffix or letter.colour or self_colours[k % num_colours + 1]
				lg.setColor(col)
				if has_draw_letter then
					if font_swapped then lg.setFont(prev_font); font_swapped = false end
					if letter.letter == nil and letter.char ~= nil and love_font and type(lg.newText) == "function" then
						letter.letter = lg.newText(love_font, letter.char)
					end
					eff.draw_letter(self, k, letter, false)
				else
					local real_pop_in = min_cycle_zero and 1 or letter.pop_in
					if real_pop_in ~= 0 then
						if not font_swapped and letter.char ~= nil and love_font and love_font ~= prev_font then
							lg.setFont(love_font)
							font_swapped = true
						end
						local sh_cfg = (self.states.visible and letter.shader)
							or (self_shaders and self_shaders[k % num_self_shaders + 1])
						local l_outline = letter.text_outline or cfg_outline
						local sc = real_pop_in * letter.scale * base_scale
						local ox = dims.x * inv_self_scale
						local oy = dims.y * inv_self_scale
						local lr = letter.r or 0
						local base_x = dims.x - letter.offset.x
						local base_y = dims.y - letter.offset.y
						if not sh_cfg then
							if l_outline then
								lg.setColor(l_outline)
								local outline_scale = (letter.text_outline_scale or cfg_outline_scale or 1) * g.TILESIZE
								for ox_i = -1, 1 do
									for oy_i = -1, 1 do
										if ox_i ~= 0 or oy_i ~= 0 then
											draw_dyna_glyph(
												letter,
												0.5 * (base_x + ox_i * outline_scale) * font_scale + snx,
												0.5 * (base_y + oy_i * outline_scale) * font_scale + sny,
												lr, sc, sc, ox, oy
											)
										end
									end
								end
								lg.setColor(col)
							end
							draw_dyna_glyph(
								letter,
								0.5 * base_x * font_scale + snx,
								0.5 * base_y * font_scale + sny,
								lr, sc, sc, ox, oy
							)
						else
							local letter_shaders = SMODS.resolve_ui_shaders(self, sh_cfg, nil)
							for si = 1, #letter_shaders do
								local v = letter_shaders[si]
								if v then self:set_letter_shader(v.shader, v.send, false, letter) end
								if l_outline then
									lg.setColor(l_outline)
									local outline_scale = (letter.text_outline_scale or cfg_outline_scale or 1) * g.TILESIZE
									for ox_i = -1, 1 do
										for oy_i = -1, 1 do
											if ox_i ~= 0 or oy_i ~= 0 then
												draw_dyna_glyph(
													letter,
													0.5 * (base_x + ox_i * outline_scale) * font_scale + snx,
													0.5 * (base_y + oy_i * outline_scale) * font_scale + sny,
													lr, sc, sc, ox, oy
												)
											end
										end
									end
									lg.setColor(col)
								end
								draw_dyna_glyph(
									letter,
									0.5 * base_x * font_scale + snx,
									0.5 * base_y * font_scale + sny,
									lr, sc, sc, ox, oy
								)
								if v then self:set_letter_shader() end
							end
						end
					end
				end
				lg.translate(dims.x * font_scale, 0)
			end
			lg.pop()

			if font_swapped then lg.setFont(prev_font) end
			add_to_drawhash(self)
			self.under_overlay = g.under_overlay
			if g.DEBUG then self:draw_boundingrect() end
			if self.font_buffer then
				self.font = self.font_buffer
				self.font_buffer = nil
			end
		end
		any_installed = true
	end

	-- 3B: JokerDisplayDynaText / JokerDisplayDynaTextView (Mods/JokerDisplay/src/ui.lua)
	local JDDyna = rawget(_G, "JokerDisplayDynaText")
	if type(JDDyna) == "table" and type(JDDyna._set_drawable) == "function" then
		JDDyna._set_drawable = function(self)
			local focused = self.strings[self.focused_string]
			local coloured = self:_coloured_text()
			self._cached_coloured = coloured
			if not self.drawable or self.drawable:getFont() ~= focused.font.FONT then
				self.drawable = lg.newText(focused.font.FONT)
			end
			self.drawable:set(coloured)
		end

		local function print_jd_text(coloured, drawable, font, scale)
			local ox = font.TEXT_OFFSET.x * scale * font.FONTSCALE / G.TILESIZE
			local oy = font.TEXT_OFFSET.y * scale * font.FONTSCALE / G.TILESIZE
			local sx = scale * font.squish * font.FONTSCALE / G.TILESIZE
			local sy = scale * font.FONTSCALE / G.TILESIZE
			if coloured and #coloured > 0 and font.FONT then
				local prev_font = lg.getFont()
				if font.FONT ~= prev_font then lg.setFont(font.FONT) end
				lg.print(coloured, ox, oy, 0, sx, sy)
				if font.FONT ~= prev_font then lg.setFont(prev_font) end
			elseif drawable then
				lg.draw(drawable, ox, oy, 0, sx, sy)
			end
		end

		if type(JDDyna.draw) == "function" then
			JDDyna.draw = function(self)
				local focused = self.strings[self.focused_string]
				local font = focused.font
				local scale = self.scale * (focused.entry_scale or 1)
				prep_draw(self, 1)
				lg.setColor(G.C.WHITE)
				print_jd_text(self._cached_coloured, self.drawable, font, scale)
				lg.pop()
			end
		end

		if type(JDDyna.draw_effect_letters) == "function" then
			JDDyna.draw_effect_letters = function(self, x, y, scale)
				local focused = self.strings[self.focused_string]
				local font = focused.font
				local fscale = font.FONTSCALE / G.TILESIZE
				local sx = scale * font.squish * fscale
				local sy = scale * fscale
				local cursor = x + font.TEXT_OFFSET.x * scale * fscale
				local baseline = y + font.TEXT_OFFSET.y * scale * fscale
				local prev_font = lg.getFont()
				local love_font = font.FONT
				local font_swapped = false
				for index, letter in ipairs(focused.letters) do
					self.text_effect.func(self, index, letter)
					local width, height = letter.dims.x * sx, letter.dims.y * sy
					local ch = letter.char
					if ch ~= " " and ch ~= "" then
						lg.setColor(JokerDisplay.get_display_colour(
							letter.colour or self.colours[index % #self.colours + 1]))
						local ox_p = cursor + width / 2 + letter.offset.x * sx
						local oy_p = baseline + height / 2 + letter.offset.y * sy
						if ch ~= nil and love_font then
							if not font_swapped and love_font ~= prev_font then
								lg.setFont(love_font)
								font_swapped = true
							end
							lg.print(ch, ox_p, oy_p, letter.r, sx * letter.scale, sy * letter.scale, letter.dims.x / 2, letter.dims.y / 2)
						elseif letter.letter then
							lg.draw(letter.letter, ox_p, oy_p, letter.r, sx * letter.scale, sy * letter.scale, letter.dims.x / 2, letter.dims.y / 2)
						end
					end
					cursor = cursor + width
				end
				if font_swapped then lg.setFont(prev_font) end
			end
		end

		local JDDynaView = rawget(_G, "JokerDisplayDynaTextView")
		if type(JDDynaView) == "table" and type(JDDynaView.draw) == "function" then
			JDDynaView.draw = function(self)
				local focused = self.source.strings[self.source.focused_string]
				local font = focused.font
				local scale = self.scale * (focused.entry_scale or 1)
				prep_draw(self, 1)
				lg.setColor(G.C.WHITE)
				print_jd_text(self.source._cached_coloured, self.source.drawable, font, scale)
				lg.pop()
			end
		end
	end

	-- 3C: UIElement:draw_self (engine/ui.lua)
	-- Track standard text drawables produced/reused by UIElement:update_text
	-- (keeping perf_shims.lua's reuse intact) so custom mod Text drawables
	-- automatically fall back to love.graphics.draw(cfg.text_drawable, ...).
	local UIE = rawget(_G, "UIElement")
	if type(UIE) == "table" and type(UIE.draw_self) == "function" then
		local owned_drawable = setmetatable({}, { __mode = "k" })

		-- Mark any existing UIT.T nodes already created during love.load.
		local function mark_existing(node)
			if type(node) ~= "table" then return end
			local cfg = node.config
			if cfg and cfg.text ~= nil and cfg.text_drawable ~= nil then
				owned_drawable[cfg] = cfg.text_drawable
			end
			local children = node.children
			if children then
				for _, c in pairs(children) do mark_existing(c) end
			end
		end
		if G and G.I and G.I.UIBOX then
			for _, box in pairs(G.I.UIBOX) do
				mark_existing(box.UIRoot)
			end
		end

		if type(UIE.update_text) == "function" then
			local raw_uie_update_text = UIE.update_text
			local function remember_owned(cfg, ...)
				if cfg.text_drawable ~= nil then
					owned_drawable[cfg] = cfg.text_drawable
				end
				return ...
			end
			UIE.update_text = function(self, ...)
				local cfg = self.config
				if cfg and cfg.text and not cfg.text_drawable then
					return remember_owned(cfg, raw_uie_update_text(self, ...))
				end
				return raw_uie_update_text(self, ...)
			end
		end

		local function draw_ui_outline(self, cfg, button_active, use_print, txt, tx_off, ty_off, scale, fscale_div, sx, sy, tilesize)
			if use_print then
				if not button_active or txt == "" then return end
				lg.setColor(cfg.text_outline)
				local outline_size = (cfg.text_outline_scale or 1) * tilesize
				for ox_i = -1, 1 do
					for oy_i = -1, 1 do
						if ox_i ~= 0 or oy_i ~= 0 then
							lg.print(
								txt,
								(tx_off + ox_i * outline_size) * scale * fscale_div,
								(ty_off + oy_i * outline_size) * scale * fscale_div,
								0, sx, sy
							)
							stats.ui_text_printed = stats.ui_text_printed + 1
						end
					end
				end
				lg.setColor(cfg.colour)
			else
				self:draw_text_outline(button_active)
			end
		end

		local raw_draw_self = UIE.draw_self
		UIE.draw_self = function(self)
			local g = G
			if self.UIT ~= g.UIT.T then
				return raw_draw_self(self)
			end
			if not self.states.visible then
				if self.config.force_focus then add_to_drawhash(self) end
				return
			end
			local cfg = self.config
			-- Rare decorations (outline/focus/strikethrough/underline/overline/chosen)
			-- fall through to the original implementation.
			if cfg.outline or (self.states.focus and self.states.focus.is)
				or cfg.strikethrough or cfg.underline or cfg.overline or cfg.chosen
			then
				return raw_draw_self(self)
			end

			if cfg.force_focus or cfg.force_collision or cfg.button_UIE or cfg.button or self.states.collide.can then
				add_to_drawhash(self)
			end

			local button_active = true
			if cfg.button or cfg.button_UIE then
				local parent = self.parent
				local plx = (parent and parent ~= self.UIBox and parent.layered_parallax.x or 0)
					+ (cfg.shadow and 0.4 * self.shadow_parrallax.x or 0) / g.TILESIZE
				local ply = (parent and parent ~= self.UIBox and parent.layered_parallax.y or 0)
					+ (cfg.shadow and 0.4 * self.shadow_parrallax.y or 0) / g.TILESIZE
				if cfg.button and ((self.last_clicked and self.last_clicked > g.TIMERS.REAL - 0.1)
					or ((self.states.hover.is or self.states.drag.is) and g.CONTROLLER.is_cursor_down))
				then
					local bdist = cfg.button_dist or 1
					plx = plx - 1.5 * self.shadow_parrallax.x / g.TILESIZE * bdist
					ply = ply - 1.5 * self.shadow_parrallax.y / g.TILESIZE * bdist
				end
				self.layered_parallax.x = plx
				self.layered_parallax.y = ply
				if cfg.button_UIE and not cfg.button_UIE.config.button then
					button_active = false
				end
			end

			if cfg.colour[4] > 0.01 and cfg.scale then
				local font_obj = cfg.font or (cfg.lang and cfg.lang.font) or (g.LANG and g.LANG.font)
				local love_font = font_obj and font_obj.FONT
				local txt = cfg.text
				local drawable = cfg.text_drawable
				local ttxt = type(txt)
				local use_print = (ttxt == "string" or ttxt == "number")
					and love_font ~= nil
					and drawable ~= nil
					and owned_drawable[cfg] == drawable

				local scale = cfg.scale
				local fscale = font_obj.FONTSCALE
				local fscale_div = fscale / g.TILESIZE
				local sx = scale * font_obj.squish * fscale_div
				local sy = scale * fscale_div
				local tx_off = font_obj.TEXT_OFFSET.x
				local ty_off = font_obj.TEXT_OFFSET.y
				local tp = self.ARGS.text_parallax
				if not tp then tp = {}; self.ARGS.text_parallax = tp end
				local inv_pf = -0.5 / (scale * fscale)
				local px = self.shadow_parrallax.x * inv_pf
				local py = self.shadow_parrallax.y * inv_pf
				tp.sx, tp.sy = px, py

				local prev_font
				local font_swapped = false
				if use_print and txt ~= "" then
					prev_font = lg.getFont()
					if love_font ~= prev_font then
						lg.setFont(love_font)
						font_swapped = true
					end
				end

				local shadows_on = g.SETTINGS.GRAPHICS.shadows == "On"
				local sh_cfg = cfg.shader
				local vert = cfg.vert

				-- Shadow pass (engine/ui.lua:738-758)
				if (cfg.button_UIE and button_active) or (not cfg.button_UIE and cfg.shadow and shadows_on) then
					prep_draw(self, 0.97)
					if vert then lg.translate(0, self.VT.h); lg.rotate(-math_pi / 2) end
					if (cfg.shadow or (cfg.button_UIE and button_active)) and shadows_on then
						lg.setColor(0, 0, 0, 0.3 * cfg.colour[4])
						local ox_s = (tx_off + (vert and -py or px)) * scale * fscale_div
						local oy_s = (ty_off + (vert and px or py)) * scale * fscale_div
						if not sh_cfg then
							if use_print then
								if txt ~= "" then
									lg.print(txt, ox_s, oy_s, 0, sx, sy)
									stats.ui_text_printed = stats.ui_text_printed + 1
								end
							else
								lg.draw(drawable, ox_s, oy_s, 0, sx, sy)
								stats.ui_text_fallback = stats.ui_text_fallback + 1
							end
						else
							local text_shaders = SMODS.resolve_ui_shaders(self, sh_cfg, nil)
							for i = 1, #text_shaders do
								local v = text_shaders[i]
								if v then self:set_text_shader(v.shader, v.send, true) end
								if use_print then
									if txt ~= "" then
										lg.print(txt, ox_s, oy_s, 0, sx, sy)
										stats.ui_text_printed = stats.ui_text_printed + 1
									end
								else
									lg.draw(drawable, ox_s, oy_s, 0, sx, sy)
									stats.ui_text_fallback = stats.ui_text_fallback + 1
								end
								if v then self:set_text_shader() end
							end
						end
					end
					lg.pop()
				end

				-- Foreground pass (engine/ui.lua:760-783)
				prep_draw(self, 1)
				if vert then lg.translate(0, self.VT.h); lg.rotate(-math_pi / 2) end
				if not button_active then
					lg.setColor(g.C.UI.TEXT_INACTIVE)
				else
					lg.setColor(cfg.colour)
				end
				local ox_m = tx_off * scale * fscale_div
				local oy_m = ty_off * scale * fscale_div

				if not sh_cfg then
					if cfg.text_outline then
						draw_ui_outline(self, cfg, button_active, use_print, txt, tx_off, ty_off, scale, fscale_div, sx, sy, g.TILESIZE)
					end
					if use_print then
						if txt ~= "" then
							lg.print(txt, ox_m, oy_m, 0, sx, sy)
							stats.ui_text_printed = stats.ui_text_printed + 1
						end
					else
						lg.draw(drawable, ox_m, oy_m, 0, sx, sy)
						stats.ui_text_fallback = stats.ui_text_fallback + 1
					end
				else
					local text_shaders = SMODS.resolve_ui_shaders(self, sh_cfg, nil)
					for i = 1, #text_shaders do
						local v = text_shaders[i]
						if v then self:set_text_shader(v.shader, v.send, false) end
						if cfg.text_outline then
							draw_ui_outline(self, cfg, button_active, use_print, txt, tx_off, ty_off, scale, fscale_div, sx, sy, g.TILESIZE)
						end
						if use_print then
							if txt ~= "" then
								lg.print(txt, ox_m, oy_m, 0, sx, sy)
								stats.ui_text_printed = stats.ui_text_printed + 1
							end
						else
							lg.draw(drawable, ox_m, oy_m, 0, sx, sy)
							stats.ui_text_fallback = stats.ui_text_fallback + 1
						end
						if v then self:set_text_shader() end
					end
				end
				lg.pop()

				if font_swapped then lg.setFont(prev_font) end
			end

			self.under_overlay = g.under_overlay
			if g.DEBUG then self:draw_boundingrect() end
		end

		M.mark_owned_text_drawable = function(cfg)
			if cfg and cfg.text_drawable ~= nil then
				owned_drawable[cfg] = cfg.text_drawable
			end
		end
		any_installed = true
	end

	if any_installed then installed.text_print = true end
	return any_installed
end
M.install_text_print = install_text_print

-- R4: Quick love.draw micro-wins ----------------------------------------------
-- Fast-return Node:draw_boundingrect when G.DEBUG is falsy (while still
-- updating self.under_overlay = G.under_overlay for tutorial/click masking).
-- Fast-path SMODS.resolve_ui_shaders returning a shared { false } when no
-- shader is configured (avoids 329 EMPTY(shaders) loops/frame).
local function install_draw_micro()
	if installed.draw_micro then return true end
	local any_installed = false

	local NodeCls = rawget(_G, "Node")
	if type(NodeCls) == "table" and type(NodeCls.draw_boundingrect) == "function" then
		local raw_dbr = NodeCls.draw_boundingrect
		NodeCls.draw_boundingrect = function(self)
			local g = G
			self.under_overlay = g.under_overlay
			if not g.DEBUG then return end
			return raw_dbr(self)
		end
		any_installed = true
	end

	if SMODS and type(SMODS.resolve_ui_shaders) == "function" then
		local NO_UI_SHADERS = { false }
		local raw_resolve = SMODS.resolve_ui_shaders
		SMODS.resolve_ui_shaders = function(node, shader, send)
			if not shader then
				stats.resolve_ui_shaders_fast = stats.resolve_ui_shaders_fast + 1
				return NO_UI_SHADERS
			end
			return raw_resolve(node, shader, send)
		end
		any_installed = true
	end

	if any_installed then installed.draw_micro = true end
	return any_installed
end
M.install_draw_micro = install_draw_micro

-- Install all shims after love.load finishes (after mods & perf_shims) --------
local function install_all()
	install_lazy_shader()
	install_uniform_dedup()
	install_game_draw()
	install_sprite_draw_shader()
	install_text_print()
	install_draw_micro()
	return installed
end
M.install_all = install_all

do
	local raw_load = love and love.load
	if type(raw_load) == "function" then
		local function after(...)
			install_all()
			return ...
		end
		love.load = function(...)
			return after(raw_load(...))
		end
	end
end

package.loaded["lovely_bake.render_shims"] = M
return M
