-- A/B helper: turn off chosen perf_shims parts in a test build.
-- Set the global SHIMS_OFF before requiring this file, for example
--   --extra-lua tests/bench/shims_off.lua \
--   --append-main "SHIMS_OFF={format=true,unlock=true} require('shims_off') ..."
-- Parts: format (string.format fast path), copy (copy_table fast path),
-- unlock (check_for_unlock min_hand_size cache), text (text drawable reuse).
-- Main.lua requires this after perf_shims loaded and before love.load, so the
-- mods see the original functions, as they would without the shim.
local S = package.loaded["lovely_bake.perf_shims"]
assert(type(S) == "table", "perf_shims not loaded")
local off = type(SHIMS_OFF) == "table" and SHIMS_OFF or {}
local done = {}

local function upvalue(f, name)
	for i = 1, 255 do
		local n, v = debug.getupvalue(f, i)
		if not n then return nil end
		if n == name then return v end
	end
end

if off.format then
	local slow = S.slow_format or upvalue(string.format, "slow")
	assert(S.format_fast and type(slow) == "function", "format shim not found")
	string.format = slow
	done[#done + 1] = "format"
end
if off.copy then
	assert(S.raw_copy_table and rawget(_G, "copy_table") == S.copy_table, "copy_table shim not found")
	rawset(_G, "copy_table", S.raw_copy_table)
	done[#done + 1] = "copy"
end
if off.unlock then
	assert(S.raw_check_for_unlock and rawget(_G, "check_for_unlock") == S.check_for_unlock, "unlock cache not found")
	rawset(_G, "check_for_unlock", S.raw_check_for_unlock)
	done[#done + 1] = "unlock"
end
if off.text then
	assert(S.install_text_reuse, "text reuse not found")
	S.text_reuse = { disabled = true, reused = 0, made = 0 }
	done[#done + 1] = "text"
end
print("SHIMS_OFF: " .. (done[1] and table.concat(done, ",") or "none"))
