---Small floating-window abstraction used by Chroma.
---
---The project used to rely on a general-purpose UI library for floating
---windows.  Chroma only needs a narrow subset of that API, so this module keeps
---the implementation intentionally small: create a scratch buffer, open a
---centered floating window (optionally with borderless child panes), install
---buffer-local keymaps, and provide a compact keymap help popup.
---
---The window also owns the behaviour every Chroma popup needs: it follows
---editor resizes, closes its child panes with it, and gives focus back to the
---window that was current when it opened.  Without the explicit focus restore
---Neovim falls back to the first window of the tab page, which is often not
---the window the user came from.

local M = {}

---@class ChromaWindowKey
---@field [1] string Left-hand side of the mapping.
---@field [2]? string|fun(win: ChromaWindow) Right-hand side or callback. Help-only entries omit it.
---@field desc? string Human-readable description for `:map` and help popup.
---@field mode? string|string[] Mapping mode. Defaults to normal mode.

---@class ChromaWindowChild
---@field win number Pane window handle.
---@field buf number Pane buffer handle.

---@class ChromaWindow
---@field id number Monotonic id used for augroup/buffer names.
---@field opts table Resolved window options.
---@field keys ChromaWindowKey[] Normalized key specifications.
---@field buf? number Buffer handle owned by the window unless `opts.buf` is set.
---@field win? number Floating window handle.
---@field augroup? number Autocmd group used for lifecycle hooks.
---@field closed boolean Whether the close callback has already been emitted.
---@field children ChromaWindowChild[] Panes opened with `open_child()`.
---@field private closing boolean Re-entrancy guard for `close()`.
---@field private prev_win? number Window that was current when this window opened.
---@field private owns_buf boolean Whether this module should wipe `buf` on close.
---@field private backdrop_win? number Backdrop window handle.
---@field private backdrop_buf? number Backdrop buffer handle.
---@field private help_win? number Keymap help window handle.
---@field private help_buf? number Keymap help buffer handle.
local Window = {}
Window.__index = Window

local next_id = 0

---'sidescrolloff' of every Chroma window and pane.
---
---A global 'sidescrolloff' keeps that many columns free after the cursor, up
---to half the window width.  Chroma windows have a fixed layout, and the
---cursor often sits near the end of a line (the picker puts it on the active
---slider, the prompt after its text).  A large global value then scrolls the
---start of every line out of view, although the content fits the window.
---With 0 a window scrolls only when the cursor leaves it.
local SIDESCROLLOFF = 0

local function default_options()
	return {
		relative = "editor",
		border = "rounded",
		width = 90,
		height = 24,
		zindex = 70,
		enter = true,
		focusable = true,
		backdrop = 60,
		restore_focus = true,
		title_pos = "center",
		footer_pos = "center",
		text = { "" },
		keys = {},
		bo = {
			buftype = "nofile",
			bufhidden = "wipe",
			swapfile = false,
			undolevels = -1,
		},
		wo = {
			winhighlight = table.concat({
				"Normal:ChromaNormal",
				"NormalNC:ChromaNormal",
				"FloatBorder:ChromaBorder",
				"FloatTitle:ChromaTitle",
				"FloatFooter:ChromaFooter",
				"WinSeparator:ChromaBorder",
			}, ","),
			cursorline = false,
			wrap = false,
			sidescrolloff = SIDESCROLLOFF,
		},
	}
end

---Apply local buffer/window options without failing on version-specific keys.
---@param scope "buf"|"win"
---@param handle number
---@param options table?
local function apply_options(scope, handle, options)
	for name, value in pairs(options or {}) do
		local target = {}
		target[scope] = handle
		pcall(vim.api.nvim_set_option_value, name, value, target)
	end
end

---@param win number?
---@return boolean
local function win_valid(win) return win ~= nil and vim.api.nvim_win_is_valid(win) end

---@param buf number?
---@return boolean
local function buf_valid(buf) return buf ~= nil and vim.api.nvim_buf_is_valid(buf) end

---@param value any
---@param min_value number
---@param max_value number
---@return number
local function clamp(value, min_value, max_value) return math.max(min_value, math.min(max_value, value)) end

---Resolve an absolute or relative dimension.
---@param self ChromaWindow
---@param value number|fun(win: ChromaWindow):number|nil
---@param total number
---@param fallback number
---@return number
local function resolve_dimension(self, value, total, fallback)
	if type(value) == "function" then
		local ok, result = pcall(value, self)
		value = ok and result or fallback
	end
	value = tonumber(value) or fallback
	if value == 0 then
		return total
	end
	if value > 0 and value < 1 then
		return math.floor(total * value)
	end
	return math.floor(value)
end

---Resolve an absolute, relative, or centered position.
---@param self ChromaWindow
---@param value number|fun(win: ChromaWindow):number|nil
---@param total number
---@param size number
---@return number
local function resolve_position(self, value, total, size)
	if type(value) == "function" then
		local ok, result = pcall(value, self)
		value = ok and result or nil
	end
	if value == nil then
		return math.floor((total - size) / 2)
	end
	value = tonumber(value) or 0
	if value > 0 and value < 1 then
		return math.floor((total - size) * value)
	end
	return math.floor(value)
end

---@param text string|string[]|fun(): string|string[]|nil
---@return string[]
local function normalize_text(text)
	if type(text) == "function" then
		local ok, result = pcall(text)
		text = ok and result or ""
	end
	if type(text) == "string" then
		return vim.split(text, "\n", { plain = true })
	end
	if type(text) == "table" then
		return text
	end
	return { "" }
end

---Normalize one keymap declaration.
---@param lhs? string
---@param spec false|string|function|table
---@return ChromaWindowKey?
local function normalize_spec(lhs, spec)
	if type(spec) == "function" then
		return { lhs, spec }
	end
	if type(spec) == "string" then
		return { lhs, spec, desc = spec }
	end
	if type(spec) ~= "table" then
		return nil
	end
	local normalized = vim.deepcopy(spec)
	if lhs and normalized[1] and not normalized[2] then
		normalized[2] = normalized[1]
		normalized[1] = lhs
	else
		normalized[1] = normalized[1] or lhs
	end
	if normalized[1] and normalized[2] then
		return normalized
	end
	return nil
end

---Normalize user-friendly keymap declarations into a stable list.
---
---Supported forms:
---  * a list of `{ lhs, rhs, desc = "..." }` entries, kept in the given order
---    (the help popup shows them in that order);
---  * a map `{ q = function(win) ... end }`, `{ q = { fn, desc = "Close" } }` or
---    `{ q = { "<cmd>close<cr>", desc = "Close" } }`, sorted by left-hand side.
---@param keys table?
---@return ChromaWindowKey[]
local function normalize_keys(keys)
	local result = {}
	if vim.islist(keys or {}) then
		for _, spec in ipairs(keys or {}) do
			result[#result + 1] = normalize_spec(nil, spec)
		end
		return result
	end
	for lhs, spec in pairs(keys) do
		if spec ~= false then
			result[#result + 1] = normalize_spec(lhs, spec)
		end
	end
	table.sort(result, function(a, b) return tostring(a[1]) < tostring(b[1]) end)
	return result
end

---@param border any
---@return any
local function normalize_border(border)
	if border == true then
		return "rounded"
	end
	if border == false then
		return "none"
	end
	return border or "rounded"
end

---Build the `nvim_open_win` config for a centered floating window.
---@param self ChromaWindow
---@param reconfigure? boolean Leave out `style`, which would reset local window options.
---@return vim.api.keyset.win_config
local function window_config(self, reconfigure)
	local opts = self.opts
	local columns = math.max(1, vim.o.columns)
	local rows = math.max(1, vim.o.lines - vim.o.cmdheight)
	local width = resolve_dimension(self, opts.width, columns, 90)
	local height = resolve_dimension(self, opts.height, rows, 24)

	if opts.min_width then
		width = math.max(width, opts.min_width)
	end
	if opts.max_width then
		width = math.min(width, opts.max_width)
	end
	if opts.min_height then
		height = math.max(height, opts.min_height)
	end
	if opts.max_height then
		height = math.min(height, opts.max_height)
	end

	width = clamp(width, 1, math.max(1, columns - 2))
	height = clamp(height, 1, math.max(1, rows - 2))

	local config = {
		relative = opts.relative or "editor",
		row = clamp(resolve_position(self, opts.row, rows, height), 0, math.max(0, rows - height)),
		col = clamp(resolve_position(self, opts.col, columns, width), 0, math.max(0, columns - width)),
		width = width,
		height = height,
		border = normalize_border(opts.border),
		zindex = opts.zindex,
		focusable = opts.focusable ~= false,
	}
	if not reconfigure then
		config.style = "minimal"
	end
	if opts.title then
		config.title = opts.title
		config.title_pos = opts.title_pos or "center"
	end
	if opts.footer then
		config.footer = opts.footer
		config.footer_pos = opts.footer_pos or "center"
	end
	return config
end

---Geometry of the backdrop, which covers the editor above the command line.
---@return vim.api.keyset.win_config
local function backdrop_config()
	return {
		relative = "editor",
		row = 0,
		col = 0,
		width = math.max(1, vim.o.columns),
		height = math.max(1, vim.o.lines - vim.o.cmdheight),
	}
end

---Create or reuse the content buffer and seed it with the requested text.
---@param self ChromaWindow
local function ensure_buffer(self)
	if self.opts.buf and vim.api.nvim_buf_is_valid(self.opts.buf) then
		self.buf = self.opts.buf
		self.owns_buf = false
	else
		self.buf = vim.api.nvim_create_buf(false, true)
		self.owns_buf = true
	end

	vim.bo[self.buf].modifiable = true
	vim.api.nvim_buf_set_lines(self.buf, 0, -1, false, normalize_text(self.opts.text))
	apply_options("buf", self.buf, self.opts.bo)
	if self.opts.ft and vim.bo[self.buf].filetype == "" then
		pcall(vim.api.nvim_set_option_value, "filetype", self.opts.ft, { buf = self.buf })
	end
end

---Open the translucent editor backdrop shown behind modal Chroma windows.
---
---The `ChromaBackdrop` highlight group is defined by `chroma.highlights`.
---@param self ChromaWindow
local function open_backdrop(self)
	if self.opts.backdrop == false or win_valid(self.backdrop_win) then
		return
	end
	local buf = vim.api.nvim_create_buf(false, true)
	vim.bo[buf].bufhidden = "wipe"
	local config = vim.tbl_extend("force", backdrop_config(), {
		style = "minimal",
		focusable = false,
		zindex = math.max(1, (self.opts.zindex or 70) - 1),
	})
	local ok, win = pcall(vim.api.nvim_open_win, buf, false, config)
	if not ok then
		pcall(vim.api.nvim_buf_delete, buf, { force = true })
		return
	end
	self.backdrop_win, self.backdrop_buf = win, buf
	vim.wo[win].winblend = tonumber(self.opts.backdrop) or 60
	vim.wo[win].winhighlight = "Normal:ChromaBackdrop"
end

---@param text string
---@param width number
---@return string
local function fit_text(text, width)
	text = tostring(text or "")
	local display_width = vim.api.nvim_strwidth(text)
	if display_width > width then
		return vim.fn.strcharpart(text, 0, math.max(0, width - 1)) .. "…"
	end
	return text .. string.rep(" ", width - display_width)
end

---Build help popup rows from key specs.
---
---Keys that share a description are listed on one row (`h <left>  Left`), in
---the order of their first appearance.
---@param specs ChromaWindowKey[]
---@return string[]
local function help_lines(specs)
	local order, keys_by_desc = {}, {}
	for _, spec in ipairs(specs) do
		local desc = spec.desc
		if desc and desc ~= "" then
			if not keys_by_desc[desc] then
				keys_by_desc[desc] = {}
				order[#order + 1] = desc
			end
			table.insert(keys_by_desc[desc], spec[1])
		end
	end

	local rows, key_width = {}, 0
	for _, desc in ipairs(order) do
		local keys = table.concat(keys_by_desc[desc], " ")
		key_width = math.max(key_width, vim.api.nvim_strwidth(keys))
		rows[#rows + 1] = { keys, desc }
	end

	local lines = {}
	for _, row in ipairs(rows) do
		lines[#lines + 1] = " " .. fit_text(row[1], key_width) .. "  " .. row[2] .. " "
	end
	if #lines == 0 then
		lines[1] = " No keymaps "
	end
	return lines
end

function Window:buf_valid() return buf_valid(self.buf) end

function Window:win_valid() return win_valid(self.win) end

function Window:valid() return self:buf_valid() and self:win_valid() end

---Apply window options and the highlight mapping to `win`.
---
---With `opts.hl_ns` the window gets that highlight namespace.  A window
---namespace replaces 'winhighlight', so `winhighlight` is left out then: the
---namespace itself maps `Normal`, `FloatBorder`, and so on.
---@param win number
---@param wo? table Window options; defaults to `opts.wo`.
function Window:_apply_window_options(win, wo)
	wo = wo or self.opts.wo
	if self.opts.hl_ns then
		wo = vim.tbl_extend("force", {}, wo or {})
		wo.winhighlight = nil
	end
	apply_options("win", win, wo)
	if self.opts.hl_ns then
		pcall(vim.api.nvim_win_set_hl_ns, win, self.opts.hl_ns)
	end
end

function Window:_close_help()
	local win, buf = self.help_win, self.help_buf
	self.help_win, self.help_buf = nil, nil
	if win_valid(win) then
		pcall(vim.api.nvim_win_close, win, true)
	end
	if buf_valid(buf) then
		pcall(vim.api.nvim_buf_delete, buf, { force = true })
	end
end

function Window:_close_backdrop()
	local win, buf = self.backdrop_win, self.backdrop_buf
	self.backdrop_win, self.backdrop_buf = nil, nil
	if win_valid(win) then
		pcall(vim.api.nvim_win_close, win, true)
	end
	if buf_valid(buf) then
		pcall(vim.api.nvim_buf_delete, buf, { force = true })
	end
end

function Window:_close_children()
	local children = self.children
	self.children = {}
	for _, child in ipairs(children) do
		if win_valid(child.win) then
			pcall(vim.api.nvim_win_close, child.win, true)
		end
		if buf_valid(child.buf) then
			pcall(vim.api.nvim_buf_delete, child.buf, { force = true })
		end
	end
end

function Window:_delete_buffer(buf)
	buf = buf or self.buf
	if self.owns_buf and buf_valid(buf) then
		pcall(vim.api.nvim_buf_delete, buf, { force = true })
	end
end

function Window:_delete_augroup()
	if self.augroup then
		pcall(vim.api.nvim_del_augroup_by_id, self.augroup)
		self.augroup = nil
	end
end

function Window:_emit_close()
	if self.closed then
		return
	end
	self.closed = true
	self:_close_help()
	self:_close_backdrop()
	if self.opts.on_close then
		self.opts.on_close(self)
	end
end

---Whether the current window is this window or one of its panes.
---@return boolean
function Window:_has_focus()
	local current = vim.api.nvim_get_current_win()
	if current == self.win then
		return true
	end
	for _, child in ipairs(self.children) do
		if current == child.win then
			return true
		end
	end
	return false
end

---Give focus back to the window that was current when this window opened.
function Window:_restore_focus()
	local target = self.prev_win
	self.prev_win = nil
	if self.opts.restore_focus == false or not win_valid(target) then
		return
	end
	if vim.api.nvim_get_current_win() ~= target then
		pcall(vim.api.nvim_set_current_win, target)
	end
end

---Follow an editor resize: re-center, resize the backdrop, re-layout panes.
function Window:_on_resize()
	self:_close_help()
	self:update()
	if self.opts.on_resize then
		self.opts.on_resize(self)
	end
end

---Update the floating-window config, the backdrop and local window options.
---@return ChromaWindow
function Window:update()
	if self:win_valid() then
		pcall(vim.api.nvim_win_set_config, self.win, window_config(self, true))
		self:_apply_window_options(self.win)
	end
	if win_valid(self.backdrop_win) then
		pcall(vim.api.nvim_win_set_config, self.backdrop_win, backdrop_config())
	end
	return self
end

---Set or update the border title.
---@param title string|table
---@param pos? "center"|"left"|"right"
---@return ChromaWindow
function Window:set_title(title, pos)
	self.opts.title = title
	self.opts.title_pos = pos or self.opts.title_pos or "center"
	if self:win_valid() then
		pcall(vim.api.nvim_win_set_config, self.win, {
			title = title,
			title_pos = self.opts.title_pos,
		})
	end
	return self
end

---Move focus into this window.
function Window:focus()
	if self:win_valid() then
		pcall(vim.api.nvim_set_current_win, self.win)
	end
end

---Install key specs into `buf` as buffer-local mappings.
---
---Callbacks receive this window.  While the help popup is open, `q` and
---`<esc>` close the popup instead of running their mapping.
---@param buf number
---@param specs ChromaWindowKey[]
function Window:map_keys(buf, specs)
	if not buf_valid(buf) then
		return
	end
	for _, spec in ipairs(specs) do
		local lhs, rhs = spec[1], spec[2]
		if rhs then
			local callback = rhs
			if type(rhs) == "function" then
				local closes_help = lhs == "q" or lhs:lower() == "<esc>"
				callback = function()
					if closes_help and win_valid(self.help_win) then
						self:_close_help()
						return
					end
					return rhs(self)
				end
			end
			vim.keymap.set(spec.mode or "n", lhs, callback, {
				buffer = buf,
				nowait = true,
				silent = true,
				desc = spec.desc,
			})
		end
	end
end

---Install all normalized key mappings into the content buffer.
function Window:map() self:map_keys(self.buf, self.keys) end

---Toggle a small, non-focusable keymap help window for this Chroma window.
---
---The popup lists `opts.help` when set, otherwise the mappings registered
---through this module.  That keeps the feature deterministic and avoids
---coupling it to unrelated user keymaps.  The popup is sized to its content.
function Window:toggle_help()
	if win_valid(self.help_win) then
		self:_close_help()
		return
	end

	local lines = help_lines(self.opts.help or self.keys)
	local rows = math.max(1, vim.o.lines - vim.o.cmdheight)
	local width = 20
	for _, line in ipairs(lines) do
		width = math.max(width, vim.api.nvim_strwidth(line))
	end
	width = math.min(width, math.max(20, vim.o.columns - 4))
	local height = math.min(#lines, math.max(1, rows - 4))

	self.help_buf = vim.api.nvim_create_buf(false, true)
	vim.bo[self.help_buf].bufhidden = "wipe"
	vim.api.nvim_buf_set_lines(self.help_buf, 0, -1, false, lines)
	vim.bo[self.help_buf].modifiable = false
	self.help_win = vim.api.nvim_open_win(self.help_buf, false, {
		relative = "editor",
		row = math.max(0, math.floor((rows - height - 2) / 2)),
		col = math.max(0, math.floor((vim.o.columns - width - 2) / 2)),
		width = width,
		height = height,
		style = "minimal",
		border = "rounded",
		title = " Keymaps ",
		title_pos = "center",
		focusable = false,
		-- Above the child panes, which use the window z-index + 1.
		zindex = (self.opts.zindex or 70) + 10,
	})
	self:_apply_window_options(self.help_win, { winhighlight = self.opts.wo and self.opts.wo.winhighlight or "" })
end

---Open a borderless pane inside this window's content area.
---
---Panes close with this window, and closing a pane closes this window.
---@param opts { row: number, col: number, width: number, height: number, enter?: boolean, name?: string, bo?: table, wo?: table, zindex?: number }
---@return ChromaWindowChild
function Window:open_child(opts)
	local buf = vim.api.nvim_create_buf(false, true)
	if opts.name then
		pcall(vim.api.nvim_buf_set_name, buf, opts.name)
	end
	apply_options("buf", buf, vim.tbl_extend("force", { bufhidden = "wipe", swapfile = false }, opts.bo or {}))
	local win = vim.api.nvim_open_win(buf, opts.enter == true, {
		relative = "win",
		win = self.win,
		row = opts.row,
		col = opts.col,
		width = math.max(1, opts.width),
		height = math.max(1, opts.height),
		style = "minimal",
		border = "none",
		focusable = true,
		zindex = opts.zindex or (self.opts.zindex or 70) + 1,
	})
	local child = { win = win, buf = buf }
	self.children[#self.children + 1] = child
	self:_apply_window_options(win, vim.tbl_extend("force", { sidescrolloff = SIDESCROLLOFF }, opts.wo or {}))
	vim.api.nvim_create_autocmd("WinClosed", {
		group = self.augroup,
		pattern = tostring(win),
		callback = function() self:close() end,
	})
	return child
end

---Move or resize a pane opened with `open_child()`.
---@param child ChromaWindowChild
---@param geometry { row: number, col: number, width: number, height: number }
function Window:place_child(child, geometry)
	if not (self:win_valid() and win_valid(child.win)) then
		return
	end
	pcall(vim.api.nvim_win_set_config, child.win, {
		relative = "win",
		win = self.win,
		row = geometry.row,
		col = geometry.col,
		width = math.max(1, geometry.width),
		height = math.max(1, geometry.height),
	})
end

---Show the window, creating its buffer/window pair on first use.
---@return ChromaWindow
function Window:show()
	if self:valid() then
		return self:update()
	end

	self.prev_win = vim.api.nvim_get_current_win()
	self.augroup = vim.api.nvim_create_augroup("chroma_window_" .. self.id, { clear = true })
	ensure_buffer(self)
	open_backdrop(self)

	local enter = self.opts.focusable ~= false and self.opts.enter ~= false
	self.win = vim.api.nvim_open_win(self.buf, enter, window_config(self))
	self.closed = false
	self:_apply_window_options(self.win)

	if self.opts.on_buf then
		self.opts.on_buf(self)
	end
	if self.opts.on_win then
		self.opts.on_win(self)
	end
	self:map()

	vim.api.nvim_create_autocmd("WinClosed", {
		group = self.augroup,
		pattern = tostring(self.win),
		callback = function() self:close() end,
	})
	vim.api.nvim_create_autocmd("VimResized", {
		group = self.augroup,
		callback = function() self:_on_resize() end,
	})

	return self
end

---Close the floating window and its panes, wipe owned scratch buffers, and
---give focus back to the window that was current when it opened.
---
---Focus moves back only when this window or one of its panes had it, so a
---close started from another window does not take focus away from it.
---@return ChromaWindow
function Window:close()
	if self.closing then
		return self
	end
	self.closing = true
	local had_focus = self:_has_focus()
	local win, buf = self.win, self.buf
	self:_emit_close()
	self.win = nil
	self:_close_children()
	if win_valid(win) then
		pcall(vim.api.nvim_win_close, win, true)
	end
	self:_delete_buffer(buf)
	self:_delete_augroup()
	if had_focus then
		self:_restore_focus()
	end
	self.prev_win = nil
	self.closing = false
	return self
end

---Create a new Chroma window.
---@param opts? table
---@return ChromaWindow
function M.new(opts)
	next_id = next_id + 1
	local merged = vim.tbl_deep_extend("force", default_options(), opts or {})
	-- Key lists are ordered; keep the caller's list instead of a deep-merged copy.
	merged.keys = opts and opts.keys or {}
	merged.help = opts and opts.help or nil
	local self = setmetatable({
		id = next_id,
		opts = merged,
		keys = normalize_keys(merged.keys),
		children = {},
		closed = true,
		closing = false,
		owns_buf = false,
	}, Window)
	if merged.show ~= false then
		self:show()
	end
	return self
end

M.Window = Window

return M
