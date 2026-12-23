APP_NAME := Tuff
SCHEME := TuffBrowser
ROOT_DIR := ..
BUILD_DIR := $(ROOT_DIR)/build
DIST_DIR := $(ROOT_DIR)/dist
DEBUG_APP := $(BUILD_DIR)/Build/Products/Debug/$(APP_NAME).app
RELEASE_APP := $(BUILD_DIR)/Build/Products/Release/$(APP_NAME).app
# install-fast keeps its own derived data, so switching between it and `release` doesn't rebuild everything.
FAST_DIR := $(BUILD_DIR)/FastRelease
FAST_APP := $(FAST_DIR)/Build/Products/Release/$(APP_NAME).app
# Builds are signed ad hoc unless the keychain holds a Developer ID certificate, which is then
# used automatically (see scripts/signing-args.sh; SIGN_KIND picks another kind of certificate).
SIGNING := $(shell scripts/signing-args.sh)
XCODEBUILD := xcodebuild -project TuffBrowser.xcodeproj -scheme $(SCHEME) -derivedDataPath $(BUILD_DIR) $(SIGNING)
# Xcode rewrites the bundle's contents but never the .app folder's own date, and macOS caches
# app icons by path and that date, so without a touch every rebuild shows the first build's icon.
LSREGISTER := /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister

.PHONY: icloud-setup gen build test test-full run release install install-fast copy-to-applications size icon clean

## Generate the Xcode project from project.yml (needs `brew install xcodegen`)
gen:
	xcodegen generate

## Debug build, with a progress bar and the total time (scripts/xcbuild.py; the full log is build/debug-build.log).
## ICLOUD=1 signs it for iCloud sync, in CloudKit's Development environment.
build:
	@scripts/xcbuild.py --label "Debug build" --gen -- $(XCODEBUILD) -configuration Debug build
	@touch $(DEBUG_APP)
	@$(if $(ICLOUD),ICLOUD_SIGN_KIND="Apple Development" scripts/icloud-sign.sh $(DEBUG_APP))

## Unit tests (TuffBrowserTests), without those that only wait on a timer. Hosted in a Tuff that
## opens no windows and loads no profile.
test:
	@scripts/xcbuild.py --label "Unit tests" --gen --tests -- $(XCODEBUILD) -configuration Debug test

## The unit tests with the slow ones `make test` leaves out. xcodebuild hands the test host only the
## variables it is given as TEST_RUNNER_<name>.
test-full:
	@TEST_RUNNER_TUFF_SLOW_TESTS=1 scripts/xcbuild.py --label "Unit tests (full)" --gen --tests -- $(XCODEBUILD) -configuration Debug test

## Build and launch
run: build
	open $(DEBUG_APP)

## Optimised build
release:
	@scripts/xcbuild.py --label "Release build" --gen -- $(XCODEBUILD) -configuration Release build
	@scripts/icloud-sign.sh $(RELEASE_APP)
	@touch $(RELEASE_APP)
	@$(MAKE) size

## Optimised build, copied to /Applications (where helper apps such as 1Password look for browsers)
install: release
	@$(MAKE) copy-to-applications APP=$(RELEASE_APP)

## Like install, but compiles file by file (only what changed) and skips the dSYM. A little less
## optimised than install (no optimising across files); real releases (scripts/release.sh) don't use it.
install-fast:
	@scripts/xcbuild.py --label "Fast release build" --gen -- \
		xcodebuild -project TuffBrowser.xcodeproj -scheme $(SCHEME) -derivedDataPath $(FAST_DIR) $(SIGNING) \
		-configuration Release SWIFT_COMPILATION_MODE=incremental DEBUG_INFORMATION_FORMAT=dwarf build
	@scripts/icloud-sign.sh $(FAST_APP)
	@touch $(FAST_APP)
	@$(MAKE) copy-to-applications APP=$(FAST_APP)

copy-to-applications:
	rm -rf "/Applications/$(APP_NAME).app"
	ditto $(APP) "/Applications/$(APP_NAME).app"
	@touch "/Applications/$(APP_NAME).app"
	@$(LSREGISTER) -f "/Applications/$(APP_NAME).app"
	@codesign -dv "/Applications/$(APP_NAME).app" 2>&1 | grep -E "^(Authority|TeamIdentifier|Signature)" | head -3

## Make the provisioning profiles that let Developer ID builds use iCloud (once per Mac)
icloud-setup:
	@scripts/icloud-sign.sh --setup

## Show how big the release app is
size:
	@du -sh $(RELEASE_APP) | awk '{print "App bundle: " $$1}'
	@du -sh $(RELEASE_APP)/Contents/MacOS/$(APP_NAME) | awk '{print "Executable: " $$1}'

## Regenerate the app icon
icon:
	swift scripts/make-icon.swift $(ROOT_DIR)/shared/Resources/AppIcon.icon $(ROOT_DIR)/branding/TuffBrowser\ Icon\ 1k.png $(ROOT_DIR)/branding/favicon.png

clean:
	rm -rf $(BUILD_DIR) $(DIST_DIR) TuffBrowser.xcodeproj
