-- license:BSD-3-Clause
-- romdelete: delete or move aside the ROM archive of the running system.
--
-- Installation:
--   1. Create  <mame>/plugins/romdelete/  and put this file there as init.lua
--   2. Put plugin.json in the same folder
--   3. In plugin.ini add:   romdelete 1        (and make sure mame.ini has plugins 1)
--   4. Restart MAME, start a system, press Tab -> Plugin Options -> "Delete ROM files"
--
-- Safety: only entries named <shortname>.zip, <shortname>.7z or the folder
-- <shortname> inside a rompath directory are ever touched. The default action
-- is to MOVE the entry into a "_deleted" subfolder of the same rom directory.

local exports = {}
exports.name = "romdelete"
exports.version = "1.3.0"
exports.description = "Delete or move aside the ROM archive of the running system"
exports.license = "BSD-3-Clause"
exports.author = { name = "Lumo" }

local romdelete = exports

local lfs_ok, lfs = pcall(require, "lfs")
if not lfs_ok then lfs = rawget(_G, "lfs") end

-- true = move into <romdir>/_deleted, false = os.remove
local trash_mode = true
-- path awaiting a second "select" to confirm
local pending = nil

local function _t(msg)
	return _p("plugin-romdelete", msg)
end

-- MAME separates multiple paths with ';' on Windows and ':' elsewhere.
local function split_paths(value)
	local sep = (package.config:sub(1, 1) == "\\") and ";" or ":"
	local out = {}
	for part in (value .. sep):gmatch("([^" .. sep .. "]*)" .. sep) do
		part = part:match("^%s*(.-)%s*$")
		if #part > 0 then
			out[#out + 1] = part
		end
	end
	return out
end

-- Reads a string option from the running session.
-- Option entries expose their value as a METHOD: entries[name]:value()
-- (this is how MAME's own hiscore/timecode plugins read homepath).
local function option_value(name)
	local getters = {
		function() return manager.machine.options.entries[name]:value() end,
		function() return manager.options.entries[name]:value() end,
		function() return manager.machine.options.entries[name].value end,
		function() return manager.machine.options[name] end,
	}
	for _, getter in ipairs(getters) do
		local ok, value = pcall(getter)
		-- value() may return several values; the first is the string
		if ok and type(value) == "string" and #value > 0 then
			-- expand $VAR / %VAR% like MAME does for path options
			local expanded_ok, expanded = pcall(emu.subst_env, value)
			if expanded_ok and type(expanded) == "string" and #expanded > 0 then
				return expanded
			end
			return value
		end
	end
	return nil
end

-- Path of the diagnostic log (in the plugin data folder, next to hiscore.dat etc.)
local function log_path()
	local home = option_value("homepath")
	if not home then
		return nil
	end
	local first = split_paths(home)[1]
	if not first or #first == 0 then
		return nil
	end
	if lfs then
		pcall(lfs.mkdir, first .. "/romdelete")
	end
	return first .. "/romdelete/romdelete.log"
end

local function log_line(msg)
	local path = log_path()
	if not path then
		return
	end
	local f = io.open(path, "a")
	if f then
		f:write(os.date("%Y-%m-%d %H:%M:%S "), msg, "\n")
		f:close()
	end
end

local function size_string(bytes)
	if bytes >= 1048576 then
		return string.format("%.1f MB", bytes / 1048576)
	elseif bytes >= 1024 then
		return string.format("%.1f kB", bytes / 1024)
	end
	return string.format("%d bytes", bytes)
end

-- Returns the set entry's kind ("file" or "directory") and size, or nil.
local function probe(path)
	if not lfs or type(lfs.attributes) ~= "function" then
		return nil
	end
	local ok, attr = pcall(lfs.attributes, path)
	if ok and attr then
		if attr.mode == "file" then
			return "file", attr.size
		elseif attr.mode == "directory" then
			return "directory", 0
		end
	end
	return nil
end

-- Builds the menu model. Every entry becomes exactly one menu row, so row
-- indices and entry indices stay aligned (menu indices are 1-based).
local function collect_entries()
	local entries = {}

	local function info(text, sub)
		entries[#entries + 1] = { kind = "info", text = text, sub = sub or "" }
	end

	if not manager.machine then
		info(_t("No running system"))
		return entries
	end
	if lfs == nil or type(lfs.attributes) ~= "function" then
		info(_t("lfs module unavailable"), _t("cannot inspect rompath directories"))
		return entries
	end
	if emu.softname() ~= "" then
		info(_t("Software list items are not supported"), _t("start the system itself, not a software item"))
		return entries
	end

	local short = emu.romname()
	local rompath = option_value("rompath")
	if not rompath then
		info(_t("Could not read the rompath option"))
		return entries
	end

	info(string.format(_t("ROM archive for %s"), short), rompath)

	log_line(string.format("open menu: romname=%s softname=%s rompath=%s",
		tostring(short), tostring(emu.softname()), tostring(rompath)))

	local found = 0
	for _, dir in ipairs(split_paths(rompath)) do
		for _, ext in ipairs({ ".zip", ".7z" }) do
			local name = short .. ext
			local path = dir .. "/" .. name
			local kind, size = probe(path)
			log_line(string.format("  candidate %s -> %s", path, kind or "not found"))
			if kind == "file" then
				found = found + 1
				entries[#entries + 1] = {
					kind = "file",
					path = path,
					text = name,
					sub = size_string(size),
				}
			end
		end
		-- a set can also be an uncompressed folder named after the system
		local dirpath = dir .. "/" .. short
		local kind = probe(dirpath)
		log_line(string.format("  candidate %s -> %s", dirpath, kind or "not found"))
		if kind == "directory" then
			found = found + 1
			entries[#entries + 1] = {
				kind = "file",
				path = dirpath,
				text = short .. "/",
				sub = _t("folder set"),
			}
		end
	end

	if found == 0 then
		info(_t("No ROM archive found in rompath"), rompath)
		pending = nil
	end

	-- A pending confirmation for a file that is no longer listed is stale.
	if pending ~= nil then
		local still_there = false
		for _, e in ipairs(entries) do
			if e.kind == "file" and e.path == pending then
				still_there = true
				break
			end
		end
		if not still_there then
			pending = nil
		end
	end

	entries[#entries + 1] = {
		kind = "mode",
		text = _t("Action"),
		sub = trash_mode and _t("Move to _deleted folder") or _t("Delete permanently"),
	}
	return entries
end

-- Menu row flags: an empty flag string leaves the row selectable.
-- "off" is NOT "no arrow" - it sets FLAG_DISABLE, and MAME then skips and
-- hides the row entirely, which is why this must not be used for the archives.
local function menu_populate()
	local items = {}
	for _, e in ipairs(collect_entries()) do
		if e.kind == "file" then
			if pending == e.path then
				items[#items + 1] = { string.format(_t("Confirm: delete %s (select again)"), e.text), e.sub, "" }
			else
				items[#items + 1] = { e.text, e.sub, "" }
			end
		elseif e.kind == "mode" then
			items[#items + 1] = { e.text .. ": " .. e.sub, "", trash_mode and "l" or "r" }
		else
			items[#items + 1] = { e.text, e.sub, "" }
		end
	end
	return items
end

-- Returns true (plus destination) on success, or false plus a reason.
local function remove_path(path)
	if trash_mode then
		local dir, name = path:match("^(.*)[/\\]([^/\\]+)$")
		if not dir then
			return false, _t("unexpected path")
		end
		local trash = dir .. "/_deleted"
		if lfs.attributes(trash) == nil then
			local made = lfs.mkdir(trash)
			if not made then
				return false, _t("could not create the _deleted folder")
			end
		end
		local target = trash .. "/" .. name
		if lfs.attributes(target) ~= nil then
			return false, _t("a file with that name already exists in _deleted")
		end
		if type(os) ~= "table" or type(os.rename) ~= "function" then
			return false, _t("os.rename is not available in this build")
		end
		local ok, err = os.rename(path, target)
		if ok then
			return true, target
		end
		return false, tostring(err)
	else
		if type(os) ~= "table" or type(os.remove) ~= "function" then
			return false, _t("os.remove is not available in this build")
		end
		local ok, err = os.remove(path)
		if ok then
			return true, path
		end
		return false, tostring(err)
	end
end

local function menu_callback(index, event)
	if event ~= "select" then
		return false
	end

	local entries = collect_entries()
	local entry = entries[index]
	if entry == nil then
		return false
	end

	if entry.kind == "mode" then
		trash_mode = not trash_mode
		manager.machine:popmessage(_t("ROM delete action: ") ..
			(trash_mode and _t("move to _deleted folder") or _t("delete permanently")))

	elseif entry.kind == "file" then
		if pending ~= entry.path then
			pending = entry.path
			manager.machine:popmessage(string.format(_t("Select %s again to confirm"), entry.text))
		else
			pending = nil
			local ok, detail = remove_path(entry.path)
			log_line(string.format("action %s -> %s %s", entry.path, tostring(ok), tostring(detail)))
			if ok then
				manager.machine:popmessage(string.format(_t("ROM file removed: %s"), detail))
			else
				manager.machine:popmessage(string.format(_t("Could not remove ROM file: %s"), detail))
			end
		end
	end

	return false
end

function romdelete.startplugin()
	emu.register_menu(menu_callback, menu_populate, _t("Delete ROM files"))
end

return exports
