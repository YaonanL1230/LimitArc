#!/bin/bash
set -eu
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BUILD="$ROOT/work/antigravity-quota-tests"
mkdir -p "$BUILD" "$ROOT/work/swift-cache"
xcrun swiftc -swift-version 6 -module-cache-path "$ROOT/work/swift-cache" \
    "$ROOT/src/GoogleAntigravityQuotaProvider.swift" \
    "$ROOT/tests/antigravity_quota_checks.swift" -o "$BUILD/check-antigravity-quota" &
PID1=$!
xcrun swiftc -swift-version 6 -module-cache-path "$ROOT/work/swift-cache" -D ANTIGRAVITY_WAKE_TESTING \
    "$ROOT/src/GoogleAntigravityQuotaProvider.swift" "$ROOT/src/AntigravityAccountStore.swift" "$ROOT/src/AntigravityWake.swift" \
    "$ROOT/tests/antigravity_wake_checks.swift" -o "$BUILD/check-antigravity-wake" &
PID2=$!
xcrun swiftc -swift-version 6 -module-cache-path "$ROOT/work/swift-cache" \
    "$ROOT/src/GoogleAntigravityQuotaProvider.swift" \
    "$ROOT/src/AntigravityAccountStore.swift" \
    "$ROOT/tests/antigravity_account_checks.swift" -o "$BUILD/check-antigravity-accounts" &
PID3=$!
wait "$PID1"
wait "$PID2"
wait "$PID3"
"$BUILD/check-antigravity-quota" &
RUN1=$!
"$BUILD/check-antigravity-wake" &
RUN2=$!
"$BUILD/check-antigravity-accounts" &
RUN3=$!
wait "$RUN1"
wait "$RUN2"
wait "$RUN3"
