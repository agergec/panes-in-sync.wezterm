#!/bin/sh
# Runs tests/compare_spec.lua inside WezTerm's own Lua (the plugin needs the
# wezterm module). Usage: sh tests/run.sh   (from the repo root)
ROOT=$(cd "$(dirname "$0")/.." && pwd)
WEZTERM=${WEZTERM:-wezterm}
if ! command -v "$WEZTERM" >/dev/null 2>&1; then
  WEZTERM=/Applications/WezTerm.app/Contents/MacOS/wezterm
fi
OUT=$(mktemp)
PIS_ROOT="$ROOT" PIS_TEST_OUT="$OUT" "$WEZTERM" --config-file "$ROOT/tests/compare_spec.lua" show-keys >/dev/null 2>&1
if [ ! -s "$OUT" ]; then
  echo "no test output: the spec file failed to load"
  rm -f "$OUT"
  exit 1
fi
cat "$OUT"
LAST=$(tail -n 1 "$OUT")
rm -f "$OUT"
case "$LAST" in
  PASS*) exit 0 ;;
  *) exit 1 ;;
esac
