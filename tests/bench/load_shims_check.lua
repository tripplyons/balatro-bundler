-- luajit tests/bench/load_shims_check.lua
-- Unit and regression tests for web/runtime/load_shims.lua.
-- Like perf_shims_check.lua, hides `jit` while loading the web-only shims.
local J = jit
local fails = 0
local function check(what, a, b)
	if a ~= b then
		fails = fails + 1
		print("FAIL " .. what .. ": " .. tostring(a) .. " ~= " .. tostring(b))
	end
end

-- 0. Guard check under LuaJIT: must be a no-op when `jit` is present.
assert(dofile("web/runtime/load_shims.lua") == nil, "should skip when jit is present")
assert(rawget(_G, "__LOVELY_BAKE_LOAD_SHIMS") == nil, "flag should stay unset under jit")

-- Minimal Object class, verbatim from engine/object.lua.
Object = {}
Object.__index = Object
function Object:init() end
function Object:extend()
	local cls = {}
	for k, v in pairs(self) do
		if k:find("__") == 1 then cls[k] = v end
	end
	cls.__index = cls
	cls.super = self
	setmetatable(cls, self)
	return cls
end
function Object:is(T)
	local mt = getmetatable(self)
	while mt do
		if mt == T then return true end
		mt = getmetatable(mt)
	end
	return false
end
function Object:__call(...)
	local obj = setmetatable({}, self)
	obj:init(...)
	return obj
end

-- Verbatim STR_PACK from engine/string_packer.lua.
function STR_PACK(data, recursive)
	local ret_str = (recursive and "" or "return ") .. "{"
	for i, v in pairs(data) do
		local type_i, type_v = type(i), type(v)
		assert((type_i ~= "table"), "Data table cannot have an table as a key reference")
		if type_i == "string" then
			i = "[" .. string.format("%q", i) .. "]"
		else
			i = "[" .. i .. "]"
		end
		if type_v == "table" then
			if v.is and v:is(Object) then
				v = [["]] .. "MANUAL_REPLACE" .. [["]]
			else
				v = STR_PACK(v, true)
			end
		else
			if type_v == "string" then v = string.format("%q", v) end
			if type_v == "boolean" then v = v and "true" or "false" end
		end
		ret_str = ret_str .. i .. "=" .. v .. ","
	end
	return ret_str .. "}"
end
local orig_pack = STR_PACK

-- Helper to build a minimal 24-byte PNG header with big-endian width/height.
local function png_hdr(w, h)
	local function u32be(n)
		local b4 = n % 256; n = (n - b4) / 256
		local b3 = n % 256; n = (n - b3) / 256
		local b2 = n % 256; n = (n - b2) / 256
		local b1 = n % 256
		return string.char(b1, b2, b3, b4)
	end
	return "\137PNG\r\n\26\n\0\0\0\13IHDR" .. u32be(w) .. u32be(h)
end

-- Mock LOVE environment for all shims.
local now = 10.0
local raw_getinfo_calls = 0
local fs_files = {
	["Mods/smods/src/core.lua"] = { type = "file", size = 1234, modtime = 100 },
	["Mods/smods"] = { type = "directory", size = 0, modtime = 100 },
	["Mods/Paperback/assets/1x/jokers.png"] = { type = "file", size = 4096, modtime = 100 },
	["Mods/Paperback/assets/2x/jokers.png"] = { type = "file", size = 8192, modtime = 100 },
	["resources/fonts/m6x11plus.ttf"] = { type = "file", size = 35000, modtime = 200 },
	["resources/fonts/NotoSansJP-Bold.ttf"] = { type = "file", size = 5700000, modtime = 200 },
	["resources/fonts/NotoSansSC-Bold.ttf"] = { type = "file", size = 10600000, modtime = 200 },
	["resources/textures/1x/8BitDeck.png"] = { type = "file", size = 2048, modtime = 200 },
	["resources/textures/2x/8BitDeck.png"] = { type = "file", size = 4096, modtime = 200 },
	["resources/textures/1x/playstack-logo.png"] = { type = "file", size = 80000, modtime = 200 },
	["resources/textures/1x/localthunk-logo.png"] = { type = "file", size = 40000, modtime = 200 },
	["resources/textures/1x/collabs/collab_TW_1.png"] = { type = "file", size = 1024, modtime = 200 },
	["resources/textures/2x/collabs/collab_TW_1.png"] = { type = "file", size = 2048, modtime = 200 },
	["resources/textures/1x/collabs/collab_AC_1.png"] = { type = "file", size = 1024, modtime = 200 },
	["resources/textures/2x/collabs/collab_AC_1.png"] = { type = "file", size = 2048, modtime = 200 },
	["resources/textures/1x/collabs/collab_AC_2.png"] = { type = "file", size = 1024, modtime = 200 },
	["resources/textures/2x/collabs/collab_AC_2.png"] = { type = "file", size = 2048, modtime = 200 },
	["localization/en-us.lua"] = { type = "file", size = 90000, modtime = 300 },
	["settings.jkr"] = { type = "file", size = 400, modtime = 500 },
	["1/profile.jkr"] = { type = "file", size = 800, modtime = 500 },
	["config/Handy.jkr"] = { type = "file", size = 200, modtime = 500 },
}
local png_headers = {
	["resources/textures/1x/playstack-logo.png"] = png_hdr(1417, 1417),
	["resources/textures/1x/localthunk-logo.png"] = png_hdr(1390, 560),
	["resources/textures/1x/collabs/collab_AC_1.png"] = png_hdr(213, 95),
	["resources/textures/1x/collabs/collab_AC_2.png"] = png_hdr(213, 95),
	["resources/textures/1x/collabs/collab_TW_1.png"] = png_hdr(213, 95),
	["resources/textures/2x/collabs/collab_AC_1.png"] = png_hdr(426, 190),
	["resources/textures/2x/collabs/collab_AC_2.png"] = png_hdr(426, 190),
	["resources/textures/2x/collabs/collab_TW_1.png"] = png_hdr(426, 190),
}

local font_loads = {}
local image_loads = {}
local image_source_overrides = {}
local function mock_image(path, opts)
	local img = {
		path = path,
		opts = opts,
		mipmap_calls = {},
		w = (path:find("collab_") and 213) or (path:find("playstack") and 1417) or (path:find("localthunk") and 1390) or 710,
		h = (path:find("collab_") and 95) or (path:find("playstack") and 1417) or (path:find("localthunk") and 560) or 95,
	}
	function img:setMipmapFilter(mode, level) self.mipmap_calls[#self.mipmap_calls + 1] = { mode, level } end
	function img:getWidth() return self.w end
	function img:getHeight() return self.h end
	function img:getDimensions() return self.w, self.h end
	return img
end

love = {
	timer = {
		getTime = function() return now end,
		sleep = function() end,
	},
	filesystem = {
		getInfo = function(p, a, b)
			raw_getinfo_calls = raw_getinfo_calls + 1
			local filter, out
			if type(a) == "table" then out = a else filter, out = a, b end
			local e = fs_files[p]
			if not e then return nil end
			if filter and e.type ~= filter then return nil end
			out = out or {}
			out.type, out.size, out.modtime = e.type, e.size, e.modtime
			return out
		end,
		read = function(p, n)
			local h = png_headers[p]
			if h then return n and h:sub(1, n) or h end
			return nil
		end,
		write = function(p) return true end,
		append = function(p) return true end,
		createDirectory = function(p) return true end,
		remove = function(p) fs_files[p] = nil; return true end,
		mount = function() return true end,
		unmount = function() return true end,
		getSource = function() return "/game.data" end,
		getRealDirectory = function(p) return image_source_overrides[p] or "/game.data" end,
	},
	image = { newImageData = function(path) return { path = path } end },
	graphics = {
		newFont = function(file, scale)
			font_loads[#font_loads + 1] = { file = file, scale = scale }
			return { _font = true, file = file, scale = scale }
		end,
		newImage = function(path, opts)
			image_loads[#image_loads + 1] = { path = path, opts = opts }
			local img = mock_image(path, opts)
			img.data = love.image.newImageData(path)
			return img
		end,
	},
}

local boot_draws = 0
function boot_timer(_label, _next, progress)
	boot_draws = boot_draws + 1
	G.ARGS.bt = love.timer.getTime()
end

-- Mock Game class (inherits Object, matching game.lua).
Game = Object:extend()
function Game:set_globals()
	self.TILESIZE = 20
	self.ARGS = {}
	self.ASSET_ATLAS = {}
	self.ANIMATION_ATLAS = {}
	self.SETTINGS = {
		language = "en-us",
		GRAPHICS = { texture_scaling = 1 },
		CUSTOM_DECK = {
			Collabs = { Spades = "collab_TW", Hearts = "default", Clubs = "default", Diamonds = "default" },
		},
	}
end
function Game:init()
	self:set_globals()
end
function Game:set_language()
	if not self.LANGUAGES then
		self.LANGUAGES = {
			["en-us"] = { font = 1, label = "English" },
			["ja"] = { font = 5, label = "Japanese" },
			["zh_CN"] = { font = 2, label = "Chinese" },
		}
		self.FONTS = {
			{ file = "resources/fonts/m6x11plus.ttf", render_scale = self.TILESIZE * 10 },
			{ file = "resources/fonts/NotoSansSC-Bold.ttf", render_scale = self.TILESIZE * 7 },
			{ file = "resources/fonts/missing.ttf", render_scale = self.TILESIZE * 7 },
			{ file = "resources/fonts/m6x11plus.ttf", render_scale = self.TILESIZE * 10 },
			{ file = "resources/fonts/NotoSansJP-Bold.ttf", render_scale = self.TILESIZE * 7 },
		}
		for _, v in ipairs(self.FONTS) do
			if love.filesystem.getInfo(v.file) then
				v.FONT = love.graphics.newFont(v.file, v.render_scale)
			end
		end
		for _, v in pairs(self.LANGUAGES) do
			v.font = self.FONTS[v.font]
		end
	end
	self.LANG = self.LANGUAGES[self.SETTINGS.real_language or self.SETTINGS.language] or self.LANGUAGES["en-us"]
end
function Game:set_render_settings()
	local scale = self.SETTINGS.GRAPHICS.texture_scaling or 2
	self.asset_atli = {
		{ name = "cards_1", path = "resources/textures/" .. scale .. "x/8BitDeck.png", px = 71, py = 95 },
		{ name = "collab_TW_1", path = "resources/textures/" .. scale .. "x/collabs/collab_TW_1.png", px = 71, py = 95 },
		{ name = "collab_AC_1", path = "resources/textures/" .. scale .. "x/collabs/collab_AC_1.png", px = 71, py = 95 },
		{ name = "collab_AC_2", path = "resources/textures/" .. scale .. "x/collabs/collab_AC_2.png", px = 71, py = 95 },
		{ name = "mod_atlas", path = "Mods/Paperback/assets/" .. scale .. "x/jokers.png", px = 71, py = 95 },
	}
	self.asset_images = {
		{ name = "playstack_logo", path = "resources/textures/1x/playstack-logo.png", px = 1417, py = 1417 },
		{ name = "localthunk_logo", path = "resources/textures/1x/localthunk-logo.png", px = 1390, py = 560 },
	}
	for i = 1, #self.asset_atli do
		local a = self.asset_atli[i]
		local entry = { name = a.name, px = a.px, py = a.py }
		entry.image = love.graphics.newImage(a.path, { mipmaps = true, dpiscale = scale })
		entry.image:setMipmapFilter("linear", 0.5)
		self.ASSET_ATLAS[a.name] = entry
	end
	for i = 1, #self.asset_images do
		local a = self.asset_images[i]
		local entry = { name = a.name, px = a.px, py = a.py }
		entry.image = love.graphics.newImage(a.path, { mipmaps = true, dpiscale = 1 })
		self.ASSET_ATLAS[a.name] = entry
	end
	return "srs_ok"
end

G = Game()

local load_atlases
local mt_in_load
function love.load()
	mt_in_load = getmetatable(Game)
	now = 11.25
	boot_timer("a", "b", 0.5)
	if load_atlases then load_atlases() end
	now = 12.50
	boot_timer("b", "c", 1.0)
	return "loaded"
end

-- Load compat51 (for raw_format upvalue compatibility) and load_shims with jit hidden.
jit = nil
dofile("web/runtime/compat51.lua")
local S = dofile("web/runtime/load_shims.lua")
assert(dofile("web/runtime/load_shims.lua") == nil, "second load should be a no-op")
jit = J

assert(type(S) == "table" and package.loaded["lovely_bake.load_shims"] == S, "module not registered")

-- 1. STR_PACK byte-for-byte parity -------------------------------------------
assert(STR_PACK ~= orig_pack and STR_PACK == S.STR_PACK, "STR_PACK not replaced")
local DummyObj = Object:extend()
local inst = DummyObj()
local pack_samples = {
	{},
	{ 1, 2, 3 },
	{ a = 1, b = -3.5, c = 0, d = true, e = false },
	{ ["quote\"here"] = "line1\nline2\\slash\"q", [10] = "ten" },
	{ nested = { x = { y = { z = "deep" } }, arr = { 10, 20, 30 } }, obj = inst },
}
for idx, sample in ipairs(pack_samples) do
	local r1 = orig_pack(sample)
	local r2 = STR_PACK(sample)
	check("STR_PACK sample " .. idx, r2, r1)
	check("STR_PACK recursive " .. idx, STR_PACK(sample, true), orig_pack(sample, true))
	-- Verify round-trip via loadstring for non-object samples
	local ok, tbl = pcall(assert(loadstring(r2)))
	check("STR_PACK loadstring " .. idx, ok and type(tbl), true and "table")
end
-- Error on table key matches original
local ok1, e1 = pcall(orig_pack, { [{}] = 1 })
local ok2, e2 = pcall(STR_PACK, { [{}] = 1 })
check("STR_PACK table key error ok", ok1, ok2)
check("STR_PACK table key error msg", tostring(e2):find("Data table cannot have an table as a key reference", 1, true) ~= nil, true)

-- 2. love.filesystem.getInfo read-only cache ---------------------------------
raw_getinfo_calls = 0
local i1 = love.filesystem.getInfo("Mods/smods/src/core.lua")
check("getInfo ro miss calls raw", raw_getinfo_calls, 1)
check("getInfo ro file type", i1 and i1.type, "file")
check("getInfo ro file size", i1 and i1.size, 1234)
i1.name = "mutated_by_nativefs"
i1.type = "corrupted"
local i2 = love.filesystem.getInfo("Mods/smods/src/core.lua")
check("getInfo ro hit avoids raw", raw_getinfo_calls, 1)
check("getInfo ro hit returns fresh table", i2 ~= i1, true)
check("getInfo ro hit not mutated", i2 and i2.name, nil)
check("getInfo ro hit type intact", i2 and i2.type, "file")
check("getInfo ro filter mismatch returns nil", love.filesystem.getInfo("Mods/smods/src/core.lua", "directory"), nil)
check("getInfo ro filter match returns info", love.filesystem.getInfo("Mods/smods/src/core.lua", "file").size, 1234)
local out_tbl = {}
local i3 = love.filesystem.getInfo("Mods/smods/src/core.lua", out_tbl)
check("getInfo ro 2-arg out table", i3 == out_tbl and out_tbl.type == "file" and out_tbl.size == 1234, true)
local out_tbl2 = {}
local i4 = love.filesystem.getInfo("Mods/smods", "directory", out_tbl2)
check("getInfo ro 3-arg out table", i4 == out_tbl2 and out_tbl2.type == "directory", true)
check("getInfo ro directory miss counted", raw_getinfo_calls, 2)
-- Missing ro path is cached too
check("getInfo ro missing 1", love.filesystem.getInfo("Mods/nope.lua"), nil)
check("getInfo ro missing 2 cached", love.filesystem.getInfo("Mods/nope.lua"), nil)
check("getInfo ro missing raw calls", raw_getinfo_calls, 3)
-- Writable/save paths are NEVER cached
local s1 = love.filesystem.getInfo("settings.jkr")
local s2 = love.filesystem.getInfo("settings.jkr")
check("getInfo save path bypasses cache", raw_getinfo_calls, 5)
check("getInfo save path value", s1 and s2 and s2.size, 400)
love.filesystem.getInfo("1/profile.jkr")
love.filesystem.getInfo("1/profile.jkr")
check("getInfo profile path bypasses cache", raw_getinfo_calls, 7)
love.filesystem.getInfo("Mods/../settings.jkr")
love.filesystem.getInfo("Mods/../settings.jkr")
check("getInfo dotdot path bypasses cache", raw_getinfo_calls, 9)
-- Invalidation on write/remove/mount
love.filesystem.write("Mods/smods/src/core.lua", "x")
love.filesystem.getInfo("Mods/smods/src/core.lua")
check("getInfo invalidated by write", raw_getinfo_calls, 10)
love.filesystem.mount("a", "b")
love.filesystem.getInfo("Mods/smods/src/core.lua")
check("getInfo cleared by mount", raw_getinfo_calls, 11)

-- 3. Lazy fonts in Game:set_language() ---------------------------------------
-- Simulate bench.lua wrapping love.graphics.newFont AFTER load_shims.lua.
local bench_font_calls = 0
local inner_newFont = love.graphics.newFont
love.graphics.newFont = function(...)
	bench_font_calls = bench_font_calls + 1
	return inner_newFont(...)
end
G:set_language()
check("lazy fonts: only active language loaded initially", #font_loads, 1)
check("lazy fonts: bench wrapper saw active load", bench_font_calls, 1)
check("lazy fonts: active font file", font_loads[1].file, "resources/fonts/m6x11plus.ttf")
check("lazy fonts: active font rawget set", rawget(G.FONTS[1], "FONT") ~= nil, true)
check("lazy fonts: inactive SC font deferred", rawget(G.FONTS[2], "FONT"), nil)
check("lazy fonts: missing font stays nil", G.FONTS[3].FONT, nil)
check("lazy fonts: dup m6x11plus deferred initially", rawget(G.FONTS[4], "FONT"), nil)
check("lazy fonts: inactive JP font deferred", rawget(G.FONTS[5], "FONT"), nil)
-- Accessing FONTS[4].FONT deduplicates with FONTS[1] (zero extra newFont calls!)
local f4 = G.FONTS[4].FONT
check("lazy fonts: dup font deduplicated", #font_loads, 1)
check("lazy fonts: dup font shares same Font object", f4 == G.FONTS[1].FONT, true)
check("lazy fonts: dup font cached via rawset", rawget(G.FONTS[4], "FONT") == f4, true)
-- Accessing inactive SC font directly loads it once and caches via rawset
local f2 = G.FONTS[2].FONT
check("lazy fonts: direct .FONT access loads on demand", #font_loads, 2)
check("lazy fonts: SC font file", f2.file, "resources/fonts/NotoSansSC-Bold.ttf")
local f2_again = G.FONTS[2].FONT
check("lazy fonts: cached after first access", #font_loads == 2 and f2_again == f2, true)
-- Switching language to ja loads NotoSansJP-Bold.ttf
G.SETTINGS.language = "ja"
G:set_language()
check("lazy fonts: language switch loads JP font", #font_loads, 3)
check("lazy fonts: G.LANG.font.FONT is JP", G.LANG.font.FONT.file, "resources/fonts/NotoSansJP-Bold.ttf")
check("lazy fonts: JP font cached via rawset", rawget(G.FONTS[5], "FONT") ~= nil, true)

-- 4. Lazy demo logos & inactive collab_* atlases in Game:set_render_settings()
check("Game:is(Object) intact", G:is(Game) and G:is(Object), true)
local srs_ret = G:set_render_settings()
check("set_render_settings return value", srs_ret, "srs_ok")
-- Eager: cards_1, collab_TW_1 (active in CUSTOM_DECK), mod_atlas -> 3 loads
-- Deferred: collab_AC_1, collab_AC_2, playstack_logo, localthunk_logo -> 4 deferred
check("lazy atlases: eager count (core + active collab + mod)", #image_loads, 3)
check("lazy atlases: cards_1 eager", rawget(G.ASSET_ATLAS.cards_1, "image") ~= nil, true)
check("lazy atlases: active collab_TW_1 eager", rawget(G.ASSET_ATLAS.collab_TW_1, "image") ~= nil, true)
check("lazy atlases: mod_atlas eager", rawget(G.ASSET_ATLAS.mod_atlas, "image") ~= nil, true)
check("lazy atlases: collab_AC_1 deferred", rawget(G.ASSET_ATLAS.collab_AC_1, "image"), nil)
check("lazy atlases: collab_AC_2 deferred", rawget(G.ASSET_ATLAS.collab_AC_2, "image"), nil)
check("lazy atlases: playstack_logo deferred", rawget(G.ASSET_ATLAS.playstack_logo, "image"), nil)
check("lazy atlases: localthunk_logo deferred", rawget(G.ASSET_ATLAS.localthunk_logo, "image"), nil)

-- Simulate SMODS wrapping Game.set_render_settings AFTER load_shims.lua
-- (Mods/smods/src/game_object.lua:574-588) and calling it at 2x scaling!
local smods_prev_srs = Game.set_render_settings
function Game:set_render_settings()
	local ret = smods_prev_srs(self)
	for _, atlas in pairs(G.ASSET_ATLAS) do
		atlas.atlas_table = "ASSET_ATLAS"
		atlas.columns = atlas.image:getWidth() / atlas.px
		atlas.rows = atlas.image:getHeight() / atlas.py
	end
	return ret
end
G.SETTINGS.GRAPHICS.texture_scaling = 2
image_loads = {}
local srs_ret2 = G:set_render_settings()
check("smods wrapped set_render_settings return", srs_ret2, "srs_ok")
check("smods post-loop did NOT decode lazy atlases", #image_loads, 3)
check("smods post-loop computed collab_AC_1 columns (2x)", G.ASSET_ATLAS.collab_AC_1.columns, 3)
check("smods post-loop computed collab_AC_1 rows (2x)", G.ASSET_ATLAS.collab_AC_1.rows, 1)
check("smods post-loop computed playstack_logo columns", G.ASSET_ATLAS.playstack_logo.columns, 1)
check("smods post-loop computed localthunk_logo rows", G.ASSET_ATLAS.localthunk_logo.rows, 1)
check("collab_AC_1 still deferred after SMODS loop", rawget(G.ASSET_ATLAS.collab_AC_1, "image"), nil)

-- First real access outside set_render_settings loads + applies setMipmapFilter + caches
local ac1_img = G.ASSET_ATLAS.collab_AC_1.image
check("lazy atlas loads on real access", #image_loads, 4)
check("lazy atlas path is 2x", ac1_img.path, "resources/textures/2x/collabs/collab_AC_1.png")
check("lazy atlas dpiscale preserved", ac1_img.opts.dpiscale, 2)
check("lazy atlas setMipmapFilter applied", #ac1_img.mipmap_calls == 1 and ac1_img.mipmap_calls[1][1] == "linear" and ac1_img.mipmap_calls[1][2] == 0.5, true)
check("lazy atlas cached via rawset", rawget(G.ASSET_ATLAS.collab_AC_1, "image") == ac1_img, true)
local ac1_again = G.ASSET_ATLAS.collab_AC_1.image
check("lazy atlas second access does not reload", #image_loads == 4 and ac1_again == ac1_img, true)
local logo_img = G.ASSET_ATLAS.playstack_logo.image
check("lazy logo loads on demand", #image_loads == 5 and logo_img.path == "resources/textures/1x/playstack-logo.png", true)

-- 5. boot_timer skip during love.load ----------------------------------------
-- Simulate bench.lua wrapping boot_timer AFTER load_shims.lua.
local bench_phases = {}
local inner_bt = boot_timer
boot_timer = function(label, nxt, progress)
	bench_phases[#bench_phases + 1] = nxt
	return inner_bt(label, nxt, progress)
end
local load_ret = love.load()
check("love.load return preserved", load_ret, "loaded")
check("Game proxy installed during love.load", mt_in_load ~= nil and mt_in_load ~= Object, true)
check("Game metatable restored after love.load", getmetatable(Game), Object)
check("set_render_settings kept as a real Game field", type(rawget(Game, "set_render_settings")), "function")
check("boot_timer bench wrapper still ran", #bench_phases == 2 and bench_phases[1] == "b" and bench_phases[2] == "c", true)
check("boot_timer skipped GL draws during love.load", boot_draws, 0)
check("boot_timer updated G.ARGS.bt", G.ARGS.bt, 12.50)
-- After love.load, boot_timer delegates to raw_boot_timer normally.
now = 15.0
boot_timer("after", "done", 1.0)
check("boot_timer runs normally after love.load", boot_draws, 1)
check("boot_timer updated G.ARGS.bt after load", G.ARGS.bt, 15.0)

-- The build marks Game:start_up and SMODS.Atlas.pre_inject_class. Other
-- set_render_settings calls and injections keep loading from their paths.
for _, scale in ipairs({ 1, 2 }) do
	G.SETTINGS.GRAPHICS.texture_scaling = scale
	local reset_image
	load_atlases = function()
		S.startup_atlas_pass(G, false)
		local first = G.ASSET_ATLAS.cards_1.image
		local skin = G.ASSET_ATLAS.collab_TW_1.image
		S.startup_atlas_pass(G, true)
		reset_image = G.ASSET_ATLAS.cards_1.image
		check("startup reuses decoded core pixels at " .. scale .. "x", reset_image.data, first.data)
		check("startup creates a separate core Image", reset_image ~= first, true)
		check("startup preserves the Image's dpi scale", reset_image.opts.dpiscale, scale)
		check("startup applies the mipmap filter to the new Image", reset_image.mipmap_calls[1][2], 0.5)
		check("active skin still decodes independently", G.ASSET_ATLAS.collab_TW_1.image.data ~= skin.data, true)
		local mod_path = "Mods/Paperback/assets/" .. scale .. "x/jokers.png"
		G.ASSET_ATLAS.cards_1.image = love.graphics.newImage(mod_path, reset_image.opts)
		check("mod override loads after vanilla reset", G.ASSET_ATLAS.cards_1.image.path, mod_path)
	end
	love.load()
	S.startup_atlas_pass(G, true)
	check("later reinjection decodes the core atlas again", G.ASSET_ATLAS.cards_1.image.data ~= reset_image.data, true)
end

local path_1x = "resources/textures/1x/8BitDeck.png"
G.SETTINGS.GRAPHICS.texture_scaling = 1
local decoder = love.image.newImageData
load_atlases = function()
	S.startup_atlas_pass(G, false)
	local first = G.ASSET_ATLAS.cards_1.image
	image_source_overrides[path_1x] = "/texture-pack.zip"
	S.startup_atlas_pass(G, true)
	check("shadowed path decodes from the replacement archive", G.ASSET_ATLAS.cards_1.image.data ~= first.data, true)
	image_source_overrides[path_1x] = nil

	S.startup_atlas_pass(G, false)
	G.SETTINGS.GRAPHICS.texture_scaling = 2
	S.startup_atlas_pass(G, true)
	check("changed scale loads the correct path", G.ASSET_ATLAS.cards_1.image.data.path, "resources/textures/2x/8BitDeck.png")
end
love.load()
check("startup restored the image decoder", love.image.newImageData, decoder)

local discarded = setmetatable({}, { __mode = "v" })
load_atlases = function()
	S.startup_atlas_pass(G, false)
	discarded[1] = G.ASSET_ATLAS.cards_1.image.data
	G:set_render_settings()
end
love.load()
collectgarbage("collect")
check("unconsumed startup data becomes collectible after load", discarded[1], nil)

-- 6. G.FPS_CAP spin-lock disabled --------------------------------------------
check("G.FPS_CAP set to math.huge", G.FPS_CAP, math.huge)
check("1/G.FPS_CAP is 0", 1 / G.FPS_CAP, 0)
local G2 = Game()
check("new Game() keeps G.FPS_CAP = math.huge", G2.FPS_CAP, math.huge)

if fails > 0 then
	print("LOAD SHIMS FAIL (" .. fails .. ")")
	os.exit(1)
end
print("LOAD SHIMS OK")
