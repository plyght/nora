#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
case "${1:-run}" in
    run|--debug|--logs|--telemetry|--verify) ;;
    *) printf 'Usage: %s [run|--debug|--logs|--telemetry|--verify]\n' "$0" >&2; exit 2 ;;
esac
./script/build.sh
app="$(brisk path --release)"
/usr/bin/pkill -f "^$app/Contents/MacOS/Nora( |$)" 2>/dev/null || true
case "${1:-run}" in
    --debug) lldb -- "$app/Contents/MacOS/Nora" ;;
    --logs) open -n "$app"; /usr/bin/log stream --info --style compact --predicate 'process == "Nora"' ;;
    --telemetry) open -n "$app"; /usr/bin/log stream --info --style compact --predicate 'subsystem == "com.plyght.nora.desktop"' ;;
    --verify) open -n "$app"; sleep 1; /usr/bin/pgrep -f "^$app/Contents/MacOS/Nora( |$)" ;;
    run) open -n "$app" ;;
esac
