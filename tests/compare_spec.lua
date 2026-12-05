-- Unit tests for the compare helpers (M._compare). Run with tests/run.sh:
-- it loads this file as a WezTerm config, so the plugin gets the real
-- wezterm module. Results go to $PIS_TEST_OUT.
local wezterm = require 'wezterm'
local out = assert(io.open(os.getenv('PIS_TEST_OUT'), 'w'))
local ok_load, pis = pcall(dofile, os.getenv('PIS_ROOT') .. '/plugin/init.lua')
if not ok_load then
  out:write('FAILED load: ' .. tostring(pis) .. '\n')
  out:close()
  return {}
end
local C = pis._compare or {}

local function eq(a, b, what)
  if a ~= b then
    error((what or 'value') .. ': expected ' .. tostring(b) .. ', got ' .. tostring(a), 2)
  end
end

local function has(s, needle, what)
  if type(s) ~= 'string' or not s:find(needle, 1, true) then
    error((what or 'text') .. ': missing ' .. needle .. ' in ' .. tostring(s), 2)
  end
end

local function lines(...)
  return table.concat({ ... }, '\n')
end

local tests = {}

tests.parse_single = function()
  local a, b, err = C.parse_paths('  /etc/a.conf ')
  eq(a, '/etc/a.conf', 'a')
  eq(b, '/etc/a.conf', 'b')
  eq(err, nil, 'err')
end

tests.parse_pair = function()
  local a, b = C.parse_paths('/etc/a :: /opt/b')
  eq(a, '/etc/a', 'a')
  eq(b, '/opt/b', 'b')
end

tests.parse_empty = function()
  local a, b, err = C.parse_paths('   ')
  eq(a, nil, 'a')
  eq(b, nil, 'b')
  eq(err, 'empty', 'err')
end

tests.command_quotes_path = function()
  local cmd = C.remote_command("/x/it's here", 'T1')
  has(cmd, [['/x/it'\''s here']], 'quoted path')
  eq(cmd:sub(-1), '\r', 'last char')
  if cmd:find('@@PIS-BEGIN-T1', 1, true) then
    error('command contains the joined begin marker')
  end
end

tests.command_reads_file_from_stdin = function()
  -- macOS base64 takes no file argument; stdin works with GNU, busybox, macOS
  has(C.remote_command('/etc/a', 'T1'), "base64 < '/etc/a'", 'stdin redirect')
end

tests.has_end_without_begin = function()
  -- The poll reads only the last screen rows; a big file pushes the begin
  -- marker out of them, so the quick check must look for the end line alone
  eq(C.has_end(lines('aGVs', '@@PIS-END-T1', '$ '), 'T1'), true, 'end seen')
  eq(C.has_end(lines('aGVs', '@@PIS-END-T0', '$ '), 'T1'), false, 'other token')
  local cmd = C.remote_command('/etc/a', 'T1'):gsub('\r$', '')
  eq(C.has_end('$ ' .. cmd, 'T1'), false, 'echoed command')
end

tests.extract_pending = function()
  eq(C.extract(lines('$ x', '@@PIS-BEGIN-T1', 'aGVs'), 'T1').state, 'pending', 'state')
end

tests.extract_ok = function()
  local cmd = C.remote_command('/etc/a', 'T1'):gsub('\r$', '')
  local r = C.extract(lines('$ ' .. cmd, '@@PIS-BEGIN-T1', '@@PIS-SIZE 6', 'aGVs', 'bG8K', '@@PIS-END-T1', '$ '), 'T1')
  eq(r.state, 'ok', 'state')
  eq(C.normalize_b64(r.body), 'aGVsbG8K', 'body')
end

tests.extract_ignores_echoed_command = function()
  local cmd = C.remote_command('/etc/a', 'T1'):gsub('\r$', '')
  eq(C.extract('$ ' .. cmd, 'T1').state, 'pending', 'state')
end

tests.extract_uses_only_matching_token = function()
  local text = lines('@@PIS-BEGIN-T0', 'b2xk', '@@PIS-END-T0', '$ x', '@@PIS-BEGIN-T1', 'bmV3')
  eq(C.extract(text, 'T1').state, 'pending', 'state')
end

tests.extract_reports_remote_error = function()
  local r = C.extract(lines('@@PIS-BEGIN-T1', 'base64: /x: No such file or directory', '@@PIS-END-T1'), 'T1')
  eq(r.state, 'error', 'state')
  has(r.error, 'No such file', 'error')
end

tests.extract_plain = function()
  local r = C.extract(lines('@@PIS-BEGIN-T1', '@@PIS-PLAIN', 'key = 1', '@@PIS-END-T1'), 'T1')
  eq(r.state, 'plain', 'state')
  -- cat's last line ends with a newline before the end marker; keep it, or
  -- every text comparison shows a bogus 'No newline at end of file'
  eq(r.body, 'key = 1\n', 'body')
end

tests.script_has_cleanup = function()
  local files = { a_in = '/t/a b.b64', b_in = '/t/b.b64', a = '/t/a', b = '/t/b' }
  local s = C.diff_script(files, 'left', 'right', false, false)
  has(s, 'trap', 'trap')
  for _, p in ipairs({ "'/t/a b.b64'", "'/t/b.b64'", "'/t/a'", "'/t/b'" }) do
    has(s, p, 'path')
  end
end

-- Final review fixes
tests.command_expands_home = function()
  local cmd = C.remote_command("~/my app.conf", 'T1')
  has(cmd, [[~/'my app.conf']], 'tilde left unquoted')
end

tests.command_plain_reads_stdin = function()
  has(C.remote_command('-x', 'T1'), "cat < '-x'", 'cat from stdin')
end

tests.command_sends_size = function()
  has(C.remote_command('/etc/a', 'T1'), "wc -c < '/etc/a'", 'size')
end

tests.command_plain_ends_line = function()
  -- cat of a file without a final newline must not glue the end marker on
  local cmd = C.remote_command('/etc/a', 'T1')
  has(cmd, "cat < '/etc/a' 2>&1; printf '\\n'", 'newline after cat')
end

tests.extract_checks_size = function()
  local ok = C.extract(lines('@@PIS-BEGIN-T1', '@@PIS-SIZE 6', 'aGVsbG8K', '@@PIS-END-T1'), 'T1')
  eq(ok.state, 'ok', 'state ok')
  eq(C.normalize_b64(ok.body), 'aGVsbG8K', 'body without size line')
  local short = C.extract(lines('@@PIS-BEGIN-T1', '@@PIS-SIZE 600', 'aGVsbG8K', '@@PIS-END-T1'), 'T1')
  -- A mux client pane fetches lines late: incomplete means read again
  eq(short.state, 'incomplete', 'state short')
  has(short.error, 'incomplete', 'error text')
  local nosize = C.extract(lines('@@PIS-BEGIN-T1', '', 'aGVsbG8K', '@@PIS-END-T1'), 'T1')
  eq(nosize.state, 'incomplete', 'state without size line')
  local long = C.extract(lines('@@PIS-BEGIN-T1', '@@PIS-SIZE 3', 'aGVsbG8K', '@@PIS-END-T1'), 'T1')
  eq(long.state, 'error', 'state with too much data')
end

tests.extract_error_hides_content = function()
  local r = C.extract(lines('@@PIS-BEGIN-T1', 'c2VjcmV0cGFzc3dvcmQ=', 'base64: read error', '@@PIS-END-T1'), 'T1')
  eq(r.state, 'error', 'state')
  eq(r.error, 'base64: read error', 'only the non-base64 line')
end

tests.extract_plain_drops_added_newline = function()
  local r = C.extract(lines('@@PIS-BEGIN-T1', '@@PIS-PLAIN', 'key = 1', '', '@@PIS-END-T1'), 'T1')
  eq(r.body, 'key = 1\n', 'body')
end

tests.script_cleans_on_signals = function()
  local s = C.diff_script({ a_in = '/t/1', b_in = '/t/2', a = '/t/3', b = '/t/4' }, 'l', 'r', false, false)
  -- dash skips the EXIT trap on a signal: turn signals into a normal exit
  has(s, "trap 'exit 1' HUP INT TERM", 'signals')
  has(s, '/opt/homebrew/bin', 'homebrew PATH')
end

local function find_key(config, key, mods)
  for _, k in ipairs(config.keys or {}) do
    if k.key == key and k.mods == mods then
      return k
    end
  end
  return nil
end

local IS_MAC = wezterm.target_triple:find('darwin') ~= nil
local KEY = IS_MAC and 'K' or 'Y'
local MODS = IS_MAC and 'CMD|SHIFT' or 'CTRL|SHIFT'

tests.binds_compare_key = function()
  local config = { keys = {} }
  pis.apply_to_config(config, { command_palette = false })
  if not find_key(config, KEY, MODS) then
    error('no ' .. MODS .. '+' .. KEY .. ' binding')
  end
  if pis.actions.compare_file == nil then
    error('M.actions.compare_file missing')
  end
end

tests.compare_key_false_disables = function()
  local config = { keys = {} }
  pis.apply_to_config(config, { command_palette = false, compare_key = false })
  if find_key(config, KEY, MODS) then
    error('binding present although compare_key = false')
  end
end

tests.palette_has_compare_entry = function()
  local found = false
  for _, e in ipairs(pis.palette_entries({})) do
    if e.brief == 'Pane: compare a file with another pane…' then
      found = true
    end
  end
  eq(found, true, 'palette entry')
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
