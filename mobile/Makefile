ROOT_DIR := ..
BUILD_DIR := $(ROOT_DIR)/build/Mobile
XCBUILD := $(ROOT_DIR)/desktop/scripts/xcbuild.py --root .
# No simulators: builds, runs and tests go to this Mac, which runs the iPhone / iPad app natively
# ("Designed for iPad"). Signing uses the Apple Development certificate of the team in project.yml.
MAC := 'platform=macOS,arch=arm64,variant=Designed for iPad'
XCODEBUILD := xcodebuild -project TuffMobile.xcodeproj -scheme Tuff -derivedDataPath $(BUILD_DIR) -allowProvisioningUpdates
APP := $(BUILD_DIR)/Build/Products/Debug-iphoneos/Tuff.app
BUNDLE_ID := ca.beckettclarke.TuffBrowser.debug
# The iPhone or iPad `device` installs on: its name or identifier from `xcrun devicectl list devices`.
DEVICE ?=

.PHONY: gen build device test clean

## Generate the Xcode project from project.yml (needs `brew install xcodegen`)
gen:
	xcodegen generate

## Debug build for this Mac (the full log is build/ios-debug-build.log)
build:
	@$(XCBUILD) --label "iOS debug build" --gen -- $(XCODEBUILD) -destination $(MAC) -configuration Debug build

## Build for iPhone / iPad, then install and open it on DEVICE (e.g. make device DEVICE="Beckett’s iPhone 17 Pro 1TB")
device:
	@test -n "$(DEVICE)" || { echo 'Name the device: make device DEVICE="<name or id from xcrun devicectl list devices>"'; exit 1; }
	@$(XCBUILD) --label "iOS device build" --gen -- $(XCODEBUILD) -destination 'generic/platform=iOS' -configuration Debug build
	xcrun devicectl device install app --device "$(DEVICE)" $(APP)
	xcrun devicectl device process launch --device "$(DEVICE)" $(BUNDLE_ID)

## Unit tests (TuffTests), run on this Mac
test:
	@$(XCBUILD) --label "iOS unit tests" --gen --tests -- $(XCODEBUILD) -destination $(MAC) -configuration Debug test

clean:
	rm -rf $(BUILD_DIR) TuffMobile.xcodeproj
