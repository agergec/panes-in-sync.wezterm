-- Unit tests for starting sync on chosen panes (M._select): with sync off,
-- the exclude key / click starts sync with only that pane included; more
-- clicks add panes. Run with tests/run.sh. Results go to $PIS_TEST_OUT.
local wezterm = require 'wezterm'
local out = assert(io.open(os.getenv('PIS_TEST_OUT'), 'w'))
local ok_load, pis = pcall(dofile, os.getenv('PIS_ROOT') .. '/plugin/init.lua')
if not ok_load then
  out:write('FAILED load: ' .. tostring(pis) .. '\n')
  out:close()
  return {}
end
local SEL = pis._select or {}

local function eq(a, b, what)
  if a ~= b then
    error((what or 'value') .. ': expected ' .. tostring(b) .. ', got ' .. tostring(a), 2)
  end
end

-- step(sync_on, pane_ids, excluded_set, clicked_id, select_start)
local IDS = { 1, 2, 3 }
local tests = {}

tests.sync_off_click_starts_sync_on_that_pane = function()
  eq(SEL.step(false, IDS, {}, 2, true), 'start', 'action')
end

tests.sync_off_option_off_ignores = function()
  eq(SEL.step(false, IDS, {}, 2, false), 'ignore', 'action')
end

tests.sync_off_single_pane_ignores = function()
  eq(SEL.step(false, { 7 }, {}, 7, true), 'ignore', 'action')
end

tests.sync_on_click_on_excluded_pane_includes_it = function()
  eq(SEL.step(true, IDS, { ['1'] = true, ['3'] = true }, 3, true), 'toggle', 'action')
end

tests.sync_on_click_on_included_pane_excludes_it = function()
  eq(SEL.step(true, IDS, { ['3'] = true }, 1, true), 'toggle', 'action')
end

tests.excluding_the_last_included_pane_stops_sync = function()
  eq(SEL.step(true, IDS, { ['1'] = true, ['3'] = true }, 2, true), 'stop', 'action')
  eq(SEL.step(true, IDS, { ['1'] = true, ['3'] = true }, 2, false), 'stop', 'option off too')
end

tests.full_sync_excluding_one_is_a_toggle = function()
  eq(SEL.step(true, IDS, {}, 2, true), 'toggle', 'action')
end

tests.excluded_set_of_other_tabs_is_ignored = function()
  -- pane 9 is in another tab; it does not count as included here
  eq(SEL.step(true, IDS, { ['1'] = true, ['3'] = true, ['9'] = false }, 2, true), 'stop', 'action')
end

tests.option_defaults_on = function()
  pis.apply_to_config({ keys = {} }, { command_palette = false })
  eq(SEL.enabled(), true, 'default')
  pis.apply_to_config({ keys = {} }, { command_palette = false, sync_select_start = false })
  eq(SEL.enabled(), false, 'off')
  pis.apply_to_config({ keys = {} }, { command_palette = false })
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
