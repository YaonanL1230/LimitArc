import AppKit
import SwiftUI

struct QuotaPollInterval {
    static let codexSeconds = Self(key: "codexPollSeconds", range: 30...86_400, defaultValue: 30)
    static let antigravityMinutes = Self(key: "antigravityPollMinutes", range: 1...1_440,
                                        defaultValue: Int(GoogleAntigravityQuotaProvider.defaultAutoRefreshInterval / 60))

    let key: String
    let range: ClosedRange<Int>
    let defaultValue: Int

    func storedValue(in preferences: UserDefaults) -> Int? {
        guard let value = preferences.object(forKey: key) as? Int, range.contains(value) else { return nil }
        return value
    }
}

enum AccountDisplayGroup: String, CaseIterable {
    case chatgpt, antigravity, api
}

struct QuotaWindow: Decodable {
    let minutes: Int
    let remainingPercent: Double
    let resetsAt: Double?

    func estimatedReset(updatedAt: Double?, now: Date = Date()) -> Bool {
        guard let reset = resetsAt, let updated = updatedAt else { return false }
        return updated < reset && reset <= now.timeIntervalSince1970
    }

    func displayedPercent(updatedAt: Double?, now: Date = Date()) -> Double {
        return estimatedReset(updatedAt: updatedAt, now: now) ? 100 : remainingPercent
    }
}

struct QuotaSnapshot: Decodable {
    var windows: [QuotaWindow] = []
    var updatedAt: Double? = nil
    var error: String = ""
    var stale: Bool = true
}

struct AccountCard: Decodable {
    let email: String
    let name: String
    let state: String
    var displayName: String? = nil
    var plan: String? = nil
    var active: Bool? = nil
    var quota: QuotaSnapshot? = nil
    var bankedReset: BankedResetSnapshot? = nil
    var accountID: String? = nil
    var hasOAuthIdentity: Bool { email.contains("@") || plan?.isEmpty == false }
}

struct APIProbeModelOption: Decodable, Equatable, Identifiable {
    let id: String
    var reasoningLevels: [String] = []
}

struct APIConnection: Decodable {
    let name: String
    let host: String
    var url: String? = nil
    var displayName: String? = nil
    var healthRevision: String? = nil
    var probeModel: String? = nil
    var probeReasoningEffort: String? = nil
    var availableProbeModels: [APIProbeModelOption]? = nil

    var defaultTitle: String {
        let label = host.prefix { $0 != "." && $0 != ":" }
        guard let first = label.first, first.isLetter else { return "自定义 API" }
        return first.uppercased() + String(label.dropFirst().prefix(19)) + " API"
    }

    var title: String { displayName ?? defaultTitle }
}

struct Snapshot: Decodable {
    var disabledTargetTimes: [String]? = nil
    var targetTimes: [String]? = nil
    var targetTime: String? = nil
    var targetTimezone: String? = nil
    var cards: [AccountCard] = []
    var apiConnections: [APIConnection]? = nil
    var canAddChatGPT: Bool? = nil
    var target: String = ""
    var powerMessage: String = ""
    var launchAtLogin: Bool = false
    var currentName: String? = nil
    var currentEmail: String? = nil
    var currentIsAPI: Bool? = nil
    var currentMessage: String = "正在识别默认 Codex 登录账户"
    var today: TodayStatus? = nil
    var agyWake: AntigravityWakeSnapshot? = nil
    var codexWakeModel: String? = nil
    var codexWakeReasoningEffort: String? = nil
    var effectiveCodexWakeModel: String? = nil
    var effectiveCodexWakeReasoningEffort: String? = nil
    var recommendedCodexWakeModel: String? = nil
    var recommendedCodexWakeReasoningEffort: String? = nil
    var codexWakeModels: [WakeModelOption]? = nil

    var deduplicatedCards: [AccountCard] {
        var seen = Set<String>()
        return cards.filter { card in
            let key = card.email.contains("@")
                ? "email:\(card.email.lowercased())|workspace:\(card.accountID ?? "")"
                : "name:\(card.name)"
            return seen.insert(key).inserted
        }
    }
}

struct TodayStatus: Decodable {
    let state: String
    let text: String
    let details: String
    var periods: [PeriodStatus]? = nil
}

struct PeriodStatus: Decodable {
    let time: String
    let state: String
    let text: String
    var details: String? = nil
}

struct WakeModelOption: Decodable, Hashable, Identifiable {
    let slug: String
    let displayName: String?
    let description: String?
    let efforts: [String]
    let recommendedEffort: String?
    let isRecommended: Bool?

    var id: String { slug }
    var label: String {
        let name = displayName?.isEmpty == false ? displayName! : slug
        return isRecommended == true ? "\(name)（默认最轻）" : name
    }
}

struct CodexWakeModelUpdate: Decodable {
    var codexWakeModel: String? = nil
    var codexWakeReasoningEffort: String? = nil
    var effectiveCodexWakeModel: String? = nil
    var effectiveCodexWakeReasoningEffort: String? = nil
    var recommendedCodexWakeModel: String? = nil
    var recommendedCodexWakeReasoningEffort: String? = nil
    var codexWakeModels: [WakeModelOption]? = nil
}

struct AntigravityWakeModelOption: Decodable, Hashable, Identifiable {
    let slug: String
    let label: String
    let pool: String

    var id: String { slug }
}

struct AntigravityWakeTarget: Decodable, Equatable {
    let accountID: String
    let pool: String
    let model: String
}

struct AntigravityWakeSnapshot: Decodable {
    var enabled: Bool = false
    var onlySlot: String? = nil
    var targets: [AntigravityWakeTarget] = []
    var today: TodayStatus? = nil
    var models: [AntigravityWakeModelOption]? = nil
    var recommendedModels: [String: String]? = nil
    var configuredModels: [String: String]? = nil
    var modelsUpdatedAt: String? = nil
}

struct AccountSelection: Decodable {
    let currentName: String?
    let currentEmail: String?
    let currentIsAPI: Bool?
    let currentMessage: String?
    let quota: QuotaSnapshot?
    let requiresConfirmation: Bool?
}

struct AccountDisplayName: Decodable {
    let name: String
    let displayName: String?
}

struct WakeActionPreview: Decodable {
    let title: String
    let time: String?
    let token: String
    let canRun: Bool
    let showAction: Bool
    let details: String
    var executionBudgetSeconds: TimeInterval? = nil

    // Allow the backend time to verify the final reading, close its ledger and exit.
    var executionTimeout: TimeInterval { (executionBudgetSeconds ?? 360) + 40 }
}

struct WakeActionResult: Decodable {
    let title: String
    let details: String
}

