-- Unit tests for the tab marks (M._tabmark): the boxed pane count in front
-- of the title of tabs with 2+ panes, and the zoom mark. Run with
-- tests/run.sh (loaded as a WezTerm config). Results go to $PIS_TEST_OUT.
local wezterm = require 'wezterm'
local out = assert(io.open(os.getenv('PIS_TEST_OUT'), 'w'))
local ok_load, pis = pcall(dofile, os.getenv('PIS_ROOT') .. '/plugin/init.lua')
if not ok_load then
  out:write('FAILED load: ' .. tostring(pis) .. '\n')
  out:close()
  return {}
end
local T = pis._tabmark or {}

local function eq(a, b, what)
  if a ~= b then
    error((what or 'value') .. ': expected ' .. tostring(b) .. ', got ' .. tostring(a), 2)
  end
end

-- Concatenated Text of a cell list
local function text_of(cells)
  local parts = {}
  for _, c in ipairs(cells or {}) do
    if type(c) == 'table' and c.Text then
      table.insert(parts, c.Text)
    end
  end
  return table.concat(parts)
end

-- WezTerm's fancy tab bar colors the whole title like its first character
local function color_of_first_text(cells)
  local color
  for _, c in ipairs(cells or {}) do
    if type(c) == 'table' and c.Foreground then
      color = c.Foreground.AnsiColor
    elseif type(c) == 'table' and c.Text then
      return color
    end
  end
end

local nf = wezterm.nerdfonts
local ZOOM = nf.md_image_filter_center_focus
local GRID = nf.md_view_grid

local tests = {}

tests.single_pane_has_no_mark = function()
  eq(T.pane_mark(1, false, 'count'), nil, 'cells')
end

tests.no_panes_has_no_mark = function()
  eq(T.pane_mark(0, false, 'count'), nil, 'cells')
end

tests.split_tab_shows_boxed_count = function()
  local cells, width = T.pane_mark(3, false, 'count')
  eq(text_of(cells), nf.md_numeric_3_box .. ' ', 'text')
  eq(width, wezterm.column_width(nf.md_numeric_3_box .. ' '), 'width')
end

tests.two_panes_show_boxed_two = function()
  eq(text_of(T.pane_mark(2, false, 'count')), nf.md_numeric_2_box .. ' ', 'text')
end

tests.nine_panes_show_boxed_nine = function()
  eq(text_of(T.pane_mark(9, false, 'count')), nf.md_numeric_9_box .. ' ', 'text')
end

tests.over_nine_panes_show_nine_plus_box = function()
  eq(text_of(T.pane_mark(10, false, 'count')), nf.md_numeric_9_plus_box .. ' ', 'text')
  eq(text_of(T.pane_mark(23, false, 'count')), nf.md_numeric_9_plus_box .. ' ', 'text')
end

tests.zoomed_tab_shows_zoom_glyph_and_boxed_count = function()
  local cells, width = T.pane_mark(4, true, 'count')
  local want = ZOOM .. ' ' .. nf.md_numeric_4_box .. ' '
  eq(text_of(cells), want, 'text')
  eq(width, wezterm.column_width(want), 'width')
end

tests.mark_is_bold_and_resets = function()
  local cells = T.pane_mark(2, false, 'count')
  eq(cells[1].Attribute and cells[1].Attribute.Intensity, 'Bold', 'first cell')
  eq(cells[#cells], 'ResetAttributes', 'last cell')
end

tests.count_off_keeps_zoom_glyph_only = function()
  local cells, width = T.pane_mark(3, true, false)
  eq(text_of(cells), ZOOM .. ' ', 'text')
  eq(width, wezterm.column_width(ZOOM .. ' '), 'width')
end

tests.count_off_unzoomed_has_no_mark = function()
  eq(T.pane_mark(3, false, false), nil, 'cells')
end

-- Grid mark (default): one icon, replaced by the focus icon when zoomed

tests.grid_marks_a_split_tab = function()
  local cells, width = T.pane_mark(3, false, 'grid')
  eq(text_of(cells), GRID .. ' ', 'text')
  eq(width, wezterm.column_width(GRID .. ' '), 'width')
  eq(text_of(T.pane_mark(12, false, 'grid')), GRID .. ' ', 'many panes')
end

tests.grid_becomes_the_focus_icon_when_zoomed = function()
  local cells, width = T.pane_mark(3, true, 'grid')
  eq(text_of(cells), ZOOM .. ' ', 'text')
  eq(width, wezterm.column_width(ZOOM .. ' '), 'width')
end

tests.grid_not_on_a_single_pane = function()
  eq(T.pane_mark(1, false, 'grid'), nil, 'cells')
end

tests.grid_has_the_sync_color = function()
  local want = color_of_first_text(T.cells(1, false, 'grid', 2, true))
  eq(color_of_first_text(T.cells(3, false, 'grid', 2, false)), want, 'grid')
  eq(color_of_first_text(T.cells(3, true, 'grid', 2, false)), want, 'focus')
end

-- Option pane_count_mark: 'grid' (default), true = boxed number, false = off

local function mode_for(value)
  pis.apply_to_config({ keys = {} }, { command_palette = false, pane_count_mark = value })
  return T.pane_mark_mode()
end

tests.option_selects_the_mark = function()
  eq(mode_for(nil), 'grid', 'default')
  eq(mode_for('grid'), 'grid', 'grid')
  eq(mode_for(true), 'count', 'true')
  eq(mode_for('count'), 'count', 'count')
  eq(mode_for(false), false, 'false')
  eq(mode_for('typo'), 'grid', 'unknown value')
  mode_for(nil)
end

tests.unknown_tab_has_no_mark = function()
  eq(pis.tab_mark(987654), nil, 'cells')
end

-- T.cells(count, zoomed, show_count, slot, show_icon)

tests.synced_tabs_start_in_the_sync_color = function()
  for _, icon in ipairs({ true, false }) do
    local want = color_of_first_text(T.cells(1, false, 'count', 2, true))
    eq(want ~= nil, true, 'colored')
    for _, count in ipairs({ 1, 3 }) do
      local cells = T.cells(count, count == 3, 'count', 2, icon)
      -- the title text that format-tab-title adds
      table.insert(cells, { Text = 'title' })
      eq(color_of_first_text(cells), want, 'count ' .. count .. ' icon ' .. tostring(icon))
    end
  end
end

tests.sync_icon_on_shows_the_mark = function()
  eq(text_of(T.cells(1, false, 'count', 1, true)), '⟳ ', 'single')
  eq(text_of(T.cells(3, false, 'count', 1, true)), nf.md_numeric_3_box .. ' ⟳ ', 'split')
end

tests.sync_icon_off_shows_no_mark = function()
  local cells, width = T.cells(1, false, 'count', 1, false)
  eq(text_of(cells), '', 'single')
  eq(width, 0, 'width')
  eq(text_of(T.cells(3, false, 'count', 1, false)), nf.md_numeric_3_box .. ' ', 'split')
end

tests.sync_icon_off_keeps_the_title_colored_after_the_count = function()
  local cells = T.cells(3, false, 'count', 1, false)
  eq(type(cells[#cells]) == 'table' and cells[#cells].Foreground ~= nil, true, 'last cell sets the color')
end

tests.sync_icon_is_off_by_default = function()
  pis.apply_to_config({ keys = {} }, { command_palette = false })
  eq(T.icon_enabled(), false, 'default')
  pis.apply_to_config({ keys = {} }, { command_palette = false, sync_tab_icon = true })
  eq(T.icon_enabled(), true, 'on')
  pis.apply_to_config({ keys = {} }, { command_palette = false })
end

tests.unsynced_split_tab_has_no_color = function()
  eq(color_of_first_text(T.cells(3, false, 'count', nil, true)), nil, 'color')
  eq(T.cells(1, false, 'count', nil, false), nil, 'single')
end

local names = {}
for name in pairs(tests) do
  table.insert(names, name)
end
table.sort(names)
local failed = 0
for _, name in ipairs(names) do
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
