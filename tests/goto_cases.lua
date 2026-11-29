-- Cases for web/lua51.py. Each prints a trace; the converted copy must print the same.
local out = {}
local function p(...) out[#out+1] = table.concat({...}, " ") end

-- simple continue
for i = 1, 6 do
    if i % 2 == 0 then goto continue end
    p("odd", i)
    ::continue::
end

-- continue from inside an inner loop, with a real break in the inner loop
for k = 1, 5 do
    for j = 1, 3 do
        if j == 2 and k == 1 then break end
        if j * k == 6 then goto next_k end
    end
    p("k", k)
    ::next_k::
end

-- nested regions in one block, plus a goto into an inner block's label
for a = 1, 4 do
    if a == 1 then
        for b = 1, 3 do
            if b == 2 then goto skip end
            p("a1 b", b)
            ::skip::
        end
        goto continue
    end
    for b = 1, 2 do
        if a == 3 then goto skip end
        p("a b", a, b)
        ::skip::
    end
    p("after inner", a)
    ::continue::
end

-- label in the middle of a block (code after it)
local function f(x)
    if x then goto done end
    p("not x")
    ::done::
    p("done", tostring(x))
    return x
end
f(true); f(false)

-- goto across two loops
for i = 1, 3 do
    for j = 1, 3 do
        for k = 1, 3 do
            if i + j + k == 5 then goto out end
        end
    end
    p("no five", i)
    ::out::
end

local s = "\x41\u{e9}\z    B"
p("esc", s, #s)
print(table.concat(out, "\n"))
