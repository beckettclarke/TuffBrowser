#!/bin/bash
# Signs a built Tuff.app again so it can use iCloud (Settings → Sync), or leaves it as it is, without
# iCloud sync, when this Mac can't.
#
#   scripts/icloud-sign.sh path/to/Tuff.app [extra codesign options]
#   scripts/icloud-sign.sh --setup              # makes the Developer ID profiles (once per Mac)
#
# iCloud, its pushes and iCloud Keychain take entitlements that macOS only accepts from an app with a
# provisioning profile that grants them: with the entitlements and no profile, the app is killed as it
# starts. Xcode only makes Developer ID profiles while exporting an archive, and won't build with one
# it manages itself, so --setup exports a tiny app under Tuff's bundle IDs to have Xcode make them
# (Xcode has to be signed in to the team's Apple account), and this adds the profile after the build.
#
#   ICLOUD_SIGN_KIND   certificate kind (default "Developer ID Application"). With "Apple Development" the
#                      app uses CloudKit's Development environment: for testing, and for changing the schema.
#
# Developer ID builds use CloudKit's Production environment, which takes no record type or field it doesn't
# know. A Development build makes new ones by saving them (`sync icloud` in a debug script); then deploy
# the schema to Production in the CloudKit Console (icloud.developer.apple.com → Deploy Schema Changes).
set -euo pipefail
CONTAINER=iCloud.ca.beckettclarke.TuffBrowser
BUNDLE_IDS=(ca.beckettclarke.TuffBrowser ca.beckettclarke.TuffBrowser.debug)
PROFILES="$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles"
KIND="${ICLOUD_SIGN_KIND:-Developer ID Application}"
HERE="$(cd "$(dirname "$0")" && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

identity=$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' -v kind="$KIND" 'index($2, kind) == 1 { print $2; exit }')
team=
if [ -n "$identity" ]; then
  team=$(security find-certificate -c "$identity" -p | openssl x509 -noout -subject | sed -n 's/.*OU *= *\([A-Z0-9]\{10\}\).*/\1/p')
fi

if [ "${1:-}" = "--setup" ]; then
  [ -n "$team" ] || { echo "No \"$KIND\" certificate in the keychain." >&2; exit 1; }
  cd "$TMP"
  mkdir Sources
  echo 'print("")' > Sources/main.swift
  cat > project.yml <<YML
name: Profile
targets:
  Profile:
    type: application
    platform: macOS
    deploymentTarget: "15.4"
    sources: [Sources]
    entitlements:
      path: Profile.entitlements
      properties:
        com.apple.developer.icloud-container-identifiers: [$CONTAINER]
        com.apple.developer.icloud-services: [CloudKit]
        com.apple.developer.aps-environment: development
        keychain-access-groups: [\$(AppIdentifierPrefix)ca.beckettclarke.TuffBrowser.shared]
    settings:
      base: { DEVELOPMENT_TEAM: $team, CODE_SIGN_STYLE: Automatic, GENERATE_INFOPLIST_FILE: YES, SWIFT_VERSION: "5.0", ENABLE_HARDENED_RUNTIME: YES }
YML
  cat > options.plist <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>method</key><string>developer-id</string>
  <key>signingStyle</key><string>automatic</string>
  <key>teamID</key><string>$team</string>
  <key>iCloudContainerEnvironment</key><string>Production</string>
</dict></plist>
PLIST
  xcodegen generate -q
  for id in "${BUNDLE_IDS[@]}"; do
    xcodebuild -quiet -project Profile.xcodeproj -scheme Profile -derivedDataPath dd -allowProvisioningUpdates \
      PRODUCT_BUNDLE_IDENTIFIER="$id" -archivePath "$id.xcarchive" archive
    xcodebuild -quiet -exportArchive -archivePath "$id.xcarchive" -exportPath "$id" -exportOptionsPlist options.plist -allowProvisioningUpdates
    echo "Profile ready for $id"
  done
  exit 0
fi

APP="$1"; shift
leave() { echo "WARNING: $1; this build can't sync with iCloud." >&2; exit 0; }
[ -n "$team" ] || leave "no \"$KIND\" certificate in the keychain"
bundle=$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$APP/Contents/Info.plist")
if [ "$KIND" = "Developer ID Application" ]; then environment=Production; push=production; else environment=Development; push=development; fi

# The newest unexpired Mac profile for this app that grants the container, for this kind of certificate.
profile=
while IFS= read -r file; do
  security cms -D -i "$file" > "$TMP/profile.plist" 2>/dev/null || continue
  value() { /usr/libexec/PlistBuddy -c "Print :$1" "$TMP/profile.plist" 2>/dev/null || true; }
  [ "$(value Entitlements:com.apple.application-identifier)" = "$team.$bundle" ] || continue
  [[ "$(value Entitlements:com.apple.developer.icloud-container-identifiers)" == *"$CONTAINER"* ]] || continue
  all=$(value ProvisionsAllDevices)
  if [ "$environment" = Production ]; then [ "$all" = true ] || continue; else [ "$all" != true ] || continue; fi
  [ "$(plutil -extract ExpirationDate raw "$TMP/profile.plist")" \> "$(date -u +%Y-%m-%dT%H:%M:%SZ)" ] || continue
  profile="$file"
  break
done < <(ls -t "$PROFILES"/*.provisionprofile 2>/dev/null)
[ -n "$profile" ] || leave "no iCloud provisioning profile for $bundle (make one with scripts/icloud-sign.sh --setup)"

cp "$HERE/../TuffBrowser/Resources/TuffBrowser.entitlements" "$TMP/app.entitlements"
add() { /usr/libexec/PlistBuddy -c "Add :$1 $2" "$TMP/app.entitlements"; }
add com.apple.application-identifier "string $team.$bundle"
add com.apple.developer.team-identifier "string $team"
add com.apple.developer.icloud-container-environment "string $environment"
add com.apple.developer.icloud-container-identifiers array
add com.apple.developer.icloud-container-identifiers:0 "string $CONTAINER"
add com.apple.developer.icloud-services array
add com.apple.developer.icloud-services:0 "string CloudKit"
add com.apple.developer.aps-environment "string $push"
add keychain-access-groups array
add keychain-access-groups:0 "string $team.ca.beckettclarke.TuffBrowser.shared"

cp "$profile" "$APP/Contents/embedded.provisionprofile"
xattr -c "$APP/Contents/embedded.provisionprofile"
codesign --force --sign "$identity" --entitlements "$TMP/app.entitlements" "$@" "$APP"
echo "Signed for iCloud ($environment) as $identity"
