
-- Web build: size the window to the browser page (index.html passes it in).
do
	local game_conf = love.conf
	function love.conf(t)
		if game_conf then game_conf(t) end
		local w, h
		for i, v in ipairs(arg or {}) do
			if v == "--web-size" then w, h = tonumber(arg[i + 1]), tonumber(arg[i + 2]) end
		end
		t.window.width, t.window.height = w or 1280, h or 720
		t.window.fullscreen = false
		t.window.resizable = true
		t.window.highdpi = true
		t.window.usedpiscale = true
		t.window.vsync = 1
	end
end
