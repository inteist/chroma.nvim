---Palette / recent-colors manager window for the color picker.
---
---Shows saved and recent colors in two panes inside one floating container:
---the left pane lists swatch, palette and hex value (read-only), the right
---pane holds the labels, which you can edit in place and save with `:w`.
---The panes stay on the same row and scroll position.  The container is not
---focusable; focus moves between the two panes only.

local color = require("chroma.color")
local store = require("chroma.store")
local hl_mod = require("chroma.highlights")
local input = require("chroma.input")
local util = require("chroma.util")
local window = require("chroma.window")

local align = util.align
local notify = util.notify

local palette_ns = vim.api.nvim_create_namespace("chroma_palette")

-- Rows 1-2 hold the column header and a spacer; color rows start at row 3.
local HEADER_ROWS = 2
local FIRST_ROW = HEADER_ROWS + 1

local PALETTE_NAME_WIDTH = 18
local HEX_WIDTH = 10
---Display width of a left-pane row: `  ██ │ <palette> │ <hex> │`.
local LEFT_WIDTH = 2 + 2 + 3 + PALETTE_NAME_WIDTH + 3 + HEX_WIDTH + 2
local MIN_LABEL_WIDTH = 40
---On a narrow editor the color pane gets narrower first, down to this label width.
local MIN_VISIBLE_LABEL_WIDTH = 12
local MIN_HEIGHT, MAX_HEIGHT = 8, 24

-- 'scrollbind' and 'cursorbind' would also bind the user's own windows that
-- have them set (diff mode sets both), so the panes are synced by hand.
local PANE_OPTIONS = { cursorline = true, scrollbind = false, cursorbind = false, wrap = false }

local M = {}

-- ── Data helpers ─────────────────────────────────────────────────────────────

---Build a flat list of palette/recent items with a parseable color.
---@param recents_only? boolean
---@return table[]
local function palette_items(recents_only)
	local items = {}
	for _, item in ipairs(store.items()) do
		if (not recents_only or item.scope == "recent") and color.parse(item.hex) then
			items[#items + 1] = item
		end
	end
	return items
end

---Cut `text` to `width` display cells, marking the cut with `…`.
---@param text string
---@param width number
---@return string
local function truncate(text, width)
	if vim.api.nvim_strwidth(text) <= width then
		return text
	end
	return vim.fn.strcharpart(text, 0, width - 1) .. "…"
end

---Build one left-pane line from `{ text, hl_group? }` cells.
---@param cells table[]
---@param row number 0-based row, for the highlight entries.
---@param hls table[] Receives `{ row, start_col, end_col, hl_group }` entries.
---@return string
local function left_line(cells, row, hls)
	local line = ""
	for _, cell in ipairs(cells) do
		if cell[2] then
			hls[#hls + 1] = { row, #line, #line + #cell[1], cell[2] }
		end
		line = line .. cell[1]
	end
	return line
end

---Cells of the left-pane header or of an item row.
---@param item? table
---@return table[]
local function left_cells(item)
	local divider = { "│", "ChromaBorder" }
	if not item then
		return {
			{ "    " },
			{ " " },
			divider,
			{ " " },
			{ align("Palette", PALETTE_NAME_WIDTH), "ChromaSelectorTitle" },
			{ " " },
			divider,
			{ " " },
			{ align("Hex", HEX_WIDTH), "ChromaSelectorTitle" },
			{ " " },
			divider,
		}
	end
	local parsed = color.parse(item.hex)
	local hex = parsed and color.to_hex(parsed, parsed.a < 1) or item.hex
	return {
		{ "  " },
		{ "██", hl_mod.swatch_hl(hex) },
		{ " " },
		divider,
		{ " " },
		{
			align(truncate(item.palette, PALETTE_NAME_WIDTH), PALETTE_NAME_WIDTH),
			item.scope == "recent" and "ChromaAccent" or "ChromaTitle",
		},
		{ " " },
		divider,
		{ " " },
		{ align(hex, HEX_WIDTH), "ChromaValue" },
		{ " " },
		divider,
	}
end

---Replace the content and highlights of a pane buffer.
---@param buf number
---@param lines string[]
---@param hls table[]
---@param modifiable boolean
local function set_pane(buf, lines, hls, modifiable)
	vim.bo[buf].modifiable = true
	vim.api.nvim_buf_clear_namespace(buf, palette_ns, 0, -1)
	-- Keep the redraw out of the undo history, so `u` only undoes label edits.
	local undolevels = vim.bo[buf].undolevels
	vim.bo[buf].undolevels = -1
	vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
	vim.bo[buf].undolevels = undolevels
	for _, h in ipairs(hls) do
		vim.api.nvim_buf_set_extmark(buf, palette_ns, h[1], h[2], { end_col = h[3], hl_group = h[4] })
	end
	vim.bo[buf].modifiable = modifiable
end

-- ── Footer ───────────────────────────────────────────────────────────────────

local function palette_footer()
	return {
		{ " ", "ChromaFooter" },
		{ " tab ", "ChromaFooterKey" },
		{ " switch pane ", "ChromaFooterDesc" },
		{ " enter ", "ChromaFooterKey" },
		{ " use ", "ChromaFooterDesc" },
		{ " y ", "ChromaFooterKey" },
		{ " copy ", "ChromaFooterDesc" },
		{ " :w ", "ChromaFooterKey" },
		{ " save labels ", "ChromaFooterDesc" },
		{ " ? ", "ChromaFooterKey" },
		{ " help ", "ChromaFooterDesc" },
		{ " q ", "ChromaFooterKey" },
		{ " close ", "ChromaFooterDesc" },
		{ " ", "ChromaFooter" },
	}
end

-- ── Palette object ───────────────────────────────────────────────────────────

---@class ChromaPalette
---@field opts { state?: ChromaState, recents_only?: boolean }
---@field win ChromaWindow Outer container (not focusable).
---@field left ChromaWindowChild Swatch / palette / hex pane (read-only).
---@field right ChromaWindowChild Label pane (editable, saved with `:w`).
---@field items table[] Items of the last render, in row order.
---@field closed boolean
local Palette = {}
Palette.__index = Palette

---@param win number?
---@return boolean
local function win_valid(win) return win ~= nil and vim.api.nvim_win_is_valid(win) end

---Whether both panes are still open.
---@return boolean
function Palette:valid()
	return not self.closed
		and self.left ~= nil
		and self.right ~= nil
		and win_valid(self.left.win)
		and win_valid(self.right.win)
end

function Palette:close() self.win:close() end

---Line number of the cursor in the color pane.
---@return number
function Palette:cursor_lnum() return vim.api.nvim_win_get_cursor(self.left.win)[1] end

---Return the item under the cursor of the focused pane.
---@return table?
function Palette:current_item()
	local pane = vim.api.nvim_get_current_win() == self.right.win and self.right or self.left
	if not win_valid(pane.win) then
		return nil
	end
	return self.items[vim.api.nvim_win_get_cursor(pane.win)[1] - HEADER_ROWS]
end

---Like `current_item()`, but warn when the cursor is not on a color row.
---@return table?
function Palette:require_item()
	local item = self:current_item()
	if not item then
		notify("Move the cursor to a color row", "warn")
	end
	return item
end

---Size the container to the items and the editor, and place both panes.
function Palette:layout()
	if not self:valid() then
		return
	end
	local label_width = MIN_LABEL_WIDTH
	for _, item in ipairs(self.items) do
		label_width = math.max(label_width, vim.api.nvim_strwidth(item.label or "") + 2)
	end
	-- Keep the container inside the editor: border (2) plus a margin (2).
	label_width = math.max(1, math.min(label_width, vim.o.columns - 4 - LEFT_WIDTH))
	self.win.opts.width = LEFT_WIDTH + label_width
	self.win.opts.height = math.min(MAX_HEIGHT, math.max(MIN_HEIGHT, #self.items + HEADER_ROWS + 1))
	self.win:update()
	if not self.win:win_valid() then
		return
	end
	local width = vim.api.nvim_win_get_width(self.win.win)
	local height = vim.api.nvim_win_get_height(self.win.win)
	local left_width = math.max(1, math.min(LEFT_WIDTH, width - MIN_VISIBLE_LABEL_WIDTH))
	self.win:place_child(self.left, { row = 0, col = 0, width = left_width, height = height })
	self.win:place_child(self.right, { row = 0, col = left_width, width = width - left_width, height = height })
end

---Draw the items into both panes.
---@param focus? number|table Line number to keep, or an item to put the cursor on.
function Palette:render(focus)
	if not self:valid() then
		return
	end
	self.items = palette_items(self.opts.recents_only)
	if #self.items == 0 then
		notify("No saved colors yet", "warn")
		self:close()
		return
	end

	local left_hls, right_hls = {}, {}
	local left_lines = { left_line(left_cells(), 0, left_hls), "" }
	local right_lines = { " Label", "" }
	right_hls[1] = { 0, 1, #right_lines[1], "ChromaSelectorTitle" }
	local focus_lnum = type(focus) == "number" and focus or nil

	for index, item in ipairs(self.items) do
		local row = HEADER_ROWS + index - 1
		left_lines[row + 1] = left_line(left_cells(item), row, left_hls)
		right_lines[row + 1] = " " .. (item.label or "")
		if item.label and item.label ~= "" then
			right_hls[#right_hls + 1] = { row, 1, 1 + #item.label, "ChromaMuted" }
		end
		local is_focus = type(focus) == "table"
			and item.key == focus.key
			and item.scope == focus.scope
			and item.palette == focus.palette
		if is_focus then
			focus_lnum = focus_lnum or row + 1
		end
	end

	set_pane(self.left.buf, left_lines, left_hls, false)
	set_pane(self.right.buf, right_lines, right_hls, true)
	vim.bo[self.right.buf].modified = false

	self:layout()
	local lnum = math.min(math.max(focus_lnum or FIRST_ROW, FIRST_ROW), #left_lines)
	pcall(vim.api.nvim_win_set_cursor, self.left.win, { lnum, 0 })
	pcall(vim.api.nvim_win_set_cursor, self.right.win, { lnum, 1 })
end

-- ── Palette actions ──────────────────────────────────────────────────────────

---Load the selected color into the picker (or open a picker with it).
function Palette:use()
	local item = self:require_item()
	if not item or self:refuse_unsaved_labels() then
		return
	end
	-- A palette opened by command while a picker is open has no state of its own.
	local state = self.opts.state
	if not (state and state:is_open()) then
		state = require("chroma.state").current()
	end
	-- Closing gives focus back to the window that opened the palette, so a new
	-- picker uses that window as its source.
	self:close()
	if state and state:is_open() then
		state.win:focus()
		-- No format: the hex value is how the palette stores colors, so the
		-- picker keeps the format that the user chose.
		state:set_color(item.hex)
	else
		require("chroma").open({ value = item.hex })
	end
end

---Whether the label pane has edits that `:w` has not saved yet.
---@return boolean
function Palette:has_unsaved_labels()
	return vim.api.nvim_buf_is_valid(self.right.buf) and vim.bo[self.right.buf].modified
end

---Warn and return true when an action would drop unsaved label edits.
---
---Only the keymaps can refuse.  A window close still closes the palette:
---`:q!` in the label pane, and `:q`, `:close` or `<C-w>c` in the color pane,
---which has no changes of its own.  `on_close` then warns that the edits are
---gone.
---@return boolean
function Palette:refuse_unsaved_labels()
	if not self:has_unsaved_labels() then
		return false
	end
	notify("Unsaved label edits: save them with :w, or discard them with :q!", "warn")
	return true
end

---Close the palette unless that would drop unsaved label edits.
function Palette:close_if_saved()
	if not self:refuse_unsaved_labels() then
		self:close()
	end
end

function Palette:copy()
	local item = self:require_item()
	if not item then
		return
	end
	util.copy_to_clipboard(item.hex)
	store.add_recent(item.hex)
	notify("Copied " .. item.hex)
	-- Copying moves the color to the top of the recents: draw the list again
	-- and keep the cursor on the copied color.  With unsaved label edits the
	-- list stays as it is; store actions match colors by value, so its rows
	-- still act on the right colors.
	if not self:has_unsaved_labels() then
		self:render(item)
	end
end

function Palette:delete()
	local item = self:require_item()
	if not item or self:refuse_unsaved_labels() then
		return
	end
	local lnum = self:cursor_lnum()
	local removed, saved = store.remove(item)
	if removed then
		util.notify_saved("Removed " .. item.hex, saved)
		self:render(lnum)
	end
end

function Palette:move()
	local item = self:require_item()
	if not item or self:refuse_unsaved_labels() then
		return
	end
	local lnum = self:cursor_lnum()
	input.prompt({
		prompt = "Move to palette",
		default = item.scope == "recent" and "Custom" or item.palette,
	}, function(name)
		if not name or vim.trim(name) == "" then
			return
		end
		local moved, saved = store.move_to_palette(item, name)
		if moved then
			util.notify_saved(("Moved %s to %s"):format(item.hex, vim.trim(name)), saved)
			self:render(lnum)
		end
	end)
end

---Save labels edited directly in the label pane (`:w`).
---
---Each label row belongs to the color on the same row of the color pane, as
---the panes show it.  The line count must still match, so a deleted or added
---line cannot shift labels onto other colors.
function Palette:save_labels()
	if not self:valid() then
		return
	end
	local lines = vim.api.nvim_buf_get_lines(self.right.buf, 0, -1, false)
	if #lines ~= #self.items + HEADER_ROWS then
		notify("Cannot save: line count mismatch. Please reload or undo edits.", "error")
		return
	end

	local changes = {}
	for index, item in ipairs(self.items) do
		local label = vim.trim(lines[HEADER_ROWS + index])
		if label ~= (item.label or "") then
			changes[#changes + 1] = { item = item, label = label }
		end
	end

	local renamed, saved = store.rename_many(changes)
	if renamed > 0 then
		util.notify_saved(
			("Saved %d palette labels"):format(renamed),
			saved,
			("Changed %d palette labels"):format(renamed)
		)
	else
		notify("No palette label changes")
	end
	self:render(self:cursor_lnum())
end

---Keep the panes off the header rows, on the same row and at the same scroll
---position, following the pane that moved.
---@param source? number Pane window that moved or scrolled; defaults to the current window.
function Palette:sync_panes(source)
	if not self:valid() then
		return
	end
	source = source or vim.api.nvim_get_current_win()
	local from, to
	if source == self.left.win then
		from, to = self.left, self.right
	elseif source == self.right.win then
		from, to = self.right, self.left
	else
		return
	end

	-- Label rows start with a spacer; column 1 is the first editable label column.
	local function column(pane, col) return pane == self.right and math.max(1, col) or 0 end
	local row, col = unpack(vim.api.nvim_win_get_cursor(from.win))
	if row < FIRST_ROW then
		row = FIRST_ROW
		pcall(vim.api.nvim_win_set_cursor, from.win, { row, column(from, col) })
	end
	local to_cursor = vim.api.nvim_win_get_cursor(to.win)
	if to_cursor[1] ~= row then
		pcall(vim.api.nvim_win_set_cursor, to.win, { row, column(to, to_cursor[2]) })
	end
	local topline = vim.api.nvim_win_call(from.win, vim.fn.winsaveview).topline
	vim.api.nvim_win_call(to.win, function()
		if vim.fn.winsaveview().topline ~= topline then
			vim.fn.winrestview({ topline = topline })
		end
	end)
end

---@param pane ChromaWindowChild
function Palette:focus(pane)
	if win_valid(pane.win) then
		vim.api.nvim_set_current_win(pane.win)
	end
end

function Palette:edit_label()
	if win_valid(self.right.win) then
		self:focus(self.right)
		vim.cmd("startinsert!")
	end
end

-- ── Keymaps ──────────────────────────────────────────────────────────────────

---Keys of the color pane.
---@return ChromaWindowKey[]
function Palette:color_keys()
	local function edit() self:edit_label() end
	return {
		{ "<cr>", function() self:use() end, desc = "Use color" },
		{ "y", function() self:copy() end, desc = "Copy hex" },
		{ "dd", function() self:delete() end, desc = "Delete color" },
		{ "D", function() self:delete() end, desc = "Delete color" },
		{ "p", function() self:move() end, desc = "Move to palette" },
		{ "m", function() self:move() end, desc = "Move to palette" },
		{ "i", edit, desc = "Edit label" },
		{ "a", edit, desc = "Edit label" },
		{ "A", edit, desc = "Edit label" },
		{ "r", edit, desc = "Edit label" },
		{ "e", edit, desc = "Edit label" },
		{ "<tab>", function() self:focus(self.right) end, desc = "Switch pane" },
		{ "?", function() self.win:toggle_help() end, desc = "Help" },
		{ "q", function() self:close_if_saved() end, desc = "Close" },
		{ "<esc>", function() self:close_if_saved() end, desc = "Close" },
	}
end

---Edit the label of the row above.  On the first label row there is no row
---above: `kA` would move into the header spacer, and keys typed fast after it
---would land there before the cursor guard runs.
function Palette:edit_previous_label()
	local row = vim.api.nvim_win_get_cursor(self.right.win)[1]
	if row > FIRST_ROW then
		pcall(vim.api.nvim_win_set_cursor, self.right.win, { row - 1, 0 })
		vim.cmd("startinsert!")
	end
end

---Keys of the label pane.  Vim editing keys stay available for the labels;
---the remaps below keep one line per color.
---@return ChromaWindowKey[]
function Palette:label_keys()
	return {
		{ "<cr>", function() self:use() end, desc = "Use color" },
		{ "<tab>", function() self:focus(self.left) end, desc = "Switch pane" },
		{ "?", function() self.win:toggle_help() end, desc = "Help" },
		{ "q", function() self:close_if_saved() end, desc = "Close" },
		{ "<esc>", function() self:close_if_saved() end, desc = "Close" },
		{ "<cr>", "<esc>jA", mode = "i", desc = "Edit next label" },
		{ "o", "jA", desc = "Edit next label" },
		{ "O", function() self:edit_previous_label() end, desc = "Edit previous label" },
		{ "dd", "0lD", desc = "Clear label" },
	}
end

---Entries of the help popup: the color pane keys plus the label pane keys.
---@return ChromaWindowKey[]
function Palette:help_keys()
	local help = self:color_keys()
	vim.list_extend(help, {
		{ "o <cr>", desc = "Labels: edit next label" },
		{ "O", desc = "Labels: edit previous label" },
		{ "dd", desc = "Labels: clear label" },
		{ ":w", desc = "Labels: save edited labels" },
	})
	return help
end

---Register the autocmds of both panes in the container's augroup.
function Palette:watch()
	local group = self.win.augroup
	vim.api.nvim_create_autocmd("BufWriteCmd", {
		group = group,
		buffer = self.right.buf,
		callback = function() self:save_labels() end,
	})
	vim.api.nvim_create_autocmd("CursorMoved", {
		group = group,
		buffer = self.left.buf,
		callback = function() self:sync_panes() end,
	})
	vim.api.nvim_create_autocmd({ "CursorMoved", "CursorMovedI" }, {
		group = group,
		buffer = self.right.buf,
		callback = function() self:sync_panes() end,
	})
	-- Scrolling without a cursor motion (<C-e>, the mouse wheel).
	vim.api.nvim_create_autocmd("WinScrolled", {
		group = group,
		pattern = { tostring(self.left.win), tostring(self.right.win) },
		callback = function(args) self:sync_panes(tonumber(args.match)) end,
	})
end

-- ── Public API ───────────────────────────────────────────────────────────────

---Open the palette/recent-color manager.
---@param opts? { state?: ChromaState, recents_only?: boolean }
---@return ChromaPalette?
function M.open(opts)
	opts = opts or {}
	hl_mod.ensure()
	if #palette_items(opts.recents_only) == 0 then
		notify("No saved colors yet", "warn")
		return nil
	end

	local self = setmetatable({ opts = opts, items = {}, closed = false }, Palette)
	local kind = opts.recents_only and "recents" or "palettes"

	-- The container is not focusable: it only frames the two panes.  Closing it
	-- (or either pane) closes all three and gives focus back to the window that
	-- opened the palette.
	self.win = window.new({
		show = false,
		ft = "chroma_palette_outer",
		title = "󰏘  " .. (opts.recents_only and "Recent Colors" or "Color Palettes"),
		footer = palette_footer(),
		backdrop = false,
		focusable = false,
		zindex = 80,
		hl_ns = hl_mod.ns,
		width = LEFT_WIDTH + MIN_LABEL_WIDTH,
		height = MIN_HEIGHT,
		bo = { modifiable = false },
		on_resize = function() self:layout() end,
		on_close = function()
			self.closed = true
			-- The keymaps refuse to close with unsaved label edits, but a window
			-- close (`:q` in the color pane, `:q!`) cannot be stopped.
			if self.right and self:has_unsaved_labels() then
				notify("Unsaved label edits discarded", "warn")
			end
		end,
	})
	self.win:show()

	self.left = self.win:open_child({
		row = 0,
		col = 0,
		width = LEFT_WIDTH,
		height = MIN_HEIGHT,
		enter = true,
		name = ("chroma://palette/%s-%d"):format(kind, self.win.id),
		bo = { filetype = "chroma_palette", modifiable = false, undolevels = -1 },
		wo = PANE_OPTIONS,
	})
	self.right = self.win:open_child({
		row = 0,
		col = LEFT_WIDTH,
		width = MIN_LABEL_WIDTH,
		height = MIN_HEIGHT,
		name = ("chroma://palette-labels/%s-%d"):format(kind, self.win.id),
		bo = { buftype = "acwrite", filetype = "chroma_palette_labels", modifiable = true },
		wo = PANE_OPTIONS,
	})
	self.win.opts.help = self:help_keys()

	self:render()
	self.win:map_keys(self.left.buf, self:color_keys())
	self.win:map_keys(self.right.buf, self:label_keys())
	self:watch()
	return self
end

return M
