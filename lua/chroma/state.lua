---Color picker state machine.
---
---Manages the active color, format, target buffer reference, channel
---selection, and field cursor position.  The state is the central model
---that `render.lua` reads from and `palette.lua` / keymaps write to.
---
---Hue and HSL saturation/lightness are kept as floats next to the 8-bit RGB
---color, so slider steps that round to the same RGB value are not lost.
---The target range is tracked with an extmark, so the live preview keeps
---writing to the right place when other text on the line moves.

local color = require("chroma.color")
local store = require("chroma.store")
local geo = require("chroma.geometry")
local hl = require("chroma.highlights")
local input = require("chroma.input")
local util = require("chroma.util")

local notify = util.notify

local preview_ns = vim.api.nvim_create_namespace("chroma_preview")
local target_ns = vim.api.nvim_create_namespace("chroma_target")

---Formats that can replace the arguments of a wrapper call such as
---`Color(r, g, b, a)` without changing the argument order.  A bare tuple keeps
---its detected format (see `State:formats()`).
local ARGS_FORMATS = {
	rgb = { "rgb", "rgba" },
	rgba = { "rgb", "rgba" },
	argb = { "argb" },
}

-- ── Module-level state ───────────────────────────────────────────────────────

local config = {
	default_color = "#7cd5ff",
	default_format = "hex",
	format_order = color.formats,
	insert_on_confirm = true,
	live_preview = true,
	store = {},
}

local current_state ---@type ChromaState?

-- ── Config access ────────────────────────────────────────────────────────────

---Return the current configuration table (read-only access for other modules).
---@return table
local function get_config() return config end

-- ── Target location helpers ──────────────────────────────────────────────────

---Locate a color in the current visual selection and narrow the
---replacement region to just the inner arguments when the match is a
---prefixed or bare tuple (e.g. `Color(r, g, b)` → replace only `r, g, b`).
---@return table?
local function locate_visual_target()
	local start_pos = vim.fn.getpos("'<")
	local end_pos = vim.fn.getpos("'>")
	if start_pos[2] == 0 or end_pos[2] == 0 then
		return nil
	end

	local row1, col1 = start_pos[2] - 1, start_pos[3] - 1
	local row2, col2 = end_pos[2] - 1, end_pos[3]
	if row1 > row2 or (row1 == row2 and col1 > col2) then
		row1, row2 = row2, row1
		col1, col2 = col2 - 1, col1 + 1
	end

	if row1 ~= row2 then
		return nil
	end

	local line = vim.api.nvim_buf_get_lines(0, row1, row1 + 1, false)[1] or ""
	local text = line:sub(col1 + 1, col2)
	local parsed, fmt = color.parse(text)
	if parsed then
		local start_col, end_col, original_text = col1, col2, text
		local span = color.replacement_span(text, fmt)
		if span then
			local leading = #(text:match("^%s*") or "")
			start_col = col1 + leading + span.start_col
			end_col = col1 + leading + span.end_col
			original_text = line:sub(start_col + 1, end_col)
		end
		return {
			buf = vim.api.nvim_get_current_buf(),
			row = row1,
			start_col = start_col,
			end_col = end_col,
			original_text = original_text,
			color = parsed,
			format = fmt,
			replace_mode = span and span.mode or nil,
			replace_suffix_len = span and span.suffix_len or 0,
			replace_bare = span and span.bare or nil,
		}
	end
	return nil
end

---Locate a color literal under the cursor and build a target table.
---When the match includes a replacement span (prefixed or bare tuples), the
---target’s start/end columns point at the inner arguments only.
---@return table?
local function locate_cursor_target()
	local buf = vim.api.nvim_get_current_buf()
	local row, col = unpack(vim.api.nvim_win_get_cursor(0))
	row = row - 1
	local line = vim.api.nvim_buf_get_lines(buf, row, row + 1, false)[1] or ""
	local match = color.find_at(line, col)
	if not match then
		return nil
	end
	return {
		buf = buf,
		row = row,
		start_col = match.replace_start_col or match.start_col,
		end_col = match.replace_end_col or match.end_col,
		original_text = match.replace_text or match.text,
		color = match.color,
		format = match.format,
		replace_mode = match.replace_mode,
		replace_suffix_len = match.replace_suffix_len or 0,
		replace_bare = match.replace_bare,
	}
end

---Parse a seed value into a color + format, notifying on failure.
---@param value string
---@param fallback_format? string
---@return DotconfigColor? parsed
---@return string? fmt
local function parse_seed(value, fallback_format)
	local parsed, fmt, err = color.parse_input(value)
	if not parsed then
		notify(err or "Could not parse color", "error")
		return nil, nil
	end
	return parsed, fallback_format or fmt
end

---Return the most recently used color as a seed.
---@return DotconfigColor? color
---@return string? fmt
local function last_recent_seed()
	local recent = store.last_recent()
	if not recent then
		return nil, nil
	end
	local parsed = color.parse(recent.hex)
	if not parsed then
		return nil, nil
	end
	return parsed, parsed.a < 1 and "hexa" or config.default_format
end

---Return a default seed color, preferring the last recent.
---@return DotconfigColor color
---@return string fmt
local function default_seed()
	local recent, recent_fmt = last_recent_seed()
	if recent then
		return recent, recent_fmt
	end
	return color.parse_input(config.default_color), config.default_format
end

---Resolve the initial color, format, and target from open options.
---@param opts table
---@return DotconfigColor color
---@return string fmt
---@return table? target
local function resolve_initial(opts)
	opts = opts or {}
	if opts.target then
		return opts.target.color, opts.target.format, opts.target
	end

	-- Explicit values come first so `:ColorPicker #ff00ff` and input prompts
	-- always seed the picker with what the user typed, even if the cursor also
	-- happens to be on a different color literal.
	if opts.value then
		local parsed, fmt = parse_seed(opts.value, opts.format)
		if parsed then
			return parsed, fmt, nil
		end
	end

	local target = opts.selection and locate_visual_target() or locate_cursor_target()
	if target then
		return target.color, target.format, target
	end

	if opts.default_color then
		local parsed, fmt = parse_seed(opts.default_color, opts.format or config.default_format)
		if parsed then
			return parsed, fmt, nil
		end
	end

	local parsed, fmt = default_seed()
	return parsed, opts.format or fmt, nil
end

---HSL saturation and lightness of a color, as floats in percent.
---@param c DotconfigColor
---@return { s: number, l: number }
local function hsl_of(c)
	local hsl = color.to_hsl(c)
	return { s = hsl.s, l = hsl.l }
end

---@param value number
---@param min number
---@param max number
---@return number
local function clamp(value, min, max) return math.max(min, math.min(max, value)) end

---@param buf number?
local function clear_preview(buf)
	if buf and vim.api.nvim_buf_is_valid(buf) then
		vim.api.nvim_buf_clear_namespace(buf, preview_ns, 0, -1)
	end
end

-- ── State class ──────────────────────────────────────────────────────────────

---@class ChromaState
---@field color DotconfigColor
---@field format string
---@field target table?
---@field source_buf number
---@field source_win number
---@field source_pos number[]
---@field channel_index number
---@field field_active boolean
---@field field_x number
---@field field_y number
---@field hue number Hue in degrees; kept for gray colors, which have no hue.
---@field hsl { s: number, l: number } HSL saturation and lightness floats.
---@field changed boolean Whether the user changed the color or the format.
---@field closed boolean
---@field insert_on_confirm boolean
---@field live_preview boolean
---@field win ChromaWindow?
---@field editor_ns_win number? Source window that uses `highlights.editor_ns`.
---@field insert_mark number? Extmark of the insert position when there is no target.
---@field preview fun()
local State = {}
State.__index = State

---Create a new picker state from the given options.
---@param opts table
---@return ChromaState
function State.new(opts)
	local initial, fmt, target = resolve_initial(opts)
	initial = color.normalize(initial or color.parse_input(config.default_color))

	local initial_field = geo.color_field_position(initial)
	local self = setmetatable({
		color = initial,
		format = fmt or config.default_format,
		target = target,
		source_buf = vim.api.nvim_get_current_buf(),
		source_win = vim.api.nvim_get_current_win(),
		source_pos = vim.api.nvim_win_get_cursor(0),
		channel_index = 1,
		field_active = true,
		field_x = initial_field.x,
		field_y = initial_field.y,
		hue = initial_field.hsv.h,
		hsl = hsl_of(initial),
		changed = false,
		closed = false,
		insert_on_confirm = opts.insert_on_confirm ~= false and config.insert_on_confirm,
		live_preview = opts.live_preview ~= false and config.live_preview,
	}, State)

	self.preview = util.throttle(function() self:sync_editor_preview() end, 16)
	self:track_target()

	return self
end

---Whether the picker window is currently open.
---@return boolean
function State:is_open() return self.win and self.win.win and vim.api.nvim_win_is_valid(self.win.win) end

---Format the current color in the active (or given) format.
---@param fmt? string
---@return string
function State:current_text(fmt) return color.format(self.color, fmt or self.format) end

---Format the text that should be written back to the source target.
---
---When the target uses `replace_mode = "args"` (prefixed or bare tuples like
---`Color(...)`), only the inner comma-separated arguments are returned,
---preserving the surrounding wrapper intact in the source buffer.
---@param fmt? string
---@return string
function State:replacement_text(fmt)
	if self.target and self.target.replace_mode == "args" then
		return color.format_args(self.color, fmt or self.format)
	end
	return self:current_text(fmt)
end

---Re-derive the hue from the current RGB color when it carries chroma.
function State:sync_hue_from_color()
	local hsv = color.to_hsv(self.color)
	if hsv.s > 0 and hsv.v > 0 then
		self.hue = hsv.h
	end
end

---Re-derive the color field cursor from the current RGB color.
---
---The field cursor is tracked independently from RGB so low-value rows keep
---their saturation position even when multiple grid cells quantize to the same
---RGB value.
function State:sync_field_from_color()
	local position = geo.color_field_position(self.color)
	self.field_x = position.x
	self.field_y = position.y
end

---Current value of a channel slider.  Hue, saturation and lightness come from
---the float model, so small steps are not lost to 8-bit RGB rounding.
---@param key string
---@return number
function State:channel_value(key)
	if key == "h" then
		return self.hue
	end
	if key == "s" or key == "l" then
		return self.hsl[key]
	end
	return color.channel_value(self.color, key)
end

-- ── Formats ──────────────────────────────────────────────────────────────────

---Formats the user can switch to for the current target.
---
---A wrapper call only accepts argument lists in its own order, so
---`Color(r, g, b, a)` stays on rgb/rgba and `make_color(a, r, g, b)` stays on
---argb.  A bare tuple keeps its detected format: dropping the alpha of
---`(217, 217, 217, 0.5)` would change its arity, and a bare 3-tuple is not
---detected as a color, so the picker could not open on it again.
---@return string[]
function State:formats()
	local target = self.target
	if target and target.replace_mode == "args" then
		if target.replace_bare then
			return { target.format }
		end
		return ARGS_FORMATS[target.format] or { target.format }
	end
	return config.format_order
end

---Whether `fmt` can be written to the current target.
---@param fmt string
---@return boolean
function State:accepts_format(fmt)
	local target = self.target
	if target and target.replace_mode == "args" then
		return vim.tbl_contains(self:formats(), fmt)
	end
	return color.format_labels[fmt] ~= nil
end

-- ── Control navigation ───────────────────────────────────────────────────────

---Return the channel definition for the currently selected channel slider,
---or `nil` when the color field is active.
---@return table?
function State:selected_channel()
	if self.field_active then
		return nil
	end
	return color.channel_defs[self.channel_index]
end

---Jump focus to the color field.
function State:select_field()
	self.field_active = true
	self:render()
end

---Jump focus to a specific channel slider by key.
---@param key string
function State:select_channel(key)
	for index, def in ipairs(color.channel_defs) do
		if def.key == key then
			self.field_active = false
			self.channel_index = index
			self:render()
			return
		end
	end
end

---Cycle focus between the color field and channel sliders.
---@param delta? number `1` or `-1`.
function State:next_channel(delta)
	delta = delta or 1
	local count = #color.channel_defs + 1
	local current = self.field_active and 0 or self.channel_index
	local next_index = (current + delta) % count
	self.field_active = next_index == 0
	if not self.field_active then
		self.channel_index = next_index
	end
	self:render()
end

-- ── Color manipulation ───────────────────────────────────────────────────────

---Move the cursor within the color field.
---@param dx? number
---@param dy? number
---@param large? boolean
function State:move_field(dx, dy, large)
	local step = large and 3 or 1
	local x = clamp(self.field_x + (dx or 0) * step, 1, geo.COLOR_FIELD_WIDTH)
	local y = clamp(self.field_y + (dy or 0) * step, 1, geo.COLOR_FIELD_HEIGHT)
	self.field_active = true
	if x == self.field_x and y == self.field_y then
		-- At the edge of the field: nothing changes, so nothing is written.
		self:render()
		return
	end
	self:set_color(
		geo.color_field_color(self.hue, x, y, self.color.a),
		nil,
		{ hue = self.hue, field_x = x, field_y = y }
	)
end

---Handle vertical movement: field navigation or channel stepping.
---@param direction number `1` (down) or `-1` (up).
---@param large? boolean
function State:adjust_vertical(direction, large)
	if self.field_active then
		if direction > 0 and self.field_y == geo.COLOR_FIELD_HEIGHT then
			self.field_active = false
			self.channel_index = 1
			self:render()
			return
		end
		self:move_field(0, direction, large)
	else
		self:next_channel(direction)
	end
end

---Adjust the active control (field or channel slider).
---@param direction number `1` or `-1`.
---@param large? boolean
function State:adjust(direction, large)
	if self.field_active then
		self:move_field(direction, 0, large)
		return
	end

	local def = self:selected_channel()
	if not def then
		return
	end
	local step = direction * (large and def.large_step or def.step)
	local keep = { hue = self.hue, hsl = self.hsl, field_x = self.field_x, field_y = self.field_y }

	if def.key == "h" then
		-- Rotate the hue and keep the exact saturation and lightness.
		keep.hue = geo.discrete_hue(self.hue, direction, large)
		self:set_color(color.from_hsl(keep.hue, self.hsl.s, self.hsl.l, self.color.a), nil, keep)
	elseif def.key == "s" or def.key == "l" then
		keep.hsl = { s = self.hsl.s, l = self.hsl.l }
		keep.hsl[def.key] = clamp(keep.hsl[def.key] + step, def.min, def.max)
		keep.field_x, keep.field_y = nil, nil
		self:set_color(color.from_hsl(self.hue, keep.hsl.s, keep.hsl.l, self.color.a), nil, keep)
	elseif def.key == "a" then
		-- Alpha does not change RGB, so every derived value stays.
		self:set_color(color.adjust_channel(self.color, "a", step), nil, keep)
	else
		self:set_color(color.adjust_channel(self.color, def.key, step))
	end
end

---Set the color to a new value, optionally overriding the format and the
---derived hue, HSL and field values.
---@param value string|DotconfigColor
---@param fmt? string Ignored when the target cannot take this format.
---@param opts? { hue?: number, hsl?: { s: number, l: number }, field_x?: number, field_y?: number }
function State:set_color(value, fmt, opts)
	opts = opts or {}
	-- Strings come from callers (palette, API), not from buffer detection, so
	-- hex digits without `#` are accepted.
	local parsed = type(value) == "table" and color.normalize(value) or color.parse_input(value)
	if not parsed then
		notify("Could not parse color", "error")
		return
	end
	local previous_color, previous_format = self.color, self.format
	self.color = parsed
	if opts.hue then
		self.hue = (((opts.hue % 360) + 360) % 360)
	else
		self:sync_hue_from_color()
	end
	self.hsl = opts.hsl or hsl_of(parsed)
	if opts.field_x and opts.field_y then
		self.field_x = clamp(opts.field_x, 1, geo.COLOR_FIELD_WIDTH)
		self.field_y = clamp(opts.field_y, 1, geo.COLOR_FIELD_HEIGHT)
	else
		self:sync_field_from_color()
	end
	if fmt and self:accepts_format(fmt) then
		self.format = fmt
	end
	if not color.equal(previous_color, parsed) or previous_format ~= self.format then
		self.changed = true
	end
	self:render()
	self.preview()
end

-- ── Format cycling ───────────────────────────────────────────────────────────

---Switch to a specific output format.
---@param fmt string
function State:set_format(fmt)
	if fmt == self.format or not vim.tbl_contains(self:formats(), fmt) then
		return
	end
	self.format = fmt
	self.changed = true
	self:render()
	self.preview()
end

---Cycle through output formats.
---@param delta? number `1` or `-1`.
function State:cycle_format(delta)
	local formats = self:formats()
	if #formats < 2 then
		notify("This target keeps its format: " .. (color.format_labels[self.format] or self.format), "warn")
		return
	end
	local current = 1
	for index, fmt in ipairs(formats) do
		if fmt == self.format then
			current = index
			break
		end
	end
	local next_index = ((current - 1 + (delta or 1)) % #formats) + 1
	self:set_format(formats[next_index])
end

-- ── Target tracking ──────────────────────────────────────────────────────────

---Track the target range (or, without a target, the insert position) with an
---extmark and remember the buffer state.
function State:track_target()
	local target = self.target
	if not target then
		self:track_insert_position()
		return
	end
	if not vim.api.nvim_buf_is_valid(target.buf) then
		return
	end
	local ok, mark = pcall(vim.api.nvim_buf_set_extmark, target.buf, target_ns, target.row, target.start_col, {
		end_row = target.row,
		end_col = target.end_col,
		right_gravity = false,
		end_right_gravity = true,
	})
	if ok then
		target.mark = mark
	end
	target.was_modified = vim.bo[target.buf].modified
	target.tick = vim.api.nvim_buf_get_changedtick(target.buf)
end

---Return the current target range, or nil when the target text was deleted.
---@return number? row
---@return number? start_col
---@return number? end_col
function State:target_range()
	local target = self.target
	if not (target and target.mark and vim.api.nvim_buf_is_valid(target.buf)) then
		return nil
	end
	local mark = vim.api.nvim_buf_get_extmark_by_id(target.buf, target_ns, target.mark, { details = true })
	local details = mark[3]
	-- Deleting the target text leaves an empty range; deleting its line leaves
	-- an empty range at the start of the next line.  The picker's own writes
	-- never empty the range, so an empty range means the target is gone.
	if not (mark[1] and details and details.end_row == mark[1]) or details.end_col <= mark[2] then
		return nil
	end
	return mark[1], mark[2], details.end_col
end

---Track the cursor position that confirm inserts at, so it follows edits.
function State:track_insert_position()
	if not vim.api.nvim_buf_is_valid(self.source_buf) then
		return
	end
	local row, col = self.source_pos[1] - 1, self.source_pos[2]
	local ok, mark = pcall(vim.api.nvim_buf_set_extmark, self.source_buf, target_ns, row, col, { invalidate = true })
	if ok then
		self.insert_mark = mark
	end
end

---Return the insert position, or nil when its line was deleted.
---@return number? row
---@return number? col
function State:insert_position()
	if not (self.insert_mark and vim.api.nvim_buf_is_valid(self.source_buf)) then
		return nil
	end
	local mark = vim.api.nvim_buf_get_extmark_by_id(self.source_buf, target_ns, self.insert_mark, { details = true })
	if not mark[1] or (mark[3] and mark[3].invalid) then
		return nil
	end
	return mark[1], mark[2]
end

---Replace the target text.
---@param text string
---@return boolean wrote Whether the buffer changed.
function State:write_target(text)
	local target = self.target
	local row, start_col, end_col = self:target_range()
	if not (row and vim.bo[target.buf].modifiable) then
		return false
	end
	local ok, current = pcall(vim.api.nvim_buf_get_text, target.buf, row, start_col, row, end_col, {})
	if ok and current[1] == text then
		return false
	end
	if vim.api.nvim_buf_get_changedtick(target.buf) ~= target.tick then
		-- Something else edited the buffer since the last write of the picker.
		target.foreign = true
	end
	ok = pcall(vim.api.nvim_buf_set_text, target.buf, row, start_col, row, end_col, { text })
	target.tick = vim.api.nvim_buf_get_changedtick(target.buf)
	return ok
end

-- ── Editor preview ───────────────────────────────────────────────────────────

---Synchronise the inline preview in the source/target buffer.
function State:sync_editor_preview()
	if self.closed then
		return
	end
	if self.target then
		self:preview_target()
	else
		self:preview_cursor()
	end
end

---Write the live replacement and show a swatch after the target.
---
---Opening the picker does not touch the text: the replacement is written
---only after the user changed the color or the format.
function State:preview_target()
	local target = self.target
	if not vim.api.nvim_buf_is_valid(target.buf) then
		return
	end
	clear_preview(target.buf)
	if self.live_preview and self.changed and self:write_target(self:replacement_text()) then
		target.written = true
	end
	local row, _, end_col = self:target_range()
	if row then
		self:show_swatch(
			target.buf,
			row,
			end_col + (target.replace_suffix_len or 0),
			color.to_hex(self.color, self.color.a < 1)
		)
	end
end

---Show the text that confirm will insert at the cursor position.
function State:preview_cursor()
	if not (self.insert_on_confirm and vim.api.nvim_buf_is_valid(self.source_buf)) then
		return
	end
	clear_preview(self.source_buf)
	local row, col = self:insert_position()
	if row then
		self:show_swatch(self.source_buf, row, col, self:current_text())
	end
end

---Show `text` on the current color as inline virtual text.
---@param buf number
---@param row number
---@param col number
---@param text string
function State:show_swatch(buf, row, col, text)
	pcall(vim.api.nvim_buf_set_extmark, buf, preview_ns, row, col, {
		virt_text = { { "  " .. text .. "  ", self:editor_swatch_hl() } },
		virt_text_pos = "inline",
		hl_mode = "combine",
	})
end

---Swatch group for the source buffer, defined in the namespace that the
---source window uses.
---@return string hl_group
function State:editor_swatch_hl() return hl.editor_swatch_hl(self.color, self.editor_ns_win and hl.editor_ns or 0) end

---Give the source window the editor highlight namespace for this session.
---
---A change of a global highlight group redraws every window on the screen;
---a change in this namespace redraws only the source window.  A window that
---already has a namespace (from 'winhighlight' or a plugin) keeps it, and
---the swatch then uses the global group.
function State:attach_editor_highlights()
	local win = self.source_win
	if not vim.api.nvim_win_is_valid(win) or vim.api.nvim_get_hl_ns({ winid = win }) ~= -1 then
		return
	end
	vim.api.nvim_win_set_hl_ns(win, hl.editor_ns)
	self.editor_ns_win = win
end

---Remove the editor highlight namespace from the source window.
function State:detach_editor_highlights()
	local win = self.editor_ns_win
	self.editor_ns_win = nil
	if not (win and vim.api.nvim_win_is_valid(win)) or vim.api.nvim_get_hl_ns({ winid = win }) ~= hl.editor_ns then
		return
	end
	vim.api.nvim_win_set_hl_ns(win, -1)
	-- A 'winhighlight' set during the session was hidden by the namespace.
	local winhighlight = vim.wo[win].winhighlight
	if winhighlight ~= "" then
		vim.wo[win].winhighlight = winhighlight
	end
end

---Remove the inline previews and stop tracking the target.
function State:end_session()
	self:detach_editor_highlights()
	clear_preview(self.target and self.target.buf)
	clear_preview(self.source_buf)
	local target = self.target
	if target and target.mark and vim.api.nvim_buf_is_valid(target.buf) then
		pcall(vim.api.nvim_buf_del_extmark, target.buf, target_ns, target.mark)
	end
	if self.insert_mark and vim.api.nvim_buf_is_valid(self.source_buf) then
		pcall(vim.api.nvim_buf_del_extmark, self.source_buf, target_ns, self.insert_mark)
	end
end

---Restore the original text in the target buffer (undo live preview).
---
---When the buffer was unmodified before the picker opened and only the
---picker changed it, the buffer is marked unmodified again.
function State:restore_original()
	local target = self.target
	if not (target and target.written) then
		return
	end
	self:write_target(target.original_text)
	local row, start_col, end_col = self:target_range()
	if not row or target.foreign or target.was_modified then
		return
	end
	local ok, text = pcall(vim.api.nvim_buf_get_text, target.buf, row, start_col, row, end_col, {})
	if ok and text[1] == target.original_text and vim.api.nvim_buf_get_changedtick(target.buf) == target.tick then
		vim.bo[target.buf].modified = false
	end
end

-- ── Confirm / Cancel ─────────────────────────────────────────────────────────

---Confirm the current color: write to buffer, save to recents, close window.
function State:confirm()
	-- Use replacement_text() so prefixed tuples only replace the inner args,
	-- leaving the wrapper (e.g. `Color(...)`) intact in the source buffer.
	local text = self:replacement_text()
	self.closed = true
	-- Set when the text that confirm would replace (or the line it would
	-- insert into) was deleted while the picker was open.
	local lost = false
	if self.target then
		lost = self:target_range() == nil
		self:write_target(text)
	elseif
		self.insert_on_confirm
		and vim.api.nvim_buf_is_valid(self.source_buf)
		and vim.bo[self.source_buf].modifiable
	then
		local row, col = self:insert_position()
		lost = row == nil
		if row then
			pcall(vim.api.nvim_buf_set_text, self.source_buf, row, col, row, col, { text })
		end
	end
	self:end_session()
	store.add_recent(self.color)
	if self.win then
		self.win:close()
	end
	current_state = nil
	if lost then
		notify("The target text was deleted, so Chroma did not write " .. text, "warn")
	else
		notify("Applied " .. text)
	end
end

---Cancel the picker: restore original text, close window.
---@param close_window? boolean
function State:cancel(close_window)
	self.closed = true
	self:restore_original()
	self:end_session()
	if close_window ~= false and self.win then
		self.win:close()
	end
	current_state = nil
	notify("Color change cancelled", "warn")
end

-- ── Copy actions ─────────────────────────────────────────────────────────────

---Copy the current color in the active (or given) format.
---@param fmt? string
function State:copy(fmt)
	local text = self:current_text(fmt)
	util.copy_to_clipboard(text)
	store.add_recent(self.color)
	notify("Copied " .. text)
end

---Copy all format representations to the clipboard.
function State:copy_all()
	local lines = {}
	for _, fmt in ipairs(config.format_order) do
		lines[#lines + 1] = color.format_labels[fmt] .. ": " .. color.format(self.color, fmt)
	end
	util.copy_to_clipboard(table.concat(lines, "\n"))
	store.add_recent(self.color)
	notify("Copied all color formats")
end

-- ── Interactive prompts ──────────────────────────────────────────────────────

---Open an input prompt to type a color value.
function State:prompt_value()
	input.prompt({
		prompt = "Color value",
		default = self:current_text(),
	}, function(value)
		if not value or vim.trim(value) == "" then
			return
		end
		local parsed, fmt, err = color.parse_input(value)
		if not parsed then
			notify(err or "Could not parse color", "error")
			return
		end
		self:set_color(parsed, fmt)
	end)
end

---Prompt for a palette name + label and save the current color.
function State:prompt_save_palette()
	local default_palette = store.palette_names()[1] or "Custom"
	input.prompt({
		prompt = "Palette name",
		default = default_palette,
	}, function(name)
		if not name or vim.trim(name) == "" then
			return
		end
		input.prompt({
			prompt = "Color label (optional)",
			default = self:current_text("hex"),
		}, function(label)
			local _, saved = store.add_to_palette(name, self.color, label)
			local hex = self:current_text("hex")
			util.notify_saved(("Saved %s to %s"):format(hex, name), saved, ("Added %s to %s"):format(hex, name))
		end)
	end)
end

-- ── Render stub ──────────────────────────────────────────────────────────────
-- The actual rendering is in `render.lua`.  This method is overwritten by
-- `render.show()` once the window is created, so calling `self:render()` from
-- state methods correctly routes to the renderer.

---Render stub — replaced by `render.lua` once the window is created.
function State:render() end

-- ── Module API ───────────────────────────────────────────────────────────────

local M = {}

M.State = State

---Return the currently active picker state.
---@return ChromaState?
function M.current() return current_state end

---Set the module-level current state reference.
---@param state ChromaState?
function M.set_current(state) current_state = state end

---Expose target location helpers for other modules.
M.locate_visual_target = locate_visual_target
M.locate_cursor_target = locate_cursor_target

---Expose the default seed for the input prompt.
M.default_seed = default_seed

---Expose the config for read access.
M.get_config = get_config

---Configure the state module.
---@param opts? table
function M.setup(opts)
	config = vim.tbl_deep_extend("force", config, opts or {})
	if not color.parse_input(config.default_color or "") then
		notify(("Invalid default_color %q; Chroma uses #7cd5ff"):format(tostring(config.default_color)), "warn")
		config.default_color = "#7cd5ff"
	end
end

return M
