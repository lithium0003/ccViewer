#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
build_dir=$(mktemp -d)
trap 'rm -rf "$build_dir"' EXIT
swiftc -swift-version 5 RemoteCloud/RemoteCloud/LocationNameValidation.swift tests/LocationNameValidationTests.swift -o "$build_dir/location-name-validation-tests"
"$build_dir/location-name-validation-tests"
