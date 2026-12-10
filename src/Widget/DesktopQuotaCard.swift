import AppKit
import SwiftUI

struct DesktopQuotaCard: View {
    @Environment(\.colorScheme) private var colorScheme

    static let cornerRadius: CGFloat = 28

    let isMedium: Bool
    let snapshot: DesktopCardSnapshot
    let page: DesktopCardPage
    let pageIndex: Int
    let pageCount: Int
    let open: (DesktopCardTab) -> Void
    let switchAccount: (DesktopCardTab, String) -> Void
    let openStatistics: () -> Void
    let openAccountManager: () -> Void
    let changePage: (Int) -> Void
    let antigravityPool: DesktopAntigravityPool
    let antigravityEmail: String?
    var showAccounts: ((DesktopCardTab) -> Void)? = nil

    init(isMedium: Bool, snapshot: DesktopCardSnapshot, page: DesktopCardPage, pageIndex: Int, pageCount: Int,
         open: @escaping (DesktopCardTab) -> Void, switchAccount: @escaping (DesktopCardTab, String) -> Void,
         openStatistics: @escaping () -> Void, openAccountManager: @escaping () -> Void,
         changePage: @escaping (Int) -> Void, antigravityPool: DesktopAntigravityPool,
         antigravityEmail: String? = nil, showAccounts: ((DesktopCardTab) -> Void)? = nil) {
        self.isMedium = isMedium
        self.snapshot = snapshot
        self.page = page
        self.pageIndex = pageIndex
        self.pageCount = pageCount
        self.open = open
        self.switchAccount = switchAccount
        self.openStatistics = openStatistics
        self.openAccountManager = openAccountManager
        self.changePage = changePage
        self.antigravityPool = antigravityPool
        self.antigravityEmail = antigravityEmail
        self.showAccounts = showAccounts
    }

    init(isMedium: Bool, snapshot: DesktopCardSnapshot, open: ((DesktopCardTab) -> Void)? = nil) {
        let pages = isMedium ? DesktopCardLayout.mediumPages(for: snapshot, windowWidth: 480)
            : [DesktopCardLayout.smallPage(for: snapshot)]
        self.init(
            isMedium: isMedium,
            snapshot: snapshot,
            page: pages.first ?? DesktopCardPage(),
            pageIndex: 0,
            pageCount: pages.count,
            open: open ?? { _ in },
            switchAccount: { _, _ in },
            openStatistics: {},
            openAccountManager: {},
            changePage: { _ in },
            antigravityPool: .gemini,
            showAccounts: nil
        )
    }

    private var usesSharedFooter: Bool { page.usesSharedFooter || snapshot.monitoredRoute == nil }

    var body: some View {
        let dark = colorScheme == .dark
        let outline = RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous)
        let highlight = Color.white.opacity(dark ? 0.18 : 0.55)
        Group {
            if isMedium { medium }
            else { small }
        }
        .buttonStyle(.plain)
        .padding(.horizontal, isMedium ? DesktopCardLayout.mediumInsets / 2 : 16)
        .padding(.vertical, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(.easeInOut(duration: 0.16), value: snapshot.monitoredRoute != nil)
        .background(dark ? Color.black.opacity(0.18) : Color.white.opacity(0.32), in: outline)
        .overlay {
            outline.strokeBorder(
                LinearGradient(colors: [highlight, highlight.opacity(0.15)], startPoint: .top, endPoint: .bottom),
                lineWidth: 0.5
            )
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }

    private var small: some View {
        VStack(spacing: 0) {
            header("LimitArc", legend: "外5h·内周")
            Spacer(minLength: 12)
            if page.isEmpty {
                addAccounts
            } else {
                HStack(spacing: 8) {
                    if let codex = page.codex.first {
                        action({ showAccounts?(.codex) ?? open(.overview) }, identifier: "desktop-card-small-codex") {
                            gauge(name: codex.name, icon: codex.providerIcon, fallback: .openAI,
                                  current: codex.isCurrent, quota: codex.cardQuota)
                        }
                    }
                    if let agy = page.antigravity.first {
                        action({ open(.antigravity) }, identifier: "desktop-card-small-antigravity",
                               toolTip: antigravityEmail) {
                            gauge(name: agy.name, icon: agy.providerIcon, fallback: .antigravity,
                                  current: agy.isCurrent, quota: agy.reading(for: antigravityPool).quota)
                        }
                        .accessibilityHint(antigravityEmail ?? "")
                    }
                }
            }
            Spacer(minLength: 12)
            VStack(alignment: .leading, spacing: 5) {
                if let route = snapshot.monitoredRoute { monitorLine(route).transition(.opacity) }
                wakeLine
            }
        }
    }

    private var medium: some View {
        VStack(spacing: 14) {
            header("LimitArc 概览", legend: "外 5h · 内 周")
            VStack(spacing: 5) {
                if page.isEmpty {
                    addAccounts.frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if page.hasBothServices {
                    GeometryReader { geometry in
                        let width = DesktopCardLayout.codexColumnWidth(for: page, contentWidth: geometry.size.width)
                        HStack(spacing: DesktopCardLayout.columnGap) {
                            codexColumn.frame(width: width)
                            Rectangle()
                                .fill(Color.primary.opacity(0.10))
                                .frame(width: DesktopCardLayout.dividerWidth)
                                .accessibilityHidden(true)
                            antigravityColumn
                        }
                    }
                } else if !page.codex.isEmpty {
                    codexColumn
                } else {
                    antigravityColumn
                }

                if usesSharedFooter {
                    HStack(spacing: 15) {
                        if let route = snapshot.monitoredRoute {
                            monitorLine(route).transition(.opacity)
                            Spacer(minLength: 10)
                            wakeLine.frame(maxWidth: 155)
                        } else {
                            wakeLine
                        }
                    }
                    .frame(height: 18)
                }
            }
        }
    }

    private var addAccounts: some View {
        action(openAccountManager, identifier: "desktop-card-add-accounts") {
            Label("添加账号", systemImage: "plus.circle")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.blue)
        }
    }

    private var codexColumn: some View {
        column {
            action({ open(.codex) }) { serviceTitle("Codex", brand: .openAI) }
        } gauges: {
            ForEach(page.codex) { account in
                accountButton(.codex, id: account.id, name: account.name, icon: account.providerIcon,
                              fallback: .openAI, current: account.isCurrent, quota: account.cardQuota)
            }
        } footer: {
            if let route = snapshot.monitoredRoute { monitorLine(route) }
        }
    }

    private var antigravityColumn: some View {
        let activeName = snapshot.activeAntigravity?.name ?? snapshot.antigravityAccounts.first?.name
        let columnTitle = snapshot.hasMultipleAntigravityProfiles == true
            ? (activeName.map { "Antigravity · \($0)" } ?? "Antigravity")
            : "Antigravity"
        return column {
            action({ open(.antigravity) }) { serviceTitle(columnTitle, brand: .antigravity) }
        } gauges: {
            ForEach(page.antigravityPools) { pool in
                let help = [antigravityEmail, "Antigravity · \(pool.title)"].compactMap { $0 }.joined(separator: "\n")
                action({ open(.antigravity) }, identifier: "desktop-card-antigravity-\(pool.id)",
                       toolTip: help) {
                    gauge(name: pool.title, icon: pool.icon, fallback: .antigravity, current: false, quota: pool.quota)
                }
                .accessibilityHint(help)
            }
        } footer: {
            wakeLine
        }
    }

    private func column<Title: View, Gauges: View, Footer: View>(
        @ViewBuilder _ title: () -> Title,
        @ViewBuilder gauges: () -> Gauges,
        @ViewBuilder footer: () -> Footer
    ) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            title().frame(height: 17)
            Spacer(minLength: 9)
            HStack(spacing: DesktopCardLayout.gaugeSpacing, content: gauges)
                .frame(maxWidth: .infinity)
            Spacer(minLength: 12)
            if !usesSharedFooter { footer().frame(height: 18) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }

    private final class RenderCache: @unchecked Sendable {
        struct WidthKey: Hashable {
            let name: String
            let sizeBits: UInt64
        }

        private let lock = NSLock()
        private var fonts: [UInt64: NSFont] = [:]
        private var widths: [WidthKey: CGFloat] = [:]

        func width(of name: String, size: CGFloat) -> CGFloat {
            let sizeBits = Double(size).bitPattern
            let key = WidthKey(name: name, sizeBits: sizeBits)
            return lock.withLock {
                if let cached = widths[key] { return cached }
                let font = fonts[sizeBits] ?? {
                    let created = NSFont.systemFont(ofSize: size, weight: .semibold)
                    fonts[sizeBits] = created
                    return created
                }()
                let measured = (name as NSString).size(withAttributes: [.font: font]).width
                if widths.count >= 256 { widths.removeAll(keepingCapacity: true) }
                widths[key] = measured
                return measured
            }
        }
    }

    private static let renderCache = RenderCache()
    private static let appIcon: NSImage? = {
        guard let url = Bundle.main.url(forResource: "LimitArc", withExtension: "icns") else { return nil }
        return NSImage(contentsOf: url)
    }()

    private func header(_ title: String, legend: String) -> some View {
        HStack(spacing: 8) {
            action({ open(.overview) }) {
                HStack(spacing: 6) {
                    if let image = Self.appIcon {
                        Image(nsImage: image).resizable().scaledToFit()
                            .frame(width: 18, height: 18)
                            .clipShape(RoundedRectangle(cornerRadius: 5))
                            .accessibilityHidden(true)
                    }
                    Text(title).font(.system(size: 14, weight: .semibold))
                }
            }
            Spacer(minLength: 4)
            if pageCount > 1 { pager }
            Text(legend).font(.system(size: 11)).foregroundStyle(.secondary)
        }
        .frame(height: 22)
        .lineLimit(1)
    }

    private var pager: some View {
        HStack(spacing: 1) {
            pageArrow(-1, symbol: "chevron.left", title: "上一页")
            Text("\(pageIndex + 1)/\(pageCount)").monospacedDigit()
                .accessibilityLabel("第 \(pageIndex + 1) 页，共 \(pageCount) 页")
            pageArrow(1, symbol: "chevron.right", title: "下一页")
        }
        .font(.system(size: 10, weight: .medium))
        .foregroundStyle(.secondary)
    }

    private func pageArrow(_ offset: Int, symbol: String, title: String) -> some View {
        let target = pageIndex + offset
        let available = (0..<pageCount).contains(target)
        return action({ if available { changePage(target) } },
                      identifier: offset < 0 ? "desktop-card-previous-page" : "desktop-card-next-page") {
            Image(systemName: symbol).frame(width: 19, height: 22)
                .opacity(available ? 1 : 0.35)
        }
        .disabled(!available)
        .accessibilityLabel(title)
    }

    private func serviceTitle(_ title: String, brand: PopoverBrand) -> some View {
        HStack(spacing: 5) {
            PopoverBrandIcon(brand: brand, size: 14)
            Text(title).font(.system(size: 12, weight: .semibold)).lineLimit(1)
        }
    }

    private func accountButton(_ tab: DesktopCardTab, id: String, name: String, icon: String?,
                               fallback: PopoverBrand, current: Bool, quota: DesktopCardQuota) -> some View {
        action({
            if current { open(tab) }
            else { switchAccount(tab, id) }
        }, identifier: "desktop-card-\(tab.rawValue)-\(id)") {
            gauge(name: name, icon: icon, fallback: fallback, current: current, quota: quota)
        }
        .help(current ? name : "切换到 \(name)")
    }

    private func gauge(name: String, icon: String?, fallback: PopoverBrand, current: Bool,
                       quota: DesktopCardQuota?) -> some View {
        let gaugeSize: ConcentricSemiGaugeSize = isMedium ? .medium : .small
        let labelWidth = gaugeSize.hollowDiameter - 6
        return ConcentricSemiGauge(quota: quota ?? DesktopCardQuota(fiveHour: nil, weekly: nil), size: gaugeSize) {
            let brand = icon.flatMap(PopoverBrand.init(rawValue:)) ?? fallback
            if current {
                let dot: CGFloat = 4.5
                let icon: CGFloat = 11
                let spacing: CGFloat = 3
                let nameRoom = labelWidth - dot - icon - 2 * spacing
                let inset = min(6, max(2, (nameRoom - nameWidth(name, size: 11 * 0.75)) / 2))
                HStack(spacing: spacing) {
                    Circle().fill(.blue).frame(width: dot, height: dot).accessibilityHidden(true)
                    PopoverBrandIcon(brand: brand, size: icon)
                    accountName(name, size: 11, width: nameRoom - 2 * inset)
                }
                .padding(.horizontal, inset)
                .padding(.vertical, 2.5)
                .background(Color.blue.opacity(0.15), in: Capsule())
                .accessibilityLabel("\(name)，当前账号")
            } else {
                HStack(spacing: 2) {
                    PopoverBrandIcon(brand: brand, size: 12)
                    accountName(name, size: 11.5, width: labelWidth - 14)
                }
            }
        }
    }

    private func accountName(_ name: String, size: CGFloat, width: CGFloat) -> some View {
        let fittedSize = size * max(0.75, min(1, width / max(1, nameWidth(name, size: size))))
        return Text(name)
            .font(.system(size: fittedSize, weight: .semibold))
            .lineLimit(1)
            .minimumScaleFactor(0.75)
    }

    private func nameWidth(_ name: String, size: CGFloat) -> CGFloat {
        Self.renderCache.width(of: name, size: size)
    }

    private func monitorLine(_ route: WidgetMonitoredRoute) -> some View {
        action(openStatistics, identifier: "desktop-card-monitor") {
            HStack(spacing: 4) {
                Image(systemName: "link").accessibilityHidden(true)
                Text(route.title)
                Circle()
                    .fill(route.connected.map { $0 ? Color.green : Color.red } ?? Color.secondary)
                    .frame(width: 5, height: 5)
                    .accessibilityHidden(true)
                Text(route.statusText).fixedSize()
                if isMedium, let checkedTime = route.checkedTimeText {
                    Text("· \(checkedTime)").monospacedDigit().fixedSize()
                }
            }
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .lineLimit(1)
        }
        .accessibilityHint("打开断连统计")
    }

    private var wakeLine: some View {
        HStack(spacing: 4) {
            Image(systemName: "clock").accessibilityHidden(true)
            Text(snapshot.wakeSummaryText)
            if isMedium || snapshot.monitoredRoute == nil { Spacer(minLength: 4) }
            else { Text("·") }
            Text(updatedTime).monospacedDigit()
        }
        .font(.system(size: 11))
        .foregroundStyle(.secondary)
        .lineLimit(1)
    }

    private var updatedTime: String {
        guard snapshot.updatedAt != .distantPast else { return "–" }
        return DesktopCardTimeFormat.clockString(snapshot.updatedAt)
    }

    private func action<Label: View>(_ perform: @escaping () -> Void, identifier: String? = nil, toolTip: String? = nil,
                                     @ViewBuilder label: () -> Label) -> some View {
        Button(action: perform) {
            label()
                .contentShape(Rectangle())
                .background(DesktopCardActionRegion(perform: perform, identifier: identifier, toolTip: toolTip))
        }
    }
}

private extension CodexWidgetAccount {
    var cardQuota: DesktopCardQuota {
        DesktopCardQuota(fiveHour: fiveHourPercent, weekly: weeklyPercent)
    }
}

// Stationary cards track the whole panel's drag gesture in AppKit. Register the
// rendered button bounds so a click can use the same action as a hover card.
struct DesktopCardActionRegion: NSViewRepresentable {
    let perform: () -> Void
    let identifier: String?
    let toolTip: String?

    func makeNSView(context: Context) -> Region { Region() }
    func updateNSView(_ view: Region, context: Context) {
        view.perform = perform
        view.identifier = identifier.map { NSUserInterfaceItemIdentifier($0) }
        if view.toolTip != toolTip { view.toolTip = toolTip }
    }

    final class Region: NSView {
        var perform: () -> Void = {}
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    static func dispatch(in view: NSView, windowPoint: NSPoint) -> Bool {
        for child in view.subviews.reversed() where !child.isHidden {
            if let region = child as? Region, region.bounds.contains(region.convert(windowPoint, from: nil)) {
                region.perform()
                return true
            }
            if dispatch(in: child, windowPoint: windowPoint) { return true }
        }
        return false
    }
}
