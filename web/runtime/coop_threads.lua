-- Cooperative stand-in for love.thread, for the love.js build without
-- pthreads. In that build Thread:start() does nothing, so the game's sound and
-- save threads never run: no audio and no saves.
--
-- Here each thread is a coroutine on the main thread. Its globals go to its
-- own table, which falls back to _G, so thread globals such as CHANNEL do not
-- clobber the game's. A thread runs until it has to wait:
--   Channel:demand() or Channel:supply() on a channel that is not ready,
--   love.timer.sleep(), or coroutine.yield() at the top level.
-- Channel:push() wakes the threads that wait on that channel at once, so a
-- sound request plays in the same frame. M.tick() runs once per frame (from
-- compat51_late.lua) and wakes sleepers and timeouts.
--
-- Values pushed to a channel are deep-copied, as LOVE copies them into the
-- other Lua state.
local M = {}

local co_create, co_yield, co_running, co_status = coroutine.create, coroutine.yield, coroutine.running, coroutine.status
local co_resume = coroutine.resume -- compat51's wrapper: turns LOVE C++ errors into messages
local getTime = love.timer.getTime
local PREFIX = 'require("love.filesystem") require("lovely_bake.thread_boot") '

local threads = {}  -- started threads that have not finished, in start order
local by_co = {}    -- coroutine -> thread
local failed = {}   -- threads that raised an error, reported by tick()

local function current()
	local co = co_running()
	return co and by_co[co] or nil
end

local function copy(v, seen)
	if type(v) ~= "table" then return v end
	if seen[v] then return seen[v] end
	local t = {}
	seen[v] = t
	for k, x in pairs(v) do t[copy(k, seen)] = copy(x, seen) end
	return t
end

local function finish(t)
	t.done = true
	by_co[t.co] = nil
	for i = #threads, 1, -1 do
		if threads[i] == t then table.remove(threads, i) end
	end
end

local function resume(t)
	if t.done or co_status(t.co) ~= "suspended" then return false end
	local ok, err = co_resume(t.co)
	if not ok then
		t.err = tostring(err)
		failed[#failed + 1] = t
		finish(t)
	elseif co_status(t.co) == "dead" then
		finish(t)
	end
	return true
end

local function ready(t, now)
	if t.done or co_status(t.co) ~= "suspended" then return false end
	if t.wait_ch and t.wait_ch:getCount() > 0 then return true end
	if t.wait_read and t.wait_read[1]:hasRead(t.wait_read[2]) then return true end
	if t.wake_at and now >= t.wake_at then return true end
	return not (t.wait_ch or t.wait_read or t.wake_at)
end

-- Resume every thread that can make progress. Returns true if any ran.
-- Most frames have no ready thread, so find the first one before copying the
-- list. Threads before it were not ready and stay so while later ones run,
-- exactly as if the loop had checked them.
local function run_ready()
	local now, ran = getTime(), false
	local first
	for i = 1, #threads do
		if ready(threads[i], now) then first = i; break end
	end
	if not first then return false end
	local list = { unpack(threads, first) }
	for i = 1, #list do
		if ready(list[i], now) and resume(list[i]) then ran = true end
	end
	return ran
end

-- Channels ---------------------------------------------------------------

local Channel = {}
Channel.__index = Channel

local function new_channel()
	return setmetatable({ q = {}, head = 1, tail = 0, sent = 0, read = 0 }, Channel)
end

-- The game pushes to the sound channel every frame. Skip the list copy unless
-- a thread waits on this channel.
local function wake_waiters(ch)
	local first
	for i = 1, #threads do
		if threads[i].wait_ch == ch then first = i; break end
	end
	if not first then return end
	local list = { unpack(threads, first) }
	for i = 1, #list do
		local t = list[i]
		if ch:getCount() == 0 then return end
		if t.wait_ch == ch then resume(t) end
	end
end

function Channel:push(v)
	if v == nil then error("bad argument #1 to 'push' (nil is not a valid value)", 2) end
	self.tail = self.tail + 1
	self.q[self.tail] = copy(v, {})
	self.sent = self.sent + 1
	local id = self.sent
	wake_waiters(self)
	return id
end

function Channel:pop()
	if self.head > self.tail then return nil end
	local v = self.q[self.head]
	self.q[self.head] = nil
	self.head = self.head + 1
	self.read = self.read + 1
	return v
end

-- Wait inside a thread until done() is true or the timeout passes.
local function wait(t, field, value, timeout, done)
	local deadline = timeout and getTime() + timeout or nil
	while not done() do
		if deadline and getTime() >= deadline then return false end
		t[field], t.wake_at = value, deadline
		co_yield()
		if t.wake_at == 0 then deadline = 0 end -- Thread:wait() cut the wait short
		t[field], t.wake_at = nil, nil
	end
	return true
end

function Channel:demand(timeout)
	if self:getCount() > 0 then return self:pop() end
	local t = current()
	if t then
		if wait(t, "wait_ch", self, timeout, function() return self:getCount() > 0 end) then return self:pop() end
		return nil
	end
	-- Main thread: it cannot block, so let the threads run and give up if
	-- nothing arrives.
	while self:getCount() == 0 and run_ready() do end
	return self:pop()
end

function Channel:supply(v, timeout)
	local id = self:push(v)
	local t = current()
	if not t then return self:hasRead(id) end
	return wait(t, "wait_read", { self, id }, timeout, function() return self:hasRead(id) end)
end

function Channel:peek() return self.q[self.head] end
function Channel:getCount() return self.tail - self.head + 1 end
function Channel:hasRead(id) return self.read >= id end
function Channel:clear()
	self.q, self.head, self.tail, self.read = {}, 1, 0, self.sent
end
function Channel:performAtomic(f, ...) return f(self, ...) end
function Channel:release() return true end
function Channel:type() return "Channel" end
function Channel:typeOf(n) return n == "Channel" or n == "Object" end

local named = {}
function M.getChannel(name)
	if type(name) ~= "string" then error("bad argument #1 to 'getChannel' (string expected)", 2) end
	named[name] = named[name] or new_channel()
	return named[name]
end
M.newChannel = new_channel

-- Threads ----------------------------------------------------------------

local Thread = {}
Thread.__index = Thread

function Thread:start(...)
	if self.co then return false end
	local fn, args, n = self.fn, { ... }, select("#", ...)
	self.co = co_create(function() return fn(unpack(args, 1, n)) end)
	by_co[self.co] = self
	threads[#threads + 1] = self
	resume(self)
	return true
end

-- LOVE blocks until the thread ends. Here, run it until it ends or cannot make
-- progress, so a thread that waits forever does not freeze the page.
function Thread:wait()
	if not self.co or current() == self then return end
	while not self.done do
		self.wake_at = self.wake_at and 0
		if not (ready(self, getTime()) and resume(self)) then break end
	end
end

function Thread:isRunning() return self.co ~= nil and not self.done end
function Thread:getError() return self.err end
function Thread:release() return true end
function Thread:type() return "Thread" end
function Thread:typeOf(n) return n == "Thread" or n == "Object" end
function Thread:__tostring() return "Thread (coroutine): " .. self.name end

function M.newThread(code)
	local src, name
	if type(code) == "userdata" and code.typeOf and code:typeOf("FileData") then
		src, name = code:getString(), code:getFilename()
	elseif type(code) == "string" and (code:find("\n") or #code >= 1024) then
		src, name = code, "thread"
	elseif type(code) == "string" then
		local data, err = love.filesystem.read(code)
		if not data then error("Could not open file " .. code .. ". Does not exist.", 2) end
		src, name = data, code
	else
		error("bad argument #1 to 'newThread' (string or FileData expected)", 2)
	end
	-- boot.lua prefixes thread code with setup for a fresh Lua state. This
	-- state already has it.
	if src:sub(1, #PREFIX) == PREFIX then src = src:sub(#PREFIX + 1) end
	local fn, err = loadstring(src, name:sub(1, 1) == "=" and name or "@" .. name)
	if not fn then error(err, 2) end
	setfenv(fn, setmetatable({}, { __index = _G }))
	return setmetatable({ fn = fn, name = name }, Thread)
end

-- Called once per frame on the main thread.
function M.tick()
	run_ready()
	while #failed > 0 do
		local t = table.remove(failed, 1)
		print("lovely_bake: thread error in " .. t.name .. ": " .. t.err)
		if love.threaderror then love.threaderror(t, t.err) end
	end
end

-- skip(code) returns a stand-in thread for code that should not run, or nil.
function M.install(skip)
	local lt = love.thread
	lt.getChannel, lt.newChannel = M.getChannel, M.newChannel
	lt.newThread = function(code)
		local fake = skip and skip(code)
		if fake then return fake end
		return M.newThread(code)
	end
	local raw_sleep = love.timer.sleep
	love.timer.sleep = function(s)
		local t = current()
		if not t then return raw_sleep(s) end
		wait(t, "wait_sleep", true, tonumber(s) or 0, function() return false end)
	end
	package.loaded["lovely_bake.coop_threads"] = M
end

return M
