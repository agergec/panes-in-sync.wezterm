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
- **Status-bar notices.** Short messages appear in the right status bar; macOS blocks WezTerm's toast notifications.
- **Inactive-pane dimming**, so the focused pane stands out (optional).

> **Keyboard layout:** the sync key list is currently built for the macOS
> **Turkish-QWERTY-PC** layout. A `layout` option with presets (Turkish,
> US, …) and auto-detection is planned.

## Install

```lua
local wezterm = require 'wezterm'
local config = wezterm.config_builder()
local pis = wezterm.plugin.require('https://github.com/<user>/panes-in-sync.wezterm')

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
  local mark = pis.tab_mark(tab.tab_id)      -- '⟳ ' cells or nil
  if not mark then
    return nil
  end
  table.insert(mark, { Text = wezterm.truncate_right(tab.active_pane.title, max_width - 2) })
  return mark
end)

wezterm.on('update-right-status', function(window, pane)
  pis.reconcile(window, pane)                -- follow tab switches
  local cells = pis.status_cells(window, pane) -- notice + SYNC badge
  table.insert(cells, { Text = ' ' .. window:active_workspace() .. ' ' })
  window:set_right_status(wezterm.format(cells))
end)
```

If you change `window:set_config_overrides()` yourself, for example in a
light/dark toggle, call `pis.after_overrides_change(window)` afterwards. An
override change clears WezTerm's key table stack.

## Keys (defaults)

| Key | Action |
|---|---|
| `Cmd+Shift+E` | Sync input on/off for this tab |
| `Cmd+Shift+X` | While syncing: exclude / include this pane |
| `Cmd+Shift+J` | Pane mover: send / bring / gather / layouts |
| `Cmd+Shift+P` | Command palette (sync-safe list while syncing) |

The palette also has the layouts, gather, disband, pane rotation and swap.

## Options

| Option | Default | |
|---|---|---|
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
`pane_move`, `gather_right`, `layout_picker`), `pis.apply_layout(window,
pane, kind, gather_right)`, `pis.notice(window, text)`,
`pis.palette_entries(extra)` and `pis.palette_only_entries()`.

## How it works

- **Sync** is a key table that binds every key worth mirroring. Each binding re-sends the key to every pane of the tab with `SendKey`, so each pane encodes it for its own mode (vim, bracketed paste, …). WezTerm has no "any key" hook, so a key that isn't in the table reaches only the focused pane.
- **Pane moves and layouts** run `wezterm cli split-pane --move-pane-id` / `move-pane-to-new-tab` against the GUI's own socket, as one background script, so the GUI never blocks.

## Prior art

Synchronized input follows the idea of tmux's `synchronize-panes` and
iTerm2's Broadcast Input. [sync-panes.wez](https://github.com/annie444/sync-panes.wez)
by Analetta Ehler is another WezTerm plugin for the same thing. This plugin is
an independent implementation, written for non-US keyboard layouts such as
Turkish-QWERTY-PC.

## License

MIT, see [LICENSE](LICENSE).
