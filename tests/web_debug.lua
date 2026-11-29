-- Test-only: log shader and image creation in the web build.
print("WEBDBG renderer", love.graphics.getRendererInfo())
local lim = love.graphics.getSystemLimits()
print("WEBDBG limits texsize", lim.texturesize, "glsl3", love.graphics.getSupported().glsl3, "npot?", tostring(love.graphics.getSupported().fullnpot))
local function short(x)
	if type(x) == "string" then return #x > 80 and ("<" .. #x .. " chars: " .. x:sub(1, 40):gsub("\n", " ") .. ">") or x end
	if type(x) == "userdata" and x.typeOf then
		if x:typeOf("ImageData") or x:typeOf("Image") then return x:type() .. " " .. x:getWidth() .. "x" .. x:getHeight() end
		if x:typeOf("FileData") then return "FileData " .. x:getFilename() end
		return x:type()
	end
	if type(x) == "table" then
		local t = {}
		for k, v in pairs(x) do t[#t + 1] = tostring(k) .. "=" .. tostring(v) end
		return "{" .. table.concat(t, ",") .. "}"
	end
	return tostring(x)
end
for _, name in ipairs({ "newShader", "newImage", "newCanvas" }) do
	local raw = love.graphics[name]
	love.graphics[name] = function(...)
		local a = {}
		for i = 1, select("#", ...) do a[#a + 1] = short((select(i, ...))) end
		print("WEBDBG", name, table.concat(a, " | "))
		return raw(...)
	end
end
