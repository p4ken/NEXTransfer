override BIN := NEX-6 Wireless Transfer
override BUNDLE := $(BIN).app
override SOURCES = $(wildcard Sources/*.swift)

all: quit clean icon build launch

build: FORCE
	mkdir -p "$(BUNDLE)/Contents/MacOS"
	swiftc $(SOURCES) -o "$(BUNDLE)/Contents/MacOS/$(BIN)"

icon: FORCE
	mkdir -p "$(BUNDLE)/Contents/Resources"
	iconutil --convert icns --output "$(BUNDLE)/Contents/Resources/AppIcon.icns" AppIcon.iconset
	/usr/libexec/PlistBuddy -c "Add :CFBundleIconFile string AppIcon" "$(BUNDLE)/Contents/Info.plist"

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
