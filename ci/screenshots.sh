#!/usr/bin/env bash
# Installs a simulator build with invented songs and takes screenshots of the main screens.
# Usage: ci/screenshots.sh path/to/GlassRip.app output-folder
set -euo pipefail
APP="$1"; OUT="$2"; BUNDLE=com.local.glassrip; PORT=8123
mkdir -p "$OUT"
DEVICE=$(xcrun simctl list devices available -j | python3 -c '
import json, sys
phones = [d for runtime, items in json.load(sys.stdin)["devices"].items() if "iOS" in runtime for d in items if d["name"].startswith("iPhone")]
print(next((d for d in phones if d["name"] == "iPhone 17 Pro"), phones[0])["udid"])')
xcrun simctl boot "$DEVICE" || true
xcrun simctl bootstatus "$DEVICE" -b
xcrun simctl status_bar "$DEVICE" override --time "9:41" --batteryState charged --batteryLevel 100 || true
xcrun simctl ui "$DEVICE" appearance dark
xcrun simctl install "$DEVICE" "$APP"
DATA="$(xcrun simctl get_app_container "$DEVICE" "$BUNDLE" data)"
python3 ci/fixtures.py "$DATA/Documents"
COVERS="$(mktemp -d)"
(cd ci && python3 -c 'import sys, pathlib, fixtures; fixtures.covers(pathlib.Path(sys.argv[1]))' "$COVERS")
python3 ci/stub.py "$PORT" "$COVERS" &
STUB=$!
trap 'kill $STUB 2>/dev/null || true' EXIT
sleep 20  # let first-boot notifications pass
LOG="$DATA/Library/Caches/diagnostics.log"

launch() { xcrun simctl launch --terminate-running-process "$DEVICE" "$BUNDLE" -serverAddress "http://127.0.0.1:$PORT" -diagnostics YES "$@" > /dev/null; }
snap() { xcrun simctl io "$DEVICE" screenshot "$OUT/$1.png" 2> /dev/null; }
shot() { local name="$1"; shift; launch "$@"; sleep 6; snap "$name"; }
song() { echo "Sample Artist - $1.m4a"; }

shot 01-cover-colors -previewPlayName "$(song "Color Field")" -previewPlayer artwork
shot 02-cover-white -previewPlayName "$(song "White Room")" -previewPlayer artwork
shot 03-cover-dark -previewPlayName "$(song "Night Shift")" -previewPlayer artwork
shot 04-canvas -previewPlayName "$(song "Moving Tide")" -previewPlayer artwork
shot 05-lyrics -previewPlayName "$(song "Color Field")" -previewPlayer lyrics -previewControls shown
shot 06-lyrics-white -previewPlayName "$(song "White Room")" -previewPlayer lyrics -previewControls shown
shot 07-queue -previewPlayName "$(song "Color Field")" -previewPlayer queue
shot 08-speed -previewPlayName "$(song "Color Field")" -previewSpeed YES
shot 09-artist -previewPage artist
shot 10-album-colors -previewPage "Color Field"
shot 10b-album-colors-end -previewPage "Color Field" -previewScrollEnd YES
shot 11-album-white -previewPage "White Room"
shot 12-album-dark -previewPage "Night Shift"
shot 12b-album-pulled -previewPage "Color Field" -previewPulled YES
shot 12c-lyrics-dark -previewPlayName "$(song "Night Shift")" -previewPlayer lyrics -previewControls shown
shot 13b-sources -previewSources YES
shot 13-settings -previewSettings YES
shot 14-equalizer -previewEqualizer YES
launch -previewRestart YES; sleep 3; snap 15-restarting; sleep 6; snap 15b-restarted
shot 16-library -previewTab library
# Lyrics keep the song's time at any speed: the app logs the song's clock against the wall clock.
rm -f "$LOG"
launch -previewPlayName "$(song "Color Field")" -previewPlayer lyrics -previewClock 0.8; sleep 14; snap 17-lyrics-slowed
cp "$LOG" "$OUT/clock.log" 2> /dev/null || true
launch -previewVolume 0.4 -previewPlayName "$(song "Color Field")" -previewPlayer artwork; sleep 7; snap 18-volume
cp "$LOG" "$OUT/volume.log" 2> /dev/null || true
xcrun simctl ui "$DEVICE" content_size accessibility-extra-large
shot 19-large-text-player -previewPlayName "$(song "White Room")" -previewPlayer artwork
shot 19b-large-text-equalizer -previewEqualizer YES
grep -h "clock:\|volume:" "$OUT"/*.log || true
ls "$OUT"
