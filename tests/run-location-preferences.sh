#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
build_dir=$(mktemp -d)
trap 'rm -rf "$build_dir"' EXIT
swiftc -swift-version 5 RemoteCloud/RemoteCloud/LocationPreferences.swift tests/LocationPreferencesTests.swift -o "$build_dir/location-preferences-tests"
"$build_dir/location-preferences-tests"
