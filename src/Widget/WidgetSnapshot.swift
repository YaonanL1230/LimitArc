import Darwin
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

    private struct FileStamp: Equatable {
        let dev: dev_t
        let ino: ino_t
        let size: off_t
        let mtimeSec: Int
        let mtimeNsec: Int
    }

    private struct CacheEntry {
        let stamp: FileStamp
        let snapshot: LimitArcWidgetSnapshot?
    }

    private final class SnapshotCache: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [String: CacheEntry] = [:]
        private let decoder = JSONDecoder()
        private let encoder = JSONEncoder()

        static func fileStamp(for path: String) -> FileStamp? {
            var st = stat()
            guard stat(path, &st) == 0 else { return nil }
            return FileStamp(
                dev: st.st_dev,
                ino: st.st_ino,
                size: st.st_size,
                mtimeSec: st.st_mtimespec.tv_sec,
                mtimeNsec: st.st_mtimespec.tv_nsec
            )
        }

        func read(url: URL) -> LimitArcWidgetSnapshot? {
            let path = url.path
            guard let stamp = Self.fileStamp(for: path) else {
                lock.withLock { _ = entries.removeValue(forKey: path) }
                return nil
            }
            if let cached = lock.withLock({ entries[path] }), cached.stamp == stamp {
                return cached.snapshot
            }
            guard let data = try? Data(contentsOf: url) else {
                lock.withLock { _ = entries.removeValue(forKey: path) }
                return nil
            }
            let decoded = lock.withLock { try? decoder.decode(LimitArcWidgetSnapshot.self, from: data) }
            let postStamp = Self.fileStamp(for: path) ?? stamp
            lock.withLock {
                if entries.count >= 16 { entries.removeAll(keepingCapacity: true) }
                entries[path] = CacheEntry(stamp: postStamp, snapshot: decoded)
            }
            return decoded
        }

        func encode(_ snapshot: LimitArcWidgetSnapshot) throws -> Data {
            try lock.withLock { try encoder.encode(snapshot) }
        }

        func store(_ snapshot: LimitArcWidgetSnapshot, for url: URL) {
            let path = url.path
            guard let stamp = Self.fileStamp(for: path) else { return }
            lock.withLock {
                if entries.count >= 16 { entries.removeAll(keepingCapacity: true) }
                entries[path] = CacheEntry(stamp: stamp, snapshot: snapshot)
            }
        }
    }

    private static let cache = SnapshotCache()

    static var shared: Self? {
        guard let group = Bundle.main.object(forInfoDictionaryKey: "LimitArcAppGroup") as? String,
              let directory = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group)
        else { return nil }
        return Self(fileURL: directory.appendingPathComponent("widget-snapshot.json"))
    }

    func read() -> LimitArcWidgetSnapshot? {
        Self.cache.read(url: fileURL)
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
        try Self.cache.encode(next).write(to: fileURL, options: .atomic)
        Self.cache.store(next, for: fileURL)
        reload()
        return true
    }
}
