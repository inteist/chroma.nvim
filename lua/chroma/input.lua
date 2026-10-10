---Floating input prompt for Chroma.
---
---Chroma draws its own one-line prompt instead of calling `vim.ui.input`.
---The picker covers the editor with a backdrop (z-index 69) and the picker
---window (70), and the palette panes sit at 81.  Prompt plugins that open
---floats with Neovim's default z-index of 50 are drawn under all of them, so
---the user would type into an invisible prompt.  This prompt sits above every
---Chroma window and gives focus back to the window that opened it.

local hl_mod = require("chroma.highlights")
local window = require("chroma.window")

local M = {}

---z-index of the prompt, above the picker (70) and the palette (80-90).
M.ZINDEX = 100

---Prompt the user for a string value.
---
---`on_confirm` receives `nil` when the prompt is cancelled, matching
---`vim.ui.input` semantics.  `<cr>` confirms; `<esc>`, `<c-c>` and `q` (in
---normal mode) cancel.  The prompt closes before `on_confirm` runs, and
---focus is back on the window that opened it.
---@param opts { prompt?: string, default?: string }
---@param on_confirm fun(value?: string)
function M.prompt(opts, on_confirm)
	opts = opts or {}
	local default = opts.default or ""
	local done = false

	---@param win ChromaWindow
	---@param value? string
	---@param closing? boolean The prompt window is already closing.
	local function finish(win, value, closing)
		if done then
			return
		end
		done = true
		local inserting = vim.api.nvim_get_mode().mode:find("^i") ~= nil
		if inserting then
			vim.cmd("stopinsert")
		end
		if closing then
			-- The window is closed some other way (`:q`); this runs inside its
			-- close.  Run the callback once that close and the focus change are
			-- done.  The value is always nil here, so no queued key depends on it.
			vim.schedule(function() on_confirm(value) end)
			return
		end
		if not inserting then
			win:close()
			on_confirm(value)
			return
		end
		-- Insert mode ends after this mapping returns, and ending it moves the
		-- cursor one cell left in the current window.  InsertLeave comes after
		-- that move and before keys that are already queued (a macro, pasted
		-- input), so those keys reach the window that gets focus back.
		vim.api.nvim_create_autocmd("InsertLeave", {
			buffer = win.buf,
			once = true,
			callback = function()
				win:close()
				on_confirm(value)
			end,
		})
	end

	local function confirm(win) finish(win, vim.api.nvim_buf_get_lines(win.buf, 0, 1, false)[1] or "") end
	local function cancel(win) finish(win, nil) end

	window.new({
		width = math.max(40, vim.api.nvim_strwidth(default) + 4),
		height = 1,
		title = " " .. (opts.prompt or "Input") .. " ",
		text = { default },
		backdrop = false,
		zindex = M.ZINDEX,
		hl_ns = hl_mod.ns,
		ft = "chroma_input",
		bo = { modifiable = true, undolevels = 100 },
		keys = {
			{ "<cr>", confirm, mode = { "n", "i" }, desc = "Confirm" },
			{ "<esc>", cancel, mode = { "n", "i" }, desc = "Cancel" },
			{ "<c-c>", cancel, mode = { "n", "i" }, desc = "Cancel" },
			{ "q", cancel, desc = "Cancel" },
		},
		on_close = function(win) finish(win, nil, true) end,
		on_win = function(win)
			vim.api.nvim_win_set_cursor(win.win, { 1, #default })
			if vim.api.nvim_get_mode().mode:find("^i") then
				return -- Opened from Insert mode, which continues in the prompt.
			end
			-- Start Insert mode from the front of the typeahead, before any key
			-- that is already queued.  `:startinsert!` called here has no effect
			-- when this prompt opens from another prompt's InsertLeave (nested
			-- prompts).  The queued call checks the window, because the prompt
			-- can close before the call runs (for example from a script).
			local start = ("<Cmd>lua require('chroma.input')._start_insert(%d)<CR>"):format(win.win)
			vim.api.nvim_feedkeys(vim.keycode(start), "ni", false)
		end,
	})
end

---Start Insert mode at the end of the prompt line, if the prompt window
---`win` is still the current window.
---@param win number
function M._start_insert(win)
	if vim.api.nvim_get_current_win() == win then
		vim.cmd("startinsert!")
	end
end

return M
