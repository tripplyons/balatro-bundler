-- LuaJIT compatibility for love.js (PUC Lua 5.1). Web builds only.
-- Runs first on line 1 of main.lua and at the top of every shimmed thread.
-- (require marks the module loaded before it runs, so use a global flag.)
if rawget(_G, "jit") or rawget(_G, "__LOVELY_BAKE_COMPAT51") then return end
rawset(_G, "__LOVELY_BAKE_COMPAT51", true)

local floor, type, select, tostring = math.floor, type, select, tostring
local unpack = unpack

-- load(string, name, mode, env): 5.1 only accepts a reader function.
local raw_load = load
load = function(chunk, chunkname, mode, env)
	local f, err
	if type(chunk) == "string" then
		f, err = loadstring(chunk, chunkname)
	else
		f, err = raw_load(chunk, chunkname)
	end
	if f and env ~= nil then setfenv(f, env) end
	return f, err
end

-- math.log(x, base)
local log = math.log
math.log = function(x, base)
	if base == nil then return log(x) end
	if base == 10 then return math.log10(x) end
	return log(x) / log(base)
end

-- math.randomseed(x): 5.1 calls srand((int)x), so every seed in [0, 1) becomes
-- srand(0). Balatro seeds with such fractions (pseudoseed), so all its seeded
-- picks returned the same value and its "reroll until available" loops never
-- ended (booster packs, tags). Spread the whole double over 31 bits instead.
local raw_randomseed = math.randomseed
math.randomseed = function(x)
	x = tonumber(x) or 0
	if x ~= x or x == math.huge or x == -math.huge then return raw_randomseed(0) end
	local i = floor(x)
	return raw_randomseed((i % 2147483647 + floor((x - i) * 2147483648)) % 2147483647)
end

-- string.format: LuaJIT applies tostring() to %s arguments; 5.1 raises an error.
local raw_format = string.format
local function fix_format(fmt, ...)
	local n = select("#", ...)
	local args = { ... }
	local ai = 0
	for spec, conv in fmt:gmatch("%%([-+ #0]*%d*%.?%d*)(.)") do
		if conv ~= "%" then
			ai = ai + 1
			if conv == "s" then
				local v = args[ai]
				if type(v) ~= "string" and type(v) ~= "number" then args[ai] = tostring(v) end
			end
		end
	end
	return raw_format(fmt, unpack(args, 1, n))
end
string.format = function(fmt, ...)
	for i = 1, select("#", ...) do
		local t = type((select(i, ...)))
		if t ~= "string" and t ~= "number" then return fix_format(fmt, ...) end
	end
	return raw_format(fmt, ...)
end

-- LOVE errors raised in C++ reach Lua through lovejs_patches.py, which
-- leaves the message in a file because it cannot build a Lua string. The
-- wrappers below swap that message in. For xpcall, the handler is not run for
-- such errors, so call it here.
local io_open, os_remove = io.open, os.remove
local CXX_FILE = "/tmp/love_cxx_error"
local function take_cxx_error()
	local f = io_open(CXX_FILE, "rb")
	if not f then return nil end
	local m = f:read("*a")
	f:close()
	os_remove(CXX_FILE)
	return m
end
rawset(_G, "__lovely_bake_take_cxx_error", take_cxx_error)

local raw_pcall = pcall
local function pcall_ret(ok, ...)
	if ok then return true, ... end
	local m = take_cxx_error()
	if m then return false, m end
	return false, ...
end
pcall = function(...) return pcall_ret(raw_pcall(...)) end

local function xpcall_ret(handler, state, ok, ...)
	if ok or state.called then return ok, ... end
	return false, handler(take_cxx_error() or (...))
end
local raw_xpcall = xpcall
xpcall = function(f, handler, ...)
	local state = { called = false }
	local function h(e)
		state.called = true
		return handler(take_cxx_error() or e)
	end
	local n = select("#", ...)
	if n > 0 then
		local args, f0 = { ... }, f
		f = function() return f0(unpack(args, 1, n)) end
	end
	return xpcall_ret(handler, state, raw_xpcall(f, h))
end

local raw_resume = coroutine.resume
coroutine.resume = function(...) return pcall_ret(raw_resume(...)) end

-- string.rep(s, n, sep)
local raw_rep = string.rep
string.rep = function(s, n, sep)
	if sep == nil or n <= 1 then return raw_rep(s, n) end
	return raw_rep(s .. sep, n - 1) .. s
end

table.unpack = table.unpack or unpack
table.pack = table.pack or function(...) return { n = select("#", ...), ... } end

-- LuaBitOp ("bit") in plain Lua: 32-bit operations, signed results.
if not package.loaded.bit and not package.preload.bit then
	local M32, M31 = 4294967296, 2147483648
	local function u32(x)
		x = x % M32
		if x ~= floor(x) then -- LuaBitOp rounds to nearest, ties to even
			local f = floor(x); local d = x - f
			x = (d > 0.5 or (d == 0.5 and f % 2 == 1)) and f + 1 or f
			x = x % M32
		end
		return x
	end
	local function s32(x) if x >= M31 then return x - M32 end return x end

	-- 4-bit lookup tables for and/or/xor
	local AND, OR, XOR = {}, {}, {}
	for a = 0, 15 do
		for b = 0, 15 do
			local ra, ro, rx, bit = 0, 0, 0, 1
			local x, y = a, b
			for _ = 1, 4 do
				local p, q = x % 2, y % 2
				if p == 1 and q == 1 then ra = ra + bit end
				if p == 1 or q == 1 then ro = ro + bit end
				if p ~= q then rx = rx + bit end
				x, y, bit = (x - p) / 2, (y - q) / 2, bit * 2
			end
			AND[a * 16 + b], OR[a * 16 + b], XOR[a * 16 + b] = ra, ro, rx
		end
	end
	local function op2(tbl, a, b)
		a, b = u32(a), u32(b)
		local r, m = 0, 1
		for _ = 1, 8 do
			local x, y = a % 16, b % 16
			r = r + tbl[x * 16 + y] * m
			a, b, m = (a - x) / 16, (b - y) / 16, m * 16
		end
		return r
	end
	local function fold(tbl, a, ...)
		local r = u32(a)
		for i = 1, select("#", ...) do r = op2(tbl, r, (select(i, ...))) end
		return s32(r)
	end

	local bit = {}
	function bit.tobit(x) return s32(u32(x)) end
	function bit.band(...) return fold(AND, ...) end
	function bit.bor(...) return fold(OR, ...) end
	function bit.bxor(...) return fold(XOR, ...) end
	function bit.bnot(x) return s32(M32 - 1 - u32(x)) end
	function bit.lshift(x, n) n = u32(n) % 32; return s32((u32(x) * 2 ^ n) % M32) end
	function bit.rshift(x, n) n = u32(n) % 32; return s32(floor(u32(x) / 2 ^ n)) end
	function bit.arshift(x, n)
		n = u32(n) % 32
		local v = u32(x)
		local r = floor(v / 2 ^ n)
		if v >= M31 then r = r + (M32 - 2 ^ (32 - n)) end
		return s32(r % M32)
	end
	function bit.rol(x, n)
		n = u32(n) % 32
		local v = u32(x)
		return s32((v * 2 ^ n) % M32 + floor(v / 2 ^ (32 - n)))
	end
	function bit.ror(x, n) return bit.rol(x, 32 - u32(n) % 32) end
	function bit.bswap(x)
		local v = u32(x)
		local b0, b1, b2, b3 = v % 256, floor(v / 256) % 256, floor(v / 65536) % 256, floor(v / 16777216)
		return s32(((b0 * 256 + b1) * 256 + b2) * 256 + b3)
	end
	function bit.tohex(x, n)
		n = n or 8
		local up = n < 0
		if up then n = -n end
		local s = raw_format(up and "%08X" or "%08x", u32(x))
		return s:sub(-n)
	end
	package.loaded.bit = bit
	rawset(_G, "bit", bit)
end

-- love.js cannot unwind C++ exceptions: any love::Exception, even one LOVE
-- catches itself, leaves the Lua state broken. Check the usual cause (a missing
-- file) first and fail the way desktop LOVE does, with a catchable Lua error or
-- a nil, message return.
if love and love.filesystem then
	local lfs = love.filesystem
	local function missing(p)
		if type(p) ~= "string" then return false end
		local info = lfs.getInfo(p)
		return not info or info.type == "directory"
	end
	local function msg(p) return "Could not open file " .. tostring(p) .. ". Does not exist." end

	-- Pass the caller's arguments through unchanged: LOVE counts them, so an
	-- explicit trailing nil is not the same as a missing argument.
	local raw_read = lfs.read
	lfs.read = function(...)
		local a, b = ...
		local p = (a == "string" or a == "data") and b or a
		if missing(p) then return nil, msg(p) end
		return raw_read(...)
	end
	local raw_nfd = lfs.newFileData
	lfs.newFileData = function(...)
		local a = ...
		if select("#", ...) == 1 and missing(a) then error(msg(a), 2) end
		return raw_nfd(...)
	end
	local raw_lines = lfs.lines
	lfs.lines = function(...)
		local p = ...
		if p ~= nil and missing(p) then error(msg(p), 2) end
		return raw_lines(...)
	end
	local raw_lload = lfs.load
	lfs.load = function(...)
		local p = ...
		if missing(p) then return nil, msg(p) end
		return raw_lload(...)
	end
	local raw_newFile = lfs.newFile
	lfs.newFile = function(...)
		local p, mode = ...
		if mode == "r" and missing(p) then return nil, msg(p) end
		return raw_newFile(...)
	end

	local function guard_path(mod, name)
		local raw = mod and mod[name]
		if not raw then return end
		mod[name] = function(...)
			local p = ...
			if type(p) == "string" and missing(p) then error(msg(p), 2) end
			return raw(...)
		end
	end
	guard_path(love.graphics, "newImage")
	guard_path(love.graphics, "newFont")
	guard_path(love.graphics, "newArrayImage")
	guard_path(love.image, "newImageData")
	guard_path(love.image, "newCompressedData")
	guard_path(love.audio, "newSource")
	guard_path(love.sound, "newSoundData")
	guard_path(love.sound, "newDecoder")
	guard_path(love.font, "newRasterizer")

	-- Thread code given as a file path does not get the bake shims on its own.
	if love.thread then
		local raw_newThread = love.thread.newThread
		local PREFIX = 'require("love.filesystem") require("lovely_bake.thread_boot") '
		-- Mod updaters only download over the network. A web app updates by
		-- rebuilding, and their worker threads can stall the page, so skip them.
		local function is_updater(code)
			local name = type(code) == "string" and not code:find("\n") and code
				or type(code) == "userdata" and code.typeOf and code:typeOf("FileData") and code:getFilename()
			return type(name) == "string" and name:lower():find("updater") ~= nil
		end
		local function fake_thread()
			local t = {}
			function t:start() end
			function t:wait() end
			function t:isRunning() return false end
			function t:getError() return nil end
			function t:release() return true end
			function t:type() return "Thread" end
			function t:typeOf(n) return n == "Thread" or n == "Object" end
			return t
		end
		-- The love.js build without pthreads never runs threads. Run them as
		-- coroutines instead (coop_threads.lua). build_pwa.py writes web_build.
		local okb, build = pcall(require, "lovely_bake.web_build")
		if okb and type(build) == "table" and build.threads == false then
			require("lovely_bake.coop_threads").install(function(code)
				if is_updater(code) then
					print("lovely_bake: skipping updater thread")
					return fake_thread()
				end
			end)
		else
		love.thread.newThread = function(code)
			if is_updater(code) then
				print("lovely_bake: skipping updater thread " .. tostring(type(code) == "string" and code or code:getFilename()))
				return fake_thread()
			end
			if type(code) == "string" and not code:find("\n") then
				if missing(code) then error(msg(code), 2) end
				return raw_newThread(raw_nfd(PREFIX .. raw_read(code), code))
			end
			return raw_newThread(code)
		end
		end
	end
end

-- Browser platform fixes (main thread only).
if love and love.system and love.system.getOS() == "Web" and love.window then
	-- Keep love.timer.sleep: on the main thread it also services file system
	-- calls that worker threads proxy to it. Loops that wait for a thread
	-- deadlock without it.

	-- The page owns the canvas size: no fullscreen requests, always resizable,
	-- keep the current size whatever the game asks for.
	local function fix_flags(flags)
		flags = flags or {}
		flags.fullscreen = false
		flags.fullscreentype = nil
		flags.resizable = true
		flags.highdpi = true
		flags.display = nil
		return flags
	end
	local raw_setMode, raw_updateMode = love.window.setMode, love.window.updateMode
	love.window.setMode = function(_, _, flags)
		local w, h = love.window.getMode()
		return raw_setMode(w, h, fix_flags(flags))
	end
	love.window.updateMode = function(_, _, flags)
		local w, h = love.window.getMode()
		return raw_updateMode(w, h, fix_flags(flags))
	end
	love.window.setFullscreen = function() return false end
end

-- WebGL 1 has no mipmaps for textures whose sides are not powers of two.
-- Load those without mipmaps and ignore mipmap filters on them.
if love and love.graphics and love.graphics.getSupported and not love.graphics.getSupported().fullnpot
	and love.image then
	local function pow2(n)
		local p = 1
		while p < n do p = p * 2 end
		return p == n
	end
	local raw_newImage = love.graphics.newImage
	love.graphics.newImage = function(...)
		local src, settings = ...
		if type(settings) == "table" and settings.mipmaps then
			local data = src
			if type(src) == "string" or (type(src) == "userdata" and src:typeOf("FileData")) then
				data = love.image.newImageData(src)
			end
			if type(data) == "userdata" and data:typeOf("ImageData")
				and not (pow2(data:getWidth()) and pow2(data:getHeight())) then
				local s = {}
				for k, v in pairs(settings) do s[k] = v end
				s.mipmaps = false
				return raw_newImage(data, s, select(3, ...))
			end
			return raw_newImage(data, settings, select(3, ...))
		end
		return raw_newImage(...)
	end
	local probe = raw_newImage(love.image.newImageData(1, 1))
	local mt = getmetatable(probe)
	local raw_filter = mt and mt.setMipmapFilter
	if raw_filter then
		mt.setMipmapFilter = function(self, ...)
			if self:getMipmapCount() <= 1 then return end
			return raw_filter(self, ...)
		end
	end
	probe:release()
end
