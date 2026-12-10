#!/bin/bash
set -eu
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BUILD="$ROOT/work/module-tests"
mkdir -p "$BUILD" "$ROOT/work/swift-cache"

xcrun swiftc -swift-version 6 -module-cache-path "$ROOT/work/swift-cache" \
    "$ROOT/src/QuotaPace.swift" "$ROOT/tests/quota_pace_checks.swift" \
    -o "$BUILD/check-quota-pace" &
PID1=$!

xcrun swiftc -swift-version 6 -module-cache-path "$ROOT/work/swift-cache" \
    "$ROOT/src/NotificationManager.swift" "$ROOT/tests/notification_checks.swift" \
    -o "$BUILD/check-notifications" &
PID2=$!

xcrun swiftc -swift-version 6 -module-cache-path "$ROOT/work/swift-cache" \
    "$ROOT/src/SmartSwitchAdvisor.swift" "$ROOT/tests/smart_switch_checks.swift" \
    -o "$BUILD/check-smart-switch" &
PID3=$!

xcrun swiftc -module-cache-path "$ROOT/work/swift-cache" \
    "$ROOT/src/BackendDaemon.swift" "$ROOT/tests/backend_daemon_checks.swift" \
    -o "$BUILD/check-backend-daemon" &
PID4=$!

xcrun swiftc -module-cache-path "$ROOT/work/swift-cache" \
    "$ROOT/src/ProviderStatusMonitor.swift" "$ROOT/tests/provider_status_checks.swift" \
    -o "$BUILD/check-provider-status" &
PID5=$!

xcrun swiftc -swift-version 6 -module-cache-path "$ROOT/work/swift-cache" \
    "$ROOT/src/QuotaColorScale.swift" "$ROOT/tests/widget_snapshot_checks.swift" \
    "$ROOT/src/Widget/WidgetSnapshot.swift" "$ROOT/src/Widget/DesktopCardSnapshot.swift" \
    "$ROOT/src/Widget/DesktopOrbSelection.swift" \
    "$ROOT/tests/desktop_card_checks.swift" \
    -o "$BUILD/check-desktop-card" &
PID6=$!

wait "$PID1"
wait "$PID2"
wait "$PID3"
wait "$PID4"
wait "$PID5"
wait "$PID6"

"$BUILD/check-quota-pace"
"$BUILD/check-notifications"
"$BUILD/check-smart-switch"
"$BUILD/check-backend-daemon"
"$BUILD/check-provider-status"
"$BUILD/check-desktop-card"
