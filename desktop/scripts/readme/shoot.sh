#!/bin/bash
# Takes the README's screenshots from the Debug build, in dark and light, with a fresh profile.
#   desktop/scripts/readme/shoot.sh [out dir] [dark|light ...]
# Pages load from the network. Tuff comes to the front while it runs (so its window is captured
# active): leave the Mac alone until it finishes. Then run compose.mjs to lay them out.
set -euo pipefail
DESKTOP="$(cd "$(dirname "$0")/../.." && pwd)"
ROOT="$(cd "$DESKTOP/.." && pwd)"
OUT="${1:-${TMPDIR:-/tmp}/tuff-readme-shots}"
shift || true
if [ $# -gt 0 ]; then THEMES=("$@"); else THEMES=(dark light); fi
APP="$ROOT/build/Build/Products/Debug/Tuff.app/Contents/MacOS/Tuff"
[ -x "$APP" ] || { echo "Build first: make build" >&2; exit 1; }
mkdir -p "$OUT"

for theme in "${THEMES[@]}"; do
  # The page in front: Apple's pages don't follow the Mac's appearance, so each theme gets one in its colours.
  if [ "$theme" = dark ]; then tint="#1F2A44"; hero="https://www.apple.com/ca/macbook-pro/"
  else tint="#E6DDF3"; hero="https://www.apple.com/ca/macbook-air/"; fi
  data="$(mktemp -d -t tuff-readme)"
  script="$(cat <<SCRIPT
wait 3
macappearance $theme
appearance $theme
resize 1440 900
spacecolor $tint
open https://www.youtube.com
wait 2.5
fav
open https://open.spotify.com
wait 2.5
fav
open https://github.com
wait 2.5
fav
open https://www.figma.com
wait 2.5
fav
open https://www.notion.com
wait 2.5
fav
open https://calendar.google.com
wait 2.5
fav
open https://en.wikipedia.org/wiki/Main_Page
wait 2.5
pin
open https://developer.apple.com/documentation/webkit
wait 2.5
folder Reading
open https://webkit.org/blog/
wait 2.5
tofolder 0
open https://news.ycombinator.com
wait 2.5
open https://www.theverge.com
wait 3
open $hero
wait 12
front
wait 1.5
snap $OUT/vertical-$theme.png 2x
layout horizontal
wait 2
front
wait 0.5
snap $OUT/horizontal-$theme.png 2x
layout vertical
wait 1.5
cmdbar
wait 1
type sp
wait 2
front
wait 0.5
snap $OUT/cmdbar-$theme.png 2x
cmdbar close
wait 1
peeklink https://webkit.org/blog/
wait 7
front
wait 0.5
snap $OUT/peek-$theme.png 2x
peeklink close
wait 1
open https://developer.apple.com/documentation/webkit
wait 5
split https://www.youtube.com/@Apple/videos
wait 7
front
wait 0.5
snap $OUT/split-$theme.png 2x
split off
wait 1
open https://en.wikipedia.org/wiki/Saturn
wait 8
reader on
wait 4
front
wait 0.5
snap $OUT/reader-$theme.png 2x
reader off
wait 1
open $hero
wait 6
installask https://chromewebstore.google.com/detail/dark-reader/eimadpbcbfnmbkopoojfekhnkhdbieeh
wait 8
front
wait 0.5
snap $OUT/extension-$theme.png 2x
prompt yes
install https://chromewebstore.google.com/detail/1password-%E2%80%93-password-mana/aeblfdkhhhdcdjpifhhbdiojplfjncoa
install https://chromewebstore.google.com/detail/ublock-origin-lite/ddkjiahejlhfcafbddmgiahcphecmpfh
install https://addons.mozilla.org/en-US/firefox/addon/return-youtube-dislikes/
wait 15
front
wait 0.5
settings appearance
wait 2
snapall $OUT/settings-theme-$theme 2x
settings privacy
wait 1.5
snapall $OUT/settings-privacy-$theme 2x
settings sync
wait 1.5
snapall $OUT/settings-sync-$theme 2x
settings extensions
wait 1.5
snapall $OUT/settings-extensions-$theme 2x
quit
SCRIPT
)"
  echo "Shooting ${theme}…"
  TUFF_DATA_DIR="$data" TUFF_DEBUG_LOG="$data/debug.log" TUFF_DEBUG_SCRIPT="$script" "$APP" >/dev/null 2>&1 || true
  grep -E '^(snap|snapall)|ERR|no window|failed' "$data/debug.log" || true
  rm -rf "$data"
done
echo "Shots in $OUT"
