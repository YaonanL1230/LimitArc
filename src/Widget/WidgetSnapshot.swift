import Foundation

struct CodexWidgetAccount: Codable, Equatable, Identifiable {
    let id: String
    let name: String
    let providerIcon: String?
    let isCurrent: Bool
    let fiveHourPercent: Double?
    let weeklyPercent: Double?
    var isSavedOAuth: Bool? = nil
}

struct AntigravityWidgetAccount: Codable, Equatable, Identifiable {
    let id: String
    let name: String
    let providerIcon: String?
    let isCurrent: Bool
    let gemini5h: Double?
    let geminiWeekly: Double?
    let claude5h: Double?
    let claudeWeekly: Double?
}

struct WidgetMonitoredRoute: Codable, Equatable {
    let title: String
    let connected: Bool?
    let statusText: String
    let checkedTimeText: String?
}

struct LimitArcWidgetSnapshot: Codable, Equatable {
    var updatedAt: Date = .distantPast
    var codexAccounts: [CodexWidgetAccount]
    var preferredCodexID: String? = nil
    var isAPIRouteActive: Bool
    var monitoredRoute: WidgetMonitoredRoute? = nil
    var antigravityAccounts: [AntigravityWidgetAccount]
    var hasMultipleAntigravityProfiles: Bool? = nil
    var wakeSummaryText: String

    func hasSameContent(as other: Self) -> Bool {
        var previous = other
        previous.updatedAt = updatedAt
        return self == previous
    }

    var overviewCodexAccount: CodexWidgetAccount? {
        if isAPIRouteActive {
            return codexAccounts.first { $0.id == preferredCodexID } ?? codexAccounts.first
        }
        return codexAccounts.first(where: \.isCurrent)
    }

    static let empty = Self(codexAccounts: [], isAPIRouteActive: false,
                            antigravityAccounts: [], wakeSummaryText: "唤醒 –")
}

// Single writer in the menu app. WidgetKit readers always see a complete file.
struct WidgetSnapshotStore {
    let fileURL: URL

    static var shared: Self? {
        guard let group = Bundle.main.object(forInfoDictionaryKey: "LimitArcAppGroup") as? String,
              let directory = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group)
        else { return nil }
        return Self(fileURL: directory.appendingPathComponent("widget-snapshot.json"))
    }

    func read() -> LimitArcWidgetSnapshot? {
        guard let data = try? Data(contentsOf: fileURL) else { return nil }
        return try? JSONDecoder().decode(LimitArcWidgetSnapshot.self, from: data)
    }

    @discardableResult
    func publish(_ snapshot: LimitArcWidgetSnapshot, codexLoaded: Bool = true,
                 antigravityLoaded: Bool = true, reload: () -> Void) throws -> Bool {
        guard codexLoaded || antigravityLoaded else { return false }
        let previous = read()
        // The Codex backend also supplies routing, Emerald and wake data.
        // Preserve the other service's last snapshot until its first callback.
        var next = codexLoaded ? snapshot : previous ?? .empty
        next.updatedAt = snapshot.updatedAt
        next.antigravityAccounts = antigravityLoaded ? snapshot.antigravityAccounts : previous?.antigravityAccounts ?? []
        if let previous, next.hasSameContent(as: previous) { return false }
        try JSONEncoder().encode(next).write(to: fileURL, options: .atomic)
        reload()
        return true
    }
}
