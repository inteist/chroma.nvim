local color = require("chroma.color")
local util = require("chroma.util")

local notify = util.notify

local M = {}

local config = {
	path = vim.fn.stdpath("state") .. "/chroma.nvim/palettes.json",
	max_recents = 32,
}

local cache ---@type table?

---True after the palette file failed to load: saving would replace the
---user's data with defaults, so the store keeps changes in memory only.
local save_disabled = false

local default_data = {
	version = 1,
	recents = {},
	palettes = {
		{
			name = "Dotconfig Vivid",
			colors = {
				{ hex = "#161616", label = "Editor background" },
				{ hex = "#e5e5e5", label = "Foreground" },
				{ hex = "#4fa5e8", label = "Keyword blue" },
				{ hex = "#7cd5ff", label = "Variable blue" },
				{ hex = "#e572d3", label = "Magenta" },
				{ hex = "#ffd866", label = "Function yellow" },
				{ hex = "#35e6b7", label = "Type teal" },
				{ hex = "#ec8f6e", label = "String salmon" },
				{ hex = "#72b068", label = "Comment green" },
				{ hex = "#f44747", label = "Error red" },
			},
		},
	},
}

local function now() return os.time() end

local function deepcopy(value) return vim.deepcopy(value) end

---Read and decode the palette file.
---@return table? data Decoded data, or nil when the file is missing, empty or broken.
---@return string? err Set when the file exists but cannot be read or decoded.
local function read_json(path)
	if vim.uv.fs_stat(path) == nil then
		return nil
	end

	local ok, lines = pcall(vim.fn.readfile, path)
	if not ok then
		return nil, "Chroma could not read " .. path
	end

	local text = table.concat(lines, "\n")
	if vim.trim(text) == "" then
		return nil
	end
	local ok_decode, decoded = pcall(vim.json.decode, text)
	if ok_decode and type(decoded) == "table" then
		return decoded
	end
	return nil, "Chroma could not parse " .. path
end

local function write_json(path, data)
	vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p")
	local ok, encoded = pcall(vim.json.encode, data)
	if not ok then
		notify("Failed to encode color palettes", "error")
		return false
	end
	local ok_write, err = pcall(vim.fn.writefile, { encoded }, path)
	if not ok_write then
		notify("Failed to save color palettes: " .. tostring(err), "error")
		return false
	end
	return true
end

local function color_key(entry)
	local parsed = color.parse(entry.hex or entry.value or entry[1] or "")
	return parsed and color.to_hex(parsed, true) or tostring(entry.hex or entry.value or entry[1] or ""):lower()
end

-- A hand-edited file can hold any JSON type in any field, and JSON `null`
-- decodes to `vim.NIL`.  These helpers keep only values of the expected type.

---@return table
local function list_of(value) return type(value) == "table" and value or {} end

---@return string?
local function text_of(value)
	if type(value) == "string" then
		return value
	end
	if type(value) == "number" then
		return tostring(value)
	end
	return nil
end

---@return number
local function time_of(value) return type(value) == "number" and value or now() end

local function normalize_entry(entry)
	if type(entry) == "string" then
		entry = { hex = entry }
	end
	if type(entry) ~= "table" then
		return nil
	end

	-- `parse_input` also accepts hand-edited hex without `#`.
	local value = entry.hex or entry.value or entry[1]
	local parsed = type(value) == "string" and color.parse_input(value) or nil
	if not parsed then
		return nil
	end

	return {
		hex = color.to_hex(parsed, parsed.a < 1),
		label = text_of(entry.label) or text_of(entry.name),
		created_at = time_of(entry.created_at),
		used_at = time_of(entry.used_at or entry.updated_at),
	}
end

local function normalize_palette(palette)
	if type(palette) ~= "table" then
		return nil
	end

	local normalized = {
		name = text_of(palette.name) or "Custom",
		colors = {},
	}

	for _, entry in ipairs(list_of(palette.colors or palette)) do
		local item = normalize_entry(entry)
		if item then
			normalized.colors[#normalized.colors + 1] = item
		end
	end

	return normalized
end

local function normalize_data(data)
	data = type(data) == "table" and data or deepcopy(default_data)
	local normalized = {
		version = 1,
		recents = {},
		palettes = {},
	}

	for _, entry in ipairs(list_of(data.recents)) do
		local item = normalize_entry(entry)
		if item then
			normalized.recents[#normalized.recents + 1] = item
		end
	end

	for _, palette in ipairs(list_of(data.palettes)) do
		local item = normalize_palette(palette)
		if item and #item.colors > 0 then
			normalized.palettes[#normalized.palettes + 1] = item
		end
	end

	if #normalized.palettes == 0 then
		normalized.palettes = deepcopy(default_data.palettes)
	end

	return normalized
end

local function find_palette(data, name)
	for _, palette in ipairs(data.palettes) do
		if palette.name == name then
			return palette
		end
	end
	local palette = { name = name, colors = {} }
	data.palettes[#data.palettes + 1] = palette
	return palette
end

local function remove_duplicate(list, key)
	for i = #list, 1, -1 do
		if color_key(list[i]) == key then
			table.remove(list, i)
		end
	end
end

---Find the list and position of a picker item returned by `items()`.
---
---The color key decides the match; the item's index only chooses between
---entries with the same key.  The list can change after `items()` ran (for
---example, a copy moves a color to the top of the recents), and a stale
---index alone would then point at a different color.
---@param data table
---@param item table
---@return table? list
---@return number? index
local function locate(data, item)
	local lists = {}
	if item.scope == "recent" then
		lists[1] = data.recents
	elseif item.scope == "palette" then
		for _, palette in ipairs(data.palettes) do
			if palette.name == item.palette then
				lists[#lists + 1] = palette.colors
			end
		end
	end

	for _, list in ipairs(lists) do
		local entry = list[item.index]
		if entry and color_key(entry) == item.key then
			return list, item.index
		end
		for index, candidate in ipairs(list) do
			if color_key(candidate) == item.key then
				return list, index
			end
		end
	end
	return nil, nil
end

---Configure the palette store.
---@param opts? { path?: string, max_recents?: number }
function M.setup(opts)
	config = vim.tbl_deep_extend("force", config, opts or {})
	cache = nil
	save_disabled = false
end

---Return the palette JSON path used by the store.
---@return string
function M.path() return config.path end

---Load palette data from disk, creating an in-memory default model when needed.
---
---When the file exists but cannot be read or decoded, the store copies it to
---`<path>.bak`, reports the error, and stops saving for this session, so the
---user's file is never replaced with the defaults.
---@return table
function M.load()
	if cache then
		return cache
	end
	local data, err = read_json(config.path)
	if err then
		save_disabled = true
		local backup = config.path .. ".bak"
		local copied = vim.uv.fs_copyfile(config.path, backup)
		notify(
			("%s. Chroma will not save colors in this session. Correct the file and restart Neovim.%s"):format(
				err,
				copied and (" A copy is in " .. backup .. ".") or ""
			),
			"error"
		)
	end
	cache = normalize_data(data or default_data)
	return cache
end

---Persist the current palette model to disk.
---@return boolean saved False when saving is off for this session or failed.
function M.save()
	if save_disabled then
		return false
	end
	return write_json(config.path, M.load())
end

---Parse a color given to the store API.  Strings may leave out the `#`.
---@param value string|DotconfigColor
---@return DotconfigColor?
local function to_color(value) return type(value) == "table" and color.normalize(value) or color.parse_input(value) end

---Remember a color at the top of the recent list.
---@param value string|DotconfigColor
---@param label? string
---@return table? entry
function M.add_recent(value, label)
	local parsed = to_color(value)
	if not parsed then
		return nil
	end

	local entry = {
		hex = color.to_hex(parsed, parsed.a < 1),
		label = label,
		created_at = now(),
		used_at = now(),
	}
	local data = M.load()
	remove_duplicate(data.recents, color_key(entry))
	table.insert(data.recents, 1, entry)
	while #data.recents > config.max_recents do
		table.remove(data.recents)
	end
	M.save()
	return entry
end

---Return the most recently used color entry, if one has been recorded.
---
---The UI uses this to seed new picker sessions with the user's last working
---color instead of falling back to a hard-coded default every time.
---@return table? entry
function M.last_recent()
	local entry = M.load().recents[1]
	return entry and deepcopy(entry) or nil
end

---Save or update a color in a named custom palette.
---@param palette_name string
---@param value string|DotconfigColor
---@param label? string
---@return table? entry
---@return boolean? saved False when the change could not be written to disk.
function M.add_to_palette(palette_name, value, label)
	palette_name = vim.trim(palette_name or "")
	if palette_name == "" then
		palette_name = "Custom"
	end

	local parsed = to_color(value)
	if not parsed then
		return nil
	end

	local data = M.load()
	local palette = find_palette(data, palette_name)
	local entry = {
		hex = color.to_hex(parsed, parsed.a < 1),
		label = label,
		created_at = now(),
		used_at = now(),
	}
	remove_duplicate(palette.colors, color_key(entry))
	table.insert(palette.colors, 1, entry)
	return entry, M.save()
end

---Remove an item returned from `items()`.
---@param item table
---@return boolean removed
---@return boolean? saved False when the change could not be written to disk.
function M.remove(item)
	local list, index = locate(M.load(), item)
	if not list then
		return false
	end
	table.remove(list, index)
	return true, M.save()
end

---Move a palette/recent item to a different palette.
---@param item table Picker item returned by `items()`.
---@param new_palette string New palette name.
---@return boolean moved
---@return boolean? saved False when the change could not be written to disk.
function M.move_to_palette(item, new_palette)
	new_palette = vim.trim(new_palette or "")
	if new_palette == "" then
		new_palette = "Custom"
	end

	local data = M.load()
	local list, index = locate(data, item)
	if not list then
		return false
	end

	local entry = table.remove(list, index)
	local dest = find_palette(data, new_palette)
	entry.used_at = now()
	remove_duplicate(dest.colors, color_key(entry))
	table.insert(dest.colors, 1, entry)

	return true, M.save()
end

---Set the label of an item in `data` without saving.
---@param data table
---@param item table
---@param label string?
---@return boolean
local function set_label(data, item, label)
	local list, index = locate(data, item)
	if not list then
		return false
	end
	local clean_label = vim.trim(label or "")
	list[index].label = clean_label ~= "" and clean_label or nil
	list[index].used_at = now()
	return true
end

---Rename a palette/recent item returned from `items()`.
---
---An empty label intentionally clears the name, which makes quick cleanup from
---the palette picker possible without editing the JSON file by hand.
---@param item table Picker item returned by `items()`.
---@param label string? New display label. Empty string clears the label.
---@return boolean renamed
---@return boolean? saved False when the change could not be written to disk.
function M.rename(item, label)
	if not set_label(M.load(), item, label) then
		return false
	end
	return true, M.save()
end

---Rename several items and write the file once.
---@param changes { item: table, label: string }[]
---@return number renamed
---@return boolean saved False when the changes could not be written to disk.
function M.rename_many(changes)
	local data = M.load()
	local renamed = 0
	for _, change in ipairs(changes) do
		if set_label(data, change.item, change.label) then
			renamed = renamed + 1
		end
	end
	return renamed, renamed == 0 or M.save()
end

---Return a flat, picker-friendly list of recent and palette colors.
---@return table[]
function M.items()
	local data = M.load()
	local ret = {}

	for index, entry in ipairs(data.recents) do
		ret[#ret + 1] = vim.tbl_extend("force", deepcopy(entry), {
			scope = "recent",
			palette = "Recent",
			index = index,
			key = color_key(entry),
		})
	end

	for _, palette in ipairs(data.palettes) do
		for index, entry in ipairs(palette.colors) do
			ret[#ret + 1] = vim.tbl_extend("force", deepcopy(entry), {
				scope = "palette",
				palette = palette.name,
				index = index,
				key = color_key(entry),
			})
		end
	end

	return ret
end

---Return available palette names for prompts and picker labels.
---@return string[]
function M.palette_names()
	local names = {}
	for _, palette in ipairs(M.load().palettes) do
		names[#names + 1] = palette.name
	end
	return names
end

return M
