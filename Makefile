CC            := /usr/bin/clang
ARCH          := -arch arm64 -mmacosx-version-min=13.0
TEST_BIN      := test_hid_protocols
HUMAN_BIN     := test_human_mouse
TESTER_BIN    := test_classifier

.PHONY: all build test e2e clean

all: build

build:
	./build.sh

test: build
	bash tests/test_bundle_driver.sh
	$(CC) $(ARCH) -O2 -Wall -Wextra -Isrc/common -framework CoreGraphics \
		-o $(TEST_BIN) tests/test_hid_protocols.c
	./$(TEST_BIN) ./SkyproHIDBridge
	$(CC) $(ARCH) -O2 -Wall -Wextra -Isrc/common \
		-o $(HUMAN_BIN) src/common/sd_human_mouse.c tests/test_human_mouse.c -lm
	./$(HUMAN_BIN)
	swiftc -O -swift-version 5 -warnings-as-errors \
		-target arm64-apple-macos13.0 \
		-module-cache-path .build/modcache \
		-framework Cocoa -framework CoreGraphics \
		tester/src/ProcessResolver.swift \
		tester/src/EventModels.swift \
		tester/src/EventLogWriter.swift \
		tester/tests/test_classifier.swift \
		-o $(TESTER_BIN)
	./$(TESTER_BIN)
	@set -e; for name in app_version localization panel_geometry; do \
		/usr/bin/swiftc -O -whole-module-optimization -swift-version 5 -warnings-as-errors \
			-target arm64-apple-macos13.0 -module-cache-path .build/modcache \
			src/ui/Localization.swift src/ui/PanelGeometry.swift tests/test_$$name.swift \
			-o .build/test_$$name; \
		.build/test_$$name; \
	done

e2e:
	python3 tests/run_e2e_suite.py

clean:
	rm -rf .build Skypro.app SkyproTester.app SkyPro.app SkyDriver.app SkyproHIDBridge SkyProHIDBridge SkyDriverHIDBridge $(TEST_BIN) $(HUMAN_BIN) $(TESTER_BIN)
