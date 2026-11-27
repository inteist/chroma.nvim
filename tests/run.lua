local failures = {}
local tests = {}

local function test(name, fn) tests[#tests + 1] = { name = name, fn = fn } end

local function fail(message) error(message, 2) end

local function assert_true(value, message)
	if not value then
		fail(message or "expected value to be truthy")
	end
end

local function assert_false(value, message)
	if value then
		fail(message or "expected value to be falsey")
	end
end

local function assert_eq(expected, actual, message)
	if not vim.deep_equal(expected, actual) then
		fail(
			(message or "values differ")
				.. "\nexpected: "
				.. vim.inspect(expected)
				.. "\nactual:   "
				.. vim.inspect(actual)
		)
	end
end

local function assert_near(expected, actual, tolerance, message)
	tolerance = tolerance or 1e-9
	if math.abs(expected - actual) > tolerance then
		fail(
			(message or "values differ")
				.. "\nexpected: "
				.. vim.inspect(expected)
				.. "\nactual:   "
				.. vim.inspect(actual)
		)
	end
end

local function valid_win(win) return win ~= nil and vim.api.nvim_win_is_valid(win) end

local function valid_buf(buf) return buf ~= nil and vim.api.nvim_buf_is_valid(buf) end

-- ── Test helpers ─────────────────────────────────────────────────────────────

---Run keys as typed input.  `feedkeys(..., "x")` runs the typeahead until it
---is empty.  It does not fire `CursorMoved` (tests fire it when needed), and
---it ends Insert mode at the end unless `keep_insert` is set.
local function feed(keys, keep_insert) vim.api.nvim_feedkeys(vim.keycode(keys), keep_insert and "x!" or "x", false) end

---Let timers and scheduled callbacks run.
local function flush()
	vim.wait(40, function() return false end)
end

---Open a new buffer with `lines` and put the cursor on the first `needle`.
---@return number buf
local function edit_lines(lines, needle)
	vim.cmd("enew!")
	local buf = vim.api.nvim_get_current_buf()
	vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
	vim.bo[buf].modified = false
	for row, text in ipairs(needle and lines or {}) do
		local col = text:find(needle, 1, true)
		if col then
			vim.api.nvim_win_set_cursor(0, { row, col - 1 })
			break
		end
	end
	return buf
end

local function line_of(buf) return vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1] end

---Floating windows with the filetype of their buffer.
local function floats()
	local found = {}
	for _, win in ipairs(vim.api.nvim_list_wins()) do
		if vim.api.nvim_win_get_config(win).relative ~= "" then
			local buf = vim.api.nvim_win_get_buf(win)
			found[#found + 1] = { win = win, buf = buf, ft = vim.bo[buf].filetype }
		end
	end
	return found
end

local function find_float(ft)
	for _, float in ipairs(floats()) do
		if float.ft == ft then
			return float
		end
	end
	return nil
end

---Start a child Neovim and attach to it as a UI the way the TUI does: RGB
---colors and `ext_linegrid`, without `ext_hlstate` and without multigrid, so
---floats are drawn into the one screen grid.  The helper keeps the highlight
---id of every screen cell from the redraw events, so a test can read the color
---that a cell really shows.  (`nvim__inspect_cell` turns on `ext_hlstate`,
---which changes how Neovim stores highlight attributes.)
---@param width number
---@param height number
---@return { lua: fun(code: string, ...): any, settle: fun(), fg: fun(row: number, col: number): number?, close: fun() }
local function embedded_ui(width, height)
	local chunks, responses = {}, {}
	local grid, attrs, default_fg = {}, { [0] = {} }, nil
	local decode = vim.mpack.Unpacker()
	local proc = vim.system({ vim.v.progpath, "--embed", "-u", "tests/minimal_init.lua", "-i", "NONE", "-n" }, {
		stdin = true,
		stdout = function(_, data) chunks[#chunks + 1] = data end,
	})

	-- Redraw events that change which highlight id a cell has.
	local handlers = {
		grid_resize = function(_, w, h)
			grid = {}
			for row = 0, h - 1 do
				grid[row] = {}
				for col = 0, w - 1 do
					grid[row][col] = 0
				end
			end
		end,
		grid_clear = function()
			for _, cells in pairs(grid) do
				for col in pairs(cells) do
					cells[col] = 0
				end
			end
		end,
		grid_line = function(_, row, col, cells)
			local id = 0
			for _, cell in ipairs(cells) do
				id = cell[2] or id
				for _ = 1, cell[3] or 1 do
					grid[row][col] = id
					col = col + 1
				end
			end
		end,
		grid_scroll = function(_, top, bot, left, right, rows)
			local first, last, step = top, bot - rows - 1, 1
			if rows < 0 then
				first, last, step = bot - 1, top - rows, -1
			end
			for row = first, last, step do
				for col = left, right - 1 do
					grid[row][col] = grid[row + rows][col]
				end
			end
		end,
		hl_attr_define = function(id, rgb) attrs[id] = rgb end,
		default_colors_set = function(fg) default_fg = fg end,
	}

	---Decode the received data: apply redraw events, keep responses.
	local function pump()
		while #chunks > 0 do
			local data, pos = table.remove(chunks, 1), 1
			while data and pos <= #data do
				local msg
				msg, pos = decode(data, pos)
				if msg == nil then
					break
				elseif msg[1] == 2 and msg[2] == "redraw" then
					for _, event in ipairs(msg[3]) do
						local handler = handlers[event[1]]
						for index = 2, handler and #event or 0 do
							handler(unpack(event[index]))
						end
					end
				elseif msg[1] == 1 then
					responses[msg[2]] = msg
				end
			end
		end
	end

	local next_id = 0
	local function request(method, ...)
		next_id = next_id + 1
		local id = next_id
		proc:write(vim.mpack.encode({ 0, id, method, { ... } }))
		local done = vim.wait(10000, function()
			pump()
			return responses[id] ~= nil
		end, 5)
		assert_true(done, "the child Neovim did not answer " .. method)
		local response = responses[id]
		responses[id] = nil
		if response[3] ~= vim.NIL then
			fail(method .. " failed: " .. vim.inspect(response[3]))
		end
		return response[4]
	end

	request("nvim_ui_attach", width, height, { rgb = true, ext_linegrid = true })
	return {
		---Run Lua in the child; `...` is available to the code.
		lua = function(code, ...) return request("nvim_exec_lua", code, { ... }) end,
		---Wait until the child sends no data for 100 ms, so its redraws and
		---scheduled callbacks are done.
		settle = function()
			local quiet_since = vim.uv.hrtime()
			vim.wait(3000, function()
				if #chunks > 0 then
					pump()
					quiet_since = vim.uv.hrtime()
				end
				return vim.uv.hrtime() - quiet_since > 100e6
			end, 10)
		end,
		---Foreground color that the screen cell at 0-based `row`, `col` shows.
		fg = function(row, col)
			local id = grid[row] and grid[row][col]
			return id and (attrs[id] or {}).foreground or default_fg
		end,
		close = function() proc:kill(9) end,
	}
end

---Configure Chroma with the defaults and a fresh store file.
local function setup_chroma(opts)
	local chroma = require("chroma")
	chroma.setup(vim.tbl_deep_extend("force", {
		store = { path = vim.fn.tempname() },
		insert_on_confirm = true,
		live_preview = true,
		default_format = "hex",
	}, opts or {}))
	return chroma
end

---Collect `vim.notify` calls made while `fn` runs.
local function capture_notify(fn)
	local messages = {}
	local original = vim.notify
	vim.notify = function(msg, level) messages[#messages + 1] = { msg = msg, level = level } end
	local ok, err = pcall(fn)
	vim.notify = original
	if not ok then
		error(err, 0)
	end
	return messages
end

---Close every float, cancel an open picker, and leave one window with an empty
---buffer.  Test buffers are wiped, so modified ones cannot block `:qa`.
local function reset()
	pcall(vim.cmd, "stopinsert")
	local active = package.loaded["chroma.state"] and require("chroma.state").current()
	if active and not active.closed then
		pcall(active.cancel, active)
	end
	for _, float in ipairs(floats()) do
		pcall(vim.api.nvim_win_close, float.win, true)
	end
	flush()
	pcall(vim.cmd, "silent! only")
	pcall(vim.cmd, "silent! %bwipeout!")
end

-- ── Utility helpers ──────────────────────────────────────────────────────────

test("utility helpers use native Neovim APIs", function()
	local util = require("chroma.util")
	vim.api.nvim_set_hl(0, "ChromaTestHighlight", { fg = "#112233", bg = "#445566" })
	assert_eq("#112233", util.theme_color("ChromaTestHighlight", "fg", "#000000"))
	assert_eq("#445566", util.theme_color("ChromaTestHighlight", "bg", "#000000"))
	assert_eq("#abcdef", util.theme_color("ChromaMissingHighlight", "fg", "#abcdef"))

	local calls = {}
	local throttled = util.throttle(function(value) calls[#calls + 1] = value end, 20)
	throttled("first")
	throttled("second")
	throttled("third")
	vim.wait(100, function() return #calls >= 2 end)
	assert_eq("first", calls[1], "throttle should invoke the leading call immediately")
	assert_eq("third", calls[#calls], "throttle should replay the latest queued call")
	assert_true(#calls <= 2, "throttle should coalesce calls during the cooldown")
end)

-- ── Input prompt ─────────────────────────────────────────────────────────────

test("input prompt floats above the picker and gives focus back", function()
	local chroma = setup_chroma()
	local input = require("chroma.input")
	local state = chroma.open({ value = "#336699" })
	local picker_win = state.win.win
	local called, result = false, nil

	input.prompt({ prompt = "Color value", default = "#abcdef" }, function(value)
		called, result = true, value
	end)
	local prompt = find_float("chroma_input")
	assert_true(prompt ~= nil, "prompt window should open")
	assert_eq(prompt.win, vim.api.nvim_get_current_win(), "prompt should have focus")
	local prompt_z = vim.api.nvim_win_get_config(prompt.win).zindex
	assert_true(prompt_z > vim.api.nvim_win_get_config(picker_win).zindex, "prompt should be drawn above the picker")
	feed("<cr>")
	flush()
	assert_true(called, "<cr> should confirm")
	assert_eq("#abcdef", result)
	assert_eq(picker_win, vim.api.nvim_get_current_win(), "focus should return to the picker")
	assert_eq("n", vim.api.nvim_get_mode().mode, "the picker must not stay in Insert mode")

	called, result = false, "unset"
	input.prompt({ prompt = "Color value", default = "x" }, function(value)
		called, result = true, value
	end)
	feed("<esc>")
	flush()
	assert_true(called, "<esc> should cancel")
	assert_eq(nil, result, "cancel passes nil")
	assert_eq(picker_win, vim.api.nvim_get_current_win())

	-- A window close (`:q`) cancels too, and the callback runs after the close.
	local focus_in_callback
	called, result = false, "unset"
	input.prompt({ prompt = "Color value", default = "x" }, function(value)
		called, result, focus_in_callback = true, value, vim.api.nvim_get_current_win()
	end)
	vim.api.nvim_win_close(find_float("chroma_input").win, true)
	flush()
	assert_true(called, "closing the prompt window should cancel")
	assert_eq(nil, result)
	assert_eq(picker_win, focus_in_callback, "the callback runs after focus is back")
	-- The prompt closed before its queued Insert-mode start ran; that start must
	-- not act in the picker, where `c` would then be typed as text.
	state:select_channel("a")
	feed("c")
	assert_true(state.field_active, "`c` must still focus the color field")
	assert_eq("n", vim.api.nvim_get_mode().mode, "a closed prompt must not start Insert mode in the picker")
	state:cancel()
end)

test("input prompt shows its text from the first column with a large 'sidescrolloff'", function()
	local saved = vim.o.sidescrolloff
	vim.o.sidescrolloff = 36
	local ok, err = pcall(function()
		local default = "rgba(232, 200, 200, 1)"
		require("chroma.input").prompt({ prompt = "Color value", default = default }, function() end)
		-- Run the queued Insert-mode start, which puts the cursor after the
		-- text.  `feed` then ends Insert mode, and the view keeps the scroll
		-- that Insert mode caused.
		feed("")
		local prompt = find_float("chroma_input")
		assert_eq(prompt.win, vim.api.nvim_get_current_win(), "the prompt should have focus")
		assert_eq(0, vim.fn.winsaveview().leftcol, "the prompt text must not scroll left")
		feed("<esc>")
	end)
	vim.o.sidescrolloff = saved
	if not ok then
		error(err, 0)
	end
end)

test("picker and palette panes do not scroll left with a large 'sidescrolloff'", function()
	local saved = vim.o.sidescrolloff
	vim.o.sidescrolloff = 36
	local ok, err = pcall(function()
		local chroma = setup_chroma()
		-- The picker puts the cursor on the active slider, near the line end.
		local state = chroma.open({ value = "#ff0000" })
		feed("")
		assert_eq(0, vim.fn.winsaveview().leftcol, "the picker must not scroll left")
		state:cancel()

		local palette = chroma.palettes()
		for _, pane in ipairs({ palette.left, palette.right }) do
			assert_eq(0, vim.wo[pane.win].sidescrolloff, "palette panes must not keep columns after the cursor")
		end
		palette:close()
	end)
	vim.o.sidescrolloff = saved
	if not ok then
		error(err, 0)
	end
end)

test("keys typed after <cr> in the prompt reach the picker", function()
	local chroma = setup_chroma()
	local state = chroma.open({ value = "#336699", live_preview = false })
	-- One burst, like a macro or pasted input: `?` must run in the picker.
	feed("i<c-u>#00ff00<cr>?")
	assert_eq("#00ff00", require("chroma.color").to_hex(state.color))
	assert_true(valid_win(state.win.help_win), "? should open the picker help")
	assert_eq(state.win.win, vim.api.nvim_get_current_win())
	assert_eq("n", vim.api.nvim_get_mode().mode)
	state:cancel()
end)

test("save to palette asks for the name and the label, both in Insert mode", function()
	local chroma = setup_chroma()
	local state = chroma.open({ value = "#336699", live_preview = false })
	-- `<c-u>` only clears the default text when the prompt is in Insert mode.
	feed("a<c-u>Nested<cr><c-u>my label<cr>")
	local saved
	for _, item in ipairs(require("chroma.store").items()) do
		if item.palette == "Nested" then
			saved = { item.hex, item.label }
		end
	end
	assert_eq({ "#336699", "my label" }, saved)
	assert_eq(state.win.win, vim.api.nvim_get_current_win(), "focus should return to the picker")
	assert_eq("n", vim.api.nvim_get_mode().mode)
	state:cancel()
end)

test("typed and configured colors accept hex digits without #", function()
	local chroma = setup_chroma({ default_color = "7cd5ff" })
	local state = chroma.open()
	assert_eq("#7cd5ff", require("chroma.color").to_hex(state.color), "default_color without #")
	state:cancel()
	state = chroma.open({ value = "ff8800" })
	assert_eq("#ff8800", require("chroma.color").to_hex(state.color), ":ColorPicker ff8800")
	state:set_color("00ff00")
	assert_eq("#00ff00", require("chroma.color").to_hex(state.color), "set_color() with a string")
	state:cancel()
	local store = require("chroma.store")
	assert_true(store.add_recent("123456") ~= nil, "store.add_recent() with a string")
	assert_true(store.add_to_palette("Typed", "abcdef") ~= nil, "store.add_to_palette() with a string")
	local messages = capture_notify(function() setup_chroma({ default_color = "not a color" }) end)
	assert_eq(vim.log.levels.WARN, messages[1] and messages[1].level, "an invalid default_color is reported")
	state = chroma.open()
	assert_eq("#7cd5ff", require("chroma.color").to_hex(state.color), "and replaced with the built-in default")
	state:cancel()
	setup_chroma({ default_color = "#7cd5ff" })
end)

-- ── Color parsing & formatting ───────────────────────────────────────────────

test("color parser supports 0x-prefixed RGB and ARGB hex", function()
	local color = require("chroma.color")

	local rgb, rgb_fmt = color.parse("0xFF474A")
	assert_eq({ r = 255, g = 71, b = 74, a = 1 }, rgb)
	assert_eq("rgb0x", rgb_fmt)
	assert_eq("0xff474a", color.format(rgb, "rgb0x"))

	local argb, argb_fmt = color.parse("0xFF474A54")
	assert_eq({ r = 71, g = 74, b = 84, a = 1 }, argb)
	assert_eq("argb0x", argb_fmt)
	assert_eq("0xff474a54", color.format(argb, "argb0x"))

	local translucent = color.parse("0x80474A54")
	assert_eq(71, translucent.r)
	assert_eq(74, translucent.g)
	assert_eq(84, translucent.b)
	assert_near(128 / 255, translucent.a)
	assert_eq("0x80474a54", color.format(translucent, "argb0x"))

	local invalid = color.parse("0xFFF")
	assert_eq(nil, invalid, "0x shorthand should not be treated as a color")

	local matches = color.find_all("fg = 0xFF474A bg = 0xFF474A54")
	assert_eq(2, #matches)
	assert_eq("0xFF474A", matches[1].text)
	assert_eq("rgb0x", matches[1].format)
	assert_eq("0xFF474A54", matches[2].text)
	assert_eq("argb0x", matches[2].format)
end)

test("color formatter preserves zero alpha", function()
	local color = require("chroma.color")

	assert_eq("rgba(1, 2, 3, 0)", color.format({ r = 1, g = 2, b = 3, a = 0 }, "rgba"))
	assert_eq("0x00010203", color.format({ r = 1, g = 2, b = 3, a = 0 }, "argb0x"))
end)

test("color parser folds parenthesized rgb rgba and argb into regular formats", function()
	local color = require("chroma.color")

	local parsed_rgba, parsed_rgba_fmt = color.parse("(255, 255, 255, 0.8)")
	assert_eq({ r = 255, g = 255, b = 255, a = 0.8 }, parsed_rgba)
	assert_eq("rgba", parsed_rgba_fmt)
	assert_eq("rgba(255, 255, 255, 0.8)", color.format(parsed_rgba, parsed_rgba_fmt))

	local parsed_argb, parsed_argb_fmt = color.parse("(0.3, 255, 255, 255)")
	assert_eq({ r = 255, g = 255, b = 255, a = 0.3 }, parsed_argb)
	assert_eq("argb", parsed_argb_fmt)
	assert_eq("argb(0.3, 255, 255, 255)", color.format(parsed_argb, parsed_argb_fmt))

	local argb_call, argb_call_fmt = color.parse("argb(0.3, 255, 255, 255)")
	assert_eq({ r = 255, g = 255, b = 255, a = 0.3 }, argb_call)
	assert_eq("argb", argb_call_fmt)
	assert_eq("argb(0.3, 255, 255, 255)", color.format(argb_call, "argb"))

	local prefixed_rgb, prefixed_rgb_fmt = color.parse("Color(255, 255, 255)")
	assert_eq({ r = 255, g = 255, b = 255, a = 1 }, prefixed_rgb)
	assert_eq("rgb", prefixed_rgb_fmt)

	local prefixed_rgba, prefixed_rgba_fmt = color.parse("Color(255, 255, 255, 0.8)")
	assert_eq({ r = 255, g = 255, b = 255, a = 0.8 }, prefixed_rgba)
	assert_eq("rgba", prefixed_rgba_fmt)

	local prefixed_argb, prefixed_argb_fmt = color.parse("make_color(0.3, 255, 255, 255)")
	assert_eq({ r = 255, g = 255, b = 255, a = 0.3 }, prefixed_argb)
	assert_eq("argb", prefixed_argb_fmt)

	local edge_cases = {
		-- bare `1` / `0` as last channel -> RGBA ("unit" alpha, RGB is colour-like)
		{ input = "(217, 217, 217, 1)", expected_fmt = "rgba", expected_color = { r = 217, g = 217, b = 217, a = 1 } },
		{ input = "(217, 217, 217, 0)", expected_fmt = "rgba", expected_color = { r = 217, g = 217, b = 217, a = 0 } },
		-- bare `1` / `0` as first channel -> ARGB ("unit" alpha, RGB is colour-like)
		{ input = "(1, 217, 217, 217)", expected_fmt = "argb", expected_color = { r = 217, g = 217, b = 217, a = 1 } },
		{ input = "(0, 217, 217, 217)", expected_fmt = "argb", expected_color = { r = 217, g = 217, b = 217, a = 0 } },
	}
	for _, item in ipairs(edge_cases) do
		local parsed, parsed_fmt = color.parse(item.input)
		assert_eq(item.expected_color, parsed, item.input)
		assert_eq(item.expected_fmt, parsed_fmt, item.input)
	end

	local invalid = color.parse("(1, 2, 3, 4)")
	assert_eq(nil, invalid, "plain numeric tuples should not become ARGB solely because the first value is 1")
	local coordinate_like = color.parse("Point(1, 2, 3)")
	assert_eq(nil, coordinate_like, "generic prefixed triples should still look color-like before becoming RGB")

	local matches = color.find_all("fg = Color(255, 255, 255, 0.8) bg = make_color(0.3, 255, 255, 255)")
	assert_eq(2, #matches)
	assert_eq("Color(255, 255, 255, 0.8)", matches[1].text)
	assert_eq("rgba", matches[1].format)
	assert_eq("255, 255, 255, 0.8", matches[1].replace_text)
	assert_eq("args", matches[1].replace_mode)
	assert_eq("make_color(0.3, 255, 255, 255)", matches[2].text)
	assert_eq("argb", matches[2].format)
	assert_eq("0.3, 255, 255, 255", matches[2].replace_text)
	assert_eq("args", matches[2].replace_mode)

	local edge_matches = color.find_all("fg = Color(217, 217, 217, 1); bg = make_color(0, 217, 217, 217);")
	assert_eq(2, #edge_matches)
	assert_eq("Color(217, 217, 217, 1)", edge_matches[1].text)
	assert_eq("rgba", edge_matches[1].format)
	assert_eq("make_color(0, 217, 217, 217)", edge_matches[2].text)
	assert_eq("argb", edge_matches[2].format)

	local semicolon_matches = color.find_all("case: (217, 217, 217, 1);")
	assert_eq(1, #semicolon_matches)
	assert_eq("(217, 217, 217, 1)", semicolon_matches[1].text)
	assert_eq("rgba", semicolon_matches[1].format)
	assert_eq("args", semicolon_matches[1].replace_mode, "bare tuples keep their parentheses")
	assert_eq("217, 217, 217, 1", semicolon_matches[1].replace_text)

	-- Verify that find_all also discovers `argb()` function-call syntax.
	local argb_call_matches = color.find_all("color: argb(0.3, 255, 255, 255)")
	assert_eq(1, #argb_call_matches)
	assert_eq("argb(0.3, 255, 255, 255)", argb_call_matches[1].text)
	assert_eq("argb", argb_call_matches[1].format)

	-- Regression guard: the bare-tuple `%(` scanner must not absorb the inner
	-- `(...)` portion of function-call forms and return duplicate or prefixless
	-- matches. Only one match should be produced for each prefixed value.
	local rgba_matches = color.find_all("value = rgba(255, 255, 255, 0.8) other = Color(255, 255, 255, 0.8)")
	assert_eq(2, #rgba_matches)
	assert_eq("rgba(255, 255, 255, 0.8)", rgba_matches[1].text)
	assert_eq("rgba", rgba_matches[1].format)
	assert_eq("Color(255, 255, 255, 0.8)", rgba_matches[2].text)
	assert_eq("rgba", rgba_matches[2].format)
end)

test("color parser requires a hex prefix and rejects 0-1 float tuples", function()
	local color = require("chroma.color")

	assert_eq(nil, color.parse("add"), "a word made of hex letters is not a color")
	assert_eq(nil, color.parse("123"), "a plain number is not a color")
	assert_eq({ r = 170, g = 221, b = 221, a = 1 }, color.parse("#add"))
	assert_eq(nil, color.parse("Color(0.5, 0.5, 0.5, 1)"), "0-1 float channels are not bytes")
	assert_eq(nil, color.parse("vec3(0.5, 0.5, 0.5)"))
	assert_eq(nil, color.parse("Color(1, 1, 1, 0.5)"), "0/1 integer channels use the 0-1 scale")
	assert_eq(nil, color.parse("Vector3(1, 0, 0)"))

	local black, black_fmt = color.parse("(0, 0, 0, 0.5)")
	assert_eq({ r = 0, g = 0, b = 0, a = 0.5 }, black, "integer channels with a fractional alpha stay RGBA")
	assert_eq("rgba", black_fmt)

	assert_eq("#000000", color.contrast("#4fa5e8"), "black text has more contrast on a mid-tone blue")
	assert_eq("#ffffff", color.contrast("#1e3a5f"))
end)

test("color search matches whole tokens only", function()
	local color = require("chroma.color")
	local function texts(line)
		local result = {}
		for _, match in ipairs(color.find_all(line)) do
			result[#result + 1] = match.text
		end
		return result
	end

	assert_eq({}, texts("#feed-list { margin: 0 }"), "CSS id selector")
	assert_eq({}, texts("<p>it&#039;s</p>"), "HTML entity")
	assert_eq({}, texts("local is_red = colors.red or red_button"), "identifiers")
	assert_eq({}, texts("--color-red: 1; #red { } $red @red"), "selectors and variables")
	assert_eq({}, texts("see page.html#abc"), "URL fragment")
	assert_eq({ "#FFF", "red", "#ff0000" }, texts('a { color:#FFF; border: red; } x = "#ff0000"'))
end)

test("color search finds colors nested in other calls with their prefix", function()
	local color = require("chroma.color")
	local matches = color.find_all("background: linear-gradient(rgb(255, 0, 0), rgba(0, 0, 255, 0.5));")
	assert_eq(2, #matches)
	assert_eq("rgb(255, 0, 0)", matches[1].text)
	assert_eq("rgba(0, 0, 255, 0.5)", matches[2].text)
	assert_eq(nil, matches[2].replace_mode, "built-in color functions are replaced with their prefix")
end)

-- ── Replacement in the source buffer ─────────────────────────────────────────

test("prefixed tuple replacement preserves the original prefix", function()
	local state_mod = require("chroma.state")
	local buf = edit_lines({ "fg = Color(255, 255, 255, 0.8)" }, "Color")

	local target = state_mod.locate_cursor_target()
	assert_eq("255, 255, 255, 0.8", target.original_text)
	assert_eq("args", target.replace_mode)

	-- Open a picker state on the target, change the color, confirm, and check
	-- that only the inner arguments were replaced in the buffer.
	local picker = state_mod.State.new({ target = target, live_preview = false })
	picker.color = { r = 1, g = 2, b = 3, a = 0.5 }
	picker.format = "rgba"
	picker:confirm()

	assert_eq("fg = Color(1, 2, 3, 0.5)", line_of(buf))
end)

test("bare tuples keep their parentheses when replaced", function()
	local chroma = setup_chroma()
	local buf = edit_lines({ "x = (217, 217, 217, 1)" }, "217")
	local state = chroma.open_under_cursor()
	assert_eq("args", state.target.replace_mode)
	state:set_color("#ff0000")
	assert_eq("x = (255, 0, 0, 1)", line_of(buf))
	state:confirm()
	assert_eq("x = (255, 0, 0, 1)", line_of(buf))

	-- A bare 3-tuple is not a color, so a bare tuple keeps its 4 values.
	buf = edit_lines({ "local c = (217, 217, 217, 0.5)" }, "217")
	state = chroma.open_under_cursor()
	assert_eq({ "rgba" }, state:formats())
	state:set_color("#ff000080")
	capture_notify(function() state:cycle_format(-1) end)
	state:confirm()
	assert_eq("local c = (255, 0, 0, 0.5)", line_of(buf))
	vim.api.nvim_win_set_cursor(0, { 1, 11 })
	assert_true(require("chroma.state").locate_cursor_target() ~= nil, "the tuple must stay detectable")
end)

test("wrapper targets only switch between formats with the same argument order", function()
	local chroma = setup_chroma()
	local buf = edit_lines({ "fg = Color(255, 128, 0, 1)" }, "Color")
	local state = chroma.open_under_cursor()
	assert_eq({ "rgb", "rgba" }, state:formats())
	state:set_color("#ff0000")
	for _ = 1, 4 do
		state:cycle_format(-1)
		flush()
		local text = line_of(buf)
		assert_true(text:match("^fg = Color%(%d+, %d+, %d+[%d., ]*%)$") ~= nil, "unexpected wrapper text: " .. text)
	end
	state:set_color("#00ff00", "hex")
	flush()
	assert_true(state.format == "rgb" or state.format == "rgba", "an incompatible format must be ignored")
	assert_eq(nil, line_of(buf):find("#", 1, true), "hex must not be written into the wrapper")
	state:cancel()

	edit_lines({ "c = make_color(0.3, 255, 255, 255)" }, "make_color")
	state = chroma.open_under_cursor()
	assert_eq({ "argb" }, state:formats())
	state:cycle_format(1)
	assert_eq("argb", state.format)
	state:cancel()
end)

-- ── Live preview and cancel ──────────────────────────────────────────────────

test("opening and cancelling leaves the source text untouched", function()
	local chroma = setup_chroma()
	for _, case in ipairs({
		{ "color: #FFF;", "#FFF" },
		{ "color: red;", "red" },
		{ "color: hsl(200, 33%, 47%);", "hsl" },
	}) do
		local buf = edit_lines({ case[1] }, case[2])
		local state = chroma.open_under_cursor()
		assert_true(state ~= nil, "picker should open on " .. case[1])
		assert_eq(case[1], line_of(buf), "opening must not rewrite the text")
		state:cancel()
		assert_eq(case[1], line_of(buf), "cancel must keep the text")
		assert_false(vim.bo[buf].modified, "the buffer must stay unmodified: " .. case[1])
	end
end)

test("cancel after live changes restores the text and the modified flag", function()
	local chroma = setup_chroma()
	local buf = edit_lines({ "bg = #336699;" }, "#336699")
	local state = chroma.open_under_cursor()
	state:set_color("#ff0000")
	assert_eq("bg = #ff0000;", line_of(buf), "live preview should write the new color")
	assert_true(vim.bo[buf].modified)
	state:cancel()
	assert_eq("bg = #336699;", line_of(buf))
	assert_false(vim.bo[buf].modified, "only the picker changed the buffer, so it is unmodified again")
end)

test("live preview follows the target when text before it changes", function()
	local chroma = setup_chroma()
	local buf = edit_lines({ "a: #336699; b: 1" }, "#336699")
	local state = chroma.open_under_cursor()
	vim.api.nvim_buf_set_text(buf, 0, 0, 0, 0, { "xx" })
	state:set_color("#ff0000")
	assert_eq("xxa: #ff0000; b: 1", line_of(buf))
	state:cancel()
	assert_eq("xxa: #336699; b: 1", line_of(buf))
	assert_true(vim.bo[buf].modified, "an edit that the picker did not make keeps the buffer modified")
end)

test("a deleted target is never written into other text", function()
	local chroma = setup_chroma()
	local buf = edit_lines({ "bg = #336699;", "other line", "third" }, "#336699")
	local state = chroma.open_under_cursor()
	vim.api.nvim_buf_set_lines(buf, 0, 1, false, {})
	state:set_color("#ff0000")
	state:cancel()
	assert_eq({ "other line", "third" }, vim.api.nvim_buf_get_lines(buf, 0, -1, false), "cancel after a line delete")

	buf = edit_lines({ "a: #336699; b: 1" }, "#336699")
	state = chroma.open_under_cursor()
	vim.api.nvim_buf_set_text(buf, 0, 3, 0, 10, { "" })
	local messages = capture_notify(function() state:confirm() end)
	assert_eq("a: ; b: 1", line_of(buf), "confirm after the color text was deleted")
	assert_eq(vim.log.levels.WARN, messages[#messages].level, "the user should learn that nothing was written")
end)

test("confirm inserts at the cursor position, which follows edits", function()
	local chroma = setup_chroma()
	local buf = edit_lines({ "first line", "second" }, "line")
	local state = chroma.open({ value = "#123456" })
	vim.api.nvim_buf_set_text(buf, 0, 0, 0, 0, { "xx" })
	state:confirm()
	assert_eq("xxfirst #123456line", line_of(buf))

	buf = edit_lines({ "first line", "second" }, "line")
	state = chroma.open({ value = "#123456" })
	vim.api.nvim_buf_set_lines(buf, 0, 1, false, {})
	state:confirm()
	assert_eq({ "second" }, vim.api.nvim_buf_get_lines(buf, 0, -1, false), "no insert into another line")
end)

-- ── Picker state ─────────────────────────────────────────────────────────────

test("hue steps keep saturation and lightness", function()
	local chroma = setup_chroma()
	local color = require("chroma.color")
	local state = chroma.open({ value = "#7a5c3d", live_preview = false, insert_on_confirm = false })
	local before = color.to_hsl(state.color)
	state:select_channel("h")
	state:adjust(1)
	state:adjust(-1)
	local after = color.to_hsl(state.color)
	assert_near(before.s, after.s, 1, "saturation")
	assert_near(before.l, after.l, 1, "lightness")
	state:cancel()
end)

test("saturation steps are not lost on dark colors", function()
	local chroma = setup_chroma()
	local state = chroma.open({ value = "hsl(0, 20%, 3%)", live_preview = false, insert_on_confirm = false })
	local start = state:channel_value("s")
	state:select_channel("s")
	for _ = 1, 10 do
		state:adjust(1)
	end
	assert_near(start + 10, state:channel_value("s"), 0.01, "each step must move the slider")
	state:cancel()
end)

test("the cursor follows the selected control", function()
	local chroma = setup_chroma()
	local state = chroma.open({ value = "#336699" })
	local function cursor_line()
		local row = vim.api.nvim_win_get_cursor(state.win.win)[1]
		return vim.api.nvim_buf_get_lines(state.win.buf, row - 1, row, false)[1]
	end
	state:select_channel("a")
	assert_true(cursor_line():find("Alpha", 1, true) ~= nil, "cursor should be on the Alpha row")
	state:select_field()
	assert_true(cursor_line():find("◆", 1, true) ~= nil, "cursor should be on the field cursor row")
	state:cancel()
end)

test("a second open focuses the open picker", function()
	local chroma = setup_chroma()
	local first = chroma.open({ value = "#111111" })
	vim.cmd("wincmd p")
	local second = chroma.open({ value = "#222222" })
	assert_true(first == second, "no second picker should open")
	assert_eq(first.win.win, vim.api.nvim_get_current_win())
	assert_eq("#222222", require("chroma.color").to_hex(first.color), "the value goes into the open picker")
	local count = 0
	for _, float in ipairs(floats()) do
		count = count + (float.ft == "chroma" and 1 or 0)
	end
	assert_eq(1, count)
	first:cancel()
end)

test("a picker opened from Insert mode starts in Normal mode", function()
	local chroma = setup_chroma()
	edit_lines({ "color: " })
	vim.keymap.set("i", "<c-k>", "<cmd>lua require('chroma').open({ value = '#336699' })<cr>")
	-- `feedkeys(..., "x!")` waits while Insert mode is active.  The timer ends a
	-- picker that stays in Insert mode, so the test fails instead of blocking.
	local stuck = false
	local timer = vim.defer_fn(function()
		if vim.api.nvim_get_mode().mode:find("^i") then
			stuck = true
			vim.cmd("stopinsert")
		end
	end, 500)
	feed("A<c-k>", true)
	timer:stop()
	timer:close()
	vim.keymap.del("i", "<c-k>")
	assert_false(stuck, "the picker stayed in Insert mode")
	assert_eq("chroma", vim.bo.filetype)
	assert_eq("n", vim.api.nvim_get_mode().mode)
	local state = chroma.current()
	feed("l")
	assert_true(state.changed, "picker keys must work")
	state:cancel()
end)

-- ── Picker window ────────────────────────────────────────────────────────────

test("window helper manages lifecycle, keymaps, title, and help", function()
	require("chroma.highlights").set_highlights()
	local window = require("chroma.window")
	local mapped = false
	local closed = false
	local win
	win = window.new({
		show = false,
		width = 40,
		height = 5,
		backdrop = false,
		text = { "hello" },
		title = "Test",
		footer = { { " q ", "ChromaFooterKey" } },
		keys = {
			q = {
				function(current) mapped = current == win end,
				desc = "Mark",
			},
			["?"] = {
				function(current) current:toggle_help() end,
				desc = "Help",
			},
		},
		on_close = function(current) closed = current == win end,
	})

	assert_false(win:valid(), "show=false should defer opening")
	win:show()
	assert_true(win:valid(), "window should be valid after show")
	assert_eq({ "hello" }, vim.api.nvim_buf_get_lines(win.buf, 0, -1, false))

	vim.api.nvim_win_call(win.win, function() vim.cmd("normal q") end)
	assert_true(mapped, "buffer-local keymap should receive the ChromaWindow instance")

	win:toggle_help()
	local help_win, help_buf = win.help_win, win.help_buf
	assert_true(valid_win(help_win), "help window should open")
	assert_true(valid_buf(help_buf), "help buffer should open")
	win:toggle_help()
	assert_false(valid_win(help_win), "second toggle should close help window")
	assert_false(valid_buf(help_buf), "second toggle should wipe help buffer")

	win:set_title("Renamed", "left")
	local config = vim.api.nvim_win_get_config(win.win)
	assert_eq("left", config.title_pos)

	local handle, buf = win.win, win.buf
	win:close()
	assert_true(closed, "close callback should run exactly once")
	assert_false(valid_win(handle), "content window should close")
	assert_false(valid_buf(buf), "owned scratch buffer should be wiped")
end)

test("picker help popup fits its content and closes with <esc>", function()
	local chroma = setup_chroma()
	local state = chroma.open({ value = "#336699" })
	state.win:toggle_help()
	local help = state.win.help_win
	local width = vim.api.nvim_win_get_width(help)
	local lines = vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(help), 0, -1, false)
	for _, text in ipairs(lines) do
		assert_true(vim.api.nvim_strwidth(text) <= width, "help line is cut: " .. text)
	end
	assert_true(table.concat(lines, "\n"):find("Right ×3 / Increase ×10", 1, true) ~= nil)
	feed("<esc>")
	assert_false(valid_win(help), "<esc> should close the help popup first")
	assert_true(state:is_open(), "and keep the picker open")
	state:cancel()
end)

test("picker renders its changing colors in a window highlight namespace", function()
	local chroma = setup_chroma()
	local hl = require("chroma.highlights")
	local state = chroma.open({ value = "#336699", live_preview = false, insert_on_confirm = false })
	assert_eq(hl.ns, vim.api.nvim_get_hl_ns({ winid = state.win.win }))
	local global_calls, original = 0, vim.api.nvim_set_hl
	vim.api.nvim_set_hl = function(ns, ...)
		if ns == 0 then
			global_calls = global_calls + 1
		end
		return original(ns, ...)
	end
	local ok, err = pcall(function()
		state:adjust(1)
		state:select_channel("a")
	end)
	vim.api.nvim_set_hl = original
	assert_true(ok, err)
	assert_eq(0, global_calls, "picker key presses must not change global highlight groups")
	state:cancel()
end)

test("picker cells keep their colors after Neovim rebuilds its attribute table", function()
	local ui = embedded_ui(140, 50)
	local ok, err = pcall(function()
		ui.lua([[
			vim.o.termguicolors = true
			-- Keep the last spec of every group, to compare drawn colors with it.
			_G.intended = {}
			local set_hl = vim.api.nvim_set_hl
			vim.api.nvim_set_hl = function(ns, name, spec)
				intended[ns .. ":" .. name] = spec
				return set_hl(ns, name, spec)
			end
			local chroma = require("chroma")
			chroma.setup({ store = { path = vim.fn.tempname() } })
			_G.state = chroma.open({ value = "#336699", live_preview = false, insert_on_confirm = false })
		]])
		ui.settle()

		-- A long walk across the hue bar fills the table.  Filling it with
		-- other colors is faster and rebuilds it in the same way.
		local filled = ui.lua([[
			local ns = vim.api.nvim_create_namespace("test_fill")
			vim.api.nvim_set_hl(ns, "TestProbe", { fg = 0x0a0b0c, bg = 0x0c0b0a })
			for n = 1, 70000 do
				vim.api.nvim_set_hl(ns, "TestFill", { fg = n })
				if vim.api.nvim_get_hl(ns, { name = "TestProbe" }).bg ~= 0x0c0b0a then
					return n
				end
			end
		]])
		assert_true(filled ~= vim.NIL, "the fill should make Neovim rebuild the attribute table")
		-- Neovim redraws the picker with the stale ids first; Chroma then repairs.
		ui.settle()

		-- Screen position and spec color of the first cell of every color extmark.
		local cells = ui.lua([[
			local hl = require("chroma.highlights")
			local buf = state.win.buf
			-- For a float with a border, this is the corner of the border.
			local corner = vim.fn.win_screenpos(state.win.win)
			local cells = {}
			local marks = vim.api.nvim_buf_get_extmarks(buf, -1, 0, -1, { details = true })
			for _, mark in ipairs(marks) do
				local row, col, name = mark[2], mark[3], mark[4].hl_group
				local spec = intended[hl.ns .. ":" .. tostring(name)]
				if spec and type(spec.fg) == "string" then
					local line = vim.api.nvim_buf_get_lines(buf, row, row + 1, false)[1]
					local screen_col = corner[2] + vim.fn.strdisplaywidth(line:sub(1, col))
					cells[#cells + 1] = { corner[1] + row, screen_col, tonumber(spec.fg:sub(2), 16), name }
				end
			end
			return cells
		]])
		assert_true(#cells > 900, "the picker should show its color cells")
		local wrong = {}
		for _, cell in ipairs(cells) do
			if ui.fg(cell[1], cell[2]) ~= cell[3] then
				wrong[#wrong + 1] = cell[4]
			end
		end
		assert_eq(
			0,
			#wrong,
			"cells that do not show the color of their group, for example: "
				.. table.concat(vim.list_slice(wrong, 1, 5), ", ")
		)
	end)
	ui.close()
	assert_true(ok, err)
end)

test("picker and backdrop follow an editor resize", function()
	local chroma = setup_chroma()
	local columns, lines = vim.o.columns, vim.o.lines
	local state = chroma.open({ value = "#336699" })
	vim.o.columns, vim.o.lines = columns + 40, lines + 10
	vim.api.nvim_exec_autocmds("VimResized", {})
	local backdrop = vim.api.nvim_win_get_config(state.win.backdrop_win)
	local picker = vim.api.nvim_win_get_config(state.win.win)
	assert_eq(vim.o.columns, backdrop.width, "the backdrop should cover the new width")
	assert_eq(math.floor((vim.o.columns - picker.width) / 2), picker.col, "the picker should stay centered")
	state:cancel()
	vim.o.columns, vim.o.lines = columns, lines
end)

-- ── Palette manager ──────────────────────────────────────────────────────────

test("palette manager opens with the built-in window helper", function()
	local store = require("chroma.store")
	store.setup({ path = vim.fn.tempname() })
	store.add_to_palette("Test", "#ff00ff", "Pink")

	require("chroma.palette").open()
	local palette = find_float("chroma_palette")
	assert_true(palette ~= nil, "palette floating window should open")
	assert_true(valid_buf(palette.buf), "palette buffer should open")
	local text = table.concat(vim.api.nvim_buf_get_lines(palette.buf, 0, -1, false), "\n")
	assert_true(text:find("#ff00ff", 1, true) ~= nil, "palette buffer should render stored colors")
	pcall(vim.api.nvim_win_close, palette.win, true)
	assert_eq(nil, find_float("chroma_palette_outer"), "closing a pane closes the whole palette")
end)

test("palette store supports moving colors between palettes", function()
	local store = require("chroma.store")
	store.setup({ path = vim.fn.tempname() })
	store.add_to_palette("SourcePalette", "#112233", "TestColor")

	local item_to_move
	for _, item in ipairs(store.items()) do
		if item.hex == "#112233" then
			item_to_move = item
			break
		end
	end
	assert_true(item_to_move ~= nil, "item should be found in store")
	assert_true(store.move_to_palette(item_to_move, "DestPalette"), "should successfully move color to new palette")

	local moved_item
	for _, item in ipairs(store.items()) do
		if item.hex == "#112233" then
			moved_item = item
			break
		end
	end
	assert_eq("DestPalette", moved_item.palette, "should be in DestPalette")
end)

test("palette buffer uses nested dual-pane floating windows without window binds", function()
	local store = require("chroma.store")
	store.setup({ path = vim.fn.tempname() })
	store.add_to_palette("Test", "#ff00ff", "Pink")

	require("chroma.palette").open()
	local outer = find_float("chroma_palette_outer")
	local left = find_float("chroma_palette")
	local right = find_float("chroma_palette_labels")

	assert_true(outer ~= nil and valid_win(outer.win), "outer window should open")
	assert_true(left ~= nil and valid_win(left.win), "left palette window should open")
	assert_true(right ~= nil and valid_win(right.win), "right labels window should open")

	assert_false(vim.bo[left.buf].modifiable, "left palette buffer should be read-only")
	assert_true(vim.bo[right.buf].modifiable, "right labels buffer should be modifiable")

	for _, pane in ipairs({ left, right }) do
		assert_true(vim.wo[pane.win].cursorline, "panes should have cursorline")
		-- The binds would also bind the user's own windows (diff mode sets both).
		assert_false(vim.wo[pane.win].scrollbind, "panes must not use scrollbind")
		assert_false(vim.wo[pane.win].cursorbind, "panes must not use cursorbind")
	end

	pcall(vim.api.nvim_win_close, outer.win, true)
end)

test("palette buffer supports saving label edits via BufWriteCmd in nested layout", function()
	local store = require("chroma.store")
	store.setup({ path = vim.fn.tempname() })
	store.add_to_palette("Test", "#ff00ff", "Pink")

	require("chroma.palette").open()
	local outer = find_float("chroma_palette_outer")
	local right = find_float("chroma_palette_labels")

	-- Edit two labels in the right buffer (line 3 represents first item)
	vim.api.nvim_buf_set_lines(right.buf, 2, 3, false, { " HotPink" })
	vim.api.nvim_buf_set_lines(right.buf, 3, 4, false, { " Second" })

	-- Trigger BufWriteCmd; all label changes are written in one save
	local saves, save = 0, store.save
	store.save = function()
		saves = saves + 1
		return save()
	end
	vim.api.nvim_buf_call(right.buf, function() vim.cmd("write") end)
	store.save = save

	-- Check that the store has been updated
	local items = store.items()
	assert_eq("HotPink", items[1].label)
	assert_eq("Second", items[2].label)
	assert_eq(1, saves, "one save for all labels")

	pcall(vim.api.nvim_win_close, outer.win, true)
end)

test("palette reports changes that cannot be saved", function()
	setup_chroma()
	local store = require("chroma.store")
	local path = vim.fn.tempname()
	vim.fn.writefile({ "{ broken json" }, path)
	capture_notify(function() store.setup({ path = path }) end)
	local palette = require("chroma.palette").open()
	vim.api.nvim_buf_set_lines(palette.right.buf, 2, 3, false, { " renamed" })
	local messages = capture_notify(function()
		vim.api.nvim_buf_call(palette.right.buf, function() vim.cmd("write") end)
		feed("dd")
	end)
	palette:close()
	store.setup({ path = vim.fn.tempname() })
	assert_eq({ "{ broken json" }, vim.fn.readfile(path))
	assert_eq(2, #messages)
	for _, message in ipairs(messages) do
		assert_true(message.msg:find("for this session only", 1, true) ~= nil, "unexpected message: " .. message.msg)
		assert_eq(vim.log.levels.WARN, message.level)
	end
	assert_eq(
		"Changed 1 palette labels for this session only. Chroma could not write the palette file.",
		messages[1].msg,
		"an unsaved change must not be reported as saved"
	)
end)

test("closing the palette window with unsaved label edits warns", function()
	setup_chroma()
	local store = require("chroma.store")
	store.add_to_palette("Test", "#ff00ff", "Pink")
	local palette = require("chroma.palette").open()
	vim.api.nvim_buf_set_lines(palette.right.buf, 2, 3, false, { " edited" })
	-- `:q` in the color pane succeeds: that pane has no unsaved changes.
	local messages = capture_notify(function() vim.cmd("quit") end)
	assert_false(palette:valid(), ":q in the color pane closes the palette")
	assert_eq(1, #messages)
	assert_eq("Unsaved label edits discarded", messages[1].msg)
	assert_eq(vim.log.levels.WARN, messages[1].level)
end)

test("palette container cannot take focus", function()
	setup_chroma()
	require("chroma.store").add_to_palette("Test", "#ff00ff", "Pink")
	local palette = require("chroma.palette").open()
	assert_false(vim.api.nvim_win_get_config(palette.win.win).focusable)
	feed("<c-w>w")
	assert_true(vim.api.nvim_get_current_win() ~= palette.win.win, "<C-w>w must skip the empty container")
	palette:close()
end)

test("palette help lists the palette keys above the panes", function()
	setup_chroma()
	require("chroma.store").add_to_palette("Test", "#ff00ff", "Pink")
	local palette = require("chroma.palette").open()
	feed("?")
	local help_win = palette.win.help_win
	assert_true(valid_win(help_win), "? should open the help popup")
	local text = table.concat(vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(help_win), 0, -1, false), "\n")
	assert_true(text:find("Use color", 1, true) ~= nil, "help should list the color pane keys")
	assert_true(text:find(":w", 1, true) ~= nil, "help should list the label pane keys")
	local help_z = vim.api.nvim_win_get_config(help_win).zindex
	assert_true(help_z > vim.api.nvim_win_get_config(palette.left.win).zindex, "help must be drawn above the panes")
	palette:close()
end)

test("palette panes stay on the same color row", function()
	setup_chroma()
	require("chroma.store").add_to_palette("Test", "#ff00ff", "Pink")
	local palette = require("chroma.palette").open()
	local function rows()
		return { vim.api.nvim_win_get_cursor(palette.left.win)[1], vim.api.nvim_win_get_cursor(palette.right.win)[1] }
	end
	feed("jj")
	vim.api.nvim_exec_autocmds("CursorMoved", { buffer = palette.left.buf })
	assert_eq({ 5, 5 }, rows(), "the label pane follows the color pane")
	feed("gg")
	vim.api.nvim_exec_autocmds("CursorMoved", { buffer = palette.left.buf })
	assert_eq({ 3, 3 }, rows(), "neither pane may stay on the header rows")
	feed("<tab>G")
	vim.api.nvim_exec_autocmds("CursorMoved", { buffer = palette.right.buf })
	local last = vim.api.nvim_buf_line_count(palette.left.buf)
	assert_eq({ last, last }, rows(), "the color pane follows the label pane")
	palette:close()
end)

test("palette does not move the user's bound windows", function()
	setup_chroma()
	require("chroma.store").add_to_palette("Test", "#ff00ff", "Pink")
	local numbers = vim.tbl_map(tostring, vim.fn.range(1, 200))
	edit_lines(numbers)
	vim.cmd("diffthis")
	vim.cmd("vnew")
	vim.api.nvim_buf_set_lines(0, 0, -1, false, numbers)
	vim.cmd("diffthis")
	local diff_win = vim.api.nvim_get_current_win()
	vim.api.nvim_win_set_cursor(diff_win, { 80, 0 })
	local palette = require("chroma.palette").open()
	feed("jj")
	vim.api.nvim_exec_autocmds("CursorMoved", { buffer = palette.left.buf })
	assert_eq(80, vim.api.nvim_win_get_cursor(diff_win)[1], "moving in the palette must not move a diff window")
	palette:close()
	vim.cmd("diffoff!")
end)

test("palette keeps unsaved label edits", function()
	setup_chroma()
	local store = require("chroma.store")
	store.add_recent("#cccccc")
	store.add_recent("#aaaaaa")
	local palette = require("chroma.palette").open({ recents_only = true })
	vim.api.nvim_buf_set_lines(palette.right.buf, 2, 3, false, { " edited" })
	feed("y")
	assert_eq(" edited", vim.api.nvim_buf_get_lines(palette.right.buf, 2, 3, false)[1], "y must not drop the edit")
	feed("dd")
	assert_eq(2, #store.load().recents, "dd must wait until the label edits are saved")
	for _, keys in ipairs({ "q", "<esc>", "<cr>", "<tab>q", "<esc>" }) do
		feed(keys)
		assert_true(palette:valid(), keys .. " must not close the palette with unsaved label edits")
	end
	vim.api.nvim_buf_call(palette.right.buf, function() vim.cmd("write") end)
	feed("q")
	assert_false(palette:valid(), "q closes the palette after :w")
	assert_eq("edited", store.load().recents[1].label)
end)

test("O on the first label row stays out of the header", function()
	setup_chroma()
	require("chroma.store").add_to_palette("Test", "#ff00ff", "Pink")
	local palette = require("chroma.palette").open()
	feed("<tab>O")
	assert_eq("", vim.api.nvim_buf_get_lines(palette.right.buf, 1, 2, false)[1], "the spacer row stays empty")
	assert_eq("n", vim.api.nvim_get_mode().mode, "O does nothing on the first label row")
	feed("jOx")
	assert_eq(" Editor backgroundx", vim.api.nvim_buf_get_lines(palette.right.buf, 2, 3, false)[1])
	vim.cmd("stopinsert")
	palette:close()
end)

test("a palette opened by command loads its color into the open picker", function()
	local chroma = setup_chroma()
	require("chroma.store").add_to_palette("Test", "#ff00ff", "Pink")
	local state = chroma.open({ value = "#336699" })
	state:set_format("rgb")
	local palette = chroma.palettes()
	for _ = 1, #palette.items do
		if palette:current_item().hex == "#ff00ff" then
			break
		end
		feed("j")
	end
	feed("<cr>")
	assert_eq("#ff00ff", require("chroma.color").to_hex(state.color))
	assert_eq("rgb", state.format, "a palette color keeps the format of the picker")
	assert_eq(state.win.win, vim.api.nvim_get_current_win())
	state:cancel()
end)

test("open() with a value uses the format of the value in an open picker", function()
	local chroma = setup_chroma()
	local state = chroma.open({ value = "#336699" })
	assert_eq("hex", state.format)
	chroma.open({ value = "rgb(10, 20, 30)" })
	assert_eq("#0a141e", require("chroma.color").to_hex(state.color))
	assert_eq("rgb", state.format, "like a new picker and the picker's own i prompt")
	chroma.open({ value = "hsl(0, 100%, 50%)", format = "hex" })
	assert_eq("hex", state.format, "an explicit format wins")
	state:cancel()
end)

test("a user's ChromaEditorSwatch survives a session in a window with 'winhighlight'", function()
	local chroma = setup_chroma()
	vim.api.nvim_set_hl(0, "ChromaEditorSwatch", { fg = "#123456" })
	edit_lines({ "bg = #336699;" }, "#336699")
	vim.wo.winhighlight = "Normal:Normal"
	local state = chroma.open_under_cursor()
	state:set_color("#ff0000")
	state:cancel()
	vim.wo.winhighlight = ""
	assert_eq({ fg = 0x123456 }, vim.api.nvim_get_hl(0, { name = "ChromaEditorSwatch" }))
	vim.cmd("highlight clear ChromaEditorSwatch")
	require("chroma.highlights").set_highlights()
end)

test("palette label pane stays visible in a narrow editor", function()
	setup_chroma()
	require("chroma.store").add_to_palette("Test", "#ff00ff", "Pink")
	local columns = vim.o.columns
	vim.o.columns = 44
	local palette = require("chroma.palette").open()
	local outer_width = vim.api.nvim_win_get_width(palette.win.win)
	local right = vim.api.nvim_win_get_config(palette.right.win)
	local right_width = vim.api.nvim_win_get_width(palette.right.win)
	palette:close()
	vim.o.columns = columns
	assert_true(right_width >= 12, "the label pane should keep a usable width, got " .. right_width)
	assert_true(right.col + right_width <= outer_width, "the label pane must stay inside the container")
end)

test("palette copy keeps the copied color under the cursor", function()
	setup_chroma()
	local util = require("chroma.util")
	local copied
	local original_copy = util.copy_to_clipboard
	util.copy_to_clipboard = function(value) copied = value end
	local store = require("chroma.store")
	store.add_recent("#cccccc")
	store.add_recent("#bbbbbb")
	store.add_recent("#aaaaaa")
	local palette = require("chroma.palette").open({ recents_only = true })
	local ok, err = pcall(function()
		vim.api.nvim_win_set_cursor(palette.left.win, { 5, 0 }) -- #cccccc
		feed("y")
		assert_eq("#cccccc", copied)
		assert_eq("#cccccc", palette.items[1].hex, "the copied color moves to the top")
		assert_eq("#cccccc", palette:current_item().hex, "the cursor should stay on the copied color")
		feed("dd")
		local hexes = vim.tbl_map(function(entry) return entry.hex end, store.load().recents)
		assert_eq({ "#aaaaaa", "#bbbbbb" }, hexes, "dd must delete the color under the cursor")
	end)
	util.copy_to_clipboard = original_copy
	palette:close()
	assert_true(ok, err)
end)

test("focus returns to the right window after the palette closes", function()
	local chroma = setup_chroma()
	require("chroma.store").add_to_palette("Test", "#ff00ff", "Pink")
	local splitright = vim.o.splitright
	vim.o.splitright = true
	vim.cmd("vnew")
	vim.o.splitright = splitright
	local work_win, work_buf = vim.api.nvim_get_current_win(), vim.api.nvim_get_current_buf()
	assert_true(work_win ~= vim.fn.win_getid(1), "the work window must not be the first window")

	local state = chroma.open({ value = "#336699" })
	feed("p")
	assert_eq("chroma_palette", vim.bo.filetype)
	feed("q")
	assert_eq(state.win.win, vim.api.nvim_get_current_win(), "closing the palette should focus the picker")
	feed("q")
	assert_eq(work_win, vim.api.nvim_get_current_win(), "closing the picker should focus the work window")

	chroma.palettes()
	feed("q")
	assert_eq(work_win, vim.api.nvim_get_current_win(), "closing the palette should focus the work window")

	chroma.palettes()
	feed("<cr>")
	local picker = chroma.current()
	assert_eq(work_buf, picker.source_buf, "a picker opened from the palette must use the work buffer")
	picker:cancel()
end)

test("closing a picker from another window keeps focus there", function()
	local chroma = setup_chroma()
	local source_win = vim.api.nvim_get_current_win()
	vim.cmd("vnew")
	local other_win = vim.api.nvim_get_current_win()
	vim.api.nvim_set_current_win(source_win)
	local state = chroma.open({ value = "#336699" })
	vim.api.nvim_set_current_win(other_win)
	state:cancel()
	assert_eq(other_win, vim.api.nvim_get_current_win(), "focus must stay in the window the user moved to")
end)

-- ── Store ────────────────────────────────────────────────────────────────────

test("store edits hit the right color after the list changed", function()
	local store = require("chroma.store")
	store.setup({ path = vim.fn.tempname() })
	store.add_recent("#cccccc")
	store.add_recent("#bbbbbb")
	store.add_recent("#aaaaaa")
	local view = vim.tbl_filter(function(item) return item.scope == "recent" end, store.items())
	store.add_recent(view[3].hex) -- a copy moves #cccccc to the top
	assert_true(store.remove(view[3]))
	local hexes = vim.tbl_map(function(entry) return entry.hex end, store.load().recents)
	assert_eq({ "#aaaaaa", "#bbbbbb" }, hexes, "#cccccc must be removed, not #bbbbbb")
	assert_true(store.rename(view[1], "first"))
	assert_eq("first", store.load().recents[1].label, "#aaaaaa gets the label")
end)

test("a broken palette file is never overwritten", function()
	local store = require("chroma.store")
	local path = vim.fn.tempname()
	local broken = '{"palettes":[{"name":"Mine","colors":[{"hex":"#123456"}]}],}'
	vim.fn.writefile({ broken }, path)
	local messages = capture_notify(function()
		store.setup({ path = path })
		store.add_recent("#ff0000")
	end)
	assert_eq({ broken }, vim.fn.readfile(path), "the broken file must stay as it was")
	assert_eq({ broken }, vim.fn.readfile(path .. ".bak"), "a backup copy should exist")
	assert_true(#messages > 0 and messages[1].level == vim.log.levels.ERROR, "the user should see an error")
	store.setup({ path = vim.fn.tempname() })
end)

test("a palette file with unexpected value types still loads", function()
	local store = require("chroma.store")
	local path = vim.fn.tempname()
	vim.fn.writefile({
		'{"recents": null, "palettes": [{"name": null, "colors": [{"hex": "123456", "label": 5}, "oops"]}, "x"]}',
	}, path)
	store.setup({ path = path })
	local items = store.items()
	assert_eq(1, #items)
	assert_eq({ "#123456", "5", "Custom" }, { items[1].hex, items[1].label, items[1].palette })
	store.setup({ path = vim.fn.tempname() })
end)

-- ── Commands and highlights ──────────────────────────────────────────────────

test(":ColorPickerCopy completes matching format names", function()
	setup_chroma()
	assert_eq({ "hsl", "hsla", "hsv" }, vim.fn.getcompletion("ColorPickerCopy hs", "cmdline"))
end)

test("highlight groups keep user overrides", function()
	local highlights = require("chroma.highlights")
	vim.api.nvim_set_hl(0, "ChromaBorder", { fg = "#ff0000" })
	highlights.set_highlights()
	assert_eq(0xff0000, vim.api.nvim_get_hl(0, { name = "ChromaBorder" }).fg)
	vim.cmd("highlight clear ChromaBorder")
	highlights.set_highlights()
	assert_true(vim.api.nvim_get_hl(0, { name = "ChromaBorder" }).fg ~= nil, "a cleared group gets the default again")
end)

test("Chroma warns once when 'termguicolors' is off", function()
	local loaded = package.loaded["chroma.highlights"]
	package.loaded["chroma.highlights"] = nil
	local fresh = require("chroma.highlights")
	package.loaded["chroma.highlights"] = loaded
	local termguicolors = vim.o.termguicolors
	vim.o.termguicolors = false
	local messages = capture_notify(function()
		fresh.ensure()
		fresh.ensure()
	end)
	vim.o.termguicolors = termguicolors
	assert_eq(1, #messages)
	assert_true(messages[1].msg:find("termguicolors", 1, true) ~= nil)
end)

-- ── Integration ──────────────────────────────────────────────────────────────

test("chroma opens without an external UI module", function()
	local dependency = "sn" .. "acks"
	local global_name = dependency:sub(1, 1):upper() .. dependency:sub(2)
	package.loaded[dependency] = nil
	_G[global_name] = nil

	local chroma = setup_chroma({ insert_on_confirm = false, live_preview = false })

	local state = chroma.open({ value = "#336699", insert_on_confirm = false, live_preview = false })
	assert_true(state:is_open(), "picker should open with the built-in window helper")
	assert_eq("chroma", vim.bo[state.win.buf].filetype)
	state:cancel()
	assert_false(state:is_open(), "picker should close cleanly")
end)

for _, item in ipairs(tests) do
	local ok, err = xpcall(item.fn, debug.traceback)
	if ok then
		io.stdout:write("✓ " .. item.name .. "\n")
	else
		failures[#failures + 1] = "✗ " .. item.name .. "\n" .. err
	end
	reset()
end

if #failures > 0 then
	io.stdout:write(table.concat(failures, "\n") .. "\n")
	vim.cmd("cquit 1")
end

io.stdout:write(("%d tests passed\n"):format(#tests))
vim.cmd("qa!")
