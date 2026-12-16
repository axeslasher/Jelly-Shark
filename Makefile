# Jelly Shark — build & test entry points.
#
# The app ships to tvOS + visionOS only. Tests run in two venues and `make test`
# runs BOTH so no suite is silently skipped:
#   - simulator (via the "Jelly Shark" scheme): the app tests plus DesignSystemTests,
#     FeaturesTests and AetherEnginePlaybackTests. Those packages use
#     tvOS/visionOS-only SwiftUI APIs, or binaries with no Mac slice, and do not
#     compile for the Mac host, so they run on the simulator.
#   - host (`swift test`): JellyfinKit. It is pure logic, and its Keychain/Session
#     tests need a real keychain, which a host-less simulator test bundle lacks.
#
# Verification tiers — pick the cheapest one that can fail on your change.
# Timings below are warm (populated DerivedData), measured 2026-07-25 on an
# M-series Mac. Cold, anything in the simulator venue costs minutes rather than
# seconds, because it links the whole app and boots a tvOS runtime; that cold
# cost is what makes the tiering worth honouring mid-iteration.
#   1. `make test-host`  (~5s warm)  — JellyfinKit only, no simulator. The
#      inner-loop tier: run it after every edit to API/session/model logic.
#   2. `make test-only ONLY=<target>`  (~23s warm) — one simulator suite, e.g.
#      `make test-only ONLY=DesignSystemTests`. Run before committing a change
#      that touches DesignSystem or Features.
#   3. `make test`  (~43s warm) — both venues, everything. This is CI's job on
#      every PR (.github/workflows/tests.yml); locally it is a pre-merge check,
#      not an iteration step.

SCHEME   = Jelly Shark

# Two kinds of destination, because they answer different questions.
#
# Running tests needs a real booted device, so SIM_DEST names one. Building does
# not — nothing is executed — so the build targets use generic destinations,
# which resolve against the installed SDK rather than the machine's device list.
#
# That distinction is load-bearing on CI: the visionOS build failed on 2026-07-31
# with "Unable to find a device matching the provided destination specifier"
# because the runner image had no simulator named "Apple Vision Pro" that day.
# The same commit had built fine on the PR branch minutes earlier. A build target
# pinned to a device name fails on runner-image drift for no benefit.
#
# SIM_DEST is looked up, not named, for the same reason: on 2026-11-10 the
# xcode-27 runner moved to Xcode 27.1, and "Apple TV 4K (3rd generation)" stopped
# running there while it was still the only model installed locally. The lookup
# takes the newest installed tvOS runtime's Apple TV 4K simulator (skipping the
# 1080p variant). Override it with `make test-sim SIM_DEST=...`.
SIM_ID ?= $(shell xcrun simctl list devices available | awk ' \
	/^-- tvOS / { tv = 1; next } /^--/ { tv = 0 } \
	tv && /Apple TV 4K/ && !/1080p/ && match($$0, /\([0-9A-F-]{36}\)/) \
		{ id = substr($$0, RSTART + 1, RLENGTH - 2) } \
	END { print id }')
SIM_DEST   ?= platform=tvOS Simulator,id=$(SIM_ID)
BUILD_DEST  = generic/platform=tvOS Simulator
VISION_DEST = generic/platform=visionOS Simulator

# Formatting is pinned to an exact SwiftFormat version so local runs, the
# pre-commit hook, and CI all agree on the output. Bump here and in
# .github/workflows/swiftformat.yml together.
SWIFTFORMAT_VERSION = 0.62.1

# Simulator test runs go through scripts/xcodebuild-test.sh, which stops
# xcodebuild if it stalls (#339). Diagnostics collection is off because after a
# failing test it waited out its own 600s timeout in 5 of 6 runs, with parallel
# testing on or off, so a red run looked like a hung one. The failure itself is
# still in the log and the result bundle.
SIM_TEST = scripts/xcodebuild-test.sh -collect-test-diagnostics never

.PHONY: test test-sim test-host test-only build build-visionos clean \
	format lint check-swiftformat install-hooks fonts check-sim-dest

# Full suite across both venues.
test: test-sim test-host

# Fail with a readable message, not xcodebuild's device list, when the lookup
# above finds no Apple TV 4K simulator.
check-sim-dest:
	@case "$(SIM_DEST)" in *id=) \
		echo "No available Apple TV 4K tvOS simulator. Create one in Xcode, or pass SIM_DEST=..." >&2; exit 1;; \
	esac

# App + DesignSystemTests + FeaturesTests + AetherEnginePlaybackTests on the tvOS simulator.
test-sim: check-sim-dest
	$(SIM_TEST) -scheme "$(SCHEME)" -destination "$(SIM_DEST)"

# JellyfinKit on the Mac host.
test-host:
	cd Packages/JellyfinKit && swift test

# One simulator suite, e.g. `make test-only ONLY=DesignSystemTests`. Targets are
# quoted because the UI suite's name contains a space ("Jelly SharkUITests").
test-only: check-sim-dest
	@[ -n "$(ONLY)" ] || \
		{ echo "usage: make test-only ONLY=<test target>   (DesignSystemTests | FeaturesTests | AetherEnginePlaybackTests | 'Jelly SharkUITests')"; exit 1; }
	$(SIM_TEST) -scheme "$(SCHEME)" -destination "$(SIM_DEST)" -only-testing:"$(ONLY)"

# Build the app for the two shipping platforms. Generic destinations — see the
# note above SIM_DEST for why these deliberately don't name a device.
build:
	xcodebuild -scheme "$(SCHEME)" -destination "$(BUILD_DEST)" build

build-visionos:
	xcodebuild -scheme "$(SCHEME)" -destination "$(VISION_DEST)" build

clean:
	xcodebuild clean -scheme "$(SCHEME)"

# Format all Swift sources in place (config in .swiftformat).
format: check-swiftformat
	swiftformat .

# Check formatting without modifying files — what CI and the pre-commit hook run.
lint: check-swiftformat
	swiftformat --lint .

# Fail fast if swiftformat is missing or not the pinned version.
check-swiftformat:
	@command -v swiftformat >/dev/null 2>&1 || \
		{ echo "swiftformat not installed — run: brew install swiftformat"; exit 1; }
	@[ "$$(swiftformat --version)" = "$(SWIFTFORMAT_VERSION)" ] || \
		{ echo "swiftformat $$(swiftformat --version) installed, but $(SWIFTFORMAT_VERSION) is required"; exit 1; }

# Point git at the repo's versioned hooks (one-time, opt-in).
install-hooks:
	git config core.hooksPath .githooks
	@echo "Pre-commit format check enabled (core.hooksPath -> .githooks)."

# Download the theme typefaces (git-ignored; see Resources/Fonts/FONTS.md).
# FORCE=1 re-downloads files that are already present.
fonts:
	./scripts/fetch-fonts.sh
