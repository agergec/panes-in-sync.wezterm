-- Unit tests for the sync border size (M._frame): the border takes its space
-- from the window padding, so the panes keep their size. Run with
-- tests/run.sh (loaded as a WezTerm config). Results go to $PIS_TEST_OUT.
local wezterm = require 'wezterm'
local out = assert(io.open(os.getenv('PIS_TEST_OUT'), 'w'))
local ok_load, pis = pcall(dofile, os.getenv('PIS_ROOT') .. '/plugin/init.lua')
if not ok_load then
  out:write('FAILED load: ' .. tostring(pis) .. '\n')
  out:close()
  return {}
end
local F = pis._frame or {}

local function eq(a, b, what)
  if a ~= b then
    error((what or 'value') .. ': expected ' .. tostring(b) .. ', got ' .. tostring(a), 2)
  end
end

local function pad_eq(p, l, r, t, b)
  eq(p.left, l, 'left')
  eq(p.right, r, 'right')
  eq(p.top, t, 'top')
  eq(p.bottom, b, 'bottom')
end

-- 19x45 px cells in a 1500x1000 window at 144 dpi: border 8 px / 9 px
local METRICS = { cell_w = 19, cell_h = 45, win_w = 1500, win_h = 1000, dpi = 144 }

-- Fake window; overrides are kept like WezTerm keeps them
local next_id = 9000
local function fake_window(padding, overrides)
  next_id = next_id + 1
  local id = next_id
  local w = { ov = overrides or {}, cell_w = 19, cell_h = 45, sets = 0 }
  function w:window_id() return id end
  function w:get_config_overrides() return self.ov end
  function w:set_config_overrides(o) self.ov = o; self.sets = self.sets + 1 end
  function w:effective_config() return { window_padding = self.ov.window_padding or padding } end
  function w:get_dimensions() return { pixel_width = 1500, pixel_height = 1000, dpi = 144 } end
  function w:active_tab()
    return { get_size = function()
      return { cols = 70, rows = 20, pixel_width = 70 * w.cell_w, pixel_height = 20 * w.cell_h }
    end }
  end
  return w
end
local CELLS = { left = '1cell', right = '1cell', top = '1cell', bottom = '0.5cell' }

local tests = {}

tests.geometry_cells = function()
  local g = F.geometry(METRICS, CELLS)
  eq(g.border_x, 8, 'border_x')
  eq(g.border_y, 9, 'border_y')
  pad_eq(g.padding, 11, 11, 36, 13)
end

tests.geometry_numbers_and_px = function()
  pad_eq(F.geometry(METRICS, { left = 20, right = '20px', top = 10, bottom = '9px' }).padding, 12, 12, 1, 0)
end

tests.geometry_pt_and_percent = function()
  -- 10pt at 144 dpi = 20 px; 2% of 1500 = 30 px; 5% of 1000 = 50 px
  pad_eq(F.geometry(METRICS, { left = '10pt', right = '2%', top = '5%', bottom = '10pt' }).padding, 12, 22, 41, 11)
end

tests.geometry_thin_padding_stops_at_zero = function()
  pad_eq(F.geometry(METRICS, { left = 0, right = 3, top = 0, bottom = 0 }).padding, 0, 0, 0, 0)
end

tests.geometry_unknown_unit_is_nil = function()
  eq(F.geometry(METRICS, { left = '1em', right = 0, top = 0, bottom = 0 }), nil, 'geometry')
  eq(F.geometry(METRICS, nil), nil, 'geometry')
end

tests.border_on_takes_space_from_padding = function()
  local w = fake_window(CELLS)
  F.set(w, 'red')
  eq(w.ov.window_frame.border_left_width, '8px', 'left width')
  eq(w.ov.window_frame.border_bottom_height, '9px', 'bottom height')
  eq(w.ov.window_frame.border_left_color, 'red', 'color')
  eq(w.ov.colors.split, 'red', 'split')
  pad_eq(w.ov.window_padding, 11, 11, 36, 13)
end

tests.border_off_restores_everything = function()
  local w = fake_window(CELLS, { color_scheme = 'X' })
  F.set(w, 'red')
  F.set(w, nil)
  eq(w.ov.window_frame, nil, 'frame')
  eq(w.ov.window_padding, nil, 'padding')
  eq(w.ov.colors, nil, 'colors')
  eq(w.ov.color_scheme, 'X', 'other override')
end

tests.border_off_restores_own_padding_override = function()
  local w = fake_window(CELLS, { window_padding = { left = 30, right = 30, top = 30, bottom = 30 } })
  F.set(w, 'red')
  pad_eq(w.ov.window_padding, 22, 22, 21, 21)
  F.set(w, nil)
  pad_eq(w.ov.window_padding, 30, 30, 30, 30)
end

tests.recolor_does_not_shrink_padding_twice = function()
  local w = fake_window(CELLS)
  F.set(w, 'red')
  F.set(w, 'blue')
  eq(w.ov.window_frame.border_left_color, 'blue', 'color')
  pad_eq(w.ov.window_padding, 11, 11, 36, 13)
  F.set(w, nil)
  eq(w.ov.window_padding, nil, 'padding')
end

tests.font_size_change_is_stale_until_redrawn = function()
  local w = fake_window(CELLS)
  eq(F.stale(w), false, 'no border')
  F.set(w, 'red')
  eq(F.stale(w), false, 'fresh')
  w.cell_w, w.cell_h = 24, 56
  eq(F.stale(w), true, 'after font size change')
  F.set(w, 'red')
  eq(F.stale(w), false, 'redrawn')
  -- border 10 / 11 px
  pad_eq(w.ov.window_padding, 14, 14, 45, 17)
end

tests.unknown_unit_keeps_padding_alone = function()
  local w = fake_window({ left = '1em', right = 0, top = 0, bottom = 0 })
  F.set(w, 'red')
  eq(w.ov.window_frame.border_left_width, '0.4cell', 'left width')
  eq(w.ov.window_padding, nil, 'padding')
  eq(F.stale(w), false, 'not stale')
end

-- Session color when the scheme is not a built-in one

local function color_window(scheme, palette)
  local w = fake_window(CELLS, { color_scheme = scheme })
  w.config_reads = 0
  function w:effective_config()
    self.config_reads = self.config_reads + 1
    return { window_padding = CELLS, resolved_palette = palette }
  end
  return w
end
local PALETTE = { ansi = { '#000000', '#aa0000', '#00aa00', '#aaaa00', '#0000aa', '#aa00aa', '#00aaaa', '#aaaaaa' } }

-- Without any scheme or colors WezTerm reports a palette with no ansi list
tests.color_without_scheme_comes_from_the_default_colors = function()
  pis.apply_to_config({ keys = {} }, { command_palette = false })
  local default = wezterm.color.get_default_colors().ansi
  local w = color_window(nil, {})
  eq(F.color(w, 1), default[2], 'first session')
  eq(F.color(w, 2) ~= F.color(w, 1), true, 'second session differs')
  eq(w.config_reads, 1, 'config read once')
end

tests.color_of_custom_scheme_comes_from_the_palette = function()
  pis.apply_to_config({ keys = {} }, { command_palette = false })
  eq(F.color(color_window('My own scheme', PALETTE), 1), '#aa0000', 'color')
end

tests.color_falls_back_to_red = function()
  pis.apply_to_config({ keys = {} }, { command_palette = false })
  local w = color_window('Unreadable scheme', nil)
  function w:effective_config() error('not available') end
  eq(F.color(w, 1), 'red', 'color')
end

tests.color_of_builtin_scheme_is_unchanged = function()
  pis.apply_to_config({ keys = {}, color_scheme = 'Catppuccin Mocha' }, { command_palette = false })
  local w = color_window(nil, PALETTE)
  eq(F.color(w, 1), '#f38ba8', 'color')
  eq(w.config_reads, 0, 'config not read')
end

-- Option sync_border (off by default)

local function border_option(value)
  pis.apply_to_config({ keys = {} }, { command_palette = false, sync_border = value })
end

tests.option_border_is_off_by_default = function()
  border_option(nil)
  local w = fake_window(CELLS)
  F.set(w, 'red')
  eq(w.ov.window_frame, nil, 'frame')
  eq(w.ov.window_padding, nil, 'padding')
  eq(w.ov.colors.split, 'red', 'split lines keep the color')
  F.set(w, nil)
  eq(w.ov.colors, nil, 'colors after off')
end

tests.option_redraw_only_when_something_changed = function()
  for _, on in ipairs({ true, false }) do
    border_option(on)
    local w = fake_window(CELLS)
    eq(F.needs_redraw(w, nil), false, 'not synced')
    eq(F.needs_redraw(w, 'red'), true, 'sync turned on')
    F.set(w, 'red')
    eq(F.needs_redraw(w, 'red'), false, 'unchanged')
    eq(F.needs_redraw(w, 'blue'), true, 'other session')
    eq(F.needs_redraw(w, nil), true, 'sync turned off')
    F.set(w, nil)
    eq(F.needs_redraw(w, nil), false, 'off')
  end
end

tests.option_change_while_synced_is_applied = function()
  border_option(true)
  local w = fake_window(CELLS)
  F.set(w, 'red')
  border_option(false)
  eq(F.needs_redraw(w, 'red'), true, 'border still drawn')
  F.set(w, 'red')
  eq(w.ov.window_frame, nil, 'frame')
  eq(w.ov.window_padding, nil, 'padding')
  border_option(true)
  eq(F.needs_redraw(w, 'red'), true, 'border missing')
  F.set(w, 'red')
  pad_eq(w.ov.window_padding, 11, 11, 36, 13)
end

local names = {}
for name in pairs(tests) do
  table.insert(names, name)
end
table.sort(names)
local failed = 0
for _, name in ipairs(names) do
  pis.apply_to_config({ keys = {} }, { command_palette = false, sync_border = true })
  local ok, err = pcall(tests[name])
  if not ok then
    failed = failed + 1
    out:write('FAIL ' .. name .. ': ' .. tostring(err) .. '\n')
  end
end
if failed == 0 then
  out:write('PASS ' .. #names .. '\n')
else
  out:write('FAILED ' .. failed .. ' of ' .. #names .. '\n')
end
out:close()
return {}
