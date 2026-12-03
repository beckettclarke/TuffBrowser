#!/bin/bash
# Packs Tuff.app into a branded installer DMG: the app's light card style (make-dmg-background.swift),
# the app on the left, Applications on the right, and the app icon as the volume icon.
#
#   scripts/make-dmg.sh build/Build/Products/Release/Tuff.app dist/Tuff.dmg
#
# Finder lays the window out (AppleScript), so the first run asks to let the terminal control Finder.
# Icon positions must match the Layout in make-dmg-background.swift.
set -euo pipefail
DESKTOP="$(cd "$(dirname "$0")/.." && pwd)"
ROOT="$(cd "$DESKTOP/.." && pwd)"
cd "$ROOT"

APP=${1:?usage: make-dmg.sh <Tuff.app> <out.dmg>}
DMG=${2:?usage: make-dmg.sh <Tuff.app> <out.dmg>}
VOLNAME="Tuff"
WIDTH=660 HEIGHT=420

WORK=$(mktemp -d)
MOUNT=""
cleanup() {
  if [ -n "$MOUNT" ] && [ -d "$MOUNT" ]; then hdiutil detach -quiet -force "$MOUNT" || true; fi
  rm -rf "$WORK"
}
trap cleanup EXIT

# Background: branding/dmg/background.png (660x420) + background@2x.png (1320x840) if they exist,
# otherwise drawn by make-dmg-background.swift. Both go into one TIFF so Retina screens get the sharp one.
if [ -f branding/dmg/background.png ] && [ -f branding/dmg/background@2x.png ]; then
  cp branding/dmg/background.png branding/dmg/background@2x.png "$WORK/"
else
  swift "$DESKTOP/scripts/make-dmg-background.swift" "$WORK" "$ROOT/branding/TuffBrowser Logo.svg" 2>/dev/null
fi
tiffutil -cathidpicheck "$WORK/background.png" "$WORK/background@2x.png" -out "$WORK/background.tiff" 2>/dev/null

STAGE="$WORK/stage"
mkdir -p "$STAGE/.background"
ditto "$APP" "$STAGE/Tuff.app"
ln -s /Applications "$STAGE/Applications"
cp "$WORK/background.tiff" "$STAGE/.background/background.tiff"
cp "$APP/Contents/Resources/AppIcon.icns" "$STAGE/.VolumeIcon.icns"

# A writable image to arrange, converted to a compressed read-only one at the end.
RW="$WORK/rw.dmg"
SIZE_MB=$(( $(du -sm "$STAGE" | cut -f1) + 40 ))
hdiutil create -quiet -volname "$VOLNAME" -srcfolder "$STAGE" -fs HFS+ -format UDRW -size "${SIZE_MB}m" "$RW"
MOUNT=$(hdiutil attach -readwrite -noverify -noautoopen "$RW" | awk -F'\t' '/\/Volumes\// { print $NF; exit }')
DISK=$(basename "$MOUNT")   # "Tuff", or "Tuff 1" if another Tuff volume is already mounted

SetFile -a C "$MOUNT"        # use .VolumeIcon.icns
SetFile -a V "$MOUNT/.VolumeIcon.icns" 2>/dev/null || true

osascript <<EOF
tell application "Finder"
  tell disk "$DISK"
    open
    set win to container window
    set current view of win to icon view
    set toolbar visible of win to false
    set statusbar visible of win to false
    set pathbar visible of win to false
    -- bounds include the 32pt title bar; the content area is ${WIDTH}x${HEIGHT}.
    set bounds of win to {200, 120, 200 + $WIDTH, 120 + $HEIGHT + 32}
    set opts to the icon view options of win
    set arrangement of opts to not arranged
    set icon size of opts to 128
    set text size of opts to 13
    set label position of opts to bottom
    set shows item info of opts to false
    set shows icon preview of opts to false
    set background picture of opts to file ".background:background.tiff"
    set position of item "Tuff.app" of win to {172, 206}
    set position of item "Applications" of win to {488, 206}
    update without registering applications
    delay 2
    close
  end tell
end tell
EOF

# Let Finder write .DS_Store before the image is sealed.
for _ in 1 2 3 4 5 6 7 8 9 10; do
  [ -f "$MOUNT/.DS_Store" ] && break
  sleep 1
done
chmod -Rf go-w "$MOUNT" 2>/dev/null || true
rm -rf "$MOUNT/.fseventsd" "$MOUNT/.Trashes" 2>/dev/null || true
sync
hdiutil detach -quiet "$MOUNT" || hdiutil detach -quiet -force "$MOUNT"
MOUNT=""

mkdir -p "$(dirname "$DMG")"
rm -f "$DMG"
hdiutil convert -quiet "$RW" -format ULFO -o "$DMG"
