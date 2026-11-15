override BIN := NEX-6 Wireless Transfer
override BUNDLE := $(BIN).app
override SOURCES = $(wildcard Sources/*.swift)
# Stable bundle ID: Location (TCC) permission and Keychain access are
# tied to this + the code signature.  Changing it resets the grant.
override BUNDLE_ID := jp.p4ken.nex6-wireless-transfer
override VERSION := 1.0

PLIST := $(BUNDLE)/Contents/Info.plist
NETWORK_DESC := Connect to the camera via Wi-Fi

all: quit clean icon build plist sign launch

build: FORCE
	mkdir -p "$(BUNDLE)/Contents/MacOS"
	swiftc $(SOURCES) -o "$(BUNDLE)/Contents/MacOS/$(BIN)"

icon: FORCE
	mkdir -p "$(BUNDLE)/Contents/Resources"
	iconutil --convert icns --output "$(BUNDLE)/Contents/Resources/AppIcon.icns" AppIcon.iconset

plist: FORCE
	mkdir -p "$(BUNDLE)/Contents"
	rm -f "$(PLIST)"
	/usr/libexec/PlistBuddy -c "Add :CFBundleName string $(BIN)" "$(PLIST)"
	/usr/libexec/PlistBuddy -c "Add :CFBundleDisplayName string $(BIN)" "$(PLIST)"
	/usr/libexec/PlistBuddy -c "Add :CFBundleIdentifier string $(BUNDLE_ID)" "$(PLIST)"
	/usr/libexec/PlistBuddy -c "Add :CFBundleExecutable string $(BIN)" "$(PLIST)"
	/usr/libexec/PlistBuddy -c "Add :CFBundleIconFile string AppIcon" "$(PLIST)"
	/usr/libexec/PlistBuddy -c "Add :CFBundlePackageType string APPL" "$(PLIST)"
	/usr/libexec/PlistBuddy -c "Add :CFBundleInfoDictionaryVersion string 6.0" "$(PLIST)"
	/usr/libexec/PlistBuddy -c "Add :CFBundleShortVersionString string $(VERSION)" "$(PLIST)"
	/usr/libexec/PlistBuddy -c "Add :CFBundleVersion string 1" "$(PLIST)"
	/usr/libexec/PlistBuddy -c "Add :LSMinimumSystemVersion string 13.0" "$(PLIST)"
	/usr/libexec/PlistBuddy -c "Add :NSHighResolutionCapable bool true" "$(PLIST)"
	/usr/libexec/PlistBuddy -c "Add :NSLocationUsageDescription string $(NETWORK_DESC)" "$(PLIST)"
	/usr/libexec/PlistBuddy -c "Add :NSLocationAlwaysAndWhenInUseUsageDescription string $(NETWORK_DESC)" "$(PLIST)"
	/usr/libexec/PlistBuddy -c "Add :NSLocationWhenInUseUsageDescription string $(NETWORK_DESC)" "$(PLIST)"
	/usr/libexec/PlistBuddy -c "Add :NSLocalNetworkUsageDescription string $(NETWORK_DESC)" "$(PLIST)"

# Ad-hoc signing.  Without any signature, Location permission
# cannot be reliably granted/stored for the app, and the prompt
# may never appear.  Must run after plist/icon/build.
sign: FORCE
	codesign --force --sign - "$(BUNDLE)"

# `quit app` only *asks* the app to quit; osascript returns while
# termination is still in flight.  Wait until it is really gone
# (max ~10s).  The `is running` guard also avoids launching the
# app just to quit it when it was not running in the first place.
quit: FORCE
	@osascript \
		-e 'if application "$(BIN)" is running then' \
		-e 'quit application "$(BIN)"' \
		-e 'set n to 0' \
		-e 'repeat while application "$(BIN)" is running and n < 50' \
		-e 'delay 0.2' \
		-e 'set n to n + 1' \
		-e 'end repeat' \
		-e 'end if' || true

launch: quit
	open "$(BUNDLE)"

clean: FORCE
	rm -rf "$(BUNDLE)"

install: FORCE
	cp -r "$(BUNDLE)" /Applications/

format: FORCE
	swift format $(SOURCES) --in-place

.PHONY: FORCE
FORCE:
