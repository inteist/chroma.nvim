# chroma.nvim

A self-contained, high-performance interactive color picker for Neovim 0.10+

Chroma provides a feature-rich, standalone floating UI to edit and preview color literals in your code in real-time, with **zero runtime plugin dependencies**.

---

## Features

- **Interactive Color Field**: Navigate a 60x12 saturation-value grid and adjust hue, saturation, lightness, red, green, blue, and alpha sliders with real-time updates.
- **Smart Target Detection**: Opens seeded with the color literal under your cursor or visual selection (supports CSS hex, rgb, rgba, argb, hsl, hsla, hsv, prefixed RGB and parenthesized RGBA/ARGB numeric tuples with arbitrary prefixes, and standard names).
- **Dual-Pane Palette & Recents Manager**: Browse and select from saved palettes or recents. Built with scroll and cursor linkage, enabling inline label editing and disk serialization.
- **Live Editor Replacements**: Highlights and replaces code color literals in the source buffer dynamically as you tweak values in the floating window. Cancelling restores the original text exactly.
- **Zero Dependencies**: Self-contained floating UI built on top of native Neovim APIs.

---

## Requirements

- Neovim 0.10+
- `termguicolors` enabled (`:set termguicolors`). Chroma draws its swatches, sliders and color field with GUI colors and warns once when the option is off.

---

## Installation

### Using [lazy.nvim](https://github.com/folke/lazy.nvim)

```lua
{
  "inteist/chroma.nvim",
  opts = {
    store = {
      max_recents = 40, -- Limit of recently selected colors saved in store
      -- path = vim.fn.stdpath("state") .. "/chroma.nvim/palettes.json",
    },
    default_color = "#7cd5ff", -- Default fallback color seed
    default_format = "hex",    -- Default fallback output format
    insert_on_confirm = true,  -- Automatically insert selected color on confirm
    live_preview = true,       -- Highlight/replace buffer color in real-time
    -- format_order = { "hex", "hexa", "rgb0x", "argb0x", "rgb", "rgba", "argb", "hsl", "hsla", "hsv" },
  },
}
```

If `palettes.json` cannot be read or parsed, Chroma shows an error, copies the file to `palettes.json.bak`, and does not save colors for the rest of the session, so a typo in a hand-edited file never wipes your palettes.

---

## Commands & Lua API

Chroma defines ergonomic user commands that mirror the Lua API for scriptability and command-line autocomplete.

### Commands Index

| Command                     | Description                                                 |
| :-------------------------- | :---------------------------------------------------------- |
| `:ColorPicker [color]`      | Open Chroma, optionally seeded with a custom color.         |
| `:ColorPickerCursor`        | Open picker for the color under the cursor or selection.    |
| `:ColorPickerInput`         | Prompt for a color string, then open the picker.            |
| `:ColorPickerPalettes`      | Open the saved color palettes manager.                      |
| `:ColorPickerRecents`       | Open recently used colors.                                  |
| `:ColorPickerCopy [format]` | Copy the color under cursor/selection in a specific format. |

### Lua API Examples

```lua
local chroma = require("chroma")

-- Initialize configurations
chroma.setup({
  store = { max_recents = 40 }
})

-- Lua functions
chroma.open()                                  -- Open with default seed
chroma.open({ value = "#ff00ff" })             -- Open seeded with color
chroma.open_under_cursor({ selection = false }) -- Open for color under cursor
chroma.copy_under_cursor({ format = "hex" })   -- Copy color under cursor as hex
chroma.palettes()                              -- Open palette manager
```

`chroma.open({ value = ... })` loads the value into the picker that is open already, if there is one, and switches the picker to the format of the value unless you pass `format`. `chroma.color.parse()` requires the `#` or `0x` prefix, because it also detects colors in buffers; `chroma.color.parse_input()` also accepts hex digits without `#`. String colors given to `chroma.current():set_color()` and the store API are parsed with `parse_input()`.

### Supported Formats

- **Input formats**: `#rgb`, `#rgba`, `#rrggbb`, `#rrggbbaa`, `0xrrggbb`, `0xaarrggbb`, `rgb()`, `rgba()`, `argb()`, prefixed RGB tuples (`Color(255, 255, 255)`), parenthesized RGBA tuples (`(255, 255, 255, 0.8)`, `Color(217, 217, 217, 1)`) and ARGB tuples (`(0.3, 255, 255, 255)`, `make_color(0, 217, 217, 217)`) regardless of prefix, `hsl()`, `hsla()`, `hsv()`, and standard CSS color names.
- **Output formats**: `hex` (`#rrggbb`), `hexa` (`#rrggbbaa`), `rgb0x` (`0xrrggbb`), `argb0x` (`0xaarrggbb`), `rgb`, `rgba`, `argb`, `hsl`, `hsla`, `hsv`.

Color detection under the cursor matches whole tokens only: `#feed-list`, `&#039;`, `is_red` or `colors.red` are not colors. Tuples with 0–1 channels (`vec3(0.5, 0.5, 0.5)`, `Color(1, 1, 1, 0.5)`) are not detected, because Chroma writes RGB as 0–255 values. Values that you type or configure (`:ColorPicker 7cd5ff`, the `i` prompt, `default_color`) may leave out the `#`.

If the target text is deleted while the picker is open, Chroma writes nothing on confirm or cancel, and confirm shows a warning.

When the target is a wrapper call or a bare tuple (`Color(255, 128, 0, 1)`, `(217, 217, 217, 1)`), Chroma replaces only the arguments and keeps the argument order: `f`/`F` switch between `rgb` and `rgba` for RGB wrapper calls, and ARGB calls keep `argb`. A bare tuple keeps its format, so its number of values does not change.

---

## Keyboard Navigation

### Main Color Picker UI

Press `?` in the picker or the palette manager to show every key in a popup. While the popup is open, `q` and `<Esc>` close the popup only.

| Keys                                  | Action                                                                         |
| :------------------------------------ | :----------------------------------------------------------------------------- |
| `h` / `j` / `k` / `l`                 | Move cursor in saturation-value grid / adjust channel values                   |
| `←` / `↓` / `↑` / `→`                 | Move cursor in saturation-value grid / adjust channel values                   |
| `<S-←>` / `<S-→>` / `-` / `+`         | Move 3 cells in the grid / adjust the channel by 10                            |
| `<S-↑>` / `<S-↓>`                     | Move 3 rows in the grid                                                        |
| `<Tab>` / `<S-Tab>`                   | Cycle focus between the Color Field and channel sliders                        |
| `c`                                   | Focus the Color Field                                                          |
| `H` / `S` / `L`                       | Directly focus Hue, Saturation, or Lightness sliders                           |
| `R` / `G` / `B`                       | Directly focus Red, Green, or Blue sliders                                     |
| `A`                                   | Directly focus the Alpha (transparency) slider                                 |
| `f` / `F`                             | Cycle the output format forward / backward                                     |
| `i`                                   | Prompt to type a custom color value manually                                   |
| `a`                                   | Save the color to a palette (prompts for the palette name and a label)         |
| `p` / `r`                             | Open the palette manager / the recent colors                                   |
| `y` / `Y`                             | Copy the color in the current format / in all formats                          |
| `<CR>` (Enter)                        | Confirm selection (saves color to recents, replaces code literal, and exits)   |
| `q` / `<Esc>`                         | Cancel the picker and restore the original text                                |
| `?`                                   | Show all keys                                                                  |

### Palette & Recents Manager UI

The manager has two panes: colors on the left (read-only) and labels on the right (editable). Closing the manager puts focus back on the window that opened it. While label edits are unsaved, `q`, `<Esc>`, `<CR>`, `dd` and `p` refuse to run: save the edits with `:w`, or discard them with `:q!`. A window close that Chroma cannot stop, such as `:q` in the color pane, discards the edits and shows a warning.

| Keys                         | Pane   | Action                                                                |
| :--------------------------- | :----- | :-------------------------------------------------------------------- |
| `<Tab>`                      | both   | Switch between the color pane and the label pane                      |
| `j` / `k` or `↓` / `↑`       | both   | Navigate colors (scrolls and moves cursor in left/right pane in sync) |
| `<CR>` (Enter)               | both   | Load the selected color into the picker (or open a picker with it)    |
| `y`                          | colors | Copy the hex value of the selected color                              |
| `dd` / `D`                   | colors | Delete the selected color                                             |
| `p` / `m`                    | colors | Move the selected color to another palette                            |
| `i` / `a` / `A` / `r` / `e`  | colors | Edit the label of the selected color in the label pane                |
| `o` / `O`, `<CR>` in Insert  | labels | Edit the next / previous label                                        |
| `dd`                         | labels | Clear the label                                                       |
| `:w`                         | labels | Save edited labels to the JSON file on disk                           |
| `q` / `<Esc>`                | both   | Close the palettes manager                                            |
| `?`                          | both   | Show all keys                                                         |

---

## Highlight Groups

Chroma derives its highlight groups from the active colorscheme and defines them with `default = true`, so your own definitions always win. Set them in your config or in a `ColorScheme` autocmd:

```lua
vim.api.nvim_set_hl(0, "ChromaBorder", { fg = "#5f87af" })
```

| Highlight Group       | Default / Description                                                     |
| :-------------------- | :------------------------------------------------------------------------ |
| `ChromaNormal`        | `Normal` foreground on the `NormalFloat` background (panel text)          |
| `ChromaBorder`        | `FloatBorder` foreground (panel border and column dividers)               |
| `ChromaTitle`         | `Keyword` foreground, bold (titles and palette names)                     |
| `ChromaSelectorTitle` | Blue, bold (format and channel labels, column headers)                    |
| `ChromaAccent`        | `Keyword` foreground, bold (focus markers and selected values)            |
| `ChromaActive`        | `Normal` foreground on the `Visual` background (focused labels)           |
| `ChromaValue`         | `Normal` foreground (formatted values and channel numbers)                |
| `ChromaMuted`         | `Comment` foreground (hints, unavailable formats, labels)                 |
| `ChromaBarEmpty`      | `FloatBorder` foreground (empty part of a slider)                         |
| `ChromaFooter`        | `Comment` foreground (footer frame)                                       |
| `ChromaFooterKey`     | `Comment` foreground, bold (keys in the footer and channel shortcuts)     |
| `ChromaFooterDesc`    | Gray (key descriptions in the footer)                                     |
| `ChromaBackdrop`      | Black background of the translucent backdrop behind the picker            |
| `ChromaEditorSwatch`  | Swatch after the target in other windows that show the source buffer      |

The swatches, sliders and color field cells use generated groups in a highlight namespace that only Chroma windows use, so moving the cursor in the picker does not redraw your other windows.

---

## Codebase Architecture

For developers and contributors, the plugin's code is divided into modular, single-responsibility files:

- `init.lua`: Main entry point. Exposes public Lua APIs and creates `:ColorPicker*` commands.
- `state.lua`: Manages the color picker state machine, detects/locates colors in source buffers, and tracks the target range with an extmark for the live preview.
- `color.lua`: Core color parser and mathematical converter (Hex, RGB, HSL, HSV, alpha, and names).
- `render.lua`: Builds and draws lines for the color picker grid, sliders, and formats, and defines the picker keymaps.
- `palette.lua`: Implements the scrollbinded dual-pane floating layout for saved palettes.
- `window.lua`: Floating windows with child panes, backdrop overlays, key help popups, resize handling, and focus restore on close.
- `store.lua`: Handles loading and serializing user saved palettes and recents history to JSON.
- `geometry.lua`: Math mapper translating coordinates to color saturation, value, and discrete hues.
- `highlights.lua`: Theme highlight groups, plus the cached per-cell groups in Chroma's highlight namespaces.
- `util.lua`: Internal helper utilities (clipboard copy, throttling, theme colors, notifications).
- `input.lua`: One-line floating prompt that is drawn above every Chroma window.

See `lua/chroma/.docs/modularization-refactor.md` for the design decisions behind the window, highlight and live-preview code.

---

## Development

Run the headless unit test suite using Neovim:

```sh
nvim --headless -u tests/minimal_init.lua -c 'luafile tests/run.lua' -c 'qa'
```

Tests send keys with `vim.api.nvim_feedkeys(keys, "x", false)`. This call runs the keys synchronously, but it does not fire `CursorMoved`, so tests fire that event themselves when they need it. `vim.wait()` does not process keys queued with `vim.api.nvim_input()`.

The `lefthook` pre-commit hook formats staged Lua files with `stylua`. Check the whole tree with `stylua --check lua tests`.
