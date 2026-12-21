--[[
═══════════════════════════════════════════════════════════════════════════════
  panes-in-sync.wezterm
═══════════════════════════════════════════════════════════════════════════════
  Synchronized input and pane management for WezTerm.

  • Sync input per tab (MobaXterm MultiExec / tmux synchronize-panes): every
    key typed goes to all panes of the tab. Each sync session gets its own
    color, unique across windows (tab title, split lines, SYNC status
    badge; optional window border and ⟳ tab mark). Exclude a pane while
    syncing (key or Cmd+Shift+click), or start sync on chosen panes only (the
    same key / click with sync off);
    the mouse wheel scrolls all synced panes; typed keys jump every pane to the
    bottom. A sync-safe command picker (pane swap included) replaces the
    command palette while sync is on.
  • Pane mover: send this pane to a new tab / window, bring any pane next
    to this one, gather the tabs on the right into this tab.
  • Layouts for the panes of a tab: two columns, side by side, stacked, grid,
    main left, main top; disband a tab into one tab per pane.
  • Compare a file in two panes (servers reachable only interactively):
    base64 between marker lines, read back from the panes, diffed locally.
  • Tab marks: a grid (or the boxed pane count) in front of the title
    of tabs with 2+ panes, a focus icon for a zoomed tab, the session color for a synced tab.
  • Status-bar notices (macOS blocks WezTerm's toast notifications).
  • Stronger dimming of inactive panes (optional).

  Keyboard layout: option `layout` (auto-detect on macOS, presets
  turkish_q_pc and us, or a custom table), see SYNC_LAYOUTS.

  Usage (wezterm.lua), AFTER config.keys is complete:
    local pis = require 'panes-in-sync'   -- or wezterm.plugin.require("https://github.com/agergec/panes-in-sync.wezterm")
    pis.apply_to_config(config, {
      extra_palette_entries = { ... },     -- your own palette entries
      refresh_status = function(window, pane) ... end,
    })
  and wire the hooks your config already owns (only one handler can set the
  tab title / right status):
    format-tab-title     -> pis.tab_mark(tab.tab_id)   (cells or nil)
    update-right-status  -> pis.reconcile(window, pane) and
                            pis.status_cells(window, pane)
    after set_config_overrides (e.g. a theme toggle)
                         -> pis.after_overrides_change(window)

  License: MIT. See README.md.
═══════════════════════════════════════════════════════════════════════════════
]]

local wezterm = require 'wezterm'
local action = wezterm.action
local mux = wezterm.mux

local M = {}

-- The user's config table, set by M.apply_to_config. Functions below read
-- it when they run (key bindings, color scheme, tab index base...).
local config = {}

-- Event emitted after a config override change to re-tint excluded panes
local REPAINT_EVENT = 'panes-in-sync.repaint-excluded'

-- Platform: shortcut defaults, keyboard layout detection and how the pane
-- tools run `wezterm cli` differ per OS
local IS_MAC = wezterm.target_triple:find('apple') ~= nil
local IS_WINDOWS = wezterm.target_triple:find('windows') ~= nil
local IS_LINUX = not IS_MAC and not IS_WINDOWS

-- Immediate status refresh supplied by the user's config (opts.refresh_status);
-- without it the status catches up on the next status tick.
local refresh_status_fn = nil
local function refresh_status(window, pane)
  if not refresh_status_fn then
    return
  end
  local ok, err = pcall(refresh_status_fn, window, pane)
  if not ok then
    wezterm.log_error('panes-in-sync: refresh_status failed - ' .. tostring(err))
  end
end

-- Short tab title for pickers ("Tab 2 · vim")
local function tab_label(tab)
  local title = tab:get_title()
  if not title or title == '' then
    title = tab:active_pane():get_title()
  end
  -- Cut by cells, not bytes: a byte cut can split a multi-byte character
  -- (e.g. '·') and the invalid UTF-8 makes wezterm.truncate_right fail later.
  if wezterm.column_width(title) > 20 then
    title = wezterm.truncate_right(title, 19) .. '…'
  end
  return title
end

-- --- 1. STATUS-BAR NOTICES ---
-- Short notices in the right status bar ("This tab has only one pane", ...).
-- Replaces window:toast_notification, which macOS blocks for WezTerm (the
-- app is not allowed to post notifications). A notice stays NOTICE_SECONDS,
-- a newer one replaces it; per window, kept in this config instance only.
local NOTICE_SECONDS = 4
local status_notices = {} -- window id -> { text = ..., token = {} }

local function status_notice(window, text)
  local ok, err = pcall(function()
    local wid = window:window_id()
    local token = {}
    status_notices[wid] = { text = text, token = token }
    wezterm.log_info('status notice - window=' .. tostring(wid) .. ' text=' .. text)
    refresh_status(window, window:active_pane())
    wezterm.time.call_after(NOTICE_SECONDS, function()
      local n = status_notices[wid]
      if n and n.token == token then
        status_notices[wid] = nil
        pcall(function()
          refresh_status(window, window:active_pane())
        end)
      end
    end)
  end)
  if not ok then
    wezterm.log_error('status notice failed - text=' .. tostring(text) .. ' error=' .. tostring(err))
  end
end

-- --- 1b. ZOOM INDICATOR ---
-- A zoomed pane (TogglePaneZoomState) hides the other panes of its tab, and
-- WezTerm shows nothing for it. M.tab_mark adds a mark in front of the tab
-- title and M.status_cells a "ZOOM 1/4" badge (1 of 4 panes visible). Only
-- for tabs with 2+ panes: a single pane can't be zoomed in a visible way.
local ZOOM_GLYPH = wezterm.nerdfonts.md_image_filter_center_focus

-- Tabs with 2+ panes are easy to miss in the tab bar: M.tab_mark puts a grid
-- (or, as an option, the pane count) in front of their title. Option
-- pane_count_mark: 'grid' (default), 'count' (or true), false = zoom mark only.
local PANES_GLYPH = wezterm.nerdfonts.md_view_grid

local function pane_mark_mode_of(value)
  if value == false then
    return false
  elseif value == true or value == 'count' then
    return 'count'
  end
  if value ~= nil and value ~= 'grid' then
    wezterm.log_warn('panes-in-sync: unknown pane_count_mark "' .. tostring(value) .. '", using "grid"')
  end
  return 'grid'
end

-- Boxed digit for the pane count (2..9); 10 or more panes show the "9+" box.
-- A badge, so it does not read as part of the tab index next to it.
local function pane_count_glyph(count)
  if count > 9 then
    return wezterm.nerdfonts.md_numeric_9_plus_box
  end
  return wezterm.nerdfonts['md_numeric_' .. tostring(count) .. '_box']
end

-- Set by M.apply_to_config from the pane_count_mark, sync_tab_icon and
-- sync_border options
local pane_mark_mode = 'grid'
local sync_tab_icon_on = false
local sync_border_on = false
local sync_select_start_on = true

-- Pane count of a tab and whether one of its panes is zoomed; 0, false when
-- the tab is gone or the mux can't be asked
local function tab_pane_state(tab_id)
  local ok, count, zoomed = pcall(function()
    local tab = wezterm.mux.get_tab(tab_id)
    if not tab then
      return 0, false
    end
    local infos = tab:panes_with_info()
    for _, info in ipairs(infos) do
      if info.is_zoomed then
        return #infos, true
      end
    end
    return #infos, false
  end)
  if not ok then
    -- Not logged per call: format-tab-title runs for every tab on every repaint
    return 0, false
  end
  return count or 0, zoomed or false
end

-- Pane count of a zoomed tab, nil when the tab isn't zoomed (or is gone)
local function zoom_pane_count(tab_id)
  local count, zoomed = tab_pane_state(tab_id)
  if zoomed and count >= 2 then
    return count
  end
  return nil
end

-- Mark cells for a tab with `count` panes (bold, then ResetAttributes so the
-- title keeps the tab's colors), and their width in cells. Mode 'grid':
-- "<grid> " for 2+ panes, "<zoom> " instead when zoomed. 'count': "<boxed N> ",
-- "<zoom> <boxed N> " when zoomed. false: "<zoom> " for a zoomed tab only.
-- nil when there is nothing to mark.
local function pane_mark_cells(count, zoomed, mode)
  if (count or 0) < 2 then
    return nil
  end
  local text
  if mode == 'count' then
    text = pane_count_glyph(count) .. ' '
    if zoomed then
      text = ZOOM_GLYPH .. ' ' .. text
    end
  elseif zoomed then
    text = ZOOM_GLYPH .. ' '
  elseif mode == 'grid' then
    text = PANES_GLYPH .. ' '
  else
    return nil
  end
  return {
    { Attribute = { Intensity = 'Bold' } },
    { Text = text },
    'ResetAttributes',
  }, wezterm.column_width(text)
end

-- Zoom / unzoom, then redraw the status at once instead of on the next tick
local zoom_toggle = wezterm.action_callback(function(window, pane)
  window:perform_action(wezterm.action.TogglePaneZoomState, pane)
  local tab = window:active_tab()
  local tab_id = tab and tab:tab_id() or nil
  wezterm.log_info('zoom toggled - tab=' .. tostring(tab_id) .. ' pane=' .. tostring(pane:pane_id())
    .. ' zoomed_panes=' .. tostring(tab_id and zoom_pane_count(tab_id) or nil))
  refresh_status(window, pane)
end)


-- --- 2. SYNCHRONIZED INPUT (MobaXterm MultiExec / tmux synchronize-panes) ---
-- WezTerm has no "any key pressed" hook, so sync mode is a key table that
-- binds every key worth mirroring; each binding re-sends that key to every
-- pane of the active tab via SendKey (so each pane encodes it for its own
-- mode: vim's application cursor keys, bracketed paste, etc.).
--
-- Sync is per TAB (synced tab ids live in wezterm.GLOBAL.sync_tabs), but the
-- key table stack is per GUI window and WezTerm has no tab-switch event. So
-- the key table stays active while ANY tab of the window is synced, and every
-- key checks at press time whether the active tab is synced; if not, the key
-- goes to the focused pane only. Typing is therefore always routed right
-- immediately; only the colors / status catch up on the next status
-- tick (sync_reconcile, at most ~1s).
--
-- The characters to mirror depend on the keyboard layout (SYNC_LAYOUTS
-- below, option `layout`). WezTerm matches a key three times (physical, raw
-- unmodified key, then the produced character), so on Turkish-QWERTY-PC a
-- binding like ","+SHIFT or "q"+ALT would hijack ";" or "@" in the raw pass.
-- Modifier variants are therefore only bound for characters that are never
-- an unmodified key on that layout. Exception: the left-Option (Meta)
-- readline keys (`meta`); their right-Option characters (∫ ƒ ∂ ÷ ¬ ü ç ¥ on
-- Turkish) are then typed as Meta keys too, but only while a tab is synced.
-- Keys NOT in the table (dead-key compositions such as "â", Cmd shortcuts)
-- still reach the active pane only.
local SYNC_TABLE = 'sync_panes'

-- Keyboard layouts. Each preset lists what the sync key table binds:
--   unshifted  characters typed without modifiers         -> bound with NONE
--   capitals   ASCII capitals (WezTerm drops their SHIFT)   -> bound with NONE
--   shifted    other Shift characters                      -> NONE and SHIFT
--   physical   { key, mods, send } pinned in the physical pass, where WezTerm's
--              own case folding would send the wrong character
--   option     Option / AltGr characters                   -> NONE and ALT
--   meta       left-Option (Meta) readline keys            -> ALT, sent as ALT
-- A custom layout is a table with the same fields (missing fields = empty).
local SYNC_LAYOUTS = {
  -- macOS Turkish-QWERTY-PC
  turkish_q_pc = {
    unshifted = 'abcdefghijklmnopqrstuvwxyzçğıöşü0123456789"*-,.<',
    capitals = 'ABCDEFGHIJKLMNOPQRSTUVWXYZ',
    shifted = "ÇĞÖŞÜİé!'^+%&/()=?_;:>",
    -- Shift+i is "İ", but WezTerm folds a raw i+SHIFT to "I"; the physical
    -- pass runs first, so pin the keys there: the i/İ key sits at the US
    -- Quote position, the ı/I key at the US I position.
    physical = {
      { key = 'phys:Quote', mods = 'SHIFT', send = 'İ' },
      { key = 'phys:I', mods = 'SHIFT', send = 'I' },
    },
    option = '@#$£€½{[]}\\|~`¨´',
    -- Opt+B/F word back/forward, Opt+D delete word, Opt+. last argument,
    -- Opt+U/L/C upper/lower/capitalize word, Opt+Y yank-pop. Not bound:
    -- letters whose right-Option character is needed (q=@ e=€ t=₺ n=~ h=^
    -- g=ğ o=ö ı=i).
    meta = { 'b', 'f', 'd', '.', 'u', 'l', 'c', 'y' },
  },
  -- macOS US / ABC (ANSI). Option composes accented characters (å ∫ ç ...),
  -- which are not mirrored; left Option works as Meta for the readline keys.
  us = {
    unshifted = "abcdefghijklmnopqrstuvwxyz0123456789`-=[]\\;',./",
    capitals = 'ABCDEFGHIJKLMNOPQRSTUVWXYZ',
    shifted = '~!@#$%^&*()_+{}|:"<>?',
    physical = {},
    option = '',
    meta = { 'b', 'f', 'd', '.', 'u', 'l', 'c', 'y' },
  },
}

-- macOS input source id -> preset (option layout = 'auto')
local SYNC_LAYOUT_BY_MACOS_ID = {
  ['com.apple.keylayout.Turkish-QWERTY-PC'] = 'turkish_q_pc',
  ['com.apple.keylayout.US'] = 'us',
  ['com.apple.keylayout.ABC'] = 'us',
}

-- Current macOS keyboard layout id, nil when unknown / not macOS
local function macos_layout_id()
  if not IS_MAC then
    return nil
  end
  local ok, success, stdout, stderr = pcall(wezterm.run_child_process, {
    '/usr/bin/defaults', 'read', 'com.apple.HIToolbox', 'AppleCurrentKeyboardLayoutInputSourceID',
  })
  if not ok or not success then
    wezterm.log_warn('panes-in-sync: keyboard layout detection failed - '
      .. tostring(ok and stderr or success))
    return nil
  end
  return (stdout or ''):gsub('%s+$', '')
end

-- Linux (X11 / XWayland): `setxkbmap -query` -> preset, nil when unknown
local SYNC_LAYOUT_BY_XKB = {
  ['us'] = 'us',
  ['tr'] = 'turkish_q_pc', -- plain "tr" is Turkish Q; variants (f, alt...) are not
}

local function linux_layout_preset()
  local ok, success, stdout = pcall(wezterm.run_child_process, { 'setxkbmap', '-query' })
  if not ok or not success then
    wezterm.log_warn('panes-in-sync: setxkbmap -query failed, cannot detect the keyboard layout')
    return nil, nil
  end
  local layout = (stdout or ''):match('layout:%s*([^,%s]+)')
  local variant = (stdout or ''):match('variant:%s*([^,%s]*)')
  local id = tostring(layout) .. ((variant and variant ~= '') and ('(' .. variant .. ')') or '')
  if variant and variant ~= '' then
    return nil, id
  end
  return SYNC_LAYOUT_BY_XKB[layout or ''], id
end

-- Resolve option `layout` ('auto', a preset name or a custom table) into a
-- layout table; unknown / undetectable layouts fall back to 'us'.
local function sync_resolve_layout(layout)
  if type(layout) == 'table' then
    wezterm.log_info('panes-in-sync: keyboard layout = custom table')
    return layout
  end
  local name = layout or 'auto'
  if name == 'auto' then
    local id = nil
    if IS_MAC then
      id = macos_layout_id()
      name = id and SYNC_LAYOUT_BY_MACOS_ID[id] or nil
    elseif IS_LINUX then
      name, id = linux_layout_preset()
    else
      -- Windows: no detection; set the `layout` option
      name = nil
      id = 'windows (not detected)'
    end
    if not name then
      wezterm.log_warn('panes-in-sync: keyboard layout ' .. tostring(id)
        .. ' has no preset, using "us". Set the `layout` option (a preset name or a custom table)')
      name = 'us'
    end
    wezterm.log_info('panes-in-sync: keyboard layout auto-detected - id=' .. tostring(id) .. ' preset=' .. name)
  end
  local preset = SYNC_LAYOUTS[name]
  if not preset then
    wezterm.log_error('panes-in-sync: unknown keyboard layout "' .. tostring(name) .. '", using "us"')
    return SYNC_LAYOUTS.us
  end
  return preset
end

-- Synced tab ids -> color slot. Tab ids are never reused, so an entry of a
-- closed tab can never match again; sync_free_slot drops such entries so
-- their colors become free for new sessions.
local function sync_tabs()
  return wezterm.GLOBAL.sync_tabs or {}
end

local function sync_tab_is_on(tab)
  return tab ~= nil and sync_tabs()[tostring(tab:tab_id())] ~= nil
end

-- Session colors: every synced tab gets a color slot, and a new session takes
-- the first slot no other synced tab uses. wezterm.GLOBAL is shared by all
-- windows of this WezTerm process, so two sessions in different windows get
-- different colors too (a separate wezterm-gui process has its own GLOBAL).
-- `ansi` indexes the color scheme's ansi list (1-based, 2 = red), `name` is
-- the matching palette name for tab bar / status formatting, so every color
-- follows the light/dark theme.
local SYNC_COLORS = {
  { ansi = 2, name = 'Maroon' }, -- red
  { ansi = 5, name = 'Navy' },   -- blue
  { ansi = 3, name = 'Green' },  -- green
  { ansi = 4, name = 'Olive' },  -- yellow
  { ansi = 6, name = 'Purple' }, -- purple
  { ansi = 7, name = 'Teal' },   -- cyan
}

-- True when the tab still exists (in this GUI's mux)
local function sync_tab_exists(key)
  local id = tonumber(key)
  if not id then
    return false
  end
  local ok, tab = pcall(wezterm.mux.get_tab, id)
  return ok and tab ~= nil
end

-- First slot not used by any synced tab; when all are taken, cycle.
-- Entries of closed tabs (a tab closed while it was synced) are removed from
-- `set` first, so their colors are reused; the caller stores `set` back.
local function sync_free_slot(set)
  local closed = {}
  for k, _ in pairs(set) do
    if not sync_tab_exists(k) then
      table.insert(closed, k)
    end
  end
  for _, k in ipairs(closed) do
    set[k] = nil
    wezterm.log_info('sync color freed - closed tab=' .. tostring(k))
  end
  local used = {}
  local count = 0
  for k, _ in pairs(set) do
    -- GLOBAL tables yield wrapped values from pairs(); index to get the number
    local v = set[k]
    if type(v) == 'number' then
      used[v] = true
    end
    count = count + 1
  end
  for i = 1, #SYNC_COLORS do
    if not used[i] then
      return i
    end
  end
  return (count % #SYNC_COLORS) + 1
end

local function sync_set_tab(tab, on)
  local set = sync_tabs()
  local key = tostring(tab:tab_id())
  if on then
    if type(set[key]) ~= 'number' then
      set[key] = sync_free_slot(set)
    end
  else
    set[key] = nil
  end
  -- Reassign the whole table so the GLOBAL proxy stores the change
  wezterm.GLOBAL.sync_tabs = set
  if on then
    wezterm.log_info('sync color assigned - tab=' .. key .. ' slot=' .. tostring(set[key]))
  end
end

-- Color slot of a synced tab, nil when not synced. Entries written before
-- color slots existed (value true, kept across a config reload) get a slot now.
local function sync_tab_slot(tab_id)
  local key = tostring(tab_id)
  local set = sync_tabs()
  local v = set[key]
  if v == nil then
    return nil
  end
  if type(v) ~= 'number' then
    set[key] = nil
    v = sync_free_slot(set)
    set[key] = v
    wezterm.GLOBAL.sync_tabs = set
    wezterm.log_info('sync color assigned (legacy entry) - tab=' .. key .. ' slot=' .. tostring(v))
  end
  return v
end

local function sync_color_entry(slot)
  return SYNC_COLORS[slot] or SYNC_COLORS[1]
end

-- ansi list per scheme name ('' = no color_scheme set); get_builtin_schemes()
-- builds a large table, so it runs once per scheme, not on every status tick
local sync_scheme_ansi = {}

-- Concrete color string of a slot in the window's current scheme (for the
-- split lines and window border, which take no palette names)
local function sync_slot_color(window, slot)
  local overrides = window:get_config_overrides() or {}
  local scheme = overrides.color_scheme or config.color_scheme or ''
  local ansi = sync_scheme_ansi[scheme]
  if ansi == nil then
    local ok, result = pcall(function()
      local builtin = scheme ~= '' and wezterm.color.get_builtin_schemes()[scheme] or nil
      if builtin then
        return builtin.ansi
      end
      -- The user's own scheme or colors; with neither, WezTerm's defaults
      local palette = window:effective_config().resolved_palette
      return palette and palette.ansi or wezterm.color.get_default_colors().ansi
    end)
    if ok and result then
      ansi = result
    else
      wezterm.log_warn('sync color: scheme lookup failed, using fallback - scheme=' .. tostring(scheme)
        .. ' error=' .. tostring(result))
      ansi = false
    end
    sync_scheme_ansi[scheme] = ansi
  end
  local entry = sync_color_entry(slot)
  if ansi and ansi[entry.ansi] then
    return ansi[entry.ansi]
  end
  return 'red'
end

-- True when the window's ACTIVE tab is synced
local function sync_is_on(window)
  return sync_tab_is_on(window:active_tab())
end

local function sync_window_has_synced_tab(window)
  for _, t in ipairs(window:mux_window():tabs()) do
    if sync_tab_is_on(t) then
      return true
    end
  end
  return false
end

-- Panes excluded from sync (CMD+SHIFT+X), keyed by pane id. Kept in
-- wezterm.GLOBAL so a config reload does not forget them; cleared when sync
-- is turned off. Pane ids are never reused, so closed panes need no cleanup.
local function sync_excluded()
  return wezterm.GLOBAL.sync_excluded or {}
end

local function sync_is_excluded(p)
  return sync_excluded()[tostring(p:pane_id())] == true
end

local function sync_set_excluded(p, excluded)
  local set = sync_excluded()
  set[tostring(p:pane_id())] = excluded or nil
  -- Reassign the whole table so the GLOBAL proxy stores the change
  wezterm.GLOBAL.sync_excluded = set
end

-- Excluded panes get a red-tinted background so they stand out (WezTerm has
-- no per-pane colors in the config). The tint is the window's background
-- mixed with its scheme's red, so it follows the light/dark theme. It is set
-- with the terminal's own "set background" sequence (OSC 11; OSC 111 resets
-- it): injected straight into the terminal for local panes, written to the
-- pane's tty for mux (unix domain) panes, where inject_output does not work.
-- A program that resets the terminal (`reset`) clears the tint; toggling
-- the exclusion off and on brings it back.
-- A color sequence gives the pane a palette of its own, copied from the
-- config at that moment, and WezTerm draws the split lines in the ACTIVE
-- pane's palette. So a tinted (or once tinted) pane froze the split color:
-- the sync color vanished as soon as such a pane got the focus. Hence every
-- paint starts with OSC 104 (no colors listed = drop the pane's own palette,
-- follow the config again), and the excluded panes are painted again after
-- each split color change (sync_reconcile emits REPAINT_EVENT). Side effect:
-- colors a program in the pane set itself are reset too.
local SYNC_TINT_MIX = 0.28

local function sync_tint_color(window)
  local ok, color = pcall(function()
    local pal = window:effective_config().resolved_palette
    local br, bg, bb = wezterm.color.parse(pal.background):srgba_u8()
    local rr, rg, rb = wezterm.color.parse(pal.ansi[2]):srgba_u8()
    local function mix(a, b)
      return math.floor(a * (1 - SYNC_TINT_MIX) + b * SYNC_TINT_MIX + 0.5)
    end
    return string.format('#%02x%02x%02x', mix(br, rr), mix(bg, rg), mix(bb, rb))
  end)
  if ok and color then
    return color
  end
  wezterm.log_warn('sync tint: palette lookup failed, using fallback - ' .. tostring(color))
  return '#4a1c1c'
end

local function sync_paint(window, p, excluded)
  local seq
  if excluded then
    seq = '\27]104\27\\\27]11;' .. sync_tint_color(window) .. '\27\\'
  else
    seq = '\27]104\27\\\27]111\27\\'
  end
  local ok, err = pcall(function()
    if p:get_domain_name() == 'local' then
      p:inject_output(seq)
      return
    end
    local tty = p:get_tty_name()
    if not tty or tty == '' then
      error('no tty name for pane')
    end
    local f = assert(io.open(tty, 'w'))
    f:write(seq)
    f:close()
  end)
  if not ok then
    wezterm.log_warn('sync tint: could not paint pane=' .. tostring(p:pane_id())
      .. ' excluded=' .. tostring(excluded) .. ' - ' .. tostring(err))
  end
end

-- After a theme change, re-tint the excluded panes of the window in the new
-- theme's colors (M.after_overrides_change emits it; waits for the new palette).
wezterm.on(REPAINT_EVENT, function(window)
  wezterm.time.call_after(0.3, function()
    pcall(function()
      for _, tab in ipairs(window:mux_window():tabs()) do
        for _, p in ipairs(tab:panes()) do
          if sync_is_excluded(p) then
            sync_paint(window, p, true)
          end
        end
      end
    end)
  end)
end)

-- Panes that receive a mirrored key: the tab's non-excluded panes, or only
-- the focused pane when the active tab is not synced, an overlay (SSH
-- selector, command palette, search) has the focus, the pane is zoomed
-- (CMD+SHIFT+ENTER) or the focused pane is itself excluded. tab:panes()
-- lists hidden panes of a zoomed tab too, so check is_zoomed.
local function sync_targets(window, pane)
  local tab = window:active_tab()
  if not tab or not sync_tab_is_on(tab) then
    return { pane }
  end
  local infos = tab:panes_with_info()
  local panes, found = {}, false
  for _, info in ipairs(infos) do
    if info.is_zoomed then
      return { pane }
    end
    if not sync_is_excluded(info.pane) then
      table.insert(panes, info.pane)
    end
    if info.pane:pane_id() == pane:pane_id() then
      found = true
    end
  end
  if found and not sync_is_excluded(pane) then
    return panes
  end
  return { pane }
end

-- Sync-safe swap. WezTerm's pane picker (PaneSelect) is a modal: while the
-- sync key table is active it catches every key, so the picker's labels can't
-- be typed. WezTerm has no Lua or CLI call that swaps two panes, so:
--   2 panes: rotating them IS the swap, sync stays on.
--   3+ panes: sync input pauses (key table cleared, badge "SYNC PAUSED"),
--     the picker opens, and sync_reconcile resumes it as soon as the panes'
--     positions change (the swap happened), the active tab changes, or
--     SWAP_PAUSE_TIMEOUT seconds pass (Esc in the picker is invisible to Lua).
-- Pauses are per window, in a module local: a config reload drops them and
-- sync resumes at once, the safe side.
local SWAP_PAUSE_TIMEOUT = 10
local swap_pauses = {}

-- 'none' | 'select' (plain picker) | 'rotate' | 'pause'
local function swap_plan(pane_count, sync_active)
  if (pane_count or 0) < 2 then
    return 'none'
  end
  if not sync_active then
    return 'select'
  end
  if pane_count == 2 then
    return 'rotate'
  end
  return 'pause'
end

-- Positions of the panes of a tab ("left,top=id;...", sorted)
local function swap_signature(infos)
  local parts = {}
  for _, i in ipairs(infos or {}) do
    table.insert(parts, string.format('%d,%d=%s', i.left or 0, i.top or 0, tostring(i.pane:pane_id())))
  end
  table.sort(parts)
  return table.concat(parts, ';')
end

-- true (and why) when a pause should end
local function swap_should_resume(pause, now, active_tab_id, signature)
  if not pause then
    return true, 'none'
  end
  if active_tab_id ~= pause.tab_id then
    return true, 'tab_changed'
  end
  if signature ~= pause.signature then
    return true, 'swapped'
  end
  if now - pause.since >= SWAP_PAUSE_TIMEOUT then
    return true, 'timeout'
  end
  return false, nil
end

-- True while this window's sync input is paused for a swap; ends the pause
-- (and logs why) once it should end
local function swap_paused(window)
  local wid = window:window_id()
  local pause = swap_pauses[wid]
  if not pause then
    return false
  end
  local ok, resume, why = pcall(function()
    local active = window:active_tab()
    local tab = wezterm.mux.get_tab(pause.tab_id)
    local sig = tab and swap_signature(tab:panes_with_info()) or ''
    return swap_should_resume(pause, os.time(), active and active:tab_id() or nil, sig)
  end)
  if not ok then
    wezterm.log_error('sync swap: pause check failed, resuming sync - window=' .. tostring(wid)
      .. ' error=' .. tostring(resume))
    resume, why = true, 'error'
  end
  if resume then
    swap_pauses[wid] = nil
    wezterm.log_info('sync swap: resuming sync input - window=' .. tostring(wid) .. ' reason=' .. tostring(why))
    return false
  end
  return true
end

-- Status text: "⟳ SYNC", "⟳ SYNC 2/3" (2 of 3 panes get keys),
-- "⟳ SYNC · excluded" (the focused pane is excluded) or
-- "⟳ SYNC PAUSED · swap" (paused while the pane picker is open).
local function sync_status_text(window, pane)
  if swap_pauses[window:window_id()] then
    return '⟳ SYNC PAUSED · swap'
  end
  local tab = window:active_tab()
  if not tab then
    return '⟳ SYNC'
  end
  local total, excluded = 0, 0
  for _, p in ipairs(tab:panes()) do
    total = total + 1
    if sync_is_excluded(p) then
      excluded = excluded + 1
    end
  end
  if sync_is_excluded(pane) then
    return '⟳ SYNC · excluded'
  end
  if excluded > 0 then
    return string.format('⟳ SYNC %d/%d', total - excluded, total)
  end
  return '⟳ SYNC'
end

-- Typing normally jumps a scrolled-back pane to the bottom
-- (scroll_to_bottom_on_input), but keys sent by perform_action skip that
-- step. Do it here for every target, so a key never lands unseen in a pane
-- you are reading the scrollback of.
local function sync_scroll_on_input()
  return config.scroll_to_bottom_on_input ~= false
end

local function sync_broadcast(assignment)
  return wezterm.action_callback(function(window, pane)
    local jump = sync_scroll_on_input()
    for _, p in ipairs(sync_targets(window, pane)) do
      local ok, err = pcall(function()
        -- Jump first, then send: a key such as Enter can close the target
        -- (a picker overlay closes on Enter), and a jump sent after it would
        -- then hit a pane that no longer exists
        if jump then
          window:perform_action(action.ScrollToBottom, p)
        end
        window:perform_action(assignment, p)
      end)
      if not ok then
        wezterm.log_error('sync input: send failed - pane=' .. tostring(p:pane_id()) .. ' error=' .. tostring(err))
      end
    end
  end)
end

local function sync_key_table(keys, layout)
  local t, seen = {}, {}
  local function add(key, mods, assignment)
    mods = mods or 'NONE'
    local id = key .. '\0' .. mods
    if seen[id] then
      return
    end
    seen[id] = true
    table.insert(t, { key = key, mods = mods, action = sync_broadcast(assignment) })
  end
  local function add_chars(chars, mods_list)
    for _, ch in utf8.codes(chars) do
      local c = utf8.char(ch)
      for _, mods in ipairs(mods_list) do
        add(c, mods, action.SendKey { key = c })
      end
    end
  end

  -- 1. Your own text-sending bindings (Opt+Arrows, Cmd+Backspace, Opt+ü "~",
  --    Shift+Enter...) and paste. Bound first so they are mirrored too; else
  --    they would fall through to config.keys and reach the active pane only.
  for _, k in ipairs(keys) do
    local ok, a = pcall(function()
      return k.action
    end)
    if ok and type(a) == 'table' then
      if a.SendString ~= nil then
        add(k.key, k.mods, action.SendString(a.SendString))
      elseif a.PasteFrom ~= nil then
        add(k.key, k.mods, action.PasteFrom(a.PasteFrom))
      end
    end
  end

  -- 2-4b. Characters of the keyboard layout (see SYNC_LAYOUTS)
  -- 2. Unmodified keys (letters, digits, national letters, ...)
  add_chars(layout.unshifted or '', { 'NONE' })
  -- 3. Shifted characters; ASCII capitals arrive without SHIFT in WezTerm
  add_chars(layout.capitals or '', { 'NONE' })
  add_chars(layout.shifted or '', { 'NONE', 'SHIFT' })
  for _, ph in ipairs(layout.physical or {}) do
    add(ph.key, ph.mods, action.SendKey { key = ph.send })
  end
  -- 4. Option (AltGr) characters; Windows reports AltGr as Ctrl+Alt
  if IS_WINDOWS then
    add_chars(layout.option or '', { 'NONE', 'ALT', 'CTRL|ALT' })
  else
    add_chars(layout.option or '', { 'NONE', 'ALT' })
  end
  -- 4b. Left Option = Meta readline keys (left Option sends ESC+key on macOS)
  for _, ch in ipairs(layout.meta or {}) do
    add(ch, 'ALT', action.SendKey { key = ch, mods = 'ALT' })
  end

  -- 5. Control characters: Ctrl+C interrupts every pane, Ctrl+D, Ctrl+R...
  for code = string.byte('a'), string.byte('z') do
    add(string.char(code), 'CTRL', action.SendKey { key = string.char(code), mods = 'CTRL' })
  end

  -- 6. Named keys
  for _, name in ipairs({
    'Space', 'Enter', 'Tab', 'Escape', 'Backspace', 'Delete', 'Insert',
    'UpArrow', 'DownArrow', 'LeftArrow', 'RightArrow',
    'Home', 'End', 'PageUp', 'PageDown',
    'F1', 'F2', 'F3', 'F4', 'F5', 'F6', 'F7', 'F8', 'F9', 'F10', 'F11', 'F12',
  }) do
    add(name, 'NONE', action.SendKey { key = name })
  end
  add('Tab', 'SHIFT', action.SendKey { key = 'Tab', mods = 'SHIFT' })

  return t
end

-- The border takes its space from the window padding, so the panes keep
-- their size when sync is turned on or off. Both are set in whole pixels:
-- with 'cell' units WezTerm rounds border and padding separately, which can
-- still add or drop a column.
local FRAME_X_CELLS = 0.4
local FRAME_Y_CELLS = 0.2

-- Pixels of a window_padding value (number = px, or 'Npx', 'Npt', 'Ncell',
-- 'N%'), rounded down like WezTerm does; nil when the unit is unknown
local function padding_px(value, cell, window_px, dpi)
  if type(value) == 'number' then
    return math.floor(value)
  end
  local n, unit = tostring(value):match('^%s*([%d%.]+)%s*(%S*)%s*$')
  n = tonumber(n)
  if not n then
    return nil
  end
  if unit == 'px' or unit == '' then
    return math.floor(n)
  elseif unit == 'pt' then
    return math.floor(n * dpi / 72)
  elseif unit == 'cell' then
    return math.floor(n * cell)
  elseif unit == '%' then
    return math.floor(n * window_px / 100)
  end
  return nil
end

-- Border thickness and the padding left beside it, in px. A padding thinner
-- than the border stops at 0 (the panes then shrink by the rest). nil when
-- the padding cannot be computed.
local function frame_geometry(m, padding)
  if not padding then
    return nil
  end
  local left = padding_px(padding.left, m.cell_w, m.win_w, m.dpi)
  local right = padding_px(padding.right, m.cell_w, m.win_w, m.dpi)
  local top = padding_px(padding.top, m.cell_h, m.win_h, m.dpi)
  local bottom = padding_px(padding.bottom, m.cell_h, m.win_h, m.dpi)
  if not (left and right and top and bottom) then
    return nil
  end
  local bx = math.floor(FRAME_X_CELLS * m.cell_w + 0.5)
  local by = math.floor(FRAME_Y_CELLS * m.cell_h + 0.5)
  return {
    border_x = bx,
    border_y = by,
    padding = {
      left = math.max(left - bx, 0),
      right = math.max(right - bx, 0),
      top = math.max(top - by, 0),
      bottom = math.max(bottom - by, 0),
    },
  }
end

-- Cell size in whole px from the active tab (nil when not known yet)
local function frame_cell_size(window)
  local tab = window:active_tab()
  local size = tab and tab:get_size() or nil
  if not size or size.cols < 1 or size.rows < 1 or size.pixel_width < 1 or size.pixel_height < 1 then
    return nil
  end
  return math.floor(size.pixel_width / size.cols + 0.5), math.floor(size.pixel_height / size.rows + 0.5)
end

-- Per window with a border: the padding without it, whether that padding is
-- an override of its own (own), and the cell size used. In wezterm.GLOBAL
-- because the overrides survive a config reload too.
local function frame_state(window)
  local all = wezterm.GLOBAL.sync_frames or {}
  return all[tostring(window:window_id())]
end

local function set_frame_state(window, state)
  local all = {}
  for id, v in pairs(wezterm.GLOBAL.sync_frames or {}) do
    all[id] = v
  end
  all[tostring(window:window_id())] = state
  -- Reassign the whole table so the GLOBAL proxy stores the change
  wezterm.GLOBAL.sync_frames = all
end

local function plain_padding(p)
  return { left = p.left, right = p.right, top = p.top, bottom = p.bottom }
end

-- The cell size changed (font size, other display) since the border was drawn
local function frame_is_stale(window)
  local state = frame_state(window)
  if not state then
    return false
  end
  local cell_w, cell_h = frame_cell_size(window)
  return cell_w ~= nil and (cell_w ~= state.cell_w or cell_h ~= state.cell_h)
end

-- Geometry for the border of this window, and the state to remember
local function frame_for_window(window, overrides)
  local old = overrides.window_frame and frame_state(window) or nil
  local base, own
  if old then
    -- Already drawn: the override is our reduced padding, not the real one
    base, own = plain_padding(old.padding), old.own
  else
    own = overrides.window_padding ~= nil
    base = plain_padding(overrides.window_padding or window:effective_config().window_padding)
  end
  local cell_w, cell_h = frame_cell_size(window)
  if not cell_w then
    return nil
  end
  local dims = window:get_dimensions()
  local geometry = frame_geometry({
    cell_w = cell_w,
    cell_h = cell_h,
    win_w = dims.pixel_width,
    win_h = dims.pixel_height,
    dpi = dims.dpi,
  }, base)
  if not geometry then
    return nil
  end
  return geometry, { padding = base, own = own, cell_w = cell_w, cell_h = cell_h }
end

-- Put the window padding back as it was without the border
local function restore_padding(window, overrides)
  local state = frame_state(window)
  if state then
    overrides.window_padding = state.own and plain_padding(state.padding) or nil
    set_frame_state(window, nil)
  end
end

-- Remove the border, if this plugin drew one
local function remove_border(window, overrides)
  if overrides.window_frame and overrides.window_frame.border_left_color then
    overrides.window_frame = nil
  end
  restore_padding(window, overrides)
end

-- Pane split lines, and the window border with option sync_border, while the
-- active tab is synced, in that session's color (nil = no border, theme split
-- color). Other overrides (the light/dark toggle) are kept.
local function sync_border(window, red)
  local overrides = window:get_config_overrides() or {}
  if red and sync_border_on then
    local ok, geometry, state = pcall(frame_for_window, window, overrides)
    if ok and geometry then
      overrides.window_padding = geometry.padding
      set_frame_state(window, state)
    else
      wezterm.log_warn('sync border: padding not adjusted, the panes may shrink a little - window='
        .. tostring(window:window_id()) .. ' reason=' .. (ok and 'unknown padding or cell size' or tostring(geometry)))
      restore_padding(window, overrides)
      geometry = nil
    end
    local border_x = geometry and (geometry.border_x .. 'px') or (FRAME_X_CELLS .. 'cell')
    local border_y = geometry and (geometry.border_y .. 'px') or (FRAME_Y_CELLS .. 'cell')
    overrides.window_frame = {
      border_left_width = border_x,
      border_right_width = border_x,
      border_top_height = border_y,
      border_bottom_height = border_y,
      border_left_color = red,
      border_right_color = red,
      border_top_color = red,
      border_bottom_color = red,
    }
  else
    remove_border(window, overrides)
  end
  if red then
    overrides.colors = overrides.colors or {}
    overrides.colors.split = red
  elseif overrides.colors then
    overrides.colors.split = nil
    if next(overrides.colors) == nil then
      overrides.colors = nil
    end
  end
  window:set_config_overrides(overrides)
end

-- Whether sync_border has to run for this color (nil = not synced). Comparing
-- colors (not just on/off) also repaints on a switch between two synced tabs
-- and after the light/dark toggle.
local function sync_needs_redraw(window, want)
  local overrides = window:get_config_overrides() or {}
  if want ~= (overrides.colors and overrides.colors.split or nil) then
    return true
  end
  local have_border = overrides.window_frame and overrides.window_frame.border_left_color or nil
  -- Differs when the sync_border option changed while a tab was synced
  if have_border ~= (sync_border_on and want or nil) then
    return true
  end
  -- A new font size changes the cell, so the border is measured again
  return have_border ~= nil and frame_is_stale(window)
end

-- Bring the window in line with the per-tab sync state:
--   split color (and border) <=> the active tab is synced
--   key table on <=> any tab of this window is synced
-- Order matters: changing config overrides reloads the window config, and a
-- reload clears the key table stack. So the colors (overrides) are set
-- BEFORE the key table is pushed; both requests are processed in order.
-- The push uses replace_current so a repeated push never stacks a second
-- copy, and turning off clears the whole stack for the same reason.
local function sync_reconcile(window, pane)
  local active = window:active_tab()
  local slot = active and sync_tab_slot(active:tab_id()) or nil
  local want_color = slot and sync_slot_color(window, slot) or nil
  local want_table = sync_window_has_synced_tab(window) and not swap_paused(window)
  local table_active = window:active_key_table() == SYNC_TABLE
  local redraw = sync_needs_redraw(window, want_color)
  if redraw then
    sync_border(window, want_color)
    table_active = false -- the override change clears the stack
    -- Tinted panes keep the split color they were painted with: paint them
    -- again once the new color is in effect (see sync_paint)
    wezterm.emit(REPAINT_EVENT, window)
  end
  if want_table and not table_active then
    window:perform_action(action.ActivateKeyTable {
      name = SYNC_TABLE,
      one_shot = false,
      prevent_fallback = false,
      replace_current = true,
    }, pane)
  elseif not want_table and table_active then
    window:perform_action(action.ClearKeyTableStack, pane)
  end
  if redraw then
    wezterm.log_info('sync reconciled - window=' .. tostring(window:window_id())
      .. ' color=' .. tostring(want_color) .. ' border=' .. tostring(sync_border_on) .. ' slot=' .. tostring(slot)
      .. ' key_table=' .. tostring(want_table))
  end
end

-- Exclusions only live while the tab is synced
local function sync_clear_exclusions(window, tab)
  for _, p in ipairs(tab:panes()) do
    if sync_is_excluded(p) then
      sync_set_excluded(p, false)
      sync_paint(window, p, false)
    end
  end
end

-- Turn sync on/off for the active tab
local sync_toggle = wezterm.action_callback(function(window, pane)
  local tab = window:active_tab()
  if not tab then
    return
  end
  local turn_on = not sync_tab_is_on(tab)
  sync_set_tab(tab, turn_on)
  -- The toggle key also ends a swap pause (resume or stay off, as asked)
  swap_pauses[window:window_id()] = nil
  if not turn_on then
    sync_clear_exclusions(window, tab)
  end
  sync_reconcile(window, pane)
  wezterm.log_info('sync input toggled - on=' .. tostring(turn_on)
    .. ' window=' .. tostring(window:window_id())
    .. ' tab=' .. tostring(tab:tab_id())
    .. ' panes=' .. tostring(#tab:panes()))
  refresh_status(window, pane)
end)


-- What the exclude key / click does on a pane (pure, for the tests):
--   'start'  sync is off: turn it on with only this pane included (option
--            sync_select_start, tabs with 2+ panes)
--   'toggle' exclude / include this pane
--   'stop'   this is the last included pane: turn sync off instead, since
--            no pane would receive keys any more
--   'ignore' nothing to do
local function sync_select_step(sync_on, pane_ids, excluded, clicked_id, select_start)
  if not sync_on then
    if select_start and #pane_ids >= 2 then
      return 'start'
    end
    return 'ignore'
  end
  local clicked_key = tostring(clicked_id)
  if excluded[clicked_key] == true then
    return 'toggle'
  end
  for _, id in ipairs(pane_ids) do
    local key = tostring(id)
    if key ~= clicked_key and excluded[key] ~= true then
      return 'toggle'
    end
  end
  return 'stop'
end

-- Exclude / re-include the focused (or Cmd+Shift+clicked) pane. With sync
-- off, it starts sync on that pane alone; more presses / clicks add panes.
local sync_exclude_toggle = wezterm.action_callback(function(window, pane)
  local tab = window:active_tab()
  if not tab then
    return
  end
  local panes = tab:panes()
  local ids = {}
  for _, p in ipairs(panes) do
    table.insert(ids, p:pane_id())
  end
  local step = sync_select_step(sync_tab_is_on(tab), ids, sync_excluded(), pane:pane_id(), sync_select_start_on)
  wezterm.log_info('sync exclude pressed - pane=' .. tostring(pane:pane_id()) .. ' tab=' .. tostring(tab:tab_id())
    .. ' panes=' .. tostring(#ids) .. ' step=' .. step)
  if step == 'ignore' then
    return
  elseif step == 'start' then
    sync_set_tab(tab, true)
    swap_pauses[window:window_id()] = nil
    for _, p in ipairs(panes) do
      if p:pane_id() ~= pane:pane_id() then
        sync_set_excluded(p, true)
        sync_paint(window, p, true)
      end
    end
    sync_reconcile(window, pane)
    wezterm.log_info('sync started on chosen panes - tab=' .. tostring(tab:tab_id()) .. ' pane=' .. tostring(pane:pane_id()))
  elseif step == 'stop' then
    sync_set_tab(tab, false)
    swap_pauses[window:window_id()] = nil
    sync_clear_exclusions(window, tab)
    sync_reconcile(window, pane)
    wezterm.log_info('sync stopped - last included pane excluded, tab=' .. tostring(tab:tab_id()))
  else
    local excluded = not sync_is_excluded(pane)
    sync_set_excluded(pane, excluded)
    sync_paint(window, pane, excluded)
    wezterm.log_info('sync exclude toggled - pane=' .. tostring(pane:pane_id())
      .. ' excluded=' .. tostring(excluded))
  end
  pcall(function()
    refresh_status(window, pane)
  end)
end)

-- Swap the active pane with one picked in WezTerm's pane picker, also while
-- syncing (see swap_plan). keep_focus: focus stays at this position.
local function make_swap_action(keep_focus)
  local mode = keep_focus and 'SwapWithActiveKeepFocus' or 'SwapWithActive'
  return wezterm.action_callback(function(window, pane)
    local tab = window:active_tab()
    if not tab then
      return
    end
    local panes = tab:panes()
    local sync_active = window:active_key_table() == SYNC_TABLE
    local plan = swap_plan(#panes, sync_active)
    wezterm.log_info('sync swap: start - window=' .. tostring(window:window_id())
      .. ' tab=' .. tostring(tab:tab_id()) .. ' pane=' .. tostring(pane:pane_id())
      .. ' panes=' .. tostring(#panes) .. ' sync=' .. tostring(sync_active)
      .. ' plan=' .. plan .. ' mode=' .. mode)
    if plan == 'none' then
      status_notice(window, 'Only one pane in this tab')
      return
    end
    if plan == 'select' then
      window:perform_action(action.PaneSelect { mode = mode }, pane)
      return
    end
    if plan == 'rotate' then
      local other = panes[1]:pane_id() == pane:pane_id() and panes[2] or panes[1]
      window:perform_action(action.RotatePanes 'Clockwise', pane)
      -- Rotation does not say where focus lands: set it the way the mode does
      local ok, err = pcall(function()
        if keep_focus then
          other:activate()
        else
          pane:activate()
        end
      end)
      if not ok then
        wezterm.log_error('sync swap: focus after rotate failed - ' .. tostring(err))
      end
      return
    end
    swap_pauses[window:window_id()] = {
      tab_id = tab:tab_id(),
      signature = swap_signature(tab:panes_with_info()),
      since = os.time(),
    }
    window:perform_action(action.ClearKeyTableStack, pane)
    window:perform_action(action.PaneSelect { mode = mode }, pane)
    refresh_status(window, pane)
  end)
end
local swap_with_active = make_swap_action(false)
local swap_keep_focus = make_swap_action(true)

-- Mouse wheel while syncing: scroll the scrollback of all target panes
-- together, with the same rules as typing (synced tab, not zoomed, hovered
-- pane not excluded). Panes running a full-screen program (less, vim, top:
-- the alternate screen) have no scrollback and are skipped; when the mouse
-- is over one, WezTerm handles the wheel there itself (arrow keys / mouse
-- reporting) and this binding is not used, so that pane scrolls alone.
local sync_wheel = wezterm.action_callback(function(window, pane)
  local targets = { pane }
  local ok, result = pcall(sync_targets, window, pane)
  if ok and result then
    targets = result
  else
    wezterm.log_error('sync wheel: target lookup failed - ' .. tostring(result))
  end
  for _, p in ipairs(targets) do
    local hovered = p:pane_id() == pane:pane_id()
    if hovered or not p:is_alt_screen_active() then
      local sent, err = pcall(function()
        window:perform_action(action.ScrollByCurrentEventWheelDelta, p)
      end)
      if not sent then
        wezterm.log_error('sync wheel: scroll failed - pane=' .. tostring(p:pane_id()) .. ' error=' .. tostring(err))
      end
    end
  end
end)


-- --- 3. MOVE PANES BETWEEN TABS (tmux join-pane / break-pane) ---
-- CMD+SHIFT+J opens a picker:
--   * "Move the current pane out to a new tab"   (break-pane)
--   * "Move the current pane to a new window"
--   * "Move the current pane to Window N (new tab)", one per other window
--   * every other pane of ALL windows, listed by tab: pick one, then pick a
--     side (right / below / left / above) and it is moved next to the current
--     pane (join-pane). Panes of the current tab are listed too, so the same
--     picker rearranges splits inside a tab.
-- WezTerm's Lua API cannot re-parent a pane into a split, so the move runs
-- `wezterm cli split-pane --move-pane-id` / `move-pane-to-new-tab`. The CLI
-- is pointed at THIS GUI process's own socket (gui-sock-<pid>): several
-- wezterm-gui processes may run at once (e.g. one started by a helper tool),
-- and the default socket can belong to another one, whose pane ids differ.
-- The CLI runs as a background process so the GUI never blocks on it; its
-- stderr goes to <runtime dir>/pane-move-error.log (empty = last move ok).

local function wezterm_runtime_dir()
  local xdg = os.getenv('XDG_RUNTIME_DIR')
  if xdg and xdg ~= '' then
    return xdg .. '/wezterm'
  end
  return wezterm.home_dir .. '/.local/share/wezterm'
end

local function shell_quote(s)
  return "'" .. (tostring(s):gsub("'", "'\\''")) .. "'"
end

-- This GUI process's own mux socket, nil when it cannot be found
local function own_gui_socket()
  local ok, pid = pcall(function()
    return wezterm.procinfo.pid()
  end)
  if not ok or not pid then
    wezterm.log_warn('pane move: own GUI pid unknown, using the default socket')
    return nil
  end
  local sock = wezterm_runtime_dir() .. '/gui-sock-' .. tostring(pid)
  if #wezterm.glob(sock) == 0 then
    wezterm.log_warn('pane move: own GUI socket not found (' .. sock .. '), using the default socket')
    return nil
  end
  return sock
end

local function pane_cli_log()
  return wezterm_runtime_dir() .. '/pane-move-error.log'
end

-- macOS / Linux: one /bin/sh script, `set -e` stops at the first failure
local function pane_cli_run_sh(cmds, what)
  local sock = own_gui_socket()
  local env = sock and ('WEZTERM_UNIX_SOCKET=' .. shell_quote(sock) .. ' ') or ''
  local exe = shell_quote(wezterm.executable_dir .. '/wezterm')
  local lines = { 'set -e' }
  for _, c in ipairs(cmds) do
    local parts = { exe, 'cli' }
    for _, a in ipairs(c) do
      table.insert(parts, shell_quote(a))
    end
    table.insert(lines, env .. table.concat(parts, ' ') .. ' >/dev/null')
  end
  local script = '{ ' .. table.concat(lines, '\n') .. '\n} 2>' .. shell_quote(pane_cli_log())
  wezterm.log_info(what .. ' - running script:\n' .. script)
  wezterm.background_child_process { '/bin/sh', '-c', script }
end

-- Windows: no /bin/sh, and cmd.exe does not take escaped quotes in its
-- arguments, so the steps go into a temporary .cmd file that deletes itself.
-- Arguments are pane ids and fixed flags only (checked), so they need no
-- quoting; paths are double-quoted.
local pane_cli_script_seq = 0
local function pane_cli_run_cmd(cmds, what)
  local function win(path)
    return (path:gsub('/', '\\'))
  end
  local dir = win(wezterm_runtime_dir())
  local log = win(pane_cli_log())
  local exe = win(wezterm.executable_dir .. '/wezterm.exe')
  local sock = own_gui_socket()
  local lines = { '@echo off', 'type NUL > "' .. log .. '"' }
  if sock then
    table.insert(lines, 'set "WEZTERM_UNIX_SOCKET=' .. win(sock) .. '"')
  end
  for _, c in ipairs(cmds) do
    for _, a in ipairs(c) do
      if not tostring(a):match('^[%w%-_]+$') then
        error('unsafe wezterm cli argument for cmd.exe: ' .. tostring(a))
      end
    end
    table.insert(lines, '"' .. exe .. '" cli ' .. table.concat(c, ' ') .. ' >NUL 2>>"' .. log .. '" || goto :done')
  end
  table.insert(lines, ':done')
  table.insert(lines, '(goto) 2>NUL & del "%~f0"')
  pane_cli_script_seq = pane_cli_script_seq + 1
  local file = dir .. '\\pane-move-' .. tostring(os.time()) .. '-' .. tostring(pane_cli_script_seq) .. '.cmd'
  local f = assert(io.open(file, 'w'))
  f:write(table.concat(lines, '\r\n') .. '\r\n')
  f:close()
  wezterm.log_info(what .. ' - running ' .. file .. ':\n' .. table.concat(lines, '\n'))
  wezterm.background_child_process { 'cmd.exe', '/c', file }
end

-- Run `wezterm cli` steps (each a list of arguments) in order, in the
-- background so the GUI never blocks; stops at the first failure, whose
-- stderr is in pane-move-error.log
local function pane_cli_run(cmds, what)
  local ok, err = pcall(function()
    if IS_WINDOWS then
      pane_cli_run_cmd(cmds, what)
    else
      pane_cli_run_sh(cmds, what)
    end
  end)
  if not ok then
    wezterm.log_error(what .. ' - could not start wezterm cli: ' .. tostring(err))
  end
end

local function pane_move_run(args, what)
  pane_cli_run({ args }, 'pane move: ' .. what)
end

-- "~/Downloads/x" from the pane's cwd (OSC 7), '' when unknown.
local function pane_short_cwd(p)
  local ok, path = pcall(function()
    local cwd = p:get_current_working_dir()
    if not cwd then
      return ''
    end
    if type(cwd) == 'string' then
      return (cwd:gsub('^file://[^/]*', ''))
    end
    return cwd.file_path or ''
  end)
  if not ok or not path then
    return ''
  end
  local home = wezterm.home_dir
  if path:sub(1, #home) == home then
    path = '~' .. path:sub(#home + 1)
  end
  return path
end

local function fit(text, width)
  return wezterm.pad_right(wezterm.truncate_right(text or '', width), width)
end

local PANE_MOVE_SIDES = {
  { id = 'right', label = '→  Right of the current pane' },
  { id = 'bottom', label = '↓  Below the current pane' },
  { id = 'left', label = '←  Left of the current pane' },
  { id = 'top', label = '↑  Above the current pane' },
}

local function pane_move_side_selector(target_id, source_id)
  return action.InputSelector {
    title = '← Bring the pane here: on which side of this pane?',
    choices = PANE_MOVE_SIDES,
    action = wezterm.action_callback(function(_, _, id, label)
      if not id and not label then
        return -- cancelled
      end
      pane_move_run(
        { 'split-pane', '--pane-id', tostring(target_id), '--move-pane-id', tostring(source_id), '--' .. id },
        'join pane=' .. tostring(source_id) .. ' next to pane=' .. tostring(target_id) .. ' side=' .. id)
    end),
  }
end

-- Short name for a window in the picker: "Window 2 · <active tab title>",
-- plus the workspace when it differs from the current window's.
local function window_label(index, mw, current_workspace)
  local text = 'Window ' .. tostring(index)
  local ok, title = pcall(function()
    return tab_label(mw:active_tab())
  end)
  if ok and title and title ~= '' then
    text = text .. ' · ' .. title
  end
  local ws = mw:get_workspace()
  if ws and ws ~= current_workspace then
    text = text .. ' [' .. ws .. ']'
  end
  return text
end

-- Row prefixes that say which pane moves: "→ SEND" rows move the pane the
-- shortcut was pressed in away; "← BRING" rows move the listed pane next to it.
local PANE_MOVE_SEND = '→ SEND   this pane  ▸  '
local PANE_MOVE_BRING = '← BRING  here  ◂  '
local PANE_MOVE_LAYOUT = '⊞ LAYOUT this tab  ▸  '
-- Layout engine, defined further down (after the pane mover)
local pane_layout_apply
local PANE_LAYOUTS

local pane_move_picker = wezterm.action_callback(function(window, pane)
  local ok, err = pcall(function()
    local current_id = pane:pane_id()
    local current_tab = pane:tab()
    local current_mw = window:mux_window()
    local current_window_id = current_mw:window_id()
    local current_workspace = current_mw:get_workspace()
    local base = config.tab_and_split_indices_are_zero_based and 0 or 1

    local window_pane_count = 0
    for _, tab in ipairs(current_mw:tabs()) do
      window_pane_count = window_pane_count + #tab:panes()
    end

    local actions = {}   -- what to do with the current pane
    local here = {}      -- panes of other tabs in this window
    local same_tab = {}  -- panes of the current tab
    local elsewhere = {} -- panes of other windows

    -- Gather row: only when there are tabs to the right of this one
    local tabs_right = 0
    local passed = false
    for _, t in ipairs(current_mw:tabs()) do
      if passed then
        tabs_right = tabs_right + 1
      elseif current_tab and t:tab_id() == current_tab:tab_id() then
        passed = true
      end
    end
    if tabs_right > 0 then
      table.insert(actions, {
        id = 'gather',
        label = PANE_MOVE_BRING .. 'all ' .. tostring(tabs_right) .. ' tab(s) on the right (auto layout)',
      })
    end
    if current_tab and #current_tab:panes() > 1 then
      table.insert(actions, { id = 'new-tab', label = PANE_MOVE_SEND .. 'to a new tab' })
    end
    if window_pane_count > 1 then
      table.insert(actions, { id = 'new-window', label = PANE_MOVE_SEND .. 'to a new window' })
    end

    for widx, mw in ipairs(mux.all_windows()) do
      local is_current_window = mw:window_id() == current_window_id
      local wlabel = window_label(widx, mw, current_workspace)
      if not is_current_window then
        table.insert(actions, {
          id = 'win:' .. tostring(mw:window_id()),
          label = PANE_MOVE_SEND .. 'to ' .. wlabel .. ' (as a new tab)',
        })
      end
      for tidx, tab in ipairs(mw:tabs()) do
        local is_current_tab = current_tab and tab:tab_id() == current_tab:tab_id()
        local tab_text = 'Tab ' .. tostring(tidx - 1 + base) .. ' · ' .. tab_label(tab)
        local where
        if is_current_tab then
          where = 'This tab'
        elseif is_current_window then
          where = tab_text
        else
          where = 'Win ' .. tostring(widx) .. ' · ' .. tab_text
        end
        for _, p in ipairs(tab:panes()) do
          if p:pane_id() ~= current_id then
            local choice = {
              id = tostring(p:pane_id()),
              label = PANE_MOVE_BRING .. fit(where, 34) .. '  ' .. fit(p:get_title(), 18) .. '  ' .. pane_short_cwd(p),
            }
            if is_current_tab then
              table.insert(same_tab, choice)
            elseif is_current_window then
              table.insert(here, choice)
            else
              table.insert(elsewhere, choice)
            end
          end
        end
      end
    end

    -- Order: actions on the current pane, then panes to bring here
    -- (other tabs of this window, this tab, other windows).
    local choices = {}
    local layouts = {}
    if current_tab and #current_tab:panes() > 1 then
      for _, l in ipairs(PANE_LAYOUTS) do
        table.insert(layouts, { id = 'layout:' .. l.id, label = PANE_MOVE_LAYOUT .. l.label })
      end
    end
    for _, list in ipairs({ actions, layouts, here, same_tab, elsewhere }) do
      for _, c in ipairs(list) do
        table.insert(choices, c)
      end
    end

    if #choices == 0 then
      status_notice(window, 'There is no other pane or window to move to')
      wezterm.log_info('pane move: nothing to move - pane=' .. tostring(current_id))
      return
    end

    window:perform_action(action.InputSelector {
      title = 'Move panes:  → send this pane away   ← bring a pane here',
      description = '→ SEND rows move THIS pane (where you pressed the shortcut). '
        .. '← BRING rows move the listed pane next to this one. '
        .. '⊞ LAYOUT rows rearrange the panes of this tab. Enter to pick, Esc to cancel',
      -- Type to filter right away (e.g. "send", "bring", a tab, title or folder)
      fuzzy = true,
      fuzzy_description = 'Filter (send / bring / layout / tab / title / folder): ',
      choices = choices,
      action = wezterm.action_callback(function(win, p, id, label)
        if not id and not label then
          return -- cancelled
        end
        if id == 'gather' then
          pane_layout_apply(win, p, 'two_columns', true)
          return
        end
        local layout_kind = id:match('^layout:(.+)$')
        if layout_kind then
          pane_layout_apply(win, p, layout_kind, false)
          return
        end
        if id == 'new-tab' then
          pane_move_run({ 'move-pane-to-new-tab', '--pane-id', tostring(current_id) },
            'break pane=' .. tostring(current_id) .. ' to a new tab')
          return
        end
        if id == 'new-window' then
          pane_move_run({ 'move-pane-to-new-tab', '--pane-id', tostring(current_id), '--new-window' },
            'move pane=' .. tostring(current_id) .. ' to a new window')
          return
        end
        local target_window = id:match('^win:(%d+)$')
        if target_window then
          pane_move_run({ 'move-pane-to-new-tab', '--pane-id', tostring(current_id), '--window-id', target_window },
            'move pane=' .. tostring(current_id) .. ' to window=' .. target_window)
          return
        end
        win:perform_action(pane_move_side_selector(current_id, id), p)
      end),
    }, pane)
  end)
  if not ok then
    wezterm.log_error('pane move: picker failed - ' .. tostring(err))
  end
end)

-- --- Pane layouts (gather tabs / re-layout this tab) ---
-- Every layout is a list of GROUPS along an outer direction:
--   outer = 'columns': groups are columns side by side, panes stacked inside
--   outer = 'rows':    groups are rows on top of each other, panes side by side
-- The focused pane comes first; then the tab's other panes (left-to-right,
-- top-to-bottom); for "gather", then the panes of the tabs on the right.
-- Build steps (wezterm cli, see pane_move_run): the tab's other panes are
-- first sent to new tabs so the rebuild starts from one pane and the sizes
-- come out even; then each group head is split off the previous head, then
-- each group is filled. A split's --percent is the NEW pane's share, so
-- "remaining / (remaining + 1)" gives equal sizes. All steps run as ONE
-- background shell script (sequential, stops at the first failure, stderr in
-- pane-move-error.log), so the GUI never blocks. Emptied tabs close by
-- themselves.
PANE_LAYOUTS = {
  { id = 'two_columns', label = 'Two columns (auto: 3 → 1+2, 4 → 2×2, 5 → 2+3)' },
  { id = 'side_by_side', label = 'Side by side (equal-width columns)' },
  { id = 'stacked', label = 'Stacked (equal-height rows)' },
  { id = 'grid', label = 'Grid (as square as possible)' },
  { id = 'main_left', label = 'Main on the left (focused pane), others stacked right' },
  { id = 'main_top', label = 'Main on top (focused pane), others side by side below' },
  { id = 'disband', label = 'Disband: every other pane to its own tab (next to this one)' },
}

-- order = pane ids, focused first. Returns outer direction and groups.
local function pane_layout_groups(kind, order)
  local n = #order
  local function slice(from, to)
    local t = {}
    for i = from, to do
      table.insert(t, order[i])
    end
    return t
  end
  if kind == 'two_columns' then
    local left = math.floor(n / 2)
    return 'columns', { slice(1, left), slice(left + 1, n) }
  elseif kind == 'side_by_side' then
    return 'rows', { slice(1, n) }
  elseif kind == 'stacked' then
    return 'columns', { slice(1, n) }
  elseif kind == 'grid' then
    local cols = math.ceil(math.sqrt(n))
    local groups = {}
    for i = 1, n, cols do
      table.insert(groups, slice(i, math.min(i + cols - 1, n)))
    end
    return 'rows', groups
  elseif kind == 'main_left' then
    return 'columns', { slice(1, 1), slice(2, n) }
  elseif kind == 'main_top' then
    return 'rows', { slice(1, 1), slice(2, n) }
  end
  error('unknown layout ' .. tostring(kind))
end

-- Chain splits so the listed panes share one row/column equally
local function pane_layout_chain(cmds, ids, dir)
  for i = 2, #ids do
    local remaining = #ids - i + 1 -- panes still to place, this one included
    local percent = math.floor(remaining / (remaining + 1) * 100 + 0.5)
    table.insert(cmds, { 'split-pane', '--pane-id', tostring(ids[i - 1]),
      '--move-pane-id', tostring(ids[i]), dir, '--percent', tostring(percent) })
  end
end

local function sorted_tab_pane_ids(tab, skip_id)
  local infos = tab:panes_with_info()
  table.sort(infos, function(a, b)
    if a.left ~= b.left then
      return a.left < b.left
    end
    return a.top < b.top
  end)
  local ids = {}
  for _, info in ipairs(infos) do
    local id = info.pane:pane_id()
    if id ~= skip_id then
      table.insert(ids, id)
    end
  end
  return ids
end

-- Run `wezterm cli` steps as ONE background script (sequential, stops at
-- the first failure, stderr in pane-move-error.log)
local function pane_cli_script(cmds, what)
  pane_cli_run(cmds, what)
end

-- Disband: every pane of the tab except the focused one goes to its own tab.
-- The CLI appends new tabs at the end of the window, so once the moves have
-- landed (polled, the script runs in the background) the new tabs are moved
-- right after this tab, in pane order (left-to-right, top-to-bottom), and
-- this tab is activated again. "Gather tabs on the right" undoes it.
local function pane_disband_reorder(window, tab_id, ids, attempt)
  local ok, err = pcall(function()
    local infos = window:mux_window():tabs_with_info()
    local order = {}      -- simulated tab order (tab ids)
    local tab_of = {}     -- pane id -> tab id
    local home_index = nil
    for i, info in ipairs(infos) do
      local tid = info.tab:tab_id()
      table.insert(order, tid)
      if tid == tab_id then
        home_index = i
      end
      for _, p in ipairs(info.tab:panes()) do
        tab_of[p:pane_id()] = tid
      end
    end
    if not home_index then
      wezterm.log_warn('pane disband: source tab is gone, tabs not reordered - tab=' .. tostring(tab_id))
      return
    end
    for _, id in ipairs(ids) do
      local tid = tab_of[id]
      if tid == nil or tid == tab_id then
        if attempt >= 30 then
          wezterm.log_warn('pane disband: moves not finished after 3s, tabs not reordered - pane='
            .. tostring(id) .. ' (see pane-move-error.log)')
          return
        end
        wezterm.time.call_after(0.1, function()
          pane_disband_reorder(window, tab_id, ids, attempt + 1)
        end)
        return
      end
    end
    local pane = window:active_pane()
    for k, id in ipairs(ids) do
      local tid = tab_of[id]
      local from = nil
      for i, t in ipairs(order) do
        if t == tid then
          from = i
        end
      end
      local to = home_index + k
      if from ~= to then
        table.remove(order, from)
        table.insert(order, to, tid)
        window:perform_action(action.ActivateTab(from - 1), pane)
        window:perform_action(action.MoveTab(to - 1), pane)
      end
    end
    window:perform_action(action.ActivateTab(home_index - 1), pane)
    wezterm.log_info('pane disband: tabs placed after tab index ' .. tostring(home_index - 1)
      .. ' - panes=' .. tostring(#ids) .. ' polls=' .. tostring(attempt))
  end)
  if not ok then
    wezterm.log_error('pane disband: reorder failed - ' .. tostring(err))
  end
end

-- Lay out the active tab as `kind`; with gather_right, first pull in every
-- pane of the tabs to the right of it (same window).
pane_layout_apply = function(window, pane, kind, gather_right)
  local ok, err = pcall(function()
    local anchor = pane:pane_id()
    local active = window:active_tab()
    if not active then
      wezterm.log_warn('pane layout: no active tab')
      return
    end
    local own_extra = sorted_tab_pane_ids(active, anchor)
    local right = {}
    local right_tabs = 0
    if gather_right then
      local seen_active = false
      for _, info in ipairs(window:mux_window():tabs_with_info()) do
        if seen_active then
          right_tabs = right_tabs + 1
          for _, id in ipairs(sorted_tab_pane_ids(info.tab, nil)) do
            table.insert(right, id)
          end
        elseif info.tab:tab_id() == active:tab_id() then
          seen_active = true
        end
      end
    end
    local order = { anchor }
    for _, id in ipairs(own_extra) do
      table.insert(order, id)
    end
    for _, id in ipairs(right) do
      table.insert(order, id)
    end
    local n = #order
    wezterm.log_info('pane layout: start - kind=' .. tostring(kind) .. ' gather=' .. tostring(gather_right)
      .. ' window=' .. tostring(window:window_id()) .. ' tab=' .. tostring(active:tab_id())
      .. ' anchor=' .. tostring(anchor) .. ' own_extra=' .. tostring(#own_extra)
      .. ' right_tabs=' .. tostring(right_tabs) .. ' panes=' .. tostring(n))
    if n < 2 then
      if gather_right then
        status_notice(window, 'No tabs on the right to gather')
      else
        status_notice(window, 'This tab has only one pane')
      end
      return
    end

    if kind == 'disband' then
      local cmds = {}
      for _, id in ipairs(own_extra) do
        table.insert(cmds, { 'move-pane-to-new-tab', '--pane-id', tostring(id) })
      end
      pane_cli_script(cmds, 'pane disband: ' .. tostring(#own_extra) .. ' pane(s) to new tabs')
      local tab_id = active:tab_id()
      wezterm.time.call_after(0.1, function()
        pane_disband_reorder(window, tab_id, own_extra, 1)
      end)
      return
    end

    local outer, groups = pane_layout_groups(kind, order)
    local outer_dir, inner_dir = '--right', '--bottom'
    if outer == 'rows' then
      outer_dir, inner_dir = '--bottom', '--right'
    end
    local cmds = {}
    for _, id in ipairs(own_extra) do
      table.insert(cmds, { 'move-pane-to-new-tab', '--pane-id', tostring(id) })
    end
    local heads = {}
    for _, g in ipairs(groups) do
      table.insert(heads, g[1])
    end
    pane_layout_chain(cmds, heads, outer_dir)
    for _, g in ipairs(groups) do
      pane_layout_chain(cmds, g, inner_dir)
    end
    table.insert(cmds, { 'activate-pane', '--pane-id', tostring(anchor) })

    local sizes = {}
    for _, g in ipairs(groups) do
      table.insert(sizes, tostring(#g))
    end
    wezterm.log_info('pane layout: ' .. outer .. '=' .. table.concat(sizes, '+') .. ' steps=' .. tostring(#cmds))
    pane_cli_script(cmds, 'pane layout: ' .. tostring(kind))
  end)
  if not ok then
    wezterm.log_error('pane layout: failed - kind=' .. tostring(kind) .. ' error=' .. tostring(err))
  end
end

local pane_gather_right = wezterm.action_callback(function(window, pane)
  pane_layout_apply(window, pane, 'two_columns', true)
end)

-- "Change the layout of this tab" picker (an overlay, so it works under sync)
local pane_layout_picker = wezterm.action_callback(function(window, pane)
  local choices = {}
  for _, l in ipairs(PANE_LAYOUTS) do
    table.insert(choices, { id = l.id, label = l.label })
  end
  window:perform_action(action.InputSelector {
    title = 'Layout of this tab (focused pane first)',
    fuzzy = true,
    fuzzy_description = 'Filter layouts: ',
    choices = choices,
    action = wezterm.action_callback(function(win, p, id, label)
      if not id and not label then
        return -- cancelled
      end
      pane_layout_apply(win, p, id, false)
    end),
  }, pane)
end)


-- --- 4. COMMAND PALETTE ENTRIES + SYNC-SAFE PICKER ---
-- ─── Compare a file in two panes ─────────────────────────────────────────────
-- For servers that can only be reached interactively (PAM gateways, jump
-- hosts): the plugin types a command into two panes that prints the file as
-- base64 between two marker lines, reads both panes' text back, and compares
-- the bytes on this machine. base64 keeps tabs, trailing spaces and CRLF,
-- which plain screen text loses.

local COMPARE_BEGIN = '@@PIS-BEGIN-'
local COMPARE_END = '@@PIS-END-'
local COMPARE_PLAIN = '@@PIS-PLAIN'
local COMPARE_SIZE = '@@PIS-SIZE'

local function compare_trim(s)
  return (s:gsub('^%s+', ''):gsub('%s+$', ''))
end

-- 'path' or 'pathA :: pathB' -> pathA, pathB | nil, nil, 'empty'
local function compare_parse_paths(input)
  local text = compare_trim(input or '')
  if text == '' then
    return nil, nil, 'empty'
  end
  local sep = text:find(' :: ', 1, true)
  if not sep then
    return text, text, nil
  end
  local a = compare_trim(text:sub(1, sep - 1))
  local b = compare_trim(text:sub(sep + 4))
  if a == '' or b == '' then
    return nil, nil, 'empty'
  end
  return a, b, nil
end

-- One shell line (bash, zsh, dash, busybox sh). Each marker is printed from
-- two printf arguments, so the echoed command line never contains a marker.
-- The base64 branch also sends the byte count, so a block that lost lines on
-- the way (scrollback limit, mux client panes) is caught instead of diffed.
-- The plain branch ends the last line, so a file without a final newline
-- doesn't glue the end marker onto it. Files are read from stdin: macOS
-- base64 takes no file argument, and a path starting with '-' stays a path.
local function compare_quote_path(path)
  if path == '~' then
    return '~'
  end
  if path:sub(1, 2) == '~/' then
    return '~/' .. shell_quote(path:sub(3))
  end
  return shell_quote(path)
end

local function compare_remote_command(path, token)
  local p = compare_quote_path(path)
  local t = shell_quote(token)
  return "printf '%s%s\\n' '" .. COMPARE_BEGIN .. "' " .. t
    .. '; if command -v base64 >/dev/null 2>&1; then'
    .. " printf '%s %s\\n' '" .. COMPARE_SIZE .. "' \"$(wc -c < " .. p .. ')\"; base64 < ' .. p .. ' 2>&1'
    .. "; else printf '%s\\n' '" .. COMPARE_PLAIN .. "'; cat < " .. p .. " 2>&1; printf '\\n'; fi"
    .. "; printf '%s%s\\n' '" .. COMPARE_END .. "' " .. t .. '\r'
end

local function compare_normalize_b64(body)
  return (body:gsub('%s', ''))
end

-- Cut the block of `token` out of pane text.
-- -> { state = 'pending'|'ok'|'plain'|'incomplete'|'error', body = string, error = string|nil }
local function compare_extract(text, token)
  local begin_line = COMPARE_BEGIN .. token
  local end_line = COMPARE_END .. token
  local body = nil
  for raw in ((text or '') .. '\n'):gmatch('(.-)\r?\n') do
    local line = raw:gsub('[%s\r]+$', '')
    if body == nil then
      if line == begin_line then
        body = {}
      end
    elseif line == end_line then
      if body[1] == COMPARE_PLAIN then
        table.remove(body, 1)
        -- Drop the line end the command added after cat
        if body[#body] == '' then
          table.remove(body)
        end
        return { state = 'plain', body = table.concat(body, '\n') .. '\n' }
      end
      local size = nil
      local data = {}
      local bad = nil
      for _, l in ipairs(body) do
        local n = l:match('^' .. COMPARE_SIZE:gsub('%-', '%%-') .. '%s+(%d+)%s*$')
        if n then
          size = tonumber(n)
        elseif l:gsub('%s+$', ''):find('[^A-Za-z0-9+/=]') then
          -- Report only a line that is not base64: never file content
          bad = bad or compare_trim(l):sub(1, 200)
        else
          table.insert(data, l)
        end
      end
      if bad then
        return { state = 'error', body = '', error = bad }
      end
      local joined = table.concat(data, '\n')
      -- A mux client pane shows the end line before it has fetched every
      -- line above it: missing size line or too little data = read again
      if not size then
        return { state = 'incomplete', body = '', error = 'incomplete read: size line missing' }
      end
      local want = math.ceil(size / 3) * 4
      local got = #compare_normalize_b64(joined)
      if got < want then
        return { state = 'incomplete', body = '', error = 'incomplete read: ' .. got .. ' of ' .. want
          .. ' base64 characters arrived' }
      end
      if got > want then
        return { state = 'error', body = '', error = 'unexpected data: ' .. got .. ' base64 characters for '
          .. size .. ' bytes' }
      end
      return { state = 'ok', body = joined }
    else
      table.insert(body, raw)
    end
  end
  return { state = 'pending', body = '' }
end

-- True when the end line of `token` is in `text` (begin may be off-screen)
local function compare_has_end(text, token)
  local end_line = COMPARE_END .. token
  for raw in ((text or '') .. '\n'):gmatch('(.-)\r?\n') do
    if raw:gsub('[%s\r]+$', '') == end_line then
      return true
    end
  end
  return false
end

-- sh script for the diff tab: decode (or copy) both sides, show the diff,
-- always remove the four files on exit.
local function compare_diff_script(files, label_a, label_b, raw_a, raw_b)
  local q = shell_quote
  local function load(src, dst, raw)
    if raw then
      return 'cp ' .. q(src) .. ' ' .. q(dst)
    end
    return 'base64 -d < ' .. q(src) .. ' > ' .. q(dst)
  end
  return table.concat({
    'trap ' .. q('rm -f ' .. q(files.a_in) .. ' ' .. q(files.b_in) .. ' ' .. q(files.a) .. ' ' .. q(files.b)) .. ' EXIT',
    -- dash skips the EXIT trap on a signal (tab closed): exit normally instead
    "trap 'exit 1' HUP INT TERM",
    -- Started from the Dock, PATH lacks Homebrew, where delta usually is
    'PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"',
    load(files.a_in, files.a, raw_a) .. ' || exit 1',
    load(files.b_in, files.b, raw_b) .. ' || exit 1',
    'if cmp -s ' .. q(files.a) .. ' ' .. q(files.b) .. '; then',
    "  printf '%s\\n' 'Files are identical.' 'Press Enter to close.'",
    '  read -r _',
    '  exit 0',
    'fi',
    'if command -v delta >/dev/null 2>&1; then',
    '  diff -u --label ' .. q(label_a) .. ' --label ' .. q(label_b) .. ' ' .. q(files.a) .. ' ' .. q(files.b)
      .. ' | delta --side-by-side --paging=always',
    'else',
    '  diff -u --label ' .. q(label_a) .. ' --label ' .. q(label_b) .. ' ' .. q(files.a) .. ' ' .. q(files.b)
      .. ' | less -R',
    'fi',
  }, '\n')
end

local COMPARE_TIMEOUT = 30
local COMPARE_POLL = 0.3

local function compare_pane_label(p)
  local ok, title = pcall(function()
    return p:get_title()
  end)
  if not ok or not title or title == '' then
    title = 'pane ' .. tostring(p:pane_id())
  end
  return wezterm.truncate_right(title, 30)
end

local function compare_dir()
  return wezterm_runtime_dir() .. '/compare'
end

local function compare_write(path, text)
  local f, err = io.open(path, 'w')
  if not f then
    return false, err
  end
  f:write(text)
  f:close()
  return true
end

local function compare_remove(paths)
  for _, p in ipairs(paths) do
    os.remove(p)
  end
end

-- Both blocks are complete: show the result
local function compare_finish(window, pane, sides, token)
  local a, b = sides[1], sides[2]
  for _, s in ipairs(sides) do
    if s.result.state == 'error' then
      local first = s.result.error:match('^[^\n]*') or s.result.error
      wezterm.log_error('compare: remote error - token=' .. token .. ' pane=' .. s.pane:pane_id()
        .. ' path=' .. s.path .. ' error=' .. first)
      status_notice(window, s.label .. ': ' .. first)
      return
    end
  end
  local ra, rb = a.result, b.result
  local body_a = ra.state == 'ok' and compare_normalize_b64(ra.body) or ra.body
  local body_b = rb.state == 'ok' and compare_normalize_b64(rb.body) or rb.body
  wezterm.log_info('compare: blocks read - token=' .. token .. ' a=' .. ra.state .. '/' .. #body_a
    .. ' b=' .. rb.state .. '/' .. #body_b)
  if ra.state == rb.state and body_a == body_b then
    local size = #body_a
    if ra.state == 'ok' then
      local pad = select(2, body_a:gsub('=', ''))
      size = math.floor(#body_a * 3 / 4) - pad
    end
    wezterm.log_info('compare: identical - token=' .. token .. ' bytes=' .. size)
    status_notice(window, 'Files are identical (' .. size .. ' bytes)')
    return
  end

  local dir = compare_dir()
  local ok_mkdir = wezterm.run_child_process({ 'mkdir', '-p', '-m', '700', dir })
  if not ok_mkdir then
    wezterm.log_error('compare: cannot create temp dir - dir=' .. dir)
    status_notice(window, 'Compare failed: cannot create ' .. dir)
    return
  end
  local base = dir .. '/' .. token
  local files = {
    a_in = base .. (ra.state == 'ok' and '-a.b64' or '-a.txt'),
    b_in = base .. (rb.state == 'ok' and '-b.b64' or '-b.txt'),
    a = base .. '-a',
    b = base .. '-b',
  }
  local okw_a, err_a = compare_write(files.a_in, body_a)
  local okw_b, err_b = compare_write(files.b_in, body_b)
  if not okw_a or not okw_b then
    wezterm.log_error('compare: cannot write temp files - ' .. tostring(err_a or err_b))
    compare_remove({ files.a_in, files.b_in })
    status_notice(window, 'Compare failed: cannot write temp files')
    return
  end
  local label_a = a.label .. ':' .. a.path
  local label_b = b.label .. ':' .. b.path
  local script = compare_diff_script(files, label_a, label_b, ra.state == 'plain', rb.state == 'plain')
  wezterm.log_info('compare: opening diff tab - token=' .. token)
  window:perform_action(action.SpawnCommandInNewTab { domain = 'DefaultDomain', args = { 'sh', '-c', script } }, pane)
  if ra.state == 'plain' or rb.state == 'plain' then
    local who = ra.state == 'plain' and a.label or b.label
    status_notice(window, 'Compared as text, not byte-exact (no base64 on ' .. who .. ')')
  end
end

local compare_poll_safe

local function compare_poll(window, pane, sides, token, started)
  local done = true
  for _, s in ipairs(sides) do
    if not s.result then
      local ok, text = pcall(function()
        return s.pane:get_logical_lines_as_text(40)
      end)
      if not ok then
        wezterm.log_error('compare: pane gone - token=' .. token .. ' error=' .. tostring(text))
        status_notice(window, 'A pane closed during the comparison')
        return
      end
      if compare_has_end(text, token) then
        -- The end marker is on screen: read the whole block once
        local okf, full = pcall(function()
          local dims = s.pane:get_dimensions()
          return s.pane:get_logical_lines_as_text(dims.scrollback_rows)
        end)
        if not okf then
          wezterm.log_error('compare: pane gone - token=' .. token .. ' error=' .. tostring(full))
          status_notice(window, 'A pane closed during the comparison')
          return
        end
        local r = compare_extract(full, token)
        if r.state == 'pending' or r.state == 'incomplete' then
          -- Mux client panes fetch lines late: read again on the next tick.
          -- Still like this at the timeout: the begin marker scrolled out of
          -- the scrollback (pending) or lines are missing (incomplete).
          if not s.last then
            wezterm.log_info('compare: block not complete yet, reading again - token=' .. token
              .. ' pane=' .. s.pane:pane_id() .. ' state=' .. r.state .. ' ' .. tostring(r.error))
          end
          s.last = r
          done = false
        else
          s.result = r
        end
      else
        done = false
      end
    end
  end
  if done then
    compare_finish(window, pane, sides, token)
    return
  end
  if os.time() - started >= COMPARE_TIMEOUT then
    for _, s in ipairs(sides) do
      if not s.result then
        if s.last then
          local why = s.last.state == 'pending' and 'file too large for the scrollback' or s.last.error
          wezterm.log_error('compare: timeout, block incomplete - token=' .. token .. ' pane='
            .. s.pane:pane_id() .. ' reason=' .. why)
          status_notice(window, s.label .. ': ' .. why)
          return
        end
        wezterm.log_error('compare: timeout - token=' .. token .. ' pane=' .. s.pane:pane_id())
        status_notice(window, 'No answer from ' .. s.label .. ' in ' .. COMPARE_TIMEOUT
          .. ' s (is a shell prompt open?)')
        return
      end
    end
  end
  wezterm.time.call_after(COMPARE_POLL, function()
    compare_poll_safe(window, pane, sides, token, started)
  end)
end

-- A Lua error inside call_after only reaches the debug log: catch it and say so
compare_poll_safe = function(window, pane, sides, token, started)
  local ok, err = pcall(compare_poll, window, pane, sides, token, started)
  if not ok then
    wezterm.log_error('compare: failed - token=' .. token .. ' error=' .. tostring(err))
    pcall(status_notice, window, 'Compare failed, see the WezTerm log')
  end
end

-- Type the marked command into `pane` and the other pane, then poll
local function compare_run(window, pane, path_a, path_b, other)
  local token = string.format('%x%04x', os.time(), math.random(0, 0xffff))
  local sides = {
    { pane = pane, path = path_a, label = compare_pane_label(pane) },
    { pane = other, path = path_b, label = compare_pane_label(other) },
  }
  wezterm.log_info('compare: start - token=' .. token .. ' pane_a=' .. pane:pane_id() .. ' path_a=' .. path_a
    .. ' pane_b=' .. other:pane_id() .. ' path_b=' .. path_b)
  -- Typed into vim the command would edit the buffer: refuse full-screen programs
  for _, s in ipairs(sides) do
    local ok_alt, alt = pcall(function()
      return s.pane:is_alt_screen_active()
    end)
    if ok_alt and alt then
      wezterm.log_info('compare: refused - token=' .. token .. ' pane=' .. s.pane:pane_id() .. ' alt screen active')
      status_notice(window, s.label .. ' is running a full-screen program; go back to the shell prompt')
      return
    end
  end
  -- Leftovers of diff tabs that died without cleanup (WezTerm quit, crash)
  wezterm.background_child_process({ 'find', compare_dir(), '-type', 'f', '-mmin', '+1440', '-delete' })
  for _, s in ipairs(sides) do
    s.pane:send_text(compare_remote_command(s.path, token))
  end
  status_notice(window, 'Comparing ' .. (path_a == path_b and path_a or (path_a .. ' / ' .. path_b)) .. '…')
  compare_poll_safe(window, pane, sides, token, os.time())
end

-- input: 'path' or 'pathA :: pathB'; other_pane_id: nil = choose
local function compare_start(window, pane, input, other_pane_id)
  local path_a, path_b = compare_parse_paths(input)
  if not path_a then
    wezterm.log_info('compare: cancelled - empty path')
    return
  end
  if other_pane_id then
    local ok_pane, other = pcall(wezterm.mux.get_pane, other_pane_id)
    if not ok_pane or not other then
      status_notice(window, 'The chosen pane is gone')
      return
    end
    compare_run(window, pane, path_a, path_b, other)
    return
  end
  local others = {}
  for _, info in ipairs(pane:tab():panes_with_info()) do
    if info.pane:pane_id() ~= pane:pane_id() then
      table.insert(others, info)
    end
  end
  if #others == 0 then
    status_notice(window, 'This tab has only one pane')
    return
  end
  if #others == 1 then
    compare_run(window, pane, path_a, path_b, others[1].pane)
    return
  end
  local choices = {}
  for _, info in ipairs(others) do
    table.insert(choices, {
      id = tostring(info.pane:pane_id()),
      label = info.index .. ': ' .. compare_pane_label(info.pane) .. ' — ' .. pane_short_cwd(info.pane),
    })
  end
  window:perform_action(action.InputSelector {
    title = 'Compare with which pane?',
    choices = choices,
    fuzzy = true,
    action = wezterm.action_callback(function(win, p, id)
      if not id then
        wezterm.log_info('compare: cancelled - no pane chosen')
        return
      end
      compare_start(win, pane, input, tonumber(id))
    end),
  }, pane)
end

local compare_file = wezterm.action_callback(function(window, pane)
  window:perform_action(action.PromptInputLine {
    description = 'Compare a file with another pane: path, or pathA :: pathB',
    action = wezterm.action_callback(function(win, p, line)
      if not line then
        wezterm.log_info('compare: cancelled')
        return
      end
      compare_start(win, pane, line, nil)
    end),
  }, pane)
end)

-- Entries start with a group name ("Sync:", "Pane:") so typing it lists the
-- group together (the palette has no sections).
local function own_palette_head()
  return {
    { brief = 'Sync: input on/off for this tab', icon = 'md_sync', action = sync_toggle },
    { brief = 'Sync: exclude / include this pane', icon = 'md_eye_off_outline', action = sync_exclude_toggle },
    { brief = 'Pane: move (bring here / to a new tab / window)', icon = 'md_swap_horizontal', action = pane_move_picker },
    { brief = 'Pane: compare a file with another pane…', icon = 'md_file_compare', action = compare_file },
  }
end

local function own_palette_tail()
  return {
    -- Pane rotation: no key binding, plain actions (work while syncing too)
    { brief = 'Pane: rotate clockwise', icon = 'md_rotate_right', action = action.RotatePanes 'Clockwise' },
    { brief = 'Pane: rotate counter-clockwise', icon = 'md_rotate_left', action = action.RotatePanes 'CounterClockwise' },
    { brief = 'Pane: gather tabs on the right here (auto layout)', icon = 'md_view_grid_plus', action = pane_gather_right },
    { brief = 'Pane: disband this tab (every other pane to its own tab)', icon = 'md_tab_plus',
      action = wezterm.action_callback(function(window, pane)
        pane_layout_apply(window, pane, 'disband', false)
      end) },
    { brief = 'Pane: change layout of this tab…', icon = 'md_view_dashboard_outline', action = pane_layout_picker },
  }
end

-- Swapping uses WezTerm's pane picker, a modal like the palette itself. Its
-- actions are sync-safe (see swap_plan), so the sync picker lists them too;
-- they stay out of M.palette_entries so configs that build their own palette
-- keep the old split.
local function own_palette_only()
  return {
    { brief = 'Pane: swap with another pane (pick it)', icon = 'md_swap_horizontal_bold',
      action = swap_with_active },
    { brief = 'Pane: swap with another pane, keep focus here', icon = 'md_swap_horizontal_variant',
      action = swap_keep_focus },
  }
end

-- WezTerm commands offered in the sync-safe picker next to the palette entries
local SYNC_PICKER_BUILTINS = {
  { 'Pane: split right', 'md_arrow_split_vertical', action.SplitHorizontal { domain = 'CurrentPaneDomain' } },
  { 'Pane: split down', 'md_arrow_split_horizontal', action.SplitVertical { domain = 'CurrentPaneDomain' } },
  { 'Pane: zoom / unzoom', 'md_magnify_plus_outline', zoom_toggle },
  { 'Pane: close', 'md_close_box_outline', action.CloseCurrentPane { confirm = true } },
  { 'Tab: new tab', 'md_tab_plus', action.SpawnTab 'CurrentPaneDomain' },
  { 'Tab: navigator', 'md_tab', action.ShowTabNavigator },
  { 'Tools: launcher', 'md_rocket_launch', action.ShowLauncher },
  { 'Find: search scrollback', 'md_text_search', action.Search 'CurrentSelectionOrEmptyString' },
  { 'Find: quick select (hash, path, URL...)', 'md_cursor_default_click', action.QuickSelect },
  { 'Scrollback: copy mode', 'md_select', action.ActivateCopyMode },
  { 'Scrollback: clear', 'md_delete_sweep', action.ClearScrollback 'ScrollbackAndViewport' },
  { 'Font: bigger', 'md_format_font_size_increase', action.IncreaseFontSize },
  { 'Font: smaller', 'md_format_font_size_decrease', action.DecreaseFontSize },
  { 'Font: reset size', 'md_format_size', action.ResetFontSize },
  { 'Window: full screen on/off', 'md_fullscreen', action.ToggleFullScreen },
  { 'Config: reload', 'md_reload', action.ReloadConfiguration },
  { 'Config: debug overlay (Lua REPL)', 'md_bug', action.ShowDebugOverlay },
}

-- Sync-safe command picker. While sync input is on, every key is bound in the
-- sync key table, and WezTerm checks key bindings BEFORE the command palette
-- (a modal, not a pane) sees a key, so the palette cannot be typed into. The
-- palette's closing is invisible to Lua, so sync cannot be paused around it.
-- Instead, while the sync table is active, the palette key opens this picker:
-- an InputSelector is an overlay pane, which sync already sends keys to alone.
-- It lists the palette entries plus a selection of WezTerm's own commands.
local function make_command_palette_or_picker(palette_entries)
  local sync_picker_entries = {}
  for _, e in ipairs(palette_entries) do
    table.insert(sync_picker_entries, { brief = e.brief, icon = e.icon, action = e.action })
  end
  for _, e in ipairs(SYNC_PICKER_BUILTINS) do
    table.insert(sync_picker_entries, { brief = e[1], icon = e[2], action = e[3] })
  end

  local sync_picker_choices = {}
  for i, e in ipairs(sync_picker_entries) do
    local icon = ''
    pcall(function()
      icon = (wezterm.nerdfonts[e.icon] or '') .. '  '
    end)
    table.insert(sync_picker_choices, { id = tostring(i), label = icon .. e.brief })
  end

  return wezterm.action_callback(function(window, pane)
    if window:active_key_table() ~= SYNC_TABLE then
      window:perform_action(action.ActivateCommandPalette, pane)
      return
    end
    wezterm.log_info('command picker: sync key table active, opening sync-safe picker - window='
      .. tostring(window:window_id()))
    window:perform_action(action.InputSelector {
      title = 'Commands (sync is on)',
      description = 'Sync is on: this list replaces the command palette. Type to filter, Enter to run, Esc to close',
      fuzzy = true,
      choices = sync_picker_choices,
      action = wezterm.action_callback(function(win, p, id, label)
        if not id then
          return -- cancelled
        end
        local entry = sync_picker_entries[tonumber(id)]
        if not entry then
          wezterm.log_error('command picker: unknown choice id=' .. tostring(id))
          return
        end
        wezterm.log_info('command picker: running "' .. entry.brief .. '" pane=' .. tostring(p:pane_id()))
        local ok, err = pcall(function()
          win:perform_action(entry.action, p)
        end)
        if not ok then
          wezterm.log_error('command picker: action failed - "' .. entry.brief .. '" error=' .. tostring(err))
        end
      end),
    }, pane)
  end)
end

-- --- 5. PUBLIC API ---

-- Default options; every key can be overridden in apply_to_config(config, opts)
local DEFAULTS = {
  -- Keyboard layout for sync input: 'auto' (detect on macOS, else 'us'),
  -- a preset name ('turkish_q_pc', 'us') or a custom table (see SYNC_LAYOUTS)
  layout = 'auto',
  -- macOS: Cmd+Shift. Windows / Linux: Ctrl+Shift (Cmd = the Super key
  -- there, often taken by the desktop); exclude moves to O because
  -- Ctrl+Shift+X is WezTerm's copy mode
  sync_toggle_key = { key = 'E', mods = IS_MAC and 'CMD|SHIFT' or 'CTRL|SHIFT' },
  sync_exclude_key = { key = IS_MAC and 'X' or 'O', mods = IS_MAC and 'CMD|SHIFT' or 'CTRL|SHIFT' },
  pane_move_key = { key = 'J', mods = IS_MAC and 'CMD|SHIFT' or 'CTRL|SHIFT' },
  -- Compare a file with another pane (false: no key binding). Ctrl+Shift+K
  -- is WezTerm's clear-scrollback elsewhere, so Y there
  compare_key = { key = IS_MAC and 'K' or 'Y', mods = IS_MAC and 'CMD|SHIFT' or 'CTRL|SHIFT' },
  -- Existing binding of this key is pointed at the sync-safe palette/picker;
  -- it is added when the config has none.
  command_palette_key = { key = 'P', mods = IS_MAC and 'CMD|SHIFT' or 'CTRL|SHIFT' },
  -- Mouse wheel scrolls all synced panes together
  sync_mouse_wheel = true,
  -- While syncing, a click with these mods excludes / includes the clicked
  -- pane (like sync_exclude_key, without focusing it first). Shift also
  -- bypasses mouse reporting, so it works over vim / htop. false: off
  sync_exclude_click = { mods = IS_MAC and 'CMD|SHIFT' or 'CTRL|SHIFT' },
  -- With sync off, the exclude key / click starts sync on that pane alone;
  -- further presses / clicks add panes. false: they do nothing without sync
  sync_select_start = true,
  -- Register 'augment-command-palette' with the plugin's entries plus
  -- extra_palette_entries (false: build the palette yourself, see
  -- M.palette_entries)
  command_palette = true,
  extra_palette_entries = {},
  -- Dim inactive panes so the focused one stands out (WezTerm's default is
  -- saturation 0.9 / brightness 0.8); false leaves config.inactive_pane_hsb
  inactive_pane_hsb = { saturation = 0.7, brightness = 0.65 },
  -- Mark in front of the title of tabs with 2+ panes (via M.tab_mark):
  -- 'grid' = a grid, replaced by the focus icon while a pane is zoomed;
  -- 'count' (or true) = boxed pane count (2-9, 9+); false = focus icon only
  pane_count_mark = 'grid',
  -- A synced tab's title is always drawn in the session color; true also
  -- puts a "⟳ " mark in front of it (via M.tab_mark)
  sync_tab_icon = false,
  -- true: draw a window border in the session color while the active tab is
  -- synced (the split lines get the color either way)
  sync_border = false,
  -- function(window, pane): redraw your right status now (optional)
  refresh_status = nil,
}

local function merged_opts(opts)
  local o = {}
  for k, v in pairs(DEFAULTS) do
    o[k] = v
  end
  for k, v in pairs(opts or {}) do
    o[k] = v
  end
  return o
end

-- Every palette entry of the plugin, with `extra` (your own entries) placed
-- between the Sync/Pane-move entries and the pane tools.
function M.palette_entries(extra)
  local list = {}
  for _, group in ipairs({ own_palette_head(), extra or {}, own_palette_tail() }) do
    for _, e in ipairs(group) do
      table.insert(list, e)
    end
  end
  return list
end

-- Palette-only entries: the pane swaps (sync-safe, but not part of
-- M.palette_entries)
function M.palette_only_entries()
  return own_palette_only()
end

function M.apply_to_config(c, opts)
  config = c
  local o = merged_opts(opts)
  refresh_status_fn = o.refresh_status
  pane_mark_mode = pane_mark_mode_of(o.pane_count_mark)
  sync_tab_icon_on = o.sync_tab_icon == true
  sync_border_on = o.sync_border == true
  sync_select_start_on = o.sync_select_start ~= false
  wezterm.log_info('panes-in-sync: applying - layout=' .. (type(o.layout) == 'table' and 'custom' or tostring(o.layout))
    .. ' sync=' .. o.sync_toggle_key.mods .. '+' .. o.sync_toggle_key.key
    .. ' exclude=' .. o.sync_exclude_key.mods .. '+' .. o.sync_exclude_key.key
    .. ' move=' .. o.pane_move_key.mods .. '+' .. o.pane_move_key.key
    .. ' compare=' .. (o.compare_key and (o.compare_key.mods .. '+' .. o.compare_key.key) or 'off')
    .. ' pane_count_mark=' .. tostring(pane_mark_mode)
    .. ' sync_tab_icon=' .. tostring(sync_tab_icon_on)
    .. ' sync_border=' .. tostring(sync_border_on)
    .. ' select_start=' .. tostring(sync_select_start_on)
    .. ' exclude_click=' .. (o.sync_exclude_click and o.sync_exclude_click.mods or 'off')
    .. ' palette=' .. tostring(o.command_palette)
    .. ' extra_entries=' .. tostring(#(o.extra_palette_entries or {})))

  config.keys = config.keys or {}
  -- Off macOS, Ctrl+Shift+letter may arrive as the upper or the lower case
  -- letter (WezTerm's own defaults bind both), so bind both there
  local function bind(k, act)
    table.insert(config.keys, { key = k.key, mods = k.mods, action = act })
    if not IS_MAC and k.key:match('^%u$') then
      table.insert(config.keys, { key = k.key:lower(), mods = k.mods, action = act })
    end
  end
  bind(o.sync_toggle_key, sync_toggle)
  bind(o.sync_exclude_key, sync_exclude_toggle)
  bind(o.pane_move_key, pane_move_picker)
  if o.compare_key then
    bind(o.compare_key, compare_file)
  end

  if o.sync_mouse_wheel then
    -- Added to the default mouse bindings, which stay in place
    config.mouse_bindings = config.mouse_bindings or {}
    table.insert(config.mouse_bindings, { event = { Down = { streak = 1, button = { WheelUp = 1 } } }, mods = 'NONE', action = sync_wheel })
    table.insert(config.mouse_bindings, { event = { Down = { streak = 1, button = { WheelDown = 1 } } }, mods = 'NONE', action = sync_wheel })
  end

  if o.sync_exclude_click then
    -- Down toggles; Up is bound to Nop so no default click action runs too.
    -- WezTerm hands the binding the pane under the mouse.
    config.mouse_bindings = config.mouse_bindings or {}
    table.insert(config.mouse_bindings, { event = { Down = { streak = 1, button = 'Left' } },
      mods = o.sync_exclude_click.mods, action = sync_exclude_toggle })
    table.insert(config.mouse_bindings, { event = { Up = { streak = 1, button = 'Left' } },
      mods = o.sync_exclude_click.mods, action = action.Nop })
  end

  if o.inactive_pane_hsb then
    config.inactive_pane_hsb = o.inactive_pane_hsb
  end

  local entries = M.palette_entries(o.extra_palette_entries)
  if o.command_palette then
    local all = {}
    for _, e in ipairs(entries) do
      table.insert(all, e)
    end
    for _, e in ipairs(own_palette_only()) do
      table.insert(all, e)
    end
    wezterm.on('augment-command-palette', function(window, pane)
      return all
    end)
  end

  -- Point the command palette key at the picker-aware callback
  local picker_entries = {}
  for _, group in ipairs({ entries, own_palette_only() }) do
    for _, e in ipairs(group) do
      table.insert(picker_entries, e)
    end
  end
  local picker = make_command_palette_or_picker(picker_entries)
  local found = false
  for _, k in ipairs(config.keys) do
    if (k.key == o.command_palette_key.key or (not IS_MAC and k.key == o.command_palette_key.key:lower()))
      and k.mods == o.command_palette_key.mods then
      k.action = picker
      found = true
    end
  end
  if not found then
    bind(o.command_palette_key, picker)
  end

  -- Sync-input key table, built from the final config.keys (your own
  -- SendString / paste bindings are mirrored too), so call this last
  config.key_tables = config.key_tables or {}
  config.key_tables[SYNC_TABLE] = sync_key_table(config.keys, sync_resolve_layout(o.layout))
end

-- Follow tab switches (window border, split color, key table). Call from
-- your 'update-right-status' handler.
function M.reconcile(window, pane)
  local ok, err = pcall(function()
    sync_reconcile(window, pane)
  end)
  if not ok then
    wezterm.log_error('sync reconcile failed - ' .. tostring(err))
  end
end

-- Format cells for the right status: the current notice, the ZOOM badge and
-- the SYNC badge (empty list when none applies). Put them in front of your
-- own cells.
function M.status_cells(window, pane)
  local cells = {}
  local notice = status_notices[window:window_id()]
  if notice then
    for _, c in ipairs({
      { Background = { AnsiColor = 'Olive' } },
      { Foreground = { AnsiColor = 'Black' } },
      { Attribute = { Intensity = 'Bold' } },
      { Text = ' ' .. wezterm.nerdfonts.md_information_outline .. ' ' .. notice.text .. ' ' },
      'ResetAttributes',
      { Text = ' ' },
    }) do
      table.insert(cells, c)
    end
  end
  local active_tab = window:active_tab()
  local zoom_count = active_tab and zoom_pane_count(active_tab:tab_id()) or nil
  if zoom_count then
    for _, c in ipairs({
      { Background = { AnsiColor = 'Silver' } },
      { Foreground = { AnsiColor = 'Black' } },
      { Attribute = { Intensity = 'Bold' } },
      { Text = ' ' .. ZOOM_GLYPH .. ' ZOOM 1/' .. tostring(zoom_count) .. ' ' },
      'ResetAttributes',
      { Text = ' ' },
    }) do
      table.insert(cells, c)
    end
  end
  local slot = active_tab and sync_tab_slot(active_tab:tab_id()) or nil
  if slot then
    for _, c in ipairs({
      { Background = { AnsiColor = sync_color_entry(slot).name } },
      { Foreground = { AnsiColor = 'Black' } },
      { Attribute = { Intensity = 'Bold' } },
      { Text = ' ' .. sync_status_text(window, pane) .. ' ' },
      'ResetAttributes',
      { Text = ' ' },
    }) do
      table.insert(cells, c)
    end
  end
  return cells
end

-- Cells and width of the marks; slot = the tab's sync color slot or nil.
-- The fancy tab bar draws the whole title in the color of its first
-- character, so on a synced tab the pane count gets the session color too.
local function tab_mark_cells(count, zoomed, mode, slot, show_icon)
  local cells, width = {}, 0
  local pane_cells, pane_width = pane_mark_cells(count, zoomed, mode)
  if pane_cells and slot then
    table.insert(cells, { Foreground = { AnsiColor = sync_color_entry(slot).name } })
  end
  if pane_cells then
    for _, c in ipairs(pane_cells) do
      table.insert(cells, c)
    end
    width = width + pane_width
  end
  if slot then
    table.insert(cells, { Foreground = { AnsiColor = sync_color_entry(slot).name } })
    -- Without the icon the color cell comes last: it colors the title text
    if show_icon then
      table.insert(cells, { Attribute = { Intensity = 'Bold' } })
      table.insert(cells, { Text = '⟳ ' })
      table.insert(cells, 'ResetAttributes')
      width = width + 2
    end
  end
  if #cells == 0 then
    return nil
  end
  return cells, width
end

-- Mark cells for the front of a tab title in 'format-tab-title', nil when
-- the tab needs none: the session color for a synced tab (with a "⟳ " mark
-- when option sync_tab_icon is on; the width can be 0 without it), and the
-- zoom glyph for a zoomed tab. The second value is the width in cells.
function M.tab_mark(tab_id)
  local count, zoomed = tab_pane_state(tab_id)
  return tab_mark_cells(count, zoomed, pane_mark_mode, sync_tab_slot(tab_id), sync_tab_icon_on)
end

-- Call after window:set_config_overrides() (e.g. a light/dark toggle): the
-- override change clears the key table stack and changes the palette, so the
-- sync key table is re-pushed and excluded panes are re-tinted.
function M.after_overrides_change(window)
  local ok, err = pcall(function()
    sync_reconcile(window, window:active_pane())
  end)
  if not ok then
    wezterm.log_error('panes-in-sync: after_overrides_change failed - ' .. tostring(err))
  end
  wezterm.emit(REPAINT_EVENT, window)
end

-- Show a short message in the right status bar (via M.status_cells)
M.notice = status_notice

-- Actions, for your own key bindings or palette entries
M.actions = {
  sync_toggle = sync_toggle,
  sync_exclude_toggle = sync_exclude_toggle,
  pane_move = pane_move_picker,
  gather_right = pane_gather_right,
  layout_picker = pane_layout_picker,
  zoom_toggle = zoom_toggle,
  compare_file = compare_file,
  swap_with_active = swap_with_active,
  swap_keep_focus = swap_keep_focus,
}

-- Lay out the active tab: kind = two_columns | side_by_side | stacked | grid
-- | main_left | main_top | disband; gather_right also pulls in the tabs on
-- the right of the active tab
M.apply_layout = function(window, pane, kind, gather_right)
  pane_layout_apply(window, pane, kind, gather_right)
end

-- Internal: compare helpers, exposed for tests/compare_spec.lua
M._compare = {
  parse_paths = compare_parse_paths,
  remote_command = compare_remote_command,
  extract = compare_extract,
  normalize_b64 = compare_normalize_b64,
  has_end = compare_has_end,
  diff_script = compare_diff_script,
  start = compare_start,
}

-- For tests/sync_frame_spec.lua
M._frame = {
  geometry = frame_geometry,
  set = sync_border,
  stale = frame_is_stale,
  color = sync_slot_color,
  needs_redraw = sync_needs_redraw,
}

-- Internals of the sync-safe swap, exposed for tests/sync_mouse_swap_spec.lua
M._select = {
  step = sync_select_step,
  enabled = function()
    return sync_select_start_on
  end,
}

M._swap = {
  plan = swap_plan,
  signature = swap_signature,
  should_resume = swap_should_resume,
  timeout = SWAP_PAUSE_TIMEOUT,
  status_text = function(window, pane)
    return sync_status_text(window, pane)
  end,
  set_pause = function(window_id, pause)
    swap_pauses[window_id] = pause
  end,
}

-- Internals of the tab marks, exposed for tests/tab_mark_spec.lua
M._tabmark = {
  pane_mark = pane_mark_cells,
  cells = tab_mark_cells,
  pane_mark_mode = function()
    return pane_mark_mode
  end,
  icon_enabled = function()
    return sync_tab_icon_on
  end,
}

return M
