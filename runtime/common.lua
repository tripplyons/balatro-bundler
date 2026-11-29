-- Lovely replacement for a baked .love build.
-- Installs, in the current Lua state:
--   * the `lovely` module (mod_dir, apply_patches, vars, ...)
--   * every module that mods register through Lovely [patches.module]
--   * a love.filesystem-backed `nativefs` for every nativefs module name
--   * load/loadstring wrappers that swap in pre-patched mod buffers
-- The build script generates lovely_bake/index.lua with the data used here.

local M = {}

function M.install()
	if package.loaded["lovely_bake.installed"] then return end
	package.loaded["lovely_bake.installed"] = true

	local INDEX = require("lovely_bake.index")
	local lfs = love.filesystem
	local raw_load, raw_loadstring = load, loadstring

	local cache = {}
	local function baked(name)
		local path = INDEX.buffers[name]
		if not path then return nil end
		local src = cache[name]
		if src == nil then
			src = assert(lfs.read(path), "lovely_bake: missing baked buffer " .. path)
			cache[name] = src
		end
		return src
	end
	M.baked = baked

	-- Mods load their files with load(src, '=[SMODS id "file"]'). Lovely patches
	-- those buffers inside luaL_loadbuffer; we substitute the dumped result.
	load = function(chunk, chunkname, ...)
		if type(chunk) == "string" and type(chunkname) == "string" then
			chunk = baked(chunkname) or chunk
		end
		return raw_load(chunk, chunkname, ...)
	end
	loadstring = function(chunk, chunkname, ...)
		if type(chunk) == "string" and type(chunkname) == "string" then
			chunk = baked(chunkname) or chunk
		end
		return raw_loadstring(chunk, chunkname, ...)
	end

	-- Lovely vars survive restarts in Lovely; persist them in the save dir.
	local VARS_FILE = "lovely_bake_vars.lua"
	local function read_vars()
		local s = lfs.getInfo(VARS_FILE) and lfs.read(VARS_FILE)
		local f = s and raw_loadstring(s)
		local ok, t = pcall(f or function() return {} end)
		return (ok and type(t) == "table") and t or {}
	end
	local function write_vars(t)
		local out = { "return {" }
		for k, v in pairs(t) do out[#out + 1] = ("[%q]=%q,"):format(k, v) end
		out[#out + 1] = "}"
		lfs.write(VARS_FILE, table.concat(out, "\n"))
	end

	local lovely = {
		version = INDEX.lovely_version .. "-baked",
		repo = "https://github.com/ethangreen-dev/lovely-injector",
		mod_dir = INDEX.mod_dir,
		baked = true,
	}
	function lovely.apply_patches(name, src)
		if name == "GLSL_ES_PATCHES.fs" then
			return require("lovely_bake.glsl_es").patch(src)
		end
		return baked(name) or src
	end
	-- Patches are fixed at build time. Report success so callers carry on.
	function lovely.reload_patches() return true end
	function lovely.get_var(k) return read_vars()[k] end
	function lovely.set_var(k, v)
		local t = read_vars(); t[k] = tostring(v); write_vars(t)
	end
	function lovely.remove_var(k)
		local t = read_vars(); local old = t[k]
		if old ~= nil then t[k] = nil; write_vars(t) end
		return old
	end
	package.loaded["lovely"] = lovely

	local nfs_shim
	local function get_nfs()
		nfs_shim = nfs_shim or require("lovely_bake.nativefs")
		return nfs_shim
	end

	for _, m in ipairs(INDEX.modules) do
		if not package.preload[m.name] and not package.loaded[m.name] then
			package.preload[m.name] = function(...)
				if m.nativefs then return get_nfs() end
				local bufname = ('=[lovely %s "%s"]'):format(m.name, m.source)
				local src = baked(bufname)
					or assert(lfs.read(INDEX.mod_dir .. "/" .. m.mod .. "/" .. m.source),
						"lovely_bake: missing module source for " .. m.name)
				return assert(raw_load(src, bufname))(...)
			end
		end
	end
end

return M
