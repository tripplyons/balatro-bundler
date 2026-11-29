-- Compares web/runtime/compat51.lua's pure-Lua bit with LuaJIT's bit. Run with luajit.
local real = require("bit")
local saved_jit = jit
jit = nil; package.loaded.bit = nil; bit = nil; __LOVELY_BAKE_COMPAT51 = nil
local raw_format = string.format
dofile(arg[1])
local mine = package.loaded.bit
jit = saved_jit
string.format = raw_format
assert(mine ~= real)
math.randomseed(7)
local vals = {0, 1, -1, 2^31, 2^31-1, -2^31, 2^32, 2^32+5, -2^32-3, 1.5, 2.5, -1.5, 0.49, 2^40+3, -7, 255, 65535}
for _ = 1, 3000 do
  local r = math.random()
  vals[#vals+1] = math.floor((r - 0.5) * 2^34)
end
local bad = 0
local function chk(name, a, b)
  if a ~= b then bad = bad + 1; if bad < 10 then print("MISMATCH", name, a, b) end end
end
for i, x in ipairs(vals) do
  local y = vals[(i * 7) % #vals + 1]
  local n = i % 40
  chk("tobit "..x, mine.tobit(x), real.tobit(x))
  chk("band", mine.band(x, y), real.band(x, y))
  chk("bor", mine.bor(x, y, 12345), real.bor(x, y, 12345))
  chk("bxor", mine.bxor(x, y), real.bxor(x, y))
  chk("bnot", mine.bnot(x), real.bnot(x))
  chk("lshift "..x.." "..n, mine.lshift(x, n), real.lshift(x, n))
  chk("rshift "..x.." "..n, mine.rshift(x, n), real.rshift(x, n))
  chk("arshift "..x.." "..n, mine.arshift(x, n), real.arshift(x, n))
  chk("rol", mine.rol(x, n), real.rol(x, n))
  chk("ror", mine.ror(x, n), real.ror(x, n))
  chk("bswap", mine.bswap(x), real.bswap(x))
  chk("tohex", mine.tohex(x), real.tohex(x))
  chk("tohex-4", mine.tohex(x, -4), real.tohex(x, -4))
end
-- Balatro's pseudohash loop (functions/misc_functions.lua)
local function ph(b, str)
  local h = 0
  for i = #str, 1, -1 do h = b.bxor(h, b.lshift(h, 7) + b.rshift(h, 3) + string.byte(str, i)) end
  return string.format("%.13f", math.sqrt(math.abs(h)) % 1)
end
for _, s in ipairs({"BAKETEST", "Joker1sho", "erraticABCDEFGH", "rarity1shopXYZ123456789"}) do
  local p = string.sub(string.format("%-16s", s), 1, 24)
  chk("pseudohash "..s, ph(mine, p), ph(real, p))
end
print(bad == 0 and "BIT OK" or ("BIT BAD " .. bad), #vals .. " values")
