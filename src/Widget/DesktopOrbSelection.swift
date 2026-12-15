import CoreGraphics
import Foundation

enum DesktopOrbDisplayTarget: String, CaseIterable {
    case auto, codex, antigravity

    var title: String {
        switch self {
        case .auto: return "自动（双环同显）"
        case .codex: return "仅 Codex"
        case .antigravity: return "仅 Antigravity"
        }
    }
}

enum DesktopOrbPool {
    case codex, gemini, claude

    var serviceName: String { self == .codex ? "Codex" : "Antigravity" }

    var accountSuffix: String {
        switch self {
        case .codex: return ""
        case .gemini: return " (Gemini)"
        case .claude: return " (Claude)"
        }
    }
}

enum DesktopAntigravityPool: String, CaseIterable {
    case gemini, claude, auto

    var title: String {
        switch self {
        case .gemini: return "Gemini"
        case .claude: return "Claude"
        case .auto: return "自动取最低"
        }
    }

    var next: Self {
        switch self {
        case .gemini: return .claude
        case .claude: return .auto
        case .auto: return .gemini
        }
    }

    func reading(gemini: DesktopCardQuota, claude: DesktopCardQuota) -> (pool: DesktopOrbPool, quota: DesktopCardQuota) {
        switch self {
        case .gemini: return (.gemini, gemini)
        case .claude: return (.claude, claude)
        case .auto:
            if let claudeLowest = claude.lowest, gemini.lowest.map({ claudeLowest < $0 }) ?? true {
                return (.claude, claude)
            }
            return (.gemini, gemini)
        }
    }
}

struct DesktopOrbCandidate: Equatable {
    let accountID: String
    let pool: DesktopOrbPool
    let name: String
    let quota: DesktopCardQuota
    var updatedAt: Date? = nil
    var isCached = false
    var isEstimated = false

    var tooltip: String {
        func percent(_ value: Double?) -> String {
            QuotaColorScale.displayPercent(value).map { "\($0)%" } ?? "–"
        }
        let clock = updatedAt?.formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits)
            .locale(Locale(identifier: "en_GB")))
        let timestamp = isCached || isEstimated ? "缓存 " + (clock ?? "时间未知") : clock
        let windows = quota.rings.map { "\($0.abbreviatedTitle ?? $0.title) \(percent($0.percent))" }.joined(separator: " / ")
        return [pool.serviceName, name + pool.accountSuffix, windows.isEmpty ? "暂无额度数据" : windows, timestamp,
                isEstimated ? "含估算" : nil]
            .compactMap { $0 }.joined(separator: " · ")
    }
}

enum DesktopOrbLayout {
    case single, spectacles

    static let diameter: CGFloat = 44
    static let margin: CGFloat = 4
    static let spectaclesWidth: CGFloat = 98

    var bodySize: CGSize {
        CGSize(width: self == .spectacles ? Self.spectaclesWidth : Self.diameter, height: Self.diameter)
    }

    var windowSize: CGSize {
        CGSize(width: bodySize.width + Self.margin * 2, height: bodySize.height + Self.margin * 2)
    }

    func bodyRect(in rect: CGRect) -> CGRect {
        CGRect(x: rect.midX - bodySize.width / 2, y: rect.midY - bodySize.height / 2,
               width: bodySize.width, height: bodySize.height)
    }

    func lensCenter(at index: Int) -> CGPoint {
        let radius = Self.diameter / 2
        return CGPoint(x: index == 0 ? radius : bodySize.width - radius, y: radius)
    }
}

struct DesktopOrbPresentation: Equatable {
    struct Lens: Equatable {
        let candidate: DesktopOrbCandidate?
        let emptyTooltip: String

        var quota: DesktopCardQuota { candidate?.quota ?? .init(fiveHour: nil, weekly: nil) }
        var tooltip: String { candidate?.tooltip ?? emptyTooltip }
        var hasQuota: Bool { QuotaColorScale.displayPercent(quota.lowest) != nil }
    }

    let layout: DesktopOrbLayout
    let lenses: [Lens]
    var tooltip: String { lenses.map(\.tooltip).joined(separator: "\n") }

    init(snapshot: DesktopCardSnapshot, target: DesktopOrbDisplayTarget, sources: [DesktopOrbCandidate],
         antigravityPool: DesktopAntigravityPool = .gemini) {
        let codex = snapshot.activeOrbCodex.flatMap { account in
            sources.first { $0.accountID == account.id && $0.pool == .codex }
        }
        let antigravity = snapshot.activeAntigravity.flatMap { account in
            let reading = account.reading(for: antigravityPool)
            var candidate = DesktopOrbCandidate(accountID: account.id, pool: reading.pool, name: account.name,
                                                 quota: reading.quota)
            if let source = sources.first(where: { $0.accountID == account.id && $0.pool == reading.pool }) {
                candidate.updatedAt = source.updatedAt
                candidate.isCached = source.isCached
                candidate.isEstimated = source.isEstimated
            }
            return candidate
        }
        let codexLens = Lens(candidate: codex, emptyTooltip: snapshot.isAPIRouteActive
                             ? "Codex · 外部 API" : "Codex · 未确认当前 ChatGPT 订阅")
        let antigravityLens = Lens(candidate: antigravity, emptyTooltip: "Antigravity · 未确认当前 Google 账号或正在切换")
        let hasCodex = snapshot.codexAccounts.contains { $0.isSavedOAuth == true }
        let hasAntigravity = !snapshot.antigravityAccounts.isEmpty

        if target == .auto && hasCodex && hasAntigravity {
            layout = .spectacles
            lenses = [codexLens, antigravityLens]
        } else {
            layout = .single
            switch target {
            case .codex: lenses = [codexLens]
            case .antigravity: lenses = [antigravityLens]
            case .auto where hasCodex || (snapshot.isAPIRouteActive && !hasAntigravity): lenses = [codexLens]
            case .auto where hasAntigravity: lenses = [antigravityLens]
            case .auto: lenses = [Lens(candidate: nil, emptyTooltip: "LimitArc · 暂无可用额度")]
            }
        }
    }
}
