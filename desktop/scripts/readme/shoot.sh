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

# The sidebar copies the website's screenshot: a School profile, five spaces, coloured folders and
# pinned extensions, in a flat near-black (or near-white) tint. QUICK=1 shoots only the first scene.
# Lines of a debug script are also split at ";", so the JavaScript below uses commas instead.
WIKI_THEME="(document.documentElement.className=document.documentElement.className.replace(/skin-theme-clientpref-[a-z]+/,'skin-theme-clientpref-os'),document.querySelector('input[name*=theme][value=os]')?.click(),document.querySelectorAll('#siteNotice,#centralNotice,.cn-fundraising,.ambox').forEach(e=>e.remove()),'ok')"

for theme in "${THEMES[@]}"; do
  if [ "$theme" = dark ]; then tint="#111113"; else tint="#E8E8EB"; fi
  hero="https://en.wikipedia.org/wiki/Cellular_respiration"
  data="$(mktemp -d -t tuff-readme)"
  setup="$(cat <<SCRIPT
wait 3
macappearance $theme
appearance $theme
style solid
resize 1440 900
install aeblfdkhhhdcdjpifhhbdiojplfjncoa
install fcoeoabgfenejglbffodgkkbkcdhcgfn
install ddkjiahejlhfcafbddmgiahcphecmpfh
wait 12
cleartabs
newprofile School @graduationcap.fill
spacename Home
spaceicon house.fill
spacecolor $tint
newspace
wait 1.5
editspace off
spacename Media
spaceicon film.fill
spacecolor $tint
newspace
wait 1.5
editspace off
spacename Day 1 Classes
spaceicon flask.fill
spacecolor $tint
setprofile 1
newspace
wait 1.5
editspace off
spacename Projects
spaceicon hammer.fill
spacecolor $tint
newspace
wait 1.5
editspace off
spacename Ideas
spaceicon bolt.fill
spacecolor $tint
space 2
wait 1
open https://www.figma.com
wait 3
fav
open https://web.whatsapp.com
wait 3
fav
open https://www.home-assistant.io
wait 3
fav
open https://open.spotify.com
wait 3
fav
open https://discord.com
wait 3
fav
open https://www.desmos.com/calculator
wait 3
fav
open https://app.schoology.com/grades/grades
wait 3
pin
tabname Schoology - Grades
open https://en.wikipedia.org/wiki/Cell_(biology)
wait 2
folder Biology
open https://www.khanacademy.org/science/biology
wait 2
tofolder 0
open https://www.poetryfoundation.org
wait 2
folder English
open https://www.litcharts.com
wait 2
tofolder 1
open https://www.sparknotes.com
wait 2
tofolder 1
open https://www.physicsclassroom.com
wait 2
folder Physics
foldercolor 0 green
foldercolor 1 blue
foldercolor 2 red
open https://drive.google.com
wait 3
pin
tabname AP Calculus Textbook
open https://app.schoology.com/home
wait 3
tabname Schoology
open https://docs.google.com
wait 3
tabname Google Docs
open $hero
wait 3
tabname Cellular Respiration
open https://mail.google.com
wait 3
tabname Inbox - Gmail
foldertoggle 0
foldertoggle 1
foldertoggle 2
wait 8
select 9
wait 2
sleep
wait 1
tabicon https://ssl.gstatic.com/images/branding/product/2x/gmail_2020q4_64dp.png Inbox - Gmail
tabicon https://ssl.gstatic.com/images/branding/product/2x/docs_2020q4_64dp.png Google Docs
tabicon https://ssl.gstatic.com/images/branding/product/2x/drive_2020q4_64dp.png AP Calculus Textbook
js $WIKI_THEME
extpin 0 on
extpin 1 on
extpin 2 on
wait 3
js $WIKI_THEME
tablist
front
wait 1.5
snap $OUT/vertical-$theme.png 2x
SCRIPT
)"
  scenes="$(cat <<SCRIPT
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
js $WIKI_THEME
installask https://chromewebstore.google.com/detail/dark-reader/eimadpbcbfnmbkopoojfekhnkhdbieeh
wait 8
front
wait 0.5
snap $OUT/extension-$theme.png 2x
prompt yes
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
  if [ -n "${QUICK:-}" ]; then script="$setup"$'\n'"quit"; else script="$setup"$'\n'"$scenes"; fi
  echo "Shooting ${theme}…"
  # Park the pointer in the screen's bottom-right corner, so no row is drawn hovered.
  osascript -l JavaScript -e 'ObjC.import("AppKit"); const f = $.NSScreen.mainScreen.frame; $.CGWarpMouseCursorPosition({x: f.size.width - 2, y: f.size.height - 2})' >/dev/null 2>&1 || true
  TUFF_DATA_DIR="$data" TUFF_DEBUG_LOG="$data/debug.log" TUFF_DEBUG_SHOW=1 TUFF_DEBUG_SCRIPT="$script" "$APP" >/dev/null 2>&1 || true
  grep -E '^(snap|snapall)|ERR|no window|failed' "$data/debug.log" || true
  rm -rf "$data"
done
echo "Shots in $OUT"
