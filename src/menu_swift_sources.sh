# Shared Swift source list for LimitArc menu app and UI test harness
# (excludes src/MenuBar.swift, which supplies the main entry point / test splice).
WIDGET_SHARED_SOURCES=(
    "$ROOT/src/QuotaColorScale.swift"
    "$ROOT/src/Widget/WidgetSnapshot.swift"
    "$ROOT/src/Widget/DesktopCardSnapshot.swift"
    "$ROOT/src/Widget/DesktopOrbSelection.swift"
    "$ROOT/src/Widget/BrandIcon.swift"
    "$ROOT/src/Widget/ConcentricSemiGauge.swift"
    "$ROOT/src/Widget/DesktopQuotaCard.swift"
)

MENU_SWIFT_SOURCES=(
    "$ROOT/src/MenuModels.swift"
    "$ROOT/src/QuotaPace.swift"
    "$ROOT/src/NotificationManager.swift"
    "$ROOT/src/SmartSwitchAdvisor.swift"
    "$ROOT/src/BackendDaemon.swift"
    "$ROOT/src/ProviderStatusMonitor.swift"
    "$ROOT/src/LoginBridge.swift"
    "$ROOT/src/MenuApp+Accounts.swift"
    "$ROOT/src/MenuApp+Wake.swift"
    "$ROOT/src/PanelComponents.swift"
    "$ROOT/src/EmeraldHistory.swift"
    "$ROOT/src/APIHealthMonitor.swift"
    "$ROOT/src/APIHealthView.swift"
    "$ROOT/src/EmeraldStatisticsWindow.swift"
    "$ROOT/src/AccountManagerWindow.swift"
    "$ROOT/src/GoogleAntigravityQuotaProvider.swift"
    "$ROOT/src/AntigravityAccountStore.swift"
    "$ROOT/src/AntigravityQuotaPresentation.swift"
    "${WIDGET_SHARED_SOURCES[@]}"
    "$ROOT/src/Widget/DesktopCardAppIntegration.swift"
    "$ROOT/src/Widget/DesktopCardController.swift"
    "$ROOT/src/Widget/DesktopQuotaOrb.swift"
    "$ROOT/src/Widget/DesktopWidgetPanel.swift"
    "$ROOT"/src/Popover/*.swift
)

compile_limitarc_widget() {
    local jobs
    jobs="$(sysctl -n hw.ncpu 2>/dev/null || echo 4)"
    xcrun swiftc -O -j "$jobs" -parse-as-library -application-extension -target "$(uname -m)-apple-macosx14.0" \
        -module-cache-path "$ROOT/work/swift-cache" -framework WidgetKit -framework SwiftUI -framework AppKit \
        "${WIDGET_SHARED_SOURCES[@]}" "$ROOT/src/Widget/LimitArcWidget.swift" -o "$1"
}
