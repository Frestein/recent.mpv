-- Thin wrapper around mpv's native watch history (select.lua).
-- All entries live in watch_history.jsonl, maintained by mpv core. This script
-- adds no key bindings and writes no history of its own. It only exposes the
-- native entries through uosc, saves the current position before switching,
-- and allows removing a single entry.

local utils = require "mp.utils"
local options = require "mp.options"

local o = {
	-- Write watch later for the current file before loading a history entry.
	write_watch_later = true,
	-- Measure menu item widths once at startup, so the first user-visible
	-- opening of the menu is not slow. Disable if startup latency matters more.
	prewarm_uosc = true,
}
options.read_options(o)

-- Use the same formatting and deduplication settings as the native select.lua.
local native = {
	history_date_format = "%Y-%m-%d %H:%M:%S",
	hide_history_duplicates = true,
}
options.read_options(native, "select")

local uosc_available = false
local pending_delete = nil

local function history_path()
	local path = mp.get_property("watch-history-path")
	if not path or path == "" then
		path = "~~state/watch_history.jsonl"
	end
	return mp.command_native({ "expand-path", path })
end

-- Read the core history file once, keeping both raw lines (for deletion) and
-- parsed entries. Do not rewrite the file here: mpv appends to it itself.
local function read_history()
	local path = history_path()
	local file, err = io.open(path, "r")
	if not file then
		return nil, err, path
	end
	local data = { path = path, lines = {}, entries = {} }
	for line in file:lines() do
		local n = #data.lines + 1
		data.lines[n] = line
		local entry = utils.parse_json(line)
		if entry and entry.path then
			entry.line = n
			data.entries[#data.entries + 1] = entry
		end
	end
	file:close()
	return data
end

-- Newest first, with the same duplicate handling as select.lua.
local function display_entries(data)
	local seen = {}
	local entries = {}
	for i = #data.entries, 1, -1 do
		local entry = data.entries[i]
		if not native.hide_history_duplicates or not seen[entry.path] then
			seen[entry.path] = true
			entries[#entries + 1] = entry
		end
	end
	return entries
end

local function get_ext(path)
	if path:find("://") then
		return (path:match("^(%a[%w.+-]-)://") or ""):upper()
	end
	return (path:match(".+%.(%w+)$") or ""):upper()
end

-- Match the informative output of the native console menu.
local function format_entry(entry)
	local ok, date = pcall(os.date, native.history_date_format, entry.time)
	if not ok then
		date = tostring(entry.time)
	end
	local prefix = "(" .. date .. ") "
	if entry.title then
		return prefix .. entry.title .. " (" .. entry.path .. ")"
	end
	if entry.path:find("://") then
		return prefix .. entry.path
	end
	local dir, filename = utils.split_path(entry.path)
	return prefix .. filename .. " (" .. dir .. ")"
end

local function open_uosc_menu(menu)
	mp.commandv("script-message-to", "uosc", "open-menu", utils.format_json(menu))
end

local function close_uosc_menu(menu_type)
	mp.commandv("script-message-to", "uosc", "close-menu", menu_type or "recent_menu")
end

local function build_menu()
	local data, err = read_history()
	if not data then
		mp.msg.warn("Cannot read watch history: " .. (err or "unknown error"))
		mp.osd_message("Watch history unavailable", 3000)
		return nil
	end
	local entries = display_entries(data)
	local menu = {
		type = "recent_menu",
		title = "Recently played",
		items = {},
		callback = { mp.get_script_name(), "menu-event" },
	}
	if #entries == 0 then
		menu.items[1] = { title = "Nothing here", selectable = false, muted = true }
		return menu
	end
	for i, entry in ipairs(entries) do
		menu.items[i] = {
			title = format_entry(entry),
			hint = get_ext(entry.path),
			value = { i, entry.path, entry.line },
			actions = { { name = "delete", icon = "delete", label = "Delete (del)" } },
		}
	end
	return menu
end

local function display_recent()
	if not uosc_available then
		mp.commandv("script-binding", "select/select-watch-history")
		return
	end
	local menu = build_menu()
	if menu then
		open_uosc_menu(menu)
	end
end

local function open_entry(value)
	local index, path = tonumber(value[1]), value[2]
	local data = read_history()
	if not index or not path or not data then
		return
	end
	local entry = display_entries(data)[index]
	if not entry or entry.path ~= path then
		mp.msg.warn("History entry changed; reopen the menu")
		return
	end
	close_uosc_menu()
	if o.write_watch_later then
		mp.command("write-watch-later-config")
	end
	mp.commandv("loadfile", entry.path, "replace")
end

-- Remove exactly one line from the core history file.
local function delete_entry(value)
	local line = tonumber(value[3])
	local data = read_history()
	if not line or not data or not data.lines[line] then
		return
	end
	local entry = utils.parse_json(data.lines[line])
	if not entry or not entry.path or entry.path ~= value[2] then
		return
	end
	local kept = {}
	for i, text in ipairs(data.lines) do
		if i ~= line then
			kept[#kept + 1] = text
		end
	end
	local file, err = io.open(data.path, "w")
	if not file then
		mp.msg.error("Cannot update watch history: " .. (err or "unknown error"))
		return
	end
	file:write(table.concat(kept, "\n"))
	if #kept > 0 then
		file:write("\n")
	end
	file:close()
	mp.osd_message("Removed one history entry", 2000)
end

local function confirm_delete(value)
	pending_delete = value
	local menu = {
		type = "recent_confirm",
		title = "Delete this history entry?",
		items = {
			{ title = "No", value = "no" },
			{ title = "Yes, delete", value = "yes", bold = true },
		},
		callback = { mp.get_script_name(), "confirm-event" },
	}
	open_uosc_menu(menu)
end

mp.register_script_message("menu-event", function(json)
	local event = utils.parse_json(json)
	if not event then
		return
	end
	local value = event.value
	if event.type == "activate" and type(value) == "table" then
		if event.action == "delete" then
			close_uosc_menu()
			confirm_delete(value)
		else
			open_entry(value)
		end
	elseif event.type == "key" and event.key == "del" and event.selected_item then
		local item = event.selected_item
		if type(item.value) == "table" then
			close_uosc_menu()
			confirm_delete(item.value)
		end
	end
end)

mp.register_script_message("confirm-event", function(json)
	local event = utils.parse_json(json)
	if not event or event.type ~= "activate" then
		return
	end
	close_uosc_menu("recent_confirm")
	if event.value == "yes" and pending_delete then
		delete_entry(pending_delete)
	end
	pending_delete = nil
	display_recent()
end)

local function prewarm()
	if not uosc_available or not o.prewarm_uosc then
		return
	end
	local menu = build_menu()
	if menu then
		open_uosc_menu(menu)
		close_uosc_menu()
	end
end

-- uosc broadcasts its version when it loads, so this also works when uosc
-- starts after this script.
mp.register_script_message("uosc-version", function()
	uosc_available = true
	mp.add_timeout(1, prewarm)
end)
mp.commandv("script-message-to", "uosc", "get-version", mp.get_script_name())

-- The only entry point for user scripts and uosc controls. Native g-h/g-w
-- bindings are left untouched.
mp.register_script_message("display-recent", display_recent)
