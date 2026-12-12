#!/bin/sh
# Runs every tests/*_spec.lua inside WezTerm's own Lua (the plugin needs the
# wezterm module). Usage: sh tests/run.sh   (from the repo root)
ROOT=$(cd "$(dirname "$0")/.." && pwd)
WEZTERM=${WEZTERM:-wezterm}
if ! command -v "$WEZTERM" >/dev/null 2>&1; then
  WEZTERM=/Applications/WezTerm.app/Contents/MacOS/wezterm
fi
STATUS=0
for SPEC in "$ROOT"/tests/*_spec.lua; do
  NAME=$(basename "$SPEC")
  OUT=$(mktemp)
  PIS_ROOT="$ROOT" PIS_TEST_OUT="$OUT" "$WEZTERM" --config-file "$SPEC" show-keys >/dev/null 2>&1
  if [ ! -s "$OUT" ]; then
    echo "$NAME: no test output: the spec file failed to load"
    STATUS=1
  else
    sed "s|^|$NAME: |" "$OUT"
    case "$(tail -n 1 "$OUT")" in
      PASS*) ;;
      *) STATUS=1 ;;
    esac
  fi
  rm -f "$OUT"
done
exit $STATUS
