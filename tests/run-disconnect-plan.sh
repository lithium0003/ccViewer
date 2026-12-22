#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
build_dir=$(mktemp -d)
trap 'rm -rf "$build_dir"' EXIT
swiftc -swift-version 5 RemoteCloud/RemoteCloud/DisconnectPlan.swift RemoteCloud/RemoteCloud/LocationPreferences.swift tests/DisconnectPlanTests.swift -o "$build_dir/disconnect-plan-tests"
"$build_dir/disconnect-plan-tests"
