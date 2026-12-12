-- Unit tests for Cmd+Shift+click exclude (mouse bindings) and the sync-safe
-- swap (M._swap). Run with tests/run.sh (loaded as a WezTerm config).
-- Results go to $PIS_TEST_OUT.
local wezterm = require 'wezterm'
local out = assert(io.open(os.getenv('PIS_TEST_OUT'), 'w'))
local ok_load, pis = pcall(dofile, os.getenv('PIS_ROOT') .. '/plugin/init.lua')
if not ok_load then
  out:write('FAILED load: ' .. tostring(pis) .. '\n')
  out:close()
  return {}
end
local S = pis._swap or {}

local function eq(a, b, what)
  if a ~= b then
    error((what or 'value') .. ': expected ' .. tostring(b) .. ', got ' .. tostring(a), 2)
  end
end

local IS_MAC = wezterm.target_triple:find('apple') ~= nil
local CLICK_MODS = IS_MAC and 'CMD|SHIFT' or 'CTRL|SHIFT'

-- Mouse bindings for the left button with the given mods, keyed 'Down'/'Up'
local function left_bindings(config, mods)
  local found = {}
  for _, b in ipairs(config.mouse_bindings or {}) do
    for kind, ev in pairs(b.event) do
      if ev.button == 'Left' and b.mods == mods then
        found[kind] = b
      end
    end
  end
  return found
end

local function apply(opts)
  local config = { keys = {} }
  opts = opts or {}
  opts.command_palette = false
  pis.apply_to_config(config, opts)
  return config
end

-- Fake panes_with_info entry
local function info(id, left, top)
  return { pane = { pane_id = function() return id end }, left = left, top = top }
end

local tests = {}

-- Click: exclude / include the clicked pane

tests.click_binds_left_down_with_default_mods = function()
  local b = left_bindings(apply(), CLICK_MODS)
  eq(b.Down ~= nil, true, 'Down binding')
  eq(b.Down.event.Down.streak, 1, 'streak')
end

tests.click_binds_left_up_so_no_default_runs = function()
  local b = left_bindings(apply(), CLICK_MODS)
  eq(b.Up ~= nil, true, 'Up binding')
end

tests.click_false_adds_no_binding = function()
  local b = left_bindings(apply({ sync_exclude_click = false }), CLICK_MODS)
  eq(b.Down, nil, 'Down binding')
  eq(b.Up, nil, 'Up binding')
end

tests.click_custom_mods = function()
  local config = apply({ sync_exclude_click = { mods = 'ALT|SHIFT' } })
  eq(left_bindings(config, 'ALT|SHIFT').Down ~= nil, true, 'custom Down')
  eq(left_bindings(config, CLICK_MODS).Down, nil, 'default Down')
end

tests.click_keeps_wheel_bindings = function()
  local wheel = 0
  for _, b in ipairs(apply().mouse_bindings) do
    if b.event.Down and type(b.event.Down.button) == 'table' then
      wheel = wheel + 1
    end
  end
  eq(wheel, 2, 'wheel bindings')
end

tests.click_keeps_existing_mouse_bindings = function()
  local config = { keys = {}, mouse_bindings = { { event = { Up = { streak = 1, button = 'Middle' } }, mods = 'NONE', action = wezterm.action.Nop } } }
  pis.apply_to_config(config, { command_palette = false })
  eq(config.mouse_bindings[1].event.Up.button, 'Middle', 'first binding kept')
end

-- Swap: what to do

tests.swap_without_sync_uses_pane_picker = function()
  eq(S.plan(3, false), 'select', 'plan')
  eq(S.plan(2, false), 'select', 'plan')
end

tests.swap_two_panes_in_sync_rotates = function()
  eq(S.plan(2, true), 'rotate', 'plan')
end

tests.swap_more_panes_in_sync_pauses = function()
  eq(S.plan(3, true), 'pause', 'plan')
  eq(S.plan(12, true), 'pause', 'plan')
end

tests.swap_single_pane_does_nothing = function()
  eq(S.plan(1, true), 'none', 'plan')
  eq(S.plan(1, false), 'none', 'plan')
end

-- Swap: when the pause ends

tests.signature_follows_positions = function()
  local a = S.signature({ info(1, 0, 0), info(2, 40, 0), info(3, 40, 10) })
  local b = S.signature({ info(2, 0, 0), info(1, 40, 0), info(3, 40, 10) })
  eq(a ~= b, true, 'swapped differs')
  eq(a, S.signature({ info(1, 0, 0), info(2, 40, 0), info(3, 40, 10) }), 'same is same')
end

tests.pause_holds_while_nothing_changed = function()
  local p = { tab_id = 5, signature = 'x', since = 100 }
  eq(S.should_resume(p, 105, 5, 'x'), false, 'resume')
end

tests.pause_ends_when_panes_swapped = function()
  local p = { tab_id = 5, signature = 'x', since = 100 }
  local resume, why = S.should_resume(p, 101, 5, 'y')
  eq(resume, true, 'resume')
  eq(why, 'swapped', 'reason')
end

tests.pause_ends_after_timeout = function()
  local p = { tab_id = 5, signature = 'x', since = 100 }
  eq(S.should_resume(p, 100 + S.timeout - 1, 5, 'x'), false, 'just before')
  local resume, why = S.should_resume(p, 100 + S.timeout, 5, 'x')
  eq(resume, true, 'resume')
  eq(why, 'timeout', 'reason')
end

tests.pause_timeout_is_ten_seconds = function()
  eq(S.timeout, 10, 'timeout')
end

tests.pause_ends_on_tab_switch = function()
  local p = { tab_id = 5, signature = 'x', since = 100 }
  local resume, why = S.should_resume(p, 101, 6, 'x')
  eq(resume, true, 'resume')
  eq(why, 'tab_changed', 'reason')
end

tests.no_pause_means_resume = function()
  eq(S.should_resume(nil, 100, 5, 'x'), true, 'resume')
end

-- Swap: badge while paused

tests.badge_says_paused = function()
  local tab = { tab_id = function() return 5 end, panes = function() return {} end }
  local win = { window_id = function() return 4242 end, active_tab = function() return tab end }
  local pane = { pane_id = function() return 1 end }
  S.set_pause(4242, { tab_id = 5, signature = 'x', since = 100 })
  eq(S.status_text(win, pane), '⟳ SYNC PAUSED · swap', 'badge')
  S.set_pause(4242, nil)
  eq(S.status_text(win, pane), '⟳ SYNC', 'badge after')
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
