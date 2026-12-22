REPO_ROOT := $(patsubst %/,%,$(dir $(abspath $(lastword $(MAKEFILE_LIST)))))

SIM_WORKSPACE ?= /tmp/CryptCloudViewer-issue-1-simulator
SIM_DERIVED_DATA ?= /tmp/CryptCloudViewer-issue-1-simulator-build
SIM_DEVICE ?= booted
SIM_APP = $(SIM_DERIVED_DATA)/Build/Products/Debug-iphonesimulator/CryptCloudViewer.app

SYNC_DIRS := CryptCloudViewer RemoteCloud ffconverter ffplayer CryptCloudViewer.xcworkspace

.PHONY: build-simulator
build-simulator:
	@if [ "$(realpath $(SIM_WORKSPACE))" = "$(realpath $(REPO_ROOT))" ]; then \
		echo "error: SIM_WORKSPACE must not equal the repository root ($(REPO_ROOT)). Syncing onto the repo would overwrite the device build state." >&2; \
		exit 1; \
	fi
	@if [ ! -d "$(SIM_WORKSPACE)/CryptCloudViewer.xcworkspace" ]; then \
		echo "error: prepared simulator workspace not found at $(SIM_WORKSPACE). Rebuild the simulator-compatible native libraries first (see docs/verification/issue-1/README.md)." >&2; \
		exit 1; \
	fi
	rsync -a --exclude=ffmpeg.a $(addprefix $(REPO_ROOT)/,$(SYNC_DIRS)) "$(SIM_WORKSPACE)/"
	xcodebuild \
		-workspace "$(SIM_WORKSPACE)/CryptCloudViewer.xcworkspace" \
		-scheme CryptCloudViewer \
		-configuration Debug \
		-sdk iphonesimulator \
		-destination 'generic/platform=iOS Simulator' \
		-derivedDataPath "$(SIM_DERIVED_DATA)" \
		ARCHS="$(shell uname -m)" \
		CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY=- CODE_SIGNING_REQUIRED=NO \
		build

.PHONY: deploy-simulator
deploy-simulator:
	@if [ ! -d "$(SIM_APP)" ]; then \
		echo "error: built simulator app not found at $(SIM_APP). Run 'make build-simulator' first." >&2; \
		exit 1; \
	fi
	xcrun simctl install "$(SIM_DEVICE)" "$(SIM_APP)"
	xcrun simctl launch --terminate-running-process "$(SIM_DEVICE)" info.lithium03.ccViewer
