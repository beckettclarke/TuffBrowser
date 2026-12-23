#!/bin/bash
# Builds a distributable Tuff.app and zips it (optionally signed and notarized), plus a DMG to
# hand to people.
#
#   scripts/release.sh                      # ad-hoc signed build → dist/Tuff-<version>.zip, dist/Tuff.dmg
#   DEVELOPER_ID="Developer ID Application: Your Name (TEAMID)" TEAM_ID=TEAMID scripts/release.sh
#   PUBLISH=1 scripts/release.sh            # …and ship it to everyone through the in-app updater
#   MARKETING_VERSION=0.2.0-nightly.20261118 PUBLISH=1 scripts/release.sh   # a nightly
#
# Optional environment:
#   DEVELOPER_ID / TEAM_ID   sign with a Developer ID and enable the hardened runtime. Found in the
#                            keychain on its own when the Mac has a "Developer ID Application" certificate
#   NOTARY_PROFILE           `notarytool` keychain profile; the app and DMG are notarized and stapled.
#                            Defaults to "tuff-notary" when that profile exists (see "One-time setup")
#   SKIP_NOTARIZE            set to build signed but skip notarization
#
# One-time setup for signed + notarized releases (the script then needs no variables):
#   1. Create a "Developer ID Application" certificate (developer.apple.com → Certificates, or Xcode →
#      Settings → Accounts → Manage Certificates → + ) so it sits in the login keychain.
#   2. xcrun notarytool store-credentials tuff-notary --apple-id <id> --team-id <TEAMID> \
#        --password <app-specific password from appleid.apple.com>
#   3. scripts/icloud-sign.sh --setup, for iCloud sync. Without it the release has no iCloud sync.
#   MARKETING_VERSION        overrides project.yml's version for this build. Nightlies carry a
#                            sortable suffix and count up to the *next* version: 0.2.0-nightly.<date>
#   PUBLISH                  if set, creates the GitHub release v<version> with the zip, which Flint
#                            (the updater) offers to users. Needs `gh`; NOTES=file.md for the notes
set -euo pipefail
DESKTOP="$(cd "$(dirname "$0")/.." && pwd)"
ROOT="$(cd "$DESKTOP/.." && pwd)"
cd "$DESKTOP"
SECONDS=0

# Pick up a Developer ID certificate and notary profile from this Mac, unless given explicitly.
if [ -z "${DEVELOPER_ID:-}" ]; then
  DEVELOPER_ID=$(security find-identity -v -p codesigning 2>/dev/null \
    | awk -F'"' 'index($2, "Developer ID Application") == 1 { print $2; exit }')
fi
if [ -n "$DEVELOPER_ID" ] && [ -z "${TEAM_ID:-}" ]; then
  # The team ID is the certificate's organisational unit (the code in the name is not it).
  TEAM_ID=$(security find-certificate -c "$DEVELOPER_ID" -p 2>/dev/null | openssl x509 -noout -subject 2>/dev/null \
    | sed -n 's/.*OU *= *\([A-Z0-9]\{10\}\).*/\1/p')
fi
if [ -z "${NOTARY_PROFILE:-}" ] && [ -z "${SKIP_NOTARIZE:-}" ] \
   && xcrun notarytool history --keychain-profile tuff-notary >/dev/null 2>&1; then
  NOTARY_PROFILE=tuff-notary
fi
if [ -n "${SKIP_NOTARIZE:-}" ]; then NOTARY_PROFILE=; fi
if [ -n "$DEVELOPER_ID" ]; then
  echo "Signing as: $DEVELOPER_ID (team ${TEAM_ID:-?})"
else
  echo "WARNING: no Developer ID Application certificate found; signing ad hoc." >&2
  echo "         Users will see Gatekeeper warnings and apps that check the signature (1Password) refuse Tuff." >&2
  if [ -n "${PUBLISH:-}" ]; then
    echo "         Publishing an ad hoc build over signed releases is a downgrade; see the setup in this file's header." >&2
  fi
fi
if [ -n "$DEVELOPER_ID" ] && [ -z "${NOTARY_PROFILE:-}" ] && [ -z "${SKIP_NOTARIZE:-}" ]; then
  echo "WARNING: signed but not notarized: no \"tuff-notary\" profile. Gatekeeper will still warn on first open." >&2
fi

ARGS=(-project TuffBrowser.xcodeproj -scheme TuffBrowser -configuration Release -derivedDataPath "$ROOT/build")
if [ -n "${MARKETING_VERSION:-}" ]; then
  ARGS+=("MARKETING_VERSION=$MARKETING_VERSION")
fi
if [ -n "${DEVELOPER_ID:-}" ]; then
  ARGS+=("CODE_SIGN_IDENTITY=$DEVELOPER_ID" "DEVELOPMENT_TEAM=${TEAM_ID:?set TEAM_ID}" ENABLE_HARDENED_RUNTIME=YES "OTHER_CODE_SIGN_FLAGS=--timestamp")
fi

# Progress bar, warnings and errors, and the build's own time; fails the release if the build fails.
scripts/xcbuild.py --label "Release build" --gen -- xcodebuild "${ARGS[@]}" build

APP="$ROOT/build/Build/Products/Release/Tuff.app"
# iCloud sync needs a provisioning profile, added after the build (see the script; it warns without one).
if [ -n "$DEVELOPER_ID" ]; then scripts/icloud-sign.sh "$APP" --options runtime --timestamp; fi
# Xcode never updates the .app folder's own date, and macOS caches icons by it: a stale date
# makes an updated app keep showing an older build's icon.
touch "$APP"
VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$APP/Contents/Info.plist")
mkdir -p "$ROOT/dist"
ZIP="$ROOT/dist/Tuff-$VERSION.zip"
rm -f "$ZIP"
ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP"

if [ -n "${NOTARY_PROFILE:-}" ]; then
  xcrun notarytool submit "$ZIP" --keychain-profile "$NOTARY_PROFILE" --wait
  xcrun stapler staple "$APP"
  spctl --assess --type execute --verbose "$APP"
  rm -f "$ZIP"
  ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP"
fi

# The DMG keeps one name, so .../releases/latest/download/Tuff.dmg always gets the newest.
DMG="$ROOT/dist/Tuff.dmg"
scripts/make-dmg.sh "$APP" "$DMG"

# Sign the DMG too, and notarize + staple it, so a downloaded installer opens without a warning.
if [ -n "$DEVELOPER_ID" ]; then
  codesign --force --sign "$DEVELOPER_ID" --timestamp "$DMG"
  if [ -n "${NOTARY_PROFILE:-}" ]; then
    xcrun notarytool submit "$DMG" --keychain-profile "$NOTARY_PROFILE" --wait
    xcrun stapler staple "$DMG"
  fi
fi

echo "App:  $(du -sh "$APP" | cut -f1)   ($APP)"
echo "Zip:  $(du -sh "$ZIP" | cut -f1)   ($ZIP)"
echo "DMG:  $(du -sh "$DMG" | cut -f1)   ($DMG)"

if [ -n "${PUBLISH:-}" ]; then
  # Flint compares the tag with the app's CFBundleShortVersionString and picks Tuff-*.zip;
  # the DMG is for people installing by hand.
  # Suffixed versions (0.2.0-nightly.…) are pre-releases: only the nightly channel gets them.
  GH=(--title "Tuff $VERSION")
  if [[ $VERSION == *-* ]]; then GH+=(--prerelease); fi
  if [ -n "${NOTES:-}" ]; then GH+=(--notes-file "$NOTES"); else GH+=(--generate-notes); fi
  gh release create "v$VERSION" "$ZIP" "$DMG" "${GH[@]}"
fi

echo "Total time: $((SECONDS / 60))m $((SECONDS % 60))s"
