-- Web build: runs at the end of main.lua, after the game defines love.run.
-- A LOVE error that escapes to boot.lua's xpcall skips its error handler (see
-- lovejs_patches.py), so run each frame under our own xpcall and switch to the
-- game's error screen the way boot.lua would.
local function require_optional(mod, path)
	if package.loaded[mod] ~= nil or package.preload[mod] ~= nil then
		return require(mod)
	end
	if love and love.filesystem and love.filesystem.getInfo then
		if not love.filesystem.getInfo(path) then return nil end
		return require(mod)
	end
	local ok, res = pcall(require, mod)
	if ok then return res end
	if type(res) == "string" and res:find("module '" .. mod .. "' not found", 1, true) then
		return nil
	end
	error(res, 0)
end
require_optional("lovely_bake.load_shims", "lovely_bake/load_shims.lua")
require("lovely_bake.perf_shims") -- per-frame CPU shims, see perf_shims.lua
require_optional("lovely_bake.render_shims", "lovely_bake/render_shims.lua")
local game_run = love.run
if not game_run then return end
love.run = function(...)
	local frame = game_run(...)
	if type(frame) ~= "function" then return frame end
	local errloop
	local function handler(e)
		local h = love.errorhandler or love.errhand
		if not h then return nil end
		local ok, loop = pcall(h, e)
		return ok and loop or nil
	end
	local coop = package.loaded["lovely_bake.coop_threads"]
	local tick = coop and coop.tick
	return function()
		if errloop then return errloop() end
		local ok, a, b = xpcall(function()
			if tick then tick() end
			return frame()
		end, handler)
		if ok then return a, b end
		if type(a) ~= "function" then return 1 end
		errloop = a
	end
end

-- New players start with 1x textures (Options > Graphics > Pixel Smoothing
-- off). The decoded 2x atlases hold about 250 MB of the wasm heap, and iOS
-- closes pages that use too much memory. globals.lua already ran
-- `G = Game()` (which calls set_globals) when main.lua loaded, so change the
-- default in G itself. Game:start_up() loads settings.jkr later, in
-- love.load, and copies its GRAPHICS table over this one, so a saved choice
-- (1x or 2x) still wins. The set_globals hook covers any later Game().
local function default_1x(game)
	local s = game and game.SETTINGS
	if s and s.GRAPHICS then s.GRAPHICS.texture_scaling = 1 end
end
if Game and Game.set_globals then
	local raw_set_globals = Game.set_globals
	function Game:set_globals(...)
		local r = raw_set_globals(self, ...)
		default_1x(self)
		return r
	end
end
default_1x(G)
