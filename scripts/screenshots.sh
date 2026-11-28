#!/bin/bash
# Launch the built app in a simulator in demo mode and capture every screen in
# dark and light appearance. Usage: scripts/screenshots.sh <simulator-udid> <Nora.app> <out-dir>
set -euo pipefail
UDID="$1"; APP="$2"; OUT="$3"
BUNDLE=com.plyght.nora
mkdir -p "$OUT"

xcrun simctl boot "$UDID" 2>/dev/null || true
xcrun simctl bootstatus "$UDID" -b
xcrun simctl status_bar "$UDID" override --time "9:41" --batteryState charged --batteryLevel 100 \
  --cellularMode active --cellularBars 4 --wifiBars 3 || true
xcrun simctl install "$UDID" "$APP"

shoot() { # name, wait, args...
  local name="$1" wait="$2"; shift 2
  xcrun simctl terminate "$UDID" "$BUNDLE" 2>/dev/null || true
  xcrun simctl launch "$UDID" "$BUNDLE" "$@" >/dev/null
  sleep "$wait"
  xcrun simctl io "$UDID" screenshot --type=png "$OUT/$APPEARANCE-$name.png" >/dev/null
  echo "  $APPEARANCE-$name.png"
}

for APPEARANCE in dark light; do
  xcrun simctl ui "$UDID" appearance "$APPEARANCE"
  shoot 1-onboarding 5 -NoraOnboarding YES -NoraFinish gold
  shoot 2-today      6 -NoraDemo YES -NoraTab today -NoraFinish silver
  shoot 3-sleep      5 -NoraDemo YES -NoraTab sleep -NoraFinish silver
  shoot 4-activity   5 -NoraDemo YES -NoraTab activity -NoraFinish silver
  shoot 5-trends     5 -NoraDemo YES -NoraTab trends -NoraFinish silver
  shoot 6-live       9 -NoraDemo YES -NoraLive YES -NoraFinish silver
  shoot 7-ring       6 -NoraDemo YES -NoraRing YES -NoraFinish roseGold
  shoot 8-summary    10 -NoraDemo YES -NoraIntelligenceDemo YES -NoraTab today -NoraFinish silver
  shoot 9-chat       9 -NoraDemo YES -NoraIntelligenceDemo YES -NoraChat YES -NoraFinish silver
  shoot 10-intelligence 8 -NoraDemo YES -NoraIntelligenceDemo YES -NoraIntelligenceSettings YES -NoraFinish silver
  shoot 11-chat-empty 9 -NoraDemo YES -NoraIntelligenceDemo YES -NoraChatEmpty YES -NoraChat YES -NoraFinish silver
  shoot 12-signin    9 -NoraDemo YES -NoraIntelligenceDemo YES -NoraSignInPrompt YES -NoraChat YES -NoraFinish silver
  shoot 13-sleep-summary 8 -NoraDemo YES -NoraIntelligenceDemo YES -NoraTab sleep -NoraFinish silver
done
