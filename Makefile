APP := build/PianoFX.app
BIN := $(APP)/Contents/MacOS/PianoFX
FLAGS := -O -whole-module-optimization -target arm64-apple-macos15.0 -module-cache-path .build/cache
BANK := $(wildcard SoundFonts/Salamander.sf2)
ifneq ($(BANK),)
BANK_STAMP := .build/salamander-ready
endif
SRC := $(wildcard Sources/*.swift)

.PHONY: all run test
all: $(BIN)

$(BIN): $(SRC) $(BANK_STAMP) SoundFonts/CREDITS.txt Sources/Stage.metal Info.plist .build/PianoFX.icns Makefile
	mkdir -p $(APP)/Contents/MacOS $(APP)/Contents/Resources
	xcrun swiftc $(FLAGS) $(SRC) -o $(BIN)
	cp Info.plist $(APP)/Contents/
	cp .build/PianoFX.icns Sources/Stage.metal $(APP)/Contents/Resources/
ifneq ($(BANK),)
	cp -c .build/Salamander-*.sf2 $(APP)/Contents/Resources/ || cp .build/Salamander-*.sf2 $(APP)/Contents/Resources/
	cp SoundFonts/CREDITS.txt $(APP)/Contents/Resources/
endif
	codesign --force --sign - $(APP)

run: all
	open $(APP)

.build/check: $(filter-out Sources/main.swift,$(SRC)) Tests/main.swift Makefile
	mkdir -p .build
	xcrun swiftc $(FLAGS) $(filter %.swift,$^) -o $@

test: .build/check
	.build/check

.PHONY: integration
integration: .build/check $(BANK_STAMP)
	.build/check --hardware

.build/PianoFX.icns: tools/icon.swift
	mkdir -p .build
	xcrun swift -module-cache-path .build/cache tools/icon.swift
	iconutil -c icns .build/PianoFX.iconset -o $@

.PHONY: stress
stress: .build/check $(BANK_STAMP)
	.build/check --hardware --stress

.build/salamander-ready: $(BANK) tools/salamander.py
	mkdir -p .build
	python3 tools/salamander.py
	touch $@
