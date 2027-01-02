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
# An invented wordmark, as wide as a real one, to check the size of the Dolby Atmos badge.
echo "378 54 M 0 0 L 26 0 L 26 41 L 0 41 Z M 32 0 L 58 0 L 58 41 L 32 41 Z M 77 6 L 200 6 L 200 41 L 77 41 Z M 230 6 L 378 6 L 378 41 L 230 41 Z" > "$APP/AtmosMark.txt"
xcrun simctl install "$DEVICE" "$APP"
DATA="$(xcrun simctl get_app_container "$DEVICE" "$BUNDLE" data)"
python3 ci/fixtures.py "$DATA/Documents"
COVERS="$(mktemp -d)"
(cd ci && python3 -c 'import sys, pathlib, fixtures; fixtures.covers(pathlib.Path(sys.argv[1]))' "$COVERS")
python3 ci/stub.py "$PORT" "$COVERS" "$DATA/Documents/Sample Artist - Color Field.m4a" &
STUB=$!
trap 'kill $STUB 2>/dev/null || true' EXIT
sleep 20  # let first-boot notifications pass
LOG="$DATA/Library/Caches/diagnostics.log"

launch() { xcrun simctl launch --terminate-running-process "$DEVICE" "$BUNDLE" -serverAddress "http://127.0.0.1:$PORT" -diagnostics YES "$@" > /dev/null; }
snap() { xcrun simctl io "$DEVICE" screenshot "$OUT/$1.png" 2> /dev/null; }
shot() { local name="$1"; shift; launch "$@"; sleep 6; snap "$name"; }
song() { echo "Sample Artist - $1.m4a"; }

# Settings and Sources, and what the restart button shows when it works and when the computer can't be reached.
if [ "${ONLY:-}" = settings ]; then
  shot 13-settings -previewSettings YES
  for cover in "Color Field" "Harbor Lights" "Moving Tide" "Pink Crest" "White Room"; do
    shot "33-darkened-$cover" -previewPlayName "$(song "$cover")" -previewPlayer artwork
    shot "33b-plain-$cover" -previewPlayName "$(song "$cover")" -previewPlayer artwork -darkenPlayer NO
  done
  shot 13b-sources -previewSources YES
  launch -previewSources YES -previewTests YES; sleep 3; snap 13d-testing; sleep 3; snap 13e-tested
  launch -previewRestart YES; sleep 3; snap 15-restarting; sleep 5; snap 15b-restarted
  xcrun simctl launch --terminate-running-process "$DEVICE" "$BUNDLE" -serverAddress http://127.0.0.1:9 -previewRestart YES > /dev/null; sleep 7; snap 15c-restart-failed
  xcrun simctl ui "$DEVICE" content_size accessibility-extra-large
  shot 13c-sources-large-text -previewSources YES
  exit 0
fi
# An album page and the player with an animated cover. The clip has a black row at its top and bottom, as some of
# Apple's do: neither may show. The still page comes first, before the clip is cached for the album.
if [ "${ONLY:-}" = album ]; then
  shot 66-album-still -previewPage "Color Field"
  shot 66b-album-canvas -previewPage "Harbor Lights"
  shot 66c-album-canvas-pulled -previewPage "Harbor Lights" -previewPulled YES
  shot 66d-album-canvas-end -previewPage "Harbor Lights" -previewScrollEnd YES
  for cover in "Half Light" "White Room"; do shot "69-$cover" -previewPlayName "$(song "$cover")" -previewPlayer artwork -darkenPlayer NO; done
  shot 62-album-badges -previewPage "Harbor Lights" -previewBadge YES
  shot 67-player-motion -previewPlayName "$(song "Moving Tide")" -previewPlayer artwork
  shot 67b-player-motion-lyrics -previewPlayName "$(song "Moving Tide")" -previewPlayer lyrics -previewControls shown
  exit 0
fi
# A cover half white and half dark, with the bottom of the player darkened and not, beside covers that are one or the other.
if [ "${ONLY:-}" = split ]; then
  for cover in "Half Light" "Color Field" "White Room" "Night Shift"; do
    shot "68-$cover" -previewPlayName "$(song "$cover")" -previewPlayer artwork -darkenPlayer YES
    shot "68b-plain-$cover" -previewPlayName "$(song "$cover")" -previewPlayer artwork -darkenPlayer NO
  done
  exit 0
fi
# The Dolby Atmos check in Sources with its list, and an album's badges.
if [ "${ONLY:-}" = atmos ]; then
  shot 60-sources -previewSources YES
  shot 60b-sources-end -previewSources YES -previewScrollEnd YES
  launch -previewSources YES -previewTests YES; sleep 3; snap 61-checking; sleep 2; snap 61b-checked; sleep 2; snap 61c-checked
  shot 61d-list -previewSources YES -previewScrollEnd YES
  shot 62-album-badges -previewPage "Harbor Lights"
  shot 62b-album-badges-end -previewPage "Harbor Lights" -previewScrollEnd YES
  shot 62c-badge-card -previewPage "Harbor Lights" -previewBadge YES
  shot 63-canvas -previewPlayName "$(song "Moving Tide")" -previewPlayer artwork
  xcrun simctl ui "$DEVICE" appearance light
  shot 64-sources-light -previewSources YES
  xcrun simctl ui "$DEVICE" appearance dark
  xcrun simctl ui "$DEVICE" content_size accessibility-extra-large
  shot 65-sources-large-text -previewSources YES
  exit 0
fi
# A song that starts before its cover and lyrics, which follow; one downloaded before they are there; a search in two steps.
late_shots() {
  rm -f "$LOG"
  launch -previewStream "https://music.youtube.com/watch?v=stub0000006" -previewPlayer lyrics; sleep 7; snap 50-late-waiting; sleep 8; snap 50b-late-arrived
  launch -previewStream "https://music.youtube.com/watch?v=stub0000006" -previewPlayer artwork; sleep 7; snap 50c-late-artwork; sleep 9; snap 50d-late-canvas
  launch -previewStream "https://music.youtube.com/watch?v=stub0000008" -previewPlayer lyrics; sleep 7; snap 50e-none-waiting; sleep 8; snap 50f-none-settled
  launch -previewStream "https://music.youtube.com/watch?v=stub0000007" -previewPlayer artwork -previewDownload YES; sleep 3; snap 51-download-waiting; sleep 6; snap 51b-downloaded
  echo "late: saved files: $(find "$DATA" -newer "$COVERS" -path "*Low Sun*" -o -newer "$COVERS" -path "*Harbor Lights*" | sed "s|$DATA/||" | tr '\n' ';')"
  launch -previewQuery "sample"; sleep 2; snap 52-search-first; sleep 4; snap 52b-search-settled
  grep -hE "resolve|ready|playback|stream|details of|download|saved|motion|search" "$LOG" | sed 's/^/late: /' || true
}
if [ "${ONLY:-}" = late ]; then late_shots; ls "$OUT"; exit 0; fi
# Translations that light up with the singing, then the quality settings, the search and an artist's name.
lyrics_shots() {
  launch -previewPlayName "$(song "Barco de Papel")" -previewPlayer lyrics -lyricsTranslation YES -previewControls shown; sleep 5
  for n in 1 2 3 4 5 6; do snap "40-translation-$n"; sleep 0.6; done
  launch -previewPlayName "$(song "Color Field")" -previewPlayer lyrics -previewKoreanLyrics YES -lyricsTranslation YES -lyricsPronunciation YES; sleep 5
  for n in 1 2 3; do snap "41-korean-$n"; sleep 0.8; done
  shot 42-audio-quality -previewPlayName "$(song "Color Field")" -previewPlayer artwork -previewAudioQuality YES
  for d in YES NO; do shot "46-rim-$d" -previewPlayName "$(song "Gold Rim")" -previewPlayer artwork -darkenPlayer $d; done
  shot 43-search -previewQuery "sample"
  shot 44-artist -previewPage artist
  shot 44b-artist-pulled -previewPage artist -previewPulled YES
  xcrun simctl ui "$DEVICE" content_size accessibility-extra-large
  shot 45-translation-large-text -previewPlayName "$(song "Barco de Papel")" -previewPlayer lyrics -lyricsTranslation YES -previewControls shown
  xcrun simctl ui "$DEVICE" content_size large
}
if [ "${ONLY:-}" = lyrics ]; then lyrics_shots; ls "$OUT"; exit 0; fi
# The player's menu, the round buttons, the restart button's two ends, and ListenBrainz from the token to a counted song.
night_shots() {
  local LB="-listenBrainzAddress http://127.0.0.1:$PORT"
  rm -f "$LOG"
  launch -previewStream "https://music.youtube.com/watch?v=stub0000003" -previewPlayer artwork -previewMenu YES; sleep 9; snap 30-menu-streamed
  launch -previewPlayName "$(song "Color Field")" -previewPlayer artwork -previewMenu YES; sleep 9; snap 30b-menu-saved
  grep -h "menu: " "$LOG" || true
  shot 31-sources -previewSources YES
  launch -previewSources YES -previewTests YES; sleep 3; snap 31b-testing; sleep 3; snap 31c-tested
  launch -previewRestart YES; sleep 8; snap 15b-restarted
  xcrun simctl launch --terminate-running-process "$DEVICE" "$BUNDLE" -serverAddress http://127.0.0.1:9 -previewRestart YES > /dev/null; sleep 7; snap 15c-restart-failed
  shot 32-listenbrainz -previewListenBrainz YES $LB
  shot 32b-wrong-token -previewListenBrainz YES -previewToken 00000000-0000-4000-8000-00000000dead $LB
  shot 32c-connected -previewListenBrainz YES -previewToken 00000000-0000-4000-8000-000000000000 $LB
  rm -f "$LOG"
  launch -previewPlayName "$(song "Color Field")" -previewPlayer artwork $LB; sleep 75
  grep -h "listenbrainz: " "$LOG" || echo "listenbrainz: nothing sent"
  xcrun simctl ui "$DEVICE" appearance light
  shot 31d-sources-light -previewSources YES
  launch -previewRestart YES; sleep 8; snap 15d-restarted-light
  xcrun simctl ui "$DEVICE" appearance dark
  xcrun simctl ui "$DEVICE" content_size accessibility-extra-large
  shot 31e-sources-large-text -previewSources YES
  xcrun simctl ui "$DEVICE" content_size large
}
if [ "${ONLY:-}" = night ]; then night_shots; ls "$OUT"; exit 0; fi
# Playlists from the invented lists: the app finds the songs, draws the cover, downloads everything in Opus, then
# switches one playlist to Lossless. Then the new Home and Library around them.
playlist_shots() {
  shot 20-import -previewImport choose
  shot 20b-import-found -previewImport "https://open.spotify.com/playlist/0000000000000000000000"
  printf '\xef\xbb\xbfMira Vale - Half a Map\nTin Harbor - Ferry Song\nOdd Lanterns - Good Evening, Moth\n' > "$DATA/Documents/Rainy Days.txt"
  rm -f "$LOG"
  launch -previewImport "Rainy Days.txt" -previewAdd YES; sleep 14; snap 20c-from-text-file
  grep -h "playlist: " "$LOG" | sed 's/playlist: /playlist: from the text file: /' || true
  python3 ci/fixtures.py playlists "$DATA/Library/Application Support/Playlists"
  rm -f "$LOG"
  launch -previewPlaylist "Paper Mornings"; sleep 7; snap 21-playlist-downloading; sleep 24; snap 21b-playlist
  shot 21c-playlist-end -previewPlaylist "Paper Mornings" -previewScrollEnd YES
  shot 21d-playlist-second -previewPlaylist "Late Train Home"
  launch -previewPlaylist "Paper Mornings" -previewLossless YES; sleep 7; snap 22-switching; sleep 22; snap 22b-lossless
  launch -previewPlayName "Mira Vale - Half a Map.m4a"; sleep 9; snap 23-home
  launch -previewPlayName "Tin Harbor - Ferry Song.m4a" -previewScrollEnd YES; sleep 10; snap 23c-home-end
  shot 21e-album-end -previewPage "Color Field" -previewScrollEnd YES
  shot 23b-library -previewTab library
  for shelf in Playlists Artists Albums Songs Favorites; do shot "24-$shelf" -previewTab library -previewShelf "$shelf"; done
  xcrun simctl ui "$DEVICE" appearance light
  shot 26-home-light
  shot 26b-library-light -previewTab library
  xcrun simctl ui "$DEVICE" appearance dark
  xcrun simctl ui "$DEVICE" content_size accessibility-extra-large
  shot 27-playlist-large-text -previewPlaylist "Paper Mornings"
  shot 27b-home-large-text
  xcrun simctl ui "$DEVICE" content_size large
  cp "$LOG" "$OUT/playlists.log" 2> /dev/null || true
  grep -h "playlist: " "$LOG" || echo "playlist: nothing logged"
  echo "files: $(ls "$DATA/Documents" | grep -c 'm4a$') songs"
}
if [ "${ONLY:-}" = footer ]; then
  python3 ci/fixtures.py playlists "$DATA/Library/Application Support/Playlists"
  launch -previewPlaylist "Paper Mornings"; sleep 24
  shot 21c-playlist-end -previewPlaylist "Paper Mornings" -previewScrollEnd YES
  exit 0
fi
if [ "${ONLY:-}" = playlists ]; then playlist_shots; ls "$OUT"; exit 0; fi
# A streamed song at 0.8x keeps its cover and synced lyrics, also after iOS has cleared their files.
rm -f "$LOG"
launch -previewStream "https://music.youtube.com/watch?v=stub0000003" -previewPlayer lyrics -previewClock 0.8; sleep 20; snap 17b-stream-slowed
STREAMED=$(find "$DATA" -name "*.lrc" -path "*/Incomplete/*" | head -1)
echo "streamed: lyrics at ${STREAMED#"$DATA"/}"
[ -n "$STREAMED" ] && ls "$(dirname "$STREAMED")" && find "$(dirname "$STREAMED")" \( -name "*.lrc" -o -name "*.jpg" \) -delete
xcrun simctl launch "$DEVICE" com.apple.Preferences > /dev/null; sleep 3
xcrun simctl launch "$DEVICE" "$BUNDLE" > /dev/null; sleep 6; snap 17c-stream-slowed-restored
[ -n "$STREAMED" ] && echo "streamed: after clearing: $(ls "$(dirname "$STREAMED")" | tr '\n' ' ')"
cp "$LOG" "$OUT/stream.log" 2> /dev/null || true
shot 17d-stream-cover -previewStream "https://music.youtube.com/watch?v=stub0000003" -previewPlayer artwork -previewClock 0.8
shot 17e-audio-quality -previewStream "https://music.youtube.com/watch?v=stub0000003" -previewPlayer artwork -previewAudioQuality YES
shot 17f-atmos -previewStream "https://music.youtube.com/watch?v=stub0000004" -previewPlayer artwork
xcrun simctl ui "$DEVICE" content_size accessibility-extra-large
shot 17g-atmos-large-text -previewStream "https://music.youtube.com/watch?v=stub0000004" -previewPlayer artwork
xcrun simctl ui "$DEVICE" content_size large
# Its Dolby Atmos switch turned off: it goes on in Opus, also the next time it is played.
rm -f "$LOG"
launch -previewStream "https://music.youtube.com/watch?v=stub0000004" -previewPlayer artwork -previewCopyOff YES; sleep 16; snap 17h-atmos-off
launch -previewStream "https://music.youtube.com/watch?v=stub0000004" -previewPlayer artwork; sleep 7; snap 17i-atmos-off-again
grep -h "copy yt-" "$LOG" | sed 's/^/switched: /' || echo "switched: no"
# The animated artwork goes on playing while the song changes to another copy.
rm -f "$LOG"
launch -previewStream "https://music.youtube.com/watch?v=stub0000005" -previewPlayer artwork -previewCopyOff YES
xcrun simctl io "$DEVICE" recordVideo --codec h264 --force "$OUT/17j-canvas-switch.mp4" 2> /dev/null &
FILM=$!; sleep 16; kill -INT $FILM; wait $FILM || true
grep -h "canvas: \|copy yt-\|motion yt-\|animated artwork for" "$LOG" | sed 's/^/switched: /' || true
if [ "${ONLY:-}" = stream ]; then grep -h "clock:\|app model\|details of" "$OUT/stream.log"; exit 0; fi
shot 01-cover-colors -previewPlayName "$(song "Color Field")" -previewPlayer artwork
shot 02-cover-white -previewPlayName "$(song "White Room")" -previewPlayer artwork
shot 03-cover-dark -previewPlayName "$(song "Night Shift")" -previewPlayer artwork
shot 03b-cover-photo -previewPlayName "$(song "Harbor Lights")" -previewPlayer artwork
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
shot 12d-album-photo -previewPage "Harbor Lights"
shot 12e-album-photo-pulled -previewPage "Harbor Lights" -previewPulled YES
shot 12f-album-white-pulled -previewPage "White Room" -previewPulled YES
shot 12c-lyrics-dark -previewPlayName "$(song "Night Shift")" -previewPlayer lyrics -previewControls shown
shot 13b-sources -previewSources YES
shot 13-settings -previewSettings YES
shot 14-equalizer -previewEqualizer YES
launch -previewRestart YES; sleep 3; snap 15-restarting; sleep 6; snap 15b-restarted
shot 16-library -previewTab library
night_shots
playlist_shots
lyrics_shots
# Lyrics keep the song's time at any speed: the app logs the song's clock against the wall clock.
rm -f "$LOG"
launch -previewPlayName "$(song "Color Field")" -previewPlayer lyrics -previewClock 0.8; sleep 14; snap 17-lyrics-slowed
cp "$LOG" "$OUT/clock.log" 2> /dev/null || true
launch -previewVolume 0.4 -previewPlayName "$(song "Color Field")" -previewPlayer artwork; sleep 7; snap 18-volume
cp "$LOG" "$OUT/volume.log" 2> /dev/null || true
xcrun simctl ui "$DEVICE" content_size accessibility-extra-large
shot 19-large-text-player -previewPlayName "$(song "White Room")" -previewPlayer artwork
shot 19b-large-text-equalizer -previewEqualizer YES
grep -h "clock:\|volume:\|app model\|details of" "$OUT"/*.log || true
ls "$OUT"
