#!/bin/bash
# Record the scripted film tour (-NoraFilm) from a simulator as one take.
# Usage: scripts/film.sh <simulator-udid> <Nora.app> <out.mp4> [seconds=44]
set -euo pipefail
UDID="$1"; APP="$2"; OUT="$3"; SECONDS_LONG="${4:-44}"
BUNDLE=com.plyght.nora
mkdir -p "$(dirname "$OUT")"
xcrun simctl boot "$UDID" 2>/dev/null || true
xcrun simctl bootstatus "$UDID" -b
xcrun simctl ui "$UDID" appearance dark
xcrun simctl status_bar "$UDID" override --time "9:41" --batteryState charged --batteryLevel 100 \
  --cellularMode active --cellularBars 4 --wifiBars 3 || true
xcrun simctl install "$UDID" "$APP"
xcrun simctl terminate "$UDID" "$BUNDLE" 2>/dev/null || true
xcrun simctl io "$UDID" recordVideo --codec=h264 --force "$OUT" &
REC=$!
sleep 1.5
xcrun simctl launch "$UDID" "$BUNDLE" -NoraDemo YES -NoraIntelligenceDemo YES -NoraFilm YES \
  -NoraTab today -NoraFinish silver >/dev/null
sleep "$SECONDS_LONG"
kill -INT "$REC"; wait "$REC" || true
ls -lh "$OUT"
