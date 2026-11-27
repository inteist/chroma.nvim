---Highlight group management for the color picker.
---
---Theme groups (`ChromaNormal`, `ChromaBorder`, ...) live in the global
---namespace and are defined with `default = true`, so colorschemes and user
---overrides win over them.
---
---The per-cell groups of the color field, the sliders and the swatches change
---on almost every key press.  Changing a global group makes Neovim redraw every
---window on the screen, so these groups live in `M.ns`, a namespace that only
---Chroma windows use (`nvim_win_set_hl_ns`).  A cache skips groups whose spec
---did not change.

local color = require("chroma.color")
local util = require("chroma.util")
local geo = require("chroma.geometry")

local M = {}

---Highlight namespace attached to every Chroma window.
M.ns = vim.api.nvim_create_namespace("chroma_ui")

---Highlight namespace attached to the source window while the picker is open.
---It only holds the editor swatch group, so a color change redraws the source
---window and not every other window.
M.editor_ns = vim.api.nvim_create_namespace("chroma_editor")

---A window namespace replaces 'winhighlight', so the namespace maps the
---built-in groups that Chroma windows draw with.
local WINDOW_GROUPS = {
	Normal = "ChromaNormal",
	NormalNC = "ChromaNormal",
	NormalFloat = "ChromaNormal",
	EndOfBuffer = "ChromaNormal",
	FloatBorder = "ChromaBorder",
	FloatTitle = "ChromaTitle",
	FloatFooter = "ChromaFooter",
	WinSeparator = "ChromaBorder",
}

---Pre-built names of the color field cell groups, indexed `[y][x]`.
local FIELD_GROUPS = {}
for y = 1, geo.COLOR_FIELD_HEIGHT do
	FIELD_GROUPS[y] = {}
	for x = 1, geo.COLOR_FIELD_WIDTH do
		FIELD_GROUPS[y][x] = ("ChromaField%02d_%03d"):format(y, x)
	end
end

local highlights_ready = false
local termguicolors_warned = false

---@class ChromaCachedHl
---@field ns number
---@field name string
---@field spec table The last spec given to `nvim_set_hl`.
---@field sig string `signature(spec)`.

---Last definition per `ns:name`.  The spec is kept so a rebuild of Neovim's
---attribute table can define the group again.
---@type table<string, ChromaCachedHl>
local defined = {}

---Hue that the color field groups were last defined for.
---@type number?
local field_hue

---@param spec table
---@return string
local function signature(spec) return table.concat({ spec.fg or "", spec.bg or "", spec.bold and "b" or "" }, "|") end

---Define `name` in `ns` unless it already has the same spec.
---@param ns number
---@param name string
---@param spec table
local function set_cached(ns, name, spec)
	local key = ns .. ":" .. name
	local sig = signature(spec)
	local cached = defined[key]
	if cached and cached.sig == sig then
		return
	end
	defined[key] = { ns = ns, name = name, spec = spec, sig = sig }
	pcall(vim.api.nvim_set_hl, ns, name, spec)
end

---@param value string|DotconfigColor
---@return DotconfigColor?
local function to_color(value) return type(value) == "table" and color.normalize(value) or color.parse(value) end

-- ── Theme-derived highlight groups ───────────────────────────────────────────

---Define Color Picker highlight groups from the active colorscheme.
---
---The groups are reapplied on `ColorScheme`.  A colorscheme clears all groups
---with `:hi clear` first, so the `default = true` definitions take effect
---again, while groups the user or the colorscheme defined are kept.
function M.set_highlights()
	defined = {}
	field_hue = nil

	local fg = util.theme_color("Normal", "fg", "#e5e5e5")
	local bg = util.theme_color("NormalFloat", "bg", util.theme_color("Normal", "bg", "#161616"))
	local muted = util.theme_color("Comment", "fg", "#0096f0")
	local accent = util.theme_color("Keyword", "fg", "#e572d3")
	local border = util.theme_color("FloatBorder", "fg", "#3a3a3a")
	local selection = util.theme_color("Visual", "bg", "#2c5b96")

	local function theme(name, spec)
		spec.default = true
		util.set_hl(name, spec)
	end

	theme("ChromaNormal", { fg = fg, bg = bg })
	theme("ChromaBorder", { fg = border, bg = bg })
	theme("ChromaTitle", { fg = accent, bg = bg, bold = true })
	theme("ChromaSelectorTitle", { fg = "#0096f0", bg = bg, bold = true })
	theme("ChromaAccent", { fg = accent, bg = bg, bold = true })
	theme("ChromaMuted", { fg = muted, bg = bg })
	theme("ChromaValue", { fg = fg, bg = bg })
	theme("ChromaActive", { fg = fg, bg = selection, bold = true })
	theme("ChromaBarEmpty", { fg = border, bg = bg })
	theme("ChromaFooter", { fg = muted, bg = bg })
	theme("ChromaFooterKey", { fg = muted, bg = bg, bold = true })
	theme("ChromaFooterDesc", { fg = "#666666", bg = bg })
	theme("ChromaBackdrop", { bg = "#000000" })
	-- Shown where the source buffer is visible in other windows.
	theme("ChromaEditorSwatch", { link = "ChromaActive" })

	for from, to in pairs(WINDOW_GROUPS) do
		pcall(vim.api.nvim_set_hl, M.ns, from, { link = to })
	end
	highlights_ready = true
end

---Ensure the highlight groups have been created at least once, and warn once
---when 'termguicolors' is off (the groups only define GUI colors).
function M.ensure()
	if not highlights_ready then
		M.set_highlights()
	end
	if not vim.o.termguicolors and not termguicolors_warned then
		termguicolors_warned = true
		util.notify("Chroma needs 'termguicolors' to show colors", "warn")
	end
end

-- ── Per-color swatch highlights ──────────────────────────────────────────────

---Highlight group for a palette row swatch (one group per color).
---@param value string|DotconfigColor
---@return string hl_group
function M.swatch_hl(value)
	local parsed = to_color(value)
	if not parsed then
		return "ChromaMuted"
	end
	local hex = color.to_hex(parsed, false)
	local group = "ChromaSwatch" .. hex:sub(2)
	set_cached(M.ns, group, { fg = hex, bg = hex })
	return group
end

---Highlight group for the picker's live preview swatch.
---@param value string|DotconfigColor
---@param text? boolean Use readable foreground text on the swatch background.
---@param name? string
---@return string hl_group
function M.live_swatch_hl(value, text, name)
	local parsed = to_color(value)
	if not parsed then
		return "ChromaMuted"
	end
	local hex = color.to_hex(parsed, false)
	local group = "ChromaLiveSwatch" .. (name or "Current") .. (text and "Text" or "")
	set_cached(M.ns, group, text and { fg = color.contrast(parsed), bg = hex, bold = true } or { fg = hex, bg = hex })
	return group
end

---Highlight group for the swatch shown in the source buffer.
---
---With `M.editor_ns`, the live color is `ChromaEditorSwatch` in that
---namespace, and other windows of the buffer show the global theme group of
---the same name.  Without it (the source window has its own namespace), the
---live color goes into the global `ChromaEditorSwatchLive`, so the user's
---`ChromaEditorSwatch` definition is never changed.
---@param value string|DotconfigColor
---@param ns number `M.editor_ns` when the source window uses it, else 0.
---@return string hl_group
function M.editor_swatch_hl(value, ns)
	local parsed = to_color(value)
	if not parsed then
		return "ChromaMuted"
	end
	local group = ns == M.editor_ns and "ChromaEditorSwatch" or "ChromaEditorSwatchLive"
	set_cached(ns, group, { fg = color.contrast(parsed), bg = color.to_hex(parsed, false), bold = true })
	return group
end

-- ── Slider + field highlights ────────────────────────────────────────────────

---Highlight group for one segment of the hue bar.
---@param index number Segment index (1-based).
---@param hue number
---@return string hl_group
function M.hue_hl(index, hue)
	local group = ("ChromaHue%03d"):format(index)
	set_cached(M.ns, group, { fg = color.to_hex(color.from_hsl(hue, 100, 50, 1), false) })
	return group
end

---Highlight group for a single slider segment.
---@param def table Channel definition.
---@param index number Segment index (1-based).
---@param ratio number 0..1 position.
---@param model ChromaSliderModel
---@return string hl_group
function M.slider_hl(def, index, ratio, model)
	local group = ("ChromaSlider%s%02d"):format(def.key:upper(), index)
	set_cached(M.ns, group, { fg = geo.slider_color(def, ratio, model) })
	return group
end

---Define the color field cell groups for `hue`.
---
---The group names deliberately exclude hue/color.  Moving across the hue
---slider re-colors the same field grid, so including hue in the name would
---allocate a new group for every hue × cell combination and eventually trip
---Neovim's E849 highlight-group limit.
---@param hue number
function M.define_field(hue)
	if field_hue == hue then
		return
	end
	field_hue = hue
	for y = 1, geo.COLOR_FIELD_HEIGHT do
		for x = 1, geo.COLOR_FIELD_WIDTH do
			local hex = color.to_hex(geo.color_field_color(hue, x, y, 1), false)
			set_cached(M.ns, FIELD_GROUPS[y][x], { fg = hex, bg = hex })
		end
	end
end

---Group name of a color field cell.  Call `define_field()` first.
---@param x number
---@param y number
---@return string hl_group
function M.field_hl(x, y) return FIELD_GROUPS[y][x] end

---Highlight group for the color field cursor cell.
---@param hue number
---@param x number
---@param y number
---@return string hl_group
function M.field_cursor_hl(hue, x, y)
	local cell = geo.color_field_color(hue, x, y, 1)
	set_cached(M.ns, "ChromaFieldCursor", { fg = color.contrast(cell), bg = color.to_hex(cell, false), bold = true })
	return "ChromaFieldCursor"
end

return M
