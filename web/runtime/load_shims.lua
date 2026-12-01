-- Startup and runtime load shims for the web build (PUC Lua 5.1 in wasm).
-- Web builds only. Intended to be required first in compat51_late.lua before
-- love.load (and before bench.lua / --append-main).
--
-- Optimizations included (all preserve gameplay, audio, fonts, deck skins,
-- and saves):
--   1. Lazy-load non-active TTF fonts in Game:set_language() with file+scale
--      deduplication (avoids decoding ~63 MB of unused CJK/Noto TTFs on boot).
--   2. Lazy-load unused demo logos (playstack_logo, localthunk_logo) and
--      inactive vanilla collab_* atlases in Game:set_render_settings(),
--      answering SMODS's columns/rows dimension scan from the 24-byte PNG
--      header without decoding. Reuse decoded core PNGs on the SMODS startup
--      reset while still creating separate Images.
--   3. Skip invisible WebGL clear/rectangle/print/present inside boot_timer
--      during love.load while keeping boot_timer callable and G.ARGS.bt
--      updated (so bench.lua still records boot phases).
--   4. O(N) table.concat replacement for STR_PACK (engine/string_packer.lua)
--      producing byte-for-byte identical output.
--   5. Cache love.filesystem.getInfo metadata for immutable read-only archive
--      paths (Mods/, resources/, localization/), never caching writable/save
--      paths and never handing out shared mutable tables.
--   6. Set G.FPS_CAP = math.huge so main.lua's per-frame 2 ms love.timer.sleep
--      (which hits Emscripten's synchronous JS _usleep busy-wait loop) never
--      fires, while leaving love.timer.sleep intact for crash handlers and
--      pthread builds.
--
-- Tests: luajit tests/bench/load_shims_check.lua
if rawget(_G, "jit") or rawget(_G, "__LOVELY_BAKE_LOAD_SHIMS") then return end
rawset(_G, "__LOVELY_BAKE_LOAD_SHIMS", true)

local M = {}
local type, pairs, ipairs, select, tostring = type, pairs, ipairs, select, tostring
local rawget, rawset, getmetatable, setmetatable = rawget, rawset, getmetatable, setmetatable
local pcall, error, assert = pcall, error, assert
local table_concat = table.concat
local unpack = unpack or table.unpack
local in_boot = false
local startup_atlas_data

local function upvalue(f, name)
	if type(f) ~= "function" or not debug or not debug.getupvalue then return nil end
	for i = 1, 255 do
		local n, v = debug.getupvalue(f, i)
		if not n then return nil end
		if n == name then return v end
	end
end

-- 1. O(N) STR_PACK -----------------------------------------------------------
-- Balatro's engine/string_packer.lua builds the serialized string with
-- `ret_str = ret_str .. i .. "=" .. v .. ","`, which is O(N^2) in PUC Lua 5.1.
-- Collect pieces into a single array and table.concat once for byte-for-byte
-- identical output in O(N) time.
do
	local raw_pack = rawget(_G, "STR_PACK")
	if type(raw_pack) == "function" then
		local fmt = upvalue(string.format, "raw_format") or string.format
		local function pack_table(data, out, n)
			n = n + 1
			out[n] = "{"
			for i, v in pairs(data) do
				local type_i, type_v = type(i), type(v)
				assert(type_i ~= "table", "Data table cannot have an table as a key reference")
				n = n + 1
				out[n] = "["
				n = n + 1
				if type_i == "string" then
					out[n] = fmt("%q", i)
				else
					out[n] = i
				end
				n = n + 1
				out[n] = "]="
				if type_v == "table" then
					if v.is and v:is(Object) then
						n = n + 1
						out[n] = '"MANUAL_REPLACE"'
					else
						n = pack_table(v, out, n)
					end
				else
					n = n + 1
					if type_v == "string" then
						out[n] = fmt("%q", v)
					elseif type_v == "boolean" then
						out[n] = v and "true" or "false"
					else
						out[n] = v
					end
				end
				n = n + 1
				out[n] = ","
			end
			n = n + 1
			out[n] = "}"
			return n
		end
		local function fast_pack(data, recursive)
			local out = {}
			local n = 0
			if not recursive then
				n = 1
				out[1] = "return "
			end
			pack_table(data, out, n)
			return table_concat(out)
		end
		rawset(_G, "STR_PACK", fast_pack)
		M.raw_STR_PACK = raw_pack
		M.STR_PACK = fast_pack
	end
end

-- 2. Read-only archive love.filesystem.getInfo cache -------------------------
-- SMODS mod loading checks getInfo 2-4x per file (NFS.getNormalizedPath,
-- NFS.getInfo, compat51 missing() guard in lfs.read/newFileData). Cache
-- immutable archive paths under Mods/, resources/, and localization/ while
-- NEVER caching writable/save paths and never exposing shared mutable tables.
do
	local lfs = love and love.filesystem
	local raw_getInfo = lfs and lfs.getInfo
	if type(raw_getInfo) == "function" then
		local cache = {} -- path -> false (missing) or { type, size, modtime }
		local stats = { hits = 0, misses = 0, bypass = 0 }
		M.getinfo_cache = stats
		M.clear_getinfo_cache = function()
			cache = {}
		end

		local function is_ro_path(p)
			if type(p) ~= "string" then return false end
			if p:find("..", 1, true) then return false end
			local b1 = p:byte(1)
			if b1 == 77 then -- 'M'
				return p:sub(1, 5) == "Mods/" or p == "Mods"
			elseif b1 == 114 then -- 'r'
				return p:sub(1, 10) == "resources/" or p == "resources"
			elseif b1 == 108 then -- 'l'
				return p:sub(1, 13) == "localization/" or p == "localization"
			end
			return false
		end

		lfs.getInfo = function(p, a, b)
			if not is_ro_path(p) then
				stats.bypass = stats.bypass + 1
				return raw_getInfo(p, a, b)
			end
			local filter, out
			if type(a) == "table" then
				out = a
			else
				filter = a
				out = b
			end
			local c = cache[p]
			if c == nil then
				stats.misses = stats.misses + 1
				local res = raw_getInfo(p)
				if res == nil then
					cache[p] = false
					return nil
				end
				c = { type = res.type, size = res.size, modtime = res.modtime }
				cache[p] = c
			else
				stats.hits = stats.hits + 1
			end
			if c == false then return nil end
			if filter ~= nil and c.type ~= filter then return nil end
			if type(out) == "table" then
				out.type = c.type
				out.size = c.size
				out.modtime = c.modtime
				return out
			end
			return { type = c.type, size = c.size, modtime = c.modtime }
		end

		-- Safety net: invalidate cache if anything ever mutates a cached path
		-- or mounts/unmounts an archive.
		local function wrap_mutator(name)
			local raw = lfs[name]
			if type(raw) ~= "function" then return end
			lfs[name] = function(p, ...)
				if type(p) == "string" and is_ro_path(p) then
					cache[p] = nil
				end
				return raw(p, ...)
			end
		end
		wrap_mutator("write")
		wrap_mutator("append")
		wrap_mutator("createDirectory")
		wrap_mutator("remove")
		for _, mname in ipairs({ "mount", "unmount" }) do
			local raw = lfs[mname]
			if type(raw) == "function" then
				lfs[mname] = function(...)
					cache = {}
					return raw(...)
				end
			end
		end
	end
end

-- 3. Lazy-load non-active TTF fonts in Game:set_language() -------------------
-- Game:set_language() eagerly loads all 9 TTF fonts (63 MB uncompressed CJK/
-- Noto fonts, ~325 ms) and loads m6x11plus.ttf twice at identical scale.
-- Eagerly load only the active language font (deduplicating identical file +
-- render_scale) and lazily load other G.FONTS entries on first .FONT access.
do
	local lg = love and love.graphics
	if type(Game) == "table" and type(Game.set_language) == "function" and lg and type(lg.newFont) == "function" then
		local raw_set_language = Game.set_language
		local LAZY_FONT = {}
		local font_cache = {} -- "file\0scale" -> Font
		local stats = { loaded = 0, deferred = 0, deduped = 0 }
		M.lazy_fonts = stats

		local function load_font(file, scale)
			local key = file .. "\0" .. tostring(scale)
			local cached = font_cache[key]
			if cached ~= nil then
				stats.deduped = stats.deduped + 1
				return cached
			end
			local f = lg.newFont(file, scale)
			font_cache[key] = f
			stats.loaded = stats.loaded + 1
			return f
		end

		local function attach_lazy_font(entry, file, scale)
			rawset(entry, "FONT", nil)
			setmetatable(entry, {
				__index = function(t, k)
					if k == "FONT" then
						local f = load_font(file, scale)
						rawset(t, "FONT", f)
						setmetatable(t, nil)
						return f
					end
				end,
			})
			stats.deferred = stats.deferred + 1
		end

		Game.set_language = function(self, ...)
			local first_init = (self.LANGUAGES == nil)
			local saved_newFont
			if first_init then
				saved_newFont = lg.newFont
				lg.newFont = function(file, scale, ...)
					if type(file) == "string" and select("#", ...) == 0 then
						return { [LAZY_FONT] = true, file = file, scale = scale }
					end
					return saved_newFont(file, scale, ...)
				end
			end
			local res = { pcall(raw_set_language, self, ...) }
			if saved_newFont then
				lg.newFont = saved_newFont
			end
			if not res[1] then
				error(res[2], 0)
			end
			if first_init and type(self.FONTS) == "table" then
				local active = self.LANG and self.LANG.font
				for _, entry in ipairs(self.FONTS) do
					local sentinel = type(entry) == "table" and rawget(entry, "FONT")
					if type(sentinel) == "table" and sentinel[LAZY_FONT] then
						if entry == active then
							rawset(entry, "FONT", load_font(sentinel.file, sentinel.scale))
						else
							attach_lazy_font(entry, sentinel.file, sentinel.scale)
						end
					end
				end
			elseif self.LANG and self.LANG.font then
				-- Switching language: materialize the newly active font immediately.
				local _ = self.LANG.font.FONT
			end
			return unpack(res, 2, table.maxn(res))
		end
	end
end

-- 4. Lazy-load unused demo logos & inactive vanilla collab_* atlases ---------
-- Game:set_render_settings() loads playstack-logo.png (1417x1417),
-- localthunk-logo.png (1390x560), and 48 vanilla collab_*.png atlases.
-- SMODS also wraps Game.set_render_settings() later to iterate G.ASSET_ATLAS
-- and compute atlas.columns/rows via atlas.image:getWidth()/getHeight().
-- Track set_render_settings call depth via Game's metatable (preserving Object
-- in the chain) so SMODS's post-loop gets exact dimensions from the 24-byte
-- PNG IHDR header without decoding, while real Sprite/draw accesses outside
-- set_render_settings load the Image + apply setMipmapFilter and cache it.
do
	local lg = love and love.graphics
	local lfs = love and love.filesystem
	local li = love and love.image
	if type(Game) == "table" and type(Game.set_render_settings) == "function" and lg and type(lg.newImage) == "function" then
		local raw_set_render_settings = Game.set_render_settings
		local LAZY_IMG = {}
		local in_srs = 0
		local stats = { deferred = 0, loaded = 0, probes = 0 }
		M.lazy_atlases = stats

		local function copy_opts(opts)
			if type(opts) ~= "table" then return opts end
			local copy = {}
			for k, v in pairs(opts) do copy[k] = v end
			return copy
		end

		local function png_dimensions(path, dpiscale, entry)
			if lfs and type(lfs.read) == "function" then
				local hdr = lfs.read(path, 24)
				if type(hdr) == "string" and #hdr >= 24 and hdr:sub(1, 8) == "\137PNG\r\n\26\n" then
					local b17, b18, b19, b20, b21, b22, b23, b24 = hdr:byte(17, 24)
					local w = ((b17 * 256 + b18) * 256 + b19) * 256 + b20
					local h = ((b21 * 256 + b22) * 256 + b23) * 256 + b24
					local scale = (type(dpiscale) == "number" and dpiscale > 0) and dpiscale or 1
					return w / scale, h / scale
				end
			end
			if type(entry) == "table" and type(entry.px) == "number" and type(entry.py) == "number" then
				if type(entry.name) == "string" and entry.name:sub(1, 7) == "collab_" then
					return entry.px * 3, entry.py
				end
				return entry.px, entry.py
			end
			return 0, 0
		end

		local function collect_active_collabs(game)
			local active = {}
			local deck = game and game.SETTINGS and game.SETTINGS.CUSTOM_DECK
			local collabs = deck and deck.Collabs
			if type(collabs) ~= "table" then return active end
			local smods_skins = rawget(_G, "SMODS") and SMODS.DeckSkins
			for _, collab in pairs(collabs) do
				if type(collab) == "string" and collab ~= "default" then
					active[collab] = true
					active[collab .. "_1"] = true
					active[collab .. "_2"] = true
					local skin = smods_skins and smods_skins[collab]
					if type(skin) == "table" then
						if type(skin.atlas) == "string" then active[skin.atlas] = true end
						if type(skin.lc_atlas) == "string" then active[skin.lc_atlas] = true end
						if type(skin.hc_atlas) == "string" then active[skin.hc_atlas] = true end
						if type(skin.palettes) == "table" then
							for _, pal in ipairs(skin.palettes) do
								if type(pal) == "table" then
									if type(pal.atlas) == "string" then active[pal.atlas] = true end
									if type(pal.lc_atlas) == "string" then active[pal.lc_atlas] = true end
									if type(pal.hc_atlas) == "string" then active[pal.hc_atlas] = true end
								end
							end
						end
					end
				end
			end
			return active
		end

		local function is_lazy_atlas_path(path, active_collabs)
			if type(path) ~= "string" then return false end
			if path == "resources/textures/1x/playstack-logo.png"
				or path == "resources/textures/2x/playstack-logo.png"
				or path == "resources/textures/1x/localthunk-logo.png"
				or path == "resources/textures/2x/localthunk-logo.png" then
				return true
			end
			local cname = path:match("^resources/textures/%dx/collabs/(collab_[%w_]+)%.png$")
			if cname and not active_collabs[cname] then
				return true
			end
			return false
		end

		local function make_stub(path, opts)
			local stub = {
				[LAZY_IMG] = true,
				path = path,
				opts = copy_opts(opts),
				mipmap = nil,
				entry = nil,
				_w = nil,
				_h = nil,
			}
			function stub:setMipmapFilter(mode, sharpness)
				self.mipmap = { mode, sharpness }
			end
			local function ensure_dims(s)
				if s._w == nil then
					local scale = type(s.opts) == "table" and s.opts.dpiscale or 1
					s._w, s._h = png_dimensions(s.path, scale, s.entry)
				end
				return s._w, s._h
			end
			function stub:getWidth()
				local w = ensure_dims(self)
				return w
			end
			function stub:getHeight()
				local _, h = ensure_dims(self)
				return h
			end
			function stub:getDimensions()
				return ensure_dims(self)
			end
			return stub
		end

		local function attach_lazy_atlas(entry, stub)
			stub.entry = entry
			rawset(entry, "image", nil)
			setmetatable(entry, {
				__index = function(t, k)
					if k ~= "image" then return nil end
					if in_srs > 0 then
						stats.probes = stats.probes + 1
						return stub
					end
					local img = lg.newImage(stub.path, stub.opts)
					if stub.mipmap and img and img.setMipmapFilter then
						img:setMipmapFilter(stub.mipmap[1], stub.mipmap[2])
					end
					rawset(t, "image", img)
					setmetatable(t, nil)
					stats.loaded = stats.loaded + 1
					return img
				end,
			})
			stats.deferred = stats.deferred + 1
		end

		-- Only these vanilla PNGs are decoded in both marked startup passes.
		local core_png = {
			["8BitDeck.png"] = true, ["8BitDeck_opt2.png"] = true,
			["BlindChips.png"] = true, ["Enhancers.png"] = true, ["Jokers.png"] = true,
			["ShopSignAnimation.png"] = true, ["Tarots.png"] = true, ["Vouchers.png"] = true,
			["balatro.png"] = true, ["boosters.png"] = true, ["chips.png"] = true,
			["gamepad_ui.png"] = true, ["icons.png"] = true, ["stickers.png"] = true,
			["tags.png"] = true, ["ui_assets.png"] = true, ["ui_assets_opt2.png"] = true,
		}
		local active_pass

		M.startup_atlas_pass = function(game, reuse)
			if not in_boot or active_pass or game ~= rawget(_G, "G") or not li or not lfs
				or type(lfs.getSource) ~= "function" or type(lfs.getRealDirectory) ~= "function" then
				return game:set_render_settings()
			end
			local scale = game.SETTINGS.GRAPHICS.texture_scaling or 2
			local source = lfs.getSource()
			if not reuse then
				startup_atlas_data = { scale = scale, source = source, images = {} }
			end
			local pass = startup_atlas_data
			if reuse then startup_atlas_data = nil end
			if not pass or not source or source == "" or pass.source ~= source or pass.scale ~= scale
				or (scale ~= 1 and scale ~= 2) then
				return game:set_render_settings()
			end
			pass.game = game
			pass.reuse = reuse
			pass.prefix = "resources/textures/" .. scale .. "x/"
			active_pass = pass
			local res = { pcall(game.set_render_settings, game) }
			active_pass = nil
			if not res[1] then
				startup_atlas_data = nil
				error(res[2], 0)
			end
			return unpack(res, 2, table.maxn(res))
		end

		local function matches_core_png(pass, path, opts)
			if type(path) ~= "string" or path:sub(1, #pass.prefix) ~= pass.prefix
				or not core_png[path:sub(#pass.prefix + 1)] or type(opts) ~= "table"
				or opts.mipmaps ~= true or opts.dpiscale ~= pass.scale then
				return false
			end
			for key in pairs(opts) do
				if key ~= "mipmaps" and key ~= "dpiscale" then return false end
			end
			-- Saves or mounted mods can shadow an archive path.
			return lfs.getRealDirectory(path) == pass.source
		end

		local function new_core_image(pass, constructor, path, opts)
			local decode = li.newImageData
			local previous = pass.images[path]
			if type(decode) ~= "function" then return constructor(path, opts) end
			if pass.reuse then
				pass.images[path] = nil
				if not previous or previous.decode ~= decode or previous.constructor ~= constructor then
					return constructor(path, opts)
				end
			end
			-- Keep the path and settings going through the usual newImage
			-- chain, including compat51's NPOT and mipmap handling. Only
			-- substitute its matching decode, for this constructor call.
			local function scoped_decode(src, ...)
				if src ~= path or select("#", ...) ~= 0 then return decode(src, ...) end
				if previous and pass.reuse then
					local data = previous.data
					previous = nil
					return data
				end
				local data = decode(src)
				if not pass.reuse then
					pass.images[path] = { data = data, decode = decode, constructor = constructor }
				end
				return data
			end
			li.newImageData = scoped_decode
			local ok, result = pcall(constructor, path, opts)
			if li.newImageData == scoped_decode then li.newImageData = decode end
			if not ok then error(result, 0) end
			return result
		end

		local function inner_srs(self, ...)
			local active_collabs = collect_active_collabs(self)
			local pass = active_pass
			if pass and pass.game ~= self then pass = nil end
			local saved_newImage = lg.newImage
			lg.newImage = function(path, opts, ...)
				if select("#", ...) == 0 then
					if is_lazy_atlas_path(path, active_collabs) then
						return make_stub(path, opts)
					end
					if pass and matches_core_png(pass, path, opts) then
						return new_core_image(pass, saved_newImage, path, opts)
					end
				end
				return saved_newImage(path, opts, ...)
			end
			local res = { pcall(raw_set_render_settings, self, ...) }
			lg.newImage = saved_newImage
			if not res[1] then
				error(res[2], 0)
			end
			if type(self.ASSET_ATLAS) == "table" then
				for _, entry in pairs(self.ASSET_ATLAS) do
					if type(entry) == "table" then
						local img = rawget(entry, "image")
						if type(img) == "table" and img[LAZY_IMG] then
							attach_lazy_atlas(entry, img)
						end
					end
				end
			end
			return unpack(res, 2, table.maxn(res))
		end

		local function wrap_outer(fn)
			return function(...)
				in_srs = in_srs + 1
				local res = { pcall(fn, ...) }
				in_srs = in_srs - 1
				if not res[1] then
					error(res[2], 0)
				end
				return unpack(res, 2, table.maxn(res))
			end
		end

		local current_srs = wrap_outer(inner_srs)
		rawset(Game, "set_render_settings", nil)
		local orig_mt = getmetatable(Game)
		local orig_index = orig_mt and orig_mt.__index
		local orig_newindex = orig_mt and orig_mt.__newindex
		local proxy_mt = {
			__index = function(t, k)
				if k == "set_render_settings" then return current_srs end
				if orig_index ~= nil then
					if type(orig_index) == "function" then return orig_index(t, k) end
					return orig_index[k]
				end
			end,
			__newindex = function(t, k, v)
				if k == "set_render_settings" and type(v) == "function" then
					current_srs = wrap_outer(v)
					return
				end
				if orig_newindex ~= nil then
					if type(orig_newindex) == "function" then return orig_newindex(t, k, v) end
					orig_newindex[k] = v
					return
				end
				rawset(t, k, v)
			end,
			__call = orig_mt and orig_mt.__call,
		}
		if orig_mt ~= nil then
			setmetatable(proxy_mt, orig_mt)
		end
		setmetatable(Game, proxy_mt)

		-- The proxy exists only to catch SMODS's wrap of set_render_settings
		-- while the mods load inside love.load. Leaving it on Game puts an
		-- __index function call on every read of a name Game does not define
		-- for the whole session. After the game's love.load returns, store the
		-- final wrapper directly on Game and restore the original metatable.
		local function finish_proxy()
			if getmetatable(Game) ~= proxy_mt then return end
			rawset(Game, "set_render_settings", current_srs)
			setmetatable(Game, orig_mt)
		end
		local raw_load = love and love.load
		if type(raw_load) == "function" then
			love.load = function(...)
				local res = { pcall(raw_load, ...) }
				finish_proxy()
				if not res[1] then error(res[2], 0) end
				return unpack(res, 2, table.maxn(res))
			end
		end
	end
end

-- 5. Skip invisible boot_timer WebGL draws during love.load ------------------
-- During love.load the #canvas is hidden and JS never yields to the compositor,
-- so 50+ boot_timer calls to clear/rectangle/print/present are invisible.
-- Skip the GL work during love.load while updating G.ARGS.bt and leaving
-- boot_timer callable so bench.lua can wrap it to time boot phases.
do
	local raw_bt = rawget(_G, "boot_timer")
	local raw_load = love and love.load
	local getTime = love and love.timer and love.timer.getTime
	if type(raw_bt) == "function" then
		local stats = { skipped = 0, passed = 0 }
		M.boot_timer_stats = stats
		M.raw_boot_timer = raw_bt

		if type(raw_load) == "function" then
			love.load = function(...)
				in_boot = true
				local res = { pcall(raw_load, ...) }
				in_boot = false
				startup_atlas_data = nil
				if not res[1] then
					error(res[2], 0)
				end
				return unpack(res, 2, table.maxn(res))
			end
		end

		local function fast_boot_timer(_label, _next, progress)
			if in_boot then
				stats.skipped = stats.skipped + 1
				local GG = rawget(_G, "G")
				if GG and GG.ARGS and getTime then
					GG.ARGS.bt = getTime()
				end
				return
			end
			stats.passed = stats.passed + 1
			return raw_bt(_label, _next, progress)
		end
		rawset(_G, "boot_timer", fast_boot_timer)
		M.boot_timer = fast_boot_timer
	end
end

-- 6. Disable main.lua's 2 ms love.timer.sleep spin-lock on web ---------------
-- main.lua:994-995 sets G.FPS_CAP = G.FPS_CAP or 500 and calls
-- love.timer.sleep(1/G.FPS_CAP - run_time) when a frame finishes in < 2 ms.
-- In love.js, love.timer.sleep hits Emscripten's synchronous JS _usleep busy-
-- wait loop. Browser rAF already paces frames to vsync, so setting
-- G.FPS_CAP = math.huge disables the per-frame spin without touching
-- love.timer.sleep (preserving crash handlers and pthread thread servicing).
do
	local function disable_fps_cap(game)
		if type(game) == "table" then
			game.FPS_CAP = math.huge
		end
	end
	if type(Game) == "table" and type(Game.set_globals) == "function" then
		local raw_set_globals = Game.set_globals
		Game.set_globals = function(self, ...)
			local res = { pcall(raw_set_globals, self, ...) }
			if not res[1] then error(res[2], 0) end
			disable_fps_cap(self)
			return unpack(res, 2, table.maxn(res))
		end
	end
	disable_fps_cap(rawget(_G, "G"))
	M.fps_cap_disabled = true
end

package.loaded["lovely_bake.load_shims"] = M
return M
