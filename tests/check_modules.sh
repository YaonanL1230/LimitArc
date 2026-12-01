#!/bin/bash
set -eu
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BUILD="$ROOT/work/module-tests"
mkdir -p "$BUILD" "$ROOT/work/swift-cache"

xcrun swiftc -swift-version 6 -module-cache-path "$ROOT/work/swift-cache" \
    "$ROOT/src/QuotaPace.swift" "$ROOT/tests/quota_pace_checks.swift" \
    -o "$BUILD/check-quota-pace"
"$BUILD/check-quota-pace"

xcrun swiftc -swift-version 6 -module-cache-path "$ROOT/work/swift-cache" \
    "$ROOT/src/NotificationManager.swift" "$ROOT/tests/notification_checks.swift" \
    -o "$BUILD/check-notifications"
"$BUILD/check-notifications"

xcrun swiftc -swift-version 6 -module-cache-path "$ROOT/work/swift-cache" \
    "$ROOT/src/SmartSwitchAdvisor.swift" "$ROOT/tests/smart_switch_checks.swift" \
    -o "$BUILD/check-smart-switch"
"$BUILD/check-smart-switch"

xcrun swiftc -module-cache-path "$ROOT/work/swift-cache" \
    "$ROOT/src/BackendDaemon.swift" "$ROOT/tests/backend_daemon_checks.swift" \
    -o "$BUILD/check-backend-daemon"
"$BUILD/check-backend-daemon"

xcrun swiftc -module-cache-path "$ROOT/work/swift-cache" \
    "$ROOT/src/ProviderStatusMonitor.swift" "$ROOT/tests/provider_status_checks.swift" \
    -o "$BUILD/check-provider-status"
"$BUILD/check-provider-status"

xcrun swiftc -swift-version 6 -module-cache-path "$ROOT/work/swift-cache" \
    "$ROOT/src/QuotaColorScale.swift" "$ROOT/tests/widget_snapshot_checks.swift" \
    "$ROOT/src/Widget/WidgetSnapshot.swift" "$ROOT/src/Widget/DesktopCardSnapshot.swift" \
    "$ROOT/src/Widget/DesktopOrbSelection.swift" \
    "$ROOT/tests/desktop_card_checks.swift" \
    -o "$BUILD/check-desktop-card"
"$BUILD/check-desktop-card"
