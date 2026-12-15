import CoreGraphics
import Foundation

typealias DesktopCardSnapshot = LimitArcWidgetSnapshot

struct AntigravityPoolGauge: Identifiable, Equatable {
    let id: String
    let title: String
    let icon: String
    let quota: DesktopCardQuota
}

struct DesktopCardPage: Equatable {
    var codex: [CodexWidgetAccount] = []
    var antigravity: [AntigravityWidgetAccount] = []
    var antigravityPools: [AntigravityPoolGauge] = []

    var antigravityGaugeCount: Int {
        !antigravityPools.isEmpty ? antigravityPools.count : antigravity.count
    }

    var isEmpty: Bool { codex.isEmpty && antigravityGaugeCount == 0 }
    var hasBothServices: Bool { !codex.isEmpty && antigravityGaugeCount > 0 }
    var usesSharedFooter: Bool { !hasBothServices || codex.count != antigravityGaugeCount }

    func usesDualWindowLegend(for selectedPool: DesktopAntigravityPool) -> Bool {
        let quotas = codex.map(\.cardQuota) + antigravityPools.map(\.quota)
            + antigravity.map { $0.reading(for: selectedPool).quota }
        return !quotas.isEmpty && quotas.allSatisfy {
            $0.fiveHour != nil && $0.weekly != nil && $0.thirtyDay == nil && $0.additionalWindows.isEmpty
        }
    }
}

enum DesktopCardLayout {
    static let mediumCapacity = 4
    static let mediumGaugeWidth: CGFloat = 104
    static let mediumInsets: CGFloat = 40
    static let gaugeSpacing: CGFloat = 4
    static let columnGap: CGFloat = 5
    static let dividerWidth: CGFloat = 0.5

    static func smallPage(for snapshot: DesktopCardSnapshot) -> DesktopCardPage {
        DesktopCardPage(codex: [snapshot.overviewCodexAccount ?? snapshot.codexAccounts.first].compactMap { $0 },
                        antigravity: [snapshot.activeAntigravity ?? snapshot.antigravityAccounts.first].compactMap { $0 })
    }

    static func mediumPages(for snapshot: DesktopCardSnapshot, windowWidth: CGFloat) -> [DesktopCardPage] {
        let available = windowWidth - mediumInsets - 2 * columnGap - dividerWidth
        let capacity = min(mediumCapacity, max(1, Int((available + gaugeSpacing) / (mediumGaugeWidth + gaugeSpacing))))
        var codex = snapshot.codexAccounts
        var pools = (snapshot.activeAntigravity ?? snapshot.antigravityAccounts.first)?.poolGauges ?? []
        var pages: [DesktopCardPage] = []
        var firstCodex = true
        while !codex.isEmpty || !pools.isEmpty {
            var codexCount = min(codex.count, (capacity + 1) / 2)
            var poolCount = min(pools.count, capacity / 2)
            codexCount += min(codex.count - codexCount, capacity - codexCount - poolCount)
            poolCount += min(pools.count - poolCount, capacity - codexCount - poolCount)
            let preferredCodex = firstCodex ? snapshot.overviewCodexAccount?.id : nil
            let pagePools = Array(pools.prefix(poolCount))
            pools.removeFirst(poolCount)
            pages.append(DesktopCardPage(codex: take(codexCount, from: &codex, including: preferredCodex),
                                         antigravityPools: pagePools))
            if codexCount > 0 { firstCodex = false }
        }
        return pages.isEmpty ? [DesktopCardPage()] : pages
    }

    static func codexColumnWidth(for page: DesktopCardPage, contentWidth: CGFloat) -> CGFloat {
        let columnsWidth = contentWidth - 2 * columnGap - dividerWidth
        let codexWidth = CGFloat(page.codex.count) * mediumGaugeWidth + CGFloat(max(0, page.codex.count - 1)) * gaugeSpacing
        let agyCount = page.antigravityGaugeCount
        let agyWidth = CGFloat(agyCount) * mediumGaugeWidth + CGFloat(max(0, agyCount - 1)) * gaugeSpacing
        return codexWidth + (columnsWidth - codexWidth - agyWidth) / 2
    }

    private static func take<Account: Identifiable>(_ count: Int, from remaining: inout [Account],
                                                     including preferred: Account.ID?) -> [Account] {
        guard count > 0 else { return [] }
        var selected = Array(remaining.prefix(count))
        if let preferred, !selected.contains(where: { $0.id == preferred }),
           let account = remaining.first(where: { $0.id == preferred }) {
            selected[count - 1] = account
        }
        let selectedIDs = Set(selected.map(\.id))
        remaining.removeAll { selectedIDs.contains($0.id) }
        return selected
    }
}

extension DesktopCardSnapshot {

    var activeOrbCodex: CodexWidgetAccount? {
        guard !isAPIRouteActive else { return nil }
        return codexAccounts.first { $0.isCurrent && $0.isSavedOAuth == true }
    }

    var activeAntigravity: AntigravityWidgetAccount? {
        antigravityAccounts.first(where: \.isCurrent)
    }

    var orbCandidates: [DesktopOrbCandidate] {
        var candidates: [DesktopOrbCandidate] = []
        if let codex = activeOrbCodex {
            candidates.append(.init(accountID: codex.id, pool: .codex, name: codex.name,
                                    quota: codex.cardQuota))
        }
        if let agy = activeAntigravity {
            candidates.append(.init(accountID: agy.id, pool: .gemini, name: agy.name, quota: agy.geminiQuota))
            candidates.append(.init(accountID: agy.id, pool: .claude, name: agy.name, quota: agy.claudeQuota))
        }
        return candidates
    }
}

extension CodexWidgetAccount {
    var cardQuota: DesktopCardQuota {
        DesktopCardQuota(fiveHour: fiveHourPercent, weekly: weeklyPercent, thirtyDay: thirtyDayPercent)
    }
}

extension AntigravityWidgetAccount {
    var geminiQuota: DesktopCardQuota {
        DesktopCardQuota(fiveHour: gemini5h, weekly: geminiWeekly, thirtyDay: geminiThirtyDay,
                         additionalWindows: geminiAdditionalWindows ?? [])
    }

    var claudeQuota: DesktopCardQuota {
        DesktopCardQuota(fiveHour: claude5h, weekly: claudeWeekly, thirtyDay: claudeThirtyDay,
                         additionalWindows: claudeAdditionalWindows ?? [])
    }

    func reading(for selection: DesktopAntigravityPool) -> (pool: DesktopOrbPool, quota: DesktopCardQuota) {
        selection.reading(gemini: geminiQuota, claude: claudeQuota)
    }

    var poolGauges: [AntigravityPoolGauge] {
        [
            AntigravityPoolGauge(id: "gemini", title: "Gemini", icon: "gemini", quota: geminiQuota),
            AntigravityPoolGauge(id: "claude", title: "Claude", icon: "claude", quota: claudeQuota),
        ].filter { $0.quota.lowest != nil }
    }
}

enum DesktopOrbPlacement {
    static func clamped(_ frame: CGRect, to bounds: CGRect) -> CGRect {
        let width = min(frame.width, bounds.width)
        let height = min(frame.height, bounds.height)
        return CGRect(x: max(bounds.minX, min(frame.minX, bounds.maxX - width)),
                      y: max(bounds.minY, min(frame.minY, bounds.maxY - height)),
                      width: width, height: height)
    }

    static func expandedFrame(orb: CGRect, size: CGSize, in bounds: CGRect) -> CGRect {
        let gap: CGFloat = 6
        let below = orb.minY - gap - size.height
        let above = orb.maxY + gap
        let fitsBelow = below >= bounds.minY
        let fitsAbove = above + size.height <= bounds.maxY
        let preferBelow = orb.midY >= bounds.midY
        let y = preferBelow ? (fitsBelow || !fitsAbove ? below : above)
                            : (fitsAbove || !fitsBelow ? above : below)
        return clamped(CGRect(x: orb.midX - size.width / 2, y: y, width: size.width, height: size.height), to: bounds)
    }
}

struct DesktopCardQuota: Equatable {
    let fiveHour: Double?
    let weekly: Double?
    var thirtyDay: Double? = nil
    var additionalWindows: [DesktopQuotaWindow] = []

    struct Ring {
        let title: String
        let percent: Double?
        let colorWindow: QuotaColorScale.Window
        var abbreviatedTitle: String? = nil
    }

    var rings: [Ring] {
        let known = [Ring(title: "5h", percent: fiveHour, colorWindow: .fiveHour),
                     Ring(title: "每周", percent: weekly, colorWindow: .weekly, abbreviatedTitle: "周"),
                     Ring(title: "30 天", percent: thirtyDay, colorWindow: .weekly)]
        let additional = additionalWindows.map { Ring(title: $0.title, percent: $0.percent, colorWindow: .weekly) }
        return (known + additional).filter { $0.percent?.isFinite == true }
    }

    var visibleRings: [Ring] {
        let reported = rings
        guard reported.count > 3 else { return reported }
        return Array(reported.sorted { ($0.percent ?? 100) < ($1.percent ?? 100) }.prefix(3))
    }

    var lowest: Double? {
        rings.compactMap(\.percent).min()
    }

    static func arcFraction(_ percent: Double?) -> Double {
        let fraction = QuotaColorScale.fillFraction(percent)
        return fraction > 0 ? max(0.04, fraction) : 0
    }

    static func text(_ percent: Double?) -> String {
        QuotaColorScale.displayPercent(percent).map(String.init) ?? "–"
    }
}

enum DesktopCardTimeFormat {
    private final class FormatterBox: @unchecked Sendable {
        private let lock = NSLock()
        private let formatter: DateFormatter = {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_GB")
            formatter.calendar = Calendar(identifier: .gregorian)
            formatter.timeZone = .autoupdatingCurrent
            formatter.dateFormat = "HH:mm"
            return formatter
        }()

        func string(from date: Date) -> String {
            lock.withLock { formatter.string(from: date) }
        }
    }

    private static let clock = FormatterBox()

    static func clockString(_ date: Date) -> String {
        clock.string(from: date)
    }
}

enum DesktopCardTab: String, CaseIterable {
    case overview, codex, antigravity

    var url: URL {
        URL(string: "limitarc://open?tab=\(rawValue)")!
    }

    init?(url: URL) {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme == "limitarc", parts.host == "open", parts.path.isEmpty,
              parts.port == nil, parts.user == nil, parts.password == nil,
              let query = parts.queryItems, query.count == 1, query[0].name == "tab",
              let tab = query[0].value
        else { return nil }
        self.init(rawValue: tab)
    }
}
