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

tests.synced_single_pane_starts_in_sync_color = function()
  eq(color_of_first_text(T.cells(1, false, true, 1)) ~= nil, true, 'colored')
end

tests.synced_split_tab_starts_in_the_same_color = function()
  local want = color_of_first_text(T.cells(1, false, true, 2))
  eq(color_of_first_text(T.cells(3, false, true, 2)), want, 'count first')
  eq(color_of_first_text(T.cells(3, true, true, 2)), want, 'zoomed')
  eq(text_of(T.cells(3, false, true, 2)), nf.md_numeric_3_box .. ' ⟳ ', 'text')
end

tests.unsynced_split_tab_has_no_color = function()
  eq(color_of_first_text(T.cells(3, false, true, nil)), nil, 'color')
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
