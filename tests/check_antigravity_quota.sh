#!/bin/bash
set -eu
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BUILD="$ROOT/work/antigravity-quota-tests"
mkdir -p "$BUILD"
xcrun swiftc -swift-version 6 "$ROOT/src/GoogleAntigravityQuotaProvider.swift" \
    "$ROOT/tests/antigravity_quota_checks.swift" -o "$BUILD/check-antigravity-quota"
"$BUILD/check-antigravity-quota"
xcrun swiftc -swift-version 6 -D ANTIGRAVITY_WAKE_TESTING \
    "$ROOT/src/GoogleAntigravityQuotaProvider.swift" "$ROOT/src/AntigravityWake.swift" \
    "$ROOT/tests/antigravity_wake_checks.swift" -o "$BUILD/check-antigravity-wake"
"$BUILD/check-antigravity-wake"
xcrun swiftc -swift-version 6 "$ROOT/src/GoogleAntigravityQuotaProvider.swift" \
    "$ROOT/src/AntigravityAccountStore.swift" \
    "$ROOT/tests/antigravity_account_checks.swift" -o "$BUILD/check-antigravity-accounts"
"$BUILD/check-antigravity-accounts"
