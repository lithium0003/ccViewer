#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
build_dir=$(mktemp -d)
trap 'rm -rf "$build_dir"' EXIT
swiftc -swift-version 5 RemoteCloud/RemoteCloud/EncryptedFolderConfig.swift RemoteCloud/RemoteCloud/LocationNameValidation.swift RemoteCloud/RemoteCloud/LocationPreferences.swift RemoteCloud/RemoteCloud/DisconnectPlan.swift tests/EncryptedFolderSetupTests.swift -o "$build_dir/encrypted-folder-setup-tests"
"$build_dir/encrypted-folder-setup-tests"
