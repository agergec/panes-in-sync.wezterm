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

local nf = wezterm.nerdfonts
local ZOOM = nf.md_fullscreen

local tests = {}

tests.single_pane_has_no_mark = function()
  eq(T.pane_mark(1, false, true), nil, 'cells')
end

tests.no_panes_has_no_mark = function()
  eq(T.pane_mark(0, false, true), nil, 'cells')
end

tests.split_tab_shows_boxed_count = function()
  local cells, width = T.pane_mark(3, false, true)
  eq(text_of(cells), nf.md_numeric_3_box .. ' ', 'text')
  eq(width, wezterm.column_width(nf.md_numeric_3_box .. ' '), 'width')
end

tests.two_panes_show_boxed_two = function()
  eq(text_of(T.pane_mark(2, false, true)), nf.md_numeric_2_box .. ' ', 'text')
end

tests.nine_panes_show_boxed_nine = function()
  eq(text_of(T.pane_mark(9, false, true)), nf.md_numeric_9_box .. ' ', 'text')
end

tests.over_nine_panes_show_nine_plus_box = function()
  eq(text_of(T.pane_mark(10, false, true)), nf.md_numeric_9_plus_box .. ' ', 'text')
  eq(text_of(T.pane_mark(23, false, true)), nf.md_numeric_9_plus_box .. ' ', 'text')
end

tests.zoomed_tab_shows_zoom_glyph_and_boxed_count = function()
  local cells, width = T.pane_mark(4, true, true)
  local want = ZOOM .. ' ' .. nf.md_numeric_4_box .. ' '
  eq(text_of(cells), want, 'text')
  eq(width, wezterm.column_width(want), 'width')
end

tests.mark_is_bold_and_resets = function()
  local cells = T.pane_mark(2, false, true)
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

tests.option_defaults_on = function()
  pis.apply_to_config({ keys = {} }, { command_palette = false })
  eq(T.count_enabled(), true, 'enabled')
end

tests.option_false_turns_it_off = function()
  pis.apply_to_config({ keys = {} }, { command_palette = false, pane_count_mark = false })
  eq(T.count_enabled(), false, 'enabled')
  pis.apply_to_config({ keys = {} }, { command_palette = false })
end

tests.unknown_tab_has_no_mark = function()
  eq(pis.tab_mark(987654), nil, 'cells')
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

-- T.cells(count, zoomed, show_count, slot, show_icon)

tests.synced_tabs_start_in_the_sync_color = function()
  for _, icon in ipairs({ true, false }) do
    local want = color_of_first_text(T.cells(1, false, true, 2, true))
    eq(want ~= nil, true, 'colored')
    for _, count in ipairs({ 1, 3 }) do
      local cells = T.cells(count, count == 3, true, 2, icon)
      -- the title text that format-tab-title adds
      table.insert(cells, { Text = 'title' })
      eq(color_of_first_text(cells), want, 'count ' .. count .. ' icon ' .. tostring(icon))
    end
  end
end

tests.sync_icon_on_shows_the_mark = function()
  eq(text_of(T.cells(1, false, true, 1, true)), '⟳ ', 'single')
  eq(text_of(T.cells(3, false, true, 1, true)), nf.md_numeric_3_box .. ' ⟳ ', 'split')
end

tests.sync_icon_off_shows_no_mark = function()
  local cells, width = T.cells(1, false, true, 1, false)
  eq(text_of(cells), '', 'single')
  eq(width, 0, 'width')
  eq(text_of(T.cells(3, false, true, 1, false)), nf.md_numeric_3_box .. ' ', 'split')
end

tests.sync_icon_off_keeps_the_title_colored_after_the_count = function()
  local cells = T.cells(3, false, true, 1, false)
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
  eq(color_of_first_text(T.cells(3, false, true, nil, true)), nil, 'color')
  eq(T.cells(1, false, true, nil, false), nil, 'single')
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
