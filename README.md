# panes-in-sync.wezterm

Synchronized input and pane management for [WezTerm](https://wezterm.org).

- **Sync input per tab.** Every key you type goes to all panes of the tab, like MobaXterm MultiExec or tmux `synchronize-panes`.
  - Each sync session gets its own color, unique across windows. The color shows in the window border, the split lines, a `⟳` tab mark and a SYNC badge in the status bar.
  - Exclude a pane while syncing (it gets a tinted background).
  - The mouse wheel scrolls all synced panes together.
  - Typed keys jump every pane back to the bottom.
  - While sync is on, the command palette key opens a sync-safe command list.
- **Pane mover.** One filterable list to:
  - send this pane to a new tab, a new window or another window;
  - bring any pane next to this one, on the side you pick;
  - gather the tabs on the right into this tab.
- **Layouts for the panes of a tab:**
  - two columns (3 → 1+2, 4 → 2×2, 5 → 2+3)
  - side by side
  - stacked
  - grid
  - main on the left
  - main on top
  - **disband**: every other pane to its own tab
- **Zoom indicator.** When a pane is zoomed (it hides the other panes of its tab), the tab gets a 󰊓 mark and the status bar a `ZOOM 1/4` badge (1 of 4 panes visible).
- **Status-bar notices.** Short messages appear in the right status bar; macOS blocks WezTerm's toast notifications.
- **Inactive-pane dimming**, so the focused pane stands out (optional).

> **Keyboard layout:** sync has to know which characters your keyboard
> types, so it comes with layout presets (`turkish_q_pc`, `us`). On macOS it
> detects the active layout by itself. Other layouts can be added as a custom
> table; see [Keyboard layouts](#keyboard-layouts).

## Install

```lua
local wezterm = require 'wezterm'
local config = wezterm.config_builder()
local pis = wezterm.plugin.require('https://github.com/agergec/panes-in-sync.wezterm')

-- ... your config, including config.keys ...

-- Call this LAST: the sync key table is built from the final config.keys,
-- so your own SendString / paste bindings are mirrored too.
pis.apply_to_config(config, {
  extra_palette_entries = {},   -- your own command palette entries
  refresh_status = nil,         -- function(window, pane) that redraws your status
})

return config
```

WezTerm lets only one handler set the tab title and the right status. So
the plugin gives you helper functions to call from the handlers you already have:

```lua
wezterm.on('format-tab-title', function(tab, tabs, panes, cfg, hover, max_width)
  local mark, width = pis.tab_mark(tab.tab_id) -- zoom / '⟳ ' cells and their width, or nil
  if not mark then
    return nil
  end
  table.insert(mark, { Text = wezterm.truncate_right(tab.active_pane.title, max_width - width) })
  return mark
end)

wezterm.on('update-right-status', function(window, pane)
  pis.reconcile(window, pane)                -- follow tab switches
  local cells = pis.status_cells(window, pane) -- notice + ZOOM + SYNC badges
  table.insert(cells, { Text = ' ' .. window:active_workspace() .. ' ' })
  window:set_right_status(wezterm.format(cells))
end)
```

If you change `window:set_config_overrides()` yourself, for example in a
light/dark toggle, call `pis.after_overrides_change(window)` afterwards. An
override change clears WezTerm's key table stack.

## Keys (defaults)

| macOS | Windows / Linux | Action |
|---|---|---|
| `Cmd+Shift+E` | `Ctrl+Shift+E` | Sync input on/off for this tab |
| `Cmd+Shift+X` | `Ctrl+Shift+O` | While syncing: exclude / include this pane |
| `Cmd+Shift+J` | `Ctrl+Shift+J` | Pane mover: send / bring / gather / layouts |
| `Cmd+Shift+P` | `Ctrl+Shift+P` | Command palette (sync-safe list while syncing) |

On Windows and Linux, `Cmd` is the Super/Windows key, which the desktop often
takes, so Ctrl+Shift is the default there. Exclude uses O because
`Ctrl+Shift+X` is WezTerm's copy mode.

The palette also has the layouts, gather, disband, pane rotation and swap.

To have the ZOOM badge appear at once instead of on the next status tick,
bind your zoom key to `pis.actions.zoom_toggle` instead of
`TogglePaneZoomState`:

```lua
{ key = 'Enter', mods = 'CMD|SHIFT', action = pis.actions.zoom_toggle },
```

## Options

| Option | Default | |
|---|---|---|
| `layout` | `'auto'` | `'auto'`, `'turkish_q_pc'`, `'us'` or a custom table |
| `sync_toggle_key` | `{ key = 'E', mods = 'CMD\|SHIFT' }` | |
| `sync_exclude_key` | `{ key = 'X', mods = 'CMD\|SHIFT' }` | |
| `pane_move_key` | `{ key = 'J', mods = 'CMD\|SHIFT' }` | |
| `command_palette_key` | `{ key = 'P', mods = 'CMD\|SHIFT' }` | existing binding is redirected, or added |
| `sync_mouse_wheel` | `true` | wheel scrolls all synced panes |
| `command_palette` | `true` | register `augment-command-palette` |
| `extra_palette_entries` | `{}` | your entries, listed between the Sync and Pane groups |
| `inactive_pane_hsb` | `{ saturation = 0.7, brightness = 0.65 }` | `false` keeps yours |
| `refresh_status` | `nil` | `function(window, pane)` for immediate status redraws |

Also exported: `pis.actions` (`sync_toggle`, `sync_exclude_toggle`,
`pane_move`, `gather_right`, `layout_picker`, `zoom_toggle`), `pis.apply_layout(window,
pane, kind, gather_right)`, `pis.notice(window, text)`,
`pis.palette_entries(extra)` and `pis.palette_only_entries()`.

## Platforms

| | macOS | Linux | Windows |
|---|---|---|---|
| Status | tested daily | untested | untested |
| Pane tools run `wezterm cli` via | `/bin/sh` | `/bin/sh` | a temporary `.cmd` file (`cmd.exe`) |
| Layout auto-detection | input source (`defaults`) | `setxkbmap -query` (X11 / XWayland) | none, set `layout` |
| AltGr characters | Option | AltGr (no modifier) | AltGr = Ctrl+Alt, bound too |

Linux and Windows support is written from WezTerm's documented behavior and
checked in a simulation, not on real machines yet. Reports and fixes are
welcome. If a pane tool does nothing, look in
`<home>/.local/share/wezterm/pane-move-error.log`, or
`$XDG_RUNTIME_DIR/wezterm/` on Linux.

### Known limitation: mux domains (`wezterm connect unix`, SSH/TLS domains)

The pane tools (send, bring, gather, disband, layouts) don't work reliably
when the GUI is attached to a multiplexer domain, for example when you use
persistent sessions with `default_gui_startup_args = { 'connect', 'unix' }`.

- After a GUI restart, the GUI and the mux server number panes differently.
- WezTerm doesn't translate a moved pane's id, so the move fails with "pane N not found".
- Even with the right ids, a move between tabs leaves a stale tab in the GUI.

These are WezTerm client-domain issues. Sync input, rotate and swap still
work. With panes owned by the GUI itself (the default local domain),
everything works.

## Keyboard layouts

WezTerm has no "any key" hook, so sync binds every character your keyboard
can type. Which characters those are depends on the layout:

| Preset | Layout |
|---|---|
| `turkish_q_pc` | macOS Turkish-QWERTY-PC: ç ğ ı ö ş ü, Shift+i = İ, Option characters `@ € { [ ] } ~ …` |
| `us` | macOS US / ABC. Option composes accented characters (å ∫ …), which are not mirrored |

`layout = 'auto'` (the default) reads the active layout at config load:
the input source on macOS, `setxkbmap -query` on Linux (`us`, and plain `tr`
→ `turkish_q_pc`). It falls back to `us` when the layout has no preset, and
always on Windows. The config has to be reloaded after you switch layouts. The lookup
runs on every config load, and `wezterm cli` calls load the config too. So
once you know your layout, set it explicitly:

```lua
pis.apply_to_config(config, { layout = 'turkish_q_pc' })
```

For any other layout, pass a table with the same fields as the presets in
`plugin/init.lua` (`SYNC_LAYOUTS`); missing fields count as empty:

```lua
pis.apply_to_config(config, {
  layout = {
    unshifted = 'abcdefghijklmnopqrstuvwxyzäöü0123456789...',  -- no modifier
    capitals  = 'ABCDEFGHIJKLMNOPQRSTUVWXYZ',                   -- WezTerm drops their SHIFT
    shifted   = 'ÄÖÜ!"§$%&/()=?...',                             -- Shift characters
    option    = '@€{[]}\\~|',                                    -- Option / AltGr characters
    meta      = { 'b', 'f', 'd', '.' },                          -- left-Option readline keys
    physical  = {},                                              -- { key, mods, send } pins
  },
})
```

Only bind a character with a modifier when your layout never types it
without one. WezTerm also matches the raw unmodified key, so a binding such
as `','` + SHIFT would catch `;` on a layout where Shift+, types `;`.
Pull requests with presets for more layouts are welcome.

## How it works

- **Sync** is a key table that binds every key worth mirroring. Each binding re-sends the key to every pane of the tab with `SendKey`, so each pane encodes it for its own mode (vim, bracketed paste, …). WezTerm has no "any key" hook, so a key that isn't in the table reaches only the focused pane.
- **Pane moves and layouts** run `wezterm cli split-pane --move-pane-id` / `move-pane-to-new-tab` against the GUI's own socket, as one background script, so the GUI never blocks.

## Credits

**Authors**

- **Ahmet Gökalp Ergeç** ([@agergec](https://github.com/agergec)): idea, design, daily testing on macOS
- **Claude** (Anthropic's AI assistant): pair programmer for the implementation, testing and docs; credited as co-author on the commits

**Ideas this plugin builds on**

- **[tmux](https://github.com/tmux/tmux)**:
  - `synchronize-panes` (typing into all panes of a window)
  - `join-pane` / `break-pane` (the pane mover)
  - `select-layout` (`even-horizontal`, `even-vertical`, `main-vertical`, `main-horizontal`, `tiled`), the model for the layouts here
- **MobaXterm MultiExec** and **iTerm2 Broadcast Input**: the "type once, run everywhere" workflow for admin work across many hosts.
- **[sync-panes.wez](https://github.com/annie444/sync-panes.wez)** by Analetta Ehler: an earlier WezTerm plugin for synchronized input. It was studied before this one was written, and it shaped the key-table approach. panes-in-sync is an independent implementation, written for non-US keyboard layouts; no code was copied.
- **WezTerm** by Wez Furlong: `wezterm cli split-pane --move-pane-id`, key tables and `InputSelector` make the rest possible.

## License

MIT, see [LICENSE](LICENSE).
