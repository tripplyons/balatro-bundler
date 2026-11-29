-- Lua port of smods lovely/glsl_es_patches/repair{1,2,3}.toml.
-- smods calls lovely.apply_patches("GLSL_ES_PATCHES.fs", code) for mod shaders
-- when the renderer is OpenGL ES (phones). Lovely applies those regex patches
-- in priority order: repair1 (-12), repair2 (-11), repair3 (-10).
-- smods falls back to the unpatched shader, then a stub, if this fails.

local M = {}

local TYPES = { "number", "float", "vec2", "vec3", "vec4", "mat2", "mat3", "mat4" }

-- int literal -> float literal: ([^\w\d.]\d+)([^\w\d.]) -> $1.$2
local function int_to_float(s)
	return (s:gsub("([^%w_%.]%d+)([^%w_%.])", "%1.%2"))
end

function M.patch(code)
	local s = code
	-- repair1.toml
	s = int_to_float(s)
	s = s:gsub("([%s%(%{])int([%s%(%[])", "%1 float%2")
	-- repair2.toml: the same literal pass again (non-overlapping matches)
	s = int_to_float(s)
	-- repair3.toml: clean up false positives
	s = s:gsub("(__[%w_]+__%s*[<>]%s*%d+)%.", "%1")      -- preprocessor comparisons
	s = s:gsub("([%d%.]e%-?%d+)%.", "%1")                -- scientific notation
	s = s:gsub("%[(%d+)%.%]", "[%1]")                    -- array length/index
	s = s:gsub("%[([^%[%]]*)%]", function(inner)          -- explicit int conversion
		if inner:find("[^%d%.]") then return "[int(" .. inner .. ")]" end
	end)
	s = s:gsub("(%d+%.%d+)f", "%1"):gsub("(%d+)f", "%1")  -- float suffixes
	for _, kw in ipairs({ "extern", "uniform" }) do        -- initialized "uniforms"
		s = s:gsub(kw .. "([^=\n]*=[^\n]*)", "%1")
	end
	for _, kw in ipairs({ "extern", "uniform" }) do
		for _, ty in ipairs(TYPES) do
			s = s:gsub(kw .. "%s+" .. ty, kw .. " highp " .. ty)
		end
	end
	for _, ty in ipairs(TYPES) do
		s = s:gsub("mediump%s+" .. ty, "highp " .. ty)
	end
	return s
end

return M
