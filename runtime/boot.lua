-- Runs on line 1 of main.lua, before any game or mod code.
local common = require("lovely_bake.common")
common.install()

local lfs = love.filesystem
local INDEX = require("lovely_bake.index")

-- Threads get a fresh Lua state. Install the shims there too when the
-- thread code is a string or FileData (a file-path thread is a game file that
-- is already patched on disk).
local raw_newThread = love.thread.newThread
local PREFIX = 'require("love.filesystem") require("lovely_bake.thread_boot") '
love.thread.newThread = function(code)
	if type(code) == "userdata" and code.typeOf and code:typeOf("FileData") then
		local name = code:getFilename()
		local src = common.baked(name) or code:getString()
		return raw_newThread(lfs.newFileData(PREFIX .. src, name))
	elseif type(code) == "string" and code:find("\n") then
		return raw_newThread(PREFIX .. code)
	end
	return raw_newThread(code)
end

-- smods' glsl_es_patches/repair3.toml also patches LOVE's own shader header
-- (=[love "wrap_GraphicsShader.lua"]): default float precision becomes highp.
if love.graphics and love.graphics._shaderCodeToGLSL then
	local raw = love.graphics._shaderCodeToGLSL
	love.graphics._shaderCodeToGLSL = function(...)
		local a, b = raw(...)
		if type(a) == "string" then a = a:gsub("precision mediump float;", "precision highp float;") end
		if type(b) == "string" then b = b:gsub("precision mediump float;", "precision highp float;") end
		return a, b
	end
end

-- Modules that Lovely loads immediately, before main.lua (load_now = true).
for _, m in ipairs(INDEX.modules) do
	if m.load_now then require(m.name) end
end
