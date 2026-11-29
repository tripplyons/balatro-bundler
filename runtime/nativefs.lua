-- nativefs API on top of love.filesystem.
-- Real nativefs reads absolute host paths through FFI. In the baked build the
-- mods live inside the .love under "Mods/", and writes go to the save dir, so
-- love.filesystem covers every path the mods use. Absolute paths under the save
-- directory are made relative; other absolute paths fail cleanly (nil, err).

local lfs = love.filesystem
local nativefs = {}

local function slash(p) return (p:gsub("\\", "/")) end
local SAVE = slash(lfs.getSaveDirectory() or ""):gsub("/$", "")

local cwd_raw = SAVE      -- what getWorkingDirectory reports
local cwd_rel = ""        -- prefix for relative paths ("" = save/source root)
local redirects = {}

local function strip_save(p)
	if SAVE ~= "" then
		if p == SAVE then return "", true end
		if p:sub(1, #SAVE + 1) == SAVE .. "/" then return p:sub(#SAVE + 2), true end
	end
	return p, false
end

local function resolve(p)
	if type(p) ~= "string" then return p end
	p = slash(p)
	for real, l in pairs(redirects) do
		if p == real then p = l; break end
		if p:sub(1, #real + 1) == real .. "/" then p = l .. p:sub(#real + 1); break end
	end
	local rel, was_save = strip_save(p)
	if was_save then
		p = rel
	elseif p:sub(1, 1) ~= "/" and not p:match("^%a:") and cwd_rel ~= "" then
		p = cwd_rel .. "/" .. p
	end
	p = p:gsub("/%./", "/"):gsub("^%./", ""):gsub("/+", "/")
	-- collapse "dir/.." segments; love.filesystem rejects ".."
	local out = {}
	for seg in p:gmatch("[^/]+") do
		if seg == ".." then out[#out] = nil elseif seg ~= "." then out[#out + 1] = seg end
	end
	local joined = table.concat(out, "/")
	if p:sub(1, 1) == "/" then return "/" .. joined end
	return joined
end
nativefs._resolve = resolve

local function parent(p) return p:match("^(.*)/[^/]*$") end

function nativefs.newFile(name) return lfs.newFile(resolve(name)) end

-- love.js cannot catch LOVE errors with pcall, so check before calling
-- anything that raises on a missing file.
local function file_or_err(p)
	if type(p) ~= "string" then return nil end
	local info = lfs.getInfo(p)
	if info and info.type ~= "directory" then return true end
	return nil, "Could not open file " .. tostring(p) .. ". Does not exist."
end

function nativefs.newFileData(path)
	local p = resolve(path)
	local ok, err = file_or_err(p)
	if not ok then return nil, err end
	return lfs.newFileData(p)
end

function nativefs.mount(archive, mountPoint, appendToPath)
	return lfs.mount(resolve(archive), mountPoint, appendToPath)
end
function nativefs.unmount(archive) return lfs.unmount(resolve(archive)) end

function nativefs.read(containerOrName, nameOrSize, sizeOrNil)
	if containerOrName == "string" or containerOrName == "data" then
		local p = resolve(nameOrSize)
		local ok, err = file_or_err(p)
		if not ok then return nil, err end
		return lfs.read(containerOrName, p, sizeOrNil)
	end
	local p = resolve(containerOrName)
	local ok, err = file_or_err(p)
	if not ok then return nil, err end
	return lfs.read(p, nameOrSize)
end

local function ensure_parent(p)
	local dir = parent(p)
	if dir and dir ~= "" and not lfs.getInfo(dir) then lfs.createDirectory(dir) end
end
function nativefs.write(name, data, size)
	local p = resolve(name); ensure_parent(p)
	return lfs.write(p, data, size)
end
function nativefs.append(name, data, size)
	local p = resolve(name); ensure_parent(p)
	return lfs.append(p, data, size)
end

function nativefs.lines(name)
	local p = resolve(name)
	assert(file_or_err(p))
	return lfs.lines(p)
end
function nativefs.load(name)
	local p = resolve(name)
	local ok, err = file_or_err(p)
	if not ok then return nil, err end
	return lfs.load(p)
end

function nativefs.getWorkingDirectory() return cwd_raw end
function nativefs.setWorkingDirectory(path)
	path = slash(path):gsub("/$", "")
	local rel, was_save = strip_save(path)
	cwd_raw = path
	if was_save then cwd_rel = rel
	elseif path:sub(1, 1) == "/" or path:match("^%a:") then cwd_rel = "" -- host dir: no mapping
	else cwd_rel = resolve(path) end
	return true
end
function nativefs.getDriveList() return { "/" } end

function nativefs.createDirectory(path) return lfs.createDirectory(resolve(path)) end
function nativefs.remove(name) return lfs.remove(resolve(name)) end

function nativefs.getDirectoryItems(dir) return lfs.getDirectoryItems(resolve(dir)) end

function nativefs.getDirectoryItemsInfo(path, filtertype)
	local dir = resolve(path)
	local items = {}
	for _, name in ipairs(lfs.getDirectoryItems(dir)) do
		local info = lfs.getInfo((dir ~= "" and dir .. "/" or "") .. name, filtertype)
		if info then info.name = name; items[#items + 1] = info end
	end
	return items
end

function nativefs.getInfo(path, filtertype)
	local p = resolve(path)
	if p == "" then return { type = "directory" } end
	return lfs.getInfo(p, filtertype)
end
function nativefs.fileExists(path) return nativefs.getInfo(path) ~= nil end

function nativefs.smodsAddRedirect(realPath, lfsPath)
	if redirects[realPath] then
		return false, 'A redirect with path "' .. realPath .. '" already exists'
	end
	redirects[slash(realPath)] = lfsPath
	return true
end

function nativefs.getNormalizedPath(path)
	if nativefs.getInfo(path) then return path end
	path = path:gsub("\\", "/"):gsub("/$", "")
	local parent_dir = path:gsub("/[^/]*$", "")
	if parent_dir == path then return path end
	parent_dir = nativefs.getNormalizedPath(parent_dir)
	for _, v in pairs(nativefs.getDirectoryItems(parent_dir)) do
		if (parent_dir .. "/" .. v):lower() == path:lower() then
			return parent_dir .. "/" .. v
		end
	end
	return path
end

return nativefs
