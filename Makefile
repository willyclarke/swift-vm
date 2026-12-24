PROJECT  := SwiftVM.xcodeproj
SCHEME   := SwiftVM
CONFIG   := Release
BUILD_DIR := build
DERIVED  := $(BUILD_DIR)/DerivedData
APP      := $(DERIVED)/Build/Products/$(CONFIG)/SwiftVM.app
STAGING  := $(BUILD_DIR)/.dmg-staging
ENTITLEMENTS_DEFAULT := SwiftVM/SwiftVM.entitlements
ENTITLEMENTS_BRIDGED := SwiftVM/SwiftVM-Bridged.entitlements

VERSION  = $(shell test -f "$(APP)/Contents/Info.plist" && \
             /usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" \
             "$(APP)/Contents/Info.plist" 2>/dev/null || echo "dev")
DMG      = $(BUILD_DIR)/SwiftVM-$(VERSION).dmg

# swiftvm CLI: plain swiftc build sharing the VM code with the app (no Xcode target).
PREFIX           ?= /usr/local
CLI_BIN          := $(BUILD_DIR)/swiftvm
CLI_ENTITLEMENTS := CLI/swiftvm.entitlements
# The CLI's BuildInfo.swift is generated in build/ on every `make cli`, so
# `swiftvm version` shows the current commit without touching the app's tracked copy.
CLI_BUILDINFO    := $(BUILD_DIR)/cli/BuildInfo.swift
CLI_SOURCES      := $(wildcard CLI/*.swift) SwiftVM/VMBundle.swift \
                    SwiftVM/VMConfigurationBuilder.swift SwiftVM/ProfinetSwitch.swift \
                    SwiftVM/DetachedProcess.swift SwiftVM/PrivateNetwork.swift \
                    SwiftVM/BundleRegistry.swift \
                    $(CLI_BUILDINFO)
CLI_TARGET       := $(shell uname -m)-apple-macos14

BOX              ?= $(BUILD_DIR)/void-arm64.box

PLUGIN_DIR       := vagrant/vagrant-swiftvm
PLUGIN_VERSION    = $(shell sed -n 's/.*VERSION = "\(.*\)"/\1/p' $(PLUGIN_DIR)/lib/vagrant-swiftvm/version.rb)

.PHONY: build build-bridged install dmg notarize clean help cli install-cli box plugin

help:
	@echo "Targets:"
	@echo "  build         — compile Release .app (NAT networking, default entitlements)"
	@echo "  build-bridged — compile Release .app with com.apple.vm.networking entitlement"
	@echo "                  (requires Apple approval — see CLAUDE.md)"
	@echo "  install       — build and copy SwiftVM.app to /Applications"
	@echo "  dmg           — build and package into a distributable DMG"
	@echo "  notarize      — submit DMG to Apple notarization and staple ticket"
	@echo "  cli           — compile the swiftvm command-line tool to $(CLI_BIN)"
	@echo "  install-cli   — build and copy swiftvm to PREFIX/bin (default /usr/local)"
	@echo "  box           — package a stopped bundle as a Vagrant box:"
	@echo "                  make box BUNDLE=\"path/to/VM.bundle\" [BOX=$(BOX)]"
	@echo "  plugin        — build the vagrant-swiftvm gem and install it into Vagrant"
	@echo "  clean         — remove all build artefacts"

## Compile a Release build (NAT networking, default entitlements).
build: _update-build-info
	xcodebuild \
	  -project "$(PROJECT)" \
	  -scheme "$(SCHEME)" \
	  -configuration "$(CONFIG)" \
	  -derivedDataPath "$(DERIVED)" \
	  CODE_SIGN_ENTITLEMENTS="$(ENTITLEMENTS_DEFAULT)" \
	  build

## Compile a Release build with bridged networking entitlement.
## Requires com.apple.vm.networking approval from Apple — see CLAUDE.md.
build-bridged: _update-build-info
	xcodebuild \
	  -project "$(PROJECT)" \
	  -scheme "$(SCHEME)" \
	  -configuration "$(CONFIG)" \
	  -derivedDataPath "$(DERIVED)" \
	  CODE_SIGN_ENTITLEMENTS="$(ENTITLEMENTS_BRIDGED)" \
	  build

## Build and install to /Applications.
install: build
	@echo "Installing to /Applications/SwiftVM.app…"
	rm -rf /Applications/SwiftVM.app
	cp -R "$(APP)" /Applications/SwiftVM.app
	@echo "Done."

## Build and create a drag-to-install DMG.
dmg: build
	@rm -rf "$(STAGING)"
	@mkdir -p "$(STAGING)"
	cp -R "$(APP)" "$(STAGING)/SwiftVM.app"
	ln -s /Applications "$(STAGING)/Applications"
	hdiutil create \
	  -volname "SwiftVM" \
	  -srcfolder "$(STAGING)" \
	  -ov \
	  -format UDZO \
	  "$(DMG)"
	@rm -rf "$(STAGING)"
	@echo "Created $(DMG)"

## Notarize and staple the DMG for Gatekeeper-clean distribution.
##
## One-time setup (replace values with your own):
##   xcrun notarytool store-credentials "swiftvm-notarytool" \
##     --apple-id "you@example.com" \
##     --team-id "XXXXXXXXXX" \
##     --password "<app-specific-password>"
##
## Also requires the Xcode project to use a Developer ID Application
## certificate (not the default Development certificate) and have
## Hardened Runtime enabled in Signing & Capabilities.
notarize: dmg
	xcrun notarytool submit "$(DMG)" \
	  --keychain-profile "swiftvm-notarytool" \
	  --wait
	xcrun stapler staple "$(DMG)"
	@echo "Notarized and stapled $(DMG)"

## Compile the swiftvm CLI and ad-hoc sign it with the virtualization entitlement.
cli: $(CLI_BIN)

# Always checked; the script only rewrites the file (and so triggers a relink)
# when the commit hash changed.
$(CLI_BUILDINFO): _force
	@bash scripts/update-build-info.sh "$@"

.PHONY: _force
_force:

$(CLI_BIN): $(CLI_SOURCES) $(CLI_ENTITLEMENTS)
	@mkdir -p "$(BUILD_DIR)"
	swiftc -O -target $(CLI_TARGET) -framework Virtualization $(CLI_SOURCES) -o "$@"
	codesign --force --entitlements "$(CLI_ENTITLEMENTS)" -s - "$@"

## Build and install the swiftvm CLI to $(PREFIX)/bin.
install-cli: cli
	install -d "$(PREFIX)/bin"
	install -m 755 "$(CLI_BIN)" "$(PREFIX)/bin/swiftvm"

## Package a stopped, sealed bundle as a Vagrant box (see postinstall/void-linux/vagrant.sh).
box: cli
	@test -n "$(BUNDLE)" || { echo 'usage: make box BUNDLE="path/to/VM.bundle" [BOX=out.box]'; exit 2; }
	scripts/make-box.sh "$(BUNDLE)" "$(BOX)"

## Build the Vagrant provider gem and (re)install it into Vagrant.
plugin:
	cd "$(PLUGIN_DIR)" && gem build vagrant-swiftvm.gemspec
	vagrant plugin install "$(PLUGIN_DIR)/vagrant-swiftvm-$(PLUGIN_VERSION).gem"

_update-build-info:
	@bash scripts/update-build-info.sh

## Remove all build artefacts.
clean:
	rm -rf "$(BUILD_DIR)"
