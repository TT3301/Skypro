CC            := /usr/bin/clang
ARCH          := -arch arm64 -mmacosx-version-min=13.0
TEST_BIN      := test_hid_protocols
TESTER_BIN    := test_classifier

.PHONY: all build test test-ui pointer-check e2e clean

all: build

build:
	./build.sh

test: build
	bash tests/test_bundle_driver.sh
	$(CC) $(ARCH) -O2 -Wall -Wextra -Isrc/common -framework CoreGraphics \
		-o $(TEST_BIN) tests/test_hid_protocols.c
	./$(TEST_BIN) ./SkyproHIDBridge
	$(CC) $(ARCH) -O2 -Wall -Wextra -Isrc/common -framework Foundation -framework IOKit \
		-o .build/test_status_snapshot tests/test_status_snapshot.m
	.build/test_status_snapshot
	/usr/bin/swiftc -O -swift-version 5 -warnings-as-errors \
		-target arm64-apple-macos13.0 -module-cache-path .build/modcache \
		src/ui/InputActivity.swift tests/test_input_activity.swift -o .build/test_input_activity
	.build/test_input_activity
	python3 tests/test_pointer_latency.py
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
	/usr/bin/swiftc -O -whole-module-optimization -swift-version 5 -warnings-as-errors \
		-parse-as-library -target arm64-apple-macos13.0 -module-cache-path .build/modcache \
		-framework AppKit -framework CryptoKit \
		src/ui/Localization.swift src/ui/ReleaseUpdater.swift tests/test_release_updater.swift \
		-o .build/test_release_updater
	.build/test_release_updater

# Offscreen AppKit test. Requires a GUI session, no input permissions.
test-ui:
	@mkdir -p .build
	/usr/bin/swiftc -O -whole-module-optimization -swift-version 5 -warnings-as-errors \
		-target arm64-apple-macos13.0 -module-cache-path .build/modcache \
		$(filter-out tester/src/main.swift,$(wildcard tester/src/*.swift)) \
		tester/tests/test_log_display.swift -o .build/test_log_display
	.build/test_log_display

pointer-check:
	@mkdir -p .build
	$(CC) $(ARCH) -O2 -Wall -Wextra -framework CoreFoundation -framework CoreGraphics \
		tests/pointer_latency.c -o .build/pointer_latency
	python3 tests/pointer_latency.py $(or $(SECONDS_TO_SAMPLE),90) $(or $(POINTER_MODE),both)

e2e:
	python3 tests/run_e2e_suite.py

clean:
	rm -rf .build Skypro.app SkyproTester.app SkyPro.app SkyDriver.app SkyproHIDBridge SkyProHIDBridge SkyDriverHIDBridge $(TEST_BIN) $(TESTER_BIN)
