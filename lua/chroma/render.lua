---Picker window rendering for the color picker.
---
---Owns the Chroma floating-window lifecycle (creation, keymap wiring) and the
---line-by-line rendering of the color field, channel sliders, format list
---and preview swatch.

local color = require("chroma.color")
local geo = require("chroma.geometry")
local hl_mod = require("chroma.highlights")
local state_mod = require("chroma.state")
local util = require("chroma.util")
local window = require("chroma.window")

local align = util.align

local render_ns = vim.api.nvim_create_namespace("chroma_render")

local M = {}

local CHANNEL_LABEL_WIDTH = 11

---Byte column of the `▸` selection marker on channel rows.
local MARKER_COL = 2

---Indent of the color field and the hue marker row: two spaces, the marker
---column, the channel label column and two spaces.
local FIELD_PREFIX = "  " .. "  " .. align("", CHANNEL_LABEL_WIDTH) .. "  "

-- ── Line building helpers ────────────────────────────────────────────────────

---Append a composed line to the lines + hls arrays.
---@param lines string[]
---@param hls table[]
---@param parts table[] `{ { text, hl_group? }, ... }`
local function add_line(lines, hls, parts)
	local row = #lines
	local text = ""
	for _, part in ipairs(parts) do
		local chunk = part[1] or ""
		local start = #text
		text = text .. chunk
		if part[2] and chunk ~= "" then
			hls[#hls + 1] = { row = row, start_col = start, end_col = #text, hl = part[2] }
		end
	end
	lines[#lines + 1] = text
end

---Compute the display width of a parts array.
---@param parts table[]
---@return number
local function parts_width(parts)
	local width = 0
	for _, part in ipairs(parts) do
		width = width + vim.api.nvim_strwidth(part[1] or "")
	end
	return width
end

---Build a channel label with its shortcut key highlighted.
---@param label string
---@param selected boolean
---@return table[]
local function channel_label_parts(label, selected)
	local shortcut = label:sub(1, 1)
	local rest = label:sub(2)
	local padding = string.rep(" ", math.max(0, CHANNEL_LABEL_WIDTH - vim.api.nvim_strwidth(label)))
	return {
		{ shortcut, "ChromaFooterKey" },
		{ rest .. padding, selected and "ChromaActive" or "ChromaSelectorTitle" },
	}
end

---Add a line with left-aligned and right-aligned part groups.
---@param lines string[]
---@param hls table[]
---@param left table[]
---@param right table[]
---@param width number
local function add_split_line(lines, hls, left, right, width)
	local pad = math.max(1, width - parts_width(left) - parts_width(right))
	local parts = vim.list_extend(vim.deepcopy(left), { { string.rep(" ", pad) } })
	vim.list_extend(parts, right)
	add_line(lines, hls, parts)
end

-- ── Slider + field rendering parts ───────────────────────────────────────────

---Build the hue bar display parts.
---@return table[]
local function hue_slider_parts()
	local parts = {}
	for index, hue in ipairs(geo.hue_sections) do
		parts[#parts + 1] = { string.rep("█", geo.HUE_SEGMENT_WIDTH), hl_mod.hue_hl(index, hue) }
	end
	return parts
end

---Build the hue marker (▼) display parts.
---@param value number Current hue.
---@return table[]
local function hue_marker_parts(value)
	local parts = {}
	local active = geo.nearest_hue_section(value)
	for index, _ in ipairs(geo.hue_sections) do
		parts[#parts + 1] = {
			index == active and "▼" or string.rep(" ", geo.HUE_SEGMENT_WIDTH),
			index == active and "ChromaAccent" or nil,
		}
	end
	return parts
end

---Build parts for a single row of the color field.
---@param state ChromaState
---@param row number 1-based row within the field.
---@return table[]
local function color_field_parts(state, row)
	local parts = {}
	for x = 1, geo.COLOR_FIELD_WIDTH do
		local active = x == state.field_x and row == state.field_y
		parts[#parts + 1] = {
			active and "◆" or "█",
			active and hl_mod.field_cursor_hl(state.hue, x, row) or hl_mod.field_hl(x, row),
		}
	end
	return parts
end

---Build parts for a channel slider bar.
---@param def table Channel definition.
---@param value number Current channel value.
---@param width number Slider width in cells.
---@param model ChromaSliderModel
---@return table[]
local function slider_parts(def, value, width, model)
	if def.key == "h" then
		return hue_slider_parts()
	end

	local ratio = def.max == def.min and 0 or (value - def.min) / (def.max - def.min)
	ratio = math.max(0, math.min(1, ratio))
	local fill = math.floor(ratio * width + 0.5)
	local parts = {}
	local rgb_slider = geo.rgb_slider_targets[def.key] ~= nil

	for index = 1, width do
		local segment_ratio = rgb_slider and index / width or (width == 1 and 1 or (index - 1) / (width - 1))
		if index <= fill then
			parts[#parts + 1] = { "█", hl_mod.slider_hl(def, index, segment_ratio, model) }
		else
			parts[#parts + 1] = rgb_slider and { " " } or { "░", "ChromaBarEmpty" }
		end
	end

	return parts
end

-- ── Footer ───────────────────────────────────────────────────────────────────

local function picker_footer()
	-- cspell: disable
	return {
		{ " ", "ChromaFooter" },
		{ " hjkl/arrows ", "ChromaFooterKey" },
		{ "=adjust ", "ChromaFooterDesc" },
		{ " tab ", "ChromaFooterKey" },
		{ " next ", "ChromaFooterDesc" },
		{ " i", "ChromaFooterKey" },
		{ "nput ", "ChromaFooterDesc" },
		{ " f", "ChromaFooterKey" },
		{ "ormat ", "ChromaFooterDesc" },
		{ " p", "ChromaFooterKey" },
		{ "alette ", "ChromaFooterDesc" },
		{ " y", "ChromaFooterKey" },
		{ "ank ", "ChromaFooterDesc" },
		{ " ?", "ChromaFooterKey" },
		{ " help ", "ChromaFooterDesc" },
		{ " ", "ChromaFooter" },
	}
	-- cspell: enable
end

-- ── Main render ──────────────────────────────────────────────────────────────

---Describe what confirm does with the color.
---@param state ChromaState
---@return string
local function mode_label(state)
	if state.target then
		return state.live_preview and "live replacement" or "replace on confirm"
	end
	return state.insert_on_confirm and "insert on confirm" or "no target"
end

---Build the complete buffer model for the picker window.
---@param state ChromaState
---@return string[] lines
---@return table[] hls
---@return { row: number, col: number }? cursor 0-based position of the active control.
local function build_model(state)
	hl_mod.ensure()
	local cfg = state_mod.get_config()
	local lines = {}
	local hls = {}
	local cursor
	local swatch = hl_mod.live_swatch_hl(state.color, false, "Current")
	local text_swatch = hl_mod.live_swatch_hl(state.color, true, "CurrentText")
	local preview = { { string.rep("█", geo.PREVIEW_WIDTH), swatch } }
	local hex_preview = { { " " .. color.to_hex(state.color, state.color.a < 1) .. " ", text_swatch } }
	local format_lines = {
		{
			{ "  " },
			{ "Chroma", "ChromaTitle" },
			{ "  •  " .. mode_label(state), "ChromaMuted" },
		},
		{ { "  Formats", "ChromaTitle" } },
	}

	-- Formats the target cannot take (see `State:formats()`) are shown muted.
	local available = state:formats()
	for _, fmt in ipairs(cfg.format_order) do
		local active = fmt == state.format
		local usable = vim.tbl_contains(available, fmt)
		format_lines[#format_lines + 1] = {
			{ "  " },
			{ active and "● " or "○ ", active and "ChromaAccent" or "ChromaMuted" },
			{
				align(color.format_labels[fmt], 13),
				active and "ChromaActive" or (usable and "ChromaSelectorTitle" or "ChromaMuted"),
			},
			{ "  " },
			{ color.format(state.color, fmt), usable and "ChromaValue" or "ChromaMuted" },
		}
	end

	for row = 1, math.max(10, #format_lines) do
		add_split_line(lines, hls, format_lines[row] or { { "  " } }, preview, geo.LAYOUT_WIDTH)
	end
	add_split_line(lines, hls, { { "  " } }, { { string.rep(" ", geo.PREVIEW_WIDTH) } }, geo.LAYOUT_WIDTH)
	add_split_line(lines, hls, { { "  " } }, hex_preview, geo.LAYOUT_WIDTH)
	add_line(lines, hls, { { "" } })

	add_line(lines, hls, {
		{ "  " },
		{
			state.field_active and "▸ " or "  ",
			state.field_active and "ChromaAccent" or "ChromaMuted",
		},
		{
			align("Color Field", 11),
			state.field_active and "ChromaActive" or "ChromaTitle",
		},
		{ "  " },
		{ "hjkl or arrows to adjust saturation", "ChromaMuted" },
	})
	hl_mod.define_field(state.hue)
	for row = 1, geo.COLOR_FIELD_HEIGHT do
		if state.field_active and row == state.field_y then
			cursor = { row = #lines, col = #FIELD_PREFIX + (state.field_x - 1) * #"█" }
		end
		local parts = { { FIELD_PREFIX } }
		vim.list_extend(parts, color_field_parts(state, row))
		add_line(lines, hls, parts)
	end

	add_line(lines, hls, { { "" } })
	add_line(lines, hls, {
		{ "  Channels", "ChromaTitle" },
		{ "  (hjkl or arrows to adjust values)", "ChromaMuted" },
	})
	---@type ChromaSliderModel
	local model = {
		color = state.color,
		hue = state.hue,
		s = state.hsl.s,
		l = state.hsl.l,
		bg = geo.slider_background(),
	}
	for index, def in ipairs(color.channel_defs) do
		local value = state:channel_value(def.key)
		local selected = not state.field_active and index == state.channel_index
		if def.key == "h" then
			local marker = { { FIELD_PREFIX } }
			vim.list_extend(marker, hue_marker_parts(value))
			add_line(lines, hls, marker)
		end
		if selected then
			-- Keep the cursor on the selected row so a short window scrolls to it.
			cursor = { row = #lines, col = MARKER_COL }
		end
		local parts = {
			{ "  " },
			{ selected and "▸ " or "  ", selected and "ChromaAccent" or "ChromaMuted" },
		}
		vim.list_extend(parts, channel_label_parts(def.label, selected))
		parts[#parts + 1] = { "  " }
		vim.list_extend(parts, slider_parts(def, value, geo.CHANNEL_SLIDER_WIDTH, model))
		vim.list_extend(parts, {
			{ "  " },
			{
				align(math.floor(value + 0.5) .. def.unit, 6),
				selected and "ChromaAccent" or "ChromaValue",
			},
		})
		add_line(lines, hls, parts)
	end
	return lines, hls, cursor
end

---Flush the rendered model into the picker buffer.
---@param state ChromaState
local function render(state)
	local win = state.win
	if not (win and win:buf_valid()) then
		return
	end
	local lines, hls, cursor = build_model(state)
	local buf = win.buf
	vim.api.nvim_buf_clear_namespace(buf, render_ns, 0, -1)
	vim.bo[buf].modifiable = true
	vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
	vim.bo[buf].modifiable = false
	for _, h in ipairs(hls) do
		vim.api.nvim_buf_set_extmark(buf, render_ns, h.row, h.start_col, { end_col = h.end_col, hl_group = h.hl })
	end
	if cursor and win:win_valid() then
		pcall(vim.api.nvim_win_set_cursor, win.win, { cursor.row + 1, cursor.col })
	end
end

-- ── Keymaps ──────────────────────────────────────────────────────────────────

---Picker keys that call a `ChromaState` method: lhs, method, arguments, description.
---The order is the order of the help popup.
local STATE_KEYS = {
	{ "<cr>", "confirm", {}, "Apply" },
	{ "q", "cancel", {}, "Cancel" },
	{ "<esc>", "cancel", {}, "Cancel" },
	{ "h", "adjust", { -1 }, "Left / Decrease" },
	{ "<left>", "adjust", { -1 }, "Left / Decrease" },
	{ "l", "adjust", { 1 }, "Right / Increase" },
	{ "<right>", "adjust", { 1 }, "Right / Increase" },
	{ "k", "adjust_vertical", { -1 }, "Up / Previous" },
	{ "<up>", "adjust_vertical", { -1 }, "Up / Previous" },
	{ "j", "adjust_vertical", { 1 }, "Down / Next" },
	{ "<down>", "adjust_vertical", { 1 }, "Down / Next" },
	{ "<s-left>", "adjust", { -1, true }, "Left ×3 / Decrease ×10" },
	{ "-", "adjust", { -1, true }, "Left ×3 / Decrease ×10" },
	{ "<s-right>", "adjust", { 1, true }, "Right ×3 / Increase ×10" },
	{ "+", "adjust", { 1, true }, "Right ×3 / Increase ×10" },
	{ "<s-up>", "adjust_vertical", { -1, true }, "Up ×3" },
	{ "<s-down>", "adjust_vertical", { 1, true }, "Down ×3" },
	{ "<tab>", "next_channel", { 1 }, "Next control" },
	{ "<s-tab>", "next_channel", { -1 }, "Previous control" },
	{ "c", "select_field", {}, "Color field" },
	{ "H", "select_channel", { "h" }, "Hue" },
	{ "S", "select_channel", { "s" }, "Saturation" },
	{ "L", "select_channel", { "l" }, "Lightness" },
	{ "R", "select_channel", { "r" }, "Red" },
	{ "G", "select_channel", { "g" }, "Green" },
	{ "B", "select_channel", { "b" }, "Blue" },
	{ "A", "select_channel", { "a" }, "Alpha" },
	{ "f", "cycle_format", { 1 }, "Next format" },
	{ "F", "cycle_format", { -1 }, "Previous format" },
	{ "i", "prompt_value", {}, "Input color" },
	{ "a", "prompt_save_palette", {}, "Save to palette" },
	{ "y", "copy", {}, "Copy" },
	{ "Y", "copy_all", {}, "Copy all formats" },
}

---Build the picker key specs for `state`.
---@param state ChromaState
---@return ChromaWindowKey[]
local function picker_keys(state)
	-- Lazy-load palette module to avoid circular requires at file load time.
	local palette = require("chroma.palette")
	local specs = {}
	for _, key in ipairs(STATE_KEYS) do
		local method, args = key[2], key[3]
		specs[#specs + 1] = { key[1], function() state[method](state, unpack(args)) end, desc = key[4] }
	end
	vim.list_extend(specs, {
		{ "p", function() palette.open({ state = state }) end, desc = "Palettes" },
		{ "r", function() palette.open({ state = state, recents_only = true }) end, desc = "Recents" },
		{ "?", function(win) win:toggle_help() end, desc = "Help" },
	})
	return specs
end

-- ── Window creation ──────────────────────────────────────────────────────────

---Create and show the picker window for the given state.
---@param state ChromaState
function M.show(state)
	-- An Insert mode mapping can open the picker; its buffer is not modifiable.
	local mode = vim.api.nvim_get_mode().mode
	local was_inserting = mode:find("^[iR]") ~= nil or mode:find("^ni") ~= nil
	if was_inserting then
		vim.cmd("stopinsert")
	end

	state_mod.set_current(state)

	-- Wire the render method into the state so `state:render()` works.
	function state:render() render(self) end

	hl_mod.ensure()
	local cfg = state_mod.get_config()
	local format_rows = math.max(10, #(cfg.format_order or color.formats) + 2)

	state.win = window.new({
		show = false,
		text = { "" },
		ft = "chroma",
		height = geo.PICKER_HEIGHT + math.max(0, format_rows - 10),
		title = "󰏘  Chroma",
		footer = picker_footer(),
		hl_ns = hl_mod.ns,
		keys = picker_keys(state),
		on_close = function()
			if state_mod.current() == state and not state.closed then
				state:cancel(false)
			end
		end,
	})
	state.win:show()
	-- After the picker took focus, so `WinLeave` handlers of the source window
	-- (for example a 'winhighlight' for inactive windows) have already run.
	state:attach_editor_highlights()
	render(state)
	state:sync_editor_preview()
	if was_inserting then
		-- Leaving Insert mode moves the cursor one cell left after this call
		-- returns; render again to put it back on the active control.
		vim.schedule(function()
			if state:is_open() then
				render(state)
			end
		end)
	end
end

return M
