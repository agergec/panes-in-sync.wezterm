# Compare a file in two panes: design

## Intent

The user works on pairs of servers that can't reach each other, reached over ssh through a
PAM gateway. Files that must be identical on both servers drift. `ssh host cat file` and
`scp` don't work through the PAM gateway, so the usual "diff <(ssh a ...) <(ssh b ...)" is
not an option. But both files can be printed in WezTerm panes, and WezTerm can read pane
text from Lua. The feature compares a file in two panes using only what the panes show.

## Goals

- One shortcut: ask for a path, read the file in two panes, show the difference.
- Byte-exact comparison: tabs vs spaces, trailing spaces and CRLF vs LF must show.
- Nothing installed on the servers; works whatever the connection is (PAM, jump host,
  password prompts).

## Non-goals

- Directory comparison (a later version may add it).
- Editing or syncing files: it only shows the difference.
- Panes that are not at a shell prompt (vim, less, sftp).

## Anti-goals

- Leaving copies of server files (which may contain passwords) on the Mac.
- Freezing WezTerm while waiting for output.
- Typing anything into a pane the user didn't choose.

## Approaches

- **A. The user prints the file, the plugin guesses where the last output starts.** Simple,
  but guessing the output boundary from the prompt is fragile (custom or multi-line
  prompts), and screen text loses tabs, trailing spaces and `\r`.
- **B. The plugin types a marked command into both panes and cuts between the markers.**
  Exact boundaries, one step. Needs a shell prompt in both panes. **Chosen** by the user.
- **C. `ssh host cat` from the Mac.** Doesn't work through the PAM gateway. Rejected.

## Design (approved)

1. Shortcut, default `Cmd+Shift+K` on macOS (`Cmd+Shift+D` is the user's split key);
   configurable via a `compare_key` option, with a non-default-colliding key on
   Windows/Linux. Also listed in the sync-safe command list and the palette entries as
   "Compare file in panes".
2. Prompt for the path. `pathA :: pathB` when the path differs between the servers.
3. Panes: a tab with exactly 2 panes uses both. With more panes, the focused pane is the
   first side and the second is chosen from a list of the other panes of the tab.
4. The plugin sends to each pane a command that prints a begin marker, the file as
   `base64`, and an end marker. Markers carry a random token per run, and the typed command
   must not contain the marker text literally (so the echoed command line never matches).
5. The plugin polls both panes' text without blocking (`wezterm.time.call_after`) until
   both end markers appear, then cuts between the markers, decodes base64 on the Mac, and
   compares.
6. Same bytes: a status notice "files are identical". Different: a new tab runs
   `delta` side by side on the two files (plain `diff -u` if delta is missing), titled
   with both pane labels and the path.
7. Errors surface as notices and log lines: timeout (30 s), file not found / permission
   denied on a side (the remote error text between the markers), `base64` missing on the
   server (then fall back to plain `cat` and say the comparison is not byte-exact).

## Constraints

- Temporary files go to a per-user directory with mode 0600 and are removed when the diff
  tab's pane exits (the diff command itself deletes them), and on timeout/error.
- The PAM session recording will contain the typed command and the base64 output; that is
  no more than a plain `cat` would record.
- Logs: English, every step (start, panes, path, markers seen, sizes, result); file
  contents never logged.
- Works with sync on: the command must go only to the two chosen panes, not be mirrored.

## Left to the builder

- Exact marker format and the remote command (must work in bash, zsh, sh, busybox).
- How to read enough scrollback (logical lines, so wrapped base64 lines rejoin).
- Windows/Linux default key and the temp-file location on each platform.
- README and wiki page updates.
