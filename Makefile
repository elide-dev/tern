ELIDE_SOURCE ?= ../elide
# Lua 5.4 from mise (`.mise.toml`) when the shell has not activated it.
LUA ?= $(or $(shell command -v lua 2>/dev/null),mise exec -- lua)
ELIDE_REVISION := $(strip $(shell cat .elide-revision 2>/dev/null))
# The broker's Cargo path dependencies name ../elide; the helpers must come from the same checkout.
ifneq ($(realpath $(ELIDE_SOURCE)),$(realpath ../elide))
$(error ELIDE_SOURCE ($(ELIDE_SOURCE)) is not ../elide, the checkout crates/broker/Cargo.toml builds against; link it there instead)
endif

.PHONY: build broker test test-unit test-plain fmt check check-elide types smoke link repl test-surface android test-android test-android-unit ios test-ios test-ios-unit
build: android $(if $(filter Darwin,$(shell uname -s)),ios) broker
broker:
	cargo build --release -p elide-tern-broker
	mkdir -p dist
	cp target/release/elide-tern-broker dist/.elide-tern-broker.new
	mv dist/.elide-tern-broker.new dist/elide-tern-broker
	cp target/release/elide-tern-worker dist/.elide-tern-worker.new
	mv dist/.elide-tern-worker.new dist/elide-tern-worker
node_modules/.installed: package.json bun.lock
	bun install --frozen-lockfile --ignore-scripts
	touch $@
android ios: node_modules/.installed
	bun scripts/build-mobile.ts $@
ifeq ($(shell uname -s),Darwin)
ios: ios-screen
endif
.PHONY: ios-screen
ios-screen:
	bun scripts/build-ios.ts
test-android-unit: node_modules/.installed
	bun test tests/android-elide.test.ts tests/android-sdk.test.ts tests/android-pair.test.ts tests/android-frames.test.ts tests/android-mirror.test.ts
test-android: android broker
	python3 tests/android.py --image "$(ANDROID_IMAGE)" $(if $(ANDROID_SDK),--sdk "$(ANDROID_SDK)")
test-ios-unit: node_modules/.installed
	bun test tests/ios-simctl.test.ts tests/ios-simulator.test.ts tests/ios-chrome.test.ts tests/ios-devicectl.test.ts
test-ios: ios
	python3 -u tests/ios.py
.PHONY: test-android-run
test-android-run: android broker
	python3 -u tests/android_run.py --runtime "$(RUNTIME)" --project "$(ANDROID_PROJECT)"
.PHONY: test-ios-run
test-ios-run: ios
	python3 -u tests/ios_run.py --runtime "$(RUNTIME)" --project "$(IOS_PROJECT)"
.PHONY: test-android-pair
test-android-pair: android
	python3 -u tests/android_pair.py $(if $(HEADLESS),--headless)
.PHONY: previewing
previewing:
	$(MAKE) -C "$(ELIDE_SOURCE)" build-compose-preview
	mkdir -p dist
	cp "$(ELIDE_SOURCE)/target/debug/examples/compose_preview" dist/.elide-tern-compose.new
	mv dist/.elide-tern-compose.new dist/elide-tern-compose
.PHONY: test-compose
test-compose: previewing
	python3 -u tests/compose.py --runtime "$(RUNTIME)" --project "$(COMPOSE_PROJECT)" --file "$(COMPOSE_FILE)"
test: test-unit
test-plain:
	$(LUA) tests/links.lua
	$(LUA) tests/source.lua
	$(LUA) tests/diagnostics.lua
	$(LUA) tests/shell.lua
	$(LUA) tests/broker.lua
	$(LUA) tests/apps.lua
	$(LUA) tests/devices.lua
	$(LUA) tests/config.lua
	$(LUA) tests/hover.lua
	$(LUA) tests/hovering.lua
	$(MAKE) test-android-unit
	$(MAKE) test-ios-unit
	python3 tests/install.py
test-unit: broker test-plain
	cargo test --workspace
	python3 tests/broker.py
fmt:
	cargo fmt -p elide-tern-broker
	stylua plugin/host.luau plugin/window.luau plugin/lib
check-elide:
	@git -C "$(ELIDE_SOURCE)" merge-base --is-ancestor "$(ELIDE_REVISION)" HEAD 2>/dev/null || { \
	  echo "../elide does not contain the pinned runtime revision $(ELIDE_REVISION) (.elide-revision); fetch and check out elide-dev/runtime at or after it" >&2; exit 1; }
check: check-elide
	cargo fmt -p elide-tern-broker --check
	cargo clippy -p elide-tern-broker --all-targets -- -D warnings
	stylua --check plugin/host.luau plugin/window.luau plugin/lib
types:
	tern plugin types plugin
smoke: build
	python3 tests/broker.py --sdk "$(SDK)"
repl:
	$(MAKE) -C "$(ELIDE_SOURCE)" build-repl-surface
	mkdir -p dist
	cp "$(ELIDE_SOURCE)/target/debug/examples/embedded_surface" dist/.elide-tern-repl.new
	mv dist/.elide-tern-repl.new dist/elide-tern-repl

link: build
	tern plugin link "$(CURDIR)/plugin"


test-surface: build $(if $(RUNTIME),,repl)
	python3 tests/surface.py --sdk "$(SDK)" $(if $(RUNTIME),--runtime "$(RUNTIME)")

.PHONY: serve test-serve
serve:
	$(MAKE) -C "$(ELIDE_SOURCE)" build-serve-surface
	mkdir -p dist
	cp "$(ELIDE_SOURCE)/target/debug/examples/serve_surface" dist/.elide-tern-serve.new
	mv dist/.elide-tern-serve.new dist/elide-tern-serve

test-serve: serve
	python3 tests/serve.py $(if $(RUNTIME),--runtime "$(RUNTIME)")

.PHONY: test-telemetry
test-telemetry: serve
	python3 tests/telemetry.py --runtime "$(RUNTIME)"

.PHONY: testing test-testing
testing:
	$(MAKE) -C "$(ELIDE_SOURCE)" build-test-surface
	mkdir -p dist
	cp "$(ELIDE_SOURCE)/target/debug/examples/test_surface" dist/.elide-tern-test.new
	mv dist/.elide-tern-test.new dist/elide-tern-test

test-testing: testing
	python3 tests/testing.py --runtime "$(RUNTIME)"

.PHONY: test-status
test-status: broker
	python3 -u tests/status.py --runtime "$(RUNTIME)"

.PHONY: test-project
test-project: build
	python3 -u tests/project.py $(if $(SDK),--sdk "$(SDK)") $(if $(RUNTIME),--runtime "$(RUNTIME)") $(if $(PROJECT),--project "$(PROJECT)")

.PHONY: project test-sessions
project:
	$(MAKE) -C "$(ELIDE_SOURCE)" build-project-surface
	mkdir -p dist
	cp "$(ELIDE_SOURCE)/target/debug/examples/project_surface" dist/.elide-tern-project.new
	mv dist/.elide-tern-project.new dist/elide-tern-project

test-sessions: build project
	python3 tests/sessions.py $(if $(RUNTIME),--runtime "$(RUNTIME)")

.PHONY: test-coverage
test-coverage: build project
	python3 -u tests/coverage.py $(if $(RUNTIME),--runtime "$(RUNTIME)")

.PHONY: debugging test-debug
debugging:
	$(MAKE) -C "$(ELIDE_SOURCE)" build-debug-surface
	mkdir -p dist
	cp "$(ELIDE_SOURCE)/target/debug/examples/debug_surface" dist/.elide-tern-debug.new
	mv dist/.elide-tern-debug.new dist/elide-tern-debug

test-debug: build
	python3 -u tests/debug.py $(if $(RUNTIME),--runtime "$(RUNTIME)")

.PHONY: building test-building
building:
	$(MAKE) -C "$(ELIDE_SOURCE)" build-build-surface
	mkdir -p dist
	cp "$(ELIDE_SOURCE)/target/debug/examples/build_surface" dist/.elide-tern-build.new
	mv dist/.elide-tern-build.new dist/elide-tern-build

test-building: building
	python3 -u tests/build.py --runtime "$(RUNTIME)"

.PHONY: running test-running
running:
	$(MAKE) -C "$(ELIDE_SOURCE)" build-run-surface
	mkdir -p dist
	cp "$(ELIDE_SOURCE)/target/debug/examples/run_surface" dist/.elide-tern-run.new
	mv dist/.elide-tern-run.new dist/elide-tern-run

test-running: running
	python3 -u tests/run.py --runtime "$(RUNTIME)"

.PHONY: installing test-installing
installing:
	$(MAKE) -C "$(ELIDE_SOURCE)" build-install-surface
	mkdir -p dist
	cp "$(ELIDE_SOURCE)/target/debug/examples/install_surface" dist/.elide-tern-install.new
	mv dist/.elide-tern-install.new dist/elide-tern-install

test-installing: installing
	python3 -u tests/install_surface.py --runtime "$(RUNTIME)"

.PHONY: project-info test-project-info
project-info:
	$(MAKE) -C "$(ELIDE_SOURCE)" build-project-info-surface
	mkdir -p dist
	cp "$(ELIDE_SOURCE)/target/debug/examples/project_info_surface" dist/.elide-tern-project-info.new
	mv dist/.elide-tern-project-info.new dist/elide-tern-project-info

test-project-info: project-info
	python3 -u tests/project_info.py --runtime "$(RUNTIME)"

.PHONY: toolchaining test-toolchaining
toolchaining:
	$(MAKE) -C "$(ELIDE_SOURCE)" build-toolchain-surface
	mkdir -p dist
	cp "$(ELIDE_SOURCE)/target/debug/examples/toolchain_surface" dist/.elide-tern-toolchain.new
	mv dist/.elide-tern-toolchain.new dist/elide-tern-toolchain

test-toolchaining: toolchaining
	python3 -u tests/toolchain_surface.py --runtime "$(RUNTIME)"

.PHONY: help test-help
help:
	cd "$(ELIDE_SOURCE)" && PATH=/usr/bin:$$PATH cargo build -p cli --example help_surface
	mkdir -p dist
	cp "$(ELIDE_SOURCE)/target/debug/examples/help_surface" dist/.elide-tern-help.new
	mv dist/.elide-tern-help.new dist/elide-tern-help

test-help: help
	python3 tests/help.py --runtime "$(RUNTIME)"

.PHONY: test-workspace
test-workspace: build
	python3 -u tests/workspace.py $(if $(HEADLESS),--headless)

.PHONY: test-run-apps
test-run-apps: broker
	python3 -u tests/run_apps.py

.PHONY: test-device-tabs
test-device-tabs: broker
	python3 -u tests/device_tabs.py

.PHONY: test-device-widget
test-device-widget: broker
	python3 -u tests/device_widget.py

.PHONY: test-install
test-install:
	python3 tests/install.py
