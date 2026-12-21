#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
build_dir=$(mktemp -d)
trap 'rm -rf "$build_dir"' EXIT
swiftc -swift-version 5 CryptCloudViewer/CryptCloudViewer/ItemKind.swift tests/ItemKindTests.swift -o "$build_dir/item-kind-tests"
"$build_dir/item-kind-tests"
