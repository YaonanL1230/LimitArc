#!/bin/bash
set -eu
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BUILD="$ROOT/work/api-health-tests"
mkdir -p "$BUILD"
xcrun swiftc "$ROOT/src/EmeraldHistory.swift" "$ROOT/src/APIHealthMonitor.swift" "$ROOT/tests/emerald_history_checks.swift" "$ROOT/tests/api_health_checks.swift" -o "$BUILD/check-api-health"
"$BUILD/check-api-health"
