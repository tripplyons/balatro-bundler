-- luajit tests/coop_check.lua : checks web/runtime/coop_threads.lua with a stub love table.
local now = 0
love = { timer = { getTime = function() return now end, sleep = function() end },
	thread = {}, filesystem = { read = function(p)
		if p == "worker.lua" then return "local ch = love.thread.getChannel('in')\nwhile true do local r = ch:demand() if r == 'kill' then return end OUT = (OUT or 0) + r.n love.thread.getChannel('out'):push(OUT) end" end
	end } }
local M = dofile("web/runtime/coop_threads.lua")
M.install()
local function eq(a, b, what) if a ~= b then error(what .. ": got " .. tostring(a) .. ", want " .. tostring(b), 2) end end

-- demand wakes on push, in the same call; globals stay in the thread
local t = love.thread.newThread("worker.lua")
eq(t:start(), true, "start")
eq(t:isRunning(), true, "running")
local req = { n = 2 }
love.thread.getChannel("in"):push(req)
req.n = 100 -- pushed values are copies
eq(love.thread.getChannel("out"):pop(), 2, "reply")
love.thread.getChannel("in"):push({ n = 3 })
eq(love.thread.getChannel("out"):pop(), 5, "reply2")
eq(rawget(_G, "OUT"), nil, "thread global leaked")
love.thread.getChannel("in"):push("kill")
eq(t:isRunning(), false, "finished")

-- sleep yields until the time passes
local s = love.thread.newThread("\nSTEP = 1 love.timer.sleep(1) love.thread.getChannel('s'):push('woke')\n")
s:start()
eq(love.thread.getChannel("s"):pop(), nil, "slept too early")
now = 0.5; M.tick(); eq(love.thread.getChannel("s"):pop(), nil, "slept too early 2")
now = 1.5; M.tick(); eq(love.thread.getChannel("s"):pop(), "woke", "woke")

-- demand timeout
local d = love.thread.newThread("\nlocal v = love.thread.getChannel('never'):demand(2) love.thread.getChannel('d'):push(v == nil and 'timeout' or 'value')\n")
d:start(); now = 2; M.tick(); eq(love.thread.getChannel("d"):pop(), nil, "early timeout")
now = 4; M.tick(); eq(love.thread.getChannel("d"):pop(), "timeout", "timeout")

-- errors reach love.threaderror; start args arrive as ...
local got
love.threaderror = function(th, e) got = e end
local e = love.thread.newThread("\nlocal a, b = ...\nerror('boom ' .. a .. b)\n")
e:start("x", "y"); M.tick()
assert(got and got:find("boom xy"), "threaderror: " .. tostring(got))
eq(e:getError() ~= nil, true, "getError")

-- supply waits until read; wait() runs a thread to the end
local sp = love.thread.newThread("\nlove.thread.getChannel('sup'):supply('a') love.thread.getChannel('sup2'):push('after')\n")
sp:start()
eq(love.thread.getChannel("sup2"):pop(), nil, "supply returned before read")
eq(love.thread.getChannel("sup"):pop(), "a", "supplied value")
M.tick(); eq(love.thread.getChannel("sup2"):pop(), "after", "supply resumed")
local w = love.thread.newThread("\nlove.timer.sleep(100) DONE = true\n")
w:start(); w:wait(); eq(w:isRunning(), false, "wait")

-- boot.lua prefix is stripped
local p = love.thread.newThread('require("love.filesystem") require("lovely_bake.thread_boot") \nlove.thread.getChannel("p"):push(1)\n')
p:start(); eq(love.thread.getChannel("p"):pop(), 1, "prefix")
-- idle threads are not resumed: by tick(), by pushes to other channels, or
-- after their channel empties; order of wake-ups follows start order
local idle1 = love.thread.newThread("\nRUNS1 = 0 while true do local v = love.thread.getChannel('idle1'):demand() RUNS1 = RUNS1 + 1 love.thread.getChannel('order'):push('a' .. v) end\n")
local idle2 = love.thread.newThread("\nRUNS2 = 0 while true do local v = love.thread.getChannel('idle1'):demand() RUNS2 = RUNS2 + 1 love.thread.getChannel('order'):push('b' .. v) end\n")
idle1:start(); idle2:start()
for _ = 1, 50 do now = now + 0.1; M.tick() end
love.thread.getChannel("other"):push(1)
eq(love.thread.getChannel("order"):pop(), nil, "idle thread ran")
love.thread.getChannel("idle1"):push(1)
eq(love.thread.getChannel("order"):pop(), "a1", "first waiter takes the value")
eq(love.thread.getChannel("order"):pop(), nil, "second waiter woke on an empty channel")
love.thread.getChannel("idle1"):push(2)
eq(love.thread.getChannel("order"):pop(), "a2", "first waiter again (start order)")
for _ = 1, 10 do M.tick() end
eq(love.thread.getChannel("order"):pop(), nil, "tick resumed an idle thread")
eq(idle1:isRunning() and idle2:isRunning(), true, "idle threads alive")
print("COOP OK")
