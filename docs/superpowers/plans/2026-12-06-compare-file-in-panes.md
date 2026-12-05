# Compare a file in two panes: implementation plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A shortcut that prints a file in two panes as marked base64, reads it back from the panes, and shows the difference in a new tab (or "identical" as a notice).

**Architecture:** Everything stays in `plugin/init.lua` (WezTerm's Lua has no `debug` library, so a plugin can't reliably locate sibling modules). Pure helpers (parse, build command, extract, script) are exposed as `M._compare` for tests. The interactive part chains `PromptInputLine` → optional `InputSelector` → `pane:send_text` → non-blocking polling with `wezterm.time.call_after` → notice or `SpawnCommandInNewTab`.

**Tech Stack:** WezTerm Lua API (build 20261112), POSIX `sh` on the Mac and the servers, `base64`, `delta` (optional, falls back to `diff -u`).

**Spec:** `docs/superpowers/specs/2026-12-06-compare-file-in-panes-design.md`

## Global Constraints

- Default key `Cmd+Shift+K` on macOS, `Ctrl+Shift+Y` elsewhere; option name `compare_key`.
- Palette/sync-picker label: `Pane: compare a file with another pane…`.
- Timeout 30 s; poll interval 0.3 s.
- Path input form `pathA :: pathB` when the paths differ.
- Temp files under `<wezterm_runtime_dir()>/compare/` created with mode 0700; removed by the diff script on exit and by Lua on timeout/error.
- Logs in English via the existing `log_info` / `log_error` helpers; never log file contents; tokens are not secrets and may be logged.
- The command is sent only to the two chosen panes with `pane:send_text` (never through the sync broadcast).
- Code style: every `if` body on its own lines (no one-line `if ... then return end`), matching the file.

## Review Focus

1. **Echoed command line contains the marker:** the shell echoes the typed command; extraction must not match it. Test: `extract_ignores_echoed_command`.
2. **Narrow pane wraps base64 lines:** extraction must work on logical lines (rejoined). Test: read with `get_logical_lines_as_text`; covered by E2E step with a 40-column pane.
3. **Missing file / permission denied on one side:** the remote error text must reach the notice, not a bogus diff. Test: `extract_reports_remote_error`.
4. **Old output from a previous run in scrollback:** a fresh random token per run; extraction keys on the token. Test: `extract_uses_only_matching_token`.
5. **Path with spaces or a single quote:** command must quote it. Test: `command_quotes_path`.

---

### Task 1: Pure helpers and the test harness

**Files:**
- Modify: `plugin/init.lua` (new section `-- Compare a file in two panes` after the pane-move section, before `own_palette_head`; export at the bottom)
- Create: `tests/compare_spec.lua`, `tests/run.sh`

**Interfaces:**
- Produces (on `M._compare`):
  - `parse_paths(input: string) -> pathA: string|nil, pathB: string|nil, err: string|nil` — trims; `a :: b` splits on the first ` :: `; a single path is used for both; empty → `nil, nil, 'empty'`.
  - `remote_command(path: string, token: string) -> string` — one line, ends with `\r`.
  - `extract(text: string, token: string) -> result` where `result = { state = 'pending'|'ok'|'plain'|'error', body = string, error = string|nil }`.
  - `normalize_b64(body: string) -> string` — removes all whitespace.
  - `diff_script(files: {a_in, b_in, a, b}, label_a: string, label_b: string, raw_a: boolean, raw_b: boolean) -> string` — `sh` script text. `raw_x` true means `x_in` is already plain text (the `plain` case) and is copied instead of decoded.

**Remote command** (fixed; must run in bash, zsh, dash, busybox sh):

```sh
printf '%s%s\n' '@@PIS-BEGIN-' '<token>'; if command -v base64 >/dev/null 2>&1; then base64 '<path>' 2>&1; else printf '%s\n' '@@PIS-PLAIN'; cat '<path>' 2>&1; fi; printf '%s%s\n' '@@PIS-END-' '<token>'
```

The marker is split into two printf arguments so the echoed command line never contains `@@PIS-BEGIN-<token>` as one string. Path quoted with the existing `shell_quote`.

**Extraction rules:** begin = a line exactly `@@PIS-BEGIN-<token>` (trailing spaces/`\r` trimmed); end = first later line exactly `@@PIS-END-<token>`. No end yet → `pending`. Body first line `@@PIS-PLAIN` → `plain` with the rest as body. Otherwise if the body, whitespace removed, contains a char outside `[A-Za-z0-9+/=]` → `error` with the body trimmed to 200 chars. Else `ok`.

**Diff script:** decode both `.b64` files with `base64 -d` into `a`/`b` (Mac's base64 supports `-d`), `trap 'rm -f <all four>' EXIT`, then `diff -u --label <label_a> --label <label_b> a b | delta --side-by-side --paging=always` if `command -v delta`, else the same `diff -u` piped to `less -R`. If `cmp -s a b` (bytes equal after decode, e.g. only base64 wrapping differed) print `identical` and wait for Enter.

- [ ] **Step 1: Write `tests/run.sh`** — runs `wezterm --config-file tests/compare_spec.lua show-keys >/dev/null 2>&1` with `PIS_TEST_OUT` set to a temp file, prints that file, exits 1 unless its last line is `PASS <n>`.
- [ ] **Step 2: Write `tests/compare_spec.lua`** — a config file that `dofile`s `plugin/init.lua` (path from `wezterm.config_dir`... use the absolute path from `os.getenv('PIS_ROOT')`, which run.sh sets), runs each test in `pcall`, writes `FAIL <name>: <msg>` lines and a final `PASS <n>` or `FAILED <k>` to `PIS_TEST_OUT`, and returns `{}`. Tests:
  - `parse_single`: `'  /etc/a.conf '` → `'/etc/a.conf', '/etc/a.conf'`.
  - `parse_pair`: `'/etc/a :: /opt/b'` → `'/etc/a', '/opt/b'`.
  - `parse_empty`: `'   '` → `nil, nil, 'empty'`.
  - `command_quotes_path`: `remote_command("/x/it's here", 'T1')` contains `'/x/it'\''s here'` and ends with `\r`, and does not contain `@@PIS-BEGIN-T1`.
  - `extract_pending`: text with only the begin line → `state == 'pending'`.
  - `extract_ok`: echoed command line + `@@PIS-BEGIN-T1` + `aGVs\nbG8K` + `@@PIS-END-T1` + prompt → `state 'ok'`, `normalize_b64(body) == 'aGVsbG8K'`.
  - `extract_ignores_echoed_command`: the echoed command line (from `remote_command`) alone → `pending`.
  - `extract_uses_only_matching_token`: an old complete block with `T0` followed by a begin with `T1` and no end → `pending`.
  - `extract_reports_remote_error`: body `base64: /x: No such file or directory` → `state 'error'`, `error` contains `No such file`.
  - `extract_plain`: body `@@PIS-PLAIN\nkey = 1` → `state 'plain'`, body `key = 1`.
  - `script_has_cleanup`: `diff_script(...)` contains `trap` and all four paths quoted.
- [ ] **Step 3: Run `PIS_ROOT=$PWD sh tests/run.sh`** — expected: FAIL lines (`_compare` is nil).
- [ ] **Step 4: Implement the five helpers** in the new section of `plugin/init.lua` and add `M._compare = { parse_paths = …, remote_command = …, extract = …, normalize_b64 = …, diff_script = … }` before `return M`.
- [ ] **Step 5: Run `PIS_ROOT=$PWD sh tests/run.sh`** — expected: `PASS 11`.
- [ ] **Step 6: Validate the user config still loads** — copy `~/.config/wezterm/wezterm.lua` to a scratch file inside `~/.config/wezterm`, run `wezterm --config-file <copy> show-keys | grep -c EmitEvent`; expected `243`. Delete the copy.
- [ ] **Step 7: Commit** `plugin/init.lua tests/` — "Compare: pure helpers and test harness".

### Task 2: The interactive action

**Files:**
- Modify: `plugin/init.lua` (same section)

**Interfaces:**
- Consumes: Task 1 helpers; existing `status_notice`, `log_info`, `log_error`, `tab_label`, `pane_short_cwd`, `fit`, `wezterm_runtime_dir`, `shell_quote`.
- Produces:
  - `compare_start(window, pane, input: string, other_pane_id: number|nil)` — does steps 3–6 below; exported as `M._compare.start` for E2E.
  - `compare_file` — `wezterm.action_callback` that prompts (`PromptInputLine`, description `Compare a file — path, or pathA :: pathB`), then picks the other pane and calls `compare_start`. Exported as `M.actions.compare_file`.

**Behaviour:**
1. Prompt; Esc/empty → nothing, log `compare: cancelled`.
2. Other pane: tab with exactly 2 panes → the non-focused one. 1 pane → notice `This tab has only one pane`. 3+ → `InputSelector` of the other panes, label `<index>: <title> — <short cwd>` via `fit`.
3. Token: `string.format('%x%04x', os.time(), math.random(0, 0xffff))`.
4. `send_text(remote_command(path_x, token))` to focused pane (pathA) and other pane (pathB). Notice `Comparing <path>…`.
5. Poll every 0.3 s: for each pane read the last 40 logical lines (`get_logical_lines_as_text(40)`) and test `extract(...).state ~= 'pending'`. When both are done, read the full text once with `get_logical_lines_as_text(dims.scrollback_rows + dims.viewport_rows)` and run `extract` again. Pane gone (pcall fails) → notice `A pane closed during the comparison`. After 30 s → notice `No answer from <label> in 30 s (is a shell prompt open?)`.
6. Results:
   - Either side `error` → notice `<label>: <error first line>`.
   - Both `ok` and `normalize_b64` equal → notice `Files are identical (<n> bytes)` (n = decoded length estimate `#b64 * 3 / 4 - padding`).
   - Otherwise write the bodies to `<runtime>/compare/<token>-a.b64`, `-b.b64` (mkdir via `wezterm.run_child_process({'mkdir','-p','-m','700', dir})`), and `window:perform_action(action.SpawnCommandInNewTab { args = { 'sh', '-c', diff_script(...) } }, pane)`. If either side is `plain`, write that body as plain text (`<token>-a.txt`), pass `raw_x = true` to `diff_script`, and show the notice `Compared as text, not byte-exact (no base64 on <label>)`. Two `plain` bodies that are equal → the identical notice.
7. Log entry/exit, pane ids, path(s), token, body sizes, result; never the body.

- [ ] **Step 1: E2E harness** — scratch config that loads the plugin and, on user-var `pis_compare=<path>`, calls `M._compare.start(window, pane, value)`. Start an isolated instance (`wezterm-gui --config-file <scratch> start --always-new-process`), split it into 2 local `sh` panes, create `/tmp/pis-a.conf` and `/tmp/pis-b.conf` (one tab vs spaces difference, one CRLF line), trigger via the pane tty.
- [ ] **Step 2: Implement `compare_start` and `compare_file`.**
- [ ] **Step 3: E2E checks** (screenshot each with the existing `screencapture -l` tooling):
  - different files → diff tab opens and shows both the tab/space and CRLF lines;
  - same file both sides → `Files are identical` notice, no tab;
  - missing file on one side → error notice with `No such file`;
  - pane width 40 columns → still correct (wrapped base64);
  - second run right after the first → uses only the new token;
  - temp dir empty after the diff tab closes, and after a timeout (`sleep 60` running in one pane).
- [ ] **Step 4: Scan the isolated instance's log** for `ERROR` lines; expected none.
- [ ] **Step 5: Commit** — "Compare a file with another pane".

### Task 3: Key, palette entries, docs

**Files:**
- Modify: `plugin/init.lua` (defaults table ~line 1583, `apply_to_config` binds ~line 1651, `own_palette_head`, `M.actions`)
- Modify: `README.md`
- Wiki (separate repo, `../panes-in-sync.wezterm.wiki`): new page `Compare-Files.md`, links in `_Sidebar.md`, `Home.md`, `Use-Cases.md`

**Interfaces:**
- Consumes: `compare_file` from Task 2.
- Produces: option `compare_key` (`false` disables the binding); palette entry; `M.actions.compare_file`.

- [ ] **Step 1: Add `compare_key` default** (`{ key = IS_MAC and 'K' or 'Y', mods = IS_MAC and 'CMD|SHIFT' or 'CTRL|SHIFT' }`), `bind(o.compare_key, compare_file)` unless false, include it in the "applying" log line, add the palette entry to `own_palette_head` (icon `md_file_compare`).
- [ ] **Step 2: Validate** — `tests/run.sh` still `PASS 11`; user config `EmitEvent` count is `244` with the new binding (was 243); confirm `Cmd+Shift+K` appears in `show-keys` output and in the sync key table.
- [ ] **Step 3: README** — feature bullet, key in the key table, `compare_key` option, `M.actions.compare_file`, limits (shell prompt required, PAM recording contains the output, ~5 MB max with 100 000 scrollback lines).
- [ ] **Step 4: Wiki page** with the flow, the `pathA :: pathB` form, the limits, and a dark+light screenshot pair made with the demo tooling (no real hosts).
- [ ] **Step 5: Commit** plugin repo ("Compare: key, palette entry, docs") and wiki repo ("Compare files page"). No push.
