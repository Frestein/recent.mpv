-- SPDX-License-Identifier: GPL-3.0-or-later
-- Enhanced recent menus for mpv.
--
-- g-h / g-w are remapped in input.conf to script bindings provided here.
-- With uosc loaded, entries are shown in a paged menu: only one page is ever
-- handed to uosc, so it never has to measure thousands of item strings at
-- once. Search and deletion are handled through callbacks over the full,
-- in-memory list. Without uosc, the native select.lua menus are used.

local utils = require "mp.utils"
local options = require "mp.options"

local o = {
	-- Save the current file's position before loading a history entry.
	write_watch_later = true,
	-- Number of entries sent to uosc at once.
	page_size = 50,
	-- Remove a selected entry when its file no longer exists.
	remove_missing = true,
}
options.read_options(o)

-- Formatting and deduplication match the native select.lua.
local native = {
	history_date_format = "%Y-%m-%d %H:%M:%S",
	hide_history_duplicates = true,
}
options.read_options(native, "select")

local PAGE = math.max(1, math.floor(tonumber(o.page_size) or 50))
local SCRIPT = mp.get_script_name()
local WINDOWS = mp.get_property("platform") == "windows"
local CLEANUP_BATCH = 25

local uosc_available = false
local state = {
	kind = nil,
	source = nil,
	entries = {},
	query = "",
	page = 1,
}

local function expand(path)
	return mp.command_native({ "expand-path", path })
end

local function is_url(path)
	return path:find("://", 1, true) ~= nil
end

local function is_absolute_path(path)
	if WINDOWS then
		return path:match("^%a:[/\\]") ~= nil or path:match("^[/\\]") ~= nil
	end
	return path:sub(1, 1) == "/"
end

-- Only paths that unambiguously refer to a local file may be checked and
-- removed automatically. Watch-later configs can contain a basename or a
-- truncated path, so those are left alone.
local function can_verify_path(path, kind)
	if type(path) ~= "string" or path == "" or is_url(path) or not is_absolute_path(path) then
		return false
	end
	if kind == "later" then
		if #path >= 1023 or mp.get_property_bool("ignore-path-in-watch-later-config") then
			return false
		end
	end
	return true
end

local function report_error(message)
	mp.msg.error(message)
	mp.osd_message(message, 3000)
end

local function read_lines(path)
	local file, err = io.open(path, "r")
	if not file then
		return nil, err
	end
	local lines = {}
	for line in file:lines() do
		lines[#lines + 1] = line
	end
	file:close()
	return lines
end

local function lines_to_content(lines)
	if #lines == 0 then
		return ""
	end
	return table.concat(lines, "\n") .. "\n"
end

-- Replace the file atomically so a crash cannot leave a truncated history.
local function write_file_atomic(path, content)
	local tmp = path .. ".recent.tmp"
	local file, err = io.open(tmp, "w")
	if not file then
		return nil, err
	end
	local ok, write_err = file:write(content)
	if not ok then
		file:close()
		os.remove(tmp)
		return nil, write_err
	end
	local closed, close_err = file:close()
	if not closed then
		os.remove(tmp)
		return nil, close_err
	end
	local renamed, rename_err = os.rename(tmp, path)
	if renamed then
		return true
	end
	if WINDOWS then
		local backup = path .. ".recent.bak"
		os.remove(backup)
		local moved, move_err = os.rename(path, backup)
		if not moved then
			os.remove(tmp)
			return nil, move_err
		end
		local replaced, replace_err = os.rename(tmp, path)
		if replaced then
			os.remove(backup)
			return true
		end
		os.rename(backup, path)
		os.remove(tmp)
		return nil, replace_err
	end
	os.remove(tmp)
	return nil, rename_err
end

-- Serialize read-modify-write cycles between recent.mpv instances. The lock is
-- best-effort: mpv itself appends history without taking it.
local function open_lock_file(path)
	local file = io.open(path, "wx")
	if file then
		return file
	end
	if utils.file_info(path) then
		return nil
	end
	-- Lua builds without the "x" mode extension still need a usable lock.
	return io.open(path, "w")
end

local function acquire_lock(path)
	local lock_path = path .. ".lock"
	local file = open_lock_file(lock_path)
	if not file then
		local info = utils.file_info(lock_path)
		if info and os.time() - (info.mtime or 0) > 30 then
			os.remove(lock_path)
			file = open_lock_file(lock_path)
		end
	end
	if not file then
		return nil
	end
	file:write(tostring(os.time()), "\n")
	file:close()
	return lock_path
end

local function with_lock(path, callback)
	local lock_path = acquire_lock(path)
	if not lock_path then
		return nil, "history is busy"
	end
	local ok, result, err = pcall(callback)
	os.remove(lock_path)
	if not ok then
		return nil, result
	end
	return result, err
end

local function get_ext(path)
	if is_url(path) then
		return (path:match("^(%a[%w.+-]-)://") or ""):upper()
	end
	return (path:match(".+%.(%w+)$") or ""):upper()
end

local function history_file_path()
	local path = mp.get_property("watch-history-path")
	if not path or path == "" then
		path = "~~state/watch_history.jsonl"
	end
	return expand(path)
end

local function read_history()
	local file, err = io.open(history_file_path(), "r")
	if not file then
		return nil, err
	end
	local entries = {}
	local line_number = 0
	for line in file:lines() do
		line_number = line_number + 1
		local entry = utils.parse_json(line)
		if entry
			and type(entry.path) == "string"
			and entry.path ~= ""
			and (entry.title == nil or type(entry.title) == "string")
		then
			entry.line = line_number
			entries[#entries + 1] = entry
		end
	end
	file:close()
	return entries
end

local function dedupe(entries)
	local seen = {}
	local result = {}
	for i = #entries, 1, -1 do
		local entry = entries[i]
		if not native.hide_history_duplicates or not seen[entry.path] then
			seen[entry.path] = true
			result[#result + 1] = entry
		end
	end
	return result
end

local function format_history(entry)
	local ok, date = pcall(os.date, native.history_date_format, entry.time)
	if not ok then
		date = tostring(entry.time)
	end
	local prefix = "(" .. date .. ") "
	if entry.title then
		return prefix .. entry.title .. " (" .. entry.path .. ")"
	end
	if is_url(entry.path) then
		return prefix .. entry.path
	end
	local dir, filename = utils.split_path(entry.path)
	return prefix .. filename .. " (" .. dir .. ")"
end

local function read_watch_later_path(path)
	local file = io.open(path, "r")
	if not file then
		return nil
	end
	local line = file:read()
	file:close()
	if line and line ~= "# redirect entry" and line:match("^# ") then
		local media_path = line:sub(3)
		if media_path ~= "" then
			return media_path
		end
	end
	return nil
end

local function read_watch_later()
	local dir = mp.get_property("current-watch-later-dir")
	if not dir then
		return nil
	end
	local entries = {}
	for _, name in ipairs(utils.readdir(dir, "files") or {}) do
		local full = utils.join_path(dir, name)
		local path = read_watch_later_path(full)
		if path then
			local info = utils.file_info(full)
			entries[#entries + 1] = {
				path = path,
				time = info and info.mtime or 0,
				file = full,
			}
		end
	end
	table.sort(entries, function(a, b) return a.time > b.time end)
	return entries
end

local function format_watch_later(entry)
	local ok, date = pcall(os.date, "%Y-%m-%d", entry.time)
	if not ok then
		date = tostring(entry.time)
	end
	return "(" .. date .. ") " .. entry.path
end

local sources = {
	history = {
		type = "recent_history",
		title = "Recently played",
		read = function()
			local entries = read_history()
			return entries and dedupe(entries)
		end,
		format = format_history,
	},
	later = {
		type = "recent_watch_later",
		title = "Watch later",
		read = read_watch_later,
		format = format_watch_later,
	},
}

local function utf8_char(codepoint)
	if codepoint < 0x80 then
		return string.char(codepoint)
	elseif codepoint < 0x800 then
		return string.char(
			0xC0 + math.floor(codepoint / 0x40),
			0x80 + codepoint % 0x40
		)
	elseif codepoint < 0x10000 then
		return string.char(
			0xE0 + math.floor(codepoint / 0x1000),
			0x80 + math.floor(codepoint / 0x40) % 0x40,
			0x80 + codepoint % 0x40
		)
	end
	return string.char(
		0xF0 + math.floor(codepoint / 0x40000),
		0x80 + math.floor(codepoint / 0x1000) % 0x40,
		0x80 + math.floor(codepoint / 0x40) % 0x40,
		0x80 + codepoint % 0x40
	)
end

local function lower_codepoint(codepoint)
	if codepoint >= 0x41 and codepoint <= 0x5A then
		return codepoint + 0x20
	end
	if (codepoint >= 0xC0 and codepoint <= 0xD6)
		or (codepoint >= 0xD8 and codepoint <= 0xDE) then
		return codepoint + 0x20
	end
	if codepoint == 0x178 then
		return 0xFF
	end
	if codepoint >= 0x400 and codepoint <= 0x40F then
		return codepoint + 0x50
	end
	if codepoint >= 0x410 and codepoint <= 0x42F then
		return codepoint + 0x20
	end
	if (codepoint >= 0x460 and codepoint <= 0x481
		or codepoint >= 0x48A and codepoint <= 0x4BF
		or codepoint >= 0x4D0 and codepoint <= 0x4FF) and codepoint % 2 == 0 then
		return codepoint + 1
	end
	return codepoint
end

-- Lua's string.lower() is byte-oriented and leaves non-ASCII UTF-8 unchanged
-- in mpv's C locale. Handle the common Latin and Cyrillic ranges explicitly.
local function utf8_lower(value)
	local result = {}
	local i = 1
	while i <= #value do
		local c = value:byte(i)
		local codepoint, length
		if c < 0x80 then
			codepoint, length = c, 1
		elseif c >= 0xC2 and c <= 0xDF then
			local c2 = value:byte(i + 1)
			if c2 and c2 >= 0x80 and c2 <= 0xBF then
				codepoint, length = (c % 0x20) * 0x40 + (c2 % 0x40), 2
			end
		elseif c >= 0xE0 and c <= 0xEF then
			local c2, c3 = value:byte(i + 1, i + 2)
			if c2 and c3 and c2 >= 0x80 and c2 <= 0xBF and c3 >= 0x80 and c3 <= 0xBF then
				codepoint = (c % 0x10) * 0x1000 + (c2 % 0x40) * 0x40 + (c3 % 0x40)
				length = 3
			end
		elseif c >= 0xF0 and c <= 0xF4 then
			local c2, c3, c4 = value:byte(i + 1, i + 3)
			if c2 and c3 and c4
				and c2 >= 0x80 and c2 <= 0xBF
				and c3 >= 0x80 and c3 <= 0xBF
				and c4 >= 0x80 and c4 <= 0xBF
			then
				codepoint = (c % 0x08) * 0x40000 + (c2 % 0x40) * 0x1000
					+ (c3 % 0x40) * 0x40 + (c4 % 0x40)
				length = 4
			end
		end
		if not codepoint then
			result[#result + 1] = value:sub(i, i)
			i = i + 1
		else
			result[#result + 1] = utf8_char(lower_codepoint(codepoint))
			i = i + length
		end
	end
	return table.concat(result)
end

local function filtered_entries()
	if state.query == "" then
		return state.entries
	end
	local terms = {}
	for term in utf8_lower(state.query):gmatch("%S+") do
		terms[#terms + 1] = term
	end
	local result = {}
	for _, entry in ipairs(state.entries) do
		local text = entry.search_text
		if not text then
			text = utf8_lower(state.source.format(entry) .. " " .. (entry.path or ""))
			entry.search_text = text
		end
		local matches = true
		for _, term in ipairs(terms) do
			if not text:find(term, 1, true) then
				matches = false
				break
			end
		end
		if matches then
			result[#result + 1] = entry
		end
	end
	return result
end

-- Only one page is ever sent to uosc. This is the lazy part: uosc measures
-- PAGE titles instead of every history entry.
local function build_menu()
	local source = state.source
	local entries = filtered_entries()
	local total = #entries
	if total > 0 and (state.page - 1) * PAGE + 1 > total then
		state.page = math.ceil(total / PAGE)
	end
	local first = (state.page - 1) * PAGE + 1
	local last = math.min(first + PAGE - 1, total)

	local items = {}
	-- Keep the "newer" navigation at the top of the menu.
	if first > 1 then
		items[1] = {
			title = "Newer entries",
			value = { action = "page", page = state.page - 1 },
		}
	end
	for i = first, last do
		local entry = entries[i]
		items[#items + 1] = {
			title = source.format(entry),
			hint = get_ext(entry.path),
			value = {
				path = entry.path,
				line = entry.line,
				file = entry.file,
				time = entry.time,
				title = entry.title,
				kind = state.kind,
			},
			actions = { { name = "delete", icon = "delete", label = "Delete (del)" } },
		}
	end
	if last < total then
		items[#items + 1] = {
			title = string.format("Older entries (%d more)", total - last),
			value = { action = "page", page = state.page + 1 },
		}
	end
	if #items == 0 then
		items[1] = { title = "Nothing here", selectable = false, muted = true }
	end

	return {
		type = source.type,
		title = source.title,
		items = items,
		callback = { SCRIPT, "menu-event" },
		on_search = "callback",
		search_suggestion = state.query ~= "" and state.query or nil,
	}
end

local function close_menu(menu_type)
	mp.commandv("script-message-to", "uosc", "close-menu", menu_type)
end

local function open_menu(kind)
	if not uosc_available then
		mp.commandv("script-binding", kind == "history"
			and "select/select-watch-history" or "select/select-watch-later")
		return
	end
	local source = sources[kind]
	local entries = source.read()
	if not entries then
		mp.msg.warn("Cannot read " .. kind .. " entries")
		mp.osd_message("No watch " .. kind .. " data available", 3000)
		return
	end
	state.kind = kind
	state.source = source
	state.entries = entries
	state.query = ""
	state.page = 1
	mp.commandv("script-message-to", "uosc", "open-menu", utils.format_json(build_menu()))
end

-- `update-menu` preserves uosc's search widget, so live filtering must use it.
local function update_menu()
	if state.source then
		mp.commandv("script-message-to", "uosc", "update-menu", utils.format_json(build_menu()))
	end
end

-- A fresh `open-menu` resets uosc's mouse_nav and scroll state. `update-menu`
-- would keep both, which makes paging by mouse stay scrolled to the bottom.
local function reopen_menu()
	if state.source then
		mp.commandv("script-message-to", "uosc", "open-menu", utils.format_json(build_menu()))
	end
end

-- Reload entries after a deletion but keep the current page and query. If the
-- page became empty, fall back to the previous one (page 1 stays page 1).
local function refresh_menu()
	if not state.source then
		return
	end
	local entries = state.source.read()
	if entries then
		state.entries = entries
	end
	local total = #filtered_entries()
	if total == 0 then
		state.page = 1
	elseif (state.page - 1) * PAGE + 1 > total then
		state.page = math.max(1, math.ceil(total / PAGE))
	end
	-- Keep uosc's scroll position: unlike paging, deletion should not jump.
	update_menu()
end

local delete_entry

local function entry_matches(entry, value)
	if not entry or entry.path ~= value.path then
		return false
	end
	if value.time ~= nil and entry.time ~= value.time then
		return false
	end
	if value.title ~= nil and entry.title ~= value.title then
		return false
	end
	return true
end

local function find_history_line(lines, value)
	local line = tonumber(value.line)
	if line and lines[line] then
		local entry = utils.parse_json(lines[line])
		if entry_matches(entry, value) then
			return line
		end
	end
	for i, text in ipairs(lines) do
		if entry_matches(utils.parse_json(text), value) then
			return i
		end
	end
	return nil
end

local function delete_history_entry(value)
	local path = history_file_path()
	local ok, err = with_lock(path, function()
		local lines, read_err = read_lines(path)
		if not lines then
			return nil, read_err
		end
		local index = find_history_line(lines, value)
		if not index then
			return nil, "history entry no longer exists"
		end
		table.remove(lines, index)
		return write_file_atomic(path, lines_to_content(lines))
	end)
	if not ok then
		report_error("Cannot update watch history: " .. tostring(err))
	end
	return ok
end

local function open_entry(value)
	if not value or type(value.path) ~= "string" or value.path == "" then
		return
	end
	local kind = value.kind or state.kind
	if o.remove_missing and can_verify_path(value.path, kind) then
		if not utils.file_info(value.path) then
			delete_entry(value)
			refresh_menu()
			return
		end
	end
	if state.source then
		close_menu(state.source.type)
	end
	if o.write_watch_later then
		mp.command("write-watch-later-config")
	end
	mp.commandv("loadfile", value.path, "replace")
end

function delete_entry(value)
	if not value then
		return true
	end
	if value.line then
		return delete_history_entry(value)
	end
	if value.file then
		local current = read_watch_later_path(value.file)
		if not current then
			return true
		end
		if current ~= value.path then
			report_error("Watch-later entry changed; menu refreshed")
			return false
		end
		local ok, err = os.remove(value.file)
		if not ok then
			report_error("Cannot remove watch-later entry: " .. tostring(err))
		end
		return ok
	end
	return true
end

mp.register_script_message("menu-event", function(json)
	local event = utils.parse_json(json)
	if not event then
		return
	end
	if event.type == "search" then
		state.query = event.query or ""
		state.page = 1
		update_menu()
		if state.source then
			mp.commandv("script-message-to", "uosc", "select-menu-item", state.source.type, "1")
		end
		return
	end
	local value = event.value
	if event.type == "activate" and type(value) == "table" then
		if value.action == "page" then
			state.page = tonumber(value.page) or 1
			reopen_menu()
		elseif value.path then
			if event.action == "delete" then
				delete_entry(value)
				refresh_menu()
			else
				open_entry(value)
			end
		end
	elseif event.type == "key" and event.key == "del" and event.selected_item then
		local selected = event.selected_item.value
		if type(selected) == "table" and selected.path then
			delete_entry(selected)
			refresh_menu()
		end
	end
end)

-- Manually invoked cleanup of entries whose files no longer exist. URL entries
-- are skipped: their availability cannot be checked with file_info.
local cleanup_state = nil

local function start_cleanup(selection)
	if cleanup_state then
		return
	end
	if not uosc_available then
		mp.msg.warn("Cleanup requires uosc")
		return
	end
	selection = selection or ""
	if selection ~= "history" and selection ~= "later" then
		selection = "all"
	end

	local queue = {}
	-- Deduplicate per source: the same path is normally present in both the
	-- history and watch-later lists, and both need to be checked.
	local seen = { history = {}, later = {} }
	local function add(path, kind, file)
		if type(path) ~= "string" or seen[kind][path] or not can_verify_path(path, kind) then
			return
		end
		seen[kind][path] = true
		queue[#queue + 1] = { path = path, kind = kind, file = file }
	end

	if selection ~= "later" then
		for _, entry in ipairs(dedupe(read_history() or {})) do
			add(entry.path, "history")
		end
	end
	if selection ~= "history" then
		for _, entry in ipairs(read_watch_later() or {}) do
			add(entry.path, "later", entry.file)
		end
	end

	cleanup_state = {
		queue = queue,
		index = 1,
		missing_history = {},
		missing_later = {},
	}
	if #queue == 0 then
		cleanup_state = nil
		return
	end

	local function step()
		if not cleanup_state then
			return
		end
		for _ = 1, CLEANUP_BATCH do
			local item = cleanup_state.queue[cleanup_state.index]
			if not item then
				for path in pairs(cleanup_state.missing_history) do
					if utils.file_info(path) then
						cleanup_state.missing_history[path] = nil
					end
				end
				local history_count = 0
				for _, entry in ipairs(read_history() or {}) do
					if cleanup_state.missing_history[entry.path] then
						history_count = history_count + 1
					end
				end
				for file, path in pairs(cleanup_state.missing_later) do
					if utils.file_info(path) or read_watch_later_path(file) ~= path then
						cleanup_state.missing_later[file] = nil
					end
				end
				local later_count = 0
				for _ in pairs(cleanup_state.missing_later) do
					later_count = later_count + 1
				end
				if history_count + later_count == 0 then
					cleanup_state = nil
					return
				end
				local menu = {
					type = "recent_cleanup_confirm",
					title = string.format(
						"Remove %d history and %d watch-later entries?",
						history_count, later_count
					),
					items = {
						{ title = "No", value = "no" },
						{ title = "Yes, remove", value = "yes", bold = true },
					},
					callback = { SCRIPT, "cleanup-event" },
				}
				mp.commandv("script-message-to", "uosc", "open-menu", utils.format_json(menu))
				return
			end
			cleanup_state.index = cleanup_state.index + 1
			if not utils.file_info(item.path) then
				if item.kind == "history" then
					cleanup_state.missing_history[item.path] = true
				else
					cleanup_state.missing_later[item.file] = item.path
				end
			end
		end
		mp.add_timeout(0.01, step)
	end
	step()
end

local function apply_cleanup()
	if not cleanup_state then
		return
	end
	local missing = cleanup_state.missing_history
	if next(missing) then
		local path = history_file_path()
		local ok, err = with_lock(path, function()
			local lines, read_err = read_lines(path)
			if not lines then
				return nil, read_err
			end
			local kept = {}
			for _, line in ipairs(lines) do
				local entry = utils.parse_json(line)
				if entry and type(entry.path) == "string" and missing[entry.path] then
					if utils.file_info(entry.path) then
						kept[#kept + 1] = line
					end
				else
					kept[#kept + 1] = line
				end
			end
			return write_file_atomic(path, lines_to_content(kept))
		end)
		if not ok then
			report_error("Cannot update watch history: " .. tostring(err))
		end
	end
	for file, path in pairs(cleanup_state.missing_later) do
		if read_watch_later_path(file) == path and not utils.file_info(path) then
			local ok, err = os.remove(file)
			if not ok then
				report_error("Cannot remove watch-later entry: " .. tostring(err))
			end
		end
	end
	cleanup_state = nil
	close_menu("recent_cleanup_confirm")
	refresh_menu()
end

mp.register_script_message("cleanup-event", function(json)
	local event = utils.parse_json(json)
	if not event then
		return
	end
	if event.type == "close" then
		cleanup_state = nil
		return
	end
	if event.type ~= "activate" then
		return
	end
	if event.value == "yes" then
		apply_cleanup()
	else
		cleanup_state = nil
		close_menu("recent_cleanup_confirm")
	end
end)

mp.register_script_message("cleanup", function(arg)
	start_cleanup(arg)
end)
mp.add_key_binding(nil, "cleanup", function(info)
	if info.event == "down" or info.event == "press" then
		start_cleanup(info.arg)
	end
end, { complex = true })

-- uosc broadcasts its version on load. The probe also detects an already
-- loaded uosc, which does not answer get-version but accepts the message.
mp.register_script_message("uosc-version", function()
	uosc_available = true
end)
if mp.commandv("script-message-to", "uosc", "get-version", SCRIPT) then
	uosc_available = true
end

-- Bound explicitly in input.conf: g-h / g-w. No other keys are touched.
mp.add_key_binding(nil, "watch-history", function() open_menu("history") end)
mp.add_key_binding(nil, "watch-later", function() open_menu("later") end)

-- Kept for the uosc control buttons.
mp.register_script_message("display-recent", function() open_menu("history") end)
mp.register_script_message("display-watch-later", function() open_menu("later") end)
