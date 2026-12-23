ROOT_DIR := ..
BUILD_DIR := $(ROOT_DIR)/build/Mobile
XCBUILD := $(ROOT_DIR)/desktop/scripts/xcbuild.py --root .
# No simulators: builds, runs and tests go to this Mac, which runs the iPhone / iPad app natively
# ("Designed for iPad"). Signing uses the Apple Development certificate of the team in project.yml.
MAC := 'platform=macOS,arch=arm64,variant=Designed for iPad'
XCODEBUILD := xcodebuild -project TuffMobile.xcodeproj -scheme Tuff -derivedDataPath $(BUILD_DIR) -allowProvisioningUpdates
# On the Mac, an identity of its own: macOS won't start an iPad app while another with the same one is running,
# and desktop's Debug build has that one too. Without iCloud: tests and test runs mustn't touch the user's.
ON_MAC := -destination $(MAC) TUFF_ID_SUFFIX=.mac TUFF_ICLOUD=NO CODE_SIGN_ENTITLEMENTS=
APP := $(BUILD_DIR)/Build/Products/Debug-iphoneos/Tuff.app
BUNDLE_ID := ca.beckettclarke.TuffBrowser.debug
# The iPhone or iPad `device` installs on: its name or identifier from `xcrun devicectl list devices`.
DEVICE ?=

.PHONY: gen build device test archive testflight clean

ARCHIVE := $(BUILD_DIR)/Tuff.xcarchive
EXPORT := $(BUILD_DIR)/Export
# App Store Connect takes each build number once: the time, in UTC.
BUILD_NUMBER := $(shell date -u +%Y%m%d%H%M)

## Generate the Xcode project from project.yml (needs `brew install xcodegen`)
gen:
	xcodegen generate

## Debug build for this Mac (the full log is build/ios-debug-build.log)
build:
	@$(XCBUILD) --label "iOS debug build" --gen -- $(XCODEBUILD) $(ON_MAC) -configuration Debug build

## Build for iPhone / iPad, then install and open it on DEVICE (e.g. make device DEVICE="Beckett’s iPhone 17 Pro 1TB")
device:
	@test -n "$(DEVICE)" || { echo 'Name the device: make device DEVICE="<name or id from xcrun devicectl list devices>"'; exit 1; }
	@$(XCBUILD) --label "iOS device build" --gen -- $(XCODEBUILD) -destination 'generic/platform=iOS' -configuration Debug build
	xcrun devicectl device install app --device "$(DEVICE)" $(APP)
	xcrun devicectl device process launch --device "$(DEVICE)" $(BUNDLE_ID)

## Unit tests (TuffTests), run on this Mac
test:
	@$(XCBUILD) --label "iOS unit tests" --gen --tests -- $(XCODEBUILD) $(ON_MAC) -configuration Debug test

## Release build, signed for App Store Connect but not sent: build/Mobile/Export/Tuff.ipa
archive:
	@rm -rf $(ARCHIVE) $(EXPORT)
	@$(XCBUILD) --label "iOS archive" --gen -- $(XCODEBUILD) -destination 'generic/platform=iOS' -configuration Release \
		-archivePath $(ARCHIVE) CURRENT_PROJECT_VERSION=$(BUILD_NUMBER) archive
	xcodebuild -exportArchive -archivePath $(ARCHIVE) -exportPath $(EXPORT) -exportOptionsPlist ExportOptions.plist -allowProvisioningUpdates

## The same, then sent to App Store Connect for TestFlight. Only when the user asks: it publishes a build.
## Xcode has to be signed in to the team's Apple account, and the app has to exist in App Store Connect.
testflight: archive
	plutil -replace destination -string upload -o $(BUILD_DIR)/UploadOptions.plist ExportOptions.plist
	xcodebuild -exportArchive -archivePath $(ARCHIVE) -exportPath $(EXPORT) -exportOptionsPlist $(BUILD_DIR)/UploadOptions.plist -allowProvisioningUpdates

clean:
	rm -rf $(BUILD_DIR) TuffMobile.xcodeproj
