# MailSmith: build, test and run from the command line.
# The Xcode project is generated from project.yml (XcodeGen) and not committed.
#
# Debug builds are "MailSmith Dev" (bundle id ai.johnnycode.mailsmith.debug, data in
# ~/Library/Application Support/MailSmith Dev, their own Keychain items and defaults). Release is
# the installed "MailSmith" (ai.johnnycode.mailsmith), which updates itself through Sparkle from
# appcast.xml; Tools/release.sh publishes a release.

PROJECT := MailSmith.xcodeproj
DERIVED := build
XCODEBUILD := xcodebuild -project $(PROJECT) -scheme MailSmith -configuration Debug -derivedDataPath $(DERIVED)
# The build number is the commit count, as in Tools/release.sh, so a locally installed build is
# never older than the published release Sparkle compares it with.
XCODEBUILD_RELEASE := xcodebuild -project $(PROJECT) -scheme MailSmith -configuration Release -derivedDataPath $(DERIVED) \
	CURRENT_PROJECT_VERSION=$(shell git rev-list --count HEAD)
APP := $(DERIVED)/Build/Products/Debug/MailSmith.app
RELEASE_APP := $(DERIVED)/Build/Products/Release/MailSmith.app
INSTALLED := /Applications/MailSmith.app

.PHONY: build test run release install icons project clean

build: project
	$(XCODEBUILD) build

test: project
	$(XCODEBUILD) test

# Builds and opens the Debug app, "MailSmith Dev". It never touches the installed MailSmith's data.
run: build
	open $(APP)

release: project
	$(XCODEBUILD_RELEASE) build

# Builds Release and installs it as /Applications/MailSmith.app. Quit MailSmith first: replacing a
# running app's bundle can crash it.
install: release
	@# Anchored, so pgrep doesn't match this shell's own command line.
	@if pgrep -f '^$(INSTALLED)/Contents/MacOS/MailSmith' >/dev/null; then \
		echo "MailSmith is running. Quit it, then run make install again."; exit 1; fi
	rm -rf '$(INSTALLED).installing'
	ditto '$(RELEASE_APP)' '$(INSTALLED).installing'
	rm -rf '$(INSTALLED)'
	mv '$(INSTALLED).installing' '$(INSTALLED)'
	@# Re-register so Finder and the Dock pick up a changed icon instead of a cached one.
	touch '$(INSTALLED)'
	/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f '$(INSTALLED)'
	@echo "Installed $(INSTALLED)"

# Redraws both icon sets from Tools/make-icon.swift.
icons:
	Tools/make-icons.sh

project: $(PROJECT)

# Regenerated when project.yml changes or files are added to or removed from a source folder.
$(PROJECT): project.yml $(shell find MailSmith MailSmithTests -type d)
	xcodegen generate
	@touch $(PROJECT)

clean:
	rm -rf $(DERIVED) $(PROJECT)
