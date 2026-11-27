# Chroma architecture and design decisions

Chroma started as a single 1,480-line `ui.lua` in a personal Neovim config that
used Snacks for its floating windows. It was split into focused modules, and the
Snacks dependency was replaced by the small `window.lua` helper. This document
describes the current structure and the decisions that are not obvious from the
code.

## Modules

| Module | Responsibility |
|--------|----------------|
| `init.lua` | Public Lua API (`open`, `open_under_cursor`, `copy_under_cursor`, `palettes`, `input`, `current`, `setup`) and the `:ColorPicker*` commands |
| `state.lua` | `State` class: color model, formats, target tracking, live preview, confirm/cancel |
| `render.lua` | Picker window: keymaps (one data table) and line-by-line rendering |
| `palette.lua` | `Palette` object: two-pane palette/recents manager with inline label editing |
| `window.lua` | Floating window helper: backdrop, child panes, help popup, resize, focus restore |
| `input.lua` | One-line floating prompt above every Chroma window |
| `highlights.lua` | Theme groups (global, `default = true`) and cached dynamic groups (namespaces) |
| `geometry.lua` | Color field grid math, slider colors, hue sections, layout constants |
| `color.lua` | Parser, converters, formatters and the color search used under the cursor |
| `store.lua` | JSON persistence of palettes and recent colors |
| `util.lua` | Notifications, clipboard, theme color lookup, throttle |

## Key design decisions

1. **`State:render()` is a swappable stub.** The state module defines
   `State:render()` as a no-op. `render.show()` replaces it with the real
   renderer, which breaks the circular dependency between state changes and
   the rendering module.

2. **Lazy `require` across modules.** `render.lua` requires `palette.lua`, and
   `palette.lua` requires `init.lua`, only inside functions, which avoids load
   time cycles.

3. **Highlight namespaces instead of global groups for per-cell colors.**
   A change of a global highlight group makes Neovim redraw every window on the
   screen. The picker defines about 900 per-cell groups (color field, sliders,
   hue bar, swatches), so the old code redrew all windows on every key press.
   These groups now live in `highlights.ns`, which only Chroma windows use
   (`nvim_win_set_hl_ns`), and a spec cache skips groups that did not change.
   A window namespace replaces `'winhighlight'`, so the namespace also links
   `Normal`, `FloatBorder`, `FloatTitle`, and so on to the `Chroma*` groups.

   Namespace groups have one weak point. Neovim keeps all highlight attributes
   in one table of 65535 entries, and each hue step adds new entries. When the
   table is full, Neovim clears it and computes the global groups again, but
   namespace groups keep their old attribute ids. The picker then shows
   `Normal` or random colors, and the spec cache keeps unchanged groups (the
   hue bar, the RGB sliders) wrong. A sentinel group in `highlights.ns`
   detects the rebuild at the end of each redraw. The repair then fills the
   table to force one more rebuild, because only a rebuild clears the cache of
   combined attributes that Neovim made with the stale ids. After that, it
   defines every cached group again.

4. **A separate namespace for the source window.** The swatch after the target
   changes on every color change. While the picker is open, the source window
   uses `highlights.editor_ns`, which only holds that swatch group, so a color
   change does not redraw other windows. A source window that already has a
   namespace (from `'winhighlight'` or a plugin) keeps it, and the swatch then
   uses the global `ChromaEditorSwatchLive`. That internal name keeps the
   user's `ChromaEditorSwatch` definition unchanged.

5. **Theme groups use `default = true`.** Colorschemes run `:hi clear`, which
   removes the `Chroma*` groups; the `ColorScheme` autocmd defines them again.
   With `default = true`, groups that the user or the colorscheme defined win.

6. **The target range is an extmark.** `State` tracks the replaced range with
   an extmark (`right_gravity = false`, `end_right_gravity = true`), so the live
   preview follows the text when something else edits the line. An empty range
   means the target was deleted (deleting its line leaves an empty range at the
   start of the next line), and then nothing is written. `invalidate = true`
   cannot be used for the target: the picker's own full-range write would flag
   the mark. Without a target, the insert position is a zero-width extmark with
   `invalidate = true`. The picker writes to the buffer only after the first
   change of color or format; cancel restores the original text and clears
   `'modified'` when only the picker changed the buffer (checked with
   `b:changedtick`).

7. **Wrapper targets keep their argument order.** For `Color(r, g, b, a)` and
   bare tuples only the arguments are replaced (`replace_mode = "args"`), and
   `State:formats()` limits the formats to the same family (`rgb`/`rgba`, or
   `argb`), so a format change cannot write `Color(#ff8000)`. A bare tuple
   keeps its detected format: color detection ignores bare 3-tuples, so
   switching `(217, 217, 217, 0.5)` to `rgb` would make it undetectable.

8. **Floats give focus back.** When a float closes, Neovim moves focus to the
   previous window or to the first window of the tab page. After nested floats
   (picker → palette → prompt) that is often the wrong window, so each
   `ChromaWindow` stores the window that was current when it opened and moves
   focus back to it on close — but only when the closing window or one of its
   panes had focus, so a close started elsewhere does not take focus away.

9. **One prompt implementation.** `vim.ui.input` providers often open floats
   with the default z-index (50), below the backdrop (69) and the picker (70).
   `input.lua` draws its own prompt at z-index 100. In Insert mode, `<cr>` and
   `<esc>` call `:stopinsert` and close the prompt on the following
   `InsertLeave`: that event comes after Insert mode moved the cursor and
   before keys that are already queued (a macro, pasted input), so those keys
   reach the window that gets focus back. A `vim.schedule` close would run
   after the queued keys. To start Insert mode, the prompt puts
   `<Cmd>lua require('chroma.input')._start_insert(win)<CR>` at the front of
   the typeahead: `:startinsert!` called directly has no effect when a prompt
   opens from another prompt's `InsertLeave` (save to palette asks twice). The
   queued call runs `:startinsert!` only while the prompt window is still the
   current window. A prompt can close before the call runs (for example from a
   script), and a plain queued `A` would then start Insert mode in the window
   that got focus back. When the prompt window is closed some other way
   (`:q`), the callback gets `nil` on a `vim.schedule`, after the close and the
   focus change.

10. **Store matching uses the color key first.** Items from `store.items()` carry
    an index, but the list can change before an action runs (for example, a copy
    moves a color to the top of the recents). `store.lua` matches on the color
    key and uses the index only to choose between duplicates.

11. **Palette panes are synced by hand.** `'scrollbind'` and `'cursorbind'`
    bind every window that has them set, including the user's diff windows, so
    the panes use neither. `CursorMoved`, `CursorMovedI` and `WinScrolled`
    handlers copy the row and the top line from the pane that moved.

## Tests

`tests/run.lua` runs headless (see the README). Keys are sent with
`nvim_feedkeys(keys, "x", false)`, which runs them synchronously but does not
fire `CursorMoved`; tests fire that event themselves where needed.
`vim.wait()` does not process keys queued with `nvim_input()`.
